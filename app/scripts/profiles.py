#!/usr/bin/env python3
"""The game profiles (app/resources/Profiles): checked, compared and packed into one file the app can read (ProfileStore.swift).
  python3 -I -B app/scripts/profiles.py check                      every profile, against the format and each other
  python3 -I -B app/scripts/profiles.py number                     the pack number: the commits that changed a profile
  python3 -I -B app/scripts/profiles.py pack <file> [--number N]   every profile that may come from outside the app, as one file
  python3 -I -B app/scripts/profiles.py diff <pack>                what differs between a pack and the profiles, game by game
  python3 -I -B app/scripts/profiles.py stores [<id> ...]          GOG's and Xbox's numbers for the same title, to be taken over by hand
  python3 -I -B app/scripts/profiles.py take <folder>              takes a debug app's own profiles (Library/Profiles/Local) into the project
  python3 -I -B app/scripts/profiles.py publish <website folder> --keys <folder> [--upload test|public]
      the signed pack (profile_sign.swift) and the website's games list, from the same committed profiles. Shows what is new, changed
      and gone against the pack there (games_list.py --dates and a commit come first); nothing leaves this Mac without --upload, and that asks first.
The app uses a pack only when it is signed with one of its keys (ProfilePack.swift)."""
import argparse, concurrent.futures, datetime, json, os, re, subprocess, sys, tempfile, urllib.parse, urllib.request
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
    if any(is_path(r.get("exe") or "") for r in profile.get("renderers") or []): return "starts a program outside the game's folder"
    for part in [profile] + profile.get("options", []):
        for variable in part.get("environment") or []:
            if why := outside_value(variable["name"], variable["value"]): return why
    return None


def is_path(value): return bool(re.search(r"[/\\{}$~\x00-\x1f]", value))


def outside_value(name, value):
    if name.startswith("MGT_GROUP_"):
        for change in (c.strip() for c in value.split(";")[1:]):
            if not change or change.startswith("-"): continue
            inner, equal, text = change[1:].partition("=")
            if not change.startswith("+") or not equal: return f"has a line in {name} that is not clear"
            if inner.strip().startswith("MGT_GROUP_"): return "names a group in a group"
            if why := outside_value(inner.strip(), text): return why
        return None
    if name not in RULES["variables"]: return f"sets {name}, which is not on the list"
    if is_path(value): return f"{name} names a place of this Mac"
    if name == "WINEDLLOVERRIDES" and any("=" not in p or p.partition("=")[2].strip() not in ("", "b", "d") for p in value.split(";") if p):
        return "WINEDLLOVERRIDES may only switch a DLL off or to Wine's own"
    known = RULES["options"].get(name)
    if known is not None and (extra := [k for p in value.split(";") if p.strip() and (k := p.partition("=")[0].strip()) not in known]): return f"sets {extra[0]} in {name}"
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
        for field in ("added", "updated"):   # a day, or a day and a time: sorted as text
            if not re.fullmatch(r"\d{4}-\d\d-\d\d( \d\d:\d\d)?", p.get(field, "2027-01-01")): say(f"{field} is not a day")
        for line in p.get("testedResults") or []:
            if line.get("store", "gog") not in ("gog", "epic", "amazon", "xbox"): say(f"a result names an unknown store, {line['store']}")
    return out


def plain(title):
    """A title as it is compared: without marks, punctuation and case."""
    return " ".join(re.sub(r"[^a-z0-9 ]+", " ", re.sub(r"[™®©’']", "", title.lower())).split())


def catalogue(profiles, only):
    """The stores' public catalogues, asked for each profile that has no number of theirs: same title only. Nothing is written."""
    def ask(url):
        request = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
        with urllib.request.urlopen(request, timeout=20) as answer: return json.load(answer)
    def gog(title):
        found = ask("https://catalog.gog.com/v1/catalog?limit=10&productType=in:game,pack&countryCode=US&locale=en-US&currencyCode=USD&query=like:"
                    + urllib.parse.quote(title))
        return [(p["id"], p["title"]) for p in found.get("products", [])]
    def xbox(title):
        found = ask("https://displaycatalog.mp.microsoft.com/v7.0/productFamilies/Games/products?market=US&languages=en-US&platformDependencyName=Windows.Desktop"
                    "&$top=10&query=" + urllib.parse.quote(title))
        return [(p["ProductId"], p["LocalizedProperties"][0]["ProductTitle"]) for p in found.get("Products", [])]
    def one(job):
        key, store, look = job; titles = {plain(t) for t in [profiles[key]["name"]] + (profiles[key].get("titles") or [])}
        try: return [f"{key}: {store} {number} ({title})" for number, title in look(profiles[key]["name"]) if plain(title) in titles]
        except Exception as error: return [f"{key}: {store} did not answer ({type(error).__name__})"]
    jobs = [(k, s, f) for k, p in profiles.items() if not only or k in only for s, f in (("gog", gog), ("xbox", xbox)) if all(r["store"] != s for r in p["stores"])]
    with concurrent.futures.ThreadPoolExecutor(6) as pool: return [line for lines in pool.map(one, jobs) for line in lines]


def number():
    return int(subprocess.run(["git", "-C", str(FOLDER), "rev-list", "--count", "HEAD", "--", "."], capture_output=True, text=True, check=True).stdout)


def packed(profiles, inside, given=None):
    """The pack's text: every profile that may come from outside the app."""
    pack = {"format": FORMAT, "number": given or number(), "made": datetime.date.today().isoformat(),
            "profiles": [p for k, p in profiles.items() if k not in inside]}
    return json.dumps(pack, ensure_ascii=False, sort_keys=True, separators=(",", ":")) + "\n"


def unpacked(file):
    """A pack's content, signed (its first line is the signature) or not."""
    text = file.read_text()
    return json.loads(text.partition("\n")[2] if text.startswith("MGT-GAME-PROFILES ") else text)


def differences(old, new):
    """Game by game, field by field."""
    out = []
    for key in sorted(set(old) | set(new)):
        a, b = old.get(key), new.get(key)
        if a == b: continue
        out.append(f"{key} is new" if a is None else f"{key} is gone" if b is None else key)
        for field in sorted(set(a) | set(b)) if a and b else []:
            if a.get(field) != b.get(field): out.append(f"   {field}: {compact(a.get(field))} -> {compact(b.get(field))}")
    return out


def app_keys():
    """The public keys in the app's source: what is published must open there."""
    source = (APP / "Sources/MGTLauncher/ProfilePack.swift").read_text()
    return re.findall(r'"([A-Za-z0-9+/]{43}=)"', source)


def sign_tool(*words):
    done = subprocess.run(["xcrun", "swift", str(APP / "scripts/profile_sign.swift"), *map(str, words)], capture_output=True, text=True)
    if done.returncode: raise SystemExit("signing: " + done.stderr.strip())
    return done.stdout.strip()


def publish(profiles, inside, site, keys, upload):
    repo = APP.parent
    if subprocess.run(["git", "-C", str(repo), "status", "--porcelain", "--", str(FOLDER), str(APP / "resources/ProfileRules.json")],
                      capture_output=True, text=True, check=True).stdout.strip():
        raise SystemExit("The profiles have changes that are not committed: the number would not say what is in the pack.")
    target = site / "a/profiles.json"
    before = unpacked(target) if target.exists() else {"number": 0, "profiles": []}
    text = packed(profiles, inside); new = json.loads(text)
    lines = differences({p["id"]: p for p in before["profiles"]}, {p["id"]: p for p in new["profiles"]})
    print("\n".join(lines) or "no profile is different")
    print(f"number {before['number']} -> {new['number']}, {len(new['profiles'])} profiles, {len(text.encode()) // 1024} KB")
    if lines:
        if new["number"] <= before["number"]: raise SystemExit("The number is not higher than the last one: no app would take it.")
        with tempfile.TemporaryDirectory() as folder:
            pack, signed = Path(folder, "pack"), Path(folder, "signed"); pack.write_text(text)
            sign_tool("sign", keys / "key-1", pack, signed)
            print(sign_tool("verify", signed, *app_keys()))
            part = target.with_suffix(".part"); part.write_bytes(signed.read_bytes()); os.replace(part, target)
        print("written:", target.name)
    subprocess.run([sys.executable, "-I", "-B", str(site / "tools/games_list.py")], check=True)
    if not upload: print("Nothing was uploaded."); return 0
    where = "the private test address" if upload == "test" else "macgametest.com and GitHub, for everybody"
    if input(f"Upload the whole website folder, with this pack, to {where}? Type yes: ").strip() != "yes": print("Nothing was uploaded."); return 1
    subprocess.run(["npx", "wrangler", "deploy", "-c", f"wrangler.{upload}.jsonc"], cwd=site / "cloudflare", check=True)
    if upload == "public":
        # The same file on GitHub, alone on a branch of its own: no code goes with it.
        def git(*words, text=None): return subprocess.run(["git", "-C", str(repo), *words], input=text, capture_output=True, text=True, check=True).stdout.strip()
        blob = git("hash-object", "-w", str(target))
        tree = git("mktree", text=f"100644 blob {blob}\tprofiles.json\n")
        last = git("ls-remote", "origin", "refs/heads/profiles").split("\t")[0]
        if last: git("fetch", "origin", "refs/heads/profiles")
        commit = git("commit-tree", tree, *(["-p", last] if last else []), "-m", f"Game profiles {new['number']}")
        subprocess.run(["git", "-C", str(repo), "push", "origin", f"{commit}:refs/heads/profiles"], check=True)
    return 0


def compact(value): return json.dumps(value, ensure_ascii=False, sort_keys=True)


def main():
    parser = argparse.ArgumentParser(); sub = parser.add_subparsers(dest="do", required=True)
    sub.add_parser("check"); sub.add_parser("number")
    p = sub.add_parser("pack"); p.add_argument("file", type=Path); p.add_argument("--number", type=int)
    p = sub.add_parser("diff"); p.add_argument("file", type=Path)
    p = sub.add_parser("take"); p.add_argument("folder", type=Path)
    p = sub.add_parser("publish"); p.add_argument("site", type=Path); p.add_argument("--keys", type=Path, required=True); p.add_argument("--upload", choices=("test", "public"))
    p = sub.add_parser("stores"); p.add_argument("only", nargs="*")
    args = parser.parse_args()
    if args.do == "number": print(number()); return 0
    profiles = read()
    if args.do in ("check", "pack", "publish"):
        if found := problems(profiles): print("\n".join(found), file=sys.stderr); return 1
    inside = {k: why for k, p in profiles.items() if (why := outside(p))}
    if args.do == "check":
        print(f"{len(profiles)} profiles right; {len(profiles) - len(inside)} may come from outside the app")
        for key, why in inside.items(): print(f"  only with the app: {key} ({why})")
    elif args.do == "pack":
        args.file.write_text(packed(profiles, inside, args.number)); pack = unpacked(args.file)
        print(f"{args.file}: number {pack['number']}, {len(pack['profiles'])} profiles, {args.file.stat().st_size // 1024} KB")
    elif args.do == "publish":
        return publish(profiles, inside, args.site, args.keys, args.upload)
    elif args.do == "diff":
        print("\n".join(differences({p["id"]: p for p in unpacked(args.file)["profiles"]}, {k: p for k, p in profiles.items() if k not in inside})))
    elif args.do == "stores":
        print("\n".join(catalogue(profiles, args.only)) or "nothing found")
    elif args.do == "take":
        new = read(args.folder)
        if found := [x for x in problems({**profiles, **new}) if x.split(":")[0] in new]: print("\n".join(found), file=sys.stderr); return 1
        for key, profile in new.items():
            (FOLDER / f"{key}.json").write_text(json.dumps(profile, indent=2, ensure_ascii=False) + "\n"); print("taken:", key)
    return 0


sys.exit(main())
