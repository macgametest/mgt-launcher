#!/bin/zsh
# Puts a built graphics part into Application Support/MGT Launcher/Drivers/<name>/, which the app lists without being
# rebuilt (every debug driver without an app build). The game window's reload button (debug builds)
# reads the folder again. The Graphics menu shows it under DirectX as "<path> · <name>" (DXVK, DXMT, Mullion,
# MTLd3D, WineMetalGL; debug builds only), under Vulkan when <graphics> is vulkan.
#
#   drivers/install-trial-driver.sh <build folder> "<name>" <dxvk|dxmt|mullion|mtld3d|winemetalgl|vulkan>
#   e.g. drivers/install-trial-driver.sh out/arm64/mullion-trial "Mullion trial" mullion
#
# The build folder holds a Vulkan driver (one lib*.dylib at its top), that path's modules (aarch64-windows,
# i386-windows, aarch64-unix, nvext), or both; what is missing comes from the app at launch. A Vulkan driver gets
# icd.json; driver.json is the format DriverStore reads. A folder of that name is replaced.
# A file CACHE_ID in the build folder (one word) names the driver's shader caches: builds installed under other names go
# on with them. Only for a driver that raises its cache's revision when its converted shaders change. MGT Kiln's is "kiln":
# it uses the caches of the app's own.
# MGT_SUPPORT_DIR=<folder> installs into a scratch support folder.
set -euo pipefail
SRC="${1:?build folder}"; NAME="${2:?name}"; GRAPHICS="${3:?dxvk, dxmt, mullion, mtld3d, winemetalgl or vulkan}"
[[ "$GRAPHICS" == (dxvk|dxmt|mullion|mtld3d|winemetalgl|vulkan) ]] || { echo "graphics must be dxvk, dxmt, mullion, mtld3d, winemetalgl or vulkan" >&2; exit 1; }
[[ "$NAME" != */* && "$NAME" != .* ]] || { echo "The name must be a plain folder name." >&2; exit 1; }
LIBS=("$SRC"/lib*.dylib(N))
MODULES=("$SRC"/(aarch64-windows|i386-windows|aarch64-unix|nvext)(N/))
(( ${#LIBS} <= 1 )) || { echo "More than one lib*.dylib in $SRC" >&2; exit 1; }
(( ${#LIBS} == 1 || ${#MODULES} > 0 )) || { echo "No lib*.dylib and no module folders in $SRC" >&2; exit 1; }
[[ "$GRAPHICS" != vulkan || ${#LIBS} == 1 ]] || { echo "A Vulkan driver needs its lib*.dylib" >&2; exit 1; }
SUPPORT="${MGT_SUPPORT_DIR:-$HOME/Library/Application Support/MGT Launcher}"
DEST="$SUPPORT/Drivers/$NAME"
STAGING="$SUPPORT/Drivers/.$NAME.installing"
rm -rf "$STAGING"; mkdir -p "$STAGING"
FILE=""; SHA=""
if (( ${#LIBS} == 1 )); then
  LIB="${LIBS[1]}"; FILE="${LIB:t}"
  cp "$LIB" "$STAGING/"
  codesign --force --sign - "$STAGING/$FILE" 2>/dev/null
  codesign --verify "$STAGING/$FILE"
  SHA=$(shasum -a 256 "$LIB" | cut -d' ' -f1)
fi
for m in $MODULES; do cp -R "$m" "$STAGING/"; done
# Wine's placeholders for modules that only this driver has (launch.py add_placeholders).
[[ -d "$SRC/placeholders" ]] && cp -R "$SRC/placeholders" "$STAGING/"
# Unix-side modules (winemetal.so, mtld3d.so) are loaded by Wine: an ad-hoc signature as for the driver.
for so in "$STAGING"/aarch64-unix/*(N.); do codesign --force --sign - "$so" 2>/dev/null; done
VERSION=""
for v in VERSION.txt VERSION; do [[ -z "$VERSION" && -f "$SRC/$v" ]] && VERSION=$(head -1 "$SRC/$v"); done
[[ "$GRAPHICS" == winemetalgl ]] && VERSION="WineMetalGL ${VERSION#winemetalgl-}"   # the file holds upstream's tag
CACHE_ID=""
if [[ -f "$SRC/CACHE_ID" ]]; then
  CACHE_ID=$(<"$SRC/CACHE_ID")
  [[ "$CACHE_ID" =~ '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$' ]] || { echo "CACHE_ID must be one word of letters, digits, dots, hyphens and underscores." >&2; exit 1; }
fi
[[ -n "$SHA" ]] || SHA=$(cd "$STAGING" && find . -type f -print0 | sort -z | xargs -0 shasum -a 256 | shasum -a 256 | cut -d' ' -f1)
/usr/bin/python3 -I - "$STAGING" "$NAME" "$FILE" "$VERSION" "$SHA" "$GRAPHICS" "$CACHE_ID" <<'EOF'
import json, sys, datetime
staging, name, file, version, sha, graphics, cache_id = sys.argv[1:8]
if file:
    json.dump({"file_format_version": "1.0.1", "ICD": {"library_path": "./" + file, "api_version": "1.4.305"}},
              open(f"{staging}/icd.json", "w"), indent=2)
kind = ("KosmicKrisp" if "kosmickrisp" in file.lower() else "Vulkan") if file else \
       {"mullion": "Mullion", "mtld3d": "MTLd3D", "dxvk": "DXVK", "dxmt": "DXMT", "winemetalgl": "WineMetalGL"}[graphics]
meta = {"name": name, "kind": kind, "version": version, "archs": "arm64", "fileName": file,
        "added": datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z"),
        "sourceSHA256": sha}
if graphics != "vulkan":
    meta["graphics"] = graphics
if cache_id:
    meta["cacheID"] = cache_id
json.dump(meta, open(f"{staging}/driver.json", "w"), indent=2, sort_keys=True)
EOF
for extra in VERSION.txt VERSION LICENSE; do [[ -f "$SRC/$extra" ]] && cp "$SRC/$extra" "$STAGING/"; done
rm -rf "$DEST"; mv "$STAGING" "$DEST"
WHAT=${FILE:-modules}; (( ${#LIBS} == 1 && ${#MODULES} > 0 )) && WHAT="$FILE + modules"
echo "Installed $DEST ($GRAPHICS, $WHAT${VERSION:+, $VERSION}). In the app: game window › reload button, then Graphics."
