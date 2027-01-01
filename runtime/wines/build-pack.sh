#!/bin/zsh
# A program's own Wine is the one Wine with a few of its files replaced. This builds those files, as a pack, from the
# one Wine's own source and build tree plus the program's patches:  build-pack.sh <name>   (e.g. rockstar)
#   runtime/wines/<name>/patches/   the patches, in order
#   runtime/wines/<name>/pack.json  "wine" (the Wine's name, as profiles name it), "label" (added to the Wine's name),
#                                   "base" (files the one Wine must have that the new files talk to), "files" (place in
#                                   the Wine: what the build makes), optional "parts" (place in the Wine: {"from": a
#                                   finished file in out/<target>/, "same_source_as": the folder in out/<target>/ the
#                                   one Wine's copy comes from; the first word of both folders' VERSION.txt must match})
# Output: out/<target>/wine-packs/<name>/ with the files (wine/<place>) and manifest.json (format 1), which the app
# makes the Wine from (app/Sources/MGTLauncher/ProgramWine.swift). It refuses another one Wine than this one.
# Build it again after every build of the one Wine. Env: SIGN_ID, TIMESTAMP=1 (a release), as runtime/wine/sign.sh.
set -euo pipefail
source "${0:A:h:h:h}/paths.sh"
NAME="${1:?which Wine: a folder in runtime/wines}"
DEF="$MGT_ROOT/runtime/wines/$NAME"
[[ "$NAME" =~ '^[a-z0-9_-]+$' && -f "$DEF/pack.json" ]] || { echo "No runtime/wines/$NAME/pack.json" >&2; exit 1; }
WINE="$MGT_OUT/wine"; BASE="$MGT_BUILD/wine/work"
COPY="$MGT_BUILD/wines/$NAME"; W="$COPY/work"; PACK="$MGT_OUT/wine-packs/$NAME"
SIGN_ID="${SIGN_ID:-Developer ID Application}"
TS=(--timestamp=none); [[ "${TIMESTAMP:-0}" == 1 ]] && TS=(--timestamp)
PATCHES=("$DEF"/patches/*.patch)
[[ -f "$BASE/wine-src/.applied" && -f "$BASE/wine-build/Makefile" && -x "$WINE/bin/wine" ]] \
  || { echo "The one Wine is not built yet (runtime/wine/build.sh)" >&2; exit 1; }
typeset -A BUILT   # place in the Wine -> what the build makes
while IFS=$'\t' read -r place made; do BUILT[$place]="$made"; done < <(python3 -I -c '
import json, sys
for place, made in json.load(open(sys.argv[1]))["files"].items(): print(place + "\t" + made)' "$DEF/pack.json")
(( ${#BUILT} )) || { echo "pack.json names no files" >&2; exit 1; }

# A built file as the one Wine carries it (assemble.sh, sign.sh), into $2.
finish() {
  cp "$1" "$2"
  if [[ "$3" == bin/* ]]; then
    # A plain program (wineserver): stripped as assemble.sh does, signed with the one Wine's own program's entitlements.
    /usr/bin/strip -S "$2" 2>/dev/null
    codesign -d --entitlements :- "$WINE/$3" > "$TMP/entitlements.plist" 2>/dev/null
    codesign --force --options runtime "${TS[@]}" --entitlements "$TMP/entitlements.plist" -s "$SIGN_ID" "$2" 2>/dev/null \
      || { echo "Cannot sign ${2:t}" >&2; exit 1; }
    return 0
  fi
  [[ "$2" == *.so ]] || return 0
  /usr/bin/strip -S "$2" 2>/dev/null
  install_name_tool -add_rpath @loader_path/../.. "$2" 2>/dev/null || true
  codesign --force --options runtime "${TS[@]}" -s "$SIGN_ID" "$2" 2>/dev/null || { echo "Cannot sign ${2:t}" >&2; exit 1; }
}
# The same build: the same bytes without their signatures.
same_build() {
  cp "$1" "$TMP/a"; cp "$2" "$TMP/b"
  codesign --remove-signature "$TMP/a" 2>/dev/null || true; codesign --remove-signature "$TMP/b" 2>/dev/null || true
  cmp -s "$TMP/a" "$TMP/b"
}
TMP="$(mktemp -d "$MGT_BUILD/pack.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

# 1. A copy of the one Wine's source and build tree (an APFS clone, almost no space), made again when the one Wine or a
# patch changed. Its Makefile points at the copy, so the copy's files get the same texts the one Wine's have. The
# copy's unpatched files must be the ones in the one Wine: else that Wine was not made from this build tree.
WANT="$(cat "$BASE/wine-src/.applied"; for place in ${(ok)BUILT}; do shasum -a 256 < "$WINE/$place"; done
        shasum -a 256 < "$BASE/wine-build/Makefile"; for p in "${PATCHES[@]}"; do print -r -- "${p:t}"; shasum -a 256 < "$p"; done)"
if [[ ! -f "$COPY/.state" || "$(<"$COPY/.state")" != "$WANT" ]]; then
  rm -rf "$COPY"; mkdir -p "$W"
  cp -c -R -p "$BASE/wine-src" "$BASE/wine-build" "$W/"
  LC_ALL=C sed -i '' -e "s#${BASE:h}/#$COPY/#g" -e "s#${BASE:h}=#$COPY=#g" "$W/wine-build/Makefile"
  grep -q "^srcdir = $W/wine-src\$" "$W/wine-build/Makefile" || { echo "The copy's Makefile does not point at it" >&2; exit 1; }
  if grep -qF "${BASE:h}/" "$W/wine-build/Makefile"; then echo "The copy's Makefile still names the one Wine's folder" >&2; exit 1; fi
  for place made in "${(@kv)BUILT}"; do
    finish "$W/wine-build/$made" "$TMP/${place:t}" "$place"
    same_build "$TMP/${place:t}" "$WINE/$place" || { echo "$place: $WINE was not made from this build tree" >&2; exit 1; }
  done
  for p in "${PATCHES[@]}"; do
    patch -p1 -s -f -F0 -d "$W/wine-src" < "$p" || { echo "Does not apply: $p" >&2; exit 1; }
  done
  [[ -z "$(find "$W/wine-src" -name '*.rej' -print)" ]] || { echo "A patch did not apply cleanly" >&2; exit 1; }
  print -r -- "$WANT" > "$COPY/.state"
fi

# 2. Only those files. version.o is held: it is made again at every run only for the version text.
export PATH="$MGT_TOOLCHAIN/llvm-mingw/bin:/opt/homebrew/opt/bison/bin:/opt/homebrew/opt/flex/bin:/opt/homebrew/bin:$PATH"
(cd "$W/wine-build" && MACOSX_DEPLOYMENT_TARGET=15.0 make -j"$(sysctl -n hw.ncpu)" -o dlls/ntdll/unix/version.o "${(@v)BUILT}") \
  > "$COPY/make.log" 2>&1 || { tail -n 20 "$COPY/make.log"; exit 1; }
for place made in "${(@kv)BUILT}"; do
  mkdir -p "$TMP/pack/wine/${place:h}"
  finish "$W/wine-build/$made" "$TMP/pack/wine/$place" "$place"
  same_build "$TMP/pack/wine/$place" "$WINE/$place" && { echo "$place is the one Wine's own file: it is not in the patches" >&2; exit 1; }
done
# Finished parts built elsewhere (a trial FEX): copied as they are. They must come from the same source as the one Wine's
# own copy, replace a file the one Wine has, and differ from it.
while IFS=$'\t' read -r place from same; do
  [[ -n "$place" ]] || continue
  [[ -z "${BUILT[$place]:-}" ]] || { echo "$place is in both \"files\" and \"parts\"" >&2; exit 1; }
  [[ -f "$MGT_OUT/$from" ]] || { echo "$place: $MGT_OUT/$from is not built yet" >&2; exit 1; }
  [[ -f "$WINE/$place" ]] || { echo "$place: the one Wine has no such file to replace" >&2; exit 1; }
  mine="$(head -n1 "$MGT_OUT/${from%%/*}/VERSION.txt" 2>/dev/null | cut -d' ' -f1)"
  theirs="$(head -n1 "$MGT_OUT/$same/VERSION.txt" 2>/dev/null | cut -d' ' -f1)"
  [[ -n "$mine" && "$mine" == "$theirs" ]] \
    || { echo "$place: ${from%%/*} ($mine) is not built from the same source as $same ($theirs): build it again" >&2; exit 1; }
  cmp -s "$MGT_OUT/$from" "$WINE/$place" && { echo "$place: $from is the one Wine's own file" >&2; exit 1; }
  mkdir -p "$TMP/pack/wine/${place:h}"
  cp "$MGT_OUT/$from" "$TMP/pack/wine/$place"
done < <(python3 -I -c '
import json, sys
for place, part in json.load(open(sys.argv[1])).get("parts", {}).items():
    print(place + "\t" + part["from"] + "\t" + part["same_source_as"])' "$DEF/pack.json")
if grep -rlaF -e "$MGT_ROOT/" -e "$HOME/" "$TMP/pack"; then echo "these files hold the build folder's or the home folder's path" >&2; exit 1; fi

# 3. The list.
python3 -I - "$DEF/pack.json" "$TMP/pack" "$WINE" <<'PY'
import hashlib, json, os, sys
definition, pack, base = sys.argv[1:]
d = json.load(open(definition))
def sha(path):
    with open(path, "rb") as handle:
        return hashlib.sha256(handle.read()).hexdigest()
files = {}
for place in sorted(list(d["files"]) + list(d.get("parts", {}))):
    full = os.path.join(pack, "wine", place)
    files[place] = {"sha256": sha(full), "size": os.path.getsize(full), "replaces": sha(os.path.join(base, place))}
host = {path: sha(os.path.join(base, path)) for path in d["base"]}
manifest = {"format": 1, "wine": d["wine"], "label": d["label"], "base": host, "files": files}
manifest["id"] = hashlib.sha256(json.dumps(manifest, sort_keys=True).encode()).hexdigest()
with open(os.path.join(pack, "manifest.json"), "w") as handle:
    json.dump(manifest, handle, indent=1, sort_keys=True)
    handle.write("\n")
print(f"{d['wine']}, pack {manifest['id'][:12]}: " + ", ".join(files))
PY
rm -rf "$PACK"; mkdir -p "${PACK:h}"; mv "$TMP/pack" "$PACK"
echo "Built $PACK: the one Wine + ${#PATCHES} patches"
