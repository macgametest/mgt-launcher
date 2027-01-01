#!/bin/zsh
# Builds our d3d12.dll (volumes.c: what it does and why) for the one game that asks for it on Apple's D3DMetal:
#   build.sh <output folder>      writes <output folder>/aarch64-windows/d3d12.dll
# An ARM64X module with Wine's builtin mark, as D3DMetal's own DLLs have: launch.py names the output folder in that game's
# MGT_DLL_LAYERS (d3d12.dll=<folder>, Wine patch mgt/0117), so Wine takes it as d3d12.dll there and nowhere else.
set -euo pipefail
HERE="${0:A:h}"
source "${HERE:h:h:h}/paths.sh"
BIN="$MGT_TOOLCHAIN/llvm-mingw/bin"
folder="${1:?usage: build.sh <output folder>}"
out="$folder/aarch64-windows/d3d12.dll"
mkdir -p "${out:h}"
"$BIN/arm64ec-w64-mingw32-gcc" -marm64x -O2 -s -shared -nostartfiles -Wall -Werror "-ffile-prefix-map=$MGT_ROOT=." \
  -Wl,--no-insert-timestamp -o "$out" "$HERE/volumes.c" "$HERE/d3d12.def" -lkernel32
# Wine's builtin mark: "Wine builtin DLL" in the 32 bytes after the DOS header, as winebuild writes it. The PE header
# must start after them.
python3 -I -B - "$out" <<'EOF'
import struct, sys
path = sys.argv[1]
data = bytearray(open(path, "rb").read())
if data[:2] != b"MZ" or struct.unpack_from("<I", data, 0x3C)[0] < 0x60:
    sys.exit(f"{path}: no room for Wine's builtin mark")
data[0x40:0x60] = b"Wine builtin DLL".ljust(32, b"\0")
open(path, "wb").write(data)
EOF
info="$("$BIN/llvm-readobj" --file-headers --coff-load-config --coff-imports --coff-exports "$out")"
grep -q "IMAGE_FILE_MACHINE_ARM64X" <<< "$info" && grep -q "IMAGE_FILE_MACHINE_ARM64EC" <<< "$info" \
  && grep -qE "CHPEMetadataPointer: 0x[0-9A-F]*[1-9A-F]" <<< "$info" || { echo "$out is not ARM64X" >&2; exit 1; }
# D3DMetal's d3d12.dll (Game Porting Toolkit 4.0) has these 12 exports, numbered 100-111 (d3d12.def); ours must have
# each of them under the same number in both views (ARM64 and x64): a program may ask by number.
exports="$("$BIN/llvm-readobj" --coff-exports "$out" | grep -E "Ordinal|Name:" | paste - - | awk '{print $2, $4}')"
[[ $(sort -u <<< "$exports" | wc -l) -eq 12 && $(wc -l <<< "$exports") -eq 24 ]] \
  || { echo "$out: the two views do not have the same 12 exports" >&2; exit 1; }
grep -vE '^[;L]|^EXPORTS' "$HERE/d3d12.def" | sed 's/=[^ ]*//; s/ @/ /' | while read -r name number; do
  grep -qx "$number $name" <<< "$exports" || { echo "$out does not export $name as number $number" >&2; exit 1; }
done
others="$(grep -A1 "^Import {" <<< "$info" | grep "Name:" | grep -viE "kernel32" || true)"
[[ -z "$others" ]] || { echo "$out imports more than kernel32: $others" >&2; exit 1; }
