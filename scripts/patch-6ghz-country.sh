#!/usr/bin/env bash
# Enable the 6 GHz band for one country in the rtw89 driver (morrownr/rtw89 tree).
#
# Realtek's regulatory table marks 6 GHz as "N/A" for countries whose rules were
# not yet in their table when the firmware was made. The driver then disables
# every 6 GHz channel, even where 6 GHz is legal. This patch switches one
# country's 6 GHz entry to a real Realtek power-limit rule (ETSI by default),
# in both the built-in table (regd.c) and the table loaded from firmware (fw.c).
#
# It cannot unlock anything your country forbids: the kernel's wireless-regdb
# still decides which 6 GHz channels and how much power are allowed. Check
# `iw reg get` after `iw reg set XX`: if your country has no 59xx-64xx MHz rule
# there, the channels stay disabled no matter what this patch does.
#
# Usage: scripts/patch-6ghz-country.sh <CC> <path-to-rtw89-source> [ETSI|FCC|...]
#   e.g. scripts/patch-6ghz-country.sh IN ~/src/rtw89
#
# SPDX-License-Identifier: MIT (the resulting driver changes are GPL-2.0, like the driver)

set -eu

CC=${1:-}; SRC=${2:-}; RULE=${3:-ETSI}
die() { echo "✗ $*" >&2; exit 1; }

[[ $CC =~ ^[A-Za-z]{2}$ ]] || die "Usage: $0 <country-code> <rtw89-source-dir> [rule]"
CC=${CC^^}; RULE=${RULE^^}
[ -f "$SRC/regd.c" ] && [ -f "$SRC/fw.c" ] || die "$SRC does not look like an rtw89 source tree (regd.c / fw.c missing)"
grep -q "RTW89_$RULE[[:space:]]*=" "$SRC/core.h" || die "Unknown rule RTW89_$RULE (see enum rtw89_regulation_type in core.h)"

MARK="local: enable 6 GHz for $CC"

# 1) built-in table, used when the firmware has no REGD element
if grep -q "COUNTRY_REGD(\"$CC\", [A-Z0-9_]*, [A-Z0-9_]*, RTW89_NA," "$SRC/regd.c"; then
  sed -i -E "s|(COUNTRY_REGD\\(\"$CC\", [A-Z0-9_]+, [A-Z0-9_]+, )RTW89_NA(, [^)]*\\),)|\\1RTW89_$RULE\\2 /* $MARK */|" "$SRC/regd.c"
  echo "✓ regd.c: $CC 6 GHz -> RTW89_$RULE"
elif grep -q "COUNTRY_REGD(\"$CC\"," "$SRC/regd.c"; then
  echo "• regd.c: $CC already has a 6 GHz rule, unchanged"
else
  echo "• regd.c: $CC not in the built-in table, unchanged"
fi

# 2) table from firmware (REGD element), which replaces the built-in one when present
if grep -q "$MARK" "$SRC/fw.c"; then
  echo "• fw.c: already patched for $CC"
else
  [ "$(grep -c 'elm_info->regd = p;' "$SRC/fw.c")" = 1 ] || die "fw.c layout changed: can't find a unique 'elm_info->regd = p;' anchor"
  C0=${CC:0:1}; C1=${CC:1:1}
  awk -v c0="$C0" -v c1="$C1" -v rule="RTW89_$RULE" -v mark="$MARK" -v cc="$CC" '
    /^\telm_info->regd = p;$/ {
      print "\t/* " mark " (firmware table says N/A) */"
      print "\tfor (i = 0; i < num_ents; i++) {"
      print "\t\tif (p->map[i].alpha2[0] == \x27" c0 "\x27 && p->map[i].alpha2[1] == \x27" c1 "\x27 &&"
      print "\t\t    p->map[i].txpwr_regd[RTW89_BAND_6G] == RTW89_NA) {"
      print "\t\t\tp->map[i].txpwr_regd[RTW89_BAND_6G] = " rule ";"
      print "\t\t\trtw89_info(rtwdev, \"regd: " cc " 6 GHz enabled (" rule ", local patch)\\n\");"
      print "\t\t}"
      print "\t}"
      print ""
    }
    { print }' "$SRC/fw.c" > "$SRC/fw.c.tmp" && mv "$SRC/fw.c.tmp" "$SRC/fw.c"
  echo "✓ fw.c: firmware table override for $CC added"
fi

echo
echo "Done. Rebuild and reinstall the driver, then check: sudo dmesg | grep 'local patch'"
