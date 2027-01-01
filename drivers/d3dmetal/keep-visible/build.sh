#!/bin/zsh
# Builds our dxgi.dll (keepvisible.c: what it does and why) for the games whose profile asks for it, on D3DMetal:
#   build.sh <output folder>      writes <output folder>/aarch64-windows/dxgi.dll
# An ARM64X module with Wine's builtin mark, as the drivers' own DLLs have: launch.py names the output folder in that game's
# MGT_DLL_LAYERS (dxgi.dll=<folder>, Wine patch mgt/0117), so Wine takes it as dxgi.dll there and nowhere else.
set -euo pipefail
HERE="${0:A:h}"
source "${HERE:h:h:h}/paths.sh"
BIN="$MGT_TOOLCHAIN/llvm-mingw/bin"
folder="${1:?usage: build.sh <output folder>}"
out="$folder/aarch64-windows/dxgi.dll"
mkdir -p "${out:h}"
"$BIN/arm64ec-w64-mingw32-gcc" -marm64x -O2 -s -shared -nostartfiles -Wall -Werror "-ffile-prefix-map=$MGT_ROOT=." \
  -Wl,--no-insert-timestamp -o "$out" "$HERE/keepvisible.c" "$HERE/dxgi.def" -lkernel32 -luser32 -ldxguid
# Wine's builtin mark: "Wine builtin DLL" in the 32 bytes after the DOS header, as winebuild writes it. The PE header
# must start after them.
python3 -I -B - "$out" <<'PY'
import struct, sys
path = sys.argv[1]
data = bytearray(open(path, "rb").read())
if data[:2] != b"MZ" or struct.unpack_from("<I", data, 0x3C)[0] < 0x60:
    sys.exit(f"{path}: no room for Wine's builtin mark")
data[0x40:0x60] = b"Wine builtin DLL".ljust(32, b"\0")
open(path, "wb").write(data)
PY
info="$("$BIN/llvm-readobj" --file-headers --coff-load-config --coff-imports --coff-exports "$out")"
grep -q "IMAGE_FILE_MACHINE_ARM64X" <<< "$info" && grep -q "IMAGE_FILE_MACHINE_ARM64EC" <<< "$info" \
  && grep -qE "CHPEMetadataPointer: 0x[0-9A-F]*[1-9A-F]" <<< "$info" || { echo "$out is not ARM64X" >&2; exit 1; }
# Each export once in both views (ARM64 and x64), under its number.
exports="$("$BIN/llvm-readobj" --coff-exports "$out" | grep -E "Ordinal|Name:" | paste - - | awk '$4 {print $2, $4}' | sort | uniq -c | awk '{print $1, $2, $3}')"
[[ "$exports" == $'2 1 CreateDXGIFactory\n2 2 CreateDXGIFactory1\n2 3 CreateDXGIFactory2\n2 4 DXGID3D10CreateDevice\n2 5 DXGID3D10RegisterLayers\n2 6 DXGIGetDebugInterface1\n2 7 DXGIDeclareAdapterRemovalSupport' ]] \
  || { echo "$out: not the seven exports in both views:"$'\n'"$exports" >&2; exit 1; }
others="$(grep -A1 "^ *Import {" <<< "$info" | grep "Name:" | grep -viE "kernel32|user32" || true)"
[[ -z "$others" ]] || { echo "$out imports more than kernel32 and user32: $others" >&2; exit 1; }
