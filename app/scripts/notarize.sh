#!/bin/bash
# Notarize and staple the release build, then wrap it in a signed, notarized, stapled DMG.
#   NOTARY_KEYCHAIN_PROFILE  notarytool keychain profile (create it once with
#                            `xcrun notarytool store-credentials YOUR_PROFILE`)
#   SIGN_IDENTITY            Developer ID Application identity (default: the first one in the keychain)
#   MGT_SPACE                the "About … for the app and its Windows setup" figure in the DMG's Read Me (default 3 GB)
# Input: apps/release/MGT Launcher.app from `./scripts/build_app.sh`. Output: apps/release/MGT Launcher-<version>.dmg
# (the app, Applications and Read Me.txt from resources/DMG-ReadMe.txt) and MGT Launcher-<version>.zip (the stapled app).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RELEASE="$ROOT/../apps/release"
APP="$RELEASE/MGT Launcher.app"
PROFILE="${NOTARY_KEYCHAIN_PROFILE:?set NOTARY_KEYCHAIN_PROFILE to your notarytool keychain profile}"
[[ -d "$APP" ]] || { echo "No $APP; run ./scripts/build_app.sh first." >&2; exit 1; }
if [[ -z "${SIGN_IDENTITY:-}" ]]; then
    SIGN_IDENTITY="$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | head -1)"
fi
[[ -n "$SIGN_IDENTITY" ]] || { echo "No Developer ID Application identity found." >&2; exit 1; }
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
# A pre-release's files carry its label and build (1.1.0-beta.1016); older apps without the key use the plain version.
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :MGTReleaseVersion' "$APP/Contents/Info.plist" 2>/dev/null || echo "$VERSION")"
# As people read it ("1.1 beta build 1016"), for the disk image's Read Me.
DISPLAY_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :MGTDisplayVersion' "$APP/Contents/Info.plist" 2>/dev/null || echo "$VERSION")"
DMG="$RELEASE/MGT Launcher-$VERSION.dmg"
ZIP="$RELEASE/MGT Launcher-$VERSION.zip"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mgt-notarize.XXXXXX")"
trap 'rm -rf "${WORK:?}"' EXIT

codesign --verify --deep --strict "$APP"

# Submits a file and waits; on anything but Accepted prints Apple's log and stops.
submit() {
    local output id
    output="$(xcrun notarytool submit "$1" --keychain-profile "$PROFILE" --wait 2>&1)" || true
    echo "$output" | grep -E "^ *(id|status):" | head -2
    if ! grep -q "status: Accepted" <<<"$output"; then
        echo "$output" >&2
        id="$(sed -n 's/^ *id: //p' <<<"$output" | head -1)"
        [[ -n "$id" ]] && xcrun notarytool log "$id" --keychain-profile "$PROFILE" >&2
        exit 1
    fi
}

echo "Notarizing the app…"
ditto -c -k --keepParent "$APP" "$WORK/MGT-Launcher.zip"
submit "$WORK/MGT-Launcher.zip"
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"

echo "Building $DMG…"
mkdir "$WORK/dmg"
ditto "$APP" "$WORK/dmg/MGT Launcher.app"
ln -s /Applications "$WORK/dmg/Applications"
sed -e "s/__VERSION__/$DISPLAY_VERSION/" -e "s/__SPACE__/${MGT_SPACE:-3 GB}/" "$ROOT/resources/DMG-ReadMe.txt" > "$WORK/dmg/Read Me.txt"
rm -f "$DMG"
hdiutil create -quiet -volname "MGT Launcher $VERSION" -srcfolder "$WORK/dmg" -fs HFS+ -format UDZO "$DMG"
codesign --force --sign "$SIGN_IDENTITY" --timestamp "$DMG"

echo "Notarizing the DMG…"
submit "$DMG"
xcrun stapler staple "$DMG"

spctl --assess --type execute --verbose=2 "$APP"
spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
echo "Done: $DMG ($(du -h "$DMG" | cut -f1)), $ZIP ($(du -h "$ZIP" | cut -f1))"
