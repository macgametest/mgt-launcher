#!/bin/zsh
# Builds the one Wine: the official Wine of its list's .version from sources/wine-<version> (runtime/fetch.sh puts it
# there, unpatched) + the patches of its list, in order, with our FEX
# (runtime/fex/build.sh), the shared libraries (runtime/libs/build.sh) and the decoders, assembled and signed.
# The patch list is runtime/wine/series/<target> (arm64); the Wine goes to out/<target>/wine.
# series/<target>.version names the official Wine it is for (12.0-rc3 since 2026-12-30; 11.23: tag archive/wine-11.23).
# series/<target>.tree holds the git tree id of the patched source. The build stops before compiling when it differs.
#   MGT_WINE_TITLE   the name in mgt-engine.json (default "MGT Wine (one) <version>")
#   MGT_FEX          another FEX output folder (default out/<target>/fex)
#   FRESH=1          starts the build folder over; SOURCE_ONLY=1 stops after the source check
#   RESIGN=1         keeps no file of the Wine before: every file as just built and signed (see step 5)
# The same code gives the same files: linked with ZERO_AR_DATE=1 and -reproducible (Mac files: the build id no longer
# follows the object files' dates) and /Brepro (Windows files: the PE timestamp is a hash of the file, as in Windows'
# own DLLs; Wine links them in lld-link's style, so -Wl,-Brepro, not MinGW's -Xlink=). Windows object files get no
# compile time either (-mno-incremental-linker-compatible: else the static libraries, lib*.a, change with every build).
# Signatures still differ, so step 5 keeps every file of the Wine before whose code did not change.
# The graphics layers are not part of it (drivers/).
set -euo pipefail

source "${0:A:h:h:h}/paths.sh"
ROOT="$MGT_ROOT"
SERIES="$MGT_TARGET"
LIST="$ROOT/runtime/wine/series/$SERIES"
[[ -f "$LIST" && -f "$LIST.tree" && -f "$LIST.version" ]] || { echo "No series $SERIES with its .tree and .version in runtime/wine/series" >&2; exit 1; }
WINE_VER="$(tr -d '[:space:]' < "$LIST.version")"
WINE_SRC="$MGT_SRC/wine-$WINE_VER"
# series/<target>.loader "wine": keep the Wine's own loader link flags, but with a page zero of 0x170000000 instead of
# its 8 GB (step 2c); without it the loader is linked with Highball's layout (step 2b), as the one Wine always was.
LOADER=highball; [[ ! -f "$LIST.loader" ]] || LOADER="$(tr -d '[:space:]' < "$LIST.loader")"
PAGEZERO=0x0000000170000000
STAGE="$MGT_BUILD/wine"
ENGINE_NAME="${MGT_WINE_TITLE:-MGT Wine (one) $WINE_VER}"
FEX="${MGT_FEX:-$MGT_OUT/fex}"
# The one Wine has MSync (the patches "Add msync ..."): launch.py turns it on unless the game's Fast Sync switch is off.
MSYNC=true
SRC="$STAGE/work/wine-src"
BLD="$STAGE/work/wine-build"
OUT="$MGT_OUT/wine"
JOBS="${JOBS:-$(sysctl -n hw.ncpu)}"
PATHMAP="-ffile-prefix-map=$STAGE=. -ffile-prefix-map=$ROOT=."
PREFIX=/opt/mgt-wine
GST_VER=1.28.6
# assemble.sh and sign.sh build and sign macOS files: they run with the caller's PATH (Apple's clang), not with
# llvm-mingw first, which the Wine build needs
ORIG_PATH="$PATH"

if [[ "${SOURCE_ONLY:-0}" != 1 ]]; then
  for f in libarm64ecfex.dll libwow64fex.dll libarm64ecfex.so libwow64fex.so; do
    [[ -f "$FEX/$f" ]] || { echo "No $f in $FEX (runtime/fex/build.sh)" >&2; exit 1; }
  done
  [[ -f "$MGT_BUILD/sdl2-install/lib/pkgconfig/sdl2.pc" ]] || { echo "Run runtime/libs/build.sh first" >&2; exit 1; }
fi
[[ "${FRESH:-0}" == 1 ]] && rm -rf "$STAGE"
mkdir -p "$STAGE/work"

# 1. The source: official Wine + the series, put together in a git index (a folder of its own, no history), checked
# against the recorded tree, then written out as exactly that tree. .applied names the tree the source was made from.
TREE="$(tr -d '[:space:]' < "$LIST.tree")"
PATCH_FILES=("${(@f)$(grep -v '^#' "$LIST")}")
if [[ ! -f "$SRC/.applied" || "$(cat "$SRC/.applied")" != "$TREE" ]]; then
  [[ -d "$WINE_SRC" ]] || { echo "No ${WINE_SRC#$ROOT/} (runtime/fetch.sh)" >&2; exit 1; }
  CHECK="$STAGE/work/source-check"
  rm -rf "$SRC" "$BLD" "$CHECK"; mkdir -p "$SRC"
  # the patches go into a git index only: the kept source in sources/ is read, never written
  git init -q --bare "$CHECK/git"
  g() { git --git-dir="$CHECK/git" --work-tree="$WINE_SRC" -c core.bare=false -c core.autocrlf=false -c core.fileMode=true "$@"; }
  (cd "$WINE_SRC" && g add -A -f .)
  for p in "${PATCH_FILES[@]}"; do
    (cd "$WINE_SRC" && g apply --cached --whitespace=nowarn "$ROOT/runtime/wine/$p") || { echo "Does not apply: $p" >&2; exit 1; }
  done
  HAVE="$(g write-tree)"
  [[ "$HAVE" == "$TREE" ]] || { echo "The patched source is tree $HAVE, not $TREE ($SERIES.tree): not built. ${WINE_SRC#$ROOT/} changed? Compare with its .state" >&2; exit 1; }
  git --git-dir="$CHECK/git" archive "$TREE" | tar -x -C "$SRC"
  print -r -- "$TREE" > "$SRC/.applied"
  rm -rf "$CHECK"
fi
echo "Source: official Wine $WINE_VER + ${#PATCH_FILES} patches of $SERIES = tree $TREE"
[[ "${SOURCE_ONLY:-0}" == 1 ]] && exit 0

export PATH="$MGT_TOOLCHAIN/llvm-mingw/bin:/opt/homebrew/opt/bison/bin:/opt/homebrew/opt/flex/bin:/opt/homebrew/opt/gettext/bin:/opt/homebrew/bin:$PATH"
export PKG_CONFIG_PATH="$MGT_BUILD/sdl2-install/lib/pkgconfig:/opt/homebrew/opt/freetype/lib/pkgconfig"
GST="$MGT_BUILD/gst-devel"
PKG_CONFIG_PATH="$PKG_CONFIG_PATH:$GST/gstreamer-1.0-core-devel-$GST_VER-universal.pkg/Payload/lib/pkgconfig:$GST/base-system-1.0-devel-$GST_VER-universal.pkg/Payload/lib/pkgconfig"
export MACOSX_DEPLOYMENT_TARGET=15.0

# Linking that depends only on the code (see the top); configure takes LDFLAGS and CROSSLDFLAGS below.
export ZERO_AR_DATE=1

# 2. Configure. pipe2 and dup3 are macOS 27.0 in the SDK: found by configure, they are weak imports that are NULL on
# macOS 26, and ntdll's server_pipe calls pipe2 unchecked (a crash at Wine's first start). Without them Wine takes its
# pipe + fcntl(FD_CLOEXEC) path on every macOS, as every Mac Wine did before SDK 27. A build folder configured with
# them is configured again (most of the Wine compiles again then).
if [[ ! -f "$BLD/Makefile" ]] || grep -qE "^#define HAVE_(PIPE2|DUP3) 1" "$BLD/include/config.h" 2>/dev/null; then
  mkdir -p "$BLD"
  (cd "$BLD" && "$SRC/configure" \
    --prefix="$PREFIX" \
    --enable-archs=i386,aarch64,arm64ec \
    CFLAGS="-g -O2 $PATHMAP" CROSSCFLAGS="-O2 $PATHMAP -mno-incremental-linker-compatible" LDFLAGS="-Wl,-reproducible" CROSSLDFLAGS="-Wl,-Brepro" \
    --with-vulkan ac_cv_lib_soname_vulkan=libvulkan.1.dylib \
    --with-sdl ac_cv_lib_soname_SDL2=libSDL2-2.0.0.dylib \
    --with-freetype \
    --with-gstreamer GSTREAMER_LIBS="-L/Library/Frameworks/GStreamer.framework/Versions/1.0/lib -lgstvideo-1.0 -lgstaudio-1.0 -lgsttag-1.0 -lgstbase-1.0 -lgstreamer-1.0 -lgobject-2.0 -lglib-2.0" \
    --without-x --without-wayland --without-sane --without-v4l2 --without-pcap \
    --without-gphoto --without-krb5 --without-netapi --without-capi --without-oss --without-pulse \
    --with-gnutls GNUTLS_CFLAGS="-I$MGT_BUILD/tls-install/include" GNUTLS_LIBS="-L$MGT_BUILD/tls-install/lib -lgnutls" \
    ac_cv_lib_soname_gnutls=libgnutls.30.dylib \
    ac_cv_func_pipe2=no ac_cv_func_dup3=no \
    --without-udev --without-usb --without-dbus --without-ffmpeg \
    --without-inotify > "$STAGE/work/wine-configure.log" 2>&1) \
    || { tail -n 30 "$STAGE/work/wine-configure.log"; exit 1; }
  grep -iE "sdl|freetype|vulkan|gnutls" "$STAGE/work/wine-configure.log" | grep -iE "won't|not found" && { echo "configure: missing SDL/FreeType/Vulkan/GnuTLS"; exit 1; }
fi
# Each Windows architecture must have passed configure's cross compiler test (its delay-load flag is set only then).
# Without it Wine falls back to its own import libraries, which stop on ARM64EC (a wrong CROSSLDFLAGS did that once).
for arch in i386 aarch64 arm64ec; do
  grep -q "^${arch}_DELAYLOADFLAG = -Wl,-delayload," "$BLD/Makefile" \
    || { echo "configure: the $arch cross compiler test failed (CROSSLDFLAGS?): FRESH=1 after the fix" >&2; exit 1; }
done

# 2b. Our own loader with Highball's memory layout (option 1, chosen 2026-11-24: our own loader is the next step).
# Highball's 0018/0033/0045 expect a loader whose __PAGEZERO covers the low 0x170000000 bytes (handed to
# Wine as reserved low memory with the cross-architecture entitlement); Highball links it with
# -pagezero_size 0x170000000 -image_base 0x170000000 -x86_64_layout_emulation (README.highball.md, 0018). Wine's
# default is a 4 KB page zero, which macOS refuses for arm64 (killed at start). -x86_64_layout_emulation must come
# first (otherwise ld caps the page zero at 4 GB) and -no_fixup_chains keeps the image base. sign.sh then wraps this
# loader in wine.app with our profile (cross-architecture-support). No -segalign 0x1000 (Wine's default): the process
# starts with 16 KB pages and macOS kills a loader with 4 KB-aligned segments (exit 137); 0023 switches to 4 KB pages later.
# Platform macOS 11.0 / SDK 11.0 as Highball links it (build-arm64.yml): linked for SDK 27.2 every program stopped at once
# with a stack overflow.
LOADER_OLD='-Wl,-segalign,0x1000,-pagezero_size,0x1000,'
LOADER_NEW='-Wl,-x86_64_layout_emulation,-platform_version,macos,11.0,11.0,-no_fixup_chains,-pagezero_size,0x170000000,-image_base,0x170000000,'
LOADER_TRY1='-Wl,-x86_64_layout_emulation,-no_fixup_chains,-segalign,0x1000,-pagezero_size,0x170000000,-image_base,0x170000000,'
LOADER_TRY2='-Wl,-x86_64_layout_emulation,-no_fixup_chains,-pagezero_size,0x170000000,-image_base,0x170000000,'
if [[ "$LOADER" != wine ]]; then
  for old in "$LOADER_OLD" "$LOADER_TRY1" "$LOADER_TRY2"; do grep -q -- "$old" "$BLD/Makefile" || continue
    sed -i '' "s/$old/$LOADER_NEW/g" "$BLD/Makefile"
    rm -f "$BLD/loader/wine"
  done
  grep -q -- "$LOADER_NEW" "$BLD/Makefile" || { echo "Loader link flags not found in the Makefile" >&2; exit 1; }
fi
# 2c. Wine's own loader (11.23) with a page zero of 0x170000000, not its 8 GB. On macOS 26 the dyld shared cache sits at
# 0x180000000, inside an 8 GB page zero, and the loader dies in dyld before any Wine code runs ("syscall to map cache
# into shared region failed"); macOS 27 moves the cache (upstream MR !12716 requires macOS 27 for this reason). One
# loader for every macOS (since 2026-12-15), as Wine 11.22 and
# CrossOverArm. What it costs: a 64-bit EXE over 768 MB without relocations at 0x140000000 does not fit, and 64-bit DLLs
# that want 0x180000000 are relocated. -x86_64_layout_emulation, -no_fixup_chains and -segalign 0x4000 stay.
if [[ "$LOADER" == wine ]]; then
  if grep -q -- "-pagezero_size,0x200000000" "$BLD/Makefile"; then
    sed -i '' 's/-pagezero_size,0x200000000/-pagezero_size,0x170000000/g' "$BLD/Makefile"
    rm -f "$BLD/loader/wine.app/Contents/MacOS/wine"
  fi
  grep -q -- "-pagezero_size,0x170000000" "$BLD/Makefile" || { echo "The loader's page zero flag is not in the Makefile" >&2; exit 1; }
fi

# 3. Build and install into the stage.
make -C "$BLD" -j"$JOBS" > "$STAGE/work/wine-make.log" 2>&1 || {
  { grep -nE "error:|Error [0-9]" "$STAGE/work/wine-make.log" | head -30; } || true; echo "--- the make log's end:"; tail -n 25 "$STAGE/work/wine-make.log"; exit 1; }
DEST="$STAGE/work/wine-dest"
# The Wine before is moved aside, not deleted (step 5 compares with it). A Wine left there by a build that stopped is
# the last finished one: it stays the one to compare with.
PREV="$MGT_BUILD/wine-before"
if [[ -d "$OUT" ]]; then rm -rf "$PREV"; mv "$OUT" "$PREV"; fi
rm -rf "$DEST"; mkdir -p "${OUT:h}"
make -C "$BLD" install DESTDIR="$DEST" > "$STAGE/work/wine-install.log" 2>&1 || { tail -n 30 "$STAGE/work/wine-install.log"; exit 1; }
mv "$DEST$PREFIX" "$OUT"; rm -rf "$DEST"

# 4. Assemble with the shared libraries and FEX, add the decoders, then sign.
export MGT_WINE="$OUT" MGT_WINE_STAGE="$STAGE" MGT_FEX="$FEX"
PATH="$ORIG_PATH" "$ROOT/runtime/wine/assemble.sh"
# Video and audio decoders for winegstreamer.
PATH="$ORIG_PATH" "$ROOT/runtime/libs/build-codecs.sh"
# FEX's Unix helper (Highball's fexunixlib_darwin.cpp): FEX's DLLs load it by name from the ntdll.so folder.
cp -f "$FEX/libarm64ecfex.so" "$FEX/libwow64fex.so" "$OUT/lib/wine/aarch64-unix/"
# Under Wine's default emulator names too (Highball's build-arm64.yml does the same): this Wine has none of our patches
# that name libarm64ecfex.dll / libwow64fex.dll, so it looks for xtajit64.dll (x86-64) and xtajit.dll (32-bit x86).
# Wine's own xtajit64.dll is a stub ("x64 emulation not implemented"), kept as xtajit64.dll.wine.
W64="$OUT/lib/wine/aarch64-windows"
[[ -f "$W64/xtajit64.dll.wine" ]] || mv "$W64/xtajit64.dll" "$W64/xtajit64.dll.wine"
cp -f "$W64/libarm64ecfex.dll" "$W64/xtajit64.dll"
cp -f "$W64/libwow64fex.dll" "$W64/xtajit.dll"
PATH="$ORIG_PATH" "$ROOT/runtime/wine/sign.sh"
# Start through the signed bundle, laid out as Highball's engine does (bin/wine -> lib/wine/aarch64-unix/wine -> the
# signed loader): the loader finds ntdll.so next to the unresolved path, and Highball's 0023 re-execs it for 4 KB pages.
UNIX="$OUT/lib/wine/aarch64-unix"
grep -q "vmsize $PAGEZERO" <<< "$(otool -l "$UNIX/wine.app/Contents/MacOS/wine" | grep -A5 __PAGEZERO)" \
  || { echo "The signed loader has no $PAGEZERO page zero" >&2; exit 1; }
# No macOS 27-only call may be left (step 2): pipe2 or dup3 as an import of any Mac module.
late="$(for so in "$UNIX"/*.so "$OUT"/bin/*(.x); do
  if nm -mu "$so" 2>/dev/null | grep -qE " _(pipe2|dup3)( |$)"; then echo "${so:t}"; fi; done)"
[[ -z "$late" ]] || { echo "These modules still import pipe2/dup3 (macOS 27 only): $late" >&2; exit 1; }
mv "$UNIX/wine" "$UNIX/wine.unsigned"
ln -s wine.app/Contents/MacOS/wine "$UNIX/wine"
rm -f "$OUT/bin/wine"; ln -s ../lib/wine/aarch64-unix/wine "$OUT/bin/wine"
# What MGT Launcher's launch.py adapts to (it has none of our patches): Highball's ntdll reads WINEDLLPATH_PREPEND, not
# WINEDLLPATH (our 1006), and there is no MSync.
print -r -- "{\"name\": \"$ENGINE_NAME\", \"dll_path\": \"WINEDLLPATH_PREPEND\", \"msync\": $MSYNC, \"fex\": \"$(cat "$FEX/VERSION.txt" 2>/dev/null)\"}" > "$UNIX/../mgt-engine.json"
# The parameter groups this Wine knows (MGT_GROUP_*; launch.py reads them from lib/wine).
"$ROOT/runtime/wine/install-groups.sh" "$OUT"
# The whole Wine once more: FEX, the decoders and the signed loader came in after assemble.sh's check.
leaks="$({ grep -rlaF -e "$ROOT/" -e "$HOME/" "$OUT" 2>/dev/null || true; } | head -10)"
[[ -z "$leaks" ]] || { echo "these files hold the build folder's or the home folder's path:" >&2; echo "$leaks" >&2; exit 1; }
# 5. Compare with the Wine before: a file whose code did not change is that Wine's file, with its signature and date.
if [[ -d "$PREV" ]]; then
  KEEP=(); [[ "${RESIGN:-0}" != 1 ]] || KEEP=(--report-only)
  REPORT="${MGT_WINE_COMPARE:-$STAGE/work/compare.txt}"
  python3 -I -B "$ROOT/runtime/wine/keep-same.py" "$PREV" "$OUT" "$REPORT" "${KEEP[@]}"
  # A setup follows the Wine: Wine updates a setup when wine.inf's date differs from the setup's stamp
  # (.update-timestamp), and the compare keeps an unchanged wine.inf with the date it had. So when this build changed,
  # added or removed any file, wine.inf gets this build's date, and every setup updates itself once at its next start.
  # Without it a setup's system32 kept the files of the day it was made (Battle.net's games read them: no game started).
  if grep -qv '^## ' "$REPORT"; then touch "$OUT/share/wine/wine.inf"; echo "wine.inf: this build's date (setups update once)"; fi
  codesign --verify --deep --strict "$UNIX/wine.app" || { echo "wine.app's signature is not valid after the compare" >&2; exit 1; }
  rm -rf "$PREV"
fi
"$OUT/bin/wine" --version
echo "Built $OUT: series $SERIES, tree $TREE, FEX from $FEX"
