#!/usr/bin/env python3
"""The signatures of the graphics drivers' Mac files in the app.

drivers/signatures.txt gives each of them a fixed signing name, so an update of a driver (or another file name) never
changes it by itself: the list has to be changed. build_app.sh signs with these names and runs the check afterwards.

    driver_signatures.py <app> <list> [--all] [--hashes]
        --all     every file of the list must be in the app
        --hashes  also print each file's hash (it follows the file's content, so it is never checked)
"""
import os
import subprocess
import sys

FOLDERS = ("Resources/graphics",)  # in Contents
MACH_O = (b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf")
KEEPS_ITS_OWN = ("libmetalirconverter.dylib",)  # Apple's license allows no changes to it
APPLES_FOLDERS = ("Resources/graphics/d3dmetal", "Resources/translators/crossarchitecture")  # nor to these (drivers/d3dmetal)


def load(path):
    """{file in Contents: signing name}"""
    entries = {}
    with open(path, encoding="utf-8") as lines:
        for number, line in enumerate(lines, 1):
            words = line.split("#", 1)[0].split()
            if not words:
                continue
            if len(words) != 2 or words[0] in entries:
                sys.exit(f"{path}:{number}: expected one line per file: <file> <signing name>")
            entries[words[0]] = words[1]
    return entries


def driver_files(app):
    """The drivers' Mac files in the app, as paths in Contents."""
    contents = os.path.join(app, "Contents")
    apples = tuple(os.path.join(contents, folder) for folder in APPLES_FOLDERS)
    found = []
    for folder in FOLDERS:
        for place, _, names in os.walk(os.path.join(contents, folder)):
            for name in names:
                path = os.path.join(place, name)
                if os.path.islink(path) or name in KEEPS_ITS_OWN or place.startswith(apples):
                    continue
                with open(path, "rb") as file:
                    if file.read(4) in MACH_O:
                        found.append(os.path.relpath(path, contents))
    return sorted(found)


def unlisted(app, entries):
    return [file for file in driver_files(app) if file not in entries]


def sign_arguments(name):
    """What codesign gets for a driver's file besides the identity and the timestamp: the same in debug and release, so
    the same file gets the same signature hash in both."""
    return ["--identifier", name, "--options", "runtime"]


def signature(path):
    text = subprocess.run(["codesign", "-dvvv", path], capture_output=True, text=True).stderr
    values = {}
    for line in text.splitlines():
        key, _, value = line.partition("=")
        if key in ("Identifier", "TeamIdentifier", "CDHash"):
            values[key] = value
        elif key.startswith("CodeDirectory") and "flags=" in line:
            values["flags"] = line.split("flags=", 1)[1].split()[0]
    return values


def check(app, entries, every):
    """The problems found, as lines of text."""
    problems = [f"{file}: not in the list" for file in unlisted(app, entries)]
    team = signature(app).get("TeamIdentifier")
    if not team:
        problems.append("the app itself has no signature")
    for file, name in sorted(entries.items()):
        path = os.path.join(app, "Contents", file)
        if not os.path.isfile(path):
            if every:
                problems.append(f"{file}: in the list, but not in the app")
            continue
        found = signature(path)
        if found.get("Identifier") != name:
            problems.append(f"{file}: signed as {found.get('Identifier')}, the list says {name}")
        if found.get("TeamIdentifier") != team:
            problems.append(f"{file}: signed by another team than the app")
        if "runtime" not in found.get("flags", ""):
            problems.append(f"{file}: not signed with the options that debug and release share")
    return problems


def main():
    arguments = [word for word in sys.argv[1:] if not word.startswith("--")]
    switches = {word for word in sys.argv[1:] if word.startswith("--")}
    if len(arguments) != 2 or switches - {"--all", "--hashes"}:
        sys.exit(__doc__)
    app, entries = arguments[0], load(arguments[1])
    problems = check(app, entries, "--all" in switches)
    if "--hashes" in switches:
        for file in driver_files(app):
            found = signature(os.path.join(app, "Contents", file))
            print(file, found.get("Identifier"), found.get("flags"), found.get("CDHash"))
    if problems:
        sys.exit("Driver signatures (drivers/signatures.txt):\n  " + "\n  ".join(problems))
    print(f"Driver signatures: {len(driver_files(app))} files as in drivers/signatures.txt")


if __name__ == "__main__":
    main()
