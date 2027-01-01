#!/bin/zsh
# Puts Wine Gecko into the Wine in MGT_WINE (share/wine/gecko), as Wine Mono is in share/wine/mono: Wine's mshtml
# (Internet Explorer's engine: res: links, web views, Game Explorer's game descriptions) finds it there through
# WINEDATADIR and installs nothing into the Windows setups. x86 for 32-bit programs, x86_64 for 64-bit Intel programs
# (ARM64EC, run by FEX); native ARM64 programs have no Gecko (none exists). assemble.sh runs this; it can also run alone
# on a finished Wine (it changes nothing else). The official packages, unmodified; licence: licenses/WineGecko-license.txt.
set -euo pipefail
source "${0:A:h:h:h}/paths.sh"
OUT="${MGT_WINE:?the Wine to work on}"
GECKO_VER=2.47.4
[[ -x "$OUT/bin/wine" ]] || { echo "No Wine in $OUT"; exit 1; }
for a in x86 x86_64; do mgt_verify "wine-gecko-$GECKO_VER-$a.tar.xz"; done
rm -rf "$OUT/share/wine/gecko"
mkdir -p "$OUT/share/wine/gecko"
for a in x86 x86_64; do tar -xf "$MGT_DL/wine-gecko-$GECKO_VER-$a.tar.xz" -C "$OUT/share/wine/gecko"; done
ls "$OUT/share/wine/gecko"
