#!/bin/zsh
# Builds Kitten Space Agency's FEX: the one Wine's FEX (runtime/fex/build.sh) plus ksa/patches, the x64 module only, as
#   out/<target>/fex-ksa/libarm64ecfex-ksa.dll   and   BASE.txt
# BASE.txt holds the sha256 of the libarm64ecfex.dll this was built beside: the launcher's engine uses the KSA file only
# in a Wine whose own libarm64ecfex.dll has that sha256 (MGT_SETUP_FEX), so a Wine with another FEX never gets it.
# It is not part of the app: on purpose it has never been built for the one Wine (only if a run of the game stalls).
set -euo pipefail
source "${0:A:h:h:h:h}/paths.sh"
OUT="$MGT_OUT/fex-ksa"; BASE_DLL="$MGT_OUT/fex/libarm64ecfex.dll"
[[ -f "$BASE_DLL" ]] || { echo "Build the one Wine's FEX first (runtime/fex/build.sh)" >&2; exit 1; }
MGT_FEX_NAME=fex-ksa MGT_FEX_EXTRA_PATCHES=ksa/patches MGT_FEX_ONLY=arm64ec "$MGT_ROOT/runtime/fex/build.sh" > /dev/null
[[ -f "$OUT/libarm64ecfex-ksa.dll" ]] || { echo "libarm64ecfex-ksa.dll was not made" >&2; exit 1; }
# The name inside the file must be its own, or Wine maps the Wine's libarm64ecfex.dll instead (patch 0002).
grep -q "DLL name: libarm64ecfex-ksa.dll" <<< "$("$MGT_TOOLCHAIN/llvm-mingw/bin/llvm-objdump" -p "$OUT/libarm64ecfex-ksa.dll")" \
  || { echo "The library's inside name is not libarm64ecfex-ksa.dll." >&2; exit 1; }
shasum -a 256 "$BASE_DLL" | cut -d' ' -f1 > "$OUT/BASE.txt"
shasum -a 256 "$OUT/libarm64ecfex-ksa.dll" "$BASE_DLL" | cut -c1-16,65- | sed "s#$MGT_ROOT/##"
