#!/usr/bin/env bash
# rtw89-wifi6-hotspot — Wi-Fi 6 / 6E access point for Linux laptops (Realtek rtw89 and others)
#
# 2.4 GHz, 5 GHz and 6 GHz hotspot on top of hostapd + dnsmasq + iptables NAT.
# Reads the card's real HT/VHT capabilities, refuses radar (DFS) channels,
# and falls back to narrower widths / Wi-Fi 5 when the driver or hostapd can't do more.
#
# Usage:
#   sudo ./hotspot.sh start [2|5|6]   start the hotspot (default band from config, else 5)
#   sudo ./hotspot.sh stop            stop it and give the Wi-Fi back to NetworkManager
#   sudo ./hotspot.sh status          show channel, width, power and clients
#        ./hotspot.sh check           pre-flight: hardware, hostapd features, usable channels
#        ./hotspot.sh print-config [2|5|6]   show the hostapd config it would use (password masked)
#
# Settings come from (highest priority first): environment, $CONFIG,
# /etc/rtw89-hotspot.conf, ./hotspot.conf next to this script. See hotspot.conf.example.
#
# SPDX-License-Identifier: MIT

set -u

VERSION=1.0.0
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
RUN=/run/rtw89-hotspot
STATE=$RUN/state
CONF=$RUN/hostapd.conf
HPID=$RUN/hostapd.pid
DPID=$RUN/dnsmasq.pid
LOG=/var/log/rtw89-hotspot.log
PSK_FILE_DEFAULT=/etc/rtw89-hotspot.psk
TAG=rtw89-hotspot

# ---------------------------------------------------------------- output
if [ -t 1 ]; then B=$'\e[1m'; R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; N=$'\e[0m'; else B= R= G= Y= N=; fi
info() { printf '%s\n' "$*"; }
ok()   { printf '%s✓%s %s\n' "$G" "$N" "$*"; }
warn() { printf '%s!%s %s\n' "$Y" "$N" "$*" >&2; }
die()  { printf '%s✗%s %s\n' "$R" "$N" "$*" >&2; exit 1; }

# ---------------------------------------------------------------- config
SETTINGS="IFACE SSID PASSPHRASE PASSPHRASE_FILE NM_PROFILE COUNTRY BAND SECURITY
CHANNEL_2G WIDTH_2G CHANNEL_5G WIDTH_5G CHANNEL_6G WIDTH_6G WIFI6 TXPOWER_DBM
SUBNET DNS UPLINK AP_ISOLATE HIDDEN HOSTAPD"

load_config() {
  local f line key val
  for f in "${CONFIG:-}" /etc/rtw89-hotspot.conf "$SCRIPT_DIR/hotspot.conf"; do
    [ -n "$f" ] && [ -r "$f" ] || continue
    CONFIG_FILE=$f
    while IFS= read -r line || [ -n "$line" ]; do
      [[ $line =~ ^[[:space:]]*(#|$) ]] && continue
      [[ $line =~ ^[[:space:]]*([A-Z0-9_]+)=(.*)$ ]] || continue
      key=${BASH_REMATCH[1]}; val=${BASH_REMATCH[2]}
      if [[ $val == \"* ]]; then val=${val#\"}; val=${val%%\"*}      # "quoted" (may contain #)
      elif [[ $val == \'* ]]; then val=${val#\'}; val=${val%%\'*}
      else val=${val%% #*}; val=${val%"${val##*[![:space:]]}"}; fi  # strip ' # comment'
      [[ " $(echo $SETTINGS) " == *" $key "* ]] || { warn "$f: unknown setting $key (ignored)"; continue; }
      [ -z "${!key+x}" ] && printf -v "$key" '%s' "$val"   # environment wins
    done < "$f"
    break
  done
  : "${SSID:=MyHotspot}" "${BAND:=5}" "${SECURITY:=wpa2}" "${WIFI6:=auto}"
  : "${CHANNEL_2G:=6}"  "${WIDTH_2G:=20}"
  : "${CHANNEL_5G:=36}" "${WIDTH_5G:=80}"
  : "${CHANNEL_6G:=37}" "${WIDTH_6G:=160}"
  : "${SUBNET:=10.42.0}" "${DNS:=1.1.1.1,8.8.8.8}" "${AP_ISOLATE:=0}" "${HIDDEN:=0}"
  : "${COUNTRY:=}" "${IFACE:=}" "${PASSPHRASE:=}" "${PASSPHRASE_FILE:=}" "${NM_PROFILE:=}"
  : "${TXPOWER_DBM:=}" "${UPLINK:=}" "${HOSTAPD:=}"
  COUNTRY=${COUNTRY^^}
}

# ---------------------------------------------------------------- helpers
need_root() { [ "$(id -u)" -eq 0 ] || die "This needs root: sudo $0 $*"; }
have() { command -v "$1" >/dev/null 2>&1; }

pick_iface() {
  [ -n "$IFACE" ] && return
  IFACE=$(iw dev 2>/dev/null | awk '$1=="Interface"{print $2; exit}')
  [ -n "$IFACE" ] || die "No Wi-Fi interface found (is the radio blocked? try: rfkill unblock wifi)"
}

phy_of() { iw dev "$IFACE" info 2>/dev/null | awk '$1=="wiphy"{print "phy"$2}'; }

find_hostapd() {
  if [ -z "$HOSTAPD" ]; then
    if [ -x /usr/local/sbin/hostapd ]; then HOSTAPD=/usr/local/sbin/hostapd
    else HOSTAPD=$(command -v hostapd || true); fi
  fi
  [ -n "$HOSTAPD" ] && [ -x "$HOSTAPD" ] || return 1
  HAS_AX=0; HAS_SAE=0
  strings "$HOSTAPD" 2>/dev/null | grep -qx 'ieee80211ax' && HAS_AX=1
  strings "$HOSTAPD" 2>/dev/null | grep -qx 'sae_pwe' && HAS_SAE=1
  return 0
}
pick_hostapd() {
  find_hostapd || die "hostapd not found. Install it (sudo apt install hostapd) or build 2.11: scripts/build-hostapd.sh"
}

band_num() { case $1 in 2) echo 1;; 5) echo 2;; 6) echo 4;; esac; }

# Section of `iw phy info` for one band (Band 1 = 2.4, Band 2 = 5, Band 4 = 6 GHz)
band_block() {
  iw phy "$(phy_of)" info 2>/dev/null | awk -v b="Band $(band_num "$1"):" '
    $0 ~ "^\tBand [0-9]+:" { f = ($1" "$2 == b) ; next }
    /^\t[A-Za-z]/ && !/^\t\t/ { f = 0 }
    f'
}

# Channel line flags: prints "ok", "disabled", "radar", "noir" or "missing"
chan_state() {  # band channel
  local line
  line=$(band_block "$1" | grep -E "\* [0-9.]+ MHz \[$2\]" | head -1)
  [ -n "$line" ] || { echo missing; return; }
  case $line in
    *disabled*) echo disabled ;;
    *radar*) echo radar ;;
    *"no IR"*) echo noir ;;
    *) echo ok ;;
  esac
}

# Primary channel + width -> list of all 20 MHz channels in the block, and the center index
# Sets: MEMBERS, CENTER, HT40DIR
channel_math() {  # band channel width
  local band=$1 ch=$2 w=$3 n s c
  MEMBERS=$ch; CENTER=$ch; HT40DIR=
  case $band in
    2)
      [ "$w" = 20 ] && return 0
      [ "$w" = 40 ] || return 1
      if [ "$ch" -le 7 ]; then HT40DIR=+; MEMBERS="$ch $((ch + 4))"; CENTER=$((ch + 2))
      else HT40DIR=-; MEMBERS="$((ch - 4)) $ch"; CENTER=$((ch - 2)); fi ;;
    5)
      if [ "$ch" -ge 149 ]; then n=$(((ch - 1) / 4)); else n=$((ch / 4)); fi
      if [ $((n % 2)) -eq 1 ]; then HT40DIR=+; else HT40DIR=-; fi
      case $w in
        20) return 0 ;;
        40) if [ "$HT40DIR" = + ]; then MEMBERS="$ch $((ch + 4))"; CENTER=$((ch + 2))
            else MEMBERS="$((ch - 4)) $ch"; CENTER=$((ch - 2)); fi ;;
        80) CENTER=
            for s in 36 52 100 116 132 149; do
              if [ "$ch" -ge $s ] && [ "$ch" -le $((s + 12)) ]; then CENTER=$((s + 6)); break; fi
            done
            [ -n "$CENTER" ] || return 1
            MEMBERS="$((CENTER - 6)) $((CENTER - 2)) $((CENTER + 2)) $((CENTER + 6))" ;;
        *) return 1 ;;
      esac ;;
    6)
      [ $(((ch - 1) % 4)) -eq 0 ] || return 1
      n=$(((ch - 1) / 4))
      case $w in
        20) return 0 ;;
        40) CENTER=$(((n / 2) * 8 + 3)) ;;
        80) CENTER=$(((n / 4) * 16 + 7)) ;;
        160) CENTER=$(((n / 8) * 32 + 15)) ;;
        *) return 1 ;;
      esac
      MEMBERS=; c=$((CENTER - (w / 20 - 1) * 2))
      for ((s = 0; s < w / 20; s++)); do MEMBERS="$MEMBERS $((c + s * 4))"; done ;;
  esac
}

# Is every 20 MHz piece of the block usable for an AP (no disabled/radar/no-IR)?
block_ok() {  # band channel width
  local m st
  channel_math "$1" "$2" "$3" || return 1
  for m in $MEMBERS; do
    st=$(chan_state "$1" "$m")
    [ "$st" = ok ] || { BLOCK_WHY="channel $m is $st"; return 1; }
  done
}

# hostapd ht_capab / vht_capab from what the card actually reports
derive_caps() {  # band
  local blk ht vht hex exp
  blk=$(band_block "$1")
  ht=$(printf '%s\n' "$blk" | awk '/VHT Capabilities|HE Iftypes/{exit} 1')
  vht=$(printf '%s\n' "$blk" | awk '/VHT Capabilities/{f=1} /VHT RX MCS|HE Iftypes/{if(f)exit} f')
  HT_CAPS=
  grep -q 'RX LDPC' <<<"$ht" && HT_CAPS+='[LDPC]'
  grep -q 'RX HT20 SGI' <<<"$ht" && HT_CAPS+='[SHORT-GI-20]'
  grep -q 'RX HT40 SGI' <<<"$ht" && HT_CAPS+='[SHORT-GI-40]'
  grep -q 'TX STBC' <<<"$ht" && HT_CAPS+='[TX-STBC]'
  grep -q 'RX STBC 1-stream' <<<"$ht" && HT_CAPS+='[RX-STBC1]'
  grep -q 'RX STBC 2-streams' <<<"$ht" && HT_CAPS+='[RX-STBC12]'
  grep -q 'RX STBC 3-streams' <<<"$ht" && HT_CAPS+='[RX-STBC123]'
  grep -q 'Max AMSDU length: 7935' <<<"$ht" && HT_CAPS+='[MAX-AMSDU-7935]'
  [ "$1" = 2 ] && grep -q 'DSSS/CCK HT40' <<<"$ht" && HT_CAPS+='[DSSS_CCK-40]'
  CAN_HT40=0; grep -q 'HT20/HT40' <<<"$ht" && CAN_HT40=1
  VHT_CAPS=; CAN_VHT=0
  if [ -n "$vht" ]; then
    CAN_VHT=1
    grep -q 'Max MPDU length: 11454' <<<"$vht" && VHT_CAPS+='[MAX-MPDU-11454]'
    grep -q 'Max MPDU length: 7991' <<<"$vht" && VHT_CAPS+='[MAX-MPDU-7991]'
    grep -q 'RX LDPC' <<<"$vht" && VHT_CAPS+='[RXLDPC]'
    grep -q 'short GI (80 MHz)' <<<"$vht" && VHT_CAPS+='[SHORT-GI-80]'
    grep -q 'TX STBC' <<<"$vht" && VHT_CAPS+='[TX-STBC-2BY1]'
    grep -q 'RX STBC 1-stream' <<<"$vht" && VHT_CAPS+='[RX-STBC-1]'
    grep -q 'SU Beamformer' <<<"$vht" && VHT_CAPS+='[SU-BEAMFORMER]'
    grep -q 'SU Beamformee' <<<"$vht" && VHT_CAPS+='[SU-BEAMFORMEE]'
    grep -q 'MU Beamformer' <<<"$vht" && VHT_CAPS+='[MU-BEAMFORMER]'
    grep -q 'MU Beamformee' <<<"$vht" && VHT_CAPS+='[MU-BEAMFORMEE]'
    hex=$(grep -oE 'VHT Capabilities \(0x[0-9a-f]+\)' <<<"$vht" | grep -oE '0x[0-9a-f]+')
    if [ -n "$hex" ]; then exp=$(((hex >> 23) & 7)); [ "$exp" -gt 0 ] && VHT_CAPS+="[MAX-A-MPDU-LEN-EXP$exp]"; fi
  fi
  CAN_HE_AP=0
  printf '%s\n' "$blk" | grep -q 'HE Iftypes:.*AP' && CAN_HE_AP=1
}

resolve_passphrase() {
  PASS=
  if [ -n "$PASSPHRASE" ]; then PASS=$PASSPHRASE
  elif [ -n "$PASSPHRASE_FILE" ] && [ -r "$PASSPHRASE_FILE" ]; then PASS=$(head -1 "$PASSPHRASE_FILE")
  elif [ -n "$NM_PROFILE" ] && have nmcli; then
    PASS=$(nmcli -s -g 802-11-wireless-security.psk con show "$NM_PROFILE" 2>/dev/null)
  elif [ -r "$PSK_FILE_DEFAULT" ]; then PASS=$(head -1 "$PSK_FILE_DEFAULT")
  fi
  if [ -z "$PASS" ] && [ "${1:-}" = create ]; then
    PASS=$(tr -dc 'A-HJ-NP-Za-km-z2-9' </dev/urandom | head -c 16)
    (umask 077; printf '%s\n' "$PASS" > "$PSK_FILE_DEFAULT")
    warn "No passphrase configured: generated one and saved it to $PSK_FILE_DEFAULT (root only)."
    warn "Show it with: sudo cat $PSK_FILE_DEFAULT"
  fi
  if [ -n "$PASS" ] && { [ ${#PASS} -lt 8 ] || [ ${#PASS} -gt 63 ]; }; then
    die "Passphrase must be 8-63 characters."
  fi
}

# ---------------------------------------------------------------- hostapd config
# gen_conf band wifi6(0/1) width passphrase
gen_conf() {
  local band=$1 ax=$2 w=$3 pass=$4 ch sec=$SECURITY
  case $band in 2) ch=$CHANNEL_2G;; 5) ch=$CHANNEL_5G;; 6) ch=$CHANNEL_6G;; esac
  channel_math "$band" "$ch" "$w"
  derive_caps "$band"

  cat <<EOF
# generated by rtw89-wifi6-hotspot $VERSION — band ${band} GHz, ${w} MHz, wifi6=$ax
interface=$IFACE
driver=nl80211
ctrl_interface=/run/hostapd
ssid=$SSID
utf8_ssid=1
ignore_broadcast_ssid=$HIDDEN
country_code=$COUNTRY
ieee80211d=1
beacon_int=100
dtim_period=2
wmm_enabled=1
ap_isolate=$AP_ISOLATE
EOF

  case $band in
    2)
      echo "hw_mode=g"
      echo "channel=$ch"
      echo "ieee80211n=1"
      if [ "$w" = 40 ]; then echo "ht_capab=[HT40$HT40DIR]$HT_CAPS"; else echo "ht_capab=$HT_CAPS"; fi
      [ "$ax" = 1 ] && echo "ieee80211ax=1"
      ;;
    5)
      echo "hw_mode=a"
      echo "channel=$ch"
      echo "ieee80211n=1"
      if [ "$w" -ge 40 ]; then echo "ht_capab=[HT40$HT40DIR]$HT_CAPS"; else echo "ht_capab=$HT_CAPS"; fi
      if [ "$CAN_VHT" = 1 ]; then
        echo "ieee80211ac=1"
        echo "vht_capab=$VHT_CAPS"
        if [ "$w" = 80 ]; then echo "vht_oper_chwidth=1"; echo "vht_oper_centr_freq_seg0_idx=$CENTER"
        else echo "vht_oper_chwidth=0"; fi
      fi
      if [ "$ax" = 1 ]; then
        echo "ieee80211ax=1"
        if [ "$w" = 80 ]; then echo "he_oper_chwidth=1"; echo "he_oper_centr_freq_seg0_idx=$CENTER"
        else echo "he_oper_chwidth=0"; fi
      fi
      ;;
    6)
      local opc
      case $w in 20) opc=131;; 40) opc=132;; 80) opc=133;; 160) opc=134;; esac
      sec=wpa3   # 6 GHz allows WPA3 (SAE) only
      cat <<EOF
hw_mode=a
op_class=$opc
channel=$ch
ieee80211ax=1
he_oper_chwidth=$(case $w in 20|40) echo 0;; 80) echo 1;; 160) echo 2;; esac)
he_oper_centr_freq_seg0_idx=$CENTER
he_6ghz_reg_pwr_type=0
# rtw89 does not advertise antenna-pattern consistency; hostapd 2.11 defaults these to 1
he_6ghz_rx_ant_pat=0
he_6ghz_tx_ant_pat=0
EOF
      ;;
  esac

  echo "auth_algs=1"
  echo "wpa=2"
  echo "rsn_pairwise=CCMP"
  case $sec in
    wpa2)      echo "wpa_key_mgmt=WPA-PSK" ;;
    wpa2-wpa3) echo "wpa_key_mgmt=WPA-PSK SAE"; echo "ieee80211w=1"; echo "sae_require_mfp=1"; echo "sae_pwe=2" ;;
    wpa3)      echo "wpa_key_mgmt=SAE"; echo "ieee80211w=2"; echo "sae_require_mfp=1"
               if [ "$band" = 6 ]; then echo "sae_pwe=1"; else echo "sae_pwe=2"; fi ;;
    *) die "SECURITY must be wpa2, wpa2-wpa3 or wpa3" ;;
  esac
  echo "wpa_passphrase=$pass"
}

# Attempts in order: (wifi6 width) pairs, widest + Wi-Fi 6 first
plan_attempts() {  # band
  local band=$1 w ws ax list=
  case $band in
    2) w=$WIDTH_2G; ws="40 20" ;;
    5) w=$WIDTH_5G; ws="80 40 20" ;;
    6) w=$WIDTH_6G; ws="160 80 40 20" ;;
  esac
  for x in $ws; do
    [ "$x" -le "$w" ] || continue
    [ "$x" -ge 40 ] && [ "$band" != 6 ] && [ "$CAN_HT40" = 0 ] && continue
    [ "$x" = 80 ] && [ "$CAN_VHT" = 0 ] && continue
    if [ "$band" = 6 ]; then list+=" 1:$x"; continue; fi
    for ax in 1 0; do
      if [ "$ax" = 1 ]; then
        { [ "$WIFI6" = off ] || [ "$HAS_AX" = 0 ] || [ "$CAN_HE_AP" = 0 ]; } && continue
      else
        [ "$WIFI6" = on ] && continue
      fi
      list+=" $ax:$x"
    done
  done
  echo "$list"
}

validate_band() {  # band
  local band=$1 ch w
  case $band in
    2) ch=$CHANNEL_2G; w=$WIDTH_2G ;;
    5) ch=$CHANNEL_5G; w=$WIDTH_5G ;;
    6) ch=$CHANNEL_6G; w=$WIDTH_6G ;;
    *) die "Band must be 2, 5 or 6" ;;
  esac
  [ -n "$COUNTRY" ] || die "Set COUNTRY to your two-letter country code (e.g. COUNTRY=DE). It decides which channels and power are legal."
  [[ $COUNTRY =~ ^[A-Z]{2}$ ]] || die "COUNTRY must be two letters, got '$COUNTRY'"
  [ -n "$(band_block "$band")" ] || die "This card has no ${band} GHz band."
  derive_caps "$band"
  if [ "$band" = 5 ] && [ "$w" -gt 80 ]; then
    die "WIDTH_5G max is 80: 160 MHz on 5 GHz always includes radar (DFS) channels, which rtw89 can't use as an AP."
  fi
  local st; st=$(chan_state "$band" "$ch")
  case $st in
    ok) ;;
    radar) die "Channel $ch needs radar detection (DFS). Pick a non-DFS channel: run '$0 check'." ;;
    disabled|noir) die "Channel $ch is not allowed for an AP under country $COUNTRY ($st). Run '$0 check'." ;;
    missing) die "Channel $ch does not exist on the ${band} GHz band." ;;
  esac
  if [ "$band" = 6 ]; then
    [ "$HAS_AX" = 1 ] || die "6 GHz needs Wi-Fi 6 in hostapd. Build hostapd 2.11: scripts/build-hostapd.sh"
    [ "$HAS_SAE" = 1 ] || die "6 GHz needs WPA3 (SAE) in hostapd. Build hostapd 2.11: scripts/build-hostapd.sh"
    [ "$CAN_HE_AP" = 1 ] || die "The driver does not offer Wi-Fi 6 AP mode on 6 GHz."
  fi
  if [ "$SECURITY" != wpa2 ] && [ "$HAS_SAE" = 0 ]; then
    warn "This hostapd has no WPA3 (SAE); using SECURITY=wpa2."; SECURITY=wpa2
  fi
}

# ---------------------------------------------------------------- start/stop
start_hostapd() {
  rm -f "$HPID"
  local dbg=; [ "${DEBUG:-0}" = 1 ] && dbg=-dd
  # shellcheck disable=SC2086
  "$HOSTAPD" -B $dbg -P "$HPID" -f "$LOG" "$CONF" >/dev/null 2>&1 || return 1
  for _ in $(seq 1 30); do
    iw dev "$IFACE" info 2>/dev/null | grep -q 'type AP' && \
      iw dev "$IFACE" info 2>/dev/null | grep -q channel && return 0
    sleep 0.5
  done
  return 1
}

stop_hostapd() {
  [ -f "$HPID" ] && kill "$(cat "$HPID")" 2>/dev/null
  pkill -f "hostapd.*$CONF" 2>/dev/null
  rm -f "$HPID"; sleep 1
}

uplink_if() {
  [ -n "$UPLINK" ] && { echo "$UPLINK"; return; }
  ip -4 route show default 2>/dev/null | awk -v ap="$IFACE" '{for(i=1;i<=NF;i++) if($i=="dev" && $(i+1)!=ap){print $(i+1); exit}}'
}

fw_rules() {  # add|del uplink
  local op=$1 up=$2
  [ -n "$up" ] || return 0
  local nat=(-t nat POSTROUTING -s "$SUBNET.0/24" -o "$up" -j MASQUERADE -m comment --comment $TAG)
  local out=(FORWARD -i "$IFACE" -o "$up" -j ACCEPT -m comment --comment $TAG)
  local back=(FORWARD -i "$up" -o "$IFACE" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT -m comment --comment $TAG)
  if [ "$op" = add ]; then
    iptables -t nat -A "${nat[@]:2}"
    # insert at the top so Docker/ufw FORWARD DROP policies don't block hotspot traffic
    iptables -I "${out[@]:0:1}" 1 "${out[@]:1}"
    iptables -I "${back[@]:0:1}" 1 "${back[@]:1}"
  else
    while iptables -t nat -D "${nat[@]:2}" 2>/dev/null; do :; done
    while iptables -D "${out[@]}" 2>/dev/null; do :; done
    while iptables -D "${back[@]}" 2>/dev/null; do :; done
  fi
}

save_state() { mkdir -p "$RUN"; printf '%s=%q\n' "$@" >> "$STATE"; }
state_get() { [ -r "$STATE" ] && (. "$STATE"; eval "printf '%s' \"\${$1:-}\""); }

do_start() {
  need_root start
  local band=${1:-$BAND}
  for t in iw ip iptables dnsmasq sysctl strings; do have "$t" || die "Missing tool: $t (see README → Requirements)"; done
  pick_iface; pick_hostapd
  validate_band "$band"
  resolve_passphrase create

  [ -f "$STATE" ] && do_stop quiet
  mkdir -p "$RUN"; : > "$STATE"
  save_state IFACE "$IFACE"

  # take the radio away from NetworkManager for the duration
  if have nmcli && nmcli -t -f DEVICE,STATE dev 2>/dev/null | grep -q "^$IFACE:" && \
     ! nmcli -t -f DEVICE,STATE dev | grep -q "^$IFACE:unmanaged"; then
    nmcli dev disconnect "$IFACE" >/dev/null 2>&1
    nmcli dev set "$IFACE" managed no
    save_state NM_RESTORE 1
  fi
  rfkill unblock wifi 2>/dev/null
  iw reg set "$COUNTRY"
  sleep 1
  ip link set "$IFACE" down; ip addr flush dev "$IFACE"; ip link set "$IFACE" up

  local attempts a ax w started=
  attempts=$(plan_attempts "$band")
  [ -n "$attempts" ] || { do_stop quiet; die "No usable mode for these settings."; }
  for a in $attempts; do
    ax=${a%%:*}; w=${a##*:}
    local ch; case $band in 2) ch=$CHANNEL_2G;; 5) ch=$CHANNEL_5G;; 6) ch=$CHANNEL_6G;; esac
    if ! block_ok "$band" "$ch" "$w"; then info "  skip ${w} MHz: $BLOCK_WHY"; continue; fi
    (umask 077; gen_conf "$band" "$ax" "$w" "$PASS" > "$CONF")
    if start_hostapd; then started=$a; break; fi
    info "  ${w} MHz$([ "$ax" = 1 ] && echo ' Wi-Fi 6') did not start, trying next…"
    stop_hostapd
  done
  if [ -z "$started" ]; then
    warn "hostapd could not start. Last log lines ($LOG):"
    grep -viE 'passphrase|psk|password' "$LOG" | tail -15 >&2
    do_stop quiet; exit 1
  fi
  save_state BAND "$band" WIFI6_ON "${started%%:*}" WIDTH "${started##*:}"

  ip addr add "$SUBNET.1/24" dev "$IFACE"
  iw dev "$IFACE" set power_save off 2>/dev/null
  [ -n "$TXPOWER_DBM" ] && iw dev "$IFACE" set txpower fixed $((TXPOWER_DBM * 100)) 2>/dev/null

  dnsmasq --interface="$IFACE" --bind-interfaces --except-interface=lo --port=0 \
    --dhcp-range="$SUBNET.10,$SUBNET.250,255.255.255.0,12h" \
    --dhcp-option=option:router,"$SUBNET.1" \
    --dhcp-option=option:dns-server,"$DNS" \
    --dhcp-leasefile="$RUN/dnsmasq.leases" --pid-file="$DPID" \
    || warn "dnsmasq failed to start: clients won't get an address."

  local up; up=$(uplink_if)
  if [ -n "$up" ]; then
    save_state UPLINK_IF "$up" FWD_BEFORE "$(sysctl -n net.ipv4.ip_forward)"
    sysctl -qw net.ipv4.ip_forward=1
    fw_rules del "$up"; fw_rules add "$up"
  else
    warn "No internet uplink (default route) found: hotspot runs without internet sharing."
  fi

  ok "Hotspot '$SSID' is up."
  do_status
}

do_stop() {
  need_root stop
  local quiet=${1:-} ifc up fwd
  ifc=$(state_get IFACE); [ -n "$ifc" ] && IFACE=$ifc
  [ -f "$DPID" ] && kill "$(cat "$DPID")" 2>/dev/null; rm -f "$DPID"
  stop_hostapd
  up=$(state_get UPLINK_IF); [ -n "$up" ] && fw_rules del "$up"
  fwd=$(state_get FWD_BEFORE); [ "$fwd" = 0 ] && sysctl -qw net.ipv4.ip_forward=0
  [ -n "$IFACE" ] && ip addr flush dev "$IFACE" 2>/dev/null
  [ "$(state_get NM_RESTORE)" = 1 ] && have nmcli && nmcli dev set "$IFACE" managed yes 2>/dev/null
  rm -f "$CONF" "$STATE"
  [ "$quiet" = quiet ] || ok "Hotspot stopped; Wi-Fi handed back to the system."
}

do_status() {
  local ifc band w ax
  ifc=$(state_get IFACE); [ -n "$ifc" ] && IFACE=$ifc
  pick_iface
  if ! iw dev "$IFACE" info 2>/dev/null | grep -q 'type AP'; then info "Hotspot is not running on $IFACE."; return 1; fi
  band=$(state_get BAND); w=$(state_get WIDTH); ax=$(state_get WIFI6_ON)
  iw dev "$IFACE" info | grep -E 'ssid|channel|txpower' | sed 's/^\t*/  /'
  [ -n "$band" ] && info "  mode: ${band} GHz, ${w} MHz, $([ "$ax" = 1 ] && echo 'Wi-Fi 6 (802.11ax)' || echo 'Wi-Fi 4/5')"
  info "  uplink: $(state_get UPLINK_IF || true)"
  info "  clients: $(iw dev "$IFACE" station dump 2>/dev/null | grep -c '^Station')"
}

do_check() {
  local band blk ch st line list
  for t in iw ip iptables dnsmasq strings; do have "$t" && ok "$t found" || warn "$t missing"; done
  pick_iface
  info ""; info "${B}Interface${N}: $IFACE ($(phy_of)), driver: $(basename "$(readlink -f "/sys/class/net/$IFACE/device/driver" 2>/dev/null)" 2>/dev/null)"
  iw phy "$(phy_of)" info | grep -q '\* AP$' && ok "AP mode supported" || warn "AP mode not listed by the driver"
  if find_hostapd; then
    ok "hostapd: $HOSTAPD ($("$HOSTAPD" -v 2>&1 | grep -oE 'v[0-9.]+' | head -1)) — Wi-Fi 6: $([ "$HAS_AX" = 1 ] && echo yes || echo no), WPA3: $([ "$HAS_SAE" = 1 ] && echo yes || echo no)"
  else warn "hostapd not found"; fi
  info "Country: $(iw reg get 2>/dev/null | awk '/^country/{print $2; exit}' | tr -d :) (configured: ${COUNTRY:-not set})"
  for band in 2 5 6; do
    blk=$(band_block "$band"); [ -n "$blk" ] || continue
    derive_caps "$band"
    list=
    while read -r line; do
      ch=$(grep -oE '\[[0-9]+\]' <<<"$line" | tr -d '[]')
      case $line in *disabled*|*radar*|*"no IR"*) continue;; esac
      list+=" $ch"
    done < <(grep -E '\* [0-9.]+ MHz \[' <<<"$blk")
    info ""
    info "${B}${band} GHz${N}: Wi-Fi 6 AP: $([ "$CAN_HE_AP" = 1 ] && echo yes || echo no)"
    info "  AP-usable channels (no radar, not disabled):${list:- none}"
  done
  info ""; info "Settings file: ${CONFIG_FILE:-none (using defaults)}"
}

do_print_config() {
  local band=${1:-$BAND} a
  pick_iface; pick_hostapd
  validate_band "$band"
  a=$(plan_attempts "$band"); a=${a# }; a=${a%% *}
  [ -n "$a" ] || die "No usable mode."
  gen_conf "$band" "${a%%:*}" "${a##*:}" '********'
}

# ---------------------------------------------------------------- main
load_config
case "${1:-}" in
  start)        do_start "${2:-}" ;;
  stop)         do_stop ;;
  status)       do_status ;;
  check)        do_check ;;
  print-config) do_print_config "${2:-}" ;;
  -v|--version) echo "rtw89-wifi6-hotspot $VERSION" ;;
  *) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
