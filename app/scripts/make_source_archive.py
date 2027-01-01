#!/usr/bin/env python3
"""Make the source archive of a release: the complete source of every part MGT Launcher ships, as built.

Run with python3 -I. Output (default apps/release/source-<version>/):
  MGT-Launcher-<version>-source-<group>.tar   one per group, each under GitHub's 2 GiB per file
  MANIFEST.txt   every part: version, licence, where its source comes from, the files in the archive
  SHA256SUMS     of the group files

Each group file is a plain tar of compressed files: the upstream archives as downloaded (checked against their pins),
`git archive` of the kept source trees at the shipped revision (submodules included), Wine's and FEX's upstream source
as kept unpacked in sources/ (checked against the tree id its series records, with its .state: where it came from and
the archive's checksum), and MGT Launcher's own source (this repository at HEAD, with every patch and build script).
Nothing from private/, no game files.

A part whose source is not on this Mac is listed as MISSING with where to get it; the script then stops with exit code
2 unless --allow-missing is given. It never downloads anything.
"""

import argparse
import gzip
import hashlib
import io
import json
import os
import plistlib
import re
import subprocess
import sys
import tarfile
from pathlib import Path

PROJECT = Path(__file__).resolve().parents[2]
DL = PROJECT / "downloads"
SRC = PROJECT / "sources"
LIMIT = 2 * 1024**3 - 64 * 1024**2  # GitHub allows under 2 GiB per release file; keep a margin

# (group, part, licence, kind, what). kind: "file" (path under downloads/), "glob" (pattern under downloads/),
# "git" (folder under sources/, revision), "tree" (the same without its submodules, which are not used), "kept" (folder under sources/ without git, the file with its tree id),
# "crates" (Cargo.lock of a git source), "missing" (where to get it).
PARTS = [
    ("mgt-launcher", "MGT Launcher (launcher, engine, every patch and build script)", "GPL-3.0-or-later", "self", None),

    ("runtime", "Wine 12.0-rc3", "LGPL-2.1-or-later", "kept", ("wine-12.0-rc3", "runtime/wine/series/arm64.base-tree")),
    ("runtime", "FEX 77f89219b6 with its submodules (fmt, range-v3, rpmalloc, unordered_dense, xxHash, cpp-optparse)",
     "MIT and others", "kept", ("FEX-main-77f8921", "runtime/fex/series/arm64.base-tree")),
    ("runtime", "GnuTLS 3.8.10", "LGPL-2.1-or-later", "file", "gnutls-3.8.10.tar.xz"),
    ("runtime", "Nettle 3.10.2", "LGPL-3.0 or GPL-2.0", "file", "nettle-3.10.2.tar.gz"),
    ("runtime", "GMP 6.3.0", "LGPL-3.0 or GPL-2.0", "file", "gmp-6.3.0.tar.xz"),
    ("runtime", "FreeType 2.15.0", "FreeType Licence", "file", "freetype-2.15.0.tar.xz"),
    ("runtime", "SDL 2.32.10", "zlib", "file", "SDL-2.32.10.tar.gz"),
    ("runtime", "Vulkan-Loader v1.4.363", "Apache-2.0", "file", "Vulkan-Loader-v1.4.363.tar.gz"),
    ("runtime", "Vulkan-Headers v1.4.363", "Apache-2.0", "file", "Vulkan-Headers-v1.4.363.tar.gz"),
    ("runtime", "Wine Mono 11.3.0 source", "MIT, LGPL, MS-PL and others", "file",
     "source-archive/wine-mono-11.3.0-src.tar.xz"),

    ("media", "cerbero 1.28.6: the recipes that built GStreamer's macOS runtime (versions, configuration)",
     "LGPL-2.1-or-later", "file", "source-archive/cerbero-1.28.6.tar.gz"),
    ("media", "GStreamer 1.28.6 (core, base, good, bad, libav), FFmpeg 7.1, GLib and the other libraries the Wine "
     "ships from that runtime, as cerbero's recipes name them", "LGPL-2.1-or-later and others", "glob",
     "source-archive/gstreamer/*"),

    ("graphics", "MGT DXMT: Alloy Game Engine 3.1.1's sources (its DXMT 87c7efb and patches)", "LGPL-2.1-or-later", "file",
     "alloy-engine-sources-dxmt-dx12-3.1.1-cx26.3-1.tar.gz"),
    ("graphics", "MGT DXMT: DXMT f0f9000 (its Direct3D 11)", "LGPL-2.1-or-later", "git", ("dxmt", "f0f9000")),
    ("graphics", "LLVM 15.0.7 (built into MGT DXMT)", "Apache-2.0 WITH LLVM-exception", "file",
     "llvm-project-15.0.7.src.tar.xz"),
    ("graphics", "Mesa 26.3.3 (KosmicKrisp)", "MIT", "file", "mesa/mesa-26.3.3.tar.xz"),
    ("graphics", "Mesa 26.3.1 (KosmicKrisp for Detroit: Become Human)", "MIT", "file", "mesa/mesa-26.3.1.tar.xz"),
    ("graphics", "WineMetalGL 4.8.1", "LGPL-3.0-or-later", "git",
     ("WineMetalGL", "df38faea8c19061b4f15f1496405d66ff4a52e2e")),
    ("graphics", "MTLd3D v0.21.0", "zlib", "git", ("mtld3d", "v0.21.0")),
    ("graphics", "DOOM Eternal Recomp ee26950b3c (the renderer MGT Kiln and MGT Orbit are built on)", "MIT", "tree",
     ("doom-eternal-recomp", "ee26950b3c")),
    ("graphics", "SPIRV-Cross vulkan-sdk-1.4.363.0 (built into MGT Kiln and MGT Orbit)", "Apache-2.0", "git",
     ("SPIRV-Cross-idtech", "f11ba9f0b21ba8fc15153d50a2a1ae31ab1cf8f7")),
    ("graphics", "Vulkan-Headers (MGT Kiln and MGT Orbit)", "Apache-2.0 or MIT", "git",
     ("Vulkan-Headers-idtech", "6802bb4733b63ed5efd3adb308a6c885ef180ea1")),
    ("graphics", "Kitten Space Agency Mac port v6067.1 (parts of MGT Orbit)", "MIT", "git", ("ksa-metal", "7fb19cd")),

    ("tools", "Xodus 9e7ef3d", "GPL-3.0", "git", ("xodus", "9e7ef3d")),
    ("tools", "Xodus's Rust crates (as its Cargo.lock names them)", "per crate", "crates", "xodus"),
    ("tools", "nile v1.2.0", "GPL-3.0", "glob", "app/nile/nile-*.tar.gz"),
    ("tools", "nile's Python libraries (the wheels the app installs)", "MIT, Apache-2.0, BSD, MPL-2.0", "glob",
     "app/nile/wheels/*"),
    ("tools", "cabextract 1.11", "GPL-3.0-or-later", "file", "app/cabextract-1.11.tar.gz"),
    ("tools", "Legendary 0.21.1 source", "GPL-3.0", "file", "source-archive/legendary-0.21.1.tar.gz"),
]


PINS = {}
for pin in (PROJECT / "app/scripts/source-archive.sha256").read_text().splitlines():
    digest, name = pin.split(None, 1)
    PINS[name.strip()] = digest


def checked(path: Path) -> Path:
    """A download for the archive alone (downloads/source-archive) must match its pin in source-archive.sha256."""
    name = path.relative_to(DL).as_posix()
    if name in PINS and sha256(path) != PINS[name]:
        raise FileNotFoundError(f"downloads/{name} does not match its pin")
    if name.startswith("source-archive/") and name not in PINS:
        raise FileNotFoundError(f"downloads/{name} has no pin in source-archive.sha256")
    return path


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def git(folder: Path, *args: str) -> bytes:
    return subprocess.run(["git", "-C", str(folder), *args], check=True, capture_output=True).stdout


def git_archive(folder: Path, revision: str, prefix: str, submodules: bool = True) -> list[tuple[str, bytes]]:
    """The tree at the revision, and every submodule at the commit that revision records (recursively)."""
    commit = git(folder, "rev-parse", f"{revision}^{{commit}}").decode().strip()
    out = [(f"{prefix}.tar.gz", gzip.compress(git(folder, "archive", "--format=tar", f"--prefix={prefix}/", commit),
                                             mtime=0))]
    if not submodules:
        return out
    listing = git(folder, "ls-tree", "-r", commit).decode().splitlines()
    for line in listing:
        meta, path = line.split("\t", 1)
        mode, kind, sub_commit = meta.split()
        if kind != "commit":
            continue
        sub = folder / path
        if not (sub / ".git").exists():
            raise FileNotFoundError(f"submodule {path} of {folder.name} is not checked out")
        out += git_archive(sub, sub_commit, f"{prefix}/{path}")
    return out


def kept_archive(folder: Path, tree_file: Path) -> list[tuple[str, bytes]]:
    """An unpacked upstream source kept in sources/ (Wine, FEX): every file, as the tree id its series records, and its
    .state. Read only: the index is a temporary one."""
    import tempfile
    want = tree_file.read_text().strip()
    env = dict(os.environ, GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1")
    with tempfile.TemporaryDirectory() as tmp:
        g = ["git", f"--git-dir={tmp}", f"--work-tree={folder}", "-c", "core.bare=false", "-c", "core.autocrlf=false",
             "-c", "core.fileMode=true"]
        subprocess.run(["git", "init", "-q", "--bare", tmp], check=True, env=env)
        subprocess.run(g + ["add", "-A", "-f", "."], cwd=folder, check=True, env=env)
        have = subprocess.run(g + ["write-tree"], check=True, capture_output=True, env=env).stdout.decode().strip()
        if have != want:
            raise FileNotFoundError(f"sources/{folder.name} is tree {have}, not {want} ({tree_file.name})")
        data = subprocess.run(["git", f"--git-dir={tmp}", "archive", "--format=tar", "--mtime=1970-01-01 00:00:00 UTC",
                               f"--prefix={folder.name}/", have], check=True, capture_output=True, env=env).stdout
    state = folder.with_name(folder.name + ".state")
    if not state.exists():
        raise FileNotFoundError(f"sources/{state.name}")
    return [(f"{folder.name}.tar.gz", gzip.compress(data, mtime=0)), (state.name, state.read_bytes())]


def cargo_crates(source: Path) -> list[Path]:
    lock = (source / "Cargo.lock").read_text()
    wanted = re.findall(r'name = "([^"]+)"\nversion = "([^"]+)"\nsource = "registry', lock)
    caches = list((DL / "cargo-home" / "registry" / "cache").glob("*"))
    found, missing = [], []
    for name, version in wanted:
        hits = [c / f"{name}-{version}.crate" for c in caches if (c / f"{name}-{version}.crate").exists()]
        (found if hits else missing).append(hits[0] if hits else f"{name}-{version}")
    if not found:
        raise FileNotFoundError("no crates in downloads/cargo-home")
    # The build runs offline from this cache, so every crate it compiled is here; the others in Cargo.lock are for
    # other systems (Windows, Android, ...) and were never downloaded or built.
    return found


def collect(part) -> list[tuple[str, object]]:
    """(name in the archive, Path or bytes) for one part; raises FileNotFoundError when its source is not here."""
    group, name, licence, kind, what = part
    if kind == "self":
        head = git(PROJECT, "rev-parse", "HEAD").decode().strip()
        data = gzip.compress(git(PROJECT, "archive", "--format=tar", "--prefix=mgt-launcher/", head), mtime=0)
        return [(f"mgt-launcher-{head[:12]}.tar.gz", data)]
    if kind == "file":
        path = DL / what
        if not path.exists():
            raise FileNotFoundError(f"downloads/{what}")
        return [(path.name, checked(path))]
    if kind == "glob":
        hits = sorted(DL.glob(what))
        if not hits:
            raise FileNotFoundError(f"downloads/{what}")
        return [(f"{Path(what).parent.name}/{p.name}" if "*" in Path(what).name and len(hits) > 1 else p.name,
                 checked(p)) for p in hits]
    if kind == "submodules":
        items = []
        for line in (PROJECT / what).read_text().splitlines():
            if not line.strip() or line.startswith("#"):
                continue
            _, repo, commit = line.split()
            path = DL / f"{repo.split('/')[1]}-{commit}.tar.gz"
            if not path.exists():
                raise FileNotFoundError(f"downloads/{path.name}")
            items.append((path.name, path))
        return items
    if kind in ("git", "tree"):
        folder, revision = what
        if not (SRC / folder / ".git").exists():
            raise FileNotFoundError(f"sources/{folder}")
        return git_archive(SRC / folder, revision, folder, submodules=kind == "git")
    if kind == "kept":
        folder, tree_file = what
        if not (SRC / folder).is_dir():
            raise FileNotFoundError(f"sources/{folder} (runtime/fetch.sh)")
        return kept_archive(SRC / folder, PROJECT / tree_file)
    if kind == "crates":
        return [(f"crates/{p.name}", p) for p in cargo_crates(SRC / what)]
    raise FileNotFoundError(what)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--app", default=str(PROJECT / "apps/release/MGT Launcher.app"),
                        help="the release app, for its version (default: apps/release)")
    parser.add_argument("--out", help="output folder (default: apps/release/source-<version>)")
    parser.add_argument("--allow-missing", action="store_true", help="write the archive even if a part is missing")
    parser.add_argument("--dry-run", action="store_true", help="only list the parts and what is missing")
    args = parser.parse_args()

    try:
        plist = plistlib.loads((Path(args.app) / "Contents/Info.plist").read_bytes())
        version = plist.get("MGTReleaseVersion") or plist["CFBundleShortVersionString"]
    except (OSError, KeyError):
        version = "unreleased"
    out = Path(args.out or PROJECT / f"apps/release/source-{version}")

    manifest, missing, groups = [], [], {}
    for part in PARTS:
        group, name, licence, kind, what = part
        if kind == "missing":
            missing.append((name, what))
            manifest.append(f"MISSING  {name}  [{licence}]\n         get it from: {what}")
            continue
        try:
            items = collect(part)
        except (FileNotFoundError, subprocess.CalledProcessError) as error:
            missing.append((name, str(error)))
            manifest.append(f"MISSING  {name}  [{licence}]\n         {error}")
            continue
        groups.setdefault(group, []).extend(items)
        manifest.append(f"{group:9} {name}  [{licence}]\n" + "".join(f"         {n}\n" for n, _ in items).rstrip("\n"))

    print("\n".join(manifest))
    if missing:
        print(f"\n{len(missing)} part(s) missing.", file=sys.stderr)
        if not args.allow_missing and not args.dry_run:
            return 2
    if args.dry_run:
        return 0

    out.mkdir(parents=True, exist_ok=True)
    sums = []
    for group, items in groups.items():
        target = out / f"MGT-Launcher-{version}-source-{group}.tar"
        with tarfile.open(target, "w", format=tarfile.PAX_FORMAT) as tar:
            for name, item in items:
                arcname = f"MGT-Launcher-{version}-source/{group}/{name}"
                if isinstance(item, Path):
                    tar.add(item, arcname=arcname, recursive=False)
                else:
                    entry = tarfile.TarInfo(arcname)
                    entry.size = len(item)
                    entry.mode = 0o644
                    tar.addfile(entry, io.BytesIO(item))
        size = target.stat().st_size
        if size > LIMIT:
            print(f"{target.name} is {size / 1024**3:.2f} GiB: over GitHub's limit; split the group", file=sys.stderr)
            return 1
        sums.append(f"{sha256(target)}  {target.name}")
        print(f"wrote {target.name}: {size / 1024**2:.0f} MB")
    (out / "MANIFEST.txt").write_text(
        f"MGT Launcher {version}: complete source of the parts it ships.\n"
        "Licences and changes: licenses/SOURCES.txt and the ORIGINS.md files in the mgt-launcher source.\n\n"
        + "\n".join(manifest) + "\n")
    (out / "SHA256SUMS").write_text("\n".join(sums) + "\n")
    print(f"done: {out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
