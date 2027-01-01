#!/bin/zsh
# Makes Wine's 64-bit placeholder for modules that only drivers have (winemetal, winemetalgl, mtld3d):
#   build.sh <output .dll>...
# Wine finds such a module only when the setup's system32 holds a file of its name. x64 programs need an ARM64X file
# there, and our winebuild's --fake-module makes plain ARM64 ones (then 64-bit Mullion and OpenGL did not start,
# 2026-11-29). So this is an empty ARM64X module with Wine's "Wine placeholder DLL" mark: no driver code, no imports.
# The 32-bit placeholders come from winebuild (app/scripts/build_app.sh).
set -euo pipefail
HERE="${0:A:h}"
source "${HERE:h:h}/paths.sh"
BIN="$MGT_TOOLCHAIN/llvm-mingw/bin"
(( $# )) || { echo "usage: build.sh <output .dll>..." >&2; exit 1; }
for out in "$@"; do
  "$BIN/arm64ec-w64-mingw32-gcc" -marm64x -Os -s -shared -nostartfiles "-ffile-prefix-map=$MGT_ROOT=." \
    -Wl,--no-insert-timestamp -o "$out" "$HERE/placeholder.c"
  python3 -I -c 'import sys
f = open(sys.argv[1], "r+b"); f.seek(60); pe = int.from_bytes(f.read(4), "little")
assert pe >= 96, "no room for the mark"
f.seek(64); f.write(b"Wine placeholder DLL".ljust(32, b"\0"))' "$out"
  info="$("$BIN/llvm-readobj" --file-headers --coff-load-config --coff-imports "$out")"
  grep -q "IMAGE_FILE_MACHINE_ARM64X" <<< "$info" && grep -q "IMAGE_FILE_MACHINE_ARM64EC" <<< "$info" \
    && grep -qE "CHPEMetadataPointer: 0x[0-9A-F]*[1-9A-F]" <<< "$info" || { echo "$out is not ARM64X" >&2; exit 1; }
  if grep -q "^Import {" <<< "$info"; then echo "$out imports something" >&2; exit 1; fi
done
