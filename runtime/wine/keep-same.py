#!/usr/bin/env python3
"""Compare a newly built Wine with the one it replaces; keep every file whose content did not change.

    python3 -I -B runtime/wine/keep-same.py <the Wine before> <the new Wine> <report file> [--report-only]

The Wine build links so that the same code gives the same bytes (wine/build.sh: ZERO_AR_DATE, -reproducible, /Brepro),
but signing does not: a signature holds its signing time. So a signed Mac file counts as unchanged when its code
directory hash (CDHash) is the same: that hash covers every byte of the file up to the signature, the identifier and
the signing flags, and no time. Any other file counts as unchanged when its bytes are the same.

An unchanged file is replaced by the file before, with its signature and its date: the Wine is then byte for byte the
one before wherever the code did not change, so the packs made for it still fit and the store Wines made from it are
not made again (MGT Launcher compares their files' sizes and dates). With --report-only nothing is replaced.
Prints a summary; the report file lists every file that changed, came or went.
"""

import os
import subprocess
import sys
from pathlib import Path

MACHO = {b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe"}


def files(root: Path) -> dict[str, Path]:
    out = {}
    for dirpath, _, names in os.walk(root):
        for name in names:
            path = Path(dirpath) / name
            if not path.is_symlink() and path.is_file():
                out[path.relative_to(root).as_posix()] = path
    return out


def cdhash(path: Path) -> str | None:
    """The CDHash of a signed Mac file, or None when it is not one."""
    with open(path, "rb") as handle:
        if handle.read(4) not in MACHO:
            return None
    run = subprocess.run(["codesign", "-d", "--verbose=4", str(path)], capture_output=True, text=True)
    for line in run.stderr.splitlines():
        if line.startswith("CDHash="):
            return line.split("=", 1)[1].strip()
    return None


def same_bytes(a: Path, b: Path) -> bool:
    if a.stat().st_size != b.stat().st_size:
        return False
    with open(a, "rb") as fa, open(b, "rb") as fb:
        while True:
            x, y = fa.read(1 << 20), fb.read(1 << 20)
            if x != y:
                return False
            if not x:
                return True


def main() -> int:
    before, new, report = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3])
    report_only = "--report-only" in sys.argv[4:]
    old_files, new_files = files(before), files(new)
    kept, changed = [], []
    for rel, path in sorted(new_files.items()):
        old = old_files.get(rel)
        if old is None:
            continue
        if same_bytes(old, path):
            same = True
        else:
            a, b = cdhash(old), cdhash(path)
            same = a is not None and a == b
        if not same:
            changed.append(rel)
            continue
        kept.append(rel)
        if not report_only:
            os.replace(old, path)   # the file before: its signature and its date
    came = sorted(set(new_files) - set(old_files))
    went = sorted(set(old_files) - set(new_files))
    with open(report, "w") as out:
        for title, names in (("changed", changed), ("new", came), ("gone", went)):
            out.write(f"## {title} ({len(names)})\n" + "".join(f"{n}\n" for n in names))
    print(f"Compared with the Wine before: {len(kept)} files the same{' (kept as they were)' if not report_only else ''}, "
          f"{len(changed)} changed, {len(came)} new, {len(went)} gone (list: {report})")
    for name in changed[:15]:
        print(f"  changed: {name}")
    if len(changed) > 15:
        print(f"  ... and {len(changed) - 15} more")
    return 0


if __name__ == "__main__":
    sys.exit(main())
