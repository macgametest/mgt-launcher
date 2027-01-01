#!/bin/zsh
# MTLd3D's own release files, checked against their recorded checksum, into out/<target>/mtld3d-release (the same
# layout as build.sh): the comparison for our build (MGT_MTLD3D=release for an app with it).
set -euo pipefail
source "${0:A:h}/common.sh"
SHA256=f3112c6d54c67a375e09208aba3eae54b3dab624a8cd1cb1076b2f282e477183
TAR="$MGT_DL/mtld3d-$MTLD3D_TAG.tar.xz"; X="$MGT_BUILD/mtld3d-release"; r="$MGT_OUT/mtld3d-release"
[[ -f "$TAR" ]] || curl -fL -o "$TAR" "https://github.com/athei/mtld3d/releases/download/$MTLD3D_TAG/mtld3d.tar.xz"
[[ "$(shasum -a 256 "$TAR" | cut -d' ' -f1)" == "$SHA256" ]] || { echo "${TAR:t}: checksum differs" >&2; exit 1; }
rm -rf "$X" "$r"; mkdir -p "$X" "$r"/{aarch64-windows,i386-windows,aarch64-unix}
tar -xf "$TAR" -C "$X"
cp "$X/wine/i386-windows/d3d8.dll" "$r/i386-windows/"
for arch in aarch64 i386; do cp "$X/wine/$arch-windows/d3d9.dll" "$X/wine/$arch-windows/mtld3d.dll" "$r/$arch-windows/"; done
cp "$X/wine/aarch64-unix/mtld3d.so" "$r/aarch64-unix/"
cp "$X/LICENSE" "$r/"; cp "$X/mtld3d.conf" "$r/mtld3d.conf.sample"; echo "$MTLD3D_TAG" > "$r/VERSION"
echo "Made $r ($MTLD3D_TAG, its makers' files)"
