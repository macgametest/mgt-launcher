#!/bin/zsh
# Native libraries the runtime needs, in build/<target>/stage/lib (wine/assemble.sh copies them into the Wine).
# Everything comes from downloads/ (runtime/fetch.sh); this script downloads nothing.
# - SDL2 (zlib): built here from the pinned release; Wine's winebus uses it for controllers (configure needs
#   its headers, so this runs before wine/build.sh; pkg-config file in build/<target>/sdl2-install).
# - libvulkan.1.dylib: Khronos Vulkan-Loader (Apache-2.0), built here from the pinned tag.
# - libfreetype.6.dylib (FTL/GPL-2): built here from the pinned release for macOS 15, with zlib only (no libpng, Brotli,
#   bzip2, HarfBuzz or Apple's HVF fonts, which the macOS 27 SDK offers: Wine needs none of them). Homebrew's copy was built for the build Mac's macOS (27) and its
#   libpng and Brotli with it, so they would not load on macOS 26 (found 2026-11-16).
# - libgnutls.30.dylib (LGPL-2.1+): built here, with GMP (LGPL-3/GPL-2) and Nettle (LGPL-3/GPL-2) linked in, no p11-kit,
#   IDN or extra tools. Wine's secur32 (schannel: HTTPS through WinHTTP/WinINet) and bcrypt load it at run time.
set -euo pipefail

source "${0:A:h:h:h}/paths.sh"
ROOT="$MGT_ROOT"; DL="$MGT_DL"; WORK="$MGT_BUILD"; LIB="$WORK/stage/lib"
VK_VER=v1.4.363
SDL_VER=2.32.10
export PATH="/opt/homebrew/bin:$PATH"
mkdir -p "$DL" "$WORK" "$LIB"
# No library carries the folder it was built in: source
# paths are written relative to the repository, and the debug symbol table (which names the object files) is taken
# off the finished libraries. Libraries built before this are built again, once.
PATHMAP="-ffile-prefix-map=$ROOT=."
if [[ ! -f "$WORK/.libs-path-map" ]]; then
  rm -rf "$WORK/sdl2-build" "$WORK/sdl2-install" "$WORK/vk-loader-build" "$WORK/freetype" "$WORK/freetype-install" \
    "$WORK/gmp" "$WORK/nettle" "$WORK/gnutls" "$WORK/tls-install"
fi

fetch_unpack() { # url tarball dir
  mgt_verify "$2"
  [[ -d "$WORK/$3" ]] || { mkdir -p "$WORK/$3"; tar -xzf "$DL/$2" -C "$WORK/$3" --strip-components 1; }
}

# 1. SDL2.
fetch_unpack "https://github.com/libsdl-org/SDL/archive/refs/tags/release-$SDL_VER.tar.gz" "SDL-$SDL_VER.tar.gz" SDL2
if [[ ! -f "$WORK/sdl2-install/lib/libSDL2-2.0.0.dylib" ]]; then
  cmake -S "$WORK/SDL2" -B "$WORK/sdl2-build" -G Ninja -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \
    -DCMAKE_INSTALL_PREFIX="$WORK/sdl2-install" -DCMAKE_INSTALL_NAME_DIR=@rpath \
    -DCMAKE_C_FLAGS="$PATHMAP" -DCMAKE_OBJC_FLAGS="$PATHMAP" \
    -DSDL_SHARED=ON -DSDL_STATIC=OFF -DSDL_TEST=OFF > "$WORK/sdl2-configure.log" 2>&1 \
    || { tail -n 20 "$WORK/sdl2-configure.log"; exit 1; }
  ninja -C "$WORK/sdl2-build" install > "$WORK/sdl2-build.log" 2>&1 || { grep -n error "$WORK/sdl2-build.log" | head; exit 1; }
fi
cp -fL "$WORK/sdl2-install/lib/libSDL2-2.0.0.dylib" "$LIB/libSDL2-2.0.0.dylib"
install_name_tool -id @rpath/libSDL2-2.0.0.dylib "$LIB/libSDL2-2.0.0.dylib" 2>/dev/null

# 2. Vulkan loader.
fetch_unpack "https://github.com/KhronosGroup/Vulkan-Headers/archive/refs/tags/$VK_VER.tar.gz" "Vulkan-Headers-$VK_VER.tar.gz" Vulkan-Headers
fetch_unpack "https://github.com/KhronosGroup/Vulkan-Loader/archive/refs/tags/$VK_VER.tar.gz" "Vulkan-Loader-$VK_VER.tar.gz" Vulkan-Loader
if [[ ! -f "$WORK/vk-headers-install/share/vulkan/registry/vk.xml" ]]; then
  cmake -S "$WORK/Vulkan-Headers" -B "$WORK/vk-headers-build" -G Ninja -DCMAKE_INSTALL_PREFIX="$WORK/vk-headers-install" >/dev/null
  cmake --install "$WORK/vk-headers-build" >/dev/null
fi
if [[ ! -f "$WORK/vk-loader-build/build.ninja" ]]; then
  cmake -S "$WORK/Vulkan-Loader" -B "$WORK/vk-loader-build" -G Ninja -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \
    -DVULKAN_HEADERS_INSTALL_DIR="$WORK/vk-headers-install" -DUPDATE_DEPS=OFF -DBUILD_TESTS=OFF \
    -DCMAKE_C_FLAGS="$PATHMAP" -DCMAKE_ASM_FLAGS="$PATHMAP" > "$WORK/vk-loader-configure.log" 2>&1 \
    || { tail -n 20 "$WORK/vk-loader-configure.log"; exit 1; }
fi
ninja -C "$WORK/vk-loader-build" > "$WORK/vk-loader-build.log" 2>&1 || { grep -nE "error" "$WORK/vk-loader-build.log" | head; exit 1; }
cp -fL "$(find "$WORK/vk-loader-build/loader" -name 'libvulkan.1*.dylib' | head -1)" "$LIB/libvulkan.1.dylib"
install_name_tool -id @rpath/libvulkan.1.dylib "$LIB/libvulkan.1.dylib" 2>/dev/null

# 3. FreeType, for macOS 15 (the runtime's floor), zlib from the system, nothing else.
FT_VER=2.15.0
FT_TAR="freetype-$FT_VER.tar.xz"
mgt_verify "$FT_TAR"
rm -f "$LIB"/libfreetype*(N) "$LIB"/libpng*(N) "$LIB"/libbrotli*(N)
if [[ ! -f "$WORK/freetype-install/lib/libfreetype.6.dylib" ]]; then
  rm -rf "$WORK/freetype"; mkdir -p "$WORK/freetype"; tar -xf "$DL/$FT_TAR" -C "$WORK/freetype" --strip-components 1
  (cd "$WORK/freetype" && env -u SDKROOT MACOSX_DEPLOYMENT_TARGET=15.0 CFLAGS="-O2 -arch arm64 -mmacosx-version-min=15.0 $PATHMAP" \
     LDFLAGS="-arch arm64 -mmacosx-version-min=15.0" ./configure --prefix="$WORK/freetype-install" \
     --enable-shared --disable-static --with-zlib=yes --with-bzip2=no --with-png=no --with-harfbuzz=no --with-brotli=no ac_cv_header_hvf_Scaler_h=no \
     > "$WORK/freetype-configure.log" 2>&1 && make -j"$(sysctl -n hw.ncpu)" install > "$WORK/freetype-build.log" 2>&1) \
    || { tail -n 20 "$WORK/freetype-configure.log" "$WORK/freetype-build.log"; exit 1; }
fi
cp -fL "$WORK/freetype-install/lib/libfreetype.6.dylib" "$LIB/libfreetype.6.dylib"; chmod u+w "$LIB/libfreetype.6.dylib"
install_name_tool -id @rpath/libfreetype.6.dylib "$LIB/libfreetype.6.dylib" 2>/dev/null
if grep -qE "homebrew|libpng|libbrotli" <<< "$(otool -L "$LIB/libfreetype.6.dylib")"; then echo "FreeType links Homebrew libraries" >&2; exit 1; fi
# 4. GnuTLS for Wine's schannel and bcrypt, with GMP and Nettle built in (static, position independent).
GMP_VER=6.3.0; NETTLE_VER=3.10.2; GNUTLS_VER=3.8.10
TLS="$WORK/tls-install"
unpack_xz() { # url tarball dir
  mgt_verify "$2"
  [[ -d "$WORK/$3" ]] || { mkdir -p "$WORK/$3"; tar -xf "$DL/$2" -C "$WORK/$3" --strip-components 1; }
}
if [[ ! -f "$TLS/lib/libgnutls.30.dylib" ]]; then
  export CFLAGS="-O2 -fPIC -mmacosx-version-min=15.0 $PATHMAP" MACOSX_DEPLOYMENT_TARGET=15.0
  unpack_xz "https://gmplib.org/download/gmp/gmp-$GMP_VER.tar.xz" "gmp-$GMP_VER.tar.xz" gmp
  (cd "$WORK/gmp" && ./configure --prefix="$TLS" --enable-static --disable-shared --with-pic > "$WORK/gmp-configure.log" 2>&1 \
    && make -j"$(sysctl -n hw.ncpu)" install > "$WORK/gmp-build.log" 2>&1) || { tail -n 20 "$WORK/gmp-build.log" "$WORK/gmp-configure.log"; exit 1; }
  unpack_xz "https://ftp.gnu.org/gnu/nettle/nettle-$NETTLE_VER.tar.gz" "nettle-$NETTLE_VER.tar.gz" nettle
  (cd "$WORK/nettle" && ./configure --prefix="$TLS" --enable-static --disable-shared --enable-pic --disable-documentation \
      --with-include-path="$TLS/include" --with-lib-path="$TLS/lib" > "$WORK/nettle-configure.log" 2>&1 \
    && make -j"$(sysctl -n hw.ncpu)" install > "$WORK/nettle-build.log" 2>&1) || { tail -n 20 "$WORK/nettle-build.log" "$WORK/nettle-configure.log"; exit 1; }
  unpack_xz "https://www.gnupg.org/ftp/gcrypt/gnutls/v3.8/gnutls-$GNUTLS_VER.tar.xz" "gnutls-$GNUTLS_VER.tar.xz" gnutls
  (cd "$WORK/gnutls" && PKG_CONFIG_PATH="$TLS/lib/pkgconfig" CPPFLAGS="-I$TLS/include" LDFLAGS="-L$TLS/lib" \
      GMP_CFLAGS="-I$TLS/include" GMP_LIBS="-L$TLS/lib -lgmp" ./configure --prefix="$TLS" --enable-shared --disable-static \
      --without-p11-kit --with-included-libtasn1 --with-included-unistring --without-idn --without-zlib --without-brotli \
      --without-zstd --without-tpm --without-tpm2 --disable-tools --disable-doc --disable-manpages --disable-tests \
      --disable-cxx --disable-guile --disable-nls > "$WORK/gnutls-configure.log" 2>&1 \
    && make -j"$(sysctl -n hw.ncpu)" install > "$WORK/gnutls-build.log" 2>&1) || { tail -n 30 "$WORK/gnutls-build.log" "$WORK/gnutls-configure.log"; exit 1; }
  unset CFLAGS
fi
cp -fL "$TLS/lib/libgnutls.30.dylib" "$LIB/libgnutls.30.dylib"; chmod u+w "$LIB/libgnutls.30.dylib"
install_name_tool -id @rpath/libgnutls.30.dylib "$LIB/libgnutls.30.dylib" 2>/dev/null
otool -L "$LIB/libgnutls.30.dylib" | awk 'NR>1 && $1 !~ /^(\/usr\/lib|\/System|@rpath)/ {print "unexpected dependency: " $1; bad=1} END {exit bad}'

# The debug symbol table goes (it names the object files by their full path); then no library may hold the path.
for lib in "$LIB"/libSDL2-2.0.0.dylib "$LIB"/libvulkan.1.dylib "$LIB"/libfreetype.6.dylib "$LIB"/libgnutls.30.dylib; do
  strip -S "$lib" 2>/dev/null
done
if grep -laF "$ROOT" "$LIB"/*.dylib; then echo "these libraries hold the build folder's path" >&2; exit 1; fi
touch "$WORK/.libs-path-map"

ls "$LIB"
