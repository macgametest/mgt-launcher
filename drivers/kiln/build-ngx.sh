#!/bin/zsh
# Builds Kiln's DLSS parts (ngx/), run by build.sh after the driver (MGT_WITHOUT_DLSS=1 leaves them out):
# - its own NGX core, nvngx.dll: what a Vulkan game's NGX library loads to run DLSS, here on MetalFX through
#   Kiln's VK_NVX_binary_import (src/metalfx.m). NGX loads a core only when its signature chains to a root the
#   Wine setup trusts: it is signed with our NGX certificate (private/signing/ngx, as Mullion's core), whose public half
#   is shipped beside it for the launcher to trust in the setup.
# - its own NVAPI, nvapi64.dll (a Wine builtin): the NVIDIA card's answers a game asks for before it offers DLSS.
# Both ARM64X (an x64 game under FEX calls them directly), with no Wine code of their own; winebuild only marks NVAPI as
# a builtin, so Wine loads it from the folder the launcher adds for a game with DLSS on.
# Output: out/<target>/kiln/nvext/ (aarch64-windows/nvapi64.dll, core/nvngx.dll, ngx-certificate.der, licence).
set -euo pipefail
source "${0:A:h}/common.sh"
vkh_source
need_wine_build
TC="$MGT_TOOLCHAIN/llvm-mingw/bin"
NVAPI_H="$MGT_SRC/mullion/external/nvapi"     # NVIDIA's NVAPI headers (MIT, R570), as Mullion's source keeps them
NGX_KEY="$MGT_ROOT/private/signing/ngx/key.pem"; NGX_CERT="$MGT_ROOT/private/signing/ngx/cert.pem"
[[ -f "$NGX_KEY" && -f "$NGX_CERT" ]] || { echo "No NGX signing key in private/signing/ngx (MGT_WITHOUT_DLSS=1 builds without DLSS)" >&2; exit 1; }
command -v osslsigncode >/dev/null || { echo "osslsigncode is not installed (MGT_WITHOUT_DLSS=1 builds without DLSS)" >&2; exit 1; }
[[ -f "$NVAPI_H/nvapi.h" && -f "$NVAPI_H/nvapi_interface.h" ]] || { echo "NVIDIA's NVAPI headers are missing: $NVAPI_H" >&2; exit 1; }
SRC="$IDM_HERE/ngx"
OUT="${KILN_OUT:-$MGT_OUT/kiln}/nvext"
W="$IDM_WORK/ngx"
rm -rf "$OUT" "$W"; mkdir -p "$OUT/aarch64-windows" "$OUT/core" "$W"
CC=("$TC/arm64ec-w64-mingw32-gcc" -marm64x -O2 -Wall -Werror "$PATHMAP" -shared -Wl,--file-alignment=4096)

"${CC[@]}" -I"$VKH_SRC/include" -o "$W/nvngx.dll" "$SRC/nvngx.c" -lkernel32
osslsigncode sign -certs "$NGX_CERT" -key "$NGX_KEY" -n "MGT Launcher NGX" -h sha256 -in "$W/nvngx.dll" -out "$OUT/core/nvngx.dll" >/dev/null
osslsigncode verify -CAfile "$NGX_CERT" -in "$OUT/core/nvngx.dll" >/dev/null
openssl x509 -in "$NGX_CERT" -outform der -out "$OUT/ngx-certificate.der"

"${CC[@]}" -I"$NVAPI_H" -o "$OUT/aarch64-windows/nvapi64.dll" "$SRC/nvapi.c" -lkernel32
"$WINE_STAGE/wine-build/tools/winebuild/winebuild" --builtin "$OUT/aarch64-windows/nvapi64.dll"

cp "$NVAPI_H/License.txt" "$OUT/LICENSE-NVAPI.txt"
no_paths "$OUT"
echo "Built $OUT: core/nvngx.dll (signed), aarch64-windows/nvapi64.dll, ngx-certificate.der"
