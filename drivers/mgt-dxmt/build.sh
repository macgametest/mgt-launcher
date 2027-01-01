#!/bin/zsh
# Builds MGT DXMT into out/<target>/mgt-dxmt: Direct3D 10 to 12 on Metal, the app's regular Direct3D driver beside Apple's
# D3DMetal. It is Flake's DXMT fork (Alloy Game Engine 3.1.1, LGPL-2.1+) with our patches; 3Shain's DXMT is the base.
# As Alloy ships it, it comes from two trees: d3d11.dll from DXMT f0f9000 with Alloy's 26 patches for it ("d3d11"),
# everything else from Flake's own tree ("rest"). winemetal comes from "rest", so a change of a structure in winemetal.h
# goes into both. patches/all is for both trees, patches/d3d11 and patches/rest for one, each in the order of its names.
# DLSS: nvngx.dll signed with our key (private/signing/ngx; DXGI trusts our certificate) and NVAPI in nvext/, loaded only
# for a game with DLSS on, with stand-ins for Streamline and FSR 3.1.
# MGT_DXMT_OUT=<folder in out/<target>/trials>: a trial beside the part in use, in the same build folder.
# Needs llvm15/ and the one Wine's build.
set -euo pipefail
source "${0:A:h:h}/common.sh"
D="${0:A:h}"
VERSION=3.1.1.23                      # Alloy's engine version, then our build of it
ALLOY=87c7efb; ALLOY_TGZ=alloy-engine-sources-dxmt-dx12-3.1.1-cx26.3-1.tar.gz   # github.com/FlakeIdea/alloy, v3.1.1
DXMT_REV=f0f9000                      # what Alloy's d3d11 patches are for
W="$MGT_BUILD/mgt-dxmt"; r="$MGT_OUT/mgt-dxmt"
[[ -z "${MGT_DXMT_OUT:-}" ]] || { [[ "$MGT_DXMT_OUT" =~ '^[a-z0-9.-]+$' ]] || { echo "MGT_DXMT_OUT must be a plain name" >&2; exit 1; }; r="$MGT_OUT/trials/$MGT_DXMT_OUT"; }
NGX_KEY="$MGT_ROOT/private/signing/ngx/key.pem"; NGX_CERT="$MGT_ROOT/private/signing/ngx/cert.pem"
[[ -f "$NGX_KEY" && -f "$NGX_CERT" ]] || { echo "No NGX signing key in private/signing/ngx" >&2; exit 1; }
command -v osslsigncode >/dev/null || { echo "osslsigncode is not installed" >&2; exit 1; }
export MACOSX_DEPLOYMENT_TARGET=15.0
need_wine_build
[[ -f "$LLVM_PREFIX/lib/libLLVMCore.a" ]] || { echo "Run drivers/llvm15/build.sh first" >&2; exit 1; }
mgt_verify "$ALLOY_TGZ"
PATCHES=("$D"/patches/*/*.patch)
cache_decision "$D" "${0:A}" "${0:A:h:h}/common.sh" "${0:A:h:h}/llvm15/build.sh" "$ALLOY" "$DXMT_REV" $PATCHES \
  "$(clang --version | head -1)" "$(xcrun metal --version 2>/dev/null | head -1)" "meson $(meson --version)"

# The sources, unpatched and kept: Alloy's in sources/alloy-dxmt-<commit>, DXMT's commit in the git source the comparison
# driver has too (drivers/dxmt).
A="$MGT_SRC/alloy-dxmt-$ALLOY"
if [[ ! -f "$A/dxmt/dxmt-alloy-$ALLOY.tar.gz" ]]; then
  rm -rf "$A.new"; mkdir -p "$A.new"
  tar xzf "$MGT_DL/$ALLOY_TGZ" -C "$A.new" --strip-components 1 "${ALLOY_TGZ%.tar.gz}"/{dxmt,patches/dxmt-main,licenses-extra/dxmt,SOURCES.md}
  mv "$A.new" "$A"
fi
if [[ ! -e "$MGT_SRC/dxmt/.git" ]]; then git clone -q --filter=blob:none --no-checkout https://github.com/3Shain/dxmt.git "$MGT_SRC/dxmt"; fi
git -C "$MGT_SRC/dxmt" cat-file -e "$DXMT_REV^{commit}" 2>/dev/null || git -C "$MGT_SRC/dxmt" fetch -q origin "$DXMT_REV"

# The patched trees, made again when a patch or a source changed.
want="$(print -r -- "$ALLOY $DXMT_REV"; for p in $PATCHES; do print -r -- "${p#$D/}"; shasum -a 256 < "$p"; done)"
if [[ ! -f "$W/state" || "$(<"$W/state")" != "$want" ]]; then
  rm -f "$W/state"
  # GIT_CEILING_DIRECTORIES: the trees are inside the project's repository; without it git apply would skip every file
  export GIT_CEILING_DIRECTORIES="$W.new"
  rm -rf "$W.new"; mkdir -p "$W.new"/{rest,d3d11}
  tar xzf "$A/dxmt/dxmt-alloy-$ALLOY.tar.gz" -C "$W.new/rest" --strip-components 1
  git -C "$MGT_SRC/dxmt" archive "$DXMT_REV" | tar x -C "$W.new/d3d11"
  for t in rest d3d11; do
    for m in nvapi-d08488f directx-9df86f2; do tar xzf "$A/dxmt/submodule-$m.tar.gz" -C "$W.new/$t" --strip-components 1; done
  done
  into() { (cd "$W.new/$1" && git apply --unidiff-zero --whitespace=nowarn "$2") || { echo "Does not apply: ${2:t}" >&2; exit 1; }; }
  for p in "$A"/patches/dxmt-main/*.patch; do into d3d11 "$p"; done
  for t in rest d3d11; do for p in "$D"/patches/all/*.patch "$D"/patches/$t/*.patch; do into $t "$p"; done; done
  # our certificate in DER
  { echo '#pragma once'
    echo '// MGT Launcher: the certificate our nvngx.dll is signed with, in DER'
    echo 'static const unsigned char dxmt_ngx_certificate[] = {'
    openssl x509 -in "$NGX_CERT" -outform der | xxd -i
    echo '};'; } > "$W.new/rest/src/dxgi/dxgi_ngx_certificate.h"
  for t in rest d3d11; do
    # only what changed is written, so ninja builds only that
    mkdir -p "$W/$t"; rsync -rlc --delete --exclude /toolchains --exclude /src/dxmt/mgt_version.h "$W.new/$t/" "$W/$t/"
    mkdir -p "$W/$t/toolchains"; ln -sfn "$LLVM_PREFIX" "$W/$t/toolchains/llvm"
  done
  rm -rf "$W.new"; print -r -- "$want" > "$W/state"
fi
# An update goes on with the shaders older builds converted. These three stay as they are for good: another cache id, or a
# higher general number, makes every shader of every game convert again. A change of the converter that alters some shaders
# gets a number of its own in those shaders' keys (HashShaderBytecode in d3d12_shader_cache.cpp; Direct3D 11 the same way).
CACHE_ID=Alloy-DXMT.2026-12-22
grep -qx 'constexpr uint64_t kD3D12ShaderCacheRevision = 6;' "$W/rest/src/d3d12/d3d12_shader_cache.cpp" \
  && grep -qx '#define AIRCONV_VERSION 32' "$W/rest/src/airconv/airconv_public.h" \
  && grep -qx '#define AIRCONV_VERSION 32' "$W/d3d11/src/airconv/airconv_public.h" \
  || { echo "A general shader cache number changed: every game would convert all its shaders again. Give the changed shaders a number of their own." >&2; exit 1; }
for t in rest d3d11; do   # for the Metal HUD
  h="$W/$t/src/dxmt/mgt_version.h"; text="#define MGT_DRIVER_VERSION \"MGT DXMT v$VERSION\""
  [[ -f "$h" && "$(<"$h")" == "$text" ]] || print -r -- "$text" > "$h"
done
arm64x_link_file "$W/link.txt"
opts=(--buildtype release -Dwine_build_path="$WINE_STAGE/wine-build" -Dnative_llvm_path="$LLVM_PREFIX")
for t in rest d3d11; do
  [[ -f "$W/$t-64/build.ninja" ]] || meson setup "$W/$t-64" "$W/$t" --cross-file "$W/$t/build-arm64ec.txt" --cross-file "$W/link.txt" \
      $opts -Denable_d3d12=$([[ $t == rest ]] && echo true || echo false)
  [[ -f "$W/$t-32/build.ninja" ]] || meson setup "$W/$t-32" "$W/$t" --cross-file "$W/$t/build-win32.txt" $opts -Denable_d3d12=false
  [[ $t == rest ]] && meson configure "$W/$t-64" -Denable_nvngx=true -Denable_nvapi=true >/dev/null
  ninja -C "$W/$t-64" -j"$JOBS"; ninja -C "$W/$t-32" -j"$JOBS"
done
rm -rf "$r"; mkdir -p "$r"/{aarch64-windows,aarch64-unix,i386-windows} "$r/nvext/aarch64-windows"
for d in d3d10/d3d10core dxgi/dxgi winemetal/winemetal; do
  cp "$W/rest-64/src/$d.dll" "$r/aarch64-windows/"; cp "$W/rest-32/src/$d.dll" "$r/i386-windows/"; done
cp "$W/d3d11-64/src/d3d11/d3d11.dll" "$r/aarch64-windows/"; cp "$W/d3d11-32/src/d3d11/d3d11.dll" "$r/i386-windows/"
cp "$W/rest-64/src/d3d12/d3d12.dll" "$W/rest-64/src/d3d12core/d3d12core.dll" "$r/aarch64-windows/"
cp "$W/rest-64/src/winemetal/unix/winemetal.so" "$r/aarch64-unix/"
# The debug symbol table goes: it names the object files by their full path.
strip -S "$r/aarch64-unix/winemetal.so" 2>/dev/null
# per game only (launch.py adds this folder for a game with DLSS on): nvapi64 makes Steam-like helpers hang
n="$r/nvext/aarch64-windows"
cp "$W/rest-64/src/nvapi/nvapi64.dll" "$W/rest-64/src/slapi/sl.interposer.dll" "$W/rest-64/src/ffxapi/amd_fidelityfx_dx12.dll" "$n/"
osslsigncode sign -certs "$NGX_CERT" -key "$NGX_KEY" -n "MGT Launcher NGX" -h sha256 -in "$W/rest-64/src/nvngx/nvngx.dll" -out "$n/nvngx.dll" >/dev/null
osslsigncode verify -CAfile "$NGX_CERT" -in "$n/nvngx.dll" >/dev/null
cp "$W/rest/LICENSE" "$r/LICENSE"
echo "$VERSION (Alloy $ALLOY)" | tee "$r/VERSION" > "$r/VERSION.txt"
# Names its shader caches for good (the folder of the trial that had them first): every build goes on with them. A change
# of the converter raises a revision in the cache's keys instead (src/d3d12/d3d12_shader_cache.hpp).
echo "$CACHE_ID" > "$r/CACHE_ID"
no_paths "$r"
echo "Built $r ($(<"$r/VERSION"))"
