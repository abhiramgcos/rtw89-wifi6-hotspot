#!/usr/bin/env bash
# Install rtw89-wifi6-hotspot system-wide:
#   /usr/local/sbin/rtw89-hotspot            the hotspot script
#   /etc/rtw89-hotspot.conf                  settings (only if it doesn't exist; root-only)
#   /etc/systemd/system/rtw89-hotspot.service optional start-at-boot service
#
# Usage: sudo ./install.sh            install / update
#        sudo ./install.sh --remove   uninstall (keeps /etc/rtw89-hotspot.conf)
#
# SPDX-License-Identifier: MIT

set -eu
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
[ "$(id -u)" -eq 0 ] || { echo "Run with sudo: sudo $0 $*" >&2; exit 1; }

if [ "${1:-}" = --remove ]; then
  systemctl disable --now rtw89-hotspot.service 2>/dev/null || true
  /usr/local/sbin/rtw89-hotspot stop 2>/dev/null || true
  rm -fv /usr/local/sbin/rtw89-hotspot /etc/systemd/system/rtw89-hotspot.service
  systemctl daemon-reload
  echo "✓ Removed. Settings kept in /etc/rtw89-hotspot.conf"
  exit 0
fi

install -m 755 "$HERE/hotspot.sh" /usr/local/sbin/rtw89-hotspot
if [ ! -e /etc/rtw89-hotspot.conf ]; then
  install -m 600 "$HERE/hotspot.conf.example" /etc/rtw89-hotspot.conf
  echo "✓ Created /etc/rtw89-hotspot.conf — set COUNTRY (and SSID/PASSPHRASE) in it."
else
  echo "• Kept existing /etc/rtw89-hotspot.conf"
fi
install -m 644 "$HERE/systemd/rtw89-hotspot.service" /etc/systemd/system/rtw89-hotspot.service
systemctl daemon-reload

cat <<'EOF'
✓ Installed.

  sudo nano /etc/rtw89-hotspot.conf      # set COUNTRY, SSID, PASSPHRASE
  rtw89-hotspot check                    # see what your card and country allow
  sudo rtw89-hotspot start 5             # or 2 / 6
  sudo systemctl enable rtw89-hotspot    # optional: start at boot (uses BAND from the config)
EOF
