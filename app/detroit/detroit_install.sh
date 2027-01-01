#!/bin/zsh
# Detroit: Become Human: prepares everything the game needs to go straight to its menu, without the game and without
# Wine, for its driver, MGT Detroit.
# Work that is there is found and left: run it again
# after a stop and it goes on where it was; run it when everything is done and it takes seconds.
#
#   app/detroit/detroit_install.sh <game folder> [--driver kosmickrisp] [--slice N]
#
# Next to the game:
#   ShaderCache/                 the game's own folder, as installed: its three shader files, and VkPipelineCache.bin
#                                of whichever driver played last. Never renamed, never copied per driver.
#   MGT-Graphics/<driver id>/    everything this build makes for this driver, and nothing for any other driver:
#       store.pack               the compiled shaders in one file (detroit_pack.py)
#       archives/                Apple's archive files of finished pipelines (macOS opens them by path)
#       VkPipelineCache.bin      the game-side cache file as this build made it; put into ShaderCache/ when the file
#                                there is not this driver's
#       build/                   notes to go on from: slices/, cache-parts/, build-log.txt, list-size.txt, skipped.txt.
#                                cache-parts/ is emptied once the cache file is written (it holds them all)
# Steps (the lines "step N of 6 ..." are read by MGT Launcher):
#   1 check     everything that can stop a build is looked at first: the game's files, the driver, free space, write
#               access, whether the list of pipelines fits this game. The game's three shader files are taken as they
#               are (a fresh installation brings them) or made for the build of the game the lists came from.
#   2 read      the driver's identity; the game's cache file of this driver is kept with its build when it has none
#   3 compile   every pipeline, slice by slice, each slice in its own process. Nothing here stops the build: a slice
#               that fails is tried again, then in four pieces, and a piece that still fails is skipped and counted
#               (the game makes those itself). A slice that is marked done is skipped.
#   4 cache     the slices' cache parts joined into the game-side cache file
#   5 pack      the compiled shaders into store.pack 
#   6 finish    the cache file put into ShaderCache/, the numbers
# Lines for the launcher: "step N of 6 <words>", "progress <done> <total> <skipped> <seconds left or ->",
# "note: ...", and last "ALL DONE ..." or "FAILED <the reason in plain words>".
# Needs: work/vklog/detroit_build, the two lists, and the driver. Apple's Metal compiler (Xcode) makes the result
# complete; without it the drivers compile with macOS's built-in compiler and keep less.
# MGT Launcher runs this same script from its bundle and says where things are (OfflineShaderBuild.swift):
#   DETROIT_TOOLS    folder with detroit_gamefiles.py and detroit_pack.py      DETROIT_BUILDER   the builder
#   DETROIT_LIST, DETROIT_RECIPE   the two lists                               PYTHON            the Python to use
#   DRIVER_LIB       the driver's library (KK_DYLIB also names it)
#   DETROIT_DRIVER_ID   the driver's id, which names its folder (default kosmickrisp-detroit)
#   DETROIT_STORE    the driver's folder, when it is not <game folder>/MGT-Graphics/<driver id>
# DETROIT_LIMIT=<n>: only the first n pipelines (for testing this script).
set -uo pipefail
# Apps start their children with 256 open files allowed, too few for a driver that keeps its compiled libraries open
# (2026-11-21: "Too many open files"). The builder raises it too; the tools started from here get it as well.
ulimit -n "$(sysctl -n kern.maxfilesperproc 2>/dev/null || echo 10240)" 2>/dev/null || ulimit -n 10240 2>/dev/null
ROOT="${0:A:h:h:h}"
GAME="${1:?use: detroit_install.sh <game folder> [--driver kosmickrisp] [--slice N]}"; shift
DRIVER=kosmickrisp; SLICE=6000
while (( $# )); do
  case "$1" in
    --driver) DRIVER="$2"; shift 2 ;;
    --slice) SLICE="$2"; shift 2 ;;
    *) echo "FAILED unknown option $1"; exit 1 ;;
  esac
done
[[ "$SLICE" == <1-> ]] || { echo "FAILED --slice needs a number"; exit 1; }
LIST="${DETROIT_LIST:-$ROOT/work/vklog/detroit-pipelines.bin}"
RECIPE="${DETROIT_RECIPE:-$ROOT/work/vklog/detroit-gamefiles.recipe}"
BUILD="${DETROIT_BUILDER:-$ROOT/work/vklog/detroit_build}"
TOOLS="${DETROIT_TOOLS:-$ROOT/app/detroit}"
PY="${PYTHON:-python3}"     # always with -B: -I ignores PYTHONDONTWRITEBYTECODE, and __pycache__ in the app breaks its signature
started=$(date +%s)
since() { echo $(( $(date +%s) - started )); }
fail() { echo "FAILED $*"; exit 1; }
metal_works() { /usr/bin/xcrun -sdk macosx metal --version > /dev/null 2>&1; }

case "$DRIVER" in
  kosmickrisp)
    DRIVER_ID="${DETROIT_DRIVER_ID:-kosmickrisp-detroit}"; DRIVER_NAME="MGT Detroit"; NEED_GB=7
    DRIVER_LIB="${DRIVER_LIB:-${KK_DYLIB:-$ROOT/graphics/kosmickrisp-detroit/libvulkan_kosmickrisp_detroit.dylib}}"
    ;;
  *) fail "unknown driver $DRIVER (kosmickrisp)" ;;
esac
NEED_GB=${DETROIT_NEED_GB:-$NEED_GB}      # space a full build needs; tests set a small one
STORE="${DETROIT_STORE:-$GAME/MGT-Graphics/$DRIVER_ID}"
NOTES="$STORE/build"
CACHE="$GAME/ShaderCache"
SAVED="$STORE/VkPipelineCache.bin"
# The store's folder, and "this is the offline build".
build_env=(MGT_GRAPHICS_DIR="$STORE" KK_DETROIT_STORE="$STORE" KK_DETROIT_BUILD=1 MGT_GRAPHICS_BUILD=1 KK_DETROIT_STATS=1)
read_env=(MGT_GRAPHICS_DIR="$STORE" KK_DETROIT_STORE="$STORE")

# ---------------------------------------------------------------- step 1: everything that can stop a build
echo "step 1 of 6 Checking the game's files"
[[ -d "$GAME" ]] || fail "the game's folder is not there: $GAME (is its drive connected?)"
for need in "$GAME/DetroitBecomeHuman.exe" "$GAME/BigFile_PC.idx"; do
  [[ -e "$need" ]] || fail "the game's files are not complete (${need:t} is missing). Let the store verify the installation."
done
for need in "$LIST" "$RECIPE" "$BUILD" "$DRIVER_LIB" "$TOOLS/detroit_gamefiles.py" "$TOOLS/detroit_pack.py"; do
  [[ -e "$need" ]] || fail "a part of MGT Launcher is missing: $need"
done
mkdir -p "${STORE:h}" 2>/dev/null
mkdir -p "$STORE" "$NOTES" 2>/dev/null
{ : > "$STORE/.write-test" && rm -f "$STORE/.write-test"; } 2>/dev/null || fail "nothing can be written next to the game ($STORE). Check the drive and the folder's permissions."
mkdir -p "$NOTES/slices" "$NOTES/cache-parts"
rm -f "$STORE/store.pack.writing" "$SAVED.writing"

said=$("$PY" -I -B "$TOOLS/detroit_gamefiles.py" provide "$GAME" "$RECIPE" "$CACHE" 2>&1); code=$?
# Its notes (for example "another build of the game") are for the log: the window shows only what the user can act on.
echo "$said" >> "$NOTES/build-log.txt"
echo "$said" | grep -E "^DONE" | sed 's/^/   /'
if (( code != 0 )); then
  why=$(echo "$said" | grep "^FAILED" | tail -n 1)
  echo "${why:-FAILED the game's own shader files could not be read: $(echo "$said" | tail -n 1)}"; exit 1
fi

# ---------------------------------------------------------------- step 2: the driver, and what is there
echo "step 2 of 6 Reading what is there"
# This driver's identity (its version number, as the game writes it into its cache file's header).
"$BUILD" "$GAME" "$LIST" --driver "$DRIVER_LIB" --probe > "$NOTES/probe.txt" 2>&1 \
  || fail "the graphics driver $DRIVER_NAME does not start on this Mac: $(grep '^FAILED' "$NOTES/probe.txt" | tail -n 1 | cut -c8-200)"
# The game's cache file belongs to the driver whose version is in its header (bytes 8-11). A file that is this
# driver's while this build has none (its own was deleted) is kept as this build's.
version_in_file() { [[ -s "$1" ]] && printf '0x%x' "$(( 16#$(od -An -tx4 -j8 -N4 "$1" 2>/dev/null | tr -d ' ') ))"; }
version_of_build() { sed -n 's/^driver: .*, version \(0x[0-9a-f]*\), .*/\1/p' "$1/build/probe.txt" 2>/dev/null | head -n 1; }
MINE=$(version_of_build "$STORE")
if [[ -n "$MINE" && "$(version_in_file "$CACHE/VkPipelineCache.bin")" == "$MINE" && ! -s "$SAVED" ]]; then
  /bin/cp -c "$CACHE/VkPipelineCache.bin" "$SAVED.writing" 2>/dev/null || /bin/cp "$CACHE/VkPipelineCache.bin" "$SAVED.writing"
  mv -f "$SAVED.writing" "$SAVED" && echo "   the game's cache file of this driver is kept with its build"
fi

total=$("$BUILD" "$GAME" "$LIST" --list-size 2>/dev/null) || fail "the list of pipelines does not fit this version of MGT Launcher"
total=${DETROIT_LIMIT:-$total}
# A list that grew (new recordings merged in) puts its new graphics pipelines before the compute ones, which moves
# those up: the slices at the end are gone through again (what is compiled already is only loaded, about a minute).
if [[ -z "${DETROIT_LIMIT:-}" && -n "$(ls "$NOTES/slices" 2>/dev/null)" && "$(cat "$NOTES/list-size.txt" 2>/dev/null)" != "$total" ]]; then
  for mark in $(ls "$NOTES/slices" | sort -n | tail -n 2); do rm -f "$NOTES/slices/$mark"; done
  echo "   the list of pipelines changed since this build: its last part is gone through again"
fi
# A finished build keeps no cache parts: its game-side cache file holds them all. Without that file, a slice marked
# done that has no part is not in any file any more, so it is built again (what is compiled is only loaded).
if [[ ! -s "$SAVED" ]]; then
  for mark in "$NOTES"/slices/*.done(N); do
    at="${${mark:t}%%-*}"
    [[ -n "$(print -l "$NOTES"/cache-parts/"$at"-*.part(N[1]))" ]] || rm -f -- "$mark"
  done
fi
todo=0
for (( first = 0; first < total; first += SLICE )); do
  count=$(( first + SLICE > total ? total - first : SLICE ))
  [[ -f "$NOTES/slices/$first-$SLICE.done" ]] || todo=$(( todo + count ))
done
left_out=0
# Does the list fit this game? Asked before the long step, and once when the build has no such number yet.
if (( todo > 0 )) || [[ ! -f "$NOTES/left-out.txt" ]]; then
  said=$("$BUILD" "$GAME" "$LIST" --shaders-only 2>&1); code=$?
  found=$(echo "$said" | sed -n 's/^shaders: \([0-9]*\) of \([0-9]*\) .*/\1/p'); listed=$(echo "$said" | sed -n 's/^shaders: \([0-9]*\) of \([0-9]*\) .*/\2/p')
  if (( todo > 0 )); then
    (( code == 0 )) || fail "the game's data files cannot be read: $(echo "$said" | grep '^FAILED' | tail -n 1 | cut -c8-200)"
    [[ "$found" == <-> && "$listed" == <1-> ]] || fail "the builder did not say what it found in the game's files"
    (( found * 100 >= listed * 90 )) || fail "the game's files hold only $found of the $listed shaders the build knows: this is another game, or a version of it the build does not know"
  fi
  left_out=$(echo "$said" | sed -n 's/^note: \([0-9]*\) pipelines are left out.*/\1/p'); left_out=${left_out:-0}
  (( code == 0 )) && echo "$left_out" > "$NOTES/left-out.txt"
  echo "   the game's files hold ${found:-?} of the ${listed:-?} shaders the build knows; $left_out pipelines are left to the game"
fi
if (( todo > 0 )); then
  free_kb=$(df -k "$STORE" 2>/dev/null | awk 'NR == 2 { print $4 }'); have_kb=$(du -sk "$STORE" 2>/dev/null | cut -f1)
  need_kb=$(( (NEED_GB * 1048576 - ${have_kb:-0}) * todo / total ))
  if [[ "$free_kb" == <-> ]] && (( need_kb > 0 && free_kb < need_kb )); then
    fail "not enough free space on the game's drive: $(( free_kb / 1048576 )) GB free, about $(( need_kb / 1048576 + 1 )) GB needed. Free some space, then continue."
  fi
  metal_works || echo "note: Apple's Metal compiler is not on this Mac; the build works but keeps less"
fi
[[ -f "$NOTES/left-out.txt" ]] && left_out=$(cat "$NOTES/left-out.txt")
/usr/bin/caffeinate -i -w $$ > /dev/null 2>&1 &!

# ---------------------------------------------------------------- step 3: every pipeline
echo "step 3 of 6 Compiling shaders"
done_before=$(( total - todo )); ran=0; skipped=0; built=0; run_started=$(date +%s)
for mark in "$NOTES"/slices/*.done(N); do s=$(sed -n 2p "$mark"); [[ "$s" == <-> ]] && skipped=$(( skipped + s )); done
# Share of a build's time spent by the time a share of its pipelines is done, in thousandths: measured on both drivers
# (2026-11-21, M5 Pro): the first 46 % of the list (nearly every shader new) take 80 % of the time, the rest 20 %.
time_share() { local p=$(( $1 * 1000 / total )); (( p <= 460 )) && echo $(( p * 800 / 460 )) || echo $(( 800 + (p - 460) * 200 / 540 )); }
share_before=$(time_share $(( total - todo )))
say_progress() {      # $1: pipelines done in all, $2: pipelines done in this run
  local left=- spent=$(( $(date +%s) - run_started )) now=$(time_share $1)
  (( $2 > 300 && spent > 20 && now > share_before )) && left=$(( spent * (1000 - now) / (now - share_before) ))
  echo "progress $1 $total $(( skipped + left_out )) $left"
}
# One piece in its own process; the builder's own lines go to the log, its progress lines become ours.
piece() {             # $1 first, $2 count, $3 cache part to write; sets "refused"; fails when the builder failed
  local base=$(( done_before + ran )) here=$ran
  env $build_env "$BUILD" "$GAME" "$LIST" --driver "$DRIVER_LIB" --first $1 --count $2 --game-cache "$3" 2>&1 \
    | tee -a "$NOTES/build-log.txt" \
    | while read -r word a rest; do
        [[ "$word" == progress && "$a" == <-> ]] && say_progress $(( base + a )) $(( here + a ))
      done
  if (( pipestatus[1] == 0 )); then
    refused=$(tail -n 4 "$NOTES/build-log.txt" | sed -n 's/^DONE .*, \([0-9]*\) refused by the driver.*/\1/p' | tail -n 1)
    return 0
  fi
  rm -f "$3"; refused=0; return 1
}
for (( first = 0; first < total; first += SLICE )); do
  mark="$NOTES/slices/$first-$SLICE.done"
  count=$(( first + SLICE > total ? total - first : SLICE ))
  [[ -f "$mark" ]] && continue
  rm -f "$NOTES/cache-parts/$first-"*.part(N)
  lost=0; refused=0
  if piece $first $count "$NOTES/cache-parts/$first-$count.part"; then
    lost=${refused:-0}
  elif piece $first $count "$NOTES/cache-parts/$first-$count.part"; then
    lost=${refused:-0}; echo "   note: a part had to be done twice (from pipeline $first)"
  else
    # Four pieces, each on its own: what cannot be built is left to the game.
    quarter=$(( (count + 3) / 4 ))
    for (( at = first; at < first + count; at += quarter )); do
      n=$(( at + quarter > first + count ? first + count - at : quarter ))
      if piece $at $n "$NOTES/cache-parts/$first-$at-$n.part"; then lost=$(( lost + ${refused:-0} )); else
        lost=$(( lost + n )); echo "$at $n" >> "$NOTES/skipped.txt"
        echo "   note: $n pipelines from $at could not be built; the game makes them itself"
      fi
    done
  fi
  printf '%s\n%s\n' "$count" "$lost" > "$mark"
  ran=$(( ran + count )); skipped=$(( skipped + lost )); built=$(( built + 1 ))
  say_progress $(( done_before + ran )) $ran
done
[[ -n "${DETROIT_LIMIT:-}" ]] || echo "$total" > "$NOTES/list-size.txt"
echo "progress $total $total $(( skipped + left_out )) 0"

# ---------------------------------------------------------------- step 4: the game-side cache file
echo "step 4 of 6 Writing the game's cache"
if [[ $built -eq 0 && -s "$SAVED" ]]; then
  echo "   there already"
else
  # The file of the last finished build holds every slice that has no part any more: merged in as the base.
  [[ -s "$SAVED" ]] && ln -f "$SAVED" "$NOTES/cache-parts/base.part" 2>/dev/null
  for try in 1 2; do
    rm -f "$SAVED.writing"
    env $read_env "$BUILD" "$GAME" "$LIST" --driver "$DRIVER_LIB" --merge-game-caches "$SAVED.writing" "$NOTES/cache-parts" >> "$NOTES/build-log.txt" 2>&1
    [[ -s "$SAVED.writing" ]] && { mv -f "$SAVED.writing" "$SAVED"; break; }
  done
  grep -a "^note: .* left out of the cache file" "$NOTES/build-log.txt" | tail -n 3 | sed 's/^note: /   /'
fi
# The parts are only needed to write that file: once it is written, none is kept (no left-over files).
[[ -s "$SAVED" ]] && rm -f -- "$NOTES/cache-parts/"*.part(N)
# Without this file the game makes its own long preparation at its start, so a build never ends without it
# (finding 8). What is built stays; Continue does only this step again.
if [[ ! -s "$SAVED" ]]; then
  why=$(grep -a "^FAILED" "$NOTES/build-log.txt" | tail -n 1 | cut -c8-200)
  fail "the game's cache file could not be written (${why:-no reason given}). Everything else is built; Continue tries this last part again."
fi

# ---------------------------------------------------------------- step 5: one pack file
echo "step 5 of 6 Packing"
for try in 1 2; do
  said=$("$PY" -I -B "$TOOLS/detroit_pack.py" topup "$STORE" 2>&1); code=$?
  (( code == 0 )) && break
done
echo "$said" | grep -E "^DONE|^compiled|^note" | sed 's/^/   /' | cut -c1-200
if [[ ! -s "$STORE/store.pack" ]]; then
  why=$(echo "$said" | grep "^FAILED" | tail -n 1 | cut -c8-240)
  fail "the compiled shaders could not be packed (${why:-no reason given}). What is built is kept; free some space or check the drive, then continue."
fi

# ---------------------------------------------------------------- step 6: in place, and the numbers
echo "step 6 of 6 Finishing"
# The game's folder gets this driver's cache file when the one there is missing or another driver's (the first 316
# bytes: the game's header with the driver's version and device id, and the driver's own cache id).
head_of() { head -c 316 "$1" 2>/dev/null | /usr/bin/shasum; }
# The same 316 bytes but older than this build's file: an earlier build's of this driver, replaced (2026-11-21).
if [[ -s "$SAVED" ]] && { [[ "$(head_of "$SAVED")" != "$(head_of "$CACHE/VkPipelineCache.bin")" ]] || [[ "$CACHE/VkPipelineCache.bin" -ot "$SAVED" ]]; }; then
  for name in VkPipelineCache.bin VkPipelineCache.bak; do
    /bin/cp -c "$SAVED" "$CACHE/$name.writing" 2>/dev/null || /bin/cp "$SAVED" "$CACHE/$name.writing"
    mv -f "$CACHE/$name.writing" "$CACHE/$name"
  done
  rm -f "$CACHE/CorruptedCache"
  echo "   the game's cache file is in place"
fi
prepared=$(( total - skipped - left_out ))
echo "ALL DONE prepared $prepared of $total for $DRIVER_NAME in $(since) s; $(( skipped + left_out )) left to the game; $(du -sh "$STORE" | cut -f1 | tr -d ' ') in ${STORE:t}"
