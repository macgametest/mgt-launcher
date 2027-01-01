#!/bin/zsh
# Builds MTLd3D (Direct3D 8 and 9 on Metal) from source, with patches/*.patch (held/ is not applied), into
# out/<target>/mtld3d, laid out like its release (release.sh). The steps are those of its Makefile's targets windows-i686,
# windows-arm64x and unix-arm64, production profile, which itself builds only with its makers' Wine (it asks for
# compatdb.so). Every Windows part links llvm-mingw's libraries; no files of Microsoft's are needed.
# One driver for Direct3D 8 and 9: d3d8.dll (32-bit only, as those games are) sits beside d3d9.dll and
# works on top of it, so a Direct3D 8 game started with this driver uses it through the launch's DLL path.
# Needs fetch.sh (Rust), llvm-mingw (runtime/fetch.sh) and the finished one Wine, whose winebuild and link libraries are
# copied first, so a Wine build can go on meanwhile.
#   SIGN_ID    signing identity (default "Developer ID Application"); TIMESTAMP=1 for a release
set -euo pipefail
source "${0:A:h}/common.sh"
OUT="$MGT_OUT/mtld3d"; W="$MGT_BUILD/mtld3d"; WINE="$MGT_OUT/wine"; SDK="$W/wine-sdk"
MINGW="$MGT_TOOLCHAIN/llvm-mingw"
SIGN_ID="${SIGN_ID:-Developer ID Application}"
TS=(--timestamp=none); [[ "${TIMESTAMP:-0}" == 1 ]] && TS=(--timestamp)
"$MINGW/bin/llvm-readobj" --file-headers "$MINGW/aarch64-w64-mingw32/lib/dllcrt2.o" | grep IMAGE_FILE_MACHINE_ARM64EC >/dev/null \
  || { echo "llvm-mingw 20260826 or newer is needed (runtime/fetch.sh)" >&2; exit 1; }
PATCHES=("$MTLD3D_HERE"/patches/*.patch(N))
# MTLd3D's own cache versions follow its source; this is the same stop as for the other drivers.
cache_decision "$MTLD3D_HERE" "${0:A}" "$MTLD3D_HERE/common.sh" "${0:A:h:h}/common.sh" "$MTLD3D_REV" "$RUST_VERSION" $PATCHES \
  "$("$MINGW/bin/clang" --version | head -1)" "$(/usr/bin/clang --version | head -1)"

# The Wine's winebuild and link libraries, as they are now.
for f in bin/winebuild lib/wine/i386-windows/libwinecrt0.a lib/wine/i386-windows/libntdll.a \
         lib/wine/aarch64-windows/libwinecrt0.a lib/wine/aarch64-windows/libntdll.a; do
  [[ -e "$WINE/$f" ]] || { echo "The one Wine has no $f (runtime/wine/build.sh)" >&2; exit 1; }
done
rm -rf "$SDK"; mkdir -p "$SDK/bin" "$SDK"/lib/wine/{i386,aarch64}-windows "$W/bin"
cp -c "$WINE/bin/winebuild" "$SDK/bin/"
for a in i386 aarch64; do cp -c "$WINE/lib/wine/$a-windows"/*.a "$SDK/lib/wine/$a-windows/"; done

driver_source mtld3d "$MTLD3D_URL" "$MTLD3D_REV" $PATCHES; s="$SRC"
# Its build names the version from the tag: an older clone that already has the commit may lack it.
git -C "$s" rev-parse -q --verify "refs/tags/$MTLD3D_TAG" >/dev/null || git -C "$s" fetch -q origin "refs/tags/${MTLD3D_TAG}:refs/tags/${MTLD3D_TAG}"
[[ "$(git -C "$s" rev-parse "refs/tags/${MTLD3D_TAG}^{commit}")" == "$MTLD3D_REV" ]] || { echo "$MTLD3D_TAG is not $MTLD3D_REV" >&2; exit 1; }
RUST="$(rustup run "$RUST_VERSION" rustc --print sysroot)"
llvmbin="$RUST/lib/rustlib/aarch64-apple-darwin/bin"
# rust-lld and llvm-ar choose how they behave from the name they are started under (MTLd3D's setup-rust).
ln -sf "$llvmbin/rust-lld" "$W/bin/lld-link"; ln -sf "$llvmbin/llvm-ar" "$W/bin/llvm-lib"
export PATH="$RUST/bin:$W/bin:$PATH" WINE_SDK="$SDK" LLVM_MINGW="$MINGW" LLVM_AR="$llvmbin/llvm-ar"
[[ "$(rustc --version)" == "rustc $RUST_VERSION "* ]] || { echo "Another Rust than $RUST_VERSION: $(rustc --version)" >&2; exit 1; }
# The build folder is mapped out of every file. cc-rs puts CFLAGS before MTLd3D's own flags per target.
export CFLAGS="-DNDEBUG $PATHMAP" CXXFLAGS="-DNDEBUG $PATHMAP"
for t in i686 aarch64 arm64ec; do export "CC_${t}_pc_windows_msvc=$MINGW/bin/clang" "CXX_${t}_pc_windows_msvc=$MINGW/bin/clang++"; done
# As in its Makefile: cc-rs adds it to the target's flags in windows/.cargo/config.toml.
export CXXFLAGS_arm64ec_pc_windows_msvc="-include $s/windows/snmalloc_arm64ec.h"
REMAP="--remap-path-prefix=$MGT_ROOT=."
map=(); for t in i686-pc-windows-msvc aarch64-pc-windows-msvc arm64ec-pc-windows-msvc; do map+=(--config "target.$t.rustflags=['$REMAP']"); done
T="$s/windows/target"; I="$T/i686-pc-windows-msvc/production"; A="$T/aarch64-pc-windows-msvc/production"
E="$T/arm64ec-pc-windows-msvc/production"; X="$W/arm64x"; X32="$W/i686"
rm -rf "$OUT" "$X" "$X32"; mkdir -p "$OUT"/{aarch64-windows,i386-windows,aarch64-unix} "$X" "$X32"
staticlib() { # target, crate
  (cd "$s/windows" && cargo rustc $map --locked --profile production --target "$1" -p "$2" --crate-type staticlib)
}
resource() { # dll name, .res: the version Wine's own d3d9 and d3d8 carry
  "$MINGW/bin/llvm-rc" -DD3D_FILE_VERSION=5,3,1,904 '-DD3D_FILE_VERSION_STR="5.3.1.904"' "-DD3D_FILE_NAME=\"$1.dll\"" -FO "$2" "$s/windows/version.rc"
}

# 1. 32-bit: each crate as a static library, then one link.
CRT="$MINGW/i686-w64-mingw32/lib"; libs=()
for l in mingw32 mingwex ucrt gdi32 advapi32 user32 kernel32 mincore ws2_32 userenv bcrypt dbghelp synchronization; do libs+=("$CRT/lib$l.a"); done
RT="$("$MINGW/bin/clang" --target=i686-w64-mingw32 -print-libgcc-file-name)"
for c in mtld3d d3d9 d3d8; do staticlib i686-pc-windows-msvc $c; done
for l in mtld3d:shim/mtld3d.def d3d9:d3d9/d3d9.def d3d8:d3d8/d3d8.def; do
  n="${l%%:*}"; res=()
  [[ $n == mtld3d ]] || { resource $n "$X32/$n.res"; res=("$X32/$n.res"); }
  lld-link -lldmingw /dll /machine:x86 /nodefaultlib /opt:ref,icf /largeaddressaware /Brepro /entry:DllMainCRTStartup \
    "/def:$s/windows/${l#*:}" /debug "/pdb:$X32/$n.pdb" "/pdbaltpath:$n.pdb" "/out:$X32/$n.dll" \
    "$CRT/dllcrt2.o" "$I/$n.lib" $res "${libs[@]}" "$RT" "$SDK/lib/wine/i386-windows/libntdll.a"
done
cp "$X32/d3d9.dll" "$X32/d3d8.dll" "$X32/mtld3d.dll" "$OUT/i386-windows/"
# 2. 64-bit (ARM64X): each crate as a static library per half, then one link.
CRT="$MINGW/aarch64-w64-mingw32/lib"; libs=()
for l in mingw32 mingwex ucrt kernel32 mincore user32 advapi32 gdi32 ws2_32 userenv bcrypt dbghelp; do libs+=("$CRT/lib$l.a"); done
for t in aarch64-pc-windows-msvc arm64ec-pc-windows-msvc; do for c in mtld3d d3d9; do staticlib $t $c; done; done
for l in mtld3d:shim/mtld3d.def d3d9:d3d9/d3d9.def; do
  n="${l%%:*}"; def="$s/windows/${l#*:}"; res=()
  [[ $n == mtld3d ]] || { resource $n "$X/$n.res"; res=("$X/$n.res"); }
  "$MINGW/bin/lld-link" -lldmingw /dll /machine:arm64x /nodefaultlib /opt:ref,icf /Brepro /entry:DllMainCRTStartup \
    "/def:$def" "/defarm64native:$def" /debug "/pdb:$X/$n.pdb" "/pdbaltpath:$n.pdb" "/out:$X/$n.dll" \
    "$CRT/dllcrt2.o" "$A/$n.lib" "$E/$n.lib" $res "${libs[@]}" "$SDK/lib/wine/aarch64-windows/libntdll.a"
  cp "$X/$n.dll" "$OUT/aarch64-windows/"
done
# 3. Wine's builtin signatures.
for f in "$OUT"/{i386,aarch64}-windows/*.dll; do "$SDK/bin/winebuild" --builtin "$f"; done
# 4. The Mac half.
(cd "$s/unix" && RUSTFLAGS="$REMAP" cargo rustc --locked --profile production --target aarch64-apple-darwin -p mtld3d-unix \
  --crate-type cdylib -- -C link-arg=-Wl,-install_name,@rpath/mtld3d.so)
cp "$s/unix/target/aarch64-apple-darwin/production/libmtld3d_unix.dylib" "$OUT/aarch64-unix/mtld3d.so"
strip -S "$OUT/aarch64-unix/mtld3d.so" 2>/dev/null

cp "$s/LICENSE" "$OUT/"; cp "$s/mtld3d.conf" "$OUT/mtld3d.conf.sample"; echo "$MTLD3D_TAG" > "$OUT/VERSION"
for f in "$OUT"/*-windows/*.dll "$OUT/aarch64-unix/mtld3d.so"; do
  grep -qaF "$MTLD3D_TAG" "$f" || { echo "${f#$OUT/} is not stamped $MTLD3D_TAG" >&2; exit 1; }
  # A production build carries no assertion of C code (its Makefile's production-assert-gate).
  if grep -qaF 'assert fail: {} in {} on {} ' "$f"; then echo "${f#$OUT/} has snmalloc's debug checks" >&2; exit 1; fi
done
no_paths "$OUT"
codesign --force --options runtime "${TS[@]}" -s "$SIGN_ID" "$OUT/aarch64-unix/mtld3d.so"
echo "Built $OUT ($MTLD3D_TAG, from source)"
