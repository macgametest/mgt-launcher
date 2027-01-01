# What the Kiln build shares (source it). Kiln is a Vulkan driver on Metal for id Tech's Vulkan games
# under Wine, made from the Metal renderer of DOOM Eternal Recomp (NightSightProductions, MIT), SPIRV-Cross and the
# Vulkan headers (Khronos, Apache 2.0). The sources are kept in sources/ at the commits below; our changes to the
# renderer are patches/*.patch, the driver's own code is src/.
source "${${(%):-%x}:A:h:h}/common.sh"
IDM_HERE="$MGT_ROOT/drivers/kiln"
IDM_WORK="$MGT_BUILD/kiln"
RENDER_URL=https://github.com/NightSightProductions/DOOM-Eternal-Recomp.git
RENDER_REV=ee26950b3c                                # main on 2026-12-05 (one commit); full id resolved by git
SPVC_URL=https://github.com/KhronosGroup/SPIRV-Cross.git
SPVC_TAG=vulkan-sdk-1.4.363.0
SPVC_REV=f11ba9f0b21ba8fc15153d50a2a1ae31ab1cf8f7   # the tag's commit
VKH_URL=https://github.com/KhronosGroup/Vulkan-Headers.git
VKH_REV=6802bb4733b63ed5efd3adb308a6c885ef180ea1    # vulkan-sdk-1.4.363.0 (the same SDK as SPIRV-Cross)
mkdir -p "$IDM_WORK"

# The renderer's source without its "framework" submodule (the recompiler: not used, not fetched).
render_source() {
  local src="$MGT_SRC/doom-eternal-recomp"
  if [[ ! -e "$src/.git" ]]; then
    mkdir -p "$MGT_SRC"
    git clone -q --filter=blob:none --no-checkout "$RENDER_URL" "$src"
  fi
  git -C "$src" config submodule.framework.update none
  driver_source doom-eternal-recomp "$RENDER_URL" "$RENDER_REV" "$IDM_HERE"/patches/*.patch(N)
  RENDER_SRC="$SRC"
}
spvc_source() {
  driver_source SPIRV-Cross-idtech "$SPVC_URL" "$SPVC_REV"
  SPVC_SRC="$SRC"
}
# What decides how a shader is converted: these files and SPIRV-Cross's revision (CONVERTER_ID, build.sh)
CONVERTER_FILES=(convert.cpp minmax.inc conv.h nvmesh.cpp pervtx.cpp)
converter_print() {   # <folder with those files>: their fingerprint
  local f; { print -r -- "$SPVC_REV"; for f in $CONVERTER_FILES; do print -r -- "== $f"; cat "$1/$f"; done } | shasum -a 256 | cut -c1-32
}
vkh_source() {   # the Vulkan headers the driver is compiled against (only include/ is used)
  SHALLOW=1 driver_source Vulkan-Headers-idtech "$VKH_URL" "$VKH_REV"
  VKH_SRC="$SRC"
}
