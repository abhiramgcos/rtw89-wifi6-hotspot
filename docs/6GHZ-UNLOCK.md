# Unlocking a 6 GHz (Wi-Fi 6E) hotspot on Realtek rtw89 cards

This walks through getting a **160 MHz Wi-Fi 6E access point on 6 GHz** from a laptop with a Realtek Wi-Fi 6E card (for example the RTL8852CE). It was worked out on an ASUS TUF Gaming F16 running Ubuntu 22.04 with kernel 6.8, where it ended with:

```text
channel 37 (6135 MHz), width: 160 MHz, center1: 6185 MHz
txpower 24.00 dBm
```

> **Before you start:** 6 GHz has to be legal where you are, usually indoor-only and low-power. Check `iw reg get` after `sudo iw reg set XX` with your country code: you need a rule covering 59xx–64xx MHz. If your country has none, stop here: nothing below will (or should) change that.

## Why it doesn't work by default

Three separate things block a 6 GHz hotspot, and each one fails with a different error:

| # | Layer | What blocks it | Symptom |
|---|---|---|---|
| 1 | hostapd | The distro build lacks `CONFIG_IEEE80211AX`, and 6 GHz requires Wi-Fi 6 | `unknown configuration item 'ieee80211ax'` |
| 2 | Kernel driver | In-kernel `rtw89_ops_start_ap()` returns `-EOPNOTSUPP` for any 6 GHz channel | `nl80211: Beacon set failed: -95 (Operation not supported)` |
| 3 | Realtek country table | Some countries (e.g. India) have their 6 GHz rule set to `RTW89_NA`, so the driver disables every 6 GHz channel | `iw phy` lists 6 GHz channels as `(disabled)` once you use the newer driver |

Layer 3 has a catch: newer firmware (`rtw8852c_fw-2.bin`) contains its **own** country table (a "REGD element"), and the driver uses it instead of the one compiled into `regd.c`. Patching only `regd.c` therefore changes nothing. The firmware table has to be overridden as it loads, in `fw.c`. You can see the firmware table being used in `dmesg`:

```text
rtw89_8852ce_git 0000:6c:00.0: Firmware element REGD version: 00 49 00 3c
```

## Step 1: hostapd with Wi-Fi 6 and WPA3

```bash
scripts/build-hostapd.sh --deps
```

This downloads `hostapd-2.11.tar.gz` from w1.fi and checks its GPG signature against the maintainer's pinned key (`EC4A A0A9 91A5 F246 4582 D52D 2B6E F432 EFC8 95FA`). It then builds with `CONFIG_IEEE80211AX`, `CONFIG_SAE` and `CONFIG_DEBUG_FILE` and installs to `/usr/local/sbin`. Your distro's hostapd stays where it is.

Check:

```bash
rtw89-hotspot check | grep hostapd
# ✓ hostapd: /usr/local/sbin/hostapd (v2.11) — Wi-Fi 6: yes, WPA3: yes
```

This step alone already upgrades your 2.4 and 5 GHz hotspots to Wi-Fi 6.

## Step 2: a driver that allows 6 GHz AP mode

[morrownr/rtw89](https://github.com/morrownr/rtw89) is a maintained out-of-tree copy of the latest rtw89 driver. It comments out the 6 GHz check in `rtw89_ops_start_ap()` (the commit is titled "Temporarily enable AP mode in the 6 GHz band"). It supports kernels 6.6 and newer.

If 6 GHz is already enabled for your country in Realtek's table, install it as it is:

```bash
scripts/install-rtw89-driver.sh --deps
```

If your country's 6 GHz entry is `RTW89_NA` (step 3), add `--country` and the installer patches it in the same run:

```bash
scripts/install-rtw89-driver.sh --deps --country IN
```

What the installer does:

1. Checks for kernel ≥ 6.6, kernel headers, DKMS, and **the compiler your kernel was built with**. Ubuntu 22.04's HWE kernel is built with gcc-12 while the default is gcc-11, and DKMS fails with `gcc-12: not found` without it. `--deps` installs it.
2. Clones the driver into `~/.cache/rtw89-hotspot/rtw89` and, with `--country`, applies the patch from step 3.
3. Builds and installs it with DKMS, so it's rebuilt automatically on kernel updates.
4. Installs the newer firmware (`make install_fw`, which adds files and keeps the existing ones).
5. Copies `rtw89.conf` to `/etc/modprobe.d/`, which blacklists the in-kernel `rtw89_*` modules.

If **Secure Boot** is on, it also tells you how to enroll the DKMS signing key with `mokutil`.

Reboot, then confirm the new driver is loaded (module names end in `_git`):

```bash
lsmod | grep -E '^rtw89'
# rtw89_8852ce_git ...
```

## Step 3: the country table (only if 6 GHz shows as disabled)

```bash
iw phy phy0 info | grep -E '\* 6(135|175|215) MHz'
#   * 6135 MHz [37] (disabled)     <- blocked by Realtek's table
#   * 6135 MHz [37] (24.0 dBm)     <- good
```

If they're disabled, `scripts/patch-6ghz-country.sh` (run by `--country` above) makes two changes in the driver source:

**`regd.c`**, the built-in table:

```diff
-	COUNTRY_REGD("IN", RTW89_ETSI, RTW89_ETSI, RTW89_NA, 0x0),
+	COUNTRY_REGD("IN", RTW89_ETSI, RTW89_ETSI, RTW89_ETSI, 0x0), /* local: enable 6 GHz for IN */
```

**`fw.c`**, the firmware table, in `rtw89_recognize_regd_from_elm()` right before `elm_info->regd = p;`:

```c
	/* local: enable 6 GHz for IN (firmware table says N/A) */
	for (i = 0; i < num_ents; i++) {
		if (p->map[i].alpha2[0] == 'I' && p->map[i].alpha2[1] == 'N' &&
		    p->map[i].txpwr_regd[RTW89_BAND_6G] == RTW89_NA) {
			p->map[i].txpwr_regd[RTW89_BAND_6G] = RTW89_ETSI;
			rtw89_info(rtwdev, "regd: IN 6 GHz enabled (RTW89_ETSI, local patch)\n");
		}
	}
```

`RTW89_ETSI` selects Realtek's ETSI 6 GHz power-limit table, the low-power indoor table its neighbours (Bangladesh, Indonesia, Pakistan, Singapore) already use. The kernel's wireless-regdb still caps power and channels for your country on top of that. For India that's 24 dBm, 5925–6425 MHz, indoor only. A different rule can be given as the third argument (`FCC`, `MKK`, ...) if it fits your country better.

To patch by hand instead:

```bash
scripts/patch-6ghz-country.sh IN ~/.cache/rtw89-hotspot/rtw89
```

After the next driver load:

```bash
sudo dmesg | grep 'local patch'
# rtw89_8852ce_git 0000:6c:00.0: regd: IN 6 GHz enabled (RTW89_ETSI, local patch)
```

**Reloading without a reboot** (stop the hotspot first):

```bash
sudo modprobe -r rtw89_8852ce_git rtw89_8852c_git rtw89_pci_git rtw89_core_git
sudo modprobe rtw89_8852ce_git
```

## Step 4: start it

```bash
rtw89-hotspot check          # 6 GHz: Wi-Fi 6 AP: yes, channels 1 5 9 ... listed
sudo rtw89-hotspot start 6
```

The 6 GHz config hostapd gets (from `rtw89-hotspot print-config 6`):

```ini
hw_mode=a
op_class=134                 # 160 MHz
channel=37
ieee80211ax=1
he_oper_chwidth=2
he_oper_centr_freq_seg0_idx=47
he_6ghz_reg_pwr_type=0       # low-power indoor
he_6ghz_rx_ant_pat=0         # rtw89 doesn't advertise these; hostapd 2.11 defaults to 1 and refuses to start
he_6ghz_tx_ant_pat=0
wpa_key_mgmt=SAE             # 6 GHz is WPA3-only
ieee80211w=2
sae_pwe=1                    # hash-to-element, required on 6 GHz
```

Two more 6 GHz problems you may hit, both already handled in the script:

- `The driver does not support the configured HE 6 GHz Rx Antenna Pattern`: fixed by the two `*_ant_pat=0` lines.
- `Driver does not support unsolicited broadcast Probe Response frame transmission`: rtw89 doesn't support it, so `unsol_bcast_probe_resp_interval` isn't set. Clients still find the network, because channel 37 is one of the 6 GHz channels they scan first.

## Clients

- Only Wi-Fi 6E devices can see a 6 GHz network, and they must support WPA3.
- Phone firmware often keeps 6 GHz switched off in countries that opened the band recently, even when the hardware supports it.
- Range is shorter than on 5 GHz (24 dBm, and walls absorb more). It's best for the same room or the next room. For range, use `start 5`.

## Keeping it working

- **Kernel updates:** DKMS rebuilds from `/usr/src/rtw89-<version>`, which already contains the patch.
- **Driver updates:** re-run `scripts/install-rtw89-driver.sh --country XX`. It pulls the latest code and re-applies the patch.
- **Going back:** `scripts/install-rtw89-driver.sh --uninstall && sudo reboot`.
