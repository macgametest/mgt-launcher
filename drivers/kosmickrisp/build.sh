#!/bin/zsh
# Builds the id Tech KosmicKrisp (the regular "KosmicKrisp" choice): Mesa + patches/*.patch, into
# out/<target>/kosmickrisp (VERSION.txt and SHA256.txt, which the app build checks). Fetch Mesa first: MESA_VERSION=26.3.3 drivers/mesa/fetch.sh.
# Its shader cache value and ids are fixed (patch 0004): cache-decision.txt says whether an update keeps the saved shaders.
set -euo pipefail
MESA_VERSION=26.3.3   # its own; the DXVK and Detroit builds stay on drivers/mesa's
source "${0:A:h:h}/mesa/common.sh"
source "${0:A:h:h}/cache.sh"
WORK="$MGT_BUILD/kosmickrisp"; OUT="$MGT_OUT/kosmickrisp"; PATCHES="${0:A:h}/patches"
cache_decision "${0:A:h}" "${0:A}" "$MESA_DIR/common.sh" "$MESA_DIR/arm64-darwin.ini" "Mesa $MESA_VERSION" "$PATCHES"/*.patch
mesa_tools
mesa_fresh "$WORK"
mesa_source "$WORK" "$PATCHES" "1795099302 +0300"
mkdir -p "$OUT"
mesa_driver "$SRC" "$WORK/build-$MESA_VERSION"
cp "$LIB" "$OUT/"
# named without a folder; the app keeps it beside its library (graphics/kosmickrisp) and writes "./" there
mesa_icd "$WORK/build-$MESA_VERSION" libvulkan_kosmickrisp.dylib "$OUT/kosmickrisp_icd.json"
patches=$(cd "$PATCHES" && ls *.patch | tr '\n' ' ')
{ echo "Mesa $MESA_VERSION, KosmicKrisp, MGT id Tech patches: $patches"
  echo "arm64, minimum macOS 26.0."; } > "$OUT/VERSION.txt"
shasum -a 256 "$OUT/libvulkan_kosmickrisp.dylib" | cut -d' ' -f1 > "$OUT/SHA256.txt"
mesa_no_paths "$OUT"
echo "Built $OUT (Mesa $MESA_VERSION)"
