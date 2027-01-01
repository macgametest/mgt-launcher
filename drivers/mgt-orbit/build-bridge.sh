#!/bin/zsh
# Builds ksabridge (bridge/): a Wine builtin module whose Windows half (ARM64X, so x64 games under FEX load it) Kitten
# Space Agency's add-on (addon/) calls, and whose Mac half calls MGT Orbit. Uses the one Wine's build
# tree (runtime/wine/build.sh), as Mullion's winemetal does. Output: out/<target>/mgt-orbit-bridge/{aarch64-windows/
# ksabridge.dll, aarch64-unix/ksabridge.so}, the layout of a folder Wine is given in its DLL path (the KSA profile does
# that for this game only).
set -euo pipefail
source "${0:A:h}/../common.sh"
need_wine_build
WINE_BUILD="$WINE_STAGE/wine-build"
TC="$MGT_TOOLCHAIN/llvm-mingw/bin"
SRC="$MGT_ROOT/drivers/mgt-orbit/bridge"
OUT="$MGT_OUT/mgt-orbit-bridge"
rm -rf "$OUT"
mkdir -p "$OUT/aarch64-windows" "$OUT/aarch64-unix"

# The Windows half: ARM64X, with Wine's winecrt0 (unix call set-up) and ntdll
"$TC/arm64ec-w64-mingw32-gcc" -marm64x -O2 -Wall "$PATHMAP" -shared -o "$OUT/aarch64-windows/ksabridge.dll" "$SRC/ksabridge.c" "$SRC/ksabridge.def" \
  -Wl,--file-alignment=4096 -Wl,--allow-multiple-definition -static \
  "$WINE_BUILD/libs/winecrt0/aarch64-windows/libwinecrt0.a" "$WINE_BUILD/dlls/ntdll/aarch64-windows/libntdll.a" \
  -lkernel32
# Marks it as a Wine builtin, so Wine loads its Mac half
"$WINE_BUILD/tools/winebuild/winebuild" --builtin "$OUT/aarch64-windows/ksabridge.dll"

# The Mac half
/usr/bin/clang -O2 -Wall "$PATHMAP" -arch arm64 -mmacosx-version-min=13.0 -shared -o "$OUT/aarch64-unix/ksabridge.so" "$SRC/ksabridge_unix.c" \
  -Wl,-install_name,@rpath/ksabridge.so -undefined dynamic_lookup
codesign --force --sign - "$OUT/aarch64-unix/ksabridge.so" 2>/dev/null
no_paths "$OUT"
echo "Built $OUT/aarch64-windows/ksabridge.dll and aarch64-unix/ksabridge.so"
