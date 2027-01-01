#!/bin/zsh
# Builds WineMetalGL (MetalSharp's OpenGL on Metal) with our patches/*.patch, into out/<target>/winemetalgl. Takes Wine's
# headers from the one Wine's source (runtime/wine/build.sh).
set -euo pipefail
source "${0:A:h:h}/common.sh"
WMGL_TAG=winemetalgl-4.8.1
WMGL_REV=df38faea8c19061b4f15f1496405d66ff4a52e2e   # the tag's commit
W="$MGT_BUILD/winemetalgl"; r="$MGT_OUT/winemetalgl"
[[ -f "$WINE_STAGE/wine-src/include/windef.h" ]] || { echo "The one Wine's source is not there yet (runtime/wine/build.sh)" >&2; exit 1; }
driver_source WineMetalGL https://github.com/metalsharp/WineMetalGL.git "$WMGL_REV" "${0:A:h}"/patches/*.patch; g="$SRC"
cmake -S "$g" -B "$g/build/arm64-release" -G Ninja -DWMGL_HOST_ONLY=ON -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_C_COMPILER=/usr/bin/clang -DCMAKE_CXX_COMPILER=/usr/bin/clang++ \
  "-DCMAKE_C_FLAGS=$PATHMAP" "-DCMAKE_CXX_FLAGS=$PATHMAP" \
  "-DCMAKE_OBJC_FLAGS=$PATHMAP" "-DCMAKE_OBJCXX_FLAGS=$PATHMAP" >/dev/null
cmake --build "$g/build/arm64-release" --target winemetalgl_core -j"$JOBS" >/dev/null
# No module carries the folder it was built in (patches/0002 gives the script WMGL_CFLAGS).
rm -rf "$W/obj"
WMGL_CFLAGS="$PATHMAP" sh "$g/scripts/build-wine-module-arm64.sh" "$WINE_STAGE/wine-src" "$W"
rm -rf "$r"; mkdir -p "$r/aarch64-windows" "$r/i386-windows" "$r/aarch64-unix"
for arch in aarch64 i386; do cp "$W/$arch-windows/winemetalgl.dll" "$W/$arch-windows/opengl32.dll" "$r/$arch-windows/"; done
cp "$W/aarch64-unix/winemetalgl.so" "$W/aarch64-unix/libwinemetalgl.dylib" "$r/aarch64-unix/"
wine_builtin "$r"/*-windows/opengl32.dll   # the forwarder has no signature of its own
cp "$g/LICENSE" "$r/LICENSE"
echo "$WMGL_TAG" > "$r/VERSION"
no_paths "$r"
echo "Built $r ($WMGL_TAG)"
