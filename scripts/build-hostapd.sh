#!/usr/bin/env bash
# Build hostapd 2.11 with Wi-Fi 6 (802.11ax), 6 GHz and WPA3 (SAE).
#
# Many distro packages (e.g. Ubuntu 22.04's hostapd 2.10) are built without
# CONFIG_IEEE80211AX, so they can't run a Wi-Fi 6 or 6 GHz access point.
# This downloads the official release from w1.fi, verifies its GPG signature
# against the maintainer's pinned key, builds it and installs it to
# /usr/local/sbin (the distro hostapd is left untouched).
#
# Usage: scripts/build-hostapd.sh [--deps] [--no-install] [--dir DIR]
#   --deps        install build dependencies with apt first
#   --no-install  only build; print the install command
#
# SPDX-License-Identifier: MIT

set -eu

VER=2.11
URL=https://w1.fi/releases/hostapd-$VER.tar.gz
# Jouni Malinen <j@w1.fi>, hostapd/wpa_supplicant maintainer
FPR=EC4AA0A991A5F2464582D52D2B6EF432EFC895FA
DIR=${XDG_CACHE_HOME:-$HOME/.cache}/rtw89-hotspot/hostapd
DEPS=0; INSTALL=1

while [ $# -gt 0 ]; do
  case $1 in
    --deps) DEPS=1 ;;
    --no-install) INSTALL=0 ;;
    --dir) DIR=$2; shift ;;
    -h|--help) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option $1" >&2; exit 1 ;;
  esac
  shift
done

say() { printf '\n\033[1m== %s\033[0m\n' "$*"; }
die() { echo "✗ $*" >&2; exit 1; }

if [ "$DEPS" = 1 ]; then
  say "Installing build dependencies"
  sudo apt-get install -y build-essential pkg-config libnl-3-dev libnl-genl-3-dev libnl-route-3-dev libssl-dev gnupg curl
fi

for t in gcc make pkg-config curl gpg tar; do command -v $t >/dev/null || die "missing $t (run with --deps)"; done
pkg-config --exists libnl-3.0 libnl-genl-3.0 openssl || \
  die "missing libnl / openssl headers. Run: sudo apt install libnl-3-dev libnl-genl-3-dev libnl-route-3-dev libssl-dev (or use --deps)"

say "Downloading hostapd $VER"
mkdir -p "$DIR"; cd "$DIR"
curl -fsSLO --max-time 120 "$URL"
curl -fsSLO --max-time 60 "$URL.asc"
ls -l "hostapd-$VER.tar.gz"

say "Verifying signature (pinned key $FPR)"
GNUPGHOME=$(mktemp -d); export GNUPGHOME
trap 'rm -rf "$GNUPGHOME"' EXIT
gpg --batch --quiet --keyserver hkps://keyserver.ubuntu.com --recv-keys "$FPR" 2>/dev/null || \
  gpg --batch --quiet --keyserver hkps://keys.openpgp.org --recv-keys "$FPR" 2>/dev/null || \
  die "could not fetch the signing key"
gpg --batch --status-fd 1 --verify "hostapd-$VER.tar.gz.asc" "hostapd-$VER.tar.gz" 2>/dev/null \
  | grep -q "VALIDSIG $FPR" || die "SIGNATURE CHECK FAILED — not building."
echo "✓ good signature from Jouni Malinen <j@w1.fi>"

say "Building"
rm -rf "hostapd-$VER"; tar xzf "hostapd-$VER.tar.gz"
cd "hostapd-$VER/hostapd"
cp defconfig .config
cat >> .config <<'EOF'

# --- rtw89-wifi6-hotspot ---
CONFIG_DRIVER_NL80211=y
CONFIG_LIBNL32=y
CONFIG_IEEE80211AC=y
CONFIG_IEEE80211AX=y
CONFIG_SAE=y
CONFIG_OWE=y
CONFIG_ACS=y
CONFIG_DEBUG_FILE=y
CONFIG_TLS=openssl
CONFIG_CTRL_IFACE=y
EOF
make -j"$(nproc)" >build.log 2>&1 || { tail -20 build.log; die "build failed (log: $PWD/build.log)"; }
./hostapd -v 2>&1 | head -1
strings hostapd | grep -x ieee80211ax >/dev/null && echo "✓ Wi-Fi 6 (802.11ax) built in"
strings hostapd | grep -x sae_pwe >/dev/null && echo "✓ WPA3 (SAE) built in"

if [ "$INSTALL" = 1 ]; then
  say "Installing to /usr/local/sbin (needs sudo)"
  sudo install -m 755 hostapd hostapd_cli /usr/local/sbin/
  echo "✓ installed: $(/usr/local/sbin/hostapd -v 2>&1 | head -1)"
else
  echo; echo "Install with: sudo install -m 755 $PWD/hostapd $PWD/hostapd_cli /usr/local/sbin/"
fi
