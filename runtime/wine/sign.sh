#!/bin/zsh
# Wraps the Wine loader in lib/wine/aarch64-unix/wine.app with the provisioning profile and signs the Wine in MGT_WINE
# with Developer ID + hardened runtime. Only wine.app gets the restricted cross-architecture entitlement
# (4K pages, low 4 GB); ntdll execs it for every Windows process (patch 0076).
# Env: SIGN_ID (default "Developer ID Application"), PROFILE (default private/signing/*.provisionprofile),
#      TIMESTAMP=1 for a secure timestamp (release/notarization).
set -euo pipefail

source "${0:A:h:h:h}/paths.sh"
# MGT_WINE=<the Wine's folder>; wine/build.sh runs this with it.
WINE="${MGT_WINE:?the Wine to work on}"
OUT="$WINE"; ROOT="$MGT_ROOT"
UNIX="$OUT/lib/wine/aarch64-unix"
APP="$UNIX/wine.app"
BUNDLE_ID=com.mgt.wineloader
SIGN_ID="${SIGN_ID:-Developer ID Application}"
PROFILE="${PROFILE:-$(ls "$ROOT"/private/signing/*.provisionprofile | head -1)}"
TS=(--timestamp=none); [[ "${TIMESTAMP:-0}" == 1 ]] && TS=(--timestamp)
ENT="$MGT_BUILD/entitlements"; mkdir -p "$ENT"

# Team and application identifier come from the profile itself.
security cms -D -i "$PROFILE" > "$ENT/profile.plist"
TEAM=$(plutil -extract TeamIdentifier.0 raw -o - "$ENT/profile.plist")
APPID=$(plutil -extract Entitlements.com\\.apple\\.application-identifier raw -o - "$ENT/profile.plist")
[[ "$APPID" == "$TEAM.$BUNDLE_ID" ]] || { echo "Profile is for $APPID, expected $TEAM.$BUNDLE_ID"; exit 1; }

cat > "$ENT/plain.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>com.apple.security.cs.allow-jit</key><true/>
  <key>com.apple.security.cs.allow-unsigned-executable-memory</key><true/>
  <key>com.apple.security.cs.disable-executable-page-protection</key><true/>
  <key>com.apple.security.cs.disable-library-validation</key><true/>
  <key>com.apple.security.device.audio-input</key><true/>
</dict></plist>
EOF
sed -e "s#<dict>#<dict>\n  <key>com.apple.application-identifier</key><string>$APPID</string>\n  <key>com.apple.developer.team-identifier</key><string>$TEAM</string>\n  <key>com.apple.developer.cross-architecture-support</key><true/>#" \
  "$ENT/plain.plist" > "$ENT/loader.plist"

# 1. Loader bundle. A Wine that installs only its own wine.app (11.23) gives the loader from there.
[[ -f "$UNIX/wine" || ! -f "$APP/Contents/MacOS/wine" ]] || cp "$APP/Contents/MacOS/wine" "$UNIX/wine"
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS"
cp "$UNIX/wine" "$APP/Contents/MacOS/wine"
cp "$PROFILE" "$APP/Contents/embedded.provisionprofile"
WINE_VER=$("$OUT/bin/wine" --version 2>/dev/null | sed 's/^wine-//' || echo 0)
cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>wine</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleName</key><string>MGT Wine Loader</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$WINE_VER</string>
  <key>CFBundleVersion</key><string>$WINE_VER</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>LSUIElement</key><true/>
  <key>LSApplicationCategoryType</key><string>public.app-category.games</string>
  <key>NSPrincipalClass</key><string>WineApplication</string>
  <key>NSMicrophoneUsageDescription</key><string>A game may use the microphone, for example for voice chat.</string>
</dict></plist>
EOF
# Bundled dylibs (Vulkan loader, FreeType) live in out/wine/lib.
install_name_tool -add_rpath @executable_path/../../../../.. "$APP/Contents/MacOS/wine" 2>/dev/null || true
for exe in "$OUT/bin/wine" "$UNIX/wine"; do
  install_name_tool -add_rpath "@executable_path/../lib" "$exe" 2>/dev/null || true
done
# Unix modules dlopen libvulkan.1.dylib / libfreetype.6.dylib by leaf name, which dyld looks up through the
# caller's rpaths: point them at out/wine/lib.
for so in "$UNIX"/*.so; do
  grep -q "@loader_path/../.. " <<< "$(otool -l "$so")" || install_name_tool -add_rpath @loader_path/../.. "$so" 2>/dev/null || true
done

# 2. Sign inside out: libraries, plain executables, then the loader bundle.
sign() { codesign --force --options runtime "${TS[@]}" -s "$SIGN_ID" "$@"; }
find "$OUT" \( -name "*.so" -o -name "*.dylib" \) -type f -not -path "*/wine.app/*" -print0 | xargs -0 -n 16 codesign --force --options runtime "${TS[@]}" -s "$SIGN_ID" 2>&1 | grep -v "replacing existing signature" || true
for exe in "$OUT"/bin/*(.x) "$UNIX/wine"; do
  grep -q Mach-O <<< "$(file -b "$exe")" || continue
  sign --entitlements "$ENT/plain.plist" "$exe" 2>&1 | grep -v "replacing existing signature" || true
done
sign --entitlements "$ENT/loader.plist" "$APP" 2>&1 | grep -v "replacing existing signature" || true

codesign --verify --deep --strict "$APP" && echo "wine.app: signature OK"
codesign -d --entitlements - "$APP" 2>/dev/null | grep -c "cross-architecture-support" | sed 's/^/cross-architecture entitlement entries: /'
