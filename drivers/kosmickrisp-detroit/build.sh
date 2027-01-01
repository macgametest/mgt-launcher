#!/bin/zsh
# Builds the Detroit-only KosmicKrisp ("MGT Detroit" in the app; "KosmicKrisp (Detroit)" until 2026-12-30): Mesa + patches/*.patch (0001-0003 are copies of the id
# Tech patches as they were when this driver was made; 01xx are Detroit's own), into out/<target>/kosmickrisp-detroit.
# It has its own source and build folder, so it never touches the id Tech driver, and changed id Tech patches never
# change this one: a finished Detroit shader build stays valid (the driver's cache id is fixed by a patch, not taken
# from the build). Run drivers/mesa/fetch.sh first. DEV=1 keeps the source tree as it is (make-patch.sh).
set -euo pipefail
source "${0:A:h:h}/mesa/common.sh"
WORK="$MGT_BUILD/kosmickrisp-detroit"; OUT="$MGT_OUT/kosmickrisp-detroit"; PATCHES="${0:A:h}/patches"
mesa_tools
mesa_fresh "$WORK"
mesa_source "$WORK" "$PATCHES" "1795177006 +0300"
mkdir -p "$OUT"
mesa_driver "$SRC" "$WORK/build-$MESA_VERSION"
# Its own file name: the app finds the id Tech driver by name (graphics/kosmickrisp).
cp "$LIB" "$OUT/libvulkan_kosmickrisp_detroit.dylib"
install_name_tool -id libvulkan_kosmickrisp_detroit.dylib "$OUT/libvulkan_kosmickrisp_detroit.dylib" 2>/dev/null || true
codesign --force --sign - "$OUT/libvulkan_kosmickrisp_detroit.dylib" 2>/dev/null
mesa_icd "$WORK/build-$MESA_VERSION" ./libvulkan_kosmickrisp_detroit.dylib "$OUT/kosmickrisp_icd.json"
patches=$(cd "$PATCHES" && ls *.patch | tr '\n' ' ')
{ echo "Mesa $MESA_VERSION, KosmicKrisp, MGT Detroit patches: $patches${DEV:+ (DEV build: source tree as it was)}"
  echo "arm64, minimum macOS 26.0."; } > "$OUT/VERSION.txt"
shasum -a 256 "$OUT/libvulkan_kosmickrisp_detroit.dylib" | cut -d' ' -f1 > "$OUT/SHA256.txt"
mesa_no_paths "$OUT"
echo "Built $OUT (Mesa $MESA_VERSION)"
