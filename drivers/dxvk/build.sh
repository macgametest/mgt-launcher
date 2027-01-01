#!/bin/zsh
# Builds DXVK (MetalSharp's DXVK-MacOS) with our patch, as ARM64X and 32-bit modules, into out/<target>/dxvk. Debug
# builds only; its Vulkan drivers are kosmickrisp/ and moltenvk/ in this folder.
set -euo pipefail
source "${0:A:h:h}/common.sh"
DXVK_TAG=v3.1.1-macos.3
DXVK_REV=a7ed93c450a215fbd96f59d9f6129ef46b92de65   # the tag's commit
HERE="${0:A:h}"; W="$MGT_BUILD/dxvk"; r="$MGT_OUT/dxvk"
# patches-dxvk-macos: the fork's own MoltenVK patch to its shader compiler, as its release workflow applies it (a copy
# from its source). patches: ours (runs on KosmicKrisp too, and marks unmapped memory for the Wine patch 1007).
driver_source DXVK-MacOS https://github.com/metalsharp/DXVK-MacOS.git "$DXVK_REV" \
  "subprojects/dxbc-spirv=$HERE/patches-dxvk-macos/dxbc-spirv-moltenvk.patch" "$HERE"/patches/*.patch
[[ -f "$W/arm64x/build.ninja" ]] || meson setup "$W/arm64x" "$SRC" --cross-file "$SRC/build-arm64x.txt" --buildtype release -Db_ndebug=if-release
[[ -f "$W/i386/build.ninja" ]] || meson setup "$W/i386" "$SRC" --cross-file "$SRC/build-win32.txt" --buildtype release -Db_ndebug=if-release
ninja -C "$W/arm64x" -j"$JOBS"
ninja -C "$W/i386" -j"$JOBS"
rm -rf "$r"; mkdir -p "$r/aarch64-windows" "$r/i386-windows"
for f in d3d9/d3d9 d3d10/d3d10core d3d11/d3d11 dxgi/dxgi d3d8/d3d8; do
  name="${f:t}.dll"
  [[ -f "$W/arm64x/src/$f.dll" ]] && cp "$W/arm64x/src/$f.dll" "$r/aarch64-windows/$name"
  [[ -f "$W/i386/src/$f.dll" ]] && cp "$W/i386/src/$f.dll" "$r/i386-windows/$name"
done
wine_builtin "$r"/*-windows/*.dll
cp "$SRC/LICENSE" "$r/LICENSE"
echo "$DXVK_TAG" > "$r/VERSION"
no_paths "$r"
echo "Built $r ($DXVK_TAG)"
