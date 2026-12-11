#!/usr/bin/env bash
# Install morrownr's out-of-tree rtw89 driver with DKMS, optionally with
# 6 GHz enabled for your country. Needed only for a 6 GHz hotspot:
# 2.4 and 5 GHz hotspots work with the in-kernel rtw89 driver.
#
# Why: the in-kernel rtw89 driver refuses to start an AP on 6 GHz
# (rtw89_ops_start_ap returns -EOPNOTSUPP). morrownr/rtw89 lifts that block.
#
# Usage:
#   scripts/install-rtw89-driver.sh [--country CC] [--dir DIR] [--deps]
#   scripts/install-rtw89-driver.sh --uninstall [--dir DIR]
#
#   --country CC  also apply scripts/patch-6ghz-country.sh for CC (e.g. IN)
#   --dir DIR     where to clone the driver (default ~/.cache/rtw89-hotspot/rtw89)
#   --deps        install the kernel's compiler (gcc-NN) with apt if missing
#
# SPDX-License-Identifier: MIT

set -eu

REPO=https://github.com/morrownr/rtw89
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
DIR=${XDG_CACHE_HOME:-$HOME/.cache}/rtw89-hotspot/rtw89
CC=; DEPS=0; UNINSTALL=0

while [ $# -gt 0 ]; do
  case $1 in
    --country) CC=$2; shift ;;
    --dir) DIR=$2; shift ;;
    --deps) DEPS=1 ;;
    --uninstall) UNINSTALL=1 ;;
    -h|--help) sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option $1" >&2; exit 1 ;;
  esac
  shift
done

say() { printf '\n\033[1m== %s\033[0m\n' "$*"; }
die() { echo "✗ $*" >&2; exit 1; }
KVER=$(uname -r)

if [ "$UNINSTALL" = 1 ]; then
  say "Removing the DKMS rtw89 driver"
  for v in $(dkms status rtw89 2>/dev/null | grep -oE 'rtw89/[^,:]+' | sort -u); do
    sudo dkms remove "$v" --all
  done
  sudo rm -fv /etc/modprobe.d/rtw89.conf
  sudo depmod -a
  echo "✓ Done. Reboot to go back to the in-kernel driver."
  exit 0
fi

say "Checking the system"
for t in git make dkms; do command -v $t >/dev/null || die "missing $t: sudo apt install git make dkms"; done
[ -d "/lib/modules/$KVER/build" ] || die "kernel headers missing: sudo apt install linux-headers-$KVER"
MAJ=${KVER%%.*}; MIN=${KVER#*.}; MIN=${MIN%%.*}
{ [ "$MAJ" -gt 6 ] || { [ "$MAJ" = 6 ] && [ "$MIN" -ge 6 ]; }; } || die "kernel $KVER is too old (needs 6.6+)"
echo "✓ kernel $KVER with headers"

# The module must be built with the same compiler major version as the kernel.
KCC=$(grep -m1 -oE 'gcc-[0-9]+' "/lib/modules/$KVER/build/include/config/auto.conf" 2>/dev/null || true)
if [ -n "$KCC" ] && ! command -v "$KCC" >/dev/null && ! command -v "x86_64-linux-gnu-$KCC" >/dev/null; then
  if [ "$DEPS" = 1 ]; then sudo apt-get install -y "$KCC"
  else die "the kernel was built with $KCC, which is not installed: sudo apt install $KCC (or use --deps)"; fi
fi
[ -n "$KCC" ] && echo "✓ compiler $KCC available"

if command -v mokutil >/dev/null && mokutil --sb-state 2>/dev/null | grep -q enabled; then
  echo "! Secure Boot is ON: after install, enroll the DKMS key and reboot:"
  echo "    sudo mokutil --import /var/lib/shim-signed/mok/MOK.der   (Ubuntu)"
  echo "    sudo mokutil --import /var/lib/dkms/mok.pub              (others)"
fi

say "Getting the driver source"
if [ -d "$DIR/.git" ]; then
  git -C "$DIR" fetch --depth 1 origin && git -C "$DIR" reset --hard origin/HEAD
else
  mkdir -p "$(dirname "$DIR")"; git clone --depth 1 "$REPO" "$DIR"
fi
echo "✓ $(git -C "$DIR" log -1 --format='%h %cd %s' --date=short)"

if [ -n "$CC" ]; then
  say "Enabling 6 GHz for $CC"
  "$HERE/patch-6ghz-country.sh" "$CC" "$DIR"
fi

VER=$(sed -n 's/^PACKAGE_VERSION="\(.*\)"/\1/p' "$DIR/dkms.conf")
[ -n "$VER" ] || die "can't read PACKAGE_VERSION from dkms.conf"

say "Building and installing rtw89/$VER with DKMS (needs sudo)"
dkms status "rtw89/$VER" 2>/dev/null | grep -q . && sudo dkms remove "rtw89/$VER" --all
sudo rm -rf "/usr/src/rtw89-$VER"
sudo cp -r "$DIR" "/usr/src/rtw89-$VER"
sudo rm -rf "/usr/src/rtw89-$VER/.git"
sudo dkms add "rtw89/$VER"
sudo dkms install "rtw89/$VER"

say "Installing firmware and blacklisting the in-kernel rtw89 modules"
sudo make -C "$DIR" install_fw
sudo cp -v "$DIR/rtw89.conf" /etc/modprobe.d/rtw89.conf
dkms status rtw89

cat <<EOF

✓ Installed. Reboot, then check:
    lsmod | grep rtw89_.*_git
$( [ -n "$CC" ] && echo "    sudo dmesg | grep 'local patch'" )
    ./hotspot.sh check

To undo: $0 --uninstall && sudo reboot
EOF
