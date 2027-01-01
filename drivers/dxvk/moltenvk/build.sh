#!/bin/zsh
# Builds the MoltenVK that DXVK's debug choice "DXVK on MoltenVK" uses: MetalSharp's, from VKD3D-Proton-MacOS at the
# commit below. It is built with that project's own two scripts, which hold the whole recipe: MoltenVK 5189f8de +
# patches/moltenvk, the SPIRV-Cross MoltenVK names + patches/spirv-cross, Metal's private API and the key its pipeline
# caches are kept under. Only its MoltenVK is fetched and built. Output: out/<target>/dxvk-moltenvk
# The file the old project had matches none of its local builds, so it has to be tested again (debug builds only).
#   SIGN_ID    signing identity (default "Developer ID Application")
set -euo pipefail
HERE="${0:A:h}"
source "${HERE:h:h}/common.sh"
REV=9daabeac231b7445abb80e2c7430c44412ad6ee8
OUT="$MGT_OUT/dxvk-moltenvk"
SHALLOW=1 driver_source VKD3D-Proton-MacOS https://github.com/metalsharp/VKD3D-Proton-MacOS.git "$REV"; v="$SRC"
"$v/scripts/fetch-sources.sh" moltenvk
m="$v/sources/MoltenVK"
[[ "$(git -C "$m" rev-parse HEAD~1)" == 5189f8de* && "$(git -C "$m" log -1 --format=%s)" == "MetalSharp MoltenVK"* ]] \
  || { echo "$m is not 5189f8de + the recipe's patch" >&2; exit 1; }
ext=(); [[ -d "$m/External/build" && "${FETCH:-0}" != 1 ]] || ext=(--externals)
mkdir -p "$MGT_BUILD/dxvk-moltenvk"
(cd "$v" && TMPDIR="$MGT_BUILD/dxvk-moltenvk" scripts/build-moltenvk.sh "${ext[@]}" > "$MGT_BUILD/dxvk-moltenvk.log" 2>&1) \
  || { grep -E "error:|FAILED" "$MGT_BUILD/dxvk-moltenvk.log" | head -20; tail -n 5 "$MGT_BUILD/dxvk-moltenvk.log"; exit 1; }
rm -rf "$OUT"; mkdir -p "$OUT"
cp "$v/artifacts/mvk-new/libMoltenVK.dylib" "$HERE/MoltenVK_icd.json" "$OUT/"
no_paths "$OUT"
codesign --force --options runtime --timestamp=none -s "${SIGN_ID:-Developer ID Application}" "$OUT/libMoltenVK.dylib"
echo "VKD3D-Proton-MacOS ${REV[1,7]}: MoltenVK 5189f8de + its patches" > "$OUT/VERSION.txt"
echo "Built $OUT ($(cat "$OUT/VERSION.txt"))"
