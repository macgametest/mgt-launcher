#!/bin/zsh
# Puts the parameter groups (runtime/wine/groups/mgt-groups.json) into a finished Wine: install-groups.sh [<Wine folder>]
# (default: out/<target>/wine). Only this data file; nothing is compiled or signed, so a new group needs no Wine build.
# build.sh uses it too. A pack does not depend on the file. The next app build takes it along.
# A target whose Wine needs other content for a group has groups/<target>.json: each group there takes the place of the
# one of the same name (a group's content follows its Wine's version).
set -euo pipefail
source "${0:A:h:h:h}/paths.sh"
FILE="$MGT_ROOT/runtime/wine/groups/mgt-groups.json"; WINE="${1:-$MGT_OUT/wine}"
[[ -d "$WINE/lib/wine/aarch64-unix" ]] || { echo "No finished Wine in $WINE" >&2; exit 1; }
OWN="$MGT_ROOT/runtime/wine/groups/$MGT_TARGET.json"
python3 -I - "$FILE" "$OWN" "$WINE/lib/wine/mgt-groups.json" <<'PY'
import json, os, sys
source, own, target = sys.argv[1:]
data = json.load(open(source, encoding="utf-8"))
groups = data["groups"]
if os.path.isfile(own):
    for name, group in json.load(open(own, encoding="utf-8"))["groups"].items():
        if name not in groups:
            sys.exit(f"{own}: {name} is not a group of {source}")
        groups[name] = group
for name, group in groups.items():
    variables = group.get("variables")
    if not group.get("title") or not isinstance(variables, dict) or not all(isinstance(v, str) for v in variables.values()) \
            or any(key.startswith("MGT_GROUP_") for key in variables):
        sys.exit(f"{name}: needs a title and variables with text values, and no group inside it")
text = json.dumps(data, indent=2, ensure_ascii=False) + "\n" if os.path.isfile(own) else open(source, encoding="utf-8").read()
with open(target + ".new", "w", encoding="utf-8") as out:
    out.write(text)
os.replace(target + ".new", target)
PY
