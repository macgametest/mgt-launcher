#!/bin/bash
# Assemble and sign MGT Launcher.app from the finished parts in out/<target> (the one Wine, the drivers, Xodus, the packs) and the pinned downloads in downloads/app. Nothing outside the project is used.
#   DEBUG=1   compile with -DDEBUG (test hooks), Developer ID signature, output apps/debug/MGT Launcher.app
#             (otherwise Developer ID + hardened runtime + secure timestamp, output apps/release/MGT Launcher.app;
#             notarize it with scripts/notarize.sh)
#   MGT_APP   where to put the app (default as above)
#   MGT_XBOX=0  without Xbox games
#   VERSION   CFBundleShortVersionString, numbers only (default 1.1.0)
#   RELEASE_LABEL  a pre-release's label, one word (default "beta"); empty for a final release. Only the build number
#             tells pre-releases apart: the app shows "1.1 beta build 1016", its update check compares "1.1.0-beta.1016",
#             the disk image is named with the latter.
#   BUILD_NUMBER  default: app/build-number-base + this repository's commits
#   MGT_FLAVOR=next  MGTNext, the candidate of the next version (debug builds only): the
#             same code with the Wine of MGT_TARGET (a target of its own, for example arm64_next), its own name and bundle id, and its own
#             data folder, named in private/next-data-folder (one absolute path; kept out of the code), or with
#             MGT_NEXT_DATA=default MGT Launcher's usual one, whose setups its Wine then updates. Output
#             apps/next/MGTNext.app.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PROJECT="$(cd "$ROOT/.." && pwd)"
TARGET="${MGT_TARGET:-arm64}"
FLAVOR="${MGT_FLAVOR:-}"
APP_NAME="MGT Launcher"; BUNDLE_ID="com.mgt.launcher"; DATA_FOLDER=""
case "$FLAVOR" in
    "")
        [[ "$TARGET" == arm64 ]] || { echo "MGT Launcher is built for arm64 only (MGT_TARGET=$TARGET; another target: MGT_FLAVOR=next)." >&2; exit 1; } ;;
    next)
        [[ "${DEBUG:-}" == "1" ]] || { echo "MGTNext is a debug build only (DEBUG=1)." >&2; exit 1; }
        [[ "$TARGET" != arm64 && -f "$PROJECT/targets/$TARGET.json" ]] \
            || { echo "MGTNext is built from the next version's target (MGT_TARGET=<a target in targets/ other than arm64>)." >&2; exit 1; }
        if [[ "${MGT_NEXT_DATA:-}" != default ]]; then
            DATA_FOLDER="$(head -n 1 "$PROJECT/private/next-data-folder" 2>/dev/null || true)"
            [[ "$DATA_FOLDER" == /* && "$DATA_FOLDER" != *"<"* && "$DATA_FOLDER" != *"&"* ]] \
                || { echo "private/next-data-folder must hold MGTNext's data folder (one absolute path), or MGT_NEXT_DATA=default." >&2; exit 1; }
        fi
        APP_NAME="MGTNext"; BUNDLE_ID="com.mgt.launcher.next" ;;
    *)
        echo "Unknown MGT_FLAVOR=$FLAVOR (next, or nothing)." >&2; exit 1 ;;
esac
OUT="$PROJECT/out/$TARGET"               # the target's finished parts: its Wine and the parts built against it
BASE="$PROJECT/out/arm64"                # finished parts that do not depend on the Wine: the same for every target
DL="$PROJECT/downloads/app"              # pinned downloads
BUILD="$PROJECT/build/$TARGET/app"
TOOLCHAIN="$PROJECT/build/toolchain"
if [[ "$FLAVOR" == next ]]; then APP="$PROJECT/apps/next/MGTNext.app"
elif [[ "${DEBUG:-}" == "1" ]]; then APP="$PROJECT/apps/debug/MGT Launcher.app"; else APP="$PROJECT/apps/release/MGT Launcher.app"; fi
APP="${MGT_APP:-$APP}"
VERSION="${VERSION:-1.1.0}"
RELEASE_LABEL="${RELEASE_LABEL-beta}"
BUILD_NUMBER="${BUILD_NUMBER:-$(( $(cat "$ROOT/build-number-base") + $(git -C "$PROJECT" rev-list --count HEAD) ))}"
if [[ -n "$RELEASE_LABEL" ]]; then
    RELEASE_VERSION="$VERSION-$RELEASE_LABEL.$BUILD_NUMBER"
    DISPLAY_VERSION="${VERSION%.0} $RELEASE_LABEL build $BUILD_NUMBER"
else
    RELEASE_VERSION="$VERSION"
    DISPLAY_VERSION="$VERSION"
fi
mkdir -p "$BUILD"
# need <folder or file in out/<target>>...: a finished part that is missing stops the build, in debug and release.
need() {
    local part
    for part in "$@"; do
        [[ -e "$OUT/$part" ]] || { echo "Missing: out/$TARGET/$part (build that part first)." >&2; exit 1; }
    done
}
# need_base <folder or file in out/arm64>...: the same for a part that does not depend on the Wine.
need_base() {
    local part
    for part in "$@"; do
        [[ -e "$BASE/$part" ]] || { echo "Missing: out/arm64/$part (build that part first)." >&2; exit 1; }
    done
}
# driver <folder in out/arm64> <folder in Resources/graphics> <file>...: a Vulkan driver (none depends on the Wine).
driver() {
    local from="$1" to="$RES/graphics/$2" file; shift 2
    need_base "$from"
    mkdir -p "$to"
    for file in "$@"; do cp "$BASE/$from/$file" "$to/"; done
}
checked() { # sha256, file
    echo "$1  $2" | shasum -a 256 -c - >/dev/null || { echo "Missing or its checksum differs: $2" >&2; exit 1; }
}
# Lowest macOS that everything bundled supports (otool minos).
# macOS 26.5: the Wine loader's 4K-page spawn (posix_spawnattr_set_4k_page_size_np) and the
# cross-architecture calls are in libSystem from 26.5, not 26.0 as the SDK says (macOS 26.4: Wine cannot start). Below
# it macOS itself refuses to open the app (LSMinimumSystemVersion). The check before signing refuses any bundled
# binary that needs a newer macOS.
MIN_MACOS="26.5"

# Legendary (Epic Games client, GPL-3.0), bundled as a separate helper program.
LEGENDARY_VERSION="0.21.1"
LEGENDARY_SHA="d87978321dba9cb731fab40c72f0a30bed55baca8b5341ab21024c5733cd837e"
LEGENDARY="$DL/legendary/legendary_macOS_arm64"
if [[ ! -f "$LEGENDARY" ]]; then
    mkdir -p "$DL/legendary"
    curl -fL "https://github.com/legendary-gl/legendary/releases/download/$LEGENDARY_VERSION/legendary_macOS_arm64" -o "$LEGENDARY"
fi
checked "$LEGENDARY_SHA" "$LEGENDARY"

# nile (imLinguin/nile, GPL-3) for Amazon Games: sign-in, library, install, update, launch settings. It runs from
# source on the bundled Python: the upstream macOS file is a packed program that breaks when it is signed again.
NILE_VERSION="v1.2.0"
NILE_SHA="a06dd595248f0b4bf8fccf2b14a534391c94b810f725b6bbeaca92bc3ac2673d"
NILE_TAR="$DL/nile/nile-$NILE_VERSION.tar.gz"
if [[ ! -f "$NILE_TAR" ]]; then
    mkdir -p "$DL/nile"
    curl -fL "https://github.com/imLinguin/nile/archive/refs/tags/$NILE_VERSION.tar.gz" -o "$NILE_TAR"
fi
checked "$NILE_SHA" "$NILE_TAR"

# python-build-standalone for the engine (3.11, as always: nile's wheels are for it). Unpacked afresh for every build.
PYTHON_TAG=20261013
PYTHON_ASSET="cpython-3.11.17+$PYTHON_TAG-aarch64-apple-darwin-install_only.tar.gz"
PYTHON_SHA="d81d757a9785850393cd695a9a686c765a6370fbdc83738589ef2ecd3e5c44b3"
PYTHON_DIR="$BUILD/python"
[[ -f "$DL/$PYTHON_ASSET" ]] || curl -fL -o "$DL/$PYTHON_ASSET" \
    "https://github.com/astral-sh/python-build-standalone/releases/download/$PYTHON_TAG/${PYTHON_ASSET/+/%2B}"
checked "$PYTHON_SHA" "$DL/$PYTHON_ASSET"
rm -rf "$PYTHON_DIR"
mkdir -p "$PYTHON_DIR"
tar -xzf "$DL/$PYTHON_ASSET" -C "$PYTHON_DIR" --strip-components 1

rm -rf "$APP"
mkdir -p "$(dirname "$APP")"
RES="$APP/Contents/Resources"
mkdir -p "$APP/Contents/MacOS" "$RES/engine" "$RES/licenses"

# The drivers, the same in debug and release. MGT DXMT, MTLd3D and WineMetalGL: one copy each in Resources/graphics, Windows
# and Mac parts together, for every Wine (launch.py shared_graphics). No Wine holds a driver.
#   MGT_MTLD3D=release   MTLd3D's own release files (drivers/mtld3d/release.sh) instead of our build
MTLD3D=mtld3d; [[ "${MGT_MTLD3D:-}" == "release" ]] && MTLD3D=mtld3d-release
need mgt-dxmt/aarch64-windows/d3d12.dll mgt-dxmt/nvext/aarch64-windows/nvngx.dll winemetalgl "$MTLD3D"
rm -rf "$RES/graphics"
mkdir -p "$RES/graphics/placeholders/system32" "$RES/graphics/placeholders/syswow64"
cp -R "$OUT/mgt-dxmt" "$RES/graphics/mgt-dxmt"
cp -R "$OUT/winemetalgl" "$RES/graphics/winemetalgl"
cp -R "$OUT/$MTLD3D" "$RES/graphics/mtld3d"
rm -rf "$RES/graphics/mtld3d/markers"   # an earlier build's; the placeholders below are for every driver
# Wine's empty placeholders for the modules only these drivers have (launch.py add_placeholders); the 64-bit ones are
# ARM64X (drivers/placeholder).
for module in mgt-dxmt/winemetal winemetalgl/winemetalgl mtld3d/mtld3d; do
    "$PROJECT/drivers/placeholder/build.sh" "$RES/graphics/placeholders/system32/${module#*/}.dll"
    "$OUT/wine/bin/winebuild" --fake-module -o "$RES/graphics/placeholders/syswow64/${module#*/}.dll" \
        -b i386-windows --dll "$RES/graphics/${module%/*}/i386-windows/${module#*/}.dll"
done
# DLSS: only while it is on, a setup gets this one too (launch.py nvapi_placeholder).
mkdir -p "$RES/graphics/placeholders/dlss"
"$PROJECT/drivers/placeholder/build.sh" "$RES/graphics/placeholders/dlss/nvapi64.dll"
# Apple's D3DMetal and CrossArchitecture, unchanged (drivers/d3dmetal/stage.sh), in every build. MGT_D3DMETAL=0 leaves them
# out: DirectX 11 and 12 are MGT DXMT's then, and the app's texts do not name them.
APPLE_PARTS=0
if [[ "${MGT_D3DMETAL:-1}" != "0" ]]; then
    "$PROJECT/drivers/d3dmetal/stage.sh" "$RES"; APPLE_PARTS=1
fi
# Ours, in front of MGT DXMT or D3DMetal for a game whose profile asks for it (launch.py, DLL_LAYERS).
"$PROJECT/drivers/layers/equal-depth/build.sh" "$RES/graphics/layers/equal-depth"
"$PROJECT/drivers/layers/refused-rays/build.sh" "$RES/graphics/layers/refused-rays"
# The Mac part of MGT DXMT uses winemac.so and ntdll.so of the Wine that runs: from the folder of
# that Wine's loader (lib/wine/aarch64-unix/wine.app/Contents/MacOS).
own_wine() { install_name_tool -add_rpath @executable_path/../../.. "$1" 2>/dev/null; }
own_wine "$RES/graphics/mgt-dxmt/aarch64-unix/winemetal.so"
# KosmicKrisp (id Tech): drivers/kosmickrisp. The checksum is of the library as built (it is signed again below).
driver kosmickrisp kosmickrisp libvulkan_kosmickrisp.dylib kosmickrisp_icd.json
head -n 1 "$BASE/kosmickrisp/VERSION.txt" > "$RES/graphics/kosmickrisp/VERSION.txt"
shasum -a 256 "$BASE/kosmickrisp/libvulkan_kosmickrisp.dylib" | cut -d' ' -f1 > "$RES/graphics/kosmickrisp/SHA256.txt"
# MGT Detroit: the app offers it only where a profile lists it.
driver kosmickrisp-detroit kosmickrisp-detroit libvulkan_kosmickrisp_detroit.dylib kosmickrisp_icd.json VERSION.txt
# MGT Kiln (drivers/kiln): our Vulkan driver on Metal for id Tech's Vulkan games, with its licences and its DLSS parts
# (nvext/: the NGX core signed with our NGX certificate, NVAPI). It took MoltenVK (id Tech)'s place (2026-12-09).
need_base kiln/libvulkan_kiln.dylib kiln/icd.json kiln/VERSION.txt kiln/nvext/core/nvngx.dll kiln/nvext/aarch64-windows/nvapi64.dll
rm -rf "$RES/graphics/mgt-kiln"
cp -R "$BASE/kiln" "$RES/graphics/mgt-kiln"
# MGT Orbit (drivers/mgt-orbit): MGT Kiln for Kitten Space Agency, whose profile alone names it, with its licences, its
# add-on (.NET code, the same for every target) and the bridge between them, which is built against the Wine (the target's).
need_base mgt-orbit/libvulkan_orbit.dylib mgt-orbit/icd.json mgt-orbit/VERSION.txt mgt-orbit-addon/MgtOrbit.dll
need mgt-orbit-bridge/aarch64-unix/ksabridge.so
cp -R "$BASE/mgt-orbit" "$RES/graphics/mgt-orbit"
rsync -a "$BASE/mgt-orbit-addon/" "$RES/graphics/mgt-orbit/addon/"
rsync -a "$OUT/mgt-orbit-bridge/" "$RES/graphics/mgt-orbit/bridge/"
[[ "$(sed -n 's/^\(MGT Orbit [^ ]*\).*/\1/p' "$BASE/mgt-orbit/VERSION.txt")" == "$(sed -n 's/^version=//p' "$BASE/mgt-orbit-addon/VERSION")" ]] \
    || { echo "MGT Orbit and its add-on are not of one version: build both again." >&2; exit 1; }
chmod 755 "$RES/graphics/kosmickrisp/libvulkan_kosmickrisp.dylib" "$RES/graphics/mgt-kiln/libvulkan_kiln.dylib"
# Every build holds exactly these drivers: one more or one missing stops it. Others to compare with (Mullion, DXMT, DXVK) are
# drivers in the user's Drivers folder (drivers/install-trial-driver.sh).
wanted="graphics/kosmickrisp graphics/kosmickrisp-detroit graphics/layers graphics/mgt-dxmt graphics/mgt-kiln graphics/mgt-orbit
    graphics/mtld3d graphics/placeholders graphics/winemetalgl"
[[ "$APPLE_PARTS" == 1 ]] && wanted+=" graphics/d3dmetal translators/crossarchitecture"
wanted="$(tr -s ' \n' '\n' <<< "$wanted" | sort)"
there="$(cd "$RES" && find graphics translators -mindepth 1 -maxdepth 1 2>/dev/null | sort)"
[[ "$there" == "$wanted" ]] \
    || { echo "The drivers are not those of the app (< wanted, > in the app):" >&2; diff <(echo "$wanted") <(echo "$there") >&2; exit 1; }
cp "$ROOT/engine/launch.py" "$ROOT/engine/trace-presets.json" "$ROOT/engine/log-presets.json" "$RES/engine/"
# The small Windows helper for store launchers' windows (engine/mgt-windows.c; launch.py --session-windows).
"$TOOLCHAIN/llvm-mingw/bin/x86_64-w64-mingw32-clang" -O2 -o "$RES/engine/mgt-windows.exe" "$ROOT/engine/mgt-windows.c" -luser32
# The starter above every game and store launcher (engine/mgt-starter.c; launch.py, follow_starter).
"$TOOLCHAIN/llvm-mingw/bin/x86_64-w64-mingw32-clang" -O2 -Wall -o "$RES/engine/mgt-starter.exe" "$ROOT/engine/mgt-starter.c" -luser32
mkdir -p "$APP/Contents/Helpers" "$RES/Profiles"
# Detroit's offline shader build (OfflineShaderBuild.swift, profile "offlineShaderBuild": "detroit"): the builder, the
# install script with its two tools, and the game's lists. The lists are made by app/detroit/detroit_list.py and
# detroit_gamefiles.py and kept in private/detroit (not in git). A build without them has no offline shader build.
if [[ -f "$PROJECT/private/detroit/pipelines.bin" && -f "$PROJECT/private/detroit/gamefiles.recipe" ]]; then
    MGT_TARGET=arm64 "$PROJECT/app/detroit/build_detroit_build.sh" > /dev/null
    cp "$BASE/detroit-build/detroit_build" "$APP/Contents/Helpers/detroit_build"
    chmod 755 "$APP/Contents/Helpers/detroit_build"
    mkdir -p "$RES/detroit"
    cp "$PROJECT/app/detroit/detroit_install.sh" "$RES/detroit/install.sh"
    cp "$PROJECT/app/detroit/detroit_gamefiles.py" "$PROJECT/app/detroit/detroit_pack.py" "$RES/detroit/"
    cp "$PROJECT/private/detroit/pipelines.bin" "$PROJECT/private/detroit/gamefiles.recipe" "$RES/detroit/"
else
    echo "warning: no private/detroit lists: this build has no offline shader build for Detroit" >&2
fi
cp "$LEGENDARY" "$APP/Contents/Helpers/legendary"
chmod 755 "$APP/Contents/Helpers/legendary"
# cabextract for Winetricks, built from source for Apple silicon once (scripts/build_cabextract.sh).
MGT_TARGET=arm64 "$ROOT/scripts/build_cabextract.sh"
cp "$BASE/cabextract/cabextract" "$APP/Contents/Helpers/cabextract"
chmod 755 "$APP/Contents/Helpers/cabextract"
cp "$ROOT/resources/Profiles/"*.json "$RES/Profiles/"
# What a profile from outside the app may hold, and the number of the app's own (an older pack is not used: ProfileStore).
python3 -I -B "$ROOT/scripts/profiles.py" check > /dev/null
python3 -I -B "$ROOT/scripts/profiles.py" number > "$RES/Profiles/number"
cp "$ROOT/resources/ProfileRules.json" "$RES/"
# Windows PCs: the card list and the ready-made PCs.
mkdir -p "$RES/WindowsPCs/pcs"
cp "$ROOT/resources/WindowsPCs/"*.json "$RES/WindowsPCs/"
cp "$ROOT/resources/WindowsPCs/pcs/"*.json "$RES/WindowsPCs/pcs/"
# Profiles of games that are still being tried (resources/Profiles/debug): debug builds only.
if [[ "${DEBUG:-}" == "1" ]]; then
    for profile in "$ROOT/resources/Profiles/debug/"*.json; do
        [[ -f "$profile" ]] && cp "$profile" "$RES/Profiles/"
    done
fi
cp "$ROOT/resources/Help.html" "$RES/Help.html"
# Root certificates Windows trusts that the Mac dropped, put into each Wine setup by the engine (ensure_windows_roots).
mkdir -p "$RES/certs/windows-roots" && cp "$ROOT/resources/certs/windows-roots/"* "$RES/certs/windows-roots/"
# Store marks (Simple Icons, CC0; the marks stay their owners' trademarks): licenses/StoreIcons.txt.
mkdir -p "$RES/StoreIcons" && cp "$ROOT/resources/StoreIcons/"*.svg "$ROOT/resources/StoreIcons/"*.png "$RES/StoreIcons/"
# Covers of our own for programs no source has one for (a profile names its picture).
if [[ -d "$ROOT/resources/CoverArt" ]]; then mkdir -p "$RES/CoverArt" && cp "$ROOT/resources/CoverArt/"*.png "$RES/CoverArt/"; fi
# Translations: the String Catalog becomes <language>.lproj/Localizable.strings(dict); English is the source.
xcrun xcstringstool compile "$ROOT/resources/Localizable.xcstrings" --output-directory "$RES" >/dev/null
# The one Wine, as built, with no driver in it; import libraries and headers are not needed at run time.
RUNTIME="$OUT/wine"
need wine/lib/wine/aarch64-unix/wine.app/Contents/MacOS/wine
rsync -a --exclude '*.a' --exclude 'include/' --exclude 'share/man/' "$RUNTIME/" "$RES/wine/"
found=$(find "$RES/wine" \( -name 'winemetal*' -o -name 'libwinemetalgl*' -o -name 'mtld3d*' \) -print)
[[ -z "$found" ]] || { echo "A driver is inside the Wine:" >&2; echo "$found" >&2; exit 1; }
echo "$("$RUNTIME/bin/wine" --version 2>/dev/null | sed 's/^wine-//') (MGT, $(git -C "$PROJECT" rev-parse --short HEAD))" > "$RES/wine/VERSION"
# The FEX in it, for Settings > About: "main 77f8921 (MGT, 100 patches)", or a release's number.
need_base fex/VERSION.txt fex/libarm64ecfex.dll
cmp -s "$BASE/fex/libarm64ecfex.dll" "$RES/wine/lib/wine/aarch64-windows/libarm64ecfex.dll" || { echo "The Wine holds another FEX than out/arm64/fex" >&2; exit 1; }
sed -nE '1s/^FEX-([^ ]+) \+ ([0-9]+) patches.*/\1 (MGT, \2 patches)/p' "$BASE/fex/VERSION.txt" | sed 's/^main-/main /' > "$RES/wine/FEX-VERSION"
[[ -s "$RES/wine/FEX-VERSION" ]] || { echo "No FEX version in out/arm64/fex/VERSION.txt" >&2; exit 1; }
# Xbox: xodus-cli and xodus-service (runtime/xodus) in Resources/xbox. Xbox games run on the
# one Wine. The app offers Xbox only when that folder is there. MGT_XBOX=0 builds without it.
rm -rf "$RES/xbox"
if [[ "${MGT_XBOX:-1}" == "1" ]]; then
    need_base xodus/xodus-cli xodus/xodus-service
    mkdir -p "$RES/xbox/bin"
    cp "$BASE/xodus/xodus-cli" "$BASE/xodus/xodus-service" "$RES/xbox/bin/"
    cp "$ROOT/engine/xbox-launch.sh" "$RES/xbox/xbox-launch.sh"
    chmod 755 "$RES/xbox/xbox-launch.sh"
fi
# Store launchers run on the one Wine (their changes are its patches 0106-0116); the app carries no Wine packs.
rm -rf "$RES/wine-packs"
rm -rf "$RES/translators/fex-battlenet"   # an app built before 2026-12-17 had a second FEX there
cp "$PROJECT/licenses/"* "$RES/licenses/"
cp "$PROJECT/LICENSE" "$RES/licenses/MGT-Launcher-GPL-3.0.txt"
cp "$ROOT/resources/Credits.json" "$RES/Credits.json"
if [[ "$APPLE_PARTS" == 1 ]]; then   # also beside the files
    cp "$RES/graphics/d3dmetal/LICENSE-Apple.rtf" "$RES/licenses/Apple-GamePortingToolkit-LICENSE.rtf"
    cp "$RES/graphics/d3dmetal/Acknowledgements.rtf" "$RES/licenses/Apple-GamePortingToolkit-Acknowledgements.rtf"
fi
rm -f "$RES/licenses/DXVK-LICENSE.txt" "$RES/licenses/Mullion-LICENSE.txt"
# Windows runtimes for new Wine setups: the vendors' installers, downloaded again only when the vendor
# has a newer one (scripts/fetch_redist.py, downloads/redist), run silently when a setup is created or updated.
python3 "$ROOT/scripts/fetch_redist.py" || { echo "The Windows runtimes could not be prepared (scripts/fetch_redist.py)"; exit 1; }
rm -rf "$RES/redist"
mkdir -p "$RES/redist"
rsync -a "$PROJECT/downloads/redist/files/" "$RES/redist/"
cp "$ROOT/resources/Redist/redist.json" "$RES/redist/redist.json"
cp "$PROJECT/NOTICES.txt" "$RES/NOTICES.txt"
# Parts left out of release builds are never named in a release's texts: "[debug-only]" … "[/debug-only]" sections of
# the notices stay in debug builds and are removed from a release's copies; "[apple]" … "[/apple]" sections go with Apple's
# parts.
for notice in "$RES/NOTICES.txt" "$RES/licenses/SOURCES.txt"; do
    if [[ "${DEBUG:-}" == "1" ]]; then
        sed -i '' -e '/^\[\/\{0,1\}debug-only\]$/d' "$notice"
    else
        sed -i '' -e '/^\[debug-only\]$/,/^\[\/debug-only\]$/d' "$notice"
    fi
    if [[ "$APPLE_PARTS" == 1 ]]; then
        sed -i '' -e '/^\[\/\{0,1\}apple\]$/d' "$notice"
    else
        sed -i '' -e '/^\[apple\]$/,/^\[\/apple\]$/d' "$notice"
    fi
done
if [[ "${DEBUG:-}" != "1" ]]; then
    # Names of the parts a release doesn't ship, by their exact names. The credits of
    # MGT DXMT name Mullion, where parts of its patches come from; Apple's acknowledgements name DXVK and stay as they are. Without Apple's parts (MGT_D3DMETAL=0) their names must go too, from
    # the README and the disk image's Read Me by hand.
    left_out="Mullion|Zink|KosmicKrisp \(latest|DXVK|VKD3D-Proton|MGT-Proton|Shader Converter"
    [[ "$APPLE_PARTS" == 1 ]] || left_out+="|D3DMetal|CrossArchitecture"
    named=$(grep -rInE "$left_out" \
        "$RES/NOTICES.txt" "$RES/licenses" "$RES/Profiles" "$RES/Help.html" "$RES/Credits.json" \
        "$ROOT/resources/DMG-ReadMe.txt" "$PROJECT/README.md" 2>/dev/null \
        | grep -v -i -e "ported from.*Mullion" -e "dttdrv/mullion" -e "/licenses/Apple-GamePortingToolkit-" || true)
    if [[ -n "$named" ]]; then
        echo "A part left out of release builds is named in:" >&2
        echo "$named" >&2
        exit 1
    fi
fi
rsync -a --exclude '__pycache__' "$PYTHON_DIR/" "$RES/python/"
# nile: its package, a small runner, and its libraries (pinned wheels, hashes checked) in Resources/nile.
NILE_WHEELS="$DL/nile/wheels"
mkdir -p "$NILE_WHEELS" "$RES/nile"
"$PYTHON_DIR/bin/python3" -m pip download --quiet --disable-pip-version-check --only-binary=:all: --no-deps \
    --require-hashes -r "$ROOT/scripts/nile-requirements.txt" --dest "$NILE_WHEELS"
"$PYTHON_DIR/bin/python3" -m pip install --quiet --disable-pip-version-check --no-index --no-deps --require-hashes \
    --find-links "$NILE_WHEELS" -r "$ROOT/scripts/nile-requirements.txt" --target "$RES/nile/site-packages"
tar -xzf "$NILE_TAR" -C "$RES/nile" --strip-components 1 "nile-${NILE_VERSION#v}/nile"
cp "$ROOT/scripts/run_nile.py" "$RES/nile/run_nile.py"
find "$RES/nile" -name '__pycache__' -type d -prune -exec rm -rf {} +
# pip's launcher scripts of the libraries start with the installing Python's full path and are not used (the app
# starts nile through run_nile.py).
rm -rf "$RES/nile/site-packages/bin"

# The app icon (Ocean, the default theme), drawn by the app's own icon code in every iconset size. No publisher art.
mkdir -p "$BUILD/art"
# Top-level code must be in main.swift when compiled with another file.
cp "$ROOT/scripts/make_art.swift" "$BUILD/art/main.swift"
xcrun swiftc -O -o "$BUILD/art/make_art" "$ROOT/Sources/MGTLauncher/AppIconArt.swift" "$BUILD/art/main.swift"
"$BUILD/art/make_art" "$BUILD/art"
iconutil -c icns "$BUILD/art/AppIcon.iconset" -o "$RES/AppIcon.icns"

SWIFT_FLAGS=(-parse-as-library -O -target "arm64-apple-macos$MIN_MACOS"
    -framework SwiftUI -framework AppKit -framework WebKit -framework UniformTypeIdentifiers)
if [[ "${DEBUG:-}" == "1" ]]; then
    SWIFT_FLAGS+=(-DDEBUG)
fi
swiftc "${SWIFT_FLAGS[@]}" -o "$APP/Contents/MacOS/MGTLauncher" "$ROOT"/Sources/MGTLauncher/*.swift

# MGTNext: its data folder (Paths.support), and MGT Launcher's file types only as a second opener: MGT Launcher owns them.
DATA_FOLDER_KEY=""; TYPES_KEY="UTExportedTypeDeclarations"; HANDLER_RANK="Owner"
if [[ "$FLAVOR" == next ]]; then
    [[ -z "$DATA_FOLDER" ]] || DATA_FOLDER_KEY="
    <key>MGTDataFolder</key><string>${DATA_FOLDER}</string>"
    TYPES_KEY="UTImportedTypeDeclarations"; HANDLER_RANK="Alternate"
fi
cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleExecutable</key><string>MGTLauncher</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleName</key><string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key><string>${APP_NAME}</string>${DATA_FOLDER_KEY}
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>${VERSION}</string>
    <key>CFBundleVersion</key><string>${BUILD_NUMBER}</string>
    <key>MGTReleaseVersion</key><string>${RELEASE_VERSION}</string>
    <key>MGTDisplayVersion</key><string>${DISPLAY_VERSION}</string>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleAllowMixedLocalizations</key><true/>
    <key>MGTLegendaryVersion</key><string>${LEGENDARY_VERSION}</string>
    <key>MGTNileVersion</key><string>${NILE_VERSION#v}</string>
    <key>LSMinimumSystemVersion</key><string>${MIN_MACOS}</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.games</string>
    <key>LSArchitecturePriority</key><array><string>arm64</string></array>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSDesktopFolderUsageDescription</key><string>A game may be on the Desktop.</string>
    <key>NSDocumentsFolderUsageDescription</key><string>A game may be in Documents.</string>
    <key>NSDownloadsFolderUsageDescription</key><string>A game may be in Downloads.</string>
    <key>NSRemovableVolumesUsageDescription</key><string>A game may be on an external drive.</string>
    <key>NSMicrophoneUsageDescription</key><string>A game may use the microphone, for example for voice chat.</string>
    <key>${TYPES_KEY}</key>
    <array><dict>
        <key>UTTypeIdentifier</key><string>com.mgt.wine-setup</string>
        <key>UTTypeDescription</key><string>MGT Launcher Wine Setup</string>
        <key>UTTypeConformsTo</key><array><string>public.data</string><string>public.archive</string></array>
        <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>mgtwine</string></array></dict>
    </dict><dict>
        <key>UTTypeIdentifier</key><string>com.mgt.launcher-data</string>
        <key>UTTypeDescription</key><string>MGT Launcher Data</string>
        <key>UTTypeConformsTo</key><array><string>public.data</string><string>public.archive</string></array>
        <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>mgtdata</string></array></dict>
    </dict></array>
    <key>CFBundleDocumentTypes</key>
    <array><dict>
        <key>CFBundleTypeName</key><string>MGT Launcher Wine Setup</string>
        <key>CFBundleTypeRole</key><string>Viewer</string>
        <key>LSHandlerRank</key><string>${HANDLER_RANK}</string>
        <key>LSItemContentTypes</key><array><string>com.mgt.wine-setup</string></array>
    </dict><dict>
        <key>CFBundleTypeName</key><string>MGT Launcher Data</string>
        <key>CFBundleTypeRole</key><string>Viewer</string>
        <key>LSHandlerRank</key><string>${HANDLER_RANK}</string>
        <key>LSItemContentTypes</key><array><string>com.mgt.launcher-data</string></array>
    </dict></array>
</dict>
</plist>
EOF
# Debug builds may take game profiles from a server on this Mac (MGT_PROFILES_URL, ProfilePack); a release only from https.
[[ "${DEBUG:-}" != "1" ]] || plutil -insert NSAppTransportSecurity -json '{"NSAllowsLocalNetworking":true}' "$APP/Contents/Info.plist"
plutil -lint -s "$APP/Contents/Info.plist"

# Nothing bundled may need a newer macOS than the app: a library from Homebrew is built for the build Mac's macOS
# and would not load on an older one (FreeType, libpng and Brotli needed 27.0 until 2026-11-16).
too_new=0
while IFS= read -r -d '' file; do
    # Apple's own. CrossArchitecture and one helper of D3DMetal (libdxccontainer.dylib) are marked 27.0, which by itself
    # stops no macOS from loading them; what they need came with 26.4, and the app offers both from there (ApplesParts).
    [[ "$file" == "$RES/translators/crossarchitecture/"* || "$file" == "$RES/graphics/d3dmetal/"* ]] && continue
    grep -q "Mach-O" <<< "$(file -b "$file")" || continue
    minos="$(otool -l "$file" 2>/dev/null | awk '/LC_BUILD_VERSION/{b=1} b&&/minos/{print $2; exit}')"
    [[ -n "$minos" ]] || continue
    if [[ "$(printf '%s\n%s\n' "$minos" "$MIN_MACOS" | sort -V | tail -1)" != "$MIN_MACOS" ]]; then
        echo "Needs macOS $minos (the app's minimum is $MIN_MACOS): ${file#$APP/}" >&2
        too_new=1
    fi
done < <(find "$APP/Contents" -type f \( -perm -u+x -o -name "*.dylib" -o -name "*.so" \) -print0)
[[ $too_new == 0 ]] || { echo "Build stopped: rebuild those files for macOS $MIN_MACOS or older." >&2; exit 1; }

# A driver's ICD file names its library beside it, never by the full path of the folder it was built in (the
# Detroit driver's own file does, for trials from their build folders).
python3 - "$RES/graphics" <<'PY'
import json, os, sys
for top, _, names in os.walk(sys.argv[1]):
    for name in names:
        if not name.endswith(".json"):
            continue
        path = os.path.join(top, name)
        try:
            spec = json.load(open(path))
        except ValueError:
            continue
        icd = spec.get("ICD") if isinstance(spec, dict) else None
        library = str(icd.get("library_path", "")) if isinstance(icd, dict) else ""
        if library and (os.path.isabs(library) or "/" not in library):  # a bare name is searched for, not read beside it
            icd["library_path"] = "./" + os.path.basename(library)
            json.dump(spec, open(path, "w"), indent=4)
PY

# A release never carries the place it was built in (the build folder's path is personal
# information): no file of the bundle may hold this Mac's home folder or the volume and first folder of this
# repository. Compilers write source paths into binaries unless they are told to map them
# (-ffile-prefix-map, a neutral --prefix).
if [[ "${DEBUG:-}" != "1" && "${MGT_ALLOW_BUILD_PATHS:-}" != "1" ]]; then
    build_place="$(dirname "$(dirname "$ROOT")")"
    [[ "$build_place" == "/" || "$build_place" == "/Volumes" || "$build_place" == "/Users" ]] && build_place="$(dirname "$ROOT")"
    leaks=$( { grep -rlaF -e "$HOME/" -e "$build_place/" "$APP" 2>/dev/null || true; } | wc -l | tr -d ' ')
    if [[ "$leaks" != "0" ]]; then
        echo "$leaks files of the release bundle hold the build folder's path ($build_place or the home folder):"
        { grep -rlaF -e "$HOME/" -e "$build_place/" "$APP" 2>/dev/null || true; } | sed "s|$APP/||" | head -12
        echo "Rebuild those parts with their paths mapped."
        exit 1
    fi
fi

# Signing, inside out.
# DEBUG=1 (local builds): the Developer ID Application identity, so the signature is stable and macOS
# privacy permissions survive rebuilds. No hardened runtime, no timestamp, no notarization.
# Otherwise (release): the same identity with the hardened runtime, the Wine entitlements and a secure
# timestamp, as notarization requires.
# The graphics drivers' Mac files have fixed signing names, and the same options in both (drivers/signatures.txt).
# SIGN_IDENTITY overrides the identity ("-" signs ad-hoc). The bundle id (com.mgt.launcher; com.mgt.MGTLauncher before 2026-11-19) stays fixed;
# MGTNext has its own (com.mgt.launcher.next), so its macOS settings never mix with MGT Launcher's.
HARDENED=1
[[ "${DEBUG:-}" == "1" ]] && HARDENED=0
if [[ -z "${SIGN_IDENTITY:-}" ]]; then
    SIGN_IDENTITY="$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | head -1)"
    [[ -n "$SIGN_IDENTITY" ]] || echo "warning: no Developer ID Application identity found; signing ad-hoc." >&2
fi
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
ENTITLEMENTS="$ROOT/resources/entitlements.plist"
python3 - "$APP" "$ENTITLEMENTS" "$SIGN_IDENTITY" "$HARDENED" "$ROOT/scripts" "$PROJECT/drivers/signatures.txt" <<'PY'
import os, subprocess, sys
root, entitlements, identity, hardened, scripts, driver_list = sys.argv[1:]
sys.dont_write_bytecode = True
sys.path.insert(0, scripts)
import driver_signatures
hardened = hardened == "1"
drivers = driver_signatures.load(driver_list)
new = driver_signatures.unlisted(root, drivers)
if new:
    sys.exit("Not in drivers/signatures.txt (give each a fixed signing name there): " + ", ".join(new))
plain = ["codesign", "--force", "--sign", identity] + (["--timestamp"] if hardened and identity != "-" else [])
base = plain + (["--options", "runtime"] if hardened else [])
main = os.path.join(root, "Contents/MacOS/MGTLauncher")
found = []
for dirpath, _, names in os.walk(root):
    for name in names:
        path = os.path.join(dirpath, name)
        if os.path.islink(path) or os.path.realpath(path) == os.path.realpath(main):
            continue
        # The bundled Wine is signed when it is built (wine.app keeps its provisioning profile). The files of a program's own Wine are listed with their checksums and stay as they are.
        if os.sep + "Contents/Resources/wine" + os.sep in path \
                or os.sep + "Contents/Resources/wine-packs" + os.sep in path:
            continue
        # Apple's license allows no changes to this library, so it keeps Apple's signature.
        if name == "libmetalirconverter.dylib":
            continue
        # The same for Apple's D3DMetal and CrossArchitecture (checked again after signing).
        if any(os.sep + folder + os.sep in path for folder in driver_signatures.APPLES_FOLDERS):
            continue
        kind = subprocess.run(["file", "-b", path], capture_output=True, text=True).stdout
        if "Mach-O" in kind:
            found.append((path.count(os.sep), path, kind))
found.sort(reverse=True)
for _, path, kind in found:
    driver = drivers.get(os.path.relpath(path, os.path.join(root, "Contents")))
    if driver:
        subprocess.check_call(plain + driver_signatures.sign_arguments(driver) + [path], stderr=subprocess.DEVNULL)
        continue
    command = list(base)
    if hardened and "executable" in kind and "shared library" not in kind and "bundle" not in kind:
        command += ["--entitlements", entitlements]
    subprocess.check_call(command + [path], stderr=subprocess.DEVNULL)
subprocess.check_call(base + (["--entitlements", entitlements] if hardened else []) + [root])
PY
codesign --verify --deep --strict "$APP"
if [[ "$APPLE_PARTS" == 1 ]]; then
    for file in graphics/d3dmetal/external/D3DMetal.framework graphics/d3dmetal/external/libd3dshared.dylib \
                translators/crossarchitecture/external/CrossArchitecture.framework; do
        codesign --verify --strict -R='anchor apple' "$RES/$file" || { echo "$file lost Apple's signature" >&2; exit 1; }
    done
fi
# Each file of the list must be in the app (MGTNext: unless it left a driver out above, said in a note).
python3 "$ROOT/scripts/driver_signatures.py" "$APP" "$PROJECT/drivers/signatures.txt" --all
echo "Built $APP ($(du -sh "$APP" | cut -f1)), signed: $([[ "$SIGN_IDENTITY" == "-" ]] && echo ad-hoc || echo "$SIGN_IDENTITY")"
