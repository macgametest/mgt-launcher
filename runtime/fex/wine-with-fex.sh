#!/bin/zsh
# A copy of a built Wine with another FEX in it, for testing a FEX build without a Wine build:
#   wine-with-fex.sh <wine (e.g. out/arm64/wine)> <FEX output (e.g. out/arm64/fex-trial)> <target folder>
# The copy is an APFS clone (no extra disk). Replaced: FEX's two PE modules, under both names the one Wine uses
# (libarm64ecfex.dll = xtajit64.dll, libwow64fex.dll = xtajit.dll; runtime/wine/build.sh). The signed Unix helper
# of the Wine stays (it is built from the same runtime/fex/patches/base/fexunixlib_darwin.cpp). The target is replaced; it
# must not be in use.
set -euo pipefail
WINE="${1:?a built Wine}"; FEX="${2:?a FEX output folder}"; TARGET="${3:?target folder}"
W64=lib/wine/aarch64-windows
for f in libarm64ecfex.dll libwow64fex.dll xtajit64.dll xtajit.dll; do [[ -f "$WINE/$W64/$f" ]] || { echo "$WINE has no $W64/$f" >&2; exit 1; }; done
for f in libarm64ecfex.dll libwow64fex.dll; do [[ -f "$FEX/$f" ]] || { echo "$FEX has no $f" >&2; exit 1; }; done
rm -rf "$TARGET"; mkdir -p "${TARGET:h}"
cp -cR "$WINE" "$TARGET"
cp -f "$FEX/libarm64ecfex.dll" "$TARGET/$W64/libarm64ecfex.dll"
cp -f "$FEX/libarm64ecfex.dll" "$TARGET/$W64/xtajit64.dll"
cp -f "$FEX/libwow64fex.dll" "$TARGET/$W64/libwow64fex.dll"
cp -f "$FEX/libwow64fex.dll" "$TARGET/$W64/xtajit.dll"
if [[ -f "$TARGET/lib/wine/mgt-engine.json" ]]; then
  python3 - "$TARGET/lib/wine/mgt-engine.json" "$(cat "$FEX/VERSION.txt" 2>/dev/null || echo "$FEX")" <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p)); d["fex"] = sys.argv[2]; open(p, "w").write(json.dumps(d) + "\n")
PY
fi
codesign -v "$TARGET/lib/wine/aarch64-unix/wine.app" || { echo "Loader signature broken" >&2; exit 1; }
"$TARGET/bin/wine" --version >/dev/null || { echo "The copy does not start" >&2; exit 1; }
echo "$TARGET: $(basename "$WINE") with FEX from $FEX"
shasum -a 256 "$TARGET/$W64/libarm64ecfex.dll" "$TARGET/$W64/libwow64fex.dll" | sed "s|$TARGET/||"
