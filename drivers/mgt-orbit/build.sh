#!/bin/zsh
# Builds MGT Orbit: MGT Kiln with what Kitten Space Agency needs, as a driver of its own that only this game uses, so its
# changes never touch Kiln's other games or their shader caches. Source: drivers/kiln as it is now, with kiln-src.patch
# on its src/, our files in src/, and renderer-patches/ on the renderer after Kiln's own patches. No DLSS parts (the game
# asks for none). ORIGINS.md says where the parts come from.
# Output: out/<target>/mgt-orbit, or KILN_OUT for one to try beside it (library, icd.json, VERSION.txt, SHA256.txt, CACHE_ID, licences).
# Its version is in VERSION, raised by hand for each build that goes into an app (build-addon.sh reads it too).
# A change of drivers/kiln that no longer fits stops here: refit the patch.
set -euo pipefail
source "${0:A:h}/../common.sh"
HERE="$MGT_ROOT/drivers/mgt-orbit"; WORK="$MGT_BUILD/mgt-orbit"; TREE="$WORK/kiln"
rm -rf "${TREE:?}"; mkdir -p "$TREE"
cp -R "$MGT_ROOT/drivers/kiln/"{build.sh,common.sh,CONVERTER_ID,patches,src,tools} "$TREE/"
(cd "$TREE" && patch -p1 -s --no-backup-if-mismatch -F0 < "$HERE/kiln-src.patch") || { echo "Does not apply: kiln-src.patch" >&2; exit 1; }
cp "$HERE"/src/* "$TREE/src/"
cp "$HERE/CONVERTER_ID" "$TREE/CONVERTER_ID"
DIRTY=; [[ -z "$(git -C "$MGT_ROOT" status --porcelain -- drivers/kiln drivers/mgt-orbit)" ]] || DIRTY=+
VERSION="MGT Orbit $(<"$HERE/VERSION")$DIRTY ($(git -C "$MGT_ROOT" rev-parse --short HEAD))"
# Kiln's own scripts, told where this tree is and what differs. Each line must be there exactly once.
python3 -I -B - "$TREE" "$VERSION" "$HERE" <<'P'
import sys
tree, version, here = sys.argv[1:]
def once(name, pairs):
    path = f"{tree}/{name}"; text = open(path, encoding="utf-8").read()
    for old, new in pairs:
        if text.count(old) != 1: sys.exit(f"drivers/kiln/{name} changed, build.sh here must follow: {old[:70]}")
        text = text.replace(old, new)
    open(path, "w", encoding="utf-8").write(text)
once("common.sh", [
    ('source "${${(%):-%x}:A:h:h}/common.sh"', f'source "{here}/../common.sh"'),
    ('IDM_HERE="$MGT_ROOT/drivers/kiln"', f'IDM_HERE="{tree}"'),
    ('IDM_WORK="$MGT_BUILD/kiln"', 'IDM_WORK="$MGT_BUILD/mgt-orbit"'),
    # the kept source stays as MGT Kiln has it: ours is a copy with renderer-patches/ on top
    ('  RENDER_SRC="$SRC"\n', '  RENDER_SRC="$IDM_WORK/renderer"; rm -rf "${RENDER_SRC:?}"; mkdir -p "$RENDER_SRC"; cp -R "$SRC/src" "$SRC/LICENSE" "$RENDER_SRC/"\n'
        f'  local p; for p in "{here}"/renderer-patches/*.patch; do (cd "$RENDER_SRC" && patch -p1 -s --no-backup-if-mismatch < "$p") || {{ echo "Does not apply: $p" >&2; exit 1; }}; done\n')])
once("build.sh", [
    ('ROOT="${IDM_HERE:h:h}"\n', ''),
    ('KILN_DIRTY=; [[ -z "$(git -C "$ROOT" status --porcelain -- drivers/kiln)" ]] || KILN_DIRTY=+\n', ''),
    ('KILN_VERSION="MGT Kiln $(<"$IDM_HERE/VERSION") ($(git -C "$ROOT" rev-parse --short HEAD)$KILN_DIRTY)"', f'KILN_VERSION="{version}"'),
    ('LIB="$OUT/libvulkan_kiln.dylib"', 'LIB="$OUT/libvulkan_orbit.dylib"'),
    ('-install_name libvulkan_kiln.dylib', '-install_name libvulkan_orbit.dylib'),
    ('"library_path": "./libvulkan_kiln.dylib"', '"library_path": "./libvulkan_orbit.dylib"'),
    ('OURS=(icd ', 'OURS=(ksa ksafx ksafg tess detroit secondary icd '),
    ('_vk_icdGetPhysicalDeviceProcAddr)', "_vk_icdGetPhysicalDeviceProcAddr '_ksaMtl*' '_vkCmd*KSA')"),
    ('echo kiln > "$OUT/CACHE_ID"', 'echo mgt-orbit > "$OUT/CACHE_ID"')])
P
export KILN_OUT="${KILN_OUT:-$MGT_OUT/mgt-orbit}" MGT_WITHOUT_DLSS=1
zsh "$TREE/build.sh"
cp "$HERE/addon/LICENSE-ksa-macos-port.txt" "$KILN_OUT/"
no_paths "$KILN_OUT"
