#!/bin/zsh
# Builds the KosmicKrisp used only by the DXVK path: Mesa + patches/*.patch, into out/<target>/dxvk-kosmickrisp.
# Run drivers/mesa/fetch.sh first. not-ported-26.3/ holds older patches that are not applied.
set -euo pipefail
source "${0:A:h:h:h}/mesa/common.sh"
WORK="$MGT_BUILD/dxvk-kosmickrisp"; OUT="$MGT_OUT/dxvk-kosmickrisp"
mesa_tools
mesa_fresh "$WORK"
mesa_source "$WORK" "${0:A:h}/patches" "1795098123 +0300"
mkdir -p "$OUT"
mesa_driver "$SRC" "$WORK/build-$MESA_VERSION"
cp "$LIB" "$OUT/"
mesa_icd "$WORK/build-$MESA_VERSION" ./libvulkan_kosmickrisp.dylib "$OUT/kosmickrisp_icd.json"
echo "$MESA_VERSION" > "$OUT/VERSION.txt"
shasum -a 256 "$OUT/libvulkan_kosmickrisp.dylib" | cut -d' ' -f1 > "$OUT/SHA256.txt"
mesa_no_paths "$OUT"
echo "Built $OUT (Mesa $MESA_VERSION)"
