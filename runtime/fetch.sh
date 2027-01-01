#!/bin/zsh
# Gets the runtime's pinned downloads into downloads/ (only the ones that are missing), checks every one against
# runtime/SHA256SUMS, and unpacks the compiler and GStreamer's development package into build/. Wine's and FEX's
# source is kept unpacked in sources/ (unpatched; only a version update replaces it): their archives are downloaded only
# when that source is missing, and are kept in downloads/ as the original files. Safe to run again.
# The other parts' scripts download nothing: what is missing here stops them.
set -euo pipefail
source "${0:A:h:h}/paths.sh"

get() { # url file
  if [[ ! -f "$MGT_DL/$2" ]]; then
    curl -fL --retry 3 -o "$MGT_DL/$2.part" "$1"; mv "$MGT_DL/$2.part" "$MGT_DL/$2"
  fi
  mgt_verify "$2"
}

# Wine and FEX: the versions of the target's series (runtime/wine/series, runtime/fex/series).
WS="$MGT_ROOT/runtime/wine/series/$MGT_TARGET"; FS="$MGT_ROOT/runtime/fex/series/$MGT_TARGET"
for f in "$WS.version" "$WS.base-tree" "$FS.version" "$FS.submodules" "$FS.base-tree"; do [[ -f "$f" ]] || { echo "Missing: ${f#$MGT_ROOT/}" >&2; exit 1; }; done
WINE_VER="$(tr -d '[:space:]' < "$WS.version")"; mgt_fex_version
# its folder on dl.winehq.org: 11.x for 11.23, 12.0 for 12.0 and its release candidates (12.0-rc3)
WINE_DIR="${WINE_VER%%.*}.x"; [[ "$WINE_VER" != *.0 && "$WINE_VER" != *.0-rc* ]] || WINE_DIR="${WINE_VER%%-*}"
LLVM_MINGW=20261020; GST_VER=1.28.6
# Wine Mono: the version Wine's mscoree asks for (dlls/mscoree/mscoree_private.h, WINE_MONO_VERSION).
MONO_VER=11.3.0
GST_PKG="gstreamer-1.0-devel-$GST_VER-universal.pkg"
get "https://dl.winehq.org/wine/wine-mono/$MONO_VER/wine-mono-$MONO_VER-arm64.tar.xz" "wine-mono-$MONO_VER-arm64.tar.xz"
# Wine Gecko (mshtml): the version Wine's mshtml asks for (dlls/mshtml/nsembed.c, GECKO_VERSION); x86 for 32-bit programs,
# x86_64 for 64-bit Intel programs (ARM64EC, run by FEX). There is no ARM64 Gecko. Checked against CrossOver's copy.
GECKO_VER=2.47.4
for a in x86 x86_64; do get "https://dl.winehq.org/wine/wine-gecko/$GECKO_VER/wine-gecko-$GECKO_VER-$a.tar.xz" "wine-gecko-$GECKO_VER-$a.tar.xz"; done
get "https://github.com/mstorsjo/llvm-mingw/releases/download/$LLVM_MINGW/llvm-mingw-$LLVM_MINGW-ucrt-macos-universal.tar.xz" "llvm-mingw-$LLVM_MINGW.tar.xz"
get "https://gstreamer.freedesktop.org/data/pkg/osx/$GST_VER/$GST_PKG" "$GST_PKG"
# The shared libraries (runtime/libs/build.sh)
get "https://github.com/libsdl-org/SDL/archive/refs/tags/release-2.32.10.tar.gz" SDL-2.32.10.tar.gz
get "https://github.com/KhronosGroup/Vulkan-Headers/archive/refs/tags/v1.4.363.tar.gz" Vulkan-Headers-v1.4.363.tar.gz
get "https://github.com/KhronosGroup/Vulkan-Loader/archive/refs/tags/v1.4.363.tar.gz" Vulkan-Loader-v1.4.363.tar.gz
get "https://downloads.sourceforge.net/project/freetype/freetype2/2.15.0/freetype-2.15.0.tar.xz" freetype-2.15.0.tar.xz
get "https://gmplib.org/download/gmp/gmp-6.3.0.tar.xz" gmp-6.3.0.tar.xz
get "https://ftp.gnu.org/gnu/nettle/nettle-3.10.2.tar.gz" nettle-3.10.2.tar.gz
get "https://www.gnupg.org/ftp/gcrypt/gnutls/v3.8/gnutls-3.8.10.tar.xz" gnutls-3.8.10.tar.xz
[[ -x "$MGT_TOOLCHAIN/llvm-mingw/bin/aarch64-w64-mingw32-clang" ]] || {
  mkdir -p "$MGT_TOOLCHAIN"
  tar -xf "$MGT_DL/llvm-mingw-$LLVM_MINGW.tar.xz" -C "$MGT_TOOLCHAIN"
  mv "$MGT_TOOLCHAIN/llvm-mingw-$LLVM_MINGW-ucrt-macos-universal" "$MGT_TOOLCHAIN/llvm-mingw"
}

# Wine's and FEX's source, unpatched, kept in sources/ for the builds and for reading (like the drivers'). Each must be
# the tree its series records (<target>.base-tree). One that is there and right needs no archive, so nothing is
# downloaded for it. One that is missing is downloaded, checked and unpacked. One that differs stops here: it is never
# replaced; only a version update moves it away.
sha() { grep " $1\$" "$MGT_SUMS" | cut -d' ' -f1; }
U=""; trap '[[ -z "$U" || ! -d "$U" ]] || rm -rf "${U:?}"' EXIT   # the temporary unpack folder, also when stopped
kept() { # <folder> <base-tree file>: true when the folder is there and is that tree; stops when it is there and is not
  [[ -d "$1" ]] || return 1
  local have want; have="$(mgt_tree "$1")"; want="$(tr -d '[:space:]' < "$2")"
  [[ "$have" == "$want" ]] || { echo "${1#$MGT_ROOT/} is tree $have, not $want (${2#$MGT_ROOT/}): changed? Compare with its .state" >&2; exit 1; }
}
WINE_SRC="$MGT_SRC/wine-$WINE_VER"
if ! kept "$WINE_SRC" "$WS.base-tree"; then
  get "https://dl.winehq.org/wine/source/$WINE_DIR/wine-$WINE_VER.tar.xz" "wine-$WINE_VER.tar.xz"
  U="$(mktemp -d "$MGT_BUILD/unpack.XXXXXX")"
  tar -xf "$MGT_DL/wine-$WINE_VER.tar.xz" -C "$U"
  HAVE="$(mgt_tree "$U/wine-$WINE_VER")"; WANT="$(tr -d '[:space:]' < "$WS.base-tree")"
  [[ "$HAVE" == "$WANT" ]] || { echo "Wine's source is tree $HAVE, not $WANT ($MGT_TARGET.base-tree): not kept" >&2; exit 1; }
  { print -r -- "https://dl.winehq.org/wine/source/$WINE_DIR/wine-$WINE_VER.tar.xz $(sha "wine-$WINE_VER.tar.xz")"
    print -r -- "tree $HAVE (unpatched; the patches: runtime/wine/series/$MGT_TARGET)"
  } > "$WINE_SRC.state"
  mv "$U/wine-$WINE_VER" "$WINE_SRC"; rmdir "$U"
fi
FEX_BASE="$(tr -d '[:space:]' < "$FS.base-tree")"
if ! kept "$FEX_SRC" "$FS.base-tree"; then
  if [[ "$FEX_VER" =~ '^[0-9a-f]{40}$' ]]; then get "https://codeload.github.com/FEX-Emu/FEX/tar.gz/$FEX_VER" "$FEX_TGZ"
  else get "https://github.com/FEX-Emu/FEX/archive/refs/tags/$FEX_VER.tar.gz" "$FEX_TGZ"; fi
  # its submodules, at the commits its series records
  grep -vE '^[[:space:]]*(#|$)' "$FS.submodules" | while read -r _ repo commit; do
    get "https://codeload.github.com/$repo/tar.gz/$commit" "${repo:t}-$commit.tar.gz"
  done
  U="$(mktemp -d "$MGT_BUILD/unpack.XXXXXX")"
  tar -xf "$MGT_DL/$FEX_TGZ" -C "$U"
  TOP=("$U"/*(/)); [[ ${#TOP} == 1 ]] || { echo "$FEX_TGZ: not one top folder" >&2; exit 1; }
  grep -vE '^[[:space:]]*(#|$)' "$FS.submodules" | while read -r sub repo commit; do   # not "path": in zsh that is PATH
    rm -rf "${TOP[1]:?}/${sub:?}"; mkdir -p "$TOP[1]/$sub"
    tar -xzf "$MGT_DL/${repo:t}-$commit.tar.gz" -C "$TOP[1]/$sub" --strip-components 1
  done
  HAVE="$(mgt_tree "$TOP[1]")"
  [[ "$HAVE" == "$FEX_BASE" ]] || { echo "FEX's source is tree $HAVE, not $FEX_BASE ($MGT_TARGET.base-tree): not kept" >&2; exit 1; }
  { print -r -- "https://github.com/FEX-Emu/FEX $FEX_VER $FEX_LABEL $(sha "$FEX_TGZ")"
    grep -vE '^[[:space:]]*(#|$)' "$FS.submodules" | while read -r sub repo commit; do
      print -r -- "submodule $sub https://github.com/$repo $commit $(sha "${repo:t}-$commit.tar.gz")"; done
    print -r -- "tree $HAVE (unpatched; the patches: runtime/fex/series/$MGT_TARGET)"
  } > "$FEX_SRC.state"
  mv "$TOP[1]" "$FEX_SRC"; rmdir "$U"
fi
# Unpacked, not installed: headers for Wine, licence texts for build-codecs.sh.
[[ -d "$MGT_BUILD/gst-devel" ]] || pkgutil --expand-full "$MGT_DL/$GST_PKG" "$MGT_BUILD/gst-devel"
echo "Downloads checked; Wine's and FEX's source in sources/; compiler and GStreamer's headers unpacked"
