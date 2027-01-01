#!/bin/zsh
# Builds the Direct3D and OpenGL backends that sit next to Wine in out/wine and are selected per launch:
#   lib/mullion/{aarch64-windows,aarch64-unix}      Mullion (Direct3D 10-12, 64-bit, ARM64X modules)
#   lib/mullion/i386-windows                       Mullion's 32-bit part (Direct3D 10/11; winemetal.dll in lib/wine)
#   lib/mullion/nvext/aarch64-windows               Mullion's NGX (DLSS on MetalFX) and NVAPI, per game only
#   lib/winemetalgl/{aarch64,i386}-windows, ...     WineMetalGL (OpenGL 4.6; tag WMGL_TAG)
#   lib/dxvk/{aarch64,i386}-windows                 DXVK-MacOS (Direct3D 8-11 on a Vulkan driver)
#   lib/mtld3d/{aarch64,i386}-windows               MTLd3D (Direct3D 9 on Metal), a pinned release, not built here
# They need patch 1006 (WINEDLLPATH first). After build-all.sh, run `scripts/build-graphics.sh install`.
set -euo pipefail

ROOT="${0:A:h:h}"
# MGT_STAGE=<folder>: per-version build folders and the output go under <folder>/work and <folder>/out
# (scripts/new-version.py build), so the installed runtime in out/ stays untouched. Unset: work/ and out/.
V="${MGT_STAGE:-$ROOT}"
SRC="$ROOT/src/graphics"
WORK="$V/work/graphics"
OUT="$WORK/out"
WINE_BUILD="$V/work/wine-build"
# LLVM 15 (static, for Mullion) does not depend on the Wine version: built once, shared.
LLVM_PREFIX="$ROOT/work/graphics/llvm15"
# Mullion: the original project (dttdrv), main of 2026-11-22 (11e77a8, 91 commits past the tag v0.5-alpha.4; no tag
# of its own, so MULLION_TAG says "+91"), switched in from the side slot 2026-11-22. Before: v0.5-alpha.4 (292cde6,
# 2026-11-19 to 2026-11-22); before 2026-11-19 MetalSharp's fork aaf2tbz/mullion metalsharp-2.1 fd11e7f.
MULLION_REPO=https://github.com/dttdrv/mullion.git
MULLION_BRANCH=main
MULLION_TAG=v0.5-alpha.4+91
MULLION_REV=11e77a859d7c0e11aac75bb798585a1db2e9a96d
# The candidate of a Mullion update ("mullion-next": built beside the shipped one, debug builds only, chosen per game).
# Its own clone, build folder, output and copy of our patches (patches/mullion-next, re-fitted to the candidate).
# MULLION_NEXT_REV is required for that target.
MULLION_NEXT_REPO="${MULLION_NEXT_REPO:-$MULLION_REPO}"
MULLION_NEXT_BRANCH="${MULLION_NEXT_BRANCH:-$MULLION_BRANCH}"
MULLION_NEXT_REV="${MULLION_NEXT_REV:-}"
# Another candidate beside the one in mullion-next (e.g. upstream's main while the slot holds a fork): its own clone,
# build folders, output and patches folder under this name (MULLION_NEXT_NAME=mullion-upstream). Default mullion-next.
MULLION_NEXT_NAME="${MULLION_NEXT_NAME:-mullion-next}"
[[ "$MULLION_NEXT_NAME" =~ '^mullion-[a-z0-9-]+$' ]] || { echo "MULLION_NEXT_NAME must be mullion-<name>" >&2; exit 1; }
# Our NGX signing key and certificate (signing/ is never committed): NGX loads Mullion's nvngx.dll only when it is
# signed to a root the prefix trusts, and Mullion's DXGI trusts the certificate built into it. Mullion's own key is its
# CI secret, so the build puts our certificate in its place. No key: Mullion is built without DLSS.
NGX_KEY="$ROOT/signing/ngx/key.pem"
NGX_CERT="$ROOT/signing/ngx/cert.pem"
WMGL_TAG=winemetalgl-3.9.0
LLVM_VER=15.0.7
DXVK_TAG=v3.1.1-macos.3
# MTLd3D (zlib), https://github.com/athei/mtld3d: the release bundle, checked against the digest GitHub lists for it.
MTLD3D_TAG=v0.15.3
MTLD3D_SHA256=038f00c9d868a2fcb71034dac645df1fa1500a4b4056f845e400e777e7a4a294
# The candidate of an MTLd3D update ("mtld3d-next": debug builds only, chosen per game, beside the shipped one:
# upstream's newest first). Its Windows halves come from the release bundle; mtld3d.so is built here from the same
# tag with patches/mtld3d-next (each behind its own switch, off by default: upstream's behaviour unless a game sets it).
MTLD3D_NEXT_TAG=v0.15.5
MTLD3D_NEXT_SHA256=7891b4aa01db634315308bc922bb300d1706528adb9f4e828067001542540bef
JOBS=$(sysctl -n hw.ncpu)
export PATH="$ROOT/toolchain/llvm-mingw/bin:/opt/homebrew/bin:$PATH"
unset CFLAGS CXXFLAGS LDFLAGS CPPFLAGS CC CXX OBJC OBJCFLAGS 2>/dev/null || true
mkdir -p "$SRC" "$WORK" "$OUT"

fetch() {
  [[ -d "$SRC/mullion/.git" ]] || git clone --recurse-submodules --shallow-submodules -b "$MULLION_BRANCH" \
      "$MULLION_REPO" "$SRC/mullion"
  [[ "$(git -C "$SRC/mullion" remote get-url origin)" == "$MULLION_REPO" ]] || {
    echo "$SRC/mullion is a clone of another repository; move it aside (MULLION_REPO=$MULLION_REPO)" >&2; exit 1; }
  # our patches and certificate header (applied by mullion()) go before a checkout of another revision
  [[ "$(git -C "$SRC/mullion" rev-parse HEAD)" == "$MULLION_REV" ]] || {
    git -C "$SRC/mullion" checkout -q -- . ; git -C "$SRC/mullion" fetch -q origin "$MULLION_BRANCH"
    git -C "$SRC/mullion" checkout -q "$MULLION_REV"; git -C "$SRC/mullion" submodule update -q --init --recursive; }
  [[ -d "$SRC/WineMetalGL/.git" ]] || git clone --recurse-submodules --shallow-submodules --branch "$WMGL_TAG" \
      https://github.com/metalsharp/WineMetalGL.git "$SRC/WineMetalGL"
  # a clone made for an older tag: fetch the pinned one (shallow) and check it out with its submodules
  [[ "$(git -C "$SRC/WineMetalGL" describe --tags --exact-match 2>/dev/null)" == "$WMGL_TAG" ]] || {
    git -C "$SRC/WineMetalGL" fetch -q --depth 1 origin tag "$WMGL_TAG"
    git -C "$SRC/WineMetalGL" checkout -q "$WMGL_TAG"
    git -C "$SRC/WineMetalGL" submodule update -q --init --recursive --depth 1; }
  local tar="$ROOT/downloads/llvm-project-$LLVM_VER.src.tar.xz"
  mkdir -p "$ROOT/downloads"
  [[ -f "$tar" ]] || curl -fL -o "$tar" "https://github.com/llvm/llvm-project/releases/download/llvmorg-$LLVM_VER/llvm-project-$LLVM_VER.src.tar.xz"
  (cd "$ROOT/downloads" && grep " llvm-project-$LLVM_VER.src.tar.xz\$" "$ROOT/scripts/SHA256SUMS" | shasum -a 256 -c -)
  [[ -d "$SRC/llvm-project-$LLVM_VER.src" ]] || tar -xf "$tar" -C "$SRC"
}

llvm() {
  # Static libraries only, for Mullion's shader converter.
  local prefix="$LLVM_PREFIX" build="$ROOT/work/graphics/llvm15-build"
  [[ -f "$prefix/lib/libLLVMCore.a" ]] && return
  local -a libs=(LLVMPasses LLVMTarget LLVMObjCARCOpts LLVMCoroutines LLVMipo LLVMInstrumentation LLVMVectorize
    LLVMLinker LLVMIRReader LLVMAsmParser LLVMFrontendOpenMP LLVMScalarOpts LLVMInstCombine
    LLVMAggressiveInstCombine LLVMTransformUtils LLVMBitWriter LLVMAnalysis LLVMProfileData LLVMSymbolize
    LLVMDebugInfoPDB LLVMDebugInfoMSF LLVMDebugInfoDWARF LLVMObject LLVMTextAPI LLVMMCParser LLVMMC
    LLVMDebugInfoCodeView LLVMBitReader LLVMCore LLVMRemarks LLVMBitstreamReader LLVMBinaryFormat
    LLVMSupport LLVMDemangle)
  cmake -G Ninja -S "$SRC/llvm-project-$LLVM_VER.src/llvm" -B "$build" -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_COMPILER=/usr/bin/clang -DCMAKE_CXX_COMPILER=/usr/bin/clang++ \
    -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=26.0 \
    -DLLVM_TARGETS_TO_BUILD=AArch64 -DLLVM_ENABLE_ZLIB=OFF -DLLVM_ENABLE_ZSTD=OFF -DLLVM_ENABLE_TERMINFO=OFF \
    -DLLVM_ENABLE_LIBXML2=OFF -DLLVM_ENABLE_LIBEDIT=OFF -DLLVM_ENABLE_LIBPFM=OFF -DLLVM_ENABLE_BINDINGS=OFF \
    -DLLVM_INCLUDE_TESTS=OFF -DLLVM_INCLUDE_BENCHMARKS=OFF -DLLVM_INCLUDE_EXAMPLES=OFF \
    -DLLVM_ENABLE_RTTI=OFF -DLLVM_ENABLE_EH=OFF -DBUILD_SHARED_LIBS=OFF
  ninja -C "$build" -j"$JOBS" "${libs[@]}"
  rm -rf "$prefix"; mkdir -p "$prefix/lib" "$prefix/include"
  local l; for l in "${libs[@]}"; do cp "$build/lib/lib$l.a" "$prefix/lib/"; done
  cp -R "$SRC/llvm-project-$LLVM_VER.src/llvm/include/llvm" "$SRC/llvm-project-$LLVM_VER.src/llvm/include/llvm-c" "$prefix/include/"
  cp -R "$build/include/llvm/." "$prefix/include/llvm/"
}

fetch_mullion_next() {
  [[ -n "$MULLION_NEXT_REV" ]] || { echo "Set MULLION_NEXT_REV to the candidate's commit" >&2; exit 1; }
  local m="$SRC/$MULLION_NEXT_NAME"
  [[ -d "$m/.git" ]] || git clone --recurse-submodules --shallow-submodules -b "$MULLION_NEXT_BRANCH" "$MULLION_NEXT_REPO" "$m"
  [[ "$(git -C "$m" rev-parse HEAD)" == "$(git -C "$m" rev-parse "$MULLION_NEXT_REV" 2>/dev/null)" ]] || {
    git -C "$m" checkout -q -- . ; git -C "$m" fetch -q origin "$MULLION_NEXT_BRANCH"
    git -C "$m" checkout -q "$MULLION_NEXT_REV"; git -C "$m" submodule update -q --init --recursive; }
}

# mullion [next]: the shipped Mullion, or with "next" the update candidate (fetch_mullion_next first).
mullion() {
  local slot="${1:-}" name=mullion patches="$ROOT/patches/mullion" rev="$MULLION_REV"
  [[ "$slot" == next ]] && { name=$MULLION_NEXT_NAME; patches="$ROOT/patches/$MULLION_NEXT_NAME"; rev="$MULLION_NEXT_REV"; }
  local m="$SRC/$name" b="$WORK/$name-build" r="$OUT/$name"
  # Ours (patches/mullion or the candidate's folder): the source is the pinned commit plus the whole series, in order.
  # The series applied last is recorded in the source folder (names and checksums); when the folder's series differs
  # from it, the source goes back to the commit and every patch is applied again. (Until 2026-11-29 each patch was
  # tested by applying it in reverse, which fails for a patch whose surroundings a later one changed: 0007 after
  # 0010, so a second run over the patched source stopped there.)
  local series stamp="$m/.mgt-patch-series"
  series=$(cd "$patches" 2>/dev/null && shasum -a 256 *.patch(N) 2>/dev/null)
  if [[ ! -f "$stamp" || "$(<"$stamp")" != "$series" ]]; then
    git -C "$m" checkout -q -- . && git -C "$m" clean -fdq
    local p; for p in "$patches"/*.patch(N); do
      git -C "$m" apply "$p" || { echo "Mullion patch does not apply: $p" >&2; exit 1; }
    done
    print -r -- "$series" > "$stamp"
  fi
  mkdir -p "$m/toolchains"; ln -sfn "$LLVM_PREFIX" "$m/toolchains/llvm"
  # Wine 11.21's winecrt0 no longer carries the ARM64EC metadata (winebuild generates it now), so a module linked with
  # plain MinGW takes it from MinGW's chpe.o, which also defines __icall_helper_arm64ec like winecrt0. The two helpers
  # are the same code; let the linker keep one (a second cross file, after Mullion's own).
  printf "[built-in options]\nc_link_args = ['-marm64x', '-Wl,--allow-multiple-definition']\ncpp_link_args = ['-marm64x', '-Wl,--allow-multiple-definition']\n" > "$WORK/mullion-link.txt"
  local nvext=false
  if [[ -f "$NGX_KEY" && -f "$NGX_CERT" ]] && command -v osslsigncode >/dev/null; then
    nvext=true
    # our certificate in DER, in the form Mullion's header has (written only when it differs, so no needless rebuild)
    local header="$m/src/dxgi/dxgi_ngx_certificate.h" new="$WORK/dxgi_ngx_certificate.h"
    { echo '#pragma once'
      echo '// MGT Launcher: the certificate our nvngx.dll is signed with (cert.pem, in DER), put here'
      echo '// by drivers/build-graphics.sh in place of Mullion'"'"'s'
      echo 'static const unsigned char mullion_ngx_certificate[] = {'
      openssl x509 -in "$NGX_CERT" -outform der | xxd -i
      echo '};'; } > "$new"
    cmp -s "$new" "$header" || cp "$new" "$header"
  else
    echo "No NGX signing key ($NGX_KEY) or no osslsigncode: Mullion without DLSS" >&2
  fi
  [[ -f "$b/build.ninja" ]] || meson setup "$b" "$m" --cross-file "$m/build-arm64ec.txt" --cross-file "$WORK/mullion-link.txt" \
      --buildtype release -Dwine_build_path="$WINE_BUILD" -Dnative_llvm_path="$LLVM_PREFIX"
  meson configure "$b" -Denable_nvngx=$nvext -Denable_nvapi=$nvext >/dev/null
  ninja -C "$b" -j"$JOBS"
  # The 32-bit part (i386-windows, Direct3D 10/11): Mullion's own MinGW cross file, no Direct3D 12, as MetalSharp
  # builds it. Its winemetal.dll calls the one winemetal.so through WoW64.
  local b32="$b-win32"
  [[ -f "$b32/build.ninja" ]] || CFLAGS="-ffile-prefix-map=$ROOT=." CXXFLAGS="-ffile-prefix-map=$ROOT=." \
      meson setup "$b32" "$m" --cross-file "$m/build-win32.txt" --buildtype release \
      -Dwine_build_path="$WINE_BUILD" -Dnative_llvm_path="$LLVM_PREFIX" -Denable_d3d12=false
  ninja -C "$b32" -j"$JOBS"
  rm -rf "$r"; mkdir -p "$r/aarch64-windows" "$r/aarch64-unix" "$r/i386-windows"
  cp "$b/src/d3d10/d3d10core.dll" "$b/src/d3d11/d3d11.dll" "$b/src/d3d12/d3d12.dll" "$b/src/d3d12/d3d12core.dll" \
     "$b/src/dxgi/dxgi.dll" "$b/src/winemetal/winemetal.dll" "$r/aarch64-windows/"
  cp "$b32/src/d3d10/d3d10core.dll" "$b32/src/d3d11/d3d11.dll" "$b32/src/dxgi/dxgi.dll" \
     "$b32/src/winemetal/winemetal.dll" "$r/i386-windows/"
  cp "$b/src/winemetal/unix/winemetal.so" "$r/aarch64-unix/"
  cp "$m/LICENSE" "$r/LICENSE"
  if [[ "$slot" == next ]]; then echo "Mullion ${rev[1,7]} ($MULLION_NEXT_BRANCH)" > "$r/VERSION"
  else echo "Mullion ${MULLION_TAG#v} (${rev[1,7]})" > "$r/VERSION"; fi
  [[ "$slot" == next ]] && echo "Mullion ${rev[1,7]} · $MULLION_NEXT_BRANCH" > "$r/VERSION.txt"
  if $nvext; then
    # per game only (launch.py adds this folder for a game with DLSS on): nvapi64 makes Steam's processes hang
    mkdir -p "$r/nvext/aarch64-windows"
    cp "$b/src/nvapi/nvapi64.dll" "$r/nvext/aarch64-windows/"
    osslsigncode sign -certs "$NGX_CERT" -key "$NGX_KEY" -n "MGT Launcher NGX" -h sha256 \
        -in "$b/src/nvngx/nvngx.dll" -out "$r/nvext/aarch64-windows/nvngx.dll" >/dev/null
    osslsigncode verify -CAfile "$NGX_CERT" -in "$r/nvext/aarch64-windows/nvngx.dll" >/dev/null
  fi
}

winemetalgl() {
  local g="$SRC/WineMetalGL" b="$WORK/wmgl" r="$OUT/winemetalgl"
  # Ours (patches/winemetalgl): applied once; an already applied patch is left as it is.
  local p; for p in "$ROOT"/patches/winemetalgl/*.patch(N); do
    if git -C "$g" apply --check "$p" 2>/dev/null; then git -C "$g" apply "$p"
    elif ! git -C "$g" apply --reverse --check "$p" 2>/dev/null; then echo "WineMetalGL patch does not apply: $p" >&2; exit 1; fi
  done
  cmake -S "$g" -B "$g/build/arm64-release" -G Ninja -DWMGL_HOST_ONLY=ON -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_C_COMPILER=/usr/bin/clang -DCMAKE_CXX_COMPILER=/usr/bin/clang++ \
    "-DCMAKE_C_FLAGS=-ffile-prefix-map=$ROOT=." "-DCMAKE_CXX_FLAGS=-ffile-prefix-map=$ROOT=." \
    "-DCMAKE_OBJC_FLAGS=-ffile-prefix-map=$ROOT=." "-DCMAKE_OBJCXX_FLAGS=-ffile-prefix-map=$ROOT=." >/dev/null
  cmake --build "$g/build/arm64-release" --target winemetalgl_core -j"$JOBS" >/dev/null
  # No module carries the folder it was built in (patches/winemetalgl/0002 gives the script WMGL_CFLAGS).
  rm -rf "$b/obj"
  WMGL_CFLAGS="-ffile-prefix-map=$ROOT=. -ffile-prefix-map=$V=." sh "$g/scripts/build-wine-module-arm64.sh" "$V/work/wine-src" "$b"
  rm -rf "$r"; mkdir -p "$r/aarch64-windows" "$r/i386-windows" "$r/aarch64-unix"
  local arch; for arch in aarch64 i386; do cp "$b/$arch-windows/winemetalgl.dll" "$b/$arch-windows/opengl32.dll" "$r/$arch-windows/"; done
  cp "$b/aarch64-unix/winemetalgl.so" "$b/aarch64-unix/libwinemetalgl.dylib" "$r/aarch64-unix/"
  # Wine accepts a module on its builtin path only with this signature; the forwarder has none of its own.
  local dll; for dll in "$r"/*-windows/opengl32.dll; do
    python3 -c 'import sys;f=open(sys.argv[1],"r+b");f.seek(64);f.write(b"Wine builtin DLL".ljust(32,b"\0"))' "$dll"
  done
  cp "$g/LICENSE" "$r/LICENSE"
  echo "$WMGL_TAG" > "$r/VERSION"
}

dxvk() {
  local d="$SRC/DXVK-MacOS" r="$OUT/dxvk"
  [[ -d "$d/.git" ]] || git clone --recurse-submodules --shallow-submodules --branch "$DXVK_TAG" \
      https://github.com/metalsharp/DXVK-MacOS.git "$d"
  # The fork's own MoltenVK patch to its shader compiler, as its release workflow applies it.
  if git -C "$d/subprojects/dxbc-spirv" apply --check "$d/patches/dxbc-spirv-moltenvk.patch" 2>/dev/null; then
    git -C "$d/subprojects/dxbc-spirv" apply "$d/patches/dxbc-spirv-moltenvk.patch"
  fi
  # Ours: runs on KosmicKrisp too, and marks unmapped memory for Wine patch 1007.
  local p; for p in "$ROOT"/patches/dxvk/*.patch; do
    if git -C "$d" apply --check "$p" 2>/dev/null; then git -C "$d" apply "$p"
    elif ! git -C "$d" apply --reverse --check "$p" 2>/dev/null; then echo "DXVK patch does not apply: $p" >&2; exit 1; fi
  done
  [[ -f "$WORK/dxvk-arm64x/build.ninja" ]] || meson setup "$WORK/dxvk-arm64x" "$d" --cross-file "$d/build-arm64x.txt" --buildtype release -Db_ndebug=if-release
  [[ -f "$WORK/dxvk-i386/build.ninja" ]] || meson setup "$WORK/dxvk-i386" "$d" --cross-file "$d/build-win32.txt" --buildtype release -Db_ndebug=if-release
  ninja -C "$WORK/dxvk-arm64x" -j"$JOBS"
  ninja -C "$WORK/dxvk-i386" -j"$JOBS"
  rm -rf "$r"; mkdir -p "$r/aarch64-windows" "$r/i386-windows"
  local f name
  for f in d3d9/d3d9 d3d10/d3d10core d3d11/d3d11 dxgi/dxgi d3d8/d3d8; do
    name="${f:t}.dll"
    [[ -f "$WORK/dxvk-arm64x/src/$f.dll" ]] && cp "$WORK/dxvk-arm64x/src/$f.dll" "$r/aarch64-windows/$name"
    [[ -f "$WORK/dxvk-i386/src/$f.dll" ]] && cp "$WORK/dxvk-i386/src/$f.dll" "$r/i386-windows/$name"
  done
  # Wine accepts a module on its builtin path only with this signature.
  local dll; for dll in "$r"/*-windows/*.dll; do
    python3 -c 'import sys;f=open(sys.argv[1],"r+b");f.seek(64);f.write(b"Wine builtin DLL".ljust(32,b"\0"))' "$dll"
  done
  cp "$d/LICENSE" "$r/LICENSE"
  echo "$DXVK_TAG" > "$r/VERSION"
}

# MTLd3D from its release bundle into out/mtld3d: d3d9.dll per launch, mtld3d.dll and mtld3d.so beside Wine's modules.
mtld3d() {
  local tar="$ROOT/downloads/mtld3d-$MTLD3D_TAG.tar.xz" x="$WORK/mtld3d" r="$OUT/mtld3d"
  [[ -f "$tar" ]] || curl -fL -o "$tar" "https://github.com/athei/mtld3d/releases/download/$MTLD3D_TAG/mtld3d.tar.xz"
  [[ "$(shasum -a 256 "$tar" | cut -d' ' -f1)" == "$MTLD3D_SHA256" ]] || { echo "mtld3d $MTLD3D_TAG: checksum differs"; exit 1; }
  rm -rf "$x" "$r"; mkdir -p "$x" "$r"; tar -xJf "$tar" -C "$x"
  local arch; for arch in i386-windows aarch64-windows; do
    mkdir -p "$r/$arch"; cp "$x/wine/$arch/d3d9.dll" "$x/wine/$arch/mtld3d.dll" "$r/$arch/"
  done
  mkdir -p "$r/aarch64-unix"; cp "$x/wine/aarch64-unix/mtld3d.so" "$r/aarch64-unix/"
  # Markers a prefix made before MTLd3D was added needs (wineboot writes them in newer prefixes); launch.py copies them.
  mkdir -p "$r/markers/syswow64" "$r/markers/system32"
  cp "$x/prefix-markers/syswow64/mtld3d.dll" "$r/markers/syswow64/"
  cp "$x/prefix-markers/system32-arm64/mtld3d.dll" "$r/markers/system32/"
  cp "$x/LICENSE" "$r/LICENSE"; cp "$x/mtld3d.conf" "$r/mtld3d.conf.sample"; echo "$MTLD3D_TAG" > "$r/VERSION"
}

# MTLd3D next into out/mtld3d-next, laid out like lib/mtld3d (d3d9.dll, mtld3d.dll per arch, mtld3d.so, markers).
mtld3d_next() {
  local tar="$ROOT/downloads/mtld3d-$MTLD3D_NEXT_TAG.tar.xz" x="$WORK/mtld3d-next" r="$OUT/mtld3d-next"
  local s="$V/work/mtld3d-next-src" p
  [[ -f "$tar" ]] || curl -fL -o "$tar" "https://github.com/athei/mtld3d/releases/download/$MTLD3D_NEXT_TAG/mtld3d.tar.xz"
  [[ "$(shasum -a 256 "$tar" | cut -d' ' -f1)" == "$MTLD3D_NEXT_SHA256" ]] || { echo "mtld3d $MTLD3D_NEXT_TAG: checksum differs"; exit 1; }
  [[ -d "$s/.git" ]] || git clone -q --depth 1 --branch "$MTLD3D_NEXT_TAG" https://github.com/athei/mtld3d.git "$s"
  # Ours: applied once; an already applied patch is left as it is.
  for p in "$ROOT"/patches/mtld3d-next/*.patch(N); do
    git -C "$s" apply --reverse --check "$p" 2>/dev/null || git -C "$s" apply "$p"
  done
  # As upstream's Makefile builds it (unix-arm64, PROD=1).
  ( cd "$s/unix" && rustup run stable cargo rustc --profile production --target aarch64-apple-darwin -p mtld3d-unix \
      --crate-type cdylib --config 'target."cfg(all())".rustflags=["-C","force-frame-pointers=yes"]' \
      -- -C link-arg=-Wl,-install_name,@rpath/mtld3d.so )
  rm -rf "$x" "$r"; mkdir -p "$x" "$r"; tar -xJf "$tar" -C "$x"
  local arch; for arch in i386-windows aarch64-windows; do
    mkdir -p "$r/$arch"; cp "$x/wine/$arch/d3d9.dll" "$x/wine/$arch/mtld3d.dll" "$r/$arch/"
  done
  # Under the launch's own DLL path (WINEDLLPATH_PREPEND on the one Wine), ahead of the shipped mtld3d.dll and .so.
  mkdir -p "$r/aarch64-unix"
  cp "$s/unix/target/aarch64-apple-darwin/production/libmtld3d_unix.dylib" "$r/aarch64-unix/mtld3d.so"
  codesign --force --options runtime --timestamp=none --sign "${SIGN_ID:-Developer ID Application}" "$r/aarch64-unix/mtld3d.so"
  mkdir -p "$r/markers/syswow64" "$r/markers/system32"
  cp "$x/prefix-markers/syswow64/mtld3d.dll" "$r/markers/syswow64/"
  cp "$x/prefix-markers/system32-arm64/mtld3d.dll" "$r/markers/system32/"
  cp "$x/LICENSE" "$r/LICENSE"; cp "$x/mtld3d.conf" "$r/mtld3d.conf.sample"
  echo "$MTLD3D_NEXT_TAG" > "$r/VERSION"
  echo "MTLd3D ${MTLD3D_NEXT_TAG#v} · update candidate" > "$r/VERSION.txt"
}

# Mullion's files only into the runtime (install-mullion; install_runtime does it too): a Mullion change then moves
# nothing else (2026-11-26, the 32-bit fix patches/mullion/0006). Run after sign.sh, as install_runtime.
install_mullion() {
  local lib="$V/out/wine/lib" id="${SIGN_ID:-Developer ID Application}"
  rm -rf "$lib/mullion"; cp -R "$OUT/mullion" "$lib/mullion"
  mv "$lib/mullion/aarch64-windows/winemetal.dll" "$lib/wine/aarch64-windows/"
  mv "$lib/mullion/i386-windows/winemetal.dll" "$lib/wine/i386-windows/"
  mv "$lib/mullion/aarch64-unix/winemetal.so" "$lib/wine/aarch64-unix/"
  rmdir "$lib/mullion/aarch64-unix"
  codesign --force --options runtime --timestamp=none --sign "$id" "$lib/wine/aarch64-unix/winemetal.so"
}

install_runtime() {
  # Run after sign.sh. winemetal and winemetalgl are new module names next to Wine's own, so wineboot gives every
  # prefix their placeholders; only the modules that would replace Wine's stay in the per-launch folders.
  local lib="$V/out/wine/lib" id="${SIGN_ID:-Developer ID Application}" name
  install_mullion
  rm -rf "$lib/winemetalgl"; cp -R "$OUT/winemetalgl" "$lib/winemetalgl"
  mv "$lib/winemetalgl/aarch64-windows/winemetalgl.dll" "$lib/wine/aarch64-windows/"
  mv "$lib/winemetalgl/i386-windows/winemetalgl.dll" "$lib/wine/i386-windows/"
  mv "$lib/winemetalgl/aarch64-unix/winemetalgl.so" "$lib/winemetalgl/aarch64-unix/libwinemetalgl.dylib" "$lib/wine/aarch64-unix/"
  rmdir "$lib/winemetalgl/aarch64-unix"
  rm -rf "$lib/dxvk"; cp -R "$OUT/dxvk" "$lib/dxvk"
  if [[ -d "$OUT/mtld3d" ]]; then
    rm -rf "$lib/mtld3d"; cp -R "$OUT/mtld3d" "$lib/mtld3d"
    mv "$lib/mtld3d/i386-windows/mtld3d.dll" "$lib/wine/i386-windows/"
    mv "$lib/mtld3d/aarch64-windows/mtld3d.dll" "$lib/wine/aarch64-windows/"
    mv "$lib/mtld3d/aarch64-unix/mtld3d.so" "$lib/wine/aarch64-unix/"
    rmdir "$lib/mtld3d/aarch64-unix"
    codesign --force --options runtime --timestamp=none --sign "$id" "$lib/wine/aarch64-unix/mtld3d.so"
  fi
  local f; for f in winemetal.so winemetalgl.so libwinemetalgl.dylib; do
    codesign --force --options runtime --timestamp=none --sign "$id" "$lib/wine/aarch64-unix/$f"
  done
}

# dxmt: 3Shain's DXMT (Mullion's origin), debug builds only (Resources/graphics/dxmt; earlier a drop-in), for comparisons (BioShock 2
# Remastered draws right on CrossOver's DXMT, wrongly on our 32-bit Mullion). DXMT_REV is pinned below; its own clone,
# build folders and output (out/dxmt, the drop-in layout: aarch64-windows, i386-windows, aarch64-unix). Direct3D 10/11
# only (no d3d12, no NGX), no patches of ours. Install with mgt-launcher scripts/install_debug_driver.sh ... mullion.
DXMT_REPO=https://github.com/3Shain/dxmt.git
# The newest commit of main whose CI build passed (https://github.com/3Shain/dxmt/actions; components.json "ci"):
# v0.80-411, 2026-11-23, CI build of 2026-11-24. The debug app carries it as "DirectX 10–11 · Metal (comparison)".
DXMT_REV=faa73e4a0686e432ce5d3bb99a02b5363d76885c
dxmt() {
  local m="$SRC/dxmt" b="$WORK/dxmt-build" r="$OUT/dxmt"
  # its unix library for the app's oldest macOS, as Mullion's (otherwise the SDK's own version: build_app.sh refuses it)
  export MACOSX_DEPLOYMENT_TARGET=15.0
  [[ -d "$m/.git" ]] || git clone --recurse-submodules --shallow-submodules "$DXMT_REPO" "$m"
  [[ "$(git -C "$m" rev-parse HEAD)" == "$(git -C "$m" rev-parse "$DXMT_REV" 2>/dev/null)" ]] || {
    git -C "$m" fetch -q origin; git -C "$m" checkout -q "$DXMT_REV"; git -C "$m" submodule update -q --init --recursive; }
  mkdir -p "$m/toolchains"; ln -sfn "$LLVM_PREFIX" "$m/toolchains/llvm"
  printf "[built-in options]\nc_link_args = ['-marm64x', '-Wl,--allow-multiple-definition']\ncpp_link_args = ['-marm64x', '-Wl,--allow-multiple-definition']\n" > "$WORK/dxmt-link.txt"
  [[ -f "$b/build.ninja" ]] || meson setup "$b" "$m" --cross-file "$m/build-arm64ec.txt" --cross-file "$WORK/dxmt-link.txt" \
      --buildtype release -Dwine_build_path="$WINE_BUILD" -Dnative_llvm_path="$LLVM_PREFIX" -Denable_d3d12=false
  ninja -C "$b" -j"$JOBS"
  local b32="$b-win32"
  [[ -f "$b32/build.ninja" ]] || meson setup "$b32" "$m" --cross-file "$m/build-win32.txt" --buildtype release \
      -Dwine_build_path="$WINE_BUILD" -Dnative_llvm_path="$LLVM_PREFIX" -Denable_d3d12=false
  ninja -C "$b32" -j"$JOBS"
  rm -rf "$r"; mkdir -p "$r/aarch64-windows" "$r/aarch64-unix" "$r/i386-windows"
  local d; for d in d3d10/d3d10core d3d11/d3d11 dxgi/dxgi winemetal/winemetal; do
    cp "$b/src/$d.dll" "$r/aarch64-windows/"; cp "$b32/src/$d.dll" "$r/i386-windows/"; done
  cp "$b/src/winemetal/unix/winemetal.so" "$r/aarch64-unix/"
  cp "$m/LICENSE" "$r/LICENSE"
  echo "DXMT $(git -C "$m" describe --tags --always) ($(git -C "$m" rev-parse --short HEAD))" | tee "$r/VERSION" > "$r/VERSION.txt"
}

case "${1:-all}" in
  fetch) fetch ;;
  dxmt) dxmt ;;
  llvm) llvm ;;
  mullion) mullion ;;
  mullion-next) fetch_mullion_next; mullion next ;;
  winemetalgl) winemetalgl ;;
  dxvk) dxvk ;;
  mtld3d) mtld3d ;;
  mtld3d-next) mtld3d_next ;;
  install) install_runtime ;;
  install-mullion) install_mullion ;;
  all) fetch; llvm; mullion; winemetalgl; dxvk; mtld3d ;;
esac
