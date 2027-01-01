#!/bin/zsh
# Builds dxmt9 (Direct3D 9 on Metal 4) from source for the one Wine, as Wine modules, into out/<target>/trials/dxmt9: a debug
# driver to compare with MTLd3D. Then: drivers/install-trial-driver.sh out/arm64/trials/dxmt9 "dxmt9 0.2.2" mtld3d
# The steps are those of its release (release.yml), but with -Dwine_builtin_dll=true ("Wine runtime builtin", docs/build.md):
# our launcher takes a driver from its own folder on Wine's DLL path. Its build asks for uv and a Python of uv's; it takes the
# one named by VIRTUAL_ENV instead, so nothing is downloaded. Only the finished one Wine is read.
set -euo pipefail
source "${0:A:h:h}/common.sh"
DXMT9_TAG=v0.2.2
DXMT9_REV=4c078b2d6dcfb259d55bd1d1d2be81ddbe0017f4   # the tag's commit
OUT="$MGT_OUT/trials/dxmt9"; W="$MGT_BUILD/trials/dxmt9"; WINE="$MGT_OUT/wine"; SDK="$W/wine-sdk"
MINGW="$MGT_TOOLCHAIN/llvm-mingw"; HOST_PATH="/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export MACOSX_DEPLOYMENT_TARGET=26.0
driver_source dxmt9 https://github.com/dfdgsdfg/dxmt9.git "$DXMT9_REV" "${0:A:h}"/patches/*.patch
rm -rf "$W" "$OUT"; mkdir -p "$W" "$SDK/bin" "$SDK"/lib/wine/{i386,aarch64}-windows "$OUT"/{aarch64-windows,i386-windows,aarch64-unix}
cp -cR "$SRC" "$W/src"; s="$W/src"
cp -c "$WINE/bin/winebuild" "$SDK/bin/"
for a in i386 aarch64; do cp -c "$WINE/lib/wine/$a-windows"/*.a "$SDK/lib/wine/$a-windows/"; done
mkdir -p "$s/.venv/bin"; ln -s "$(PATH="$HOST_PATH" whence -p python3.14)" "$s/.venv/bin/python"
export VIRTUAL_ENV="$s/.venv"

# The build folder is mapped out of every file. Later machine files replace the option lists of dxmt9's own, so theirs are repeated.
machine() { # name, flags...
  local list="'${(j:', ':)@[2,-1]}'"
  print -l "[built-in options]" "c_args = [$list, '$PATHMAP']" "cpp_args = [$list, '$PATHMAP']" > "$W/$1.ini"
}
machine x86 -msse3 -mssse3 -mpopcnt; print -l "c_link_args = ['-static']" "cpp_link_args = ['-static']" >> "$W/x86.ini"
machine arm64ec -DNDEBUG; machine arm64 -DNDEBUG
machine mac -arch arm64; print -l "objc_args = ['-arch', 'arm64', '$PATHMAP']" "objcpp_args = ['-arch', 'arm64', '$PATHMAP']" >> "$W/mac.ini"
common=(--buildtype=release -Ddxmt9_bridge_perf_counters=false -Ddxmt9_werror=false -Dbuild_tests=false)
pe() { # name, dxmt9's cross file, more...
  PATH="$MINGW/bin:$HOST_PATH" meson setup "$W/$1" "$s" --cross-file "$s/cross/$2.ini" --cross-file "$W/$1.ini" $common \
    -Dwine_builtin_dll=true "-Dwine_install_path=$SDK" "${@[3,-1]}"
  PATH="$MINGW/bin:$HOST_PATH" meson compile -C "$W/$1"
}
# 1. The Mac half, for the window table our Wine publishes. The Wine it is linked against is only named (stubs).
PATH="$HOST_PATH" meson setup "$W/mac" "$s" --native-file "$s/cross/arm64-macos.ini" --native-file "$W/mac.ini" $common \
  -Db_lto=true -Db_lto_mode=thin -Dwine_unix_link_stubs=true
PATH="$HOST_PATH" meson compile -C "$W/mac" winemetal_dxmt9
cp "$W/mac/src/winemetal/unix/winemetal_dxmt9.so" "$OUT/aarch64-unix/"
# 2. 32-bit.
pe x86 i686-windows -Db_lto=true -Db_lto_mode=thin
cp "$W/x86/src/win32/d3d9.dll" "$W/x86/src/winemetal/winemetal_dxmt9.dll" "$OUT/i386-windows/"
# 3. 64-bit (ARM64X): both halves, then one link (without link-time optimization, as its makers do).
pe arm64ec arm64ec-windows; pe arm64 aarch64-windows
PATH="$MINGW/bin:$HOST_PATH" "$s/scripts/run_python.sh" "$s/scripts/tools/link_arm64x.py" --arm64ec-build-dir "$W/arm64ec" \
  --arm64-build-dir "$W/arm64" --output-dir "$W/arm64x" --mingw-root "$MINGW" --wine-install-path "$SDK" --winebuild "$SDK/bin/winebuild"
cp "$W/arm64x/src/win32/d3d9.dll" "$W/arm64x/src/winemetal/winemetal_dxmt9.dll" "$OUT/aarch64-windows/"

for f in "$OUT"/i386-windows/*.dll; do
  imports="$("$MINGW/bin/llvm-readobj" --coff-imports "$f")"
  # Wine loads only its own modules from a driver's folder, so the C++ runtime must be inside (as in the 64-bit files).
  if grep -qiE 'Name: lib.*\.dll' <<< "$imports"; then echo "${f#$OUT/} needs a runtime library of its own" >&2; exit 1; fi
done
strip -S "$OUT/aarch64-unix/winemetal_dxmt9.so" 2>/dev/null
# Wine's empty placeholders for the module only this driver has: the launcher adds them to a setup that uses it (launch.py
# add_placeholders); made as the app's own are (app/scripts/build_app.sh).
mkdir -p "$OUT"/placeholders/{system32,syswow64}
"${0:A:h:h}/placeholder/build.sh" "$OUT/placeholders/system32/winemetal_dxmt9.dll"
"$WINE/bin/winebuild" --fake-module -o "$OUT/placeholders/syswow64/winemetal_dxmt9.dll" -b i386-windows --dll "$OUT/i386-windows/winemetal_dxmt9.dll"
cp "$s/LICENSE" "$OUT/"; echo "$DXMT9_TAG" > "$OUT/VERSION"; echo dxmt9 > "$OUT/CACHE_ID"   # one cache for every build of it
no_paths "$OUT"
codesign --force --sign - "$OUT/aarch64-unix/winemetal_dxmt9.so"
echo "Built $OUT ($DXMT9_TAG, from source)"
