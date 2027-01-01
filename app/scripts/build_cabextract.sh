#!/bin/zsh
# Builds cabextract (GPL-3.0-or-later, https://www.cabextract.org.uk) for Apple silicon into out/<target>/cabextract,
# for Winetricks: most Microsoft packages Winetricks installs are cabinet files, and macOS has no
# cabextract. Built once; again only when the version below changes. build_app.sh copies it to Contents/Helpers.
set -euo pipefail
source "${0:A:h:h:h}/paths.sh"
VERSION=1.11
SHA256=b5546db1155e4c718ff3d4b278573604f30dd64c3c5bfd4657cd089b823a3ac6
OUT="$MGT_OUT/cabextract"; W="$MGT_BUILD/cabextract"
TARGET="$OUT/cabextract"
STAMP="$OUT/cabextract.version"
if [[ -x "$TARGET" && "$(cat "$STAMP" 2>/dev/null)" == "$VERSION" ]]; then
    exit 0
fi
mkdir -p "$OUT" "$W"
ARCHIVE="$MGT_DL/app/cabextract-$VERSION.tar.gz"
if [[ ! -f "$ARCHIVE" ]]; then
    curl -sSfL "https://www.cabextract.org.uk/cabextract-$VERSION.tar.gz" -o "$ARCHIVE.part"
    mv "$ARCHIVE.part" "$ARCHIVE"
fi
GOT=$(shasum -a 256 "$ARCHIVE" | cut -d' ' -f1)
if [[ "$GOT" != "$SHA256" ]]; then
    echo "cabextract: the download does not match (sha256 $GOT)"; rm -f "$ARCHIVE"; exit 1
fi
rm -rf "$W/cabextract-$VERSION"
tar -xzf "$ARCHIVE" -C "$W"
cd "$W/cabextract-$VERSION"
./configure --quiet CFLAGS="-O2 -ffile-prefix-map=$MGT_ROOT=. -arch arm64 -mmacosx-version-min=26.0" >/dev/null
make -s >/dev/null 2>&1
cp cabextract "$TARGET"
cp COPYING "$OUT/cabextract-COPYING.txt"
echo "$VERSION" > "$STAMP"
echo "cabextract $VERSION built: $TARGET"
