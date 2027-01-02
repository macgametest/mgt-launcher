#!/usr/bin/env python3
"""The game profiles (app/resources/Profiles): checked, compared and packed into one file the app can read (ProfileStore.swift).
  python3 -I -B app/scripts/profiles.py check                      every profile, against the format and each other
  python3 -I -B app/scripts/profiles.py number                     the pack number: the commits that changed a profile
  python3 -I -B app/scripts/profiles.py pack <file> [--number N]   every profile that may come from outside the app, as one file
  python3 -I -B app/scripts/profiles.py diff <pack>                what differs between a pack and the profiles, game by game
  python3 -I -B app/scripts/profiles.py take <folder>              takes a debug app's own profiles (Library/Profiles/Local) into the project
A pack is not signed yet: only debug builds read it."""
import argparse, json, re, subprocess, sys
from pathlib import Path

APP = Path(__file__).resolve().parents[1]
FOLDER = APP / "resources/Profiles"
RULES = json.loads((APP / "resources/ProfileRules.json").read_text())
FORMAT = 1
# GameAnalyzer.isCommonName: names many games use. They never say by themselves which game it is.
COMMON = {"game", "launcher", "start", "main", "play", "run", "app", "client", "setup", "bootstrap", "shipping", "game64", "game32",
          "gamelauncher", "default", "engine", "player", "starter"}
NEEDED = ("id", "name", "order", "stores", "exeNames", "defaultDriver", "displayMode", "launchArguments", "extras", "saveHints",
          "status", "note", "checkedByDefault")
DRIVERS = set(re.findall(r'case \w+ = "([^"]+)"', re.search(r"enum DefaultDriverRule.*?\n    var ", (APP / "Sources/MGTLauncher/Game.swift")
                                                            .read_text(), re.S)[0])) | {"kiln", "mtld3d", "mullion", "d3dmetal"}


def read(folder=FOLDER):
    return {p.stem: json.loads(p.read_text()) for p in sorted(folder.glob("*.json"))}


def outside(profile):
    """Why a profile may not come from outside the app; None when it may. The same rule as ProfileRules.problem in the app."""
    if extra := sorted(set(profile) - set(RULES["fields"])): return "needs parts of the app: " + ", ".join(extra)
    for part in [profile] + profile.get("options", []):
        for variable in part.get("environment") or []:
            name, value = variable["name"], variable["value"]
            if name not in RULES["variables"]: return f"sets {name}, which is not on the list"
            if "{" in value: return f"{name} names a place of this Mac"
            if name == "WINEDLLOVERRIDES" and any("=" not in p or p.partition("=")[2].strip() not in ("", "b", "d") for p in value.split(";") if p.strip()):
                return "WINEDLLOVERRIDES may only switch a DLL off or to Wine's own"
    return None


def problems(profiles):
    out, owner = [], {}
    def names(p): return {e.lower() for e in p["exeNames"]} | {x["name"].lower() for x in p.get("programs") or []}
    for key, p in profiles.items():
        say = lambda text: out.append(f"{key}: {text}")
        if missing := [k for k in NEEDED if k not in p]: say(f"has no {', '.join(missing)}"); continue
        if p["id"] != key: say(f"its id is {p['id']}")
        for option in [p] + (p.get("options") or []):
            driver = option.get("driver", option.get("defaultDriver"))
            if driver not in DRIVERS: say(f"unknown graphics {driver}")
        main = (p.get("mainProgram") or "").split("/")[-1].lower()
        if not main: say("has no mainProgram")
        elif main != p["exeNames"][0].lower(): say("mainProgram is not the first of exeNames")
        if "\\" in p.get("mainProgram", "") or p.get("mainProgram", "").startswith("/"): say("mainProgram is a path in the game's folder, with /")
        for name in p.get("clearPrograms") or []:
            if name.lower() not in names(p): say(f"clearPrograms names {name}, which is not one of its programs")
            if re.sub(r"\.exe$", "", name.lower()) in COMMON: say(f"{name} is a name many games use")
            others = [k for k, q in profiles.items() if k != key and name.lower() in names(q)]
            if others: say(f"{name} is also a program of {', '.join(others)}: not clear")
        for ref in p["stores"]:
            other = owner.setdefault((ref["store"], ref["id"]), key)
            if other != key: say(f"has the {ref['store']} id of {other}")
        ids = [o.get("id") for o in p.get("options") or []]
        if len(set(ids)) != len(ids) or None in ids: say("each option needs an id of its own")
        if len(ids) > 3: say("more than three options")
        if ids and p["options"][0]["driver"] != p["defaultDriver"]: say("defaultDriver is not its first option's")
        for field in ("minBuild", "betterWith"):
            if not isinstance(p.get(field, 1), int): say(f"{field} is not a build number")
    return out


def number():
    return int(subprocess.run(["git", "-C", str(FOLDER), "rev-list", "--count", "HEAD", "--", "."], capture_output=True, text=True, check=True).stdout)


def compact(value): return json.dumps(value, ensure_ascii=False, sort_keys=True)


def main():
    parser = argparse.ArgumentParser(); sub = parser.add_subparsers(dest="do", required=True)
    sub.add_parser("check"); sub.add_parser("number")
    p = sub.add_parser("pack"); p.add_argument("file", type=Path); p.add_argument("--number", type=int)
    p = sub.add_parser("diff"); p.add_argument("file", type=Path)
    p = sub.add_parser("take"); p.add_argument("folder", type=Path)
    args = parser.parse_args()
    if args.do == "number": print(number()); return 0
    profiles = read()
    if args.do in ("check", "pack"):
        if found := problems(profiles): print("\n".join(found), file=sys.stderr); return 1
    inside = {k: why for k, p in profiles.items() if (why := outside(p))}
    if args.do == "check":
        print(f"{len(profiles)} profiles right; {len(profiles) - len(inside)} may come from outside the app")
        for key, why in inside.items(): print(f"  only with the app: {key} ({why})")
    elif args.do == "pack":
        pack = {"format": FORMAT, "number": args.number or number(), "profiles": [p for k, p in profiles.items() if k not in inside]}
        args.file.write_text(json.dumps(pack, ensure_ascii=False, sort_keys=True, separators=(",", ":")) + "\n")
        print(f"{args.file}: number {pack['number']}, {len(pack['profiles'])} profiles, {args.file.stat().st_size // 1024} KB")
    elif args.do == "diff":
        old = {p["id"]: p for p in json.loads(args.file.read_text())["profiles"]}
        for key in sorted(set(old) | (set(profiles) - set(inside))):
            a, b = old.get(key), profiles.get(key)
            if a == b: continue
            print(key, "is new" if a is None else "is gone" if b is None else "")
            for field in sorted(set(a or {}) | set(b or {})) if a and b else []:
                if a.get(field) != b.get(field): print(f"   {field}: {compact(a.get(field))} -> {compact(b.get(field))}")
    elif args.do == "take":
        new = read(args.folder)
        if found := [x for x in problems({**profiles, **new}) if x.split(":")[0] in new]: print("\n".join(found), file=sys.stderr); return 1
        for key, profile in new.items():
            (FOLDER / f"{key}.json").write_text(json.dumps(profile, indent=2, ensure_ascii=False) + "\n"); print("taken:", key)
    return 0


sys.exit(main())
