#!/bin/zsh
# Builds Mullion (dttdrv/mullion, Direct3D 10-12 on Metal) with our patches/*.patch, into out/<target>/mullion: 64-bit
# (ARM64X) with Direct3D 12 and DLSS, and the 32-bit part (Direct3D 10/11). Needs llvm15/ and the one Wine's build.
# DLSS: NGX loads Mullion's nvngx.dll only when it is signed to a root the prefix trusts, and Mullion's DXGI trusts the
# certificate built into it. Mullion's own key is its CI secret, so the build puts our certificate in its place
# (private/signing/ngx). Without the key or osslsigncode it stops; MGT_WITHOUT_DLSS=1 builds it without DLSS.
set -euo pipefail
source "${0:A:h:h}/common.sh"
MULLION_TAG=v0.5-alpha.4+481                               # main of 2026-12-01 20:16: 481 commits past the tag
MULLION_REV=2f023cc057460508138798cd63eec193b70571f5
# Another Mullion beside this one (debug builds only: a newer upstream being tried, or an older Mullion kept to compare):
# MGT_MULLION_NAME=mullion-<name> takes its version from drivers/<name>/version.sh (MULLION_TAG, MULLION_REV) and its
# patches and saved-shaders decision from drivers/<name>, and has its own source, build and output folders. Without the
# name nothing changes here. version.sh may also set MULLION_32BIT=0 (upstream without a 32-bit part), LLVM_PREFIX
# (another LLVM than llvm15/) and MULLION_CLANG (the folder of the clang for the Mac side; default: Xcode's).
MULLION_32BIT=1; MULLION_CLANG=""
NAME="${MGT_MULLION_NAME:-mullion}"; D="${0:A:h:h}/$NAME"
if [[ "$NAME" != mullion ]]; then
  [[ "$NAME" =~ '^mullion-[a-z0-9-]+$' && -f "$D/version.sh" ]] || { echo "MGT_MULLION_NAME must be mullion-<name>, with drivers/$NAME/version.sh" >&2; exit 1; }
  source "$D/version.sh"
fi
NGX_KEY="$MGT_ROOT/private/signing/ngx/key.pem"; NGX_CERT="$MGT_ROOT/private/signing/ngx/cert.pem"
W="$MGT_BUILD/$NAME"; b="$W/build"; b32="$W/build-win32"; r="$MGT_OUT/$NAME"
nvext=true
if [[ "${MGT_WITHOUT_DLSS:-0}" == 1 ]]; then nvext=false
else
  [[ -f "$NGX_KEY" && -f "$NGX_CERT" ]] || { echo "No NGX signing key in private/signing/ngx (MGT_WITHOUT_DLSS=1 builds without DLSS)" >&2; exit 1; }
  command -v osslsigncode >/dev/null || { echo "osslsigncode is not installed (MGT_WITHOUT_DLSS=1 builds without DLSS)" >&2; exit 1; }
fi
need_wine_build
[[ -f "$LLVM_PREFIX/lib/libLLVMCore.a" ]] || { echo "Run drivers/llvm15/build.sh first" >&2; exit 1; }
cache_decision "$D" "${0:A}" "${0:A:h:h}/common.sh" "${0:A:h:h}/llvm15/build.sh" "$MULLION_REV" "$D"/patches/*.patch \
  "$(${MULLION_CLANG:+$MULLION_CLANG/}clang --version | head -1)" "$(xcrun metal --version 2>/dev/null | head -1)" "meson $(meson --version)"
driver_source "$NAME" https://github.com/dttdrv/mullion.git "$MULLION_REV" "$D"/patches/*.patch; m="$SRC"
mkdir -p "$m/toolchains" "$W"; ln -sfn "$LLVM_PREFIX" "$m/toolchains/llvm"
arm64x_link_file "$W/link.txt"
if [[ -n "$MULLION_CLANG" ]]; then
  export CC_FOR_BUILD="$MULLION_CLANG/clang" CXX_FOR_BUILD="$MULLION_CLANG/clang++" SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
fi
if $nvext; then
  # our certificate in DER, in the form Mullion's header has (written only when it differs, so no needless rebuild)
  header="$m/src/dxgi/dxgi_ngx_certificate.h"; new="$W/dxgi_ngx_certificate.h"
  { echo '#pragma once'
    echo '// MGT Launcher: the certificate our nvngx.dll is signed with, in DER, in place of Mullion'"'"'s'
    echo 'static const unsigned char mullion_ngx_certificate[] = {'
    openssl x509 -in "$NGX_CERT" -outform der | xxd -i
    echo '};'; } > "$new"
  cmp -s "$new" "$header" || cp "$new" "$header"
fi
[[ -f "$b/build.ninja" ]] || meson setup "$b" "$m" --cross-file "$m/build-arm64ec.txt" --cross-file "$W/link.txt" \
    --buildtype release -Dwine_build_path="$WINE_STAGE/wine-build" -Dnative_llvm_path="$LLVM_PREFIX"
meson configure "$b" -Denable_nvngx=$nvext -Denable_nvapi=$nvext >/dev/null
ninja -C "$b" -j"$JOBS"
# The 32-bit part (i386-windows, Direct3D 10/11): Mullion's own MinGW cross file, no Direct3D 12, as MetalSharp builds
# it. Its winemetal.dll calls the one winemetal.so through WoW64.
if [[ "$MULLION_32BIT" == 1 ]]; then
[[ -f "$b32/build.ninja" ]] || CFLAGS="$PATHMAP" CXXFLAGS="$PATHMAP" \
    meson setup "$b32" "$m" --cross-file "$m/build-win32.txt" --buildtype release \
    -Dwine_build_path="$WINE_STAGE/wine-build" -Dnative_llvm_path="$LLVM_PREFIX" -Denable_d3d12=false
ninja -C "$b32" -j"$JOBS"
fi
rm -rf "$r"; mkdir -p "$r/aarch64-windows" "$r/aarch64-unix"
cp "$b/src/d3d10/d3d10core.dll" "$b/src/d3d11/d3d11.dll" "$b/src/d3d12/d3d12.dll" "$b/src/d3d12/d3d12core.dll" \
   "$b/src/dxgi/dxgi.dll" "$b/src/winemetal/winemetal.dll" "$r/aarch64-windows/"
if [[ "$MULLION_32BIT" == 1 ]]; then
  mkdir -p "$r/i386-windows"
  cp "$b32/src/d3d10/d3d10core.dll" "$b32/src/d3d11/d3d11.dll" "$b32/src/dxgi/dxgi.dll" \
     "$b32/src/winemetal/winemetal.dll" "$r/i386-windows/"
fi
cp "$b/src/winemetal/unix/winemetal.so" "$r/aarch64-unix/"
cp "$m/LICENSE" "$r/LICENSE"
echo "Mullion ${MULLION_TAG#v} (${MULLION_REV[1,7]})" > "$r/VERSION"
if $nvext; then
  # per game only (launch.py adds this folder for a game with DLSS on): nvapi64 makes Steam's processes hang
  mkdir -p "$r/nvext/aarch64-windows"
  cp "$b/src/nvapi/nvapi64.dll" "$r/nvext/aarch64-windows/"
  osslsigncode sign -certs "$NGX_CERT" -key "$NGX_KEY" -n "MGT Launcher NGX" -h sha256 \
      -in "$b/src/nvngx/nvngx.dll" -out "$r/nvext/aarch64-windows/nvngx.dll" >/dev/null
  osslsigncode verify -CAfile "$NGX_CERT" -in "$r/nvext/aarch64-windows/nvngx.dll" >/dev/null
fi
no_paths "$r"
echo "Built $r ($(cat "$r/VERSION"), DLSS: $nvext)"
