#!/bin/zsh
# Puts GStreamer's decoders into the Wine in MGT_WINE for winegstreamer: the plugins below and the libraries they need, arm64 only,
# from the official GStreamer runtime in /Library/Frameworks. Decoders and demuxers only: no encoders, nothing GPL.
# Run after assemble.sh; sign.sh comes next. launch.py points GStreamer at the Wine's lib/gstreamer-1.0 per launch.
set -euo pipefail

source "${0:A:h:h:h}/paths.sh"
# MGT_WINE=<the Wine's folder>; wine/build.sh runs this with it.
WINE="${MGT_WINE:?the Wine to work on}"
GST_VER=1.28.6
FW=/Library/Frameworks/GStreamer.framework/Versions/1.0
LIB="$WINE/lib"
PLUGINS=(
  coreelements typefindfunctions playback videoconvertscale audioconvert audioresample videofilter deinterlace volume
  pbtypes rawparse autodetect
  isomp4 matroska avi asf ogg mpegpsdemux mpegtsdemux wavparse aiff id3demux apetag flv mxf audioparsers videoparsersbad
  applemedia vpx dav1d theora libav
  vorbis opus flac mpg123 adpcmdec alaw mulaw
)

[[ -x "$WINE/bin/wine" ]] || { echo "No Wine in $WINE (runtime/wine/build.sh)"; exit 1; }
grep -q "version $GST_VER" <<< "$("$FW/bin/gst-inspect-1.0" --version 2>/dev/null)" \
  || { echo "Needs the GStreamer $GST_VER runtime in /Library/Frameworks (gstreamer.freedesktop.org)"; exit 1; }

rm -rf "$LIB/gstreamer-1.0"
mkdir -p "$LIB/gstreamer-1.0"

# One Mach-O: arm64 only, no rpaths of its own, then the rpath it needs.
prepare() { # file rpath
  lipo -thin arm64 "$1" -output "$1.thin" 2>/dev/null && mv "$1.thin" "$1"
  chmod u+w "$1"
  otool -l "$1" | awk '/LC_RPATH/{getline; getline; print $2}' | while read -r old; do
    install_name_tool -delete_rpath "$old" "$1" 2>/dev/null || true
  done
  install_name_tool -add_rpath "$2" "$1" 2>/dev/null || true
}

copy_needed() { # file: copies every @rpath library it links to, then theirs
  otool -L "$1" | awk 'NR>1 && $1 ~ /^@rpath\//{print $1}' | while read -r dep; do
    local name="${dep#@rpath/}"
    [[ "$name" == "${1:t}" || "$name" == *.so || -f "$LIB/$name" ]] && continue
    [[ -f "$FW/lib/$name" ]] || { echo "Missing $name, needed by ${1:t}"; exit 1; }
    cp -fL "$FW/lib/$name" "$LIB/$name"
    prepare "$LIB/$name" @loader_path
    copy_needed "$LIB/$name"
  done
}

for name in $PLUGINS; do
  license=$("$FW/bin/gst-inspect-1.0" --plugin "$name" 2>/dev/null | awk '/^  License/{print $2}')
  [[ "$license" == *GPL* && "$license" != *LGPL* ]] && { echo "$name is $license: not bundling it"; exit 1; }
  file="$LIB/gstreamer-1.0/libgst$name.dylib"
  cp -fL "$FW/lib/gstreamer-1.0/libgst$name.dylib" "$file"
  prepare "$file" @loader_path/..
  copy_needed "$file"
done
copy_needed "$LIB/wine/aarch64-unix/winegstreamer.so"

# Nothing GPL may come in as a dependency.
if ls "$LIB" | grep -iE "x264|x265|xvid|dvdread|dvdnav|a52|dca|mpeg2|rtmp"; then echo "GPL library pulled in: stopping"; exit 1; fi
for f in "$LIB"/libavcodec*.dylib(N) "$LIB"/libavutil*.dylib(N); do
  grep -q "license: GPL" <<< "$(strings "$f")" && { echo "${f:t} is a GPL build: stopping"; exit 1; }
done

# Licence texts from the development package.
SHARE="$WINE/share/licenses/gstreamer"
rm -rf "$SHARE"; mkdir -p "$SHARE"
cp -R "$MGT_BUILD"/gst-devel/*.pkg/Payload/share/licenses/* "$SHARE/" 2>/dev/null || true

du -sh "$LIB/gstreamer-1.0"
echo "Codecs: ${#PLUGINS} plugins, $(ls "$LIB"/*.dylib | wc -l | tr -d ' ') libraries in lib"
