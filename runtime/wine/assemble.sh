#!/bin/zsh
# Puts the shared libraries (runtime/libs/build.sh) and FEX's modules into the Wine in MGT_WINE.
# wine/build.sh runs this after the build; build-codecs.sh and sign.sh come next.
set -euo pipefail

source "${0:A:h:h:h}/paths.sh"
# MGT_WINE=<the Wine's folder>; wine/build.sh runs this with it.
WINE="${MGT_WINE:?the Wine to work on}"
OUT="$WINE"; ROOT="$MGT_ROOT"
# MGT_WINE_STAGE: the build's own folder, whose path must not be in the Wine either. MGT_FEX: the FEX that goes in.
V="${MGT_WINE_STAGE:?the stage the Wine was built in}"; FEX="${MGT_FEX:?the FEX output folder}"
[[ -x "$OUT/bin/wine" ]] || { echo "No Wine in $OUT (runtime/wine/build.sh)"; exit 1; }
cp -f "$MGT_BUILD"/stage/lib/*.dylib "$OUT/lib/"
cp -f "$FEX"/libarm64ecfex.dll "$FEX"/libwow64fex.dll "$OUT/lib/wine/aarch64-windows/"
# The table MTLd3D needs, filled by winemac.drv only for MTLd3D launches (patch 1009).
clang -arch arm64 -dynamiclib -O2 -mmacosx-version-min=15.0 "-ffile-prefix-map=$ROOT=." -install_name @rpath/mgt_macdrv_functions.so \
  -o "$OUT/lib/wine/aarch64-unix/mgt_macdrv_functions.so" "$ROOT/runtime/wine/src-extra/mgt_macdrv_functions.c"
# No file of the runtime carries the folder it was built in. The unix side is built with debug information, and the
# linker then lists every object file by its full path in the debug symbol table: that table goes (the Windows side
# has none and is never stripped). The generated headers name the .idl they come from: written relative.
# A Wine that installs its own loader bundle (11.23: wine.app) has its loader there; sign.sh signs it again.
for f in "$OUT"/bin/*(.N) "$OUT"/lib/wine/aarch64-unix/*(.N) "$OUT"/lib/wine/aarch64-unix/wine.app/Contents/MacOS/*(.N); do
  grep -q "^Mach-O" <<< "$(file -b "$f")" && strip -S "$f" 2>/dev/null
done
for root in "$V" "$ROOT"; do
  { grep -rlF "$root/" "$OUT/include" "$OUT/share" 2>/dev/null || true; } | while read -r f; do
    LC_ALL=C sed -i '' "s|$root/||g" "$f"
  done
done
leaks=$({ grep -rlaF -e "$V/" -e "$ROOT/" "$OUT" 2>/dev/null || true; })
if [[ -n "$leaks" ]]; then
  echo "these files of the runtime hold the build folder's path:" >&2; echo "$leaks" | head -20 >&2; exit 1
fi
# Wine Mono for .NET programs, as a shared runtime next to Wine: mscoree finds it in share/wine/mono
# and installs nothing into the Windows setups. The launcher turns mscoree on only for .NET exes. The arm64 package:
# ARM64 Wine's own mscoree (wineboot, 64-bit) looks for libmono-2.0-arm64.dll and otherwise offers a download; it also
# carries the x86 and x86_64 libraries for the programs themselves.
MONO_VER=11.3.0
MONO_TAR="$MGT_DL/wine-mono-$MONO_VER-arm64.tar.xz"
mgt_verify "${MONO_TAR:t}"
rm -rf "$OUT/share/wine/mono"
mkdir -p "$OUT/share/wine/mono"
tar -xf "$MONO_TAR" -C "$OUT/share/wine/mono"
"${0:A:h}/add-gecko.sh"
# Do not llvm-strip the Windows-side modules: stripped Wine DLLs no longer load (kernel32.dll c0000135).
# Debug info is to be left out at build time instead (CROSSCFLAGS without -g).
ls "$OUT/lib"/*.dylib "$OUT/lib/wine/aarch64-windows"/lib*fex.dll
