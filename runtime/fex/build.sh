#!/bin/zsh
# Builds the one Wine's FEX from its series: runtime/fex/series/<target>.version (a FEX tag, or a commit and a label),
# <target>.submodules (lines "path owner/repo commit"), <target> (patch files in order, relative to runtime/fex) and
# <target>.helper (the source of the Mac build of FEX's Unix helper: hardware TSO through thread_set_x86_64_compat,
# MAP_JIT, AliasWrite, ZeroPages). Output in out/<target>/fex: libarm64ecfex.dll, libwow64fex.dll, libarm64ecfex.so,
# libwow64fex.so. The source is sources/<FEX label> (FEX with its submodules, unpatched: runtime/fetch.sh puts it there);
# it must be the tree of <target>.base-tree.
#   FRESH=1  starts this build tree over (not needed after a patch changed: the source is made again by itself)
#   MGT_FEX_PRINT_ID=1  prints the source id (SOURCE_ID below) and stops: nothing is built or changed
# A variant beside it: MGT_FEX_NAME=<name> MGT_FEX_EXTRA_PATCHES="<folder> ..." (folders in runtime/fex/, e.g.
# ksa/patches: ksa/build.sh), built in build/<target>/<name>. MGT_FEX_ONLY=arm64ec builds the x64 module only.
set -euo pipefail

source "${0:A:h:h:h}/paths.sh"
ROOT="$MGT_ROOT"
NAME="${MGT_FEX_NAME:-fex}"
EXTRA="${MGT_FEX_EXTRA_PATCHES:-}"
[[ -z "$EXTRA" || "$NAME" != fex ]] || { echo "MGT_FEX_EXTRA_PATCHES needs its own MGT_FEX_NAME (fex stays the one Wine's)" >&2; exit 1; }
W="$MGT_BUILD/$NAME"
SRC="$W/src"
OUT="$MGT_OUT/$NAME"
FS="$ROOT/runtime/fex/series/$MGT_TARGET"
for f in "$FS" "$FS.version" "$FS.submodules" "$FS.helper"; do
  [[ -f "$f" ]] || { echo "Missing: ${f#$ROOT/} (each target's FEX is its series)" >&2; exit 1; }
done
mgt_fex_version
[[ -d "$FEX_SRC" && -f "$FS.base-tree" ]] || { echo "No ${FEX_SRC#$ROOT/} (runtime/fetch.sh) or $MGT_TARGET.base-tree" >&2; exit 1; }
[[ "${FRESH:-0}" == 1 ]] && rm -rf "$W"
export PATH="$MGT_TOOLCHAIN/llvm-mingw/bin:/opt/homebrew/bin:$PATH"
unset SDKROOT MACOSX_DEPLOYMENT_TARGET CFLAGS CXXFLAGS LDFLAGS

# The submodules the Windows build needs, the patches in order and the helper's source: the target's series.
SUBMODULES=("${(@f)$(grep -vE '^[[:space:]]*(#|$)' "$FS.submodules")}")
PATCHES=(); for p in "${(@f)$(grep -vE '^[[:space:]]*(#|$)' "$FS")}"; do PATCHES+=("$ROOT/runtime/fex/$p"); done
HELPER="$ROOT/runtime/fex/$(tr -d '[:space:]' < "$FS.helper")"
for p in "${PATCHES[@]}" "$HELPER"; do [[ -f "$p" ]] || { echo "Missing: $p" >&2; exit 1; }; done
for folder in ${=EXTRA}; do PATCHES+=("$ROOT"/runtime/fex/$folder/*.patch); done
# FEX's id, which its code cache compares to tell whether saved translations are this FEX's (CodeCache.cpp). FEX takes
# the git commit of the repository around its source: here the whole project's, which changes with every commit and
# does not change with an uncommitted patch. So it is the SHA-1 of what this FEX is made of: the download, the
# submodules, every patch in order and the compiler. MGT_FEX_ID=<40 hex digits> sets another, for comparisons only.
SOURCE_ID="$({ grep -E " (${FEX_TGZ//./\\.}|llvm-mingw-[0-9]+\\.tar\\.xz)\$" "$MGT_SUMS"; print -rl -- "${SUBMODULES[@]}"
  for p in "${PATCHES[@]}"; do print -r -- "${p#$ROOT/}"; cat "$p"; done; } | shasum -a 1 | cut -d' ' -f1)"
[[ "${MGT_FEX_PRINT_ID:-}" != 1 ]] || { print -r -- "$SOURCE_ID"; exit 0; }   # the id only, nothing built
FEX_ID="${MGT_FEX_ID:-$SOURCE_ID}"
[[ "$FEX_ID" =~ '^[0-9a-f]{40}$' ]] || { echo "Not a FEX id: $FEX_ID" >&2; exit 1; }
# The source is made again whenever any of that changed, so the id and the source always belong together.
if [[ "$(cat "$SRC/.prepared" 2>/dev/null)" != "$SOURCE_ID" ]]; then
  # the kept source must be what the id says: the download and the submodules, unchanged
  BASE="$(tr -d '[:space:]' < "$FS.base-tree")"; HAVE="$(mgt_tree "$FEX_SRC")"
  [[ "$HAVE" == "$BASE" ]] || { echo "${FEX_SRC#$ROOT/} is tree $HAVE, not $BASE ($MGT_TARGET.base-tree): changed? Compare with its .state" >&2; exit 1; }
  rm -rf "$SRC"; mkdir -p "$W"
  cp -R "$FEX_SRC" "$SRC"
  for p in "${PATCHES[@]}"; do
    (cd "$SRC" && patch -p1 --quiet --forward < "$p") || { echo "Does not apply: $p" >&2; exit 1; }
  done
  print -r -- "$SOURCE_ID" > "$SRC/.prepared"
fi

mkdir -p "$OUT"
# Highball's options: Release, no LTO, no assertions, generic tuning.
TARGETS=(arm64ec:arm64ecfex aarch64:wow64fex)
[[ "${MGT_FEX_ONLY:-}" == arm64ec ]] && TARGETS=(arm64ec:arm64ecfex)
for t in "${TARGETS[@]}"; do
  triple=${t%%:*}; target=${t##*:}; bld="$W/build-$triple"
  # configured again when the id has changed, so a build never keeps an old one
  [[ -f "$bld/build.ninja" && "$(cat "$bld/.mgt-fex-id" 2>/dev/null)" == "$FEX_ID" ]] || cmake -G Ninja -S "$SRC" -B "$bld" \
      -DCMAKE_TOOLCHAIN_FILE="$SRC/Data/CMake/toolchain_mingw.cmake" -DMINGW_TRIPLE="$triple-w64-mingw32" \
      -DCMAKE_BUILD_TYPE=Release -DENABLE_LTO=False -DBUILD_TESTING=OFF -DENABLE_ASSERTIONS=OFF \
      -DBUILD_FEXCONFIG=OFF -DTUNE_CPU=generic -DTUNE_ARCH=generic -DOVERRIDE_VERSION="$FEX_LABEL" -DOVERRIDE_HASH="$FEX_ID" \
      > "$W/configure-$triple.log" 2>&1 || { tail -30 "$W/configure-$triple.log" >&2; exit 1; }
  print -r -- "$FEX_ID" > "$bld/.mgt-fex-id"
  ninja -C "$bld" "$target" > "$W/build-$triple.log" 2>&1 \
    || { grep -nE "error|FAILED" "$W/build-$triple.log" | head -30 >&2; exit 1; }
  dll=$(find "$bld" -name "lib$target*.dll" | head -1)
  [[ -n "$dll" ]] || { echo "lib$target.dll not found" >&2; exit 1; }
  cp -f "$dll" "$OUT/"
done
# A preserve_all function must not store into its own register save area (a compiler fault once cleared the upper
# half of a guest register after every FPREM; patch mgt/0022).
python3 -I "$ROOT/runtime/fex/check-preserve-all.py" llvm-objdump "$OUT"/*.dll \
  || { echo "a preserve_all function writes into its own save area: see runtime/fex/check-preserve-all.py" >&2; exit 1; }
# FEX's DLLs load their Unix helper by name from the ntdll.so directory (Highball builds one file under both names).
for n in libarm64ecfex libwow64fex; do
  # The path mapping and strip -S keep the build folder's path out of it; the code is the same.
  /usr/bin/clang++ -std=c++17 -O2 -shared -fPIC -arch arm64 -mmacosx-version-min=26.0 "-ffile-prefix-map=$ROOT=." \
    -Wl,-install_name,@rpath/$n.so -o "$OUT/$n.so" "$HELPER"
  strip -S "$OUT/$n.so" 2>/dev/null
done
EXTRA_TEXT=""
for folder in ${=EXTRA}; do EXTRA_TEXT+=" + $(ls "$ROOT"/runtime/fex/$folder/*.patch | wc -l | tr -d ' ') of $folder"; done
echo "$FEX_LABEL + ${#PATCHES} patches of runtime/fex/series/$MGT_TARGET$EXTRA_TEXT + Darwin helper" > "$OUT/VERSION.txt"
print -r -- "$FEX_ID" > "$OUT/ID.txt"
shasum -a 256 "$OUT"/*.dll "$OUT"/*.so | sed "s|$OUT/||"
# Nothing that goes into the app may hold the place it was built in.
if grep -laF "$ROOT/" "$OUT"/*.dll "$OUT"/*.so; then echo "these files hold the build folder's path" >&2; exit 1; fi
