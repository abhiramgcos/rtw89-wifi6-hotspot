# rtw89-wifi6-hotspot

Turn a Linux laptop with a Realtek Wi-Fi 6 / 6E card into a proper **Wi-Fi 6 access point** on **2.4, 5 or 6 GHz**, sharing its wired (or USB-tethered) internet with NAT.

NetworkManager's built-in hotspot gives you 20 MHz on 5 GHz and no 6 GHz at all. This project runs the card through `hostapd` instead, so you get the widths the hardware can do: **80 MHz on 5 GHz** and **160 MHz on 6 GHz**. It uses the capabilities the card actually reports and keeps you on channels your country allows.

```text
$ sudo rtw89-hotspot start 6
✓ Hotspot 'MyHotspot' is up.
  ssid MyHotspot
  channel 37 (6135 MHz), width: 160 MHz, center1: 6185 MHz
  txpower 24.00 dBm
  mode: 6 GHz, 160 MHz, Wi-Fi 6 (802.11ax)
```

## Features

| | 2.4 GHz | 5 GHz | 6 GHz |
|---|---|---|---|
| Max width | 40 MHz (20 default) | 80 MHz | 160 MHz |
| Wi-Fi 6 (802.11ax) | ✓ with hostapd 2.11 | ✓ with hostapd 2.11 | ✓ required |
| Security | WPA2 / WPA2+WPA3 / WPA3 | WPA2 / WPA2+WPA3 / WPA3 | WPA3 (SAE) only |
| Driver | in-kernel rtw89 | in-kernel rtw89 | [morrownr/rtw89](https://github.com/morrownr/rtw89) + [unlock](docs/6GHZ-UNLOCK.md) |

- **Uses what your card reports:** HT and VHT capabilities come from `iw phy`, so hostapd never asks for features the card lacks.
- **Falls back cleanly:** if a mode won't start, it tries Wi-Fi 6 at full width, then Wi-Fi 5, then narrower widths.
- **Safety checks:**
  - It won't start without a country code.
  - It refuses radar (DFS) channels, since rtw89 can't do radar detection as an AP.
  - It refuses 160 MHz on 5 GHz, which always includes radar channels.
  - It checks every 20 MHz piece of the chosen channel block against your country's rules.
  - Transmit power is left at the legal maximum unless you set it, and the kernel clamps anything you set.
- **Internet sharing:** DHCP comes from `dnsmasq` (its DNS server is turned off), with iptables NAT. The forwarding rules go above Docker's and ufw's default-deny rules, which otherwise block hotspot traffic.
- **Cleans up after itself:** `stop` removes every rule it added, puts IP forwarding back how it was, and hands the Wi-Fi back to NetworkManager.
- **Password stays private:** it can come from the config, a root-only file, or an existing NetworkManager profile. It's never printed, and it's masked in logs and in `print-config`.
- **Start at boot:** an optional systemd service.

## Tested hardware

| Laptop | Card | OS / kernel | Result |
|---|---|---|---|
| ASUS TUF Gaming F16 (FX608JPR) | RTL8852CE (2×2, Wi-Fi 6E) | Ubuntu 22.04, kernel 6.8, hostapd 2.11 | see below |

On that laptop:

| Band | Mode | Result |
|---|---|---|
| 5 GHz, ch 36 | 80 MHz, Wi-Fi 6 | ✓ 3 clients at once; a Wi-Fi 6 phone linked at **1200.9 Mbps** both ways (HE-MCS 11, 2 streams), a Wi-Fi 5 device at 867 Mbps |
| 5 GHz, ch 149 | 80 MHz, Wi-Fi 5 (Ubuntu hostapd 2.10) | ✓ 3 clients, up to 702 Mbps link |
| 2.4 GHz, ch 6 | 20 MHz, Wi-Fi 6 | ✓ AP up (no client test recorded yet) |
| 6 GHz, ch 37 | 160 MHz, Wi-Fi 6E, WPA3 | ✓ AP up at 24 dBm with [the unlock](docs/6GHZ-UNLOCK.md) (no 6E client test recorded yet) |

Other rtw89 cards (RTL8852BE, RTL8851BE, RTL8922AE, and USB adapters) should work the same way, but haven't been tested yet. Reports are welcome; please include the output of `rtw89-hotspot check`. The script isn't tied to Realtek: any card whose driver supports AP mode through `nl80211` should work.

## Requirements

- Linux with `iw`, `iproute2`, `iptables`, `dnsmasq` (or `dnsmasq-base`), `hostapd` and `binutils` (for `strings`)
- **Ethernet or another uplink for internet.** These cards have one radio, so while the hotspot runs the Wi-Fi card can't also be your internet connection.
- For **Wi-Fi 6**: hostapd built with `CONFIG_IEEE80211AX` (hostapd 2.11 via [`scripts/build-hostapd.sh`](scripts/build-hostapd.sh)). Ubuntu 22.04's hostapd 2.10 doesn't have it.
- For **6 GHz**: the steps in [docs/6GHZ-UNLOCK.md](docs/6GHZ-UNLOCK.md).

```bash
sudo apt install iw iptables dnsmasq-base hostapd binutils
```

## Quick start (2.4 / 5 GHz)

```bash
git clone https://github.com/abhiramgcos/rtw89-wifi6-hotspot
cd rtw89-wifi6-hotspot
sudo ./install.sh
sudo nano /etc/rtw89-hotspot.conf     # set COUNTRY, SSID, PASSPHRASE
rtw89-hotspot check                   # what your card + country allow
sudo rtw89-hotspot start 5
```

Then connect a phone or laptop to your SSID. To go back to normal Wi-Fi:

```bash
sudo rtw89-hotspot stop
```

You can also run it without installing: `sudo ./hotspot.sh start 5` reads `./hotspot.conf` (copy it from `hotspot.conf.example`).

## Wi-Fi 6 on 2.4 / 5 GHz

```bash
scripts/build-hostapd.sh --deps      # downloads hostapd 2.11, checks its GPG signature, builds, installs to /usr/local/sbin
rtw89-hotspot check                  # should now say "Wi-Fi 6: yes"
sudo rtw89-hotspot start 5
```

## 6 GHz (Wi-Fi 6E)

A 6 GHz hotspot needs three blocks removed: hostapd without Wi-Fi 6, the in-kernel driver refusing 6 GHz AP mode, and Realtek's country table marking 6 GHz as unavailable for some countries. The full walkthrough is in **[docs/6GHZ-UNLOCK.md](docs/6GHZ-UNLOCK.md)**. In short:

```bash
scripts/build-hostapd.sh --deps
scripts/install-rtw89-driver.sh --deps --country IN   # your country code; omit --country if 6 GHz already works for it
sudo reboot
rtw89-hotspot check                                   # 6 GHz channels listed?
sudo rtw89-hotspot start 6
```

Only Wi-Fi 6E devices with WPA3 can join, and some phones keep 6 GHz switched off in countries where it was opened recently.

## Commands

| Command | Root | What it does |
|---|---|---|
| `start [2\|5\|6]` | yes | Start on that band (default: `BAND` from config) |
| `stop` | yes | Stop, remove NAT rules, give the Wi-Fi back to NetworkManager |
| `status` | no | Channel, width, power, mode, uplink, number of clients |
| `check` | no | Tools, driver, hostapd features, usable channels per band |
| `print-config [2\|5\|6]` | no | The hostapd config it would use (password masked) |

`sudo DEBUG=1 rtw89-hotspot start 6` writes a verbose hostapd log to `/var/log/rtw89-hotspot.log`.

## Configuration

`/etc/rtw89-hotspot.conf` (see [hotspot.conf.example](hotspot.conf.example)). Environment variables override it: `sudo CHANNEL_5G=149 rtw89-hotspot start 5`.

| Setting | Default | Notes |
|---|---|---|
| `COUNTRY` | *(required)* | Two-letter code; decides legal channels and power |
| `SSID` / `PASSPHRASE` | `MyHotspot` / generated | Or `PASSPHRASE_FILE`, or `NM_PROFILE` to reuse a NetworkManager hotspot password |
| `SECURITY` | `wpa2` | `wpa2`, `wpa2-wpa3`, `wpa3` (6 GHz is always WPA3) |
| `BAND` | `5` | Band used by `start` without an argument and by the systemd service |
| `CHANNEL_2G` / `WIDTH_2G` | `6` / `20` | 20 or 40 |
| `CHANNEL_5G` / `WIDTH_5G` | `36` / `80` | 20, 40 or 80; non-radar channels only |
| `CHANNEL_6G` / `WIDTH_6G` | `37` / `160` | 20–160; channels 5, 21, 37, 53… are the ones phones scan first |
| `WIFI6` | `auto` | `auto`, `on`, `off` |
| `TXPOWER_DBM` | *(driver max)* | Clamped by the kernel to the legal limit |
| `AP_ISOLATE` / `HIDDEN` | `0` / `0` | Client isolation, hidden SSID |
| `SUBNET` / `DNS` / `UPLINK` | `10.42.0` / `1.1.1.1,8.8.8.8` / auto | Hotspot network and internet uplink |

## How it works

```mermaid
flowchart LR
  P[Phones / laptops] -- "Wi-Fi 2.4 / 5 / 6 GHz<br/>WPA2 or WPA3" --> H["hostapd<br/>(AP on wlpXsY)"]
  H --> D["dnsmasq<br/>DHCP 10.42.0.x"]
  H --> N["iptables NAT<br/>MASQUERADE"]
  N --> U["Uplink<br/>Ethernet / USB tether"] --> I((Internet))
```

1. Takes the Wi-Fi interface away from NetworkManager and sets the regulatory country (`iw reg set`).
2. Builds a hostapd config from the card's reported capabilities and your settings, then starts it. If that fails, it falls back to the next mode.
3. Gives the interface `10.42.0.1/24` and runs `dnsmasq` for DHCP only.
4. Turns on IP forwarding and adds NAT and forwarding rules, all tagged `rtw89-hotspot` so `stop` removes exactly those.

## Safety and legal

- **Set your real country.** Channels and power limits come from the kernel's wireless-regdb for that country. Setting a different country to get more channels or power is illegal in most places.
- The **6 GHz unlock patch** only changes Realtek's own table, for a country whose table entry is out of date. It can't enable anything your country's wireless-regdb entry forbids: those channels stay disabled.
- 6 GHz is **indoor-only** (low-power indoor rules) in most countries.
- The hotspot shares your internet with anyone who has the password. Use a strong one, `wpa2-wpa3` or `wpa3` where your devices support it, and `AP_ISOLATE=1` for guests.

## Troubleshooting

| Message | Cause | Fix |
|---|---|---|
| `Set COUNTRY ...` | No country configured | Set `COUNTRY=` in the config |
| `Channel N needs radar detection (DFS)` | rtw89 can't do radar detection as an AP | Use a channel `check` lists, e.g. 36 or 149 |
| `unknown configuration item 'ieee80211ax'` (in the log) | hostapd built without Wi-Fi 6 | `scripts/build-hostapd.sh` (otherwise it falls back to Wi-Fi 5) |
| `Beacon set failed: -95 (Operation not supported)` on 6 GHz | In-kernel rtw89 refuses 6 GHz AP mode | [docs/6GHZ-UNLOCK.md](docs/6GHZ-UNLOCK.md), step 2 |
| 6 GHz channels `disabled` with the new driver | Realtek's country table says 6 GHz is unavailable | `scripts/install-rtw89-driver.sh --country CC` |
| `driver does not support the configured HE 6 GHz Rx Antenna Pattern` | hostapd 2.11 default | Already handled (`he_6ghz_rx/tx_ant_pat=0`) |
| `Driver does not support unsolicited broadcast Probe Response` | Optional 6 GHz feature not in rtw89 | Already handled (not enabled) |
| 5 GHz AP fails with NetworkManager, works after `iw reg set` | Country falls back to "world" when Wi-Fi disconnects | The script sets the country itself; to keep it after reboot: `echo 'options cfg80211 ieee80211_regdom=XX' \| sudo tee /etc/modprobe.d/cfg80211-regdom.conf` |
| Clients connect but have no internet | Uplink not found, or another firewall | `rtw89-hotspot status` shows the uplink; set `UPLINK=` |
| DKMS build: `gcc-12: not found` | Kernel built with a newer gcc | `sudo apt install gcc-12` (`--deps` does this) |

## Uninstall

```bash
sudo ./install.sh --remove                    # script + service (keeps /etc/rtw89-hotspot.conf)
scripts/install-rtw89-driver.sh --uninstall   # back to the in-kernel driver, then reboot
sudo rm /usr/local/sbin/hostapd /usr/local/sbin/hostapd_cli   # self-built hostapd
```

## Credits

- [morrownr/rtw89](https://github.com/morrownr/rtw89): out-of-tree rtw89 driver that allows 6 GHz AP mode
- [hostapd](https://w1.fi/hostapd/) by Jouni Malinen and contributors
- The upstream Linux `rtw89` driver by Realtek

## License

MIT, see [LICENSE](LICENSE). The driver changes made by `scripts/patch-6ghz-country.sh` apply to GPL-2.0 driver code and are GPL-2.0, like the driver.
