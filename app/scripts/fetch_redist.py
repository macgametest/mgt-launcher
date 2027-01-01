#!/usr/bin/env python3
"""Downloads the Windows runtimes in resources/Redist/redist.json into downloads/redist.

Each vendor installer is downloaded once and again only when the vendor's server reports a different file (size or
date); without a network the files already there are used. The DirectX package is unpacked here, keeping only the
cabinets for D3DX 9/10/11 and the shader compiler (its installer exits with an error under Wine); OpenAL's zip gives
its installer. downloads/redist/manifest.json records what was downloaded (size, date, sha256) for the licence notes.
build_app.sh runs this and copies downloads/redist/files into the app. Usage: fetch_redist.py [--offline]
"""
import hashlib
import json
import shutil
import subprocess
import sys
import tempfile
import urllib.request
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LIST = ROOT / "resources/Redist/redist.json"
WORK = ROOT.parent / "downloads/redist"
DOWNLOADS = WORK / "downloads"
FILES = WORK / "files"
STATE = WORK / "manifest.json"
AGENT = {"User-Agent": "Mozilla/5.0 (Macintosh) MGT-Launcher-build"}
DIRECTX_PARTS = ("_d3dx9_", "_d3dx10_", "_d3dx11_", "_d3dcompiler_")


def remote(url: str) -> dict:
    request = urllib.request.Request(url, method="HEAD", headers=AGENT)
    with urllib.request.urlopen(request, timeout=30) as response:
        return {"size": int(response.headers.get("Content-Length") or 0),
                "date": response.headers.get("Last-Modified") or "", "final": response.url}


def download(url: str, target: Path) -> None:
    partial = target.with_suffix(target.suffix + ".part")
    request = urllib.request.Request(url, headers=AGENT)
    with urllib.request.urlopen(request, timeout=120) as response, partial.open("wb") as output:
        shutil.copyfileobj(response, output, 1 << 20)
    partial.replace(target)


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def unpack_directx(package: Path, folder: Path, arch: str = "") -> int:
    """The D3DX and shader compiler cabinets from Microsoft's DirectX package (a cabinet archive bsdtar reads);
    with `arch` ("x86") only that architecture's cabinets."""
    shutil.rmtree(folder, ignore_errors=True)
    folder.mkdir(parents=True)
    with tempfile.TemporaryDirectory(prefix="mgt-directx-") as scratch:
        subprocess.run(["bsdtar", "-xf", str(package), "-C", scratch], check=True)
        kept = 0
        for cab in Path(scratch).rglob("*.cab"):
            name = cab.name.lower()
            if any(part in name for part in DIRECTX_PARTS) and (not arch or name.endswith(f"_{arch}.cab")):
                shutil.copy2(cab, folder / cab.name)
                kept += 1
    if kept == 0:
        raise SystemExit(f"No D3DX cabinets found in {package.name}")
    return kept


# On an ARM64 PC, Visual C++'s x64 bundle installs only its ARM64 package (ARM64X DLLs that serve x64 programs too)
# and never registers the x64 Minimum and Additional runtimes. Programs that ask Windows Installer for those (EA app's
# check, installers) count x64 as missing and run their own installer again at every start. The x64 MSIs themselves,
# run on ARM64, copy no files (their file parts carry this condition) and only register.
ARM64_GUARD = b'ARM64CHECK <> "ARM64"'


def unpack_registration(bundle: Path, folder: Path, msis: dict) -> None:
    """The MSIs named in `msis` (name: upgrade code) and their cabinets, taken out of a WiX Burn bundle (`bundle`), into `folder`/<msi stem>/.
    Burn keeps its manifest and payloads in cabinets inside the exe; the manifest maps the payloads' stored names
    (a0, a1, ...) to their paths. Stops the build when an MSI is missing, lacks the ARM64 condition or has another
    upgrade code (the engine looks for that code to see whether it is registered)."""
    import re
    data = bundle.read_bytes()
    shutil.rmtree(folder, ignore_errors=True)
    folder.mkdir(parents=True)
    with tempfile.TemporaryDirectory(prefix="mgt-burn-") as scratch:
        parts = []
        start = data.find(b"MSCF\0\0\0\0")
        while start >= 0:
            size = int.from_bytes(data[start + 8:start + 12], "little")
            part = Path(scratch) / f"c{len(parts)}"
            part.mkdir()
            (part.with_suffix(".cab")).write_bytes(data[start:start + size])
            subprocess.run(["bsdtar", "-xf", str(part.with_suffix(".cab")), "-C", str(part)], check=False,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            parts.append(part)
            start = data.find(b"MSCF\0\0\0\0", start + max(size, 1))
        manifest = next((text for part in parts if (part / "0").is_file()
                         for text in [(part / "0").read_text(encoding="utf-8", errors="replace")]
                         if "<BurnManifest" in text), "")
        stored = {}
        for payload in re.findall(r"<Payload [^>]*>", manifest):
            path, source = re.search(r'FilePath="([^"]+)"', payload), re.search(r'SourcePath="([^"]+)"', payload)
            if path and source:
                stored[path.group(1).replace("\\", "/")] = source.group(1)

        def find(name: str) -> Path | None:
            return next((part / name for part in parts if (part / name).is_file()), None)
        for msi, upgrade_code in msis.items():
            path = next((key for key in stored if key.lower().endswith("/" + msi.lower())), None)
            cab = path.rsplit("/", 1)[0] + "/cab1.cab" if path else None
            source, cabinet = (find(stored[path]) if path else None), (find(stored[cab]) if cab in stored else None)
            if source is None or cabinet is None:
                raise SystemExit(f"redist: {msi} not found in {bundle.name}")
            if ARM64_GUARD not in source.read_bytes():
                raise SystemExit(f"redist: {msi} in {bundle.name} has no ARM64 condition; it would copy x64 files")
            if upgrade_code.encode() not in source.read_bytes():
                raise SystemExit(f"redist: {msi} in {bundle.name} has another upgrade code than {upgrade_code}")
            target = folder / Path(msi).stem
            target.mkdir()
            shutil.copy2(source, target / msi)
            shutil.copy2(cabinet, target / "cab1.cab")


def main() -> int:
    offline = "--offline" in sys.argv
    items = json.loads(LIST.read_text(encoding="utf-8"))["items"]
    DOWNLOADS.mkdir(parents=True, exist_ok=True)
    FILES.mkdir(parents=True, exist_ok=True)
    try:
        state = json.loads(STATE.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        state = {}
    changed = False
    for item in items:
        target = DOWNLOADS / item["file"]
        known = state.get(item["id"], {})
        info = None
        if not offline:
            try:
                info = remote(item["url"])
            except OSError as error:
                print(f"redist: {item['id']}: no answer from the vendor ({error}); using the file already here")
        fresh = target.is_file() and (info is None or (info["size"] == known.get("size") and info["date"] == known.get("date")))
        if not fresh:
            if info is None:
                raise SystemExit(f"redist: {item['file']} is missing and could not be downloaded")
            print(f"redist: downloading {item['title']} ({info['size'] / 1e6:.1f} MB)", flush=True)
            download(item["url"], target)
            if info["size"] and target.stat().st_size != info["size"]:
                raise SystemExit(f"redist: {item['file']} is incomplete")
            known = {"size": target.stat().st_size, "date": info["date"], "url": info["final"], "sha256": sha256(target)}
            state[item["id"]] = known
            changed = True
        # What goes into the app.
        if "unpack" in item:
            folder = FILES / item["unpack"]
            arch = item.get("unpack_arch", "")
            stale = arch and any(not cab.name.lower().endswith(f"_{arch}.cab") for cab in folder.glob("*.cab"))
            if changed or stale or not any(folder.glob("*.cab")):
                count = unpack_directx(target, folder, arch)
                print(f"redist: {item['title']}: {count} cabinets kept")
        elif "extract_dir" in item:
            # A package unpacked here, its MSI run directly (quiet, no installer window).
            output = FILES / item["extract_dir"]
            if changed or not (output / item.get("msi_name", "")).is_file():
                shutil.rmtree(output, ignore_errors=True)
                output.mkdir(parents=True)
                subprocess.run(["bsdtar", "-xf", str(target), "-C", str(output)], check=True)
        elif "extract" in item:
            output = FILES / item["extract"]
            if changed or not output.is_file():
                with zipfile.ZipFile(target) as archive:
                    name = next(n for n in archive.namelist() if n.lower().endswith(item["extract"].lower()))
                    output.write_bytes(archive.read(name))
        else:
            output = FILES / item["file"]
            if not output.is_file() or output.stat().st_size != target.stat().st_size:
                shutil.copy2(target, output)
        if "registration" in item:
            # The bundle's own x64 MSIs, run apart on ARM64 to register them (unpack_registration).
            registration = FILES / item["registration"]["dir"]
            if changed or not all((registration / Path(msi).stem / msi).is_file() for msi in item["registration"]["msis"]):
                unpack_registration(target, registration, item["registration"]["msis"])
                print(f"redist: {item['title']}: x64 registration packages unpacked")
    # Files no longer in the list leave the app.
    wanted = {item.get("unpack") or item.get("extract_dir") or item.get("extract") or item["file"] for item in items}
    wanted |= {item["registration"]["dir"] for item in items if "registration" in item}
    for path in FILES.iterdir():
        if path.name not in wanted:
            shutil.rmtree(path) if path.is_dir() else path.unlink()
    STATE.write_text(json.dumps(state, indent=1, sort_keys=True), encoding="utf-8")
    total = sum(p.stat().st_size for p in FILES.rglob("*") if p.is_file())
    print(f"redist: {len(items)} runtimes ready in downloads/redist/files ({total / 1e6:.0f} MB)"
          + ("" if changed else ", nothing new"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
