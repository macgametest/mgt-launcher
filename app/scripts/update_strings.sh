#!/bin/bash
# Refreshes resources/Localizable.xcstrings from the Swift sources: new English texts are added, texts no longer in the
# code are marked stale, translations are kept. Run after changing UI text; commit the catalog.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CATALOG="$ROOT/resources/Localizable.xcstrings"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
xcrun xcstringstool extract --SwiftUI --modern-localizable-strings "$ROOT"/Sources/MGTLauncher/*.swift -o "$TMP" >/dev/null
[[ -f "$CATALOG" ]] || echo '{"sourceLanguage":"en","strings":{},"version":"1.0"}' > "$CATALOG"
xcrun xcstringstool sync "$CATALOG" --stringsdata "$TMP"/*.stringsdata
echo "$(python3 -c "import json,sys;print(len(json.load(open(sys.argv[1]))['strings']))" "$CATALOG") texts in $CATALOG"
