#!/bin/zsh
# Apple's D3DMetal and CrossArchitecture (Game Porting Toolkit 4.0) into an app's resources:  stage.sh <Resources>
# No file of Apple's is changed or signed: the licence allows no changes, so they keep their bytes and Apple's
# signatures (build_app.sh and driver_signatures.py leave these folders out). Only the folders and links around them,
# sizes/, blocks/, volumes/, missing-query/, no-bridge/, keep-visible/ and card-cores/ are ours, and Wine finds a module by its file's name, so "nvngx-on-metalfx" and "libcrossarchitecture"
# lie here as nvngx and xtajit64. In every build. The licence allows passing on only for non-commercial
# purposes: the app stays free, and nothing in it is given for money or a donation.
#   graphics/d3dmetal                 Direct3D 10 to 12 and DXGI; nvext/: NGX and NVAPI (DLSS); sizes/, blocks/,
#                                     volumes/ (d3d12.dll), missing-query/, no-bridge/ (d3d11.dll), keep-visible/
#                                     (dxgi.dll) and card-cores/ (nvapi64.dll) are ours: Wine puts one in front of
#                                     D3DMetal's for one game (MGT_DLL_LAYERS, Wine patch mgt/0117)
#   translators/crossarchitecture     wine/ goes in front of a game's DLL path (launch.py apply_translator)
# Source: private/gptk/<version>/redist/lib, from the toolkit's disk image, with its SHA256SUMS (git-ignored).
set -euo pipefail
source "${0:A:h:h:h}/paths.sh"
RES="${1:?usage: stage.sh <the app's Resources folder>}"
VERSION="${MGT_GPTK:-4.0b4}"
FROM="$MGT_ROOT/private/gptk/$VERSION"
LIB="$FROM/redist/lib"
[[ -d "$LIB/external/D3DMetal.framework" && -f "$FROM/License.rtf" && -f "$FROM/SHA256SUMS" ]] \
  || { echo "Apple's Game Porting Toolkit $VERSION is not in private/gptk" >&2; exit 1; }
(cd "$FROM/redist" && shasum -a 256 --status -c "$FROM/SHA256SUMS") || { echo "private/gptk/$VERSION differs from its SHA256SUMS" >&2; exit 1; }
W64="$LIB/wine/aarch64-windows"

G="$RES/graphics/d3dmetal"; rm -rf "$G"
mkdir -p "$G/aarch64-windows" "$G/aarch64-unix" "$G/external" "$G/nvext/aarch64-windows" "$G/nvext/aarch64-unix"
for m in d3d10 d3d11 d3d12 d3d12core dxgi; do
  ditto "$W64/$m.dll" "$G/aarch64-windows/$m.dll"
  ln -s ../external/libd3dshared.dylib "$G/aarch64-unix/$m.so"
done
ditto "$LIB/external/libd3dshared.dylib" "$G/external/libd3dshared.dylib"
ditto "$LIB/external/D3DMetal.framework" "$G/external/D3DMetal.framework"
ditto "$W64/nvapi64.dll" "$G/nvext/aarch64-windows/nvapi64.dll"
ditto "$W64/nvngx-on-metalfx.dll" "$G/nvext/aarch64-windows/nvngx.dll"
for m in nvapi64 nvngx; do ln -s ../../external/libd3dshared.dylib "$G/nvext/aarch64-unix/$m.so"; done
print -r -- "D3DMetal $VERSION" > "$G/VERSION"
for d in sizes blocks volumes missing-query no-bridge keep-visible card-cores; do "$MGT_ROOT/drivers/d3dmetal/$d/build.sh" "$G/$d"; done

C="$RES/translators/crossarchitecture"; rm -rf "$C"
mkdir -p "$C/wine/aarch64-windows" "$C/wine/aarch64-unix" "$C/external"
# Under both names a setup can ask for (xtajit64.dll; libarm64ecfex.dll in older setups).
for n in xtajit64 libarm64ecfex; do
  ditto "$W64/libcrossarchitecture.dll" "$C/wine/aarch64-windows/$n.dll"
  ditto "$LIB/wine/aarch64-unix/libcrossarchitecture.so" "$C/wine/aarch64-unix/$n.so"
done
ditto "$LIB/external/CrossArchitecture.framework" "$C/external/CrossArchitecture.framework"
print -r -- "CrossArchitecture $VERSION" > "$C/VERSION"
for d in "$G" "$C"; do
  ditto "$FROM/License.rtf" "$d/LICENSE-Apple.rtf"
  ditto "$FROM/Acknowledgements.rtf" "$d/Acknowledgements.rtf"
done
for f in "$G/external/D3DMetal.framework" "$G/external/libd3dshared.dylib" "$C/external/CrossArchitecture.framework"; do
  codesign --verify --strict -R='anchor apple' "$f" || { echo "Apple's signature is not valid: ${f:t}" >&2; exit 1; }
done

# DLSS on D3DMetal: games check the signature of system32's nvngx.dll. What they find there is an empty placeholder of
# ours, signed with our own certificate, which a setup is told to trust (launch.py install_placeholder_core).
P="$RES/graphics/placeholders/dlss"; mkdir -p "$P"
NGX_KEY="$MGT_ROOT/private/signing/ngx/key.pem"; NGX_CERT="$MGT_ROOT/private/signing/ngx/cert.pem"
[[ -f "$NGX_KEY" && -f "$NGX_CERT" ]] || { echo "No NGX signing key: D3DMetal's DLSS needs the signed placeholder" >&2; exit 1; }
command -v osslsigncode >/dev/null || { echo "osslsigncode is not installed" >&2; exit 1; }
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
"$MGT_ROOT/drivers/placeholder/build.sh" "$T/nvngx.dll"
rm -f "$P/nvngx.dll"
osslsigncode sign -certs "$NGX_CERT" -key "$NGX_KEY" -n "MGT Launcher NGX" -h sha256 -in "$T/nvngx.dll" -out "$P/nvngx.dll" >/dev/null
osslsigncode verify -CAfile "$NGX_CERT" -in "$P/nvngx.dll" >/dev/null
openssl x509 -in "$NGX_CERT" -outform der -out "$P/ngx-certificate.der"
echo "D3DMetal and CrossArchitecture $VERSION in ${RES:h:h:t}"
