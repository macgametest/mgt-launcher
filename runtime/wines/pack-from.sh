#!/bin/zsh
# Makes a program's pack from another program's finished pack, without compiling:  pack-from.sh <name> <other>
# (e.g. ubisoft rockstar). For a pack whose files are all in the other one. Each file is copied as it is, with its
# signature, and only when it must be the very file build-pack.sh would make:
#   - the other pack is whole and fits today's one Wine (its "base" and "replaces" sums);
#   - both packs make the file from the same place, and this pack's patches are the other's, byte for byte;
#   - the other's further patches change only other modules (never a shared header, library or tool).
# Output and format as build-pack.sh. Run it again after every build of the other pack.
set -euo pipefail
source "${0:A:h:h:h}/paths.sh"
NAME="${1:?which pack: a folder in runtime/wines}"; OTHER="${2:?made from which finished pack}"
for n in "$NAME" "$OTHER"; do
  [[ "$n" =~ '^[a-z0-9_-]+$' && -f "$MGT_ROOT/runtime/wines/$n/pack.json" ]] || { echo "No runtime/wines/$n/pack.json" >&2; exit 1; }
done
[[ "$NAME" != "$OTHER" ]] || { echo "A pack is not made from itself" >&2; exit 1; }
PACKS="$MGT_OUT/wine-packs"; mkdir -p "$PACKS"
TMP="$(mktemp -d "$PACKS/.${NAME}.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
python3 -I - "$MGT_ROOT/runtime/wines" "$NAME" "$OTHER" "$PACKS" "$MGT_OUT/wine" "$TMP/pack" <<'PY'
import hashlib, json, os, re, shutil, sys
wines, name, other, packs, wine, out = sys.argv[1:]

def stop(text):
    sys.exit(f"{name} cannot be made from {other}'s pack: {text}. Build it: runtime/wines/build-pack.sh {name}")

def sha(path):
    if not os.path.isfile(path):
        return None
    with open(path, "rb") as handle:
        return hashlib.sha256(handle.read()).hexdigest()

def definition(pack):
    with open(os.path.join(wines, pack, "pack.json")) as handle:
        return json.load(handle)

def patches(pack):
    folder = os.path.join(wines, pack, "patches")
    return {sha(os.path.join(folder, f)): os.path.join(folder, f) for f in sorted(os.listdir(folder)) if f.endswith(".patch")}

mine, theirs = definition(name), definition(other)
try:
    with open(os.path.join(packs, other, "manifest.json")) as handle:
        manifest = json.load(handle)
except OSError:
    stop("that pack is not built")
if manifest.get("format") != 1 or not mine["files"]:
    stop("not a format 1 pack, or no files")
for place, entry in manifest["files"].items():
    if sha(os.path.join(packs, other, "wine", place)) != entry["sha256"]:
        stop(f"its {place} is not the one in its list")
    if sha(os.path.join(wine, place)) != entry["replaces"]:
        stop(f"it was made for another one Wine ({place})")
for place, value in manifest["base"].items():
    if sha(os.path.join(wine, place)) != value:
        stop(f"it was made for another one Wine ({place})")
for place, made in mine["files"].items():
    if theirs["files"].get(place) != made or place not in manifest["files"]:
        stop(f"it does not have {place} from {made}")

own, all_of_them = patches(name), patches(other)
if None in own or not own or not set(own) <= set(all_of_them):
    stop("its patches are not all the other's")
# The module each file is built from: "dlls/ntdll/", or a top folder ("server/" for the wineserver).
modules = {"/".join(os.path.dirname(made).split("/")[:2]) + "/" for made in mine["files"].values()}
for value, path in all_of_them.items():
    if value in own:
        continue
    with open(path, encoding="utf-8", errors="replace") as handle:
        touched = set(re.findall(r"^(?:\+\+\+ b|--- a)/(\S+)", handle.read(), re.M))
    if not touched:
        stop(f"cannot tell what {os.path.basename(path)} changes")
    for file in touched:
        if not re.match(r"(dlls|programs)/[^/]+/", file) or any(file.startswith(module) for module in modules):
            stop(f"{os.path.basename(path)} changes {file}")

files = {}
for place in sorted(mine["files"]):
    source, target = os.path.join(packs, other, "wine", place), os.path.join(out, "wine", place)
    os.makedirs(os.path.dirname(target), exist_ok=True)
    shutil.copy2(source, target)
    files[place] = {"sha256": sha(target), "size": os.path.getsize(target), "replaces": sha(os.path.join(wine, place))}
    if files[place] != manifest["files"][place]:
        stop(f"the copy of {place} differs")
result = {"format": 1, "wine": mine["wine"], "label": mine["label"],
          "base": {place: sha(os.path.join(wine, place)) for place in mine["base"]}, "files": files}
if None in result["base"].values():
    stop("the one Wine lacks a file it needs")
result["id"] = hashlib.sha256(json.dumps(result, sort_keys=True).encode()).hexdigest()
with open(os.path.join(out, "manifest.json"), "w") as handle:
    json.dump(result, handle, indent=1, sort_keys=True)
    handle.write("\n")
print(f"{mine['wine']}, pack {result['id'][:12]}, from {other}'s: " + ", ".join(files))
PY
rm -rf "$PACKS/$NAME"; mv "$TMP/pack" "$PACKS/$NAME"
echo "Made $PACKS/$NAME (nothing compiled)"
