#!/usr/bin/env python3
from __future__ import annotations

import sys

sys.dont_write_bytecode = True

"""MGT Launcher engine: start Windows Vulkan games with Wine and a chosen Vulkan driver.

The game stays where the user put it. Wine is the ARM64 + FEX runtime built in runtime/ and
bundled in the app (Contents/Resources/wine); nothing runs through Rosetta. The Wine prefix lives
under ~/Library/Application Support/MGT Launcher and is created on the first launch.
"""
import argparse
import contextlib
import fnmatch
import hashlib
import shlex
import struct
import json
import os
from pathlib import Path
import platform
import re
import shutil
import signal
import subprocess
import tarfile
import time
import tempfile
import threading
import urllib.request
import zlib

ROOT = Path(__file__).resolve().parent
SUPPORT = Path(os.environ.get("MGT_SUPPORT") or (Path.home() / "Library/Application Support/MGT Launcher"))


# The data folder's layout (layout 2, 2026-12-16): the app moves a folder of layout 1 once at its start, before any
# engine runs; the engine never moves anything. Settings/ the user's choices, Library/ the games, Cache/ what is
# rebuilt, Stores/ sign-ins and the store tools' records (0700); Wine Setups/, Logs/, MGT Cache.noindex/, Drivers/ as
# before. No loose file at the top.
SETTINGS = SUPPORT / "Settings"
LIBRARY = SUPPORT / "Library"
CACHE = SUPPORT / "Cache"
STORES = SUPPORT / "Stores"
TOOLS = CACHE / "Tools"
VULKAN_DRIVERS = CACHE / "Vulkan drivers"
GOG = STORES / "GOG"
GOG_AUTH = GOG / "auth.json"


def ensure_support() -> None:
    SUPPORT.mkdir(parents=True, exist_ok=True)
    os.chmod(SUPPORT, 0o700)


def made(folder: Path, private: bool = False) -> Path:
    """A folder of the data folder, made when missing; a private one (in Stores) and Stores itself readable only by the
    user."""
    ensure_support()
    if private:
        for place in (STORES, folder):
            place.mkdir(parents=True, exist_ok=True)
            os.chmod(place, 0o700)
    else:
        folder.mkdir(parents=True, exist_ok=True)
    return folder


# The one Logs folder (central logging): every log of a launch goes here, a folder per driver, never next to the game,
# into the Wine setup or ~/Library/Logs. The app names it (MGT_LOGS, or --logs-folder by hand; the user may move it);
# without it, the support folder's own (a scratch one under MGT_SUPPORT_DIR / MGT_SUPPORT).
LOGS = SUPPORT / "Logs"
PROGRAM_NAMES_FOLDER = "Program Names.noindex"   # in CACHE; .noindex: Spotlight lists none of the links


def use_logs_folder(folder: Path | None) -> None:
    """The folder the app chose, when its disk is there; else the support folder's (the app says so in its own log)."""
    global LOGS
    if folder and folder.is_absolute() and folder.is_dir():
        LOGS = folder


def logs_folder(name: str = "") -> Path:
    """LOGS or a folder in it, made when missing."""
    folder = LOGS / name if name else LOGS
    folder.mkdir(parents=True, exist_ok=True)
    return folder


UPSTREAM = ROOT / "dist/upstream"
WINE_DIST = UPSTREAM / "wine-extract/Wine Devel.app/Contents/Resources/wine"
WINE_RELEASE_API = "https://api.github.com/repos/Gcenx/macOS_Wine_builds/releases/latest"
INSTALLED_WINE = SUPPORT / "wine"
KOSMIC_DIST = UPSTREAM / "kosmickrisp"
EXE_NAME = "DOOMx64vk.exe"


def installed_wine() -> Path | None:
    """The Wine runtime bundled in the app (there is no downloaded Wine). MGT_WINE_ROOT=<folder> names another
    complete runtime for this launch: the Xbox Wine (the app's Wine with the Xbox modules on top, set up in
    Application Support) for Xbox games, so no other game ever runs on it."""
    chosen = os.environ.get("MGT_WINE_ROOT")
    if chosen:
        root = Path(chosen)
        if (root / "bin/wine").is_file() and (root / "bin/wineserver").is_file():
            return root
        print(f"log launch: MGT_WINE_ROOT {root} is not a Wine runtime; using the app's own", flush=True)
    resources = resources_root()
    if resources is not None and (resources / "wine/bin/wine").is_file() and (resources / "wine/bin/wineserver").is_file():
        return resources / "wine"
    return None


def resources_root() -> Path | None:
    chosen = os.environ.get("MGT_RESOURCES")
    if chosen:
        return Path(chosen)
    candidate = ROOT.parent
    if (candidate / "graphics/kosmickrisp/kosmickrisp_icd.json").is_file():
        return candidate
    return None


def engine_parts():
    resources = resources_root()
    if resources is not None:
        frameworks = resources / "graphics/kosmickrisp"
        icd = frameworks / "kosmickrisp_icd.json"
    else:
        icd = ROOT / "vulkan/kosmickrisp_icd.json"
        frameworks = KOSMIC_DIST
    kosmic = frameworks / "libvulkan_kosmickrisp.dylib"
    return icd, frameworks, kosmic


# Metal's shader cache key holds the length of the path a program was started by, not its text. The one Wine starts
# each of its processes by its loader path padded with slashes to this length (Wine patch 0094); a game is started
# here by bin/wine padded the same way, so the first process has that length too in a Wine that keeps its start path.
# Never change the value: another length is a new key, one full Metal compile for every game.
LOADER_PATH_LENGTH = 256


def padded_wine(wine_root: Path, environment: dict) -> str:
    """bin/wine of `wine_root` with slashes before the file name up to LOADER_PATH_LENGTH (the same file).
    MGT_NO_LOADER_PAD=1, or a path already as long, gives the plain path."""
    plain = str(wine_root / "bin/wine")
    if environment.get("MGT_NO_LOADER_PAD") == "1" or len(plain) >= LOADER_PATH_LENGTH:
        return plain
    head, name = plain.rsplit("/", 1)
    return head + "/" * (LOADER_PATH_LENGTH - len(plain) + 1) + name


def resolve_engine():
    wine_root = installed_wine()
    if wine_root is None:
        raise FileNotFoundError("The built-in Wine runtime is missing from the app")
    icd, frameworks, kosmic = engine_parts()
    wine = wine_root / "bin/wine"
    missing = [path for path in (wine, wine_root / "bin/wineserver", icd, kosmic) if not path.is_file()]
    if missing:
        raise FileNotFoundError("Engine is incomplete: " + ", ".join(str(path) for path in missing))
    return wine_root, icd, frameworks, kosmic


# Metal Performance HUD variables Apple documents ("Customizing the Metal Performance HUD").
# A saved HUD layout is a property list exported from the HUD's configuration panel and applied
# with MTL_HUD_CONFIG_FILE. macOS has no other system-wide HUD store: a global setting is a
# `launchctl setenv` value, so those are what MGT Launcher passes through.
METAL_HUD_KEYS = (
    "MTL_HUD_CONFIG_FILE", "MTL_HUD_LOG_ENABLED", "MTL_HUD_LOG_SHADER_ENABLED", "MTL_HUD_OPACITY",
    "MTL_HUD_SCALE", "MTL_HUD_ALIGNMENT", "MTL_HUD_POSITION_X", "MTL_HUD_POSITION_Y", "MTL_HUD_ELEMENTS",
    "MTL_HUD_ENCODER_TIMING_ENABLED", "MTL_HUD_ENCODER_GPU_TIMELINE_FRAME_COUNT",
    "MTL_HUD_ENCODER_GPU_TIMELINE_SWAP_DELTA", "MTL_HUD_SHOW_ZERO_METRICS", "MTL_HUD_SHOW_METRICS_RANGE",
    "MTL_HUD_SHOW_VALUE_RANGE", "MTL_HUD_INSIGHTS_ENABLED", "MTL_HUD_INSIGHT_TIMEOUT",
    "MTL_HUD_INSIGHT_REPORT_INTERVAL", "MTL_HUD_RUSAGE_UPDATE_INTERVAL", "MTL_HUD_METRIC_TIMEOUT",
    "MTL_HUD_REPORT_URL", "MTL_HUD_DISABLE_MENU_BAR",
)


def metal_hud_settings() -> dict:
    """The HUD settings this Mac has: launchctl values first, then MGT Launcher's own environment."""
    found = {}
    for key in METAL_HUD_KEYS:
        completed = subprocess.run(["/bin/launchctl", "getenv", key], capture_output=True, text=True, check=False)
        value = completed.stdout.strip() or os.environ.get(key, "").strip()
        if value:
            found[key] = value
    config = found.get("MTL_HUD_CONFIG_FILE")
    if config and not Path(config).expanduser().is_file():
        found.pop("MTL_HUD_CONFIG_FILE")
    return found


def is_dotnet_exe(exe: Path) -> bool:
    """Whether a PE file is a .NET program: its CLR runtime header (data directory 14) is present."""
    try:
        with open(exe, "rb") as file:
            header = file.read(4096)
        pe = int.from_bytes(header[0x3C:0x40], "little")
        if header[pe:pe + 4] != b"PE\0\0":
            return False
        optional = pe + 24
        magic = int.from_bytes(header[optional:optional + 2], "little")
        directories = optional + (96 if magic == 0x10B else 112)
        entry = directories + 14 * 8
        if magic not in (0x10B, 0x20B) or entry + 8 > len(header):
            return False
        return int.from_bytes(header[entry:entry + 4], "little") != 0 and int.from_bytes(header[entry + 4:entry + 8], "little") != 0
    except (OSError, ValueError):
        return False


# The Windows user inside every new Wine setup: C:\\users\\mgt, whatever the Mac user is called (like CrossOver's fixed
# "crossover"), so a setup works for any Mac user and on any Mac. Recorded per setup in .mgt-windows-user.
WINDOWS_USER = "mgt"
WINDOWS_USER_FILE = ".mgt-windows-user"
SAFE_WINDOWS_USER = re.compile(r"[A-Za-z0-9._-]{1,64}")


def windows_user(prefix: Path) -> str:
    """The Windows user of a Wine setup. A new setup gets "mgt". A setup made before the fixed user keeps the user its
    saves and registry are under: read once from its registry, then recorded in .mgt-windows-user."""
    record = prefix / WINDOWS_USER_FILE
    try:
        name = record.read_text(encoding="utf-8").strip()
        if SAFE_WINDOWS_USER.fullmatch(name):
            return name
    except OSError:
        pass
    if not (prefix / "system.reg").is_file():
        return WINDOWS_USER
    name = existing_windows_user(prefix)
    try:
        record.write_text(name + "\n", encoding="utf-8")
    except OSError:
        pass
    return name


def existing_windows_user(prefix: Path) -> str:
    """The user an existing setup was made with: its registry's profile path, else its only user folder, else the
    Mac user (what Wine used before the fixed user)."""
    try:
        text = (prefix / "system.reg").read_text(encoding="utf-8", errors="replace")
        for name in re.findall(r'"ProfileImagePath"="C:\\\\users\\\\([^"\\\\]+)"', text, re.IGNORECASE):
            if SAFE_WINDOWS_USER.fullmatch(name) and name.lower() not in ("public", "default"):
                return name
    except OSError:
        pass
    try:
        names = [entry.name for entry in (prefix / "drive_c/users").iterdir()
                 if entry.is_dir() and entry.name not in ("Public", "Default") and not entry.name.startswith(".")]
        if len(names) == 1 and SAFE_WINDOWS_USER.fullmatch(names[0]):
            return names[0]
    except OSError:
        pass
    name = os.environ.get("USER", "")
    return name if SAFE_WINDOWS_USER.fullmatch(name) else WINDOWS_USER


# The user folders Wine links to the Mac's own folders (saves in Documents stay where every launcher keeps them).
# Desktop is a real folder in new setups (as in CrossOver), so installers' shortcuts stay out of the Mac's Desktop.
MAC_USER_FOLDERS = {"Documents": "Documents", "Downloads": "Downloads", "Music": "Music", "Pictures": "Pictures",
                    "Videos": "Movies", "Templates": "Templates", "Desktop": "Desktop"}


def keep_setup_portable(prefix: Path, created: bool) -> None:
    """Run before every start in a setup. Links to the Mac's folders point at this Mac user's folders (a setup copied
    from another Mac or user keeps working); only links are changed, never a real folder. Drive letters Wine gave to
    disks that are gone (old disk images, unplugged drives) are removed; C: and Z: stay, and so does the letter of a
    store launcher's games drive: without its link Wine gives the letter to the next disk that is connected
    (hold_games_drive_letter: also while no games folder is chosen)."""
    user = prefix / "drive_c/users" / windows_user(prefix)
    home = Path(os.environ.get("HOME") or Path.home())
    if created:
        desktop = user / "Desktop"
        if desktop.is_symlink():
            desktop.unlink()
            desktop.mkdir(exist_ok=True)
    # A setup whose record says so (a profile's installer "setupVariables") keeps its documents to itself, for a second
    # install of a game beside the first: the Mac's Documents stay as they are, only the link to them goes.
    documents = user / "Documents"
    if os.environ.get("MGT_OWN_DOCUMENTS") == "1" and documents.is_symlink():
        documents.unlink()
        documents.mkdir(exist_ok=True)
    for name, mac_name in MAC_USER_FOLDERS.items():
        link = user / name
        target = home / mac_name
        if not link.is_symlink() or not target.is_dir():
            continue
        try:
            if os.readlink(link) != str(target):
                link.unlink()
                link.symlink_to(target)
        except OSError:
            pass
    devices = prefix / "dosdevices"
    try:
        entries = [entry for entry in devices.iterdir() if entry.is_symlink()
                   and re.fullmatch(r"[a-y]::?", entry.name.lower()) and entry.name[:1].lower() != "c"]
    except OSError:
        return
    games_drive = saved_games_drive_letter(prefix)
    # Drive letters for a folder under /Volumes that is gone; then a raw disk entry (x::) without its drive letter,
    # since disk numbers are reused by other disks.
    for entry in (entry for entry in entries if not entry.name.endswith("::")):
        if entry.name[:1].lower() == games_drive and not os.path.lexists(devices / (entry.name + ":")):
            continue
        try:
            target = os.readlink(entry)
            # Wine gives a letter only to a disk itself (/Volumes/<disk>). One that leads into a disk is a folder the
            # user chose, also in a setup from before its games drive's letter was saved: it waits for its disk.
            if os.path.dirname(target) == "/Volumes" and not os.path.exists(target):
                entry.unlink()
        except OSError:
            pass
    for entry in (entry for entry in entries if entry.name.endswith("::")):
        if not (devices / entry.name[:2]).is_symlink():
            try:
                entry.unlink()
            except OSError:
                pass
    hold_games_drive_letter(devices, games_drive)


def record_new_setup(prefix: Path, environment: dict, created: bool) -> None:
    """After wineboot: a new setup records its Windows user; then the setup's links and drive letters are checked."""
    if created and not (prefix / WINDOWS_USER_FILE).is_file():
        (prefix / WINDOWS_USER_FILE).write_text(environment.get("USER", WINDOWS_USER) + "\n", encoding="utf-8")
    keep_setup_portable(prefix, created)


def data_relative(path) -> str:
    """A path as saved in a file in the data folder: relative to it when inside it, else unchanged. The data folder is
    movable (a Finder move or copy, an import, another Mac): a full path into it is never saved."""
    path = Path(str(path))
    try:
        return str(path.relative_to(SUPPORT))
    except ValueError:
        return str(path)


def setup_key(prefix) -> str:
    """A setup in stamps: its path inside the MGT Launcher folder, so a moved or copied folder still matches."""
    return data_relative(prefix)


COMPUTER_NAME = "MGT-PC"
# The PC's maker and model (read by the Wine's ntdll): no real maker's, whose settings a game could turn on.
SYSTEM_MAKER = "MGT"
SYSTEM_MODEL = "MGT-PC"


def network_seed(identity: dict) -> str:
    """What this installation's network addresses are made from (read by the Wine's nsiproxy). It comes from a value
    Machine.json already has: a new required key there would make all its values new."""
    return hashlib.sha256(f"MGT network {identity['systemUUID']}".encode()).hexdigest()[:32]


def machine_identity() -> dict:
    """The one Windows machine MGT Launcher's setups are: kept in Machine.json in the MGT Launcher folder,
    so it moves with the data export and every setup on every Mac looks like the same PC. Made once; an existing
    shared 64-bit setup's MachineGuid is taken over, so new setups match it."""
    path = LIBRARY / "Machine.json"
    try:
        identity = json.loads(path.read_text(encoding="utf-8"))
        if all(identity.get(key) for key in ("machineGuid", "systemSerial", "systemUUID", "volumeSeed")):
            return identity
    except (OSError, ValueError):
        pass
    import secrets
    import uuid
    guid = ""
    try:
        reg = (SUPPORT / "Wine Setups/MGTShared64/system.reg").read_bytes().decode("latin-1")
        found = re.search(r'"MachineGuid"="([0-9a-fA-F-]{36})"', reg)
        guid = found.group(1) if found else ""
    except OSError:
        pass
    alphabet = "ABCDEFGHJKLMNPQRSTUVWXYZ0123456789"
    identity = {"machineGuid": guid or str(uuid.uuid4()),
                "systemSerial": "MGT" + "".join(secrets.choice(alphabet) for _ in range(9)),
                "systemUUID": str(uuid.uuid4()).upper(),
                "volumeSeed": secrets.token_hex(4).upper()}
    try:
        ensure_support()
        made(path.parent).joinpath(path.name).write_text(json.dumps(identity, indent=1), encoding="utf-8")
    except OSError:
        pass
    return identity


def apply_machine_guid(wine: Path, environment: dict) -> None:
    """A setup made before the shared machine identity takes MGT Launcher's MachineGuid at its next use,
    once, so every setup is the same PC. MGT_STABLE_MACHINE=0 leaves setups as they are."""
    if os.environ.get("MGT_STABLE_MACHINE", "1") == "0":
        return
    prefix = Path(environment["WINEPREFIX"])
    identity = machine_identity()
    try:
        registry = (prefix / "system.reg").read_bytes().decode("latin-1")
    except OSError:
        return
    current = re.search(r'"MachineGuid"="([^"]*)"', registry)
    seed = re.search(r'\[Software\\\\Wine\\\\MGT\][^\[]*?"VolumeSeed"="([^"]*)"', registry, re.S)
    network = re.search(r'\[Software\\\\Wine\\\\MGT\][^\[]*?"NetworkSeed"="([^"]*)"', registry, re.S)
    if (current and current.group(1).lower() == identity["machineGuid"].lower()
            and seed and seed.group(1) == identity["volumeSeed"]
            and network and network.group(1) == network_seed(identity)):
        return
    # One registry import for all values (one Wine start). VolumeSeed is read by our Wine patch 0057 (mountmgr),
    # NetworkSeed by nsiproxy: both can run as services, without the launcher's environment.
    reg = prefix / "drive_c/windows/temp/mgt-machine.reg"
    reg.parent.mkdir(parents=True, exist_ok=True)
    reg.write_text("REGEDIT4\r\n\r\n[HKEY_LOCAL_MACHINE\\Software\\Microsoft\\Cryptography]\r\n"
                   f'"MachineGuid"="{identity["machineGuid"]}"\r\n\r\n[HKEY_LOCAL_MACHINE\\Software\\Wine\\MGT]\r\n'
                   f'"VolumeSeed"="{identity["volumeSeed"]}"\r\n"NetworkSeed"="{network_seed(identity)}"\r\n',
                   encoding="utf-8")
    code = subprocess.run([str(wine), "regedit", "/S", "C:\\windows\\temp\\mgt-machine.reg"],
                          env=dict(environment, WINEDEBUG="-all"), check=False, stdout=subprocess.DEVNULL,
                          stderr=subprocess.DEVNULL, timeout=120).returncode
    reg.unlink(missing_ok=True)
    print(f"log Wine setup {prefix.name}: MGT Launcher's machine identity set "
          f"({'done' if code == 0 else f'regedit exited {code}'})", flush=True)


def mac_time_zone() -> str:
    """The Mac's time zone by name ("Europe/Paris"), from where /etc/localtime points; "" when it cannot be read."""
    try:
        name = os.readlink("/etc/localtime").partition("/zoneinfo/")[2]
    except OSError:
        return ""
    return name if name and (Path("/usr/share/zoneinfo") / name).is_file() else ""


# The lowest macOS Wine starts on. macOS 26.4's libSystem lacks the 4K-page spawn and the
# cross-architecture calls the loader needs, although the SDK marks them 26.0; 26.5 and later have them. The app's own
# minimum (build_app.sh MIN_MACOS) keeps it from opening below this; this is the engine's own check.
MIN_MACOS = (26, 5)


def macos_version() -> tuple:
    """This Mac's macOS as numbers ("26.4.1" -> (26, 4, 1)); () when it cannot be read."""
    return tuple(int(part) for part in re.findall(r"\d+", platform.mac_ver()[0])[:3])


def check_macos(version: tuple | None = None) -> None:
    """Stops every Wine start below MIN_MACOS with one line the app shows. An unreadable version does not stop it."""
    version = macos_version() if version is None else version
    if version and version < MIN_MACOS:
        raise ValueError(f"This macOS ({'.'.join(str(part) for part in version)}) is too old for Windows games: "
                         f"MGT Launcher needs macOS {'.'.join(str(part) for part in MIN_MACOS)} or later.")


@contextlib.contextmanager
def without_program_settings(prefix: Path):
    """For the time of Wine's own setup or update run, the setup's per-program settings (mgt-programs.conf) are out of
    the way. Wine applies that file to every program it starts, wineboot too, and wineboot copies every module it
    finds on its DLL path into the setup: with a translator's folder on a store launcher's path (CrossArchitecture
    for one of its games) an update put that translator's xtajit64.dll into system32, and no 64-bit program of the
    setup started any more. The file is put back in every case; one a cut-off run left aside is put back first."""
    conf = prefix / PROGRAM_SETTINGS_FILE
    aside = prefix / (PROGRAM_SETTINGS_FILE + ".aside")

    def back() -> None:
        try:
            if not aside.is_file():
                return
            if conf.is_file():
                aside.unlink()   # written again meanwhile: that one is newer
            else:
                os.replace(aside, conf)
        except OSError:
            pass

    back()
    try:
        if conf.is_file():
            os.replace(conf, aside)
    except OSError:
        pass
    try:
        yield
    finally:
        back()


def run_wineboot(wine: Path, environment: dict, flag: str, timeout: float | None = None, check: bool = False) -> int:
    """`wine wineboot <flag>` for making or updating a setup. Wine's output goes to Logs/wineboot-<setup>.log
    (overwritten each time), not to a pipe: wineboot leaves wineserver running with its output open, so a pipe would
    not end. When it does not end with 0, the session log gets how it ended and the file's last 20 lines. check: then
    raise as subprocess.run(check=True) does. A timeout raises subprocess.TimeoutExpired, as before. It runs with no
    driver or translator folder on the DLL path and without the setup's per-program settings: wineboot copies what
    it finds on that path into the setup."""
    environment = without_drivers(environment)
    prefix = Path(environment["WINEPREFIX"])
    log_file = LOGS / f"wineboot-{prefix.name}.log"
    try:
        LOGS.mkdir(parents=True, exist_ok=True)
        output = open(log_file, "w", encoding="utf-8", errors="replace")
    except OSError:
        output = None
    command = [str(wine), "wineboot", flag]
    try:
        with without_program_settings(prefix):
            code = subprocess.run(command, env=environment, check=False, stdin=subprocess.DEVNULL,
                                  stdout=output or subprocess.DEVNULL,
                                  stderr=subprocess.STDOUT if output else subprocess.DEVNULL, timeout=timeout).returncode
    finally:
        if output:
            output.close()
    if code != 0:
        report_wineboot_failure(flag, code, log_file if output else None)
        if check:
            raise subprocess.CalledProcessError(code, command)
    return code


def report_wineboot_failure(flag: str, code: int, log_file: Path | None) -> None:
    """How wineboot ended (an exit code, or a signal by name) and the last 20 lines Wine wrote, as log lines."""
    how = f"exit {code}"
    if code < 0:
        try:
            how = f"crashed ({signal.Signals(-code).name})"
        except ValueError:
            how = f"ended by signal {-code}"
    lines = []
    if log_file:
        try:
            lines = [line.rstrip() for line in log_file.read_text(encoding="utf-8", errors="replace").splitlines()
                     if line.strip()][-20:]
        except OSError:
            pass
    where = f"; Wine's output: {log_file}" if log_file else ""
    print(f"log wineboot {flag}: {how}{where}" + ("" if lines or not log_file else " (Wine wrote nothing)"), flush=True)
    for line in lines:
        print(f"log wineboot: {line[:300]}", flush=True)


def wine_environment(prefix: Path, icd: Path, frameworks: Path, kosmic: Path, wine_root: Path,
                     metal_hud: bool = False, msync: bool = False, icd_name: str = "vulkan-icd.json") -> dict:
    # Every Wine start comes through here: setups, installers, tools and games.
    check_macos()
    environment = os.environ.copy()
    # Windows programs see the Mac's own time zone.
    # Wine on macOS drops the zone's name (it expects /etc/localtime under /usr/share/zoneinfo) and takes the first
    # Windows zone with the same clock offset, another region's; with TZ set it looks the name up in its own table.
    # Set here, it holds for everything that starts Wine: making a setup, installers, tools and games, on every Wine.
    # A TZ that is already set is kept; a game's or group's own TZ, or MGT_KEEP_WINE_TIME_ZONE=1, wins in launch().
    if not environment.get("TZ"):
        zone = mac_time_zone()
        if zone:
            environment["TZ"] = zone
    for inherited in ("WINEPREFIX", "WINEDEBUG", "WINEDLLOVERRIDES", "WINEDLLPATH", "WINEDLLPATH_PREPEND",
                      "WINEMSYNC", "SikarugirAppWine11", "CX_FWD_COMPAT_GL_CTX"):
        environment.pop(inherited, None)
    environment["WINEPREFIX"] = str(prefix)
    # No "The Wine configuration ... is being updated" box when wineboot makes or updates a setup (Wine patch 0105): the
    # launcher shows its own progress. A Wine without 0105 ignores the variable.
    environment["MGT_QUIET_SETUP"] = "1"
    # Wine names the Windows user (C:\\users\\<name>) after USER: the setup's own user, never the Mac's.
    environment["USER"] = windows_user(prefix)
    environment["WINEBOOT_HIDE_DIALOG"] = "1"
    # Every Windows program by its own name ("Game.exe") in the Dock, Command-Tab and Force Quit (Wine patch mgt/0104):
    # links to the Wine's signed loader, made there by each start. A game's MGT_PROGRAM_NAMES=0 gives the loader's name.
    environment["MGT_PROGRAM_NAMES"] = str(made(CACHE) / PROGRAM_NAMES_FOLDER)
    # Windows processes run with 4K pages and the low 4 GB through the loader's cross-architecture
    # entitlement; our Wine starts its loader bundle that way by default.
    environment.pop("WINE_4K_PAGES", None)
    # KosmicKrisp's own log stays off unless a launch turns it on (see driver_log_environment).
    environment["KK_COMPAT_LOG"] = "0"
    if msync:
        environment["WINEMSYNC"] = "1"
    # Wine's built-in C++ runtime leaves DOOM jumping through a null pointer.
    # The Microsoft 2015–2022 x64 DLLs in the prefix have to win.
    # Note: Wine splits entries on ";" only, so this is one entry, "mscoree" with a value that means "off"
    # (the "=n" lines do nothing; not changed without a regression run). mscoree (.NET) is off except for .NET programs.
    # mshtml (Internet Explorer's engine) is Wine's own since 2026-12-06, with Wine Gecko in share/wine/gecko, as on
    # Windows and in CrossOver: res: links, web views, Game Explorer (EA's Dragon Age II stopped at 96 % without it).
    # A game's MGT_MSHTML=0 turns it off for that game.
    environment["WINEDLLOVERRIDES"] = ",".join((
        "mscoree=",
        "vcruntime140,vcruntime140_1,vcruntime140_threads=n",
        "msvcp140,msvcp140_1,msvcp140_2,msvcp140_atomic_wait,msvcp140_codecvt_ids=n",
        "concrt140,vcomp140,vcamp140,vccorlib140,mfc140u=n",
    ))
    spec = json.loads(icd.read_text(encoding="utf-8"))
    # A driver in the data folder (Drivers/) is named relative to this file, which is in the data folder too
    # (Cache/Vulkan drivers, two folders down): Vulkan reads a relative library path from the file's folder. One in the
    # app keeps its full path (not the data folder).
    library = data_relative(kosmic)
    spec["ICD"]["library_path"] = library if library.startswith("/") else "../../" + library
    # icd_name: a planned environment (launch(environment_out=...), per-program settings of a store launcher's
    # games) names its driver file after the driver, so it never replaces the running session's file.
    driver = made(VULKAN_DRIVERS) / icd_name
    if not (icd_name != "vulkan-icd.json" and driver.is_file() and driver.read_text(encoding="utf-8") == json.dumps(spec)):
        driver.write_text(json.dumps(spec), encoding="utf-8")
    environment["VK_DRIVER_FILES"] = str(driver)
    environment["VK_ICD_FILENAMES"] = str(driver)
    # The signed Wine loader finds its libraries (Vulkan loader, SDL2, FreeType) through its rpaths;
    # DYLD_* variables would be ignored by the hardened runtime anyway.
    environment["PATH"] = str(wine_root / "bin") + ":/usr/bin:/bin:/usr/sbin:/sbin"
    for key in ("DYLD_INSERT_LIBRARIES", "DYLD_FALLBACK_LIBRARY_PATH", "DYLD_LIBRARY_PATH"):
        environment.pop(key, None)
    # Video and audio decoders for winegstreamer: only the runtime's own, without a helper process, and no ORC
    # code generation inside Wine's loader.
    environment["GST_PLUGIN_SYSTEM_PATH_1_0"] = str(wine_root / "lib/gstreamer-1.0")
    environment["GST_REGISTRY_1_0"] = str(made(CACHE) / "gstreamer-registry.bin")
    environment["GST_REGISTRY_FORK"] = "no"
    environment["ORC_CODE"] = "backup"
    # The same Windows machine on every Mac and in every setup (read by Wine patch 1081): computer
    # name, volume serials, SMBIOS serial and UUID. MGT_STABLE_MACHINE=0 gives the Mac's own values.
    if os.environ.get("MGT_STABLE_MACHINE", "1") != "0":
        identity = machine_identity()
        environment["WINE_MGT_COMPUTER_NAME"] = COMPUTER_NAME
        environment["WINE_MGT_VOLUME_SEED"] = identity["volumeSeed"]
        environment["WINE_MGT_SYSTEM_SERIAL"] = identity["systemSerial"]
        environment["WINE_MGT_SYSTEM_UUID"] = identity["systemUUID"]
        environment["WINE_MGT_SYSTEM_MAKER"] = SYSTEM_MAKER
        environment["WINE_MGT_SYSTEM_MODEL"] = SYSTEM_MODEL
        environment["WINE_MGT_NETWORK_SEED"] = network_seed(identity)
    else:
        # A setup keeps the network value in its registry: this turns it off for the session.
        environment["WINE_MGT_NETWORK_SEED"] = "0"
    # The HUD follows MGT Launcher's switch, not whatever MGT Launcher inherited.
    for key in ("MTL_HUD_ENABLED", "METAL_HUD", "MGT_HUD_DRIVERS") + METAL_HUD_KEYS:
        environment.pop(key, None)
    if metal_hud:
        environment["MTL_HUD_ENABLED"] = "1"
        environment.update(metal_hud_settings())
    return environment


def shared_prefix(older: bool = False) -> Path:
    """The shared Wine setups: Wine Setups/MGTShared64 (64-bit games) and MGTShared32 (32-bit games)."""
    return SUPPORT / "Wine Setups" / ("MGTShared32" if older else "MGTShared64")


def der_oid(dotted: str) -> bytes:
    numbers = [int(part) for part in dotted.split(".")]
    body = bytearray([numbers[0] * 40 + numbers[1]])
    for number in numbers[2:]:
        chunk = [number & 0x7F]
        number >>= 7
        while number:
            chunk.append(number & 0x7F | 0x80)
            number >>= 7
        body += bytes(reversed(chunk))
    return bytes([0x06, len(body)]) + bytes(body)


def windows_root_blob(certificate: bytes, uses: list[str]) -> bytes:
    """A root as Wine keeps it in the registry: its SHA-1 (property 3), the uses it is trusted for (property 9, as
    Microsoft's root list gives them) and the certificate (property 0x20)."""
    blob = struct.pack("<III", 3, 1, 20) + hashlib.sha1(certificate).digest()
    if uses:
        items = b"".join(der_oid(use) for use in uses)
        usage = bytes([0x30, len(items)]) + items
        blob += struct.pack("<III", 9, 1, len(usage)) + usage
    return blob + struct.pack("<III", 0x20, 1, len(certificate)) + certificate


def ensure_windows_roots(wine: Path, environment: dict) -> None:
    """Root certificates Windows trusts for code signing and timestamps that the Mac has dropped (the app's
    certs/windows-roots, from Microsoft's own root list: app/scripts/windows_roots.py). Wine fills a setup's root list
    from the Mac's, so a program that checks a signature made under one of them (EA's installers of older games) fails
    where Windows passes. Only missing ones are added, each limited to the uses Microsoft's list gives it (as on
    Windows; not the dates it gives some); a root is never removed or changed. Nothing missing: no Wine start. MGT_WINDOWS_ROOTS=0 leaves setups as they are."""
    if os.environ.get("MGT_WINDOWS_ROOTS", "1") == "0":
        return
    folder = (resources_root() or ROOT.parent / "resources") / "certs/windows-roots"
    prefix = Path(environment["WINEPREFIX"])
    try:
        listed = json.loads((folder / "roots.json").read_text())
        registry = (prefix / "system.reg").read_bytes().decode("latin-1")
    except (OSError, ValueError):
        return
    present = {sha1.lower() for sha1 in
               re.findall(r"SystemCertificates\\\\Root\\\\Certificates\\\\([0-9A-Fa-f]{40})\]", registry)}
    lines = ["REGEDIT4", ""]
    added = 0
    for sha1, info in sorted(listed.items()):
        if sha1 in present:
            continue
        try:
            certificate = (folder / f"{sha1}.crt").read_bytes()
        except OSError:
            continue
        if hashlib.sha1(certificate).hexdigest() != sha1:
            continue
        uses = [use for use in info.get("uses", []) if re.fullmatch(r"[0-9]+(\.[0-9]+)+", use)]
        data = ",".join(f"{byte:02x}" for byte in windows_root_blob(certificate, uses))
        wrapped = ",\\\r\n  ".join(data[i:i + 75].strip(",") for i in range(0, len(data), 75))
        lines += [f"[HKEY_LOCAL_MACHINE\\Software\\Microsoft\\SystemCertificates\\Root\\Certificates\\{sha1.upper()}]",
                  f'"Blob"=hex:{wrapped}', ""]
        added += 1
    if not added:
        return
    reg = prefix / "drive_c/windows/temp/mgt-roots.reg"
    reg.parent.mkdir(parents=True, exist_ok=True)
    reg.write_text("\r\n".join(lines) + "\r\n", encoding="utf-8")
    code = subprocess.run([str(wine), "regedit", "/S", "C:\\windows\\temp\\mgt-roots.reg"],
                          env=dict(environment, WINEDEBUG="-all"), check=False, stdout=subprocess.DEVNULL,
                          stderr=subprocess.DEVNULL, timeout=120).returncode
    reg.unlink(missing_ok=True)
    print(f"log Wine setup {prefix.name}: {added} Windows root certificates added "
          f"({'done' if code == 0 else f'regedit exited {code}'})", flush=True)


MSHTML_HANDLER = re.compile(r"^\[Software\\\\Classes\\\\PROTOCOLS\\\\Handler\\\\res\]", re.IGNORECASE | re.MULTILINE)


def ensure_mshtml(wine: Path, environment: dict) -> None:
    """Wine's mshtml registers its link handlers (res:, about:, javascript:, mailto:, …) when Wine makes a setup.
    Setups made while the app kept mshtml off (before 2026-12-06) lack them, so a game's res: link fails: Game
    Explorer could not read a game's description and EA's Dragon Age II stopped at 96 %. Once
    per setup, Wine's own regsvr32 registers mshtml, 64-bit and, where there is one, 32-bit: what Wine does when it
    makes a setup. A setup that has the res: handler is left as it is (no Wine start)."""
    prefix = Path(environment["WINEPREFIX"])
    def registered() -> bool:
        try:
            return bool(MSHTML_HANDLER.search((prefix / "system.reg").read_bytes().decode("latin-1")))
        except OSError:
            return True   # nothing to read: leave it
    if registered():
        return
    env = dict(environment, WINEDEBUG="-all")
    env["WINEDLLOVERRIDES"] = env.get("WINEDLLOVERRIDES", "") + ";mshtml=b"
    programs = ["regsvr32"]
    if (prefix / "drive_c/windows/syswow64/regsvr32.exe").is_file():
        programs.append("C:\\windows\\syswow64\\regsvr32.exe")
    codes = []
    for program in programs:
        try:
            codes.append(subprocess.run([str(wine), program, "/s", "mshtml.dll"], env=env, check=False,
                                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=120).returncode)
        except subprocess.TimeoutExpired:
            codes.append("timeout")
    # Wine writes the registry file a moment after the last program ends: the next start checks it again.
    print(f"log Wine setup {prefix.name}: Internet Explorer's engine (mshtml) registered (regsvr32 exit codes "
          f"{', '.join(str(code) for code in codes)})", flush=True)


def ensure_prefix(wine: Path, environment: dict, plain: bool = False, kind: str = "64") -> None:
    """Creates the prefix when needed. A Plain Wine setup gets nothing added: no Microsoft C++ runtime, no font links.
    `kind` ("64" or "32"): which shipped runtimes a setup created here gets."""
    environment = without_drivers(environment)
    prefix = Path(environment["WINEPREFIX"])
    prefix.mkdir(parents=True, exist_ok=True)
    system32 = prefix / "drive_c/windows/system32"
    if not ((prefix / "system.reg").is_file() and system32.is_dir() and any(system32.iterdir())):
        print("status Creating the Wine setup (only the first time, a few minutes)", flush=True)
        run_wineboot(wine, environment, "--init", check=True)
        created = True
    else:
        created = False
        update_setup_first(wine, environment)
        own_translator_files(prefix, wine.parent.parent)
    record_new_setup(prefix, environment, created)
    if not created:
        apply_machine_guid(wine, environment)
    if plain:
        return
    ensure_windows_roots(wine, environment)
    ensure_mshtml(wine, environment)
    if created and bundled_runtimes() is not None:
        # A setup a game's first start creates (Welcome skipped) gets the shipped runtimes like one made in advance.
        print("status Installing Windows runtimes (only the first time)", flush=True)
        pending = pending_bundled_runtimes(prefix, kind=kind)
        pending += x64_registration_items(prefix, with_runtime=any("registration" in item for item in pending))
        install_runtimes_session(wine, environment, pending,
                                 lambda item: print(f"status {RUNTIME_GROUPS.get(item.get('group', ''), 'Installing runtimes')} "
                                                    "(only the first time)…", flush=True),
                                 lambda line: print(f"log {line}", flush=True),
                                 first_commands=['reg add "HKLM\\Software\\Microsoft\\Cryptography" /v MachineGuid '
                                                 f'/t REG_SZ /d {machine_identity()["machineGuid"]} /f /reg:64',
                                                 'reg add "HKLM\\Software\\Wine\\MGT" /v VolumeSeed /t REG_SZ '
                                                 f'/d {machine_identity()["volumeSeed"]} /f /reg:64',
                                                 'reg add "HKLM\\Software\\Wine\\MGT" /v NetworkSeed /t REG_SZ '
                                                 f'/d {network_seed(machine_identity())} /f /reg:64'])
    ensure_microsoft_crt(wine, environment)
    ensure_x64_runtime_registration(wine, environment)
    ensure_windows_fonts(prefix)


WINDOWS_VERSIONS = {"winxp": "Windows XP", "win7": "Windows 7", "win81": "Windows 8.1", "win10": "Windows 10",
                    "win11": "Windows 11"}


APP_VERSION_MARK = "MGTWindowsPC"


def app_windows_version_state(prefix: Path, exe_name: str) -> tuple[str, bool]:
    """The Windows version Wine reports to one program (HKCU\\Software\\Wine\\AppDefaults\\<exe>\\Version, read from
    user.reg) and whether a Windows PC of the launcher wrote it (its MGTWindowsPC value)."""
    try:
        text = (prefix / "user.reg").read_text(encoding="utf-8", errors="replace")
    except OSError:
        return "", False
    header = ("[software\\\\wine\\\\appdefaults\\\\" + exe_name.lower() + "]")
    version, ours, inside = "", False, False
    for line in text.splitlines():
        if line.startswith("["):
            inside = line.lower().split("]")[0] + "]" == header
            continue
        if inside:
            if line.lower().startswith('"version"='):
                version = line.split("=", 1)[1].strip().strip('"')
            elif line.startswith(f'"{APP_VERSION_MARK}"='):
                ours = True
    return version, ours


def set_app_windows_version(wine: Path, environment: dict, exe_name: str, version: str, note) -> None:
    """A Windows PC's Windows version for one program only (Wine's per-program AppDefaults), so the shared setup and
    other games keep theirs. Written only when it changes; taken out again when the PC says "the setup's" and the
    value is one a Windows PC wrote. Two games with the same .exe name in one setup share it."""
    if version and version not in WINDOWS_VERSIONS:
        return
    prefix = Path(environment["WINEPREFIX"])
    current, ours = app_windows_version_state(prefix, exe_name)
    if version and current == version and ours:
        return
    if not version and not ours:
        return
    key = f"HKEY_CURRENT_USER\\Software\\Wine\\AppDefaults\\{exe_name}"
    values = (f'"Version"="{version}"\r\n"{APP_VERSION_MARK}"="1"' if version
              else f'"Version"=-\r\n"{APP_VERSION_MARK}"=-')
    reg = prefix / "drive_c/windows/temp/mgt-app-version.reg"
    reg.parent.mkdir(parents=True, exist_ok=True)
    reg.write_text(f"Windows Registry Editor Version 5.00\r\n\r\n[{key}]\r\n{values}\r\n", encoding="utf-8")
    code = subprocess.run([str(wine), "regedit", "/S", "C:\\windows\\temp\\mgt-app-version.reg"], env=environment,
                          check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=120).returncode
    reg.unlink(missing_ok=True)
    what = f"{WINDOWS_VERSIONS[version]} for {exe_name} (Windows PC)" if version else f"{exe_name} back to the setup's Windows version"
    note(what if code == 0 else f"Windows version for {exe_name} not set: regedit exited {code}")


def set_windows_version(wine: Path, environment: dict, version: str, note) -> None:
    """The Windows version a custom Wine setup reports. Written once, and again only when the user changes it
    (recorded as WindowsVersion in .mgt-runtimes.json, which the 32-bit runtimes step also reads)."""
    if version not in WINDOWS_VERSIONS:
        return
    prefix = Path(environment["WINEPREFIX"])
    state = installed_runtimes(prefix)
    if state.get("WindowsVersion") == version:
        return
    code = subprocess.run([str(wine), "winecfg", "-v", version], env=environment, check=False,
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=120).returncode
    note(f"Windows version: {WINDOWS_VERSIONS[version]}" if code == 0 else f"Windows version not set: winecfg exited {code}")
    if code == 0:
        state = installed_runtimes(prefix)
        state["WindowsVersion"] = version
        (prefix / ".mgt-runtimes.json").write_text(json.dumps(state, indent=1), encoding="utf-8")


DEFAULT_X64_EMULATOR = "libarm64ecfex.dll"


def setup_x64_emulator(prefix: Path) -> str:
    """The x64 emulator a Wine setup names (HKLM\\Software\\Microsoft\\Wow64\\amd64, read from system.reg): Wine's
    ARM64EC loader maps C:\\windows\\system32\\<that name>. "" when the setup has no such value yet."""
    try:
        text = (prefix / "system.reg").read_text(encoding="utf-8", errors="replace")
    except OSError:
        return ""
    found = re.search(r'^\[Software\\\\Microsoft\\\\Wow64\\\\amd64\][^\n]*\n(?:[^\n\[]*\n)*?@="([^"]*)"', text, re.M)
    return found.group(1) if found else ""


def apply_setup_fex(wine: Path, environment: dict, prefix: Path, wine_root: Path, choice: str, note) -> None:
    """A game's own x64 emulator in its own Wine setup (Kitten Space Agency):
    MGT_SETUP_FEX=<path of a libarm64ecfex-<name>.dll> with BASE.txt beside it (the sha256 of the libarm64ecfex.dll of
    the Wine it was built on, runtime/fex/ksa). When this launch's Wine has exactly that FEX, the file
    goes into the setup's system32 and the setup names it; otherwise (another Wine, a FEX update, the variable gone)
    the setup names the Wine's own FEX again. Nothing in the Wine changes; a setup that names the Wine's own FEX and
    has no MGT_SETUP_FEX is never touched."""
    wanted = ""  # the setup's own choice (xtajit64.dll on the one Wine, libarm64ecfex.dll in older setups: one file)
    if choice:
        dll = Path(choice)
        base = dll.with_name("BASE.txt")
        own = wine_root / "lib/wine/aarch64-windows" / DEFAULT_X64_EMULATOR
        if not dll.is_file() or not base.is_file() or not dll.name.startswith("libarm64ecfex-"):
            note(f"MGT_SETUP_FEX: {dll.name} or its BASE.txt is missing; the Wine's own FEX runs")
        elif not own.is_file() or hashlib.sha256(own.read_bytes()).hexdigest() != base.read_text().strip():
            note(f"MGT_SETUP_FEX: {dll.name} was built for another FEX than this Wine's; the Wine's own FEX runs")
        else:
            target = prefix / "drive_c/windows/system32" / dll.name
            if not target.is_file() or target.read_bytes() != dll.read_bytes():
                shutil.copyfile(dll, target)
                note(f"MGT_SETUP_FEX: {dll.name} put into the setup's system32")
            wanted = dll.name
    current = setup_x64_emulator(prefix)
    ours = current.lower().startswith("libarm64ecfex-")
    if not wanted:
        if not ours:
            if choice:
                note(f"x64 emulator: {current or 'unset'} (the Wine's own)")
            return
        # Back to the Wine's own FEX, under the name the Wine's own setups use
        own_dir = wine_root / "lib/wine/aarch64-windows"
        wanted = "xtajit64.dll" if (own_dir / "xtajit64.dll").is_file() else DEFAULT_X64_EMULATOR
    if current == wanted:
        note(f"x64 emulator: {wanted}")
        return
    code = subprocess.run([str(wine), "reg", "add", "HKLM\\Software\\Microsoft\\Wow64\\amd64", "/ve", "/t", "REG_SZ",
                           "/d", wanted, "/f", "/reg:64"], env=environment, check=False,
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60).returncode
    note(f"x64 emulator: {wanted} (was {current or 'unset'})" if code == 0 else f"x64 emulator not set to {wanted}: reg exited {code}")


# Windows font file -> macOS font. Some programs open C:\windows\Fonts\arial.ttf by name, which Wine's
# search of the Mac's fonts doesn't answer. Links to this Mac's own fonts, so nothing is copied or bundled.
MAC_FONTS_FOLDER = Path("/System/Library/Fonts/Supplemental")
WINDOWS_FONTS = {
    "arial.ttf": "Arial", "arialbd.ttf": "Arial Bold", "ariali.ttf": "Arial Italic", "arialbi.ttf": "Arial Bold Italic",
    "ariblk.ttf": "Arial Black", "arialn.ttf": "Arial Narrow", "arialnb.ttf": "Arial Narrow Bold",
    "arialni.ttf": "Arial Narrow Italic", "arialnbi.ttf": "Arial Narrow Bold Italic",
    "times.ttf": "Times New Roman", "timesbd.ttf": "Times New Roman Bold", "timesi.ttf": "Times New Roman Italic",
    "timesbi.ttf": "Times New Roman Bold Italic",
    "cour.ttf": "Courier New", "courbd.ttf": "Courier New Bold", "couri.ttf": "Courier New Italic",
    "courbi.ttf": "Courier New Bold Italic",
    "verdana.ttf": "Verdana", "verdanab.ttf": "Verdana Bold", "verdanai.ttf": "Verdana Italic",
    "verdanaz.ttf": "Verdana Bold Italic",
    "georgia.ttf": "Georgia", "georgiab.ttf": "Georgia Bold", "georgiai.ttf": "Georgia Italic",
    "georgiaz.ttf": "Georgia Bold Italic",
    "trebuc.ttf": "Trebuchet MS", "trebucbd.ttf": "Trebuchet MS Bold", "trebucit.ttf": "Trebuchet MS Italic",
    "trebucbi.ttf": "Trebuchet MS Bold Italic",
    "comic.ttf": "Comic Sans MS", "comicbd.ttf": "Comic Sans MS Bold", "impact.ttf": "Impact",
    "micross.ttf": "Microsoft Sans Serif",
}


def ensure_windows_fonts(prefix: Path) -> None:
    """Links the common Windows fonts this prefix lacks. A font already there is left alone."""
    folder = prefix / "drive_c/windows/Fonts"
    folder.mkdir(parents=True, exist_ok=True)
    for name, mac_name in WINDOWS_FONTS.items():
        source = MAC_FONTS_FOLDER / f"{mac_name}.ttf"
        target = folder / name
        if source.is_file() and not os.path.lexists(target):
            target.symlink_to(source)


# Wine keeps these on raw HID. DOOM reads XInput, and the SDL mapping is what
# presents a pad as an XInput gamepad. Xbox pads already take that path.
SONY_GAMEPADS = (
    "054c/0ce6",  # DualSense
    "054c/0df2",  # DualSense Edge
    "054c/05c4",  # DualShock 4
    "054c/09cc",  # DualShock 4
    "054c/0ba0",  # DualShock 4 wireless adaptor
)


CRT_URL = "https://aka.ms/vs/17/release/vc_redist.x64.exe"


def microsoft_crt_present(prefix: Path) -> bool:
    system32 = prefix / "drive_c/windows/system32"
    runtime = system32 / "vcruntime140.dll"
    extra = system32 / "vcruntime140_1.dll"
    if not runtime.is_file() or not extra.is_file() or extra.stat().st_size < 20000:
        return False
    return b"Wine builtin DLL" not in runtime.read_bytes()


def packed_guid(guid: str) -> str:
    """A GUID as Windows Installer names its registry keys ({36F68A90-239C-34DF-B58C-...} -> 09A86F63C932FD435BC8...)."""
    parts = guid.strip("{}").upper().split("-")
    tail = parts[3] + parts[4]
    return parts[0][::-1] + parts[1][::-1] + parts[2][::-1] + "".join(tail[i + 1] + tail[i] for i in range(0, len(tail), 2))


def x64_registration_items(prefix: Path, with_runtime: bool = False) -> list:
    """The shipped x64 Visual C++ MSIs this setup still has to run to register the x64 runtime (redist.json,
    `registration`). On ARM64, Visual C++'s x64 bundle installs only its ARM64 package (ARM64X DLLs serve x64 programs
    too) and registers no x64 runtime, so programs that ask Windows Installer for it (EA app at every start,
    installers) run their own installer again. These MSIs copy no files on ARM64 and only register. Nothing when
    the Microsoft runtime isn't there (unless `with_runtime`: it is installed in the same session), when the
    registration is there, or when this version was already tried."""
    bundle = bundled_runtimes()
    runtime = next((item for item in bundle[1] if "registration" in item), None) if bundle else None
    if runtime is None or not (with_runtime or microsoft_crt_present(prefix)):
        return []
    try:
        registry = (prefix / "system.reg").read_bytes().decode("latin-1")
    except OSError:
        registry = ""
    tried = installed_runtimes(prefix).get("bundledInfo", {})
    items = []
    for msi, upgrade_code in runtime["registration"]["msis"].items():
        item_id = f"{runtime['id']}-registration-{Path(msi).stem}"
        if f"\\\\UpgradeCodes\\\\{packed_guid(upgrade_code)}]" in registry \
                or tried.get(item_id, {}).get("version") == runtime.get("version"):
            continue
        items.append({"id": item_id, "title": f"{runtime['title']} registration ({Path(msi).stem})",
                      "version": runtime.get("version", ""), "group": "vc", "seconds": 3,
                      "extract_dir": runtime["registration"]["dir"], "msi": True,
                      "msi_name": f"{Path(msi).stem}\\{msi}", "args": ["/qn", "VSEXTUI=1"]})
    return items


def ensure_x64_runtime_registration(wine: Path, environment: dict) -> None:
    """Runs the x64 registration MSIs (x64_registration_items) once in an existing setup. Only while no Wine session
    is open in it: the runtime session waits for every program of the setup to end."""
    prefix = Path(environment["WINEPREFIX"])
    items = x64_registration_items(prefix)
    if not items:
        return
    try:
        if wineserver_socket(prefix).exists():
            return
    except OSError:
        return
    print("status Registering Visual C++ (only the first time)…", flush=True)
    install_runtimes_session(wine, environment, items, lambda item: None, lambda line: print(f"log {line}", flush=True))


def ensure_microsoft_crt(wine: Path, environment: dict) -> None:
    """Install the Microsoft x64 C++ runtime into this prefix.

    Wine ships its own vcruntime140.dll. DOOM (2016) crashes a few seconds
    after launch when that builtin is used. The official redistributable is
    downloaded from Microsoft and is not part of the app.
    """
    prefix = Path(environment["WINEPREFIX"])
    if microsoft_crt_present(prefix):
        return
    bundle = bundled_runtimes()
    shipped = [item for item in (bundle[1] if bundle else []) if item["id"] == "vc14-x64"]
    if shipped:
        # The shipped installer, in a session that runs it on Windows 10 (Visual C++ 14.5x refuses Windows 7) and
        # puts the setup's own Windows version back. A failure is logged; the game still starts (Wine's own runtime).
        install_runtimes_session(wine, environment, shipped, lambda item: None,
                                 lambda line: print(f"log {line}", flush=True))
        if not microsoft_crt_present(prefix):
            print("log Microsoft's Visual C++ runtime did not install; the game uses Wine's own", flush=True)
        return
    cache = CACHE / "Stores"
    cache.mkdir(parents=True, exist_ok=True)
    redist = cache / "vc_redist.x64.exe"
    if not redist.is_file() or redist.stat().st_size < 1_000_000:
        request = urllib.request.Request(CRT_URL, headers={"User-Agent": "MGT Launcher"})
        with urllib.request.urlopen(request, timeout=60) as response, redist.open("wb") as output:
            shutil.copyfileobj(response, output)
    quiet = environment.copy()
    quiet["WINEDEBUG"] = "-all"
    completed = subprocess.run(
        [str(wine), str(redist), "/install", "/quiet", "/norestart"],
        env=quiet, check=False, stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    if completed.returncode not in (0, 1638, 3010):
        raise ValueError(f"The Microsoft C++ runtime installer exited {completed.returncode}")
    system32 = prefix / "drive_c/windows/system32"
    cache_root = prefix / "drive_c/ProgramData/Package Cache"
    copied = 0
    with tempfile.TemporaryDirectory(prefix="doom-crt-") as folder:
        extracted = Path(folder)
        for cab in cache_root.rglob("cab1.cab"):
            subprocess.run(["bsdtar", "-xf", str(cab), "-C", str(extracted)], check=False)
        for path in extracted.rglob("*.dll_amd64"):
            name = path.name[: -len("_amd64")]
            if name.lower() == "ucrtbase.dll":
                continue
            shutil.copyfile(path, system32 / name)
            copied += 1
    if copied == 0 or not microsoft_crt_present(prefix):
        raise FileNotFoundError("The Microsoft C++ runtime did not install")


def map_playstation_pads(wine: Path, environment: dict, mark=None) -> None:
    prefix = Path(environment["WINEPREFIX"])
    stamp = prefix / ".controller-mapping"
    expected = "\n".join(SONY_GAMEPADS) + "\n"
    if stamp.is_file() and stamp.read_text(encoding="utf-8") == expected:
        if mark is not None:
            mark("controllers already mapped")
        return
    started = time.monotonic()
    lines = ["Windows Registry Editor Version 5.00", ""]
    for device in SONY_GAMEPADS:
        lines.append(f"[HKEY_LOCAL_MACHINE\\System\\CurrentControlSet\\Services\\winebus\\Devices\\{device}]")
        lines.append('"Hidraw"=dword:00000000')
        lines.append("")
    reg = prefix / "controller-mapping.reg"
    reg.write_text("\n".join(lines), encoding="utf-16")
    quiet = environment.copy()
    quiet["WINEDEBUG"] = "-all"
    completed = subprocess.run(
        [str(wine), "regedit", "/s", str(reg)],
        env=quiet, check=False, capture_output=True, text=True,
    )
    if completed.returncode == 0:
        stamp.write_text(expected, encoding="utf-8")
    elif mark is not None:
        detail = (completed.stderr or completed.stdout or "").strip()
        mark(f"controller mapping was not saved: {detail}")
    if mark is not None:
        mark(f"controllers mapped ({time.monotonic() - started:.2f}s)")


GOG_APP_ID = "1390579243"
GOGDL_VERSION = "v1.3.1"
GOGDL_FILES = {
    "arm64": ("gogdl_macos_arm64", "33a6d9b329c35f1caa7968009bf2f4f0a6f57cd00f749a4d2cb2204f3e794d2e"),
    "aarch64": ("gogdl_macos_arm64", "33a6d9b329c35f1caa7968009bf2f4f0a6f57cd00f749a4d2cb2204f3e794d2e"),
    "x86_64": ("gogdl_macos_x86_64", "9f78f5916141692704f9587e6519082abc2b12c5f8825548fe4d1dee1e46180c"),
}
GOG_PROGRESS = re.compile(r"= Progress:\s*([0-9.]+)")
GOG_ETA = re.compile(r"ETA:\s*([0-9:]+)")
GOG_DOWNLOADED = re.compile(r"= Downloaded:\s*([0-9.]+)\s*MiB")
GOG_SPEED = re.compile(r"Download\s+-\s*([0-9.]+)\s*MiB/s")


def ensure_gogdl() -> Path:
    name, digest = GOGDL_FILES.get(platform.machine(), GOGDL_FILES["arm64"])
    destination = TOOLS / name
    if destination.is_file() and hashlib.sha256(destination.read_bytes()).hexdigest() == digest:
        return destination
    print("status Downloading the GOG installer tool", flush=True)
    destination.parent.mkdir(parents=True, exist_ok=True)
    url = f"https://github.com/Heroic-Games-Launcher/heroic-gogdl/releases/download/{GOGDL_VERSION}/{name}"
    request = urllib.request.Request(url, headers={"User-Agent": "MGT Launcher"})
    partial = destination.with_suffix(".partial")
    with urllib.request.urlopen(request, timeout=60) as response, partial.open("wb") as output:
        shutil.copyfileobj(response, output)
    if hashlib.sha256(partial.read_bytes()).hexdigest() != digest:
        partial.unlink(missing_ok=True)
        raise ValueError("The GOG installer tool download did not match")
    partial.chmod(0o755)
    partial.replace(destination)
    return destination


def gog_auth(code: str) -> None:
    tool = ensure_gogdl()
    ensure_support()
    auth = made(GOG, private=True) / GOG_AUTH.name
    completed = subprocess.run(
        [str(tool), "--auth-config-path", str(auth), "auth", "--code", code],
        check=False, capture_output=True, text=True,
    )
    if completed.returncode != 0 or not auth.is_file():
        raise ValueError("GOG did not accept the sign-in")
    auth.chmod(0o600)
    print("status Signed in to GOG.", flush=True)


def gog_access_token() -> str:
    """A fresh GOG access token from gogdl (it refreshes the saved one). Never printed."""
    auth = made(GOG, private=True) / GOG_AUTH.name
    if not auth.is_file():
        raise FileNotFoundError("Not signed in to GOG")
    tool = ensure_gogdl()
    completed = subprocess.run([str(tool), "--auth-config-path", str(auth), "auth"],
                               capture_output=True, text=True, check=False)
    try:
        token = json.loads(completed.stdout or "null")["access_token"]
    except (ValueError, TypeError, KeyError):
        raise ValueError("GOG did not refresh the sign-in. Sign in again.")
    auth.chmod(0o600)
    return token


def gog_get(url: str, token: str):
    request = urllib.request.Request(url, headers={"User-Agent": "MGT Launcher", "Authorization": f"Bearer {token}"})
    with urllib.request.urlopen(request, timeout=30) as response:
        return json.load(response)


def gog_user() -> int:
    data = gog_get("https://embed.gog.com/userData.json", gog_access_token())
    print(f"gog-user {data.get('username') or 'GOG account'}", flush=True)
    return 0


def gog_library() -> int:
    """Owned GOG games as one JSON line: [{id, title, image, url, windows}]."""
    token = gog_access_token()
    games, page, pages = [], 1, 1
    while page <= pages and page <= 50:
        data = gog_get(f"https://embed.gog.com/account/getFilteredProducts?mediaType=1&page={page}", token)
        pages = int(data.get("totalPages") or 1)
        for product in data.get("products") or []:
            image = str(product.get("image") or "")
            games.append({
                "id": str(product.get("id")),
                "title": product.get("title") or "",
                "image": ("https:" + image + "_392.jpg") if image.startswith("//") else image,
                "url": "https://www.gog.com" + str(product.get("url") or ""),
                "windows": bool((product.get("worksOn") or {}).get("Windows", True)),
            })
        page += 1
    print("gog-library " + json.dumps(games), flush=True)
    return 0


def gog_download(folder: Path, game_id: str = GOG_APP_ID, title: str = "DOOM (2016)", mode: str = "download", with_dlc: bool = False) -> int:
    """mode "download" installs into a sub-folder of `folder`; "repair" verifies and "update" updates the game folder itself."""
    folder.mkdir(parents=True, exist_ok=True)
    auth = made(GOG, private=True) / GOG_AUTH.name
    if not auth.is_file():
        raise FileNotFoundError("Sign in to GOG before installing the game")
    tool = ensure_gogdl()
    action = {"download": "Downloading", "update": "Updating"}.get(mode, "Verifying")
    print(f"status {action} {title} from GOG", flush=True)
    command = [
        str(tool), "--auth-config-path", str(auth), mode, game_id,
        "--path", str(folder), "--platform", "windows", "--lang", "en-US",
    ] + ([] if with_dlc else ["--skip-dlcs"])
    process = subprocess.Popen(
        command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, start_new_session=True,
    )
    print(f"gog-pid {process.pid}", flush=True)

    def stop_download(_signum, _frame):
        try:
            os.killpg(process.pid, signal.SIGTERM)
        except ProcessLookupError:
            process.terminate()
        sys.exit(1)

    signal.signal(signal.SIGTERM, stop_download)
    reported = -1
    percent = 0.0
    downloaded = 0.0
    speed = 0.0
    eta = "-"
    assert process.stdout is not None
    for line in process.stdout:
        changed = False
        match = GOG_PROGRESS.search(line)
        if match:
            percent = float(match.group(1))
            found = GOG_ETA.search(line)
            if found:
                eta = found.group(1)
            changed = True
        found = GOG_DOWNLOADED.search(line)
        if found:
            downloaded = float(found.group(1))
            changed = True
        found = GOG_SPEED.search(line)
        if found:
            speed = float(found.group(1))
            changed = True
        if changed:
            print(f"gog-progress {percent:.2f} {downloaded:.2f} {speed:.2f} {eta}", flush=True)
            whole = int(percent)
            if whole != reported:
                reported = whole
                print(f"progress {whole}", flush=True)
            continue
        if "token" in line.lower():
            continue
        text = line.strip()
        if text:
            print(text, flush=True)
    return process.wait()


def gog_check_update(folder: Path, game_id: str) -> int:
    """Installed build (gogdl import, local files) against the newest public Windows build on GOG's default branch
    (GOG's public build list, no sign-in). One line: gog-update {"installed", "installedVersion", "latest",
    "latestVersion", "available"}."""
    tool = ensure_gogdl()
    result = subprocess.run([str(tool), "import", str(folder)], capture_output=True, text=True, timeout=60)
    try:
        installed = json.loads(result.stdout.strip().splitlines()[-1])
    except (ValueError, IndexError):
        raise RuntimeError("The installed GOG version could not be read from the game folder")
    request = urllib.request.Request(
        f"https://content-system.gog.com/products/{game_id}/os/windows/builds?generation=2",
        headers={"User-Agent": "MGT Launcher"})
    with urllib.request.urlopen(request, timeout=30) as response:
        builds = json.load(response).get("items") or []
    builds = [b for b in builds if b.get("public", True) and not b.get("branch")]
    if not builds:
        raise RuntimeError("GOG lists no public build for this game")
    latest = builds[0]
    have = str(installed.get("buildId") or "")
    print("gog-update " + json.dumps({
        "installed": have, "installedVersion": installed.get("versionName") or "",
        "latest": str(latest.get("build_id") or ""), "latestVersion": latest.get("version_name") or "",
        "available": bool(have) and have != str(latest.get("build_id") or ""),
    }), flush=True)
    return 0


def gog_save_sync(folder: Path, force: str | None) -> int:
    auth = made(GOG, private=True) / GOG_AUTH.name
    if not auth.is_file():
        raise FileNotFoundError("Sign in to GOG before syncing saves")
    if not folder.is_dir():
        raise FileNotFoundError("No DOOM save folder yet")
    for junk in folder.rglob(".DS_Store"):
        junk.unlink(missing_ok=True)
    tool = ensure_gogdl()
    stamp_path = made(GOG, private=True) / "save-sync.ts"
    timestamp = stamp_path.read_text(encoding="utf-8").strip() if stamp_path.is_file() else "0"
    if not timestamp:
        timestamp = "0"
    command = [
        str(tool), "--auth-config-path", str(auth), "save-sync", str(folder), GOG_APP_ID,
        "--os", "windows", "--ts", timestamp, "--name", "saveFolders",
    ]
    if force == "upload":
        command.append("--force-upload")
    elif force == "download":
        command.append("--force-download")
    print("status Syncing saves with GOG…", flush=True)
    completed = subprocess.run(command, capture_output=True, text=True)
    output = f"{completed.stderr or ''}\n{completed.stdout or ''}"
    for line in output.splitlines():
        text = line.strip()
        if not text or "token" in text.lower():
            continue
        if any(word in text for word in (
            "Uploading", "Downloading", "DELETING", "conflict", "Nothing", "No files", "error", "Error", "Done",
        )):
            print(f"log {text}", flush=True)
    failed = completed.returncode != 0 or any(
        phrase in output for phrase in ("There was an error", "Failed to commit", "Downloading file failed")
    )
    if failed:
        print("status GOG save sync failed.", flush=True)
        return completed.returncode or 1
    conflict = "Files in conflict" in output and force not in {"upload", "download"}
    if conflict:
        print("status The saves on this Mac and the cloud both changed.", flush=True)
        return 2
    new_ts = None
    for token in (completed.stdout or "").split():
        try:
            if float(token) > 1_000_000:
                new_ts = token
        except ValueError:
            continue
    if new_ts:
        stamp_path.write_text(new_ts + "\n", encoding="utf-8")
    uploaded = "Uploading files" in output or "No files in cloud, uploading" in output
    downloaded = "Downloading files" in output or "No files locally, downloading" in output
    if uploaded and downloaded:
        summary = "Saves were sent both ways."
    elif uploaded:
        summary = "Saves from this Mac were uploaded to GOG."
    elif downloaded:
        summary = "Saves from GOG were downloaded to this Mac."
    elif "Nothing to do" in output:
        summary = "Saves are already in sync."
    else:
        summary = "Save sync finished."
    if "DELETING LOCALLY" in output or "DELETING IN CLOUD" in output:
        summary += " Some files that existed on only one side were removed."
    print(f"status {summary}", flush=True)
    return 0


def fetch_latest_wine() -> tuple[str, str]:
    request = urllib.request.Request(WINE_RELEASE_API, headers={
        "Accept": "application/vnd.github+json",
        "User-Agent": "MGT Launcher",
    })
    with urllib.request.urlopen(request, timeout=30) as response:
        payload = json.load(response)
    tag = str(payload.get("tag_name") or "").strip().lstrip("vV")
    assets = payload.get("assets") or []
    match = next((asset for asset in assets
                  if str(asset.get("name") or "").startswith("wine-devel-")
                  and str(asset.get("name") or "").endswith("-osx64.tar.xz")), None)
    if match is None or not tag or not match.get("browser_download_url"):
        raise ValueError("The latest Wine release has no wine-devel macOS build")
    return tag, str(match["browser_download_url"])


def _wine_payload_skipped(relative: str) -> bool:
    path = relative.replace("\\", "/").strip("/")
    return (path == "share/wine/gecko" or path.startswith("share/wine/gecko/")
            or path == "share/wine/mono" or path.startswith("share/wine/mono/")
            or path.endswith("libMoltenVK.dylib")
            or path == "lib/wine/x86_64-unix/vulkan" or path.startswith("lib/wine/x86_64-unix/vulkan/"))


def _link_stays_inside(root: Path, link_path: Path, linkname: str) -> bool:
    if linkname.startswith("/"):
        return False
    normalized = os.path.normpath(str(link_path.parent / linkname))
    root_path = os.path.normpath(str(root))
    return normalized == root_path or normalized.startswith(root_path + os.sep)


def install_wine_archive(archive_path: Path, version: str, destination: Path | None = None) -> Path:
    destination = destination or INSTALLED_WINE
    staging = destination.with_name(destination.name + ".new")
    if staging.exists():
        shutil.rmtree(staging)
    staging.mkdir(parents=True)
    try:
        with tarfile.open(archive_path, "r:xz") as archive:
            root = ""
            for member in archive.getmembers():
                name = member.name.replace("\\", "/")
                if name.endswith("/bin/wine") or name.endswith("bin/wine"):
                    root = name[: -len("bin/wine")]
                    break
            if not root:
                raise ValueError("The Wine archive has no bin/wine")
            for member in archive.getmembers():
                name = member.name.replace("\\", "/")
                if not name.startswith(root):
                    continue
                relative = name[len(root):]
                if not relative or ".." in Path(relative).parts or _wine_payload_skipped(relative):
                    continue
                target = staging / relative
                if member.isdir():
                    target.mkdir(parents=True, exist_ok=True)
                    continue
                target.parent.mkdir(parents=True, exist_ok=True)
                if target.is_symlink() or target.exists():
                    target.unlink()
                if member.issym():
                    if _link_stays_inside(staging, target, member.linkname):
                        os.symlink(member.linkname, target)
                    continue
                if not member.isfile():
                    continue
                source = archive.extractfile(member)
                if source is None:
                    continue
                with source, target.open("wb") as output:
                    shutil.copyfileobj(source, output)
                os.chmod(target, member.mode & 0o777)
        if not (staging / "bin/wine").is_file() or not (staging / "bin/wineserver").is_file():
            raise ValueError("The Wine archive did not contain a usable build")
        previous = destination.with_name(destination.name + ".old")
        if previous.exists():
            shutil.rmtree(previous)
        if destination.exists():
            destination.rename(previous)
        staging.rename(destination)
        if previous.exists():
            shutil.rmtree(previous)
    except Exception:
        if staging.exists():
            shutil.rmtree(staging, ignore_errors=True)
        raise
    (destination.parent / "WINE_VERSION").write_text(version.lstrip("vV") + "\n", encoding="utf-8")
    return destination


def print_latest_wine() -> int:
    # Wine is updated with the app, so the latest is the bundled one.
    print(f"latest wine {wine_version_text()}", flush=True)
    print(f"installed wine {wine_version_text()}", flush=True)
    return 0


def wine_version_text() -> str:
    root = installed_wine()
    stamp = root / "VERSION" if root is not None else SUPPORT / "WINE_VERSION"
    if stamp.is_file():
        text = stamp.read_text(encoding="utf-8", errors="replace").strip()
        if text:
            return text
    return "unknown"


def download_wine(destination: Path | None = None) -> Path:
    raise FileNotFoundError("Wine is built into MGT Launcher and is not downloaded")
    tag, url = fetch_latest_wine()
    print(f"status Downloading Wine {tag}", flush=True)
    request = urllib.request.Request(url, headers={"User-Agent": "MGT Launcher"})
    with tempfile.TemporaryDirectory(prefix="doom-wine-") as folder:
        archive = Path(folder) / f"wine-devel-{tag}-osx64.tar.xz"
        with urllib.request.urlopen(request, timeout=60) as response, archive.open("wb") as output:
            total = int(response.headers.get("Content-Length") or 0)
            received = 0
            reported = -1
            while True:
                chunk = response.read(1 << 20)
                if not chunk:
                    break
                output.write(chunk)
                received += len(chunk)
                if total:
                    percent = received * 100 // total
                    if percent != reported:
                        reported = percent
                        print(f"progress {percent}", flush=True)
        print("status Installing Wine", flush=True)
        installed = install_wine_archive(archive, tag, destination)
    print(f"installed wine {tag}", flush=True)
    return installed


def kill_wine() -> None:
    wine_root = installed_wine()
    if wine_root is None:
        resources = resources_root()
        if resources is not None and (resources / "wine/bin/wine").is_file():
            wine_root = resources / "wine"
        elif (WINE_DIST / "bin/wine").is_file():
            wine_root = WINE_DIST
    if wine_root is None:
        print("status Wine is not installed", flush=True)
        return
    environment = os.environ.copy()
    environment["WINEPREFIX"] = str(shared_prefix())
    environment["PATH"] = str(wine_root / "bin") + ":/usr/bin:/bin:/usr/sbin:/sbin"
    subprocess.run([str(wine_root / "bin/wineserver"), "-k"], env=environment, check=False)
    print("status Wine processes stopped", flush=True)


def setup_wine(force: bool = False) -> str:
    wine_root = None if force else installed_wine()
    if wine_root is None:
        wine_root = download_wine()
    version = wine_version_text()
    icd, frameworks, kosmic = engine_parts()
    prefix = shared_prefix()
    environment = wine_environment(prefix, icd, frameworks, kosmic, wine_root)
    system32 = prefix / "drive_c/windows/system32"
    prefix_ready = (prefix / "system.reg").is_file() and system32.is_dir() and any(system32.iterdir())
    if not prefix_ready or not microsoft_crt_present(prefix):
        print("status Creating the Wine environment", flush=True)
    ensure_prefix(wine_root / "bin/wine", environment)
    print(f"ready {version}", flush=True)
    return version


def locate_game(path: Path) -> Path:
    path = path.expanduser().resolve()
    candidates = [path]
    if path.is_dir():
        candidates.extend(child for child in path.iterdir() if child.is_dir())
        if path.parent != path:
            candidates.append(path.parent)
    for folder in candidates:
        if (folder / EXE_NAME).is_file():
            return folder
    raise FileNotFoundError(f"No {EXE_NAME} in {path}")


DISPLAY_MODES = {"window": "0", "fullscreen": "1", "borderless": "2"}

# Command-line cvars for built-in games launched with --exe. "generic" adds nothing.
PROFILES = {
    "doometernal": {
        "display": lambda mode: ["+r_fullscreen", DISPLAY_MODES[mode]],
    },
    "wolfenstein2": {
        "display": lambda mode: ["+r_fullscreen", DISPLAY_MODES[mode]],
    },
}


def profile_arguments(profile: str, display: str | None) -> list[str]:
    """Only a Test Run passes a display mode; Play leaves the game's own setting alone."""
    spec = PROFILES.get(profile)
    if spec is None or display is None:
        return []
    return list(spec["display"](display))


def doom_arguments(display: str | None) -> list[str]:
    """DOOM (2016)'s own --game path uses +set cvars."""
    return [] if display is None else ["+set", "r_fullscreen", DISPLAY_MODES[display]]


# Direct3D and OpenGL backends. They sit next to Wine's own modules in the runtime and are selected
# per launch, so one game's choice never touches another game in the shared prefix.
MULLION_MODULES = "d3d10core,d3d11,d3d12,d3d12core,dxgi"
DXVK_MODULES = "d3d8,d3d9,d3d10core,d3d11,dxgi"
# Apple's D3DMetal (Game Porting Toolkit 4.0): 64-bit only, and it has no d3d10core of its own.
D3DMETAL_MODULES = "d3d10,d3d11,d3d12,d3d12core,dxgi"
# DLLs of ours in front of a graphics driver's, each for the games that need it: MGT_DLL_LAYERS=<dll>=<name>[;<dll>=<name>...]
# (a profile's or set by hand), with a name from this list or the full path of a folder with aarch64-windows/<dll>. The one
# variable for all of them: a new layer is a new name here. launch.py turns the names into the app's folders, our Wine loads
# them (patch mgt/0117). One layer for each DLL at a time: the first. A name works with its graphics only, else it is left out.
D3DMETAL_LAYER, SHARED_LAYER = ("d3dmetal",), ("mgt-dxmt", "d3dmetal")
DLL_LAYERS = {  # (DLL, name): (graphics, what it does)
    # drivers/d3dmetal/sizes: a game puts one image into the memory of another of the same pixel size (Ninja Gaiden 4).
    ("d3d12.dll", "sizes"): (D3DMETAL_LAYER, "one memory size for images of one kind"),
    # drivers/d3dmetal/blocks: shaders write a compressed texture's blocks (Flight Simulator 2024).
    ("d3d12.dll", "blocks"): (D3DMETAL_LAYER, "shaders may write compressed textures"),
    # drivers/d3dmetal/volumes: shaders ask a 3D texture's size and discard pixels, or write some of its slices (Flight
    # Simulator 2020). MGT_D3DMETAL_VOLUMES=shaders beside it: only the first of the two (the DLL reads it).
    ("d3d12.dll", "volumes"): (D3DMETAL_LAYER, "shaders on 3D textures corrected, and they may write some of the slices"),
    # drivers/d3dmetal/missing-query: a game begins a query D3DMetal did not make (World War Z above Detail Level Low).
    ("d3d11.dll", "missing-query"): (D3DMETAL_LAYER, "calls with a query that was not made are left out"),
    # drivers/d3dmetal/no-bridge: a game goes on with a Direct3D 11 to 12 bridge that could not be made (both METRO games of 2026).
    ("d3d11.dll", "no-bridge"): (D3DMETAL_LAYER, "the game's DLSS and FSR bridge, which D3DMetal cannot make, is left out"),
    # drivers/d3dmetal/keep-visible: a game goes full screen before its window is shown (Assassin's Creed Mirage); after Cmd-Tab
    # that window was minimised and hidden at once, and nothing brought it back.
    ("dxgi.dll", "keep-visible"): (D3DMETAL_LAYER, "the game's window stays visible when it leaves full screen"),
    # drivers/d3dmetal/card-cores: with an NVIDIA card shown, D3DMetal gives the Mac's GPU cores as the card's. A game that rates the
    # PC by them takes it for one below its minimum (Age of Empires IV: Low at 1280x720).
    ("nvapi64.dll", "card-cores"): (D3DMETAL_LAYER, "the NVIDIA card's own number of cores"),
    # drivers/layers/equal-depth (Resources/graphics/layers): a second pass misses pixels of its first (God of War's light
    # specks): "equal" depth checks become "greater or equal", with a tiny offset.
    ("d3d11.dll", "equal-depth"): (SHARED_LAYER, "equal depth checks: greater or equal, with a tiny offset"),
    # drivers/layers/refused-rays: with ray tracing on, a game also makes a path tracing shader Metal refuses, and hangs (The
    # Witcher 3). It has a Mac file of ours, so it is in our own folder, not in Apple's.
    ("d3d12.dll", "refused-rays"): (D3DMETAL_LAYER, "a ray tracing shader Metal refuses is left out"),
}
IN_OUR_FOLDER = ("equal-depth", "refused-rays")  # Resources/graphics/layers; the others: graphics/d3dmetal
# How three of them were turned on before (=1; =0: off). Still understood in a game's own settings; for nothing new.
OLD_LAYER_VARIABLES = {"MGT_D3DMETAL_SIZES": "sizes", "MGT_D3DMETAL_BLOCKS": "blocks", "MGT_D3DMETAL_VOLUMES": "volumes"}
# The DXMTs: "mgt-dxmt", MGT DXMT, the app's regular Direct3D driver beside D3DMetal (drivers/mgt-dxmt), and "dxmt", 3Shain's
# for comparisons or one from the Drivers folder (debug builds). They have the same modules as Mullion and read the same variables.
DXMTS = ("mgt-dxmt", "dxmt")
MULLIONS = ("mullion", "mullion-next")
# DLSS on Mullion (per game): NGX's core (DLSS on MetalFX's temporal upscaler) and NVAPI, from their own folder so other
# games never load them (NVAPI makes Steam's processes hang). The game is shown an NVIDIA RTX GPU, or it offers no DLSS.
DLSS_MODULES = "nvapi64,nvngx"
# A DXMT may have stand-ins for the libraries games ship for frame generation (Alloy's DXMT): NVIDIA's Streamline and AMD's
# FSR 3.1. Only with MGT_DXMT_FRAME_GENERATION=1 on the game: that Streamline has frame generation, Reflex and nothing else,
# so a game that reaches DLSS upscaling through Streamline would lose it.
DXMT_STAND_INS = ("sl.interposer", "amd_fidelityfx_dx12")
DLSS_GPU = 'dxgi.customVendorId=10de;dxgi.customDeviceId=2704;dxgi.customDeviceDesc="NVIDIA GeForce RTX 4080"'


def card_file() -> dict:
    """The graphics cards and what every place says about them (WindowsPCs/cards.json)."""
    root = resources_root() or ROOT.parent / "resources"
    try:
        return json.loads((root / "WindowsPCs/cards.json").read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}


def configured_card(text: str) -> dict:
    """The card a configuration list (MULLION_CONFIG, DXVK_CONFIG) shows: "vendor", "device" and "name", each only when
    it is set. Later items win, key by key; a ";" inside quotes is part of a value."""
    names = {"dxgi.customVendorId": "vendor", "dxgi.customDeviceId": "device", "dxgi.customDeviceDesc": "name"}
    card = {}
    for item in re.findall(r'(?:[^;"]|"[^"]*")+', text or ""):
        key, equals, value = item.partition("=")
        field = names.get(key.strip())
        value = value.strip().strip('"')
        if field and equals and value:
            card[field] = value if field == "name" else value.lower().removeprefix("0x")
    return card


def known_card(cards: list, shown: dict) -> dict | None:
    """The card of the list that `shown` (configured_card) is, None when it is not one whole card of the list."""
    return next((card for card in cards if card.get("device") and card["vendor"].lower() == shown.get("vendor")
                 and card["device"].lower() == shown.get("device")
                 and shown.get("name", card["name"]) == card["name"]), None)


def dlss_fits(extra_env: dict | None, graphics: str = "mullion") -> bool:
    """DLSS needs an NVIDIA RTX card: with none chosen it shows its own; a chosen RTX card is used. Any other chosen card
    (a Windows PC's, the profile's or the game's variables) stays, and DLSS stays off."""
    extra = extra_env or {}
    cards = card_file().get("cards", [])
    # D3DMetal reads no list: a card in Mullion's says nothing about it
    shown = {} if graphics == "d3dmetal" else configured_card(
        str(extra.get("DXMT_CONFIG" if graphics in DXMTS else "MULLION_CONFIG", "")))
    if not shown and extra.get("MGT_PC_CARD"):
        shown = next(({"vendor": card["vendor"].lower(), "name": card["name"]} for card in cards
                      if card["id"] == extra["MGT_PC_CARD"]), {})
    if not shown:
        return True
    if shown.get("vendor", "10de") != "10de":
        return False
    by_id = next((card["name"] for card in cards if card["vendor"].lower() == "10de"
                  and card.get("device", "").lower() == shown.get("device")), "")
    name = by_id or shown.get("name", "")
    return "RTX" in name if name or "device" in shown else True


def reads_identity(*files: Path) -> bool:
    """Whether every one of these modules reads the graphics card identity: seen in the module itself, so an older
    Wine, a trial driver or one without the change never gets half of it."""
    try:
        return all(b"MGT_GPU_IDENTITY" in file.read_bytes() for file in files)
    except OSError:
        return False


def graphics_identity(graphics: str, wine_root: Path, environment: dict, pc_card: str, pc_version: str,
                      note) -> str:
    """The graphics card every place of the setup shows to this program, in the format of Wine's win32u (sysparams.c),
    or "none" for what each layer shows by itself. First match wins: a card in the program's variables (the profile's,
    its own, DLSS's, and on these graphics a Windows PC's), its Windows PC's card, the default card."""
    if environment.get("MGT_PC_IDENTITY") == "0":
        return "none"
    wine = wine_root / "lib/wine"
    modules = [wine / "aarch64-unix/win32u.so", wine / "aarch64-windows/wined3d.dll"]
    config = ""
    if graphics in MULLIONS:
        # "mullion-next": a Mullion from a drivers folder (--modules-root); it shows the card only if its DXGI reads it
        modules.append(mullion_folder(graphics, wine_root) / "aarch64-windows/dxgi.dll")
        config = environment.get("MULLION_CONFIG", "")
    elif graphics in DXMTS:
        # MGT DXMT reads it, 3Shain's does not. With DLSS on, a chosen card (dlss_fits: an RTX one) wins over
        # DLSS's own
        modules.append(mullion_folder(graphics, wine_root) / "aarch64-windows/dxgi.dll")
        config = environment.get("DXMT_CONFIG", "")
        if config == DLSS_GPU and pc_card:
            config = ""
    elif graphics == "mtld3d":
        modules.append(mtld3d_folder(graphics, wine_root) / "aarch64-windows/d3d9.dll")
        spoof = re.findall(r"adapter\.spoof\s*=\s*(\w+)", environment.get("MTLD3D_CONFIG", ""))
        if spoof and spoof[-1].lower() != "none":
            note("the game's own graphics card setting is used, nothing else follows it")
            return "none"
    elif graphics == "vulkan" and environment.get("IDM_VENDOR", "").lower().removeprefix("0x") == "10de":
        # a Vulkan driver showing NVIDIA's card for DLSS (vulkan_dlss_environment): the setup shows the same one, and
        # Wine names the Vulkan device after the setup's card (win32u, by its UUID)
        config = DLSS_GPU
    elif graphics == "d3dmetal":
        # It takes the card from variables of its own (d3dmetal_card), made from what this function returns. With DLSS on
        # and no card chosen it is DLSS's own, as on Mullion.
        config = DLSS_GPU if environment.get("D3DM_ENABLE_METALFX") == "1" and not pc_card else ""
    elif graphics != "wined3d":
        return "none"
    if not reads_identity(*modules):
        return "none"

    data = card_file()
    rules, cards = data.get("identity", {}), data.get("cards", [])
    shown = configured_card(config)
    if shown:
        card = known_card(cards, shown)
        if card is None:
            note("the graphics card in the settings is not a whole card of the list, nothing else follows it")
            return "none"
    else:
        wanted = pc_card or rules.get("default", "")
        card = next((item for item in cards if item["id"] == wanted), None)
    maker = rules.get("makers", {}).get(card["vendor"].lower()) if card else None
    if not card or not card.get("device") or not maker:
        return "none"
    version = maker["driverVersion"]
    if pc_version and card["id"] == (pc_card or rules.get("default")):
        parts = pc_version.split(".")
        if (len(parts) == 4 and all(re.fullmatch(r"[0-9]{1,5}", part) and int(part) <= 65535 for part in parts)
                and any(part != "65535" for part in parts)):
            version = ".".join(str(int(part)) for part in parts)
        else:
            note(f"the driver version {pc_version} is not one, the card's own is used")
    text = "|".join(("1", card["vendor"].lower(), card["device"].lower(), card.get("subsystem", "00000000"),
                     card.get("revision", "00"), version, rules["driverDate"], maker["direct3D9File"],
                     maker["provider"], card["name"]))
    note(f"{card['name']} ({card['vendor']}:{card['device']}), driver {version}")
    return text


def mac_gpu_name() -> str:
    """This Mac's GPU as Metal names it: on Apple silicon the chip's name."""
    try:
        return subprocess.run(["sysctl", "-n", "machdep.cpu.brand_string"], capture_output=True, text=True).stdout.strip() or "Apple GPU"
    except OSError:
        return "Apple GPU"


def d3dmetal_card(environment: dict, pc_card: str = "", note=lambda text: None) -> None:
    """D3DMetal's own card variables, from the card every other place of the setup shows (graphics_identity's text), so a
    game never sees two cards. Variables the game has itself stay. "none" leaves D3DMetal its own card, except with DLSS
    on: a game offers DLSS only with an NVIDIA card. `pc_card`: a Windows PC's card; the Mac's GPU (keepsMacName) has no
    device number, so no other place shows it, but D3DMetal can: as Apple's, the same as MGT DXMT does."""
    parts = environment.get("MGT_GPU_IDENTITY", "").split("|")
    if len(parts) == 10 and parts[0] == "1":
        vendor, device, name = parts[1], parts[2], parts[9]
    elif environment.get("D3DM_ENABLE_METALFX") == "1":
        card = configured_card(DLSS_GPU)
        vendor, device, name = card["vendor"], card["device"], card["name"]
    elif environment.get("MGT_PC_IDENTITY") != "0" and (card := next(
            (item for item in card_file().get("cards", []) if item["id"] == pc_card and item.get("keepsMacName")), None)):
        vendor, device, name = card["vendor"], "0", mac_gpu_name()
        note(f"{name} ({vendor}), this Mac's GPU")
    else:
        return
    environment.setdefault("D3DM_VENDOR_ID", f"0x{vendor}")
    environment.setdefault("D3DM_DEVICE_ID", f"0x{device}")
    environment.setdefault("D3DM_DEVICE_DESCRIPTION", name)


def shared_graphics(name: str, wine_root: Path) -> Path:
    """The one copy of a graphics layer (mullion, mtld3d, winemetalgl, dxvk) that every Wine uses: the app's
    Contents/Resources/graphics/<name>, with its Windows and Mac parts together (no Wine and no Wine
    setup has drivers of its own). Outside an app (tests): the Wine's own lib/<name>."""
    root = resources_root()
    return (root / "graphics" / name) if root else wine_root / "lib" / name


def add_placeholders(prefix: Path, note) -> None:
    """Wine finds a module that only a driver has (winemetal, winemetalgl, mtld3d) when the setup's system32 (and
    syswow64) holds a file of that name. These are Wine's empty placeholders (no driver code, no imports), added when missing; the
    module itself is always loaded from the shared driver folder. A driver from a drivers folder (--modules-root) brings
    those of its own modules in its folder placeholders (dxmt9's winemetal_dxmt9)."""
    root = resources_root()
    if root is None:
        return
    chosen = [Path(os.environ[name]) / "placeholders" for _, name in MODULES_ROOT_VARIABLES.values() if os.environ.get(name)]
    for folder in ("system32", "syswow64"):
        target = prefix / "drive_c/windows" / folder
        if not target.is_dir():
            continue
        for source in [file for place in dict.fromkeys([root / "graphics/placeholders", *chosen])
                       for file in sorted((place / folder).glob("*.dll"))]:
            if not (target / source.name).exists():
                shutil.copyfile(source, target / source.name)
                note(f"placeholder {source.name} added to the setup's {folder}")


def without_drivers(environment: dict) -> dict:
    """The environment for creating or updating a setup. Wine copies every module it finds on its DLL path into the
    setup then, so no driver folder may be on it."""
    return {key: value for key, value in environment.items() if key not in ("WINEDLLPATH", "WINEDLLPATH_PREPEND")}


TRANSLATOR_FILES = ("xtajit64.dll", "libarm64ecfex.dll")   # the names Wine's ARM64EC loader maps from system32


def own_translator_files(prefix: Path, wine_root: Path) -> None:
    """The setup's copies of the x64 translator are this Wine's own files. An update that ran with a translator's
    folder on its DLL path (see without_program_settings) left CrossArchitecture's file under these names, and every
    64-bit program of the setup then ended at load ("could not load xtajit64.dll", c0000135). Such a file, or another
    Wine's copy, is replaced by this Wine's; a file that is neither (someone's own) stays and the log names it."""
    system32 = prefix / "drive_c/windows/system32"
    folder = crossarchitecture_folder()
    for name in TRANSLATOR_FILES:
        own, target = wine_root / "lib/wine/aarch64-windows" / name, system32 / name
        try:
            if not own.is_file() or not target.is_file():
                continue
            wanted, have = own.read_bytes(), target.read_bytes()
            if have == wanted:
                continue
            other = folder / "aarch64-windows" / name if folder else None
            if other is not None and other.is_file() and have == other.read_bytes():
                whose = "CrossArchitecture's"
            elif have[64:80] == b"Wine builtin DLL":
                whose = "another Wine's"
            else:
                print(f"log setup: {name} in the setup is not this Wine's file and none the launcher knows; left as it is",
                      flush=True)
                continue
            fresh = target.with_name(name + ".new")
            fresh.write_bytes(wanted)
            os.replace(fresh, target)   # a program that has the old file open keeps it
            print(f"log setup: {name} in the setup was {whose}; this Wine's own file put back", flush=True)
        except OSError as error:
            print(f"log setup: {name} in the setup could not be checked ({error})", flush=True)
    # Wine replaces a file that is in use at the setup's next start (dll*.tmp beside it and a pending rename). Such a
    # waiting copy of CrossArchitecture's file would undo the repair above one start later: it gets this Wine's bytes.
    try:
        other = folder / "aarch64-windows" / TRANSLATOR_FILES[0] if folder else None
        own = wine_root / "lib/wine/aarch64-windows" / TRANSLATOR_FILES[0]
        if other is not None and other.is_file() and own.is_file():
            size, theirs = other.stat().st_size, None
            for waiting in system32.glob("dll*.tmp"):
                if waiting.stat().st_size != size:
                    continue
                theirs = other.read_bytes() if theirs is None else theirs
                if waiting.read_bytes() == theirs:
                    waiting.write_bytes(own.read_bytes())
                    print(f"log setup: a waiting copy of CrossArchitecture's translator file ({waiting.name}) now holds "
                          "this Wine's own", flush=True)
    except OSError as error:
        print(f"log setup: the setup's waiting files could not be checked ({error})", flush=True)


def update_setup_first(wine: Path, environment: dict) -> None:
    """Wine updates a setup by itself at the first start after the Wine changed (.update-timestamp against wine.inf's
    date, as wineboot compares them). Done here, before the game's start puts driver folders on the DLL path."""
    prefix = Path(environment["WINEPREFIX"])
    try:
        stamp = (prefix / ".update-timestamp").read_text(encoding="utf-8", errors="replace").strip()
        current = str(int((wine.parent.parent / "share/wine/wine.inf").stat().st_mtime))
    except OSError:
        return
    if stamp in ("disable", current):
        return
    print("status Updating the Wine setup", flush=True)
    code = run_wineboot(wine, environment, "--init", timeout=600)
    print(f"log update: the setup was updated for this Wine before the start (exit {code})", flush=True)
    try:
        subprocess.run([str(wine.parent / "wineserver"), "-w"], env=environment, check=False, timeout=60)
    except subprocess.TimeoutExpired:
        pass


def forget_driver_in_setup(prefix: Path, note) -> None:
    """Until 2026-12-26 Kitten Space Agency's setup held a copy of its driver, the native Mac port's: <setup>/mgt-driver/
    ksa-metal, made by us (its .mgt-driver file) and made again when missing. The game has another driver now."""
    old = prefix / "mgt-driver" / "ksa-metal"
    if old.is_symlink() or old.parent.is_symlink() or not (old / ".mgt-driver").is_file():
        return
    shutil.rmtree(old, ignore_errors=True)
    if not any(old.parent.iterdir()):
        old.parent.rmdir()
    note("the setup's copy of the old driver ksa-metal removed")


def mullion_folder(graphics: str, wine_root: Path) -> Path:
    """Mullion's modules for this launch: the shared ones, or with "mullion-next" the candidate of a Mullion update
    (debug builds only, Contents/Resources/mullion-next)."""
    if graphics == "mullion-next":
        chosen = os.environ.get("MGT_MULLION_NEXT_ROOT")  # another build of the candidate, for tests outside an app
        if chosen:
            return Path(chosen)
        root = resources_root()
        return (root / "mullion-next") if root else wine_root / "lib/mullion-next"
    if graphics == "mgt-dxmt":
        return shared_graphics("mgt-dxmt", wine_root)
    if graphics == "dxmt":
        # 3Shain's DXMT, Mullion's origin, to compare a game with Mullion (debug builds only, graphics/dxmt;
        # drivers/build-graphics.sh dxmt)
        chosen = os.environ.get("MGT_DXMT_ROOT")
        if chosen:
            return Path(chosen)
        return shared_graphics("dxmt", wine_root)
    return shared_graphics("mullion", wine_root)


def d3dmetal_folder(wine_root: Path) -> Path:
    """Apple's D3DMetal for this launch: the app's own (Contents/Resources/graphics/d3dmetal) or another
    build (MGT_D3DMETAL_ROOT: tests, or a folder in Drivers by --modules-root). Its Mac modules are links to
    external/libd3dshared.dylib, so the folder keeps Apple's layout."""
    chosen = os.environ.get("MGT_D3DMETAL_ROOT")
    return Path(chosen) if chosen else shared_graphics("d3dmetal", wine_root)


def dll_layers(environment: dict, graphics: str, wine_root: Path, emit) -> None:
    """MGT_DLL_LAYERS for this launch: the names (DLL_LAYERS) as the app's folders, full paths as they are."""
    old = {name: environment.pop(name, "") for name in OLD_LAYER_VARIABLES}
    entries = [entry.strip() for entry in environment.pop("MGT_DLL_LAYERS", "").split(";") if entry.strip()]
    entries += [f"d3d12.dll={OLD_LAYER_VARIABLES[name]}" for name, value in old.items() if value in ("1", "shaders")]
    off = {OLD_LAYER_VARIABLES[name] for name, value in old.items() if value == "0"}
    chosen: dict = {}
    for entry in entries:
        dll, _, name = (part.strip() for part in entry.partition("="))
        dll = dll.lower()
        if "/" in name:
            folder, what = name, f"{dll} from a folder set by hand"
        elif (dll, name) not in DLL_LAYERS:
            emit(f"log launch: MGT_DLL_LAYERS: no layer {entry}, left out", keep=True, problem=True)
            continue
        elif name in off or graphics not in DLL_LAYERS[dll, name][0]:
            continue
        else:
            what = DLL_LAYERS[dll, name][1]
            folder = str((shared_graphics("layers", wine_root) if name in IN_OUR_FOLDER else d3dmetal_folder(wine_root)) / name)
            if not (Path(folder) / "aarch64-windows" / dll).is_file():
                emit(f"log launch: MGT_DLL_LAYERS: {name} is not in this copy of the app, left out", keep=True, problem=True)
                continue
        if dll in chosen:
            if chosen[dll] != folder:
                emit(f"log launch: MGT_DLL_LAYERS: {entry} left out: only one {dll} at a time", keep=True, problem=True)
            continue
        chosen[dll] = folder
        if name == "volumes" and old["MGT_D3DMETAL_VOLUMES"] == "shaders":
            environment["MGT_D3DMETAL_VOLUMES"], what = "shaders", "shaders on 3D textures corrected"
        emit(f"log launch: in front of the driver: {what}", keep=True)
    if chosen:
        environment["MGT_DLL_LAYERS"] = ";".join(f"{dll}={folder}" for dll, folder in chosen.items())


def mtld3d_folder(graphics: str, wine_root: Path) -> Path:
    """MTLd3D's modules for this launch: the shared ones, or with "mtld3d-next" the candidate of an MTLd3D update
    (debug builds only, Contents/Resources/mtld3d-next; drivers/build-graphics.sh mtld3d-next)."""
    if graphics == "mtld3d-next":
        chosen = os.environ.get("MGT_MTLD3D_NEXT_ROOT")  # another build of the candidate, for tests outside an app
        if chosen:
            return Path(chosen)
        root = resources_root()
        return (root / "mtld3d-next") if root else wine_root / "lib/mtld3d-next"
    return shared_graphics("mtld3d", wine_root)


def winemetalgl_folder(wine_root: Path) -> Path:
    """WineMetalGL's modules for this launch: the shared ones, or another build (MGT_WINEMETALGL_ROOT: tests, or a folder
    in Drivers by --modules-root)."""
    chosen = os.environ.get("MGT_WINEMETALGL_ROOT")
    return Path(chosen) if chosen else shared_graphics("winemetalgl", wine_root)


# Debug builds (every debug driver without an app build): a folder in Drivers holds a graphics
# path's modules. Each path already reads another build's folder from a variable; this names the drop-in one.
MODULES_ROOT_VARIABLES = {"mullion": ("mullion-next", "MGT_MULLION_NEXT_ROOT"),
                          "mullion-next": ("mullion-next", "MGT_MULLION_NEXT_ROOT"),
                          "mtld3d": ("mtld3d-next", "MGT_MTLD3D_NEXT_ROOT"),
                          "mtld3d-next": ("mtld3d-next", "MGT_MTLD3D_NEXT_ROOT"),
                          "dxvk": ("dxvk", "MGT_DXVK_ROOT"),
                          "dxmt": ("dxmt", "MGT_DXMT_ROOT"),
                          "d3dmetal": ("d3dmetal", "MGT_D3DMETAL_ROOT"),
                          # WineMetalGL: OpenGL games and Wine's Direct3D
                          "wined3d": ("wined3d", "MGT_WINEMETALGL_ROOT")}


def use_modules_root(folder: Path, graphics: str) -> str:
    """Points this launch's graphics path at a drop-in folder's modules; returns the graphics path to launch with."""
    folder = folder.resolve()
    # The user's Drivers folder, or the drivers a debug build brings in the same form (Contents/Resources/graphics).
    places = [SUPPORT / "Drivers"] + ([resources_root() / "graphics"] if resources_root() else [])
    if not any(str(folder).startswith(str(place.resolve()) + "/") for place in places) or not folder.is_dir():
        raise SystemExit(f"--modules-root must be a folder in {SUPPORT / 'Drivers'} or the app's own drivers: {folder}")
    if graphics not in MODULES_ROOT_VARIABLES:
        raise SystemExit(f"--modules-root does not apply to the graphics path {graphics}")
    path, variable = MODULES_ROOT_VARIABLES[graphics]
    os.environ[variable] = str(folder)
    return path


@contextlib.contextmanager
def own_modules_root():
    """For a launch that is only planned inside another one (a launcher's games): neither takes the other's drop-in driver."""
    names = {variable for _, variable in MODULES_ROOT_VARIABLES.values()}
    before = {name: os.environ.pop(name) for name in names if name in os.environ}
    try:
        yield
    finally:
        for name in names:
            os.environ.pop(name, None)
        os.environ.update(before)


def anti_cheat_beside(exe: Path | None) -> str:
    """What says that this game has anti-cheat, "" when nothing does: its folder beside the program, or up to three
    folders above it. Not a full answer: other kinds have no folder of their own."""
    if exe is None:
        return ""
    names = {"easyanticheat": "Easy Anti-Cheat", "battleye": "BattlEye"}
    for folder in list(exe.parents)[:4]:
        # Never a disk, the folder of disks or the Mac's top folders: other games are there.
        if len(folder.parts) < (4 if folder.parts[1:2] == ("Volumes",) else 3):
            break
        try:
            for item in folder.iterdir():
                if item.name.lower() in names and item.is_dir():
                    return f"{names[item.name.lower()]} is in its folder"
        except OSError:
            continue
    return ""


def dlss_environment(wine_root: Path, environment: dict, graphics: str = "mullion") -> Path:
    """Changes `environment` for DLSS on Mullion, or on DXMT (its own NGX core; its DXGI trusts our certificate, DXMT patch
    0002), and returns the folder with the signed NGX core."""
    folder = mullion_folder(graphics, wine_root) / "nvext"
    if not (folder / "aarch64-windows/nvngx.dll").is_file():
        raise FileNotFoundError(f"DLSS is not in this runtime: {folder}")
    environment["WINEDLLPATH"] = f"{environment['WINEDLLPATH']}:{folder}"
    environment["WINEDLLOVERRIDES"] += f";{DLSS_MODULES}=b"
    prefix = "DXMT" if graphics in DXMTS else "MULLION"
    environment[f"{prefix}_ENABLE_NVEXT"] = "1"
    environment[f"{prefix}_CONFIG"] = DLSS_GPU
    return folder


def dxmt_dlss_has_direct3d12(folder: Path) -> bool:
    """Whether a DXMT's NGX core (dlss_environment's folder) does Direct3D 12 too: seen in the core itself."""
    try:
        return b"NVSDK_NGX_D3D12_EvaluateFeature" in (folder / "aarch64-windows/nvngx.dll").read_bytes()
    except OSError:
        return False


def dxmt_stand_ins(folder: Path, environment: dict) -> list[str]:
    """Loads a DXMT's stand-ins for the frame generation libraries in front of the game's own; the ones it has."""
    names = [name for name in DXMT_STAND_INS if (folder / "aarch64-windows" / f"{name}.dll").is_file()]
    if names:
        environment["WINEDLLOVERRIDES"] += f";{','.join(names)}=b"
    return names


def d3dmetal_dlss_environment(wine_root: Path, environment: dict) -> Path:
    """Changes `environment` for DLSS and frame generation on D3DMetal (Apple's NGX core and NVAPI on MetalFX, from its own
    nvext folder) and returns the folder with the files the setup needs (install_placeholder_core)."""
    folder = d3dmetal_folder(wine_root) / "nvext"
    if not (folder / "aarch64-windows/nvngx.dll").is_file():
        raise FileNotFoundError(f"DLSS is not in this D3DMetal: {folder}")
    files = placeholder_core_folder()
    if files is None:
        raise FileNotFoundError("DLSS on D3DMetal needs the signed placeholder, which this copy of the app does not have")
    environment["WINEDLLPATH"] = f"{environment['WINEDLLPATH']}:{folder}"
    environment["WINEDLLOVERRIDES"] += f";{DLSS_MODULES}=b"
    environment["D3DM_ENABLE_METALFX"] = "1"
    return files


def placeholder_core_folder() -> Path | None:
    """The folder with the signed, empty nvngx.dll and the certificate it is signed with; None outside an app."""
    root = resources_root()
    folder = root / "graphics/placeholders/dlss" if root else None
    return folder if folder and (folder / "nvngx.dll").is_file() and (folder / "ngx-certificate.der").is_file() else None


def install_placeholder_core(wine: Path | None, environment: dict, prefix: Path, folder: Path, note) -> None:
    """DLSS on D3DMetal: games look for nvngx.dll in System32 and check that file's signature before they offer DLSS.
    Apple's core stays in its driver folder, unchanged, and Wine loads it from there; System32 gets an empty
    placeholder signed with our own certificate, and the setup trusts that certificate (ngx_registry)."""
    nvapi_placeholder(prefix, dlss=True)
    target = prefix / "drive_c/windows/system32/nvngx.dll"
    core = (folder / "nvngx.dll").read_bytes()
    if not target.is_file() or target.read_bytes() != core:
        target.write_bytes(core)
        note("DLSS placeholder put into the Wine setup")
    if wine is not None:   # None: a launcher's settings written while it runs; its next start adds what is missing
        ngx_registry(wine, environment, prefix, folder / "ngx-certificate.der", "C:\\windows\\system32", note)


# Apple's CrossArchitecture (Game Porting Toolkit 4.0), an x64 translator in place of FEX, chosen per game. Wine loads the
# translator as xtajit64 from the first folder of the launch's DLL path that has it, so the choice is one folder there:
# no file of the Wine or the setup changes, and without it a start is what it was.
def crossarchitecture_folder() -> Path | None:
    chosen = os.environ.get("MGT_CROSSARCHITECTURE_ROOT")  # another copy, for tests outside an app
    root = resources_root()
    folder = Path(chosen) if chosen else root / "translators/crossarchitecture" if root else None
    return folder / "wine" if folder and (folder / "wine/aarch64-windows/xtajit64.dll").is_file() else None


def runs_on(words: list, environment: dict | None) -> str:
    """For the log: the graphics and the translator a planned start of a launcher's game has (its arguments and the
    environment made from them)."""
    if environment is None:
        return "could not be planned"
    words = [str(word) for word in words]
    graphics = words[words.index("--graphics") + 1] if "--graphics" in words[:-1] else "vulkan"
    folder = crossarchitecture_folder()
    paths = (environment.get("WINEDLLPATH_PREPEND") or environment.get("WINEDLLPATH") or "").split(":")
    translator = "CrossArchitecture" if folder and str(folder) in paths else "FEX"
    return f"graphics {graphics}, translator {translator}"


def apply_translator(translator: str, environment: dict, own_fex: bool, note) -> None:
    """Puts CrossArchitecture in front of the launch's DLL path, or says why FEX runs. own_fex: the game has an x64
    translator of its own in its setup (MGT_SETUP_FEX)."""
    if translator != "crossarchitecture":
        if environment.get("MGT_BATTLENET_WINE") == "1" and not own_fex:
            note("translator: FEX with Battle.net's settings for 64-bit programs")  # the Wine and FEX read the variable
        return
    folder = crossarchitecture_folder()
    version = tuple(int(part) for part in re.findall(r"\d+", platform.mac_ver()[0])[:2])
    why = ("this game has a translator of its own" if own_fex else
           "CrossArchitecture needs macOS 26.4" if version and version < (26, 4) else
           "CrossArchitecture is not in this copy of the app" if folder is None else "")
    if why:
        note(f"translator: FEX ({why})")
        return
    current = environment.get("WINEDLLPATH")
    environment["WINEDLLPATH"] = f"{folder}:{current}" if current else str(folder)
    note("translator: CrossArchitecture (Apple) for 64-bit programs, FEX for 32-bit ones")


def nvapi_placeholder(prefix: Path, dlss: bool) -> None:
    """With DLSS on, games look for nvapi64.dll in System32, and Wine finds the shared one (Mullion's nvext folder) only
    when a file of that name is there: Wine's empty placeholder (no driver code), or no game could load it (error 126,
    2026-11-29). With DLSS off it goes, as the NGX core does, and so does a copy of the driver an earlier version left
    there; a file the user put there (no Wine mark) stays."""
    target = prefix / "drive_c/windows/system32/nvapi64.dll"
    try:
        mark = target.read_bytes()[64:84]
    except OSError:
        mark = None
    ours = mark is not None and mark.startswith((b"Wine builtin DLL", b"Wine placeholder DLL"))
    if mark is not None and not ours:
        return
    root = resources_root()
    source = root / "graphics/placeholders/dlss/nvapi64.dll" if root else None
    if not dlss:
        target.unlink(missing_ok=True)
    elif source is not None and source.is_file() and mark != b"Wine placeholder DLL":
        shutil.copyfile(source, target)


def install_ngx_core(prefix: Path, folder: Path) -> bool:
    """NGX loads its core from System32 (the folder Mullion's DXGI names) and checks the file's signature there, so the
    signed nvngx.dll has to be a real file in the prefix. A launch with DLSS off takes it out again (remove_ngx_core)."""
    nvapi_placeholder(prefix, dlss=True)
    source = folder / "aarch64-windows/nvngx.dll"
    target = prefix / "drive_c/windows/system32/nvngx.dll"
    if target.is_file() and target.read_bytes() == source.read_bytes():
        return False
    shutil.copyfile(source, target)
    return True


def remove_ngx_core(prefix: Path) -> bool:
    """A game with DLSS off must not find the NGX core another game's launch put into the shared Wine setup: games
    start NGX whatever GPU they are shown, look for nvngx.dll in System32, and one that finds a core it then cannot
    use may crash (DEATHLOOP did, 90 s in). Only our own copy goes (Mullion's module carries Wine's builtin marker);
    a file the user put there stays. The launch has stopped the setup's Wine before this, so nothing has it open."""
    nvapi_placeholder(prefix, dlss=False)
    removed = False
    folder = prefix / "drive_c/windows/system32" / VULKAN_NGX_FOLDER   # a Vulkan driver's core (install_vulkan_ngx_core)
    if folder.is_dir():
        shutil.rmtree(folder, ignore_errors=True)
        removed = True
    return system32_core_removed(prefix) or removed


# DLSS on a Vulkan driver with its own NGX core (MGT Kiln): the driver's folder has nvext/ with the
# signed core (core/nvngx.dll), its certificate and NVAPI (aarch64-windows/nvapi64.dll, a Wine builtin). The driver
# offers NVIDIA's extensions the core runs DLSS through and shows an NVIDIA RTX card only with these switches.
VULKAN_DLSS_SWITCHES = {"IDM_DLSS": "1", "IDM_VENDOR": "10de"}
VULKAN_NGX_FOLDER = "mgt-vulkan-ngx"          # in the setup's System32: the core, as nvngx.dll and _nvngx.dll
NGX_KEYS = ("Software\\NVIDIA Corporation\\Global", "System\\ControlSet001\\Services\\nvlddmkm")
CODE_SIGNING = "1.3.6.1.5.5.7.3.3"


def vulkan_dlss_folder(driver_lib: Path | None) -> Path | None:
    """The NGX folder of a Vulkan driver that has its own DLSS (nvext/ beside its library), None for any other."""
    folder = driver_lib.parent / "nvext" if driver_lib is not None else None
    if folder is None or not (folder / "core/nvngx.dll").is_file() or not (folder / "aarch64-windows/nvapi64.dll").is_file():
        return None
    return folder


def vulkan_dlss_environment(environment: dict, folder: Path) -> None:
    """Changes `environment` for DLSS on a Vulkan driver with its own NGX core: its NVAPI from the driver's folder (with
    System32's placeholder, as for Mullion's) and the driver's switches. The game's own variables come later and win."""
    environment["WINEDLLPATH"] = f"{environment['WINEDLLPATH']}:{folder}" if environment.get("WINEDLLPATH") else str(folder)
    environment["WINEDLLOVERRIDES"] += ";nvapi64=b"
    environment.update(VULKAN_DLSS_SWITCHES)


def system32_core_removed(prefix: Path) -> bool:
    """Takes out the NGX core DLSS put in System32 (Mullion's, or the placeholder for D3DMetal's); a file the user put
    there stays."""
    target = prefix / "drive_c/windows/system32/nvngx.dll"
    try:
        with target.open("rb") as handle:
            handle.seek(64)
            # Mullion's core has the first mark, the placeholder for D3DMetal's the second
            ours = handle.read(20).startswith((b"Wine builtin DLL", b"Wine placeholder DLL"))
    except OSError:
        return False
    if not ours:
        return False
    target.unlink()
    return True


def install_vulkan_ngx_core(wine: Path, environment: dict, prefix: Path, folder: Path, note) -> None:
    """NGX loads its core from the folder NVIDIA's driver names in the registry (NGXCore FullPath, nvlddmkm's NGXCore
    NGXPath; Mullion's DXGI writes them for its own core) and only when its signature chains to a root the setup
    trusts. So the Vulkan driver's signed core is put in a folder of System32 of its own, under both names NGX's
    versions load, the registry names that folder, and the certificate the core is signed with is trusted for code
    signing only (it is no CA). Each is done only when it is not so already: no Wine start otherwise. Mullion's core
    in System32 goes (Mullion's DLSS puts it back). The certificate and the values stay; with DLSS off, the folder goes
    (remove_ngx_core), and NGX then finds no core."""
    nvapi_placeholder(prefix, dlss=True)
    system32_core_removed(prefix)
    target = prefix / "drive_c/windows/system32" / VULKAN_NGX_FOLDER
    core = (folder / "core/nvngx.dll").read_bytes()
    copied = False
    for name in ("nvngx.dll", "_nvngx.dll"):
        try:
            same = (target / name).read_bytes() == core
        except OSError:
            same = False
        if not same:
            target.mkdir(parents=True, exist_ok=True)
            (target / name).write_bytes(core)
            copied = True
    if copied:
        note("DLSS core copied to the Wine setup")
    ngx_registry(wine, environment, prefix, folder / "ngx-certificate.der", "C:\\windows\\system32\\" + VULKAN_NGX_FOLDER, note)


def ngx_registry(wine: Path, environment: dict, prefix: Path, certificate_file: Path, windows_folder: str, note) -> None:
    """The registry's side of a DLSS core: the folder it is in, and the certificate it is signed with, trusted for code
    signing only. Written only when something is missing: no Wine start otherwise."""
    try:
        certificate = certificate_file.read_bytes()
        registry = (prefix / "system.reg").read_bytes().decode("latin-1")
    except OSError:
        note("DLSS: the core's certificate or the setup's registry could not be read; DLSS may stay off")
        return
    sha1 = hashlib.sha1(certificate).hexdigest().upper()
    lines = ["REGEDIT4", ""]
    if not re.search(r"SystemCertificates\\\\Root\\\\Certificates\\\\" + sha1 + r"\]", registry, re.IGNORECASE):
        data = ",".join(f"{byte:02x}" for byte in windows_root_blob(certificate, [CODE_SIGNING]))
        wrapped = ",\\\r\n  ".join(data[i:i + 75].strip(",") for i in range(0, len(data), 75))
        lines += [f"[HKEY_LOCAL_MACHINE\\Software\\Microsoft\\SystemCertificates\\Root\\Certificates\\{sha1}]",
                  f'"Blob"=hex:{wrapped}', ""]
    # the folder as the registry file keeps it (a backslash written twice)
    kept = windows_folder.replace("\\", "\\\\")
    for key, value in ((NGX_KEYS[0] + "\\NGXCore", "FullPath"), (NGX_KEYS[1] + "\\NGXCore", "NGXPath")):
        section = re.search(r"^\[" + re.escape(key.replace("\\", "\\\\")) + r"\][^\n]*\n(.*?)(?:^\[|\Z)", registry,
                            re.IGNORECASE | re.MULTILINE | re.DOTALL)
        if not section or f'"{value}"="{kept}"'.lower() not in section.group(1).lower():
            lines += [f"[HKEY_LOCAL_MACHINE\\{key}]", f'"{value}"="{kept}"', ""]
    for key in NGX_KEYS:
        section = re.search(r"^\[" + re.escape(key.replace("\\", "\\\\")) + r"\][^\n]*\n(.*?)(?:^\[|\Z)", registry,
                            re.IGNORECASE | re.MULTILINE | re.DOTALL)
        if not section or '"{41fcc608-8496-4def-b43e-7d9bd675a6ff}"=dword:00000001' not in section.group(1).lower():
            lines += [f"[HKEY_LOCAL_MACHINE\\{key}]", '"{41FCC608-8496-4DEF-B43E-7D9BD675A6FF}"=dword:00000001', ""]
    if len(lines) == 2:
        return
    reg = prefix / "drive_c/windows/temp/mgt-ngx.reg"
    reg.parent.mkdir(parents=True, exist_ok=True)
    reg.write_text("\r\n".join(lines) + "\r\n", encoding="utf-8")
    code = subprocess.run([str(wine), "regedit", "/S", "C:\\windows\\temp\\mgt-ngx.reg"],
                          env=dict(environment, WINEDEBUG="-all"), check=False, stdout=subprocess.DEVNULL,
                          stderr=subprocess.DEVNULL, timeout=120).returncode
    reg.unlink(missing_ok=True)
    note(f"DLSS: NVIDIA's NGX values{' and the core certificate' if 'Root' in lines[2] else ''} set in the Wine setup"
         f"{'' if code == 0 else f' (regedit exited {code})'}")


def windows_path(path: Path) -> str:
    """DXVK opens its files through Windows calls, so a host path needs Wine's Z: drive."""
    return "Z:" + str(path).replace("/", "\\")


def hud_driver_names(graphics: str, wine_root: Path, vulkan_library: Path) -> str:
    """MGT_HUD_DRIVERS: what the Metal HUD calls the drivers that don't name themselves there, "<library>=<text>|...".
    Our Wine (0185, winemac) adds the line for the one that draws, whatever was chosen. WineMetalGL (0005) does it itself
    at its first picture, so it is not listed by its library: Wine would name it for a game that only asks for OpenGL.
    MGT DXMT, MGT Kiln and D3DMetal have lines of their own, MTLd3D from macOS 27 (State Reporters)."""
    names = {}
    for library, name, version in (("mtld3d.so", "MTLd3D", mtld3d_folder(graphics, wine_root) / "VERSION"),
                                   ("winemetalgl", "WineMetalGL", winemetalgl_folder(wine_root) / "VERSION")):
        if library == "mtld3d.so" and macos_version() >= (27,):
            continue
        if version.is_file():
            names[library] = f"{name} v{version.read_text(encoding='utf-8').strip().removeprefix('winemetalgl-').lstrip('v')}"
    name = {"libvulkan_kosmickrisp.dylib": "KosmicKrisp",
            "libvulkan_kosmickrisp_detroit.dylib": "MGT Detroit"}.get(vulkan_library.name)
    if name:
        version = vulkan_library.parent / "VERSION.txt"
        mesa = re.match(r"Mesa ([0-9.]+)", version.read_text(encoding="utf-8")) if version.is_file() else None
        names[vulkan_library.name] = f"{name} v{mesa[1]}" if mesa else name
    return "|".join(f"{library}={text}" for library, text in names.items())


def graphics_environment(graphics: str, wine_root: Path, environment: dict, detailed_log: bool,
                         apple_opengl: bool = False, vulkan_kind: str = "", mtld3d_cache: bool = False,
                         own_cache: bool = False) -> list[str]:
    """Changes `environment` for this launch and returns the lines to log. own_cache: the game's shader cache folders
    are set later (prepare_cache), so the usual ones are not."""
    notes = []
    if graphics in MULLIONS + DXMTS:
        runtime = mullion_folder(graphics, wine_root)
        is_dxmt = graphics in DXMTS
        name = "MGT DXMT" if graphics == "mgt-dxmt" else "DXMT" if is_dxmt else f"Mullion{' (next)' if graphics == 'mullion-next' else ''}"
        if not runtime.is_dir():
            raise FileNotFoundError(f"{name} is not in this runtime: {runtime}")
        environment["WINEDLLPATH"] = str(runtime)
        environment["WINEDLLOVERRIDES"] += f";{MULLION_MODULES}=b"
        if is_dxmt:
            # DXMT draws into the window through winemac.drv's macdrv_functions table, which our Wine publishes only
            # with this variable (Wine 1009; the same as for MTLd3D): without it the game stops with "Failed to create
            # metal view" (BioShock 2 Remastered, 2026-11-26)
            environment["MGT_MACDRV_FUNCTIONS"] = "1"
        if not is_dxmt:
            # Its crash records (<program>.flight) and its trace go to the Logs folder too, not ~/Library/Logs/Mullion:
            # Mac paths, read on Mullion's Mac side. Setting them turns nothing on.
            mullion_logs = logs_folder("Mullion")
            environment["MULLION_DIAG_PATH"] = str(mullion_logs)
            environment["MULLION_TRACE_DIR"] = str(mullion_logs)
        if detailed_log:
            logs = logs_folder("DXMT" if is_dxmt else "Mullion")
            # Mullion reads MULLION_LOG_PATH, DXMT DXMT_LOG_PATH
            environment["DXMT_LOG_PATH" if is_dxmt else "MULLION_LOG_PATH"] = str(logs)
        version = runtime / "VERSION"
        notes.append(f"graphics {name} {runtime}" + (f" ({version.read_text().strip()})" if is_dxmt and version.is_file() else ""))
    elif graphics == "d3dmetal":
        runtime = d3dmetal_folder(wine_root)
        if not (runtime / "aarch64-windows/d3d12.dll").is_file():
            raise FileNotFoundError(f"D3DMetal is not in this copy of the app: {runtime}")
        environment["WINEDLLPATH"] = str(runtime)
        environment["WINEDLLOVERRIDES"] += f";{D3DMETAL_MODULES}=b"
        # It draws into the window through winemac.drv's macdrv_functions table, which our Wine publishes only with
        # this variable (patch 1009): without it the game stops when it makes its swapchain.
        environment["MGT_MACDRV_FUNCTIONS"] = "1"
        version = runtime / "VERSION"
        notes.append(f"graphics D3DMetal {version.read_text().strip() if version.is_file() else ''} {runtime}")
    elif graphics == "wined3d":
        notes.append("graphics Wine Direct3D")
    elif graphics == "dxvk":
        runtime = Path(os.environ["MGT_DXVK_ROOT"]) if os.environ.get("MGT_DXVK_ROOT") else shared_graphics("dxvk", wine_root)
        if not runtime.is_dir():
            raise FileNotFoundError(f"DXVK is not in this runtime: {runtime}")
        environment["WINEDLLPATH"] = str(runtime)
        environment["WINEDLLOVERRIDES"] += f";{DXVK_MODULES}=b"
        # One shader cache per driver. Logs never go next to the game.
        if not own_cache:
            cache = SUPPORT / "DXVK Cache" / (vulkan_kind.lower() or "unknown")
            cache.mkdir(parents=True, exist_ok=True)
            environment["DXVK_SHADER_CACHE_PATH"] = windows_path(cache)
        if detailed_log:
            environment["DXVK_LOG_PATH"] = windows_path(logs_folder("DXVK"))
            environment["DXVK_LOG_LEVEL"] = "info"
        else:
            environment["DXVK_LOG_PATH"] = "none"
            environment["DXVK_LOG_LEVEL"] = "warn"
        notes.append(f"graphics DXVK {runtime}")
    elif graphics in ("mtld3d", "mtld3d-next"):
        # Direct3D 8 and 9 on Metal: d3d9, mtld3d.dll, mtld3d.so and (32-bit, on top of d3d9) d3d8, all from its folder. No
        # override for d3d8: it is found on the DLL path, and a d3d8.dll beside the game (a wrapper, a mod) still comes first.
        # "mtld3d-next" (debug builds only): the candidate of an MTLd3D update, whose folder also carries its
        # own mtld3d.dll and mtld3d.so, found ahead of the shipped ones on the launch's DLL path; the session log names
        # the version that loaded (MTLd3D's own log: "mtld3d.so v...").
        runtime = mtld3d_folder(graphics, wine_root)
        if not runtime.is_dir():
            raise FileNotFoundError(f"MTLd3D is not in this runtime: {runtime}")
        environment["WINEDLLPATH"] = str(runtime)
        environment["WINEDLLOVERRIDES"] += ";d3d9=b"
        # Our Wine patch 0010: winemac publishes its macdrv_functions table, which MTLd3D needs for a window, only then.
        environment["MGT_MACDRV_FUNCTIONS"] = "1"
        # Its logs go to MGT Launcher's Logs, never next to the game, and its shader cache (mtld3d_shaders.bin) to the
        # game's cache folder (cache_variables). On unless the game turns it off (MGT_MTLD3D_SHADER_CACHE=0).
        settings = [f"log.dir={windows_path(logs_folder('MTLd3D'))}"]
        if not mtld3d_cache:
            settings.append("shaderCache.enable=false")
        environment["MTLD3D_CONFIG"] = ";".join(settings)
        dxmt9 = (runtime / "aarch64-unix/winemetal_dxmt9.so").is_file()
        if dxmt9:
            # Another Direct3D 9 on Metal, a debug driver to compare with (drivers/dxmt9): it reads none of MTLd3D's settings
            environment["DXMT9_LOG_PATH"] = str(logs_folder("dxmt9"))
            cache = SUPPORT / "Driver Caches" / drop_in_cache_name(runtime) / "dxmt9"   # its own choice is ~/Library/Caches
            cache.mkdir(parents=True, exist_ok=True)
            environment["DXMT9_CACHE_DIR"] = str(cache)
            # Our Wine has winemac.drv's macdrv_functions table (above), not the newer surface call dxmt9 asks for first; it
            # uses the table only when the Wine is declared to have it, under one name in both
            environment["DXMT9_WINE_MANIFEST_ID"] = "mgt-wine"
            environment["DXMT9_WINE_METAL_SURFACE_PROTOCOL"] = "legacy-macdrv-symbols:mgt-wine"
        notes.append(f"graphics {'dxmt9' if dxmt9 else 'MTLd3D'}{' (next)' if graphics == 'mtld3d-next' and not dxmt9 else ''} "
                     f"{(runtime / 'VERSION').read_text().strip() if (runtime / 'VERSION').is_file() else ''} "
                     f"({environment['MTLD3D_CONFIG']})")
    opengl = winemetalgl_folder(wine_root)
    # MGT_APPLE_OPENGL=1 (Advanced, environment variables) goes back to Apple's OpenGL for one game.
    if graphics in MULLIONS + DXMTS + ("d3dmetal", "wined3d") and opengl.is_dir() and not apple_opengl:
        # The forwarder for opengl32 and Wine's own modules live on separate paths.
        current = environment.get("WINEDLLPATH")
        environment["WINEDLLPATH"] = f"{current}:{opengl}" if current else str(opengl)
        environment["WINEDLLOVERRIDES"] += ";opengl32=b"
        version = opengl / "VERSION"
        number = version.read_text().strip().removeprefix("winemetalgl-") if version.is_file() else ""
        notes.append(f"OpenGL WineMetalGL {number} {opengl}")
        # WineMetalGL 4.6 and later clears out its pipeline cache folder by itself (archives of another macOS build, and
        # the oldest past 1 GB), but only when nobody names the folder. Named, it is the same folder and nothing in it is
        # deleted, as before 4.6. A game's own variable still wins.
        home = environment.get("HOME") or str(Path.home())
        environment["WINEMETALGL_PIPELINE_CACHE"] = f"{home}/Library/Caches/WineMetalGL/pipelines"
    # WineMetalGL's log goes to the Logs folder, not
    # ~/Library/Logs/WineMetalGL. The ending "/" names a folder, which WineMetalGL makes with its first message, so a
    # launch that logs nothing leaves none. Setting it turns nothing on; a game's own variable still wins.
    environment["WINEMETALGL_LOG_FILE"] = f"{LOGS / 'WineMetalGL'}/"
    return notes


REGISTRY_TYPES = {"string": "REG_SZ", "dword": "REG_DWORD", "expandstring": "REG_EXPAND_SZ", "multistring": "REG_MULTI_SZ"}


def gog_registry_steps(script: Path) -> list[list[str]]:
    """The registry entries GOG's installer would set, from the install's goggame-<id>.script, as `reg add`
    arguments. gogdl only downloads files. Everything else in the script is ignored."""
    app = "Z:" + str(script.parent).replace("/", "\\")
    steps = []
    for action in json.loads(script.read_text(encoding="utf-8")).get("actions", []):
        install = action.get("install") or {}
        arguments = install.get("arguments") or {}
        kind = REGISTRY_TYPES.get(str(arguments.get("valueType", "string")).lower())
        root = {"HKEY_LOCAL_MACHINE": "HKLM", "HKEY_CURRENT_USER": "HKCU"}.get(arguments.get("root"))
        if install.get("action") != "setRegistry" or not kind or not root or not arguments.get("subkey"):
            continue
        data = str(arguments.get("valueData", "")).replace("{app}", app)
        if "{" in data:
            continue
        # A 32-bit game reads the WOW6432Node view, a 64-bit one the normal view.
        for view in ("/reg:32", "/reg:64"):
            steps.append(["add", f"{root}\\{arguments['subkey']}", "/v", str(arguments.get("valueName", "")),
                          "/t", kind, "/d", data, "/f", view])
    return steps


# Dependencies GOG lists that Wine has no module of its own for. In the newer games prefix only these: Wine covers
# DirectX and Visual C++ with builtins, and Microsoft's versions there would change other games.
GOG_DEPENDENCIES_TO_INSTALL = {"openAL"}
# Installed once into a prefix for older games, from GOG's dependency repository. DirectX is unpacked, not run:
# its installer exits with an error under this Wine. .NET stays out: it is heavy and needs a study of its own.
COMMON_OLDER_RUNTIMES = ["openAL", "MSVC2005", "MSVC2008", "MSVC2010", "MSVC2012", "MSVC2013", "MSVC2022", "PHYSXLEGACY"]


def gog_manifest(url: str) -> dict:
    request = urllib.request.Request(url, headers={"User-Agent": "MGT Launcher"})
    with urllib.request.urlopen(request, timeout=30) as response:
        data = response.read()
    return json.loads(zlib.decompress(data) if data[:1] == b"\x78" else data)


def installed_runtimes(prefix: Path) -> dict:
    try:
        return json.loads((prefix / ".mgt-runtimes.json").read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}


def run_quiet_watchdog(command: list, silent_limit: int, total_limit: int) -> None:
    """Runs a download tool that prints progress. Stops it when it prints nothing for `silent_limit` seconds (GOG's
    server not answering left gogdl waiting for 15 minutes) or runs longer than `total_limit`."""
    import threading
    process = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    last = [time.monotonic()]

    def read() -> None:
        for _ in iter(process.stdout.readline, b""):
            last[0] = time.monotonic()

    reader = threading.Thread(target=read, daemon=True)
    reader.start()
    started = time.monotonic()
    while process.poll() is None:
        now = time.monotonic()
        if now - last[0] > silent_limit or now - started > total_limit:
            process.kill()
            process.wait()
            raise subprocess.TimeoutExpired(command[0], silent_limit,
                                            output=b"GOG's server did not answer; the runtimes are tried again later")
        time.sleep(1)
    reader.join(timeout=5)
    if process.returncode != 0:
        raise subprocess.CalledProcessError(process.returncode, command[0])


def install_runtimes(ids: list, wine: Path, environment: dict, note) -> None:
    """Runs GOG's silent installers once per prefix. Raises when the download fails, so a later launch retries;
    an installer that fails is logged and not run again."""
    prefix = Path(environment["WINEPREFIX"])
    done = installed_runtimes(prefix)
    needed = [item for item in ids if item not in done]
    if not needed:
        return
    repository = gog_manifest("https://content-system.gog.com/dependencies/repository?generation=2")
    depots = gog_manifest(repository["repository_manifest"]).get("depots", [])
    folder = TOOLS / "redist"
    run_quiet_watchdog([str(ensure_gogdl()), "--auth-config-path", str(made(GOG, private=True) / GOG_AUTH.name), "redist",
                        "--ids", ",".join(needed), "--path", str(folder)], silent_limit=120, total_limit=900)
    for item in needed:
        if item == "DirectX":
            done[item] = unpack_directx(folder / "__redist/DirectX", wine, environment)
            note(f"Runtime DirectX libraries: {done[item]} unpacked")
            continue
        step = next((depot["executable"] for depot in depots if depot.get("dependencyId") == item), None)
        if step is None or not step.get("path"):
            note(f"Runtime {item}: not in GOG's repository")
            continue
        installer = folder / step["path"]
        code = subprocess.run([str(wine), str(installer), *shlex.split(step.get("arguments", ""))], cwd=installer.parent,
                              env=environment, check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                              timeout=300).returncode
        done[item] = code
        note(f"Runtime {item}: " + ("installed" if code == 0 else f"installer exited {code}"))
    (prefix / ".mgt-runtimes.json").write_text(json.dumps(done, indent=1), encoding="utf-8")


def unpack_directx(folder: Path, wine: Path, environment: dict) -> int:
    """Microsoft's D3DX and shader compiler libraries, the way winetricks installs them. XInput, XAudio and XACT
    stay Wine's: Wine's handle controllers and sound here, and the Microsoft ones need more than copying."""
    windows = Path(environment["WINEPREFIX"]) / "drive_c/windows"
    count = 0
    for cab in sorted(folder.glob("*.cab")):
        name = cab.name.lower()
        if not any(part in name for part in ("_d3dx9_", "_d3dx10_", "_d3dx11_", "_d3dcompiler_")):
            continue
        target = "syswow64" if name.endswith("_x86.cab") else "system32"
        # Wine's builtins get an explicit native-first order below, so these must be real files.
        code = subprocess.run([str(wine), "extrac32", "/Y", "/E", "/L", f"C:\\windows\\{target}", cab.name], cwd=folder,
                              env=environment, check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                              timeout=120).returncode
        count += code == 0
    modules = sorted({path.stem.lower() for path in (windows / "syswow64").glob("*.dll")
                      if path.stem.lower().startswith(("d3dx9_", "d3dx10", "d3dx11_", "d3dcompiler_"))})
    for module in modules:
        subprocess.run([str(wine), "reg", "add", "HKCU\\Software\\Wine\\DllOverrides", "/v", module, "/t", "REG_SZ",
                        "/d", "native,builtin", "/f"], env=environment, check=False,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return count


def bundled_runtimes() -> tuple[Path, list] | None:
    """The Windows runtimes shipped in the app (Resources/redist): folder and list, or None (a build without)."""
    root = resources_root()
    folder = root / "redist" if root else None
    try:
        items = json.loads((folder / "redist.json").read_text(encoding="utf-8"))["items"] if folder else None
    except (OSError, ValueError, KeyError):
        items = None
    return (folder, items) if items else None


# The step names the setup screen shows for each group of runtimes.
RUNTIME_GROUPS = {"vc": "Installing Visual C++ runtimes", "directx": "Installing DirectX libraries",
                  "audio": "Installing audio and physics"}


def default_runtime_ids(kind: str) -> list:
    """The shipped runtimes a setup of `kind` ("64" or "32") gets when it is created or updated."""
    bundle = bundled_runtimes()
    return [item["id"] for item in bundle[1] if kind in item.get("setups", [])] if bundle else []


def pending_bundled_runtimes(prefix: Path, ids: list | None = None, kind: str = "64") -> list:
    bundle = bundled_runtimes()
    if bundle is None:
        return []
    wanted = set(default_runtime_ids(kind) if ids is None else ids)
    done = installed_runtimes(prefix).get("bundled", {})
    return [item for item in bundle[1] if item["id"] in wanted and item["id"] not in done]


def wine_dll_is_builtin(path: Path) -> bool:
    try:
        head = path.read_bytes()[:4096]
    except OSError:
        return True
    return b"Wine builtin DLL" in head or b"Wine placeholder DLL" in head


def unpack_directx_files(cabinets: Path, prefix: Path, arch: str) -> list:
    """DirectX's D3DX and shader compiler cabinets unpacked straight into the setup (no Wine needed): 32-bit ones into
    syswow64, 64-bit ones into system32. Returns the module names, which then load Microsoft's version first."""
    windows = prefix / "drive_c/windows"
    modules = set()
    for cab in sorted(cabinets.glob("*.cab")):
        name = cab.name.lower()
        if arch and not name.endswith(f"_{arch}.cab"):
            continue
        target = windows / ("syswow64" if name.endswith("_x86.cab") else "system32")
        listing = subprocess.run(["bsdtar", "-tf", str(cab)], capture_output=True, text=True, check=False).stdout.split()
        dlls = [entry for entry in listing if entry.lower().endswith(".dll")]
        if dlls:
            subprocess.run(["bsdtar", "-xf", str(cab), "-C", str(target), *dlls], check=False,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            modules.update(Path(entry).stem.lower() for entry in dlls)
    return sorted(modules)


def install_runtimes_session(wine: Path, environment: dict, items: list, progress, note, repair: bool = False,
                             first_commands: list | None = None, windows_version: str = "") -> dict:
    """Runs shipped runtime installers in ONE Wine session: a batch file starts each with `start /wait`,
    so Wine's server and services start once, not once per installer (TechPowerUp's All-in-One approach: 12 Visual
    C++ installers in 30 s instead of 93 s). `first_commands` run in the same session before them (Windows version,
    machine id). `progress(item)` is called as each installer starts. DirectX's libraries are unpacked from the Mac
    side and their load order set in the same session. Returns {id: exit code}; recorded in .mgt-runtimes.json."""
    bundle = bundled_runtimes()
    prefix = Path(environment["WINEPREFIX"])
    if bundle is None or (not items and not first_commands and not windows_version):
        return {}
    folder = bundle[0]
    work = prefix / "drive_c/windows/temp/mgt-runtimes"
    shutil.rmtree(work, ignore_errors=True)
    work.mkdir(parents=True)
    lines = ["@echo off", "cd /d C:\\windows\\temp\\mgt-runtimes"] + list(first_commands or [])
    # Installers run on Windows 10: Visual C++ 14.5x refuses Windows 7 and 8 (exit 1). The setup's own version
    # (`windows_version`, else the one it records) is set again at the end of the same session.
    final_version = windows_version or installed_runtimes(prefix).get("WindowsVersion", "")
    switch = bool(items) and final_version in ("winxp", "win7", "win81")
    if switch:
        lines.append('start /wait "" winecfg -v win10')
    overrides = []
    for item in items:
        lines.append(f"echo MGT-START {item['id']}")
        if "unpack" in item:
            modules = unpack_directx_files(folder / item["unpack"], prefix, item.get("unpack_arch", ""))
            overrides += modules
            lines.append(f"echo MGT-END {item['id']} {0 if modules else 1}")
            continue
        if "extract_dir" in item:
            # Unpacked at build time: its MSI runs directly, fully quiet.
            subprocess.run(["cp", "-cR", str(folder / item["extract_dir"]), str(work / item["extract_dir"])], check=False)
            name = item["extract_dir"] + "\\" + item.get("msi_name", "")
        else:
            name = item.get("extract") or item["file"]
            # An APFS clone of the installer inside the setup: no copy time, no Z: drive needed.
            subprocess.run(["cp", "-c", str(folder / name), str(work / name)], check=False)
        options = " ".join(item.get("repair" if repair else "args", []))
        if item.get("msi"):
            lines.append(f'start /wait "" msiexec {"/fvomus" if repair else "/i"} "{name}" {options}')
        else:
            lines.append(f'start /wait "" "{name}" {options}')
        lines.append(f"echo MGT-END {item['id']} %ERRORLEVEL%")
    if overrides:
        lines.append("regedit /S mgt-directx.reg")
        reg = ["REGEDIT4", "", "[HKEY_CURRENT_USER\\Software\\Wine\\DllOverrides]"]
        reg += [f'"{module}"="native,builtin"' for module in overrides]
        (work / "mgt-directx.reg").write_text("\r\n".join(reg) + "\r\n", encoding="utf-8")
    if switch or windows_version:
        lines.append(f'start /wait "" winecfg -v {final_version}')
    lines.append("echo MGT-FINISHED")
    (work / "run.bat").write_text("\r\n".join(lines) + "\r\n", encoding="utf-8")
    quiet = dict(environment, WINEDEBUG="-all")
    by_id = {item["id"]: item for item in items}
    results: dict = {}
    started: dict = {}
    limit = 120 + sum(int(item.get("seconds", 10)) * 6 for item in items)
    process = subprocess.Popen([str(wine), "cmd", "/c", "C:\\windows\\temp\\mgt-runtimes\\run.bat"], env=quiet,
                               stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
                               errors="replace")
    import threading
    wineserver = wine.parent / "wineserver"
    timer = threading.Timer(limit, process.kill)
    timer.start()
    # A stuck installer (seen once: Visual C++ 2005's msiexec idle for minutes) ends the session after ten times its
    # usual time, at least 60 s; the runtimes after it run again in a fresh session below.
    stuck = {"timer": None, "id": None}

    def watch(item_id: str) -> None:
        if stuck["timer"] is not None:
            stuck["timer"].cancel()
        def stop() -> None:
            stuck["id"] = item_id
            subprocess.run([str(wineserver), "-k"], env=quiet, check=False)
        stuck["timer"] = threading.Timer(max(60, int(by_id[item_id].get("seconds", 5)) * 10), stop)
        stuck["timer"].start()
    try:
        for raw in process.stdout:
            words = raw.strip().split()
            if len(words) >= 2 and words[0] == "MGT-START" and words[1] in by_id:
                started[words[1]] = time.monotonic()
                watch(words[1])
                progress(by_id[words[1]])
            elif len(words) >= 3 and words[0] == "MGT-END" and words[1] in by_id:
                try:
                    code = int(words[2])
                except ValueError:
                    code = 0
                results[words[1]] = code
                item = by_id[words[1]]
                seconds = time.monotonic() - started.get(words[1], time.monotonic())
                note(f"Runtime {item['title']}: " + ("installed" if code in (0, 1638, 3010) else f"installer exited {code}")
                     + f" ({seconds:.0f} s)")
        process.wait()
    finally:
        timer.cancel()
        if stuck["timer"] is not None:
            stuck["timer"].cancel()
    if stuck["id"] is not None:
        note(f"Runtime {by_id[stuck['id']]['title']}: stopped, it did not finish")
        results[stuck["id"]] = -1
        rest = [item for item in items if item["id"] not in results]
        if rest and not getattr(install_runtimes_session, "retrying", False):
            # The rest in a fresh session, once.
            install_runtimes_session.retrying = True
            try:
                results.update(install_runtimes_session(wine, environment, rest, progress, note, repair))
            finally:
                install_runtimes_session.retrying = False
    try:
        subprocess.run([str(wineserver), "-w"], env=quiet, check=False, timeout=120)
    except subprocess.TimeoutExpired:
        subprocess.run([str(wineserver), "-k"], env=quiet, check=False)
    for item in items:
        if item["id"] not in results:
            results[item["id"]] = -1
            note(f"Runtime {item['title']}: did not finish")
    state = installed_runtimes(prefix)
    stamp = time.strftime("%Y-%m-%d %H:%M")
    for item in items:
        code = results[item["id"]]
        state.setdefault("bundled", {})[item["id"]] = code
        state.setdefault("bundledInfo", {})[item["id"]] = {"version": item.get("version", ""), "date": stamp,
                                                             "by": "repair" if repair else "setup"}
        for covered in item.get("covers", []):
            state[covered] = code
    (prefix / ".mgt-runtimes.json").write_text(json.dumps(state, indent=1), encoding="utf-8")
    shutil.rmtree(work, ignore_errors=True)
    # Visual C++ 2015-2026: Microsoft's DLLs must win over Wine's own (DOOM 2016 crashes with Wine's).
    copy_microsoft_crt(prefix)
    return results


def install_bundled_runtimes(wine: Path, environment: dict, step, note, kind: str = "64") -> None:
    """The shipped runtimes a setup of `kind` doesn't have yet, in one session; `step(title)` gets each runtime's title."""
    items = pending_bundled_runtimes(Path(environment["WINEPREFIX"]), kind=kind)
    install_runtimes_session(wine, environment, items, lambda item: step(item["title"]), note)


def copy_microsoft_crt(prefix: Path) -> int:
    """Copies Visual C++ 2015-2022 DLLs from the installer's package cache over Wine's builtins (64-bit into
    system32, 32-bit into syswow64). ucrtbase stays Wine's."""
    cache_root = prefix / "drive_c/ProgramData/Package Cache"
    targets = {"_amd64": prefix / "drive_c/windows/system32", "_x86": prefix / "drive_c/windows/syswow64"}
    copied = 0
    with tempfile.TemporaryDirectory(prefix="mgt-crt-") as folder:
        extracted = Path(folder)
        for index, cab in enumerate(cache_root.rglob("cab1.cab")):
            target = extracted / str(index)
            target.mkdir()
            subprocess.run(["bsdtar", "-xf", str(cab), "-C", str(target)], check=False,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        for suffix, system in targets.items():
            for path in extracted.rglob(f"*.dll{suffix}"):
                name = path.name[: -len(suffix)]
                if name.lower() == "ucrtbase.dll" or not system.is_dir():
                    continue
                destination = system / name
                if destination.is_file() and not wine_dll_is_builtin(destination):
                    continue
                shutil.copyfile(path, destination)
                copied += 1
    return copied


def prepare_older_prefix(wine: Path, environment: dict, note) -> None:
    """The common runtimes older games expect, once per prefix. A failed download never stops the game."""
    prefix = Path(environment["WINEPREFIX"])
    state = installed_runtimes(prefix)
    if "WindowsVersion" not in state:
        # Older games were built for older Windows; Wine's default is Windows 10. Only this prefix changes.
        code = subprocess.run([str(wine), "winecfg", "-v", "win7"], env=environment, check=False,
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=120).returncode
        note("Windows version: Windows 7" if code == 0 else f"Windows version not set: winecfg exited {code}")
        if code == 0:
            state["WindowsVersion"] = "win7"
            (prefix / ".mgt-runtimes.json").write_text(json.dumps(state, indent=1), encoding="utf-8")
    if all(item in installed_runtimes(Path(environment["WINEPREFIX"])) for item in COMMON_OLDER_RUNTIMES + ["DirectX"]):
        return
    # The app ships the runtimes: a setup gets them when it is created or updated, never at a game's start.
    if bundled_runtimes() is not None:
        return
    print("status Preparing Windows runtimes for older games (only once)", flush=True)
    try:
        install_runtimes(COMMON_OLDER_RUNTIMES + ["DirectX"], wine, environment, note)
    except subprocess.TimeoutExpired:
        note("Windows runtimes were not downloaded: GOG's server did not answer. The setup works; they are tried "
             "again at the next launch or with Update.")
    except (OSError, ValueError, KeyError, IndexError, subprocess.SubprocessError) as error:
        note(f"Windows runtimes were not installed, trying again next launch: {error}")


def install_gog_dependencies(product: str, wine: Path, environment: dict, note, full: bool) -> bool:
    """Installs what the game's manifest lists. False when it should be tried again next launch."""
    try:
        builds = gog_manifest(f"https://content-system.gog.com/products/{product}/os/windows/builds?generation=2")
        wanted = gog_manifest(builds["items"][0]["link"]).get("dependencies") or []
        if full:
            needed = [item for item in wanted if not item.lower().startswith(("dotnet", "directx"))]
        else:
            needed = [item for item in wanted if item in GOG_DEPENDENCIES_TO_INSTALL]
        # What the app ships comes from the bundle, in one session; only the rest from GOG.
        bundle = bundled_runtimes()
        if bundle is not None and needed:
            done = installed_runtimes(Path(environment["WINEPREFIX"]))
            shipped = [item for item in bundle[1]
                       if any(dep in needed and dep not in done for dep in item.get("covers", []))]
            covered = {dep for item in bundle[1] for dep in item.get("covers", [])}
            if shipped:
                install_runtimes_session(wine, environment, shipped, lambda item: None, note)
            needed = [dep for dep in needed if dep not in covered]
        if needed:
            install_runtimes(needed, wine, environment, note)
        return True
    except (OSError, ValueError, KeyError, IndexError, subprocess.SubprocessError) as error:
        note(f"GOG dependencies were not installed: {error}")
        return False


def first_start_begins() -> None:
    """A game's own first-start steps are about to do work: the app may show them in its Preparing
    window. Printed once per launch; "status first-start end" follows when they are over."""
    if not getattr(first_start_begins, "said", False):
        first_start_begins.said = True
        print("status first-start begin", flush=True)


def first_start_shaders(environment: dict) -> None:
    """The driver will convert the game's shaders at this start (Kiln's cache folder holds none yet): the app says so for a
    game whose profile has a first-start text, until its window opens."""
    cache = environment.get("IDM_SHADER_CACHE")
    if cache and not any(Path(cache).glob("*.kc")):
        print("status first-start shaders", flush=True)


def apply_gog_script(wine: Path, environment: dict, exe: Path, note, dependencies: str = "basic") -> None:
    """Once per install and prefix: a changed script, game folder or prefix applies it again."""
    folder, script = exe.parent, None
    for _ in range(4):
        found = sorted(folder.glob("goggame-*.script"))
        if found:
            script = found[0]
            break
        folder = folder.parent
    if script is None:
        return
    done_file = made(GOG, private=True) / "scripts-applied.json"
    try:
        done = json.loads(done_file.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        done = {}
    # "v2": dependencies were added, so games stamped before that are checked once more.
    stamp = f"v2|{dependencies}|{setup_key(environment['WINEPREFIX'])}|{script.stat().st_mtime_ns}"
    legacy = f"v2|{dependencies}|{environment['WINEPREFIX']}|{script.stat().st_mtime_ns}"
    # Keyed by the script's path, relative to the data folder when the game is inside it (in a setup's C:).
    key = data_relative(script)
    if done.get(key) in (stamp, legacy) or done.get(str(script)) in (stamp, legacy):
        return
    first_start_begins()
    try:
        steps = gog_registry_steps(script)
    except (OSError, ValueError, AttributeError) as error:
        note(f"GOG install steps were not read: {error}")
        return
    dependencies_ok = dependencies == "none" or install_gog_dependencies(script.stem.split("-", 1)[-1], wine, environment,
                                                                         note, dependencies == "full")
    failed = 0
    for step in steps:
        failed += subprocess.run([str(wine), "reg", *step], env=environment, check=False,
                                 stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode != 0
    if steps:
        note(f"GOG install steps: {len(steps) // 2} registry entries set" + (f", {failed} failed" if failed else ""))
    if not failed and dependencies_ok:
        done.pop(str(script), None)
        done[key] = stamp
        done_file.write_text(json.dumps(done, indent=1), encoding="utf-8")


def read_fuel(path: Path) -> dict:
    """Amazon's fuel.json is JSON5 in places (comments, trailing commas)."""
    text = path.read_text(encoding="utf-8-sig")
    try:
        return json.loads(text)
    except ValueError:
        text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
        text = re.sub(r'^\s*//.*$', "", text, flags=re.M)
        return json.loads(re.sub(r",\s*([}\]])", r"\1", text))


def apply_amazon_setup(wine: Path, environment: dict, exe: Path, note) -> None:
    """fuel.json's PostInstall steps (redistributables), once per install and prefix, as Heroic's nile setup runs
    them after an install or import. DirectX's installer exits 24 under Wine: its libraries are unpacked
    as for older games instead. .NET installers are left out: .NET programs run on Wine Mono."""
    folder, fuel = exe.parent, None
    for _ in range(4):
        if (folder / "fuel.json").is_file():
            fuel = folder / "fuel.json"
            break
        folder = folder.parent
    if fuel is None:
        return
    done_file = made(STORES / "Amazon", private=True) / "setup-applied.json"
    try:
        done = json.loads(done_file.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        done = {}
    stamp = f"v1|{setup_key(environment['WINEPREFIX'])}|{fuel.stat().st_mtime_ns}"
    legacy = f"v1|{environment['WINEPREFIX']}|{fuel.stat().st_mtime_ns}"
    key = data_relative(fuel)   # relative to the data folder when the game is in a setup's C:
    if done.get(key) in (stamp, legacy) or done.get(str(fuel)) in (stamp, legacy):
        return
    first_start_begins()
    try:
        steps = read_fuel(fuel).get("PostInstall") or []
    except (OSError, ValueError, AttributeError) as error:
        note(f"Amazon install steps were not read: {error}")
        return
    ran = failed = 0
    for step in steps:
        command = str(step.get("Command") or "").replace("\\", "/")
        if not command:
            continue
        name = command.rsplit("/", 1)[-1].lower()
        if "dxsetup" in name or "directx" in command.lower():
            if "DirectX" not in installed_runtimes(Path(environment["WINEPREFIX"])):
                print("status Preparing DirectX for the game (only once)", flush=True)
                try:
                    install_runtimes(["DirectX"], wine, environment, note)
                except (OSError, ValueError, KeyError, IndexError, subprocess.SubprocessError) as error:
                    note(f"DirectX was not installed, trying again next launch: {error}")
                    return
            continue
        if any(word in name for word in ("dotnet", "ndp", "netfx")):
            note(f"Amazon install step left out: {command} (.NET runs on Wine Mono)")
            continue
        program = folder / command
        if not program.is_file():
            note(f"Amazon install step not found: {command}")
            failed += 1
            continue
        args = [str(arg) for arg in (step.get("Args") or [])]
        valid = step.get("ValidReturns") or [0]
        print(f"status Installing {program.name} for the game (only once)", flush=True)
        try:
            code = subprocess.run([str(wine), str(program), *args], env=environment, cwd=str(folder), check=False,
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=600).returncode
        except subprocess.TimeoutExpired:
            code = None
        ran += 1
        # macOS keeps only the low 8 bits of a Windows exit code (3010, "restart needed", arrives as 194).
        if code is None or (code not in valid and code not in {int(v) & 0xFF for v in valid}):
            failed += 1
            note(f"Amazon install step {command} " + ("took over 10 minutes" if code is None else f"exited {code}"))
    if ran or failed:
        note(f"Amazon install steps: {ran} run" + (f", {failed} failed" if failed else ""))
    # Marked done even after a failed step (as Heroic runs them once): a broken installer must not run every launch.
    done.pop(str(fuel), None)
    done[key] = stamp
    done_file.write_text(json.dumps(done, indent=1), encoding="utf-8")


def inside_app_bundle(path: Path) -> bool:
    return any(part.endswith(".app") for part in path.parts)


# Run with Trace (debug builds). Presets ship beside this script
# and Application Support/MGT Launcher/Trace Presets.json adds or replaces them by id. Each traced run gets its own
# folder in Logs/Traces; nothing about it is saved in the game's record.
TRACE_FILE_LIMIT = 2 << 30          # the Wine log stops growing here
TRACE_MIN_FREE = 10 << 30           # and when the disk has less than this free
TRACE_BUFFER = 64 << 20             # the game's output waiting for a slow disk; more is left out and counted
# Channels that can carry sign-in data (web requests, credentials, cryptography): always off in a trace, whatever a
# preset or the user's file says (Wine keeps the last setting for a channel).
TRACE_FORBIDDEN = ("winhttp", "httpreq", "wininet", "webservices", "secur32", "schannel", "bcrypt", "crypt",
                   "cryptnet", "dpapi", "cred", "credui", "rsaenh", "ncrypt")


def trace_presets() -> tuple[str, list[dict]]:
    """The default preset's id and every preset, the user's file over the shipped one."""
    return load_presets("trace-presets.json", "Trace Presets.json", "standard")


def load_presets(shipped_name: str, user_name: str, fallback: str) -> tuple[str, list[dict]]:
    """Run with Trace's and Run with Log's presets: the file beside this script, with the user's file in the data
    folder adding or replacing entries by id."""
    shipped = json.loads((Path(__file__).resolve().parent / shipped_name).read_text())
    presets = {p["id"]: p for p in shipped.get("presets", []) if isinstance(p, dict) and p.get("id")}
    order = [p["id"] for p in shipped.get("presets", []) if isinstance(p, dict) and p.get("id")]
    default = shipped.get("default", fallback)
    user = SETTINGS / user_name
    if user.is_file():
        try:
            mine = json.loads(user.read_text())
            for preset in mine.get("presets", []):
                if isinstance(preset, dict) and preset.get("id"):
                    if preset["id"] not in presets:
                        order.append(preset["id"])
                    presets[preset["id"]] = {**presets.get(preset["id"], {}), **preset}
            default = mine.get("default", default) if mine.get("default") in presets else default
        except (OSError, ValueError, AttributeError):
            pass
    return default, [presets[i] for i in order]


def trace_winedebug(channels: str, xbox: bool) -> str:
    parts = [c.strip() for c in channels.split(",") if c.strip()]
    if xbox and not any(c.lstrip("+-").split("+")[-1] == "gdkc" for c in parts):
        parts.append("+gdkc")
    parts += [f"-{name}" for name in TRACE_FORBIDDEN]
    return ",".join(parts)


def trace_folder(title: str, preset_id: str, kind: str = "Traces") -> Path:
    safe = re.sub(r'[/:\\*?"<>|]', "-", title).strip() or "game"
    folder = LOGS / kind / f"{safe} {time.strftime('%Y-%m-%d %H-%M-%S')} {preset_id}"
    folder.mkdir(parents=True, exist_ok=True)
    return folder


def driver_log_variables(folder: Path, graphics: str, dxvk: str) -> dict[str, str]:
    """The chosen graphics driver's own log into `folder` (Run with Trace, and Run with Log's driverLogs)."""
    out: dict[str, str] = {}
    if graphics == "dxvk":
        out["DXVK_LOG_PATH"] = windows_path(folder)
        out["DXVK_LOG_LEVEL"] = dxvk
    if graphics in ("mullion", "mullion-next"):
        out["MULLION_LOG_PATH"] = str(folder)
        out["MULLION_DIAG_PATH"] = str(folder)
        out["MULLION_TRACE_DIR"] = str(folder)
    if graphics in DXMTS:
        out["DXMT_LOG_PATH"] = str(folder)
    out["WINEMETALGL_LOG_FILE"] = f"{folder}/"
    return out


# Run with Log (debug builds): a normal start, also inside an open store launcher, with Wine's light channels and the
# drivers' own logs for that start only. Presets ship beside this script (log-presets.json) and
# Application Support/MGT Launcher/Log Presets.json adds or replaces them by id. Each run gets its own folder in
# Logs/Runs; nothing about it is saved in the game's record.
LOG_RUN_ALWAYS_OFF = ("warn-module", "warn-keyboard")   # see the Log detail note in launch()


def log_presets() -> tuple[str, list[dict]]:
    return load_presets("log-presets.json", "Log Presets.json", "wine")


def log_run_variables(preset: dict, folder: Path, graphics: str, xbox: bool) -> dict[str, str]:
    """The variables a Run with Log preset adds to the game's own for one start. They go in with the game's variables,
    so they win over them and reach a store launcher's per-program settings too."""
    out: dict[str, str] = {}
    channels = str(preset.get("winedebug", "")).strip()
    if channels:
        out["WINEDEBUG"] = trace_winedebug(",".join([channels, *LOG_RUN_ALWAYS_OFF]), xbox)
    if preset.get("driverLogs"):
        out.update(driver_log_variables(folder, graphics, str(preset.get("dxvk", "info"))))
    for key, value in (preset.get("env") or {}).items():
        out[str(key)] = (str(value).replace("{folderWindows}", windows_path(folder)).replace("{folder}", str(folder)))
    return out


def log_run_summary(folder: Path, preset: dict, variables: dict, exe, graphics: str, store: bool) -> None:
    """summary.txt of a Run with Log, written when it starts (a run handed to a store launcher's session has no end
    here); a run started on its own gets trace_summary's at its end."""
    lines = [f"preset: {preset['id']} ({preset.get('title', '')})", f"program: {exe}", f"graphics: {graphics}",
             "started inside the open store launcher: the game's output is the Wine log in this folder" if store else
             "started on its own: the game's output is wine.log"]
    lines += [f"{key}: {value}" for key, value in sorted(variables.items())]
    (folder / "summary.txt").write_text("\n".join(lines) + "\n")


def run_traced(command: list[str], cwd, env: dict, pass_fds, log_path: Path) -> tuple[int, int, str]:
    """Runs the game with its output drained into `log_path` up to the limits (a pipe left undrained would stop the
    game, so the reader never stops reading; past a limit it only stops writing). Reading and writing are two threads
    with up to TRACE_BUFFER bytes between them: a slow or stalled disk (the Logs folder may be on a flash drive) never
    holds up the game; what doesn't fit is left out and counted. Returns the exit code, the bytes written and why
    writing stopped ("" when it did not)."""
    import queue
    import threading
    process = subprocess.Popen(command, cwd=cwd, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                               pass_fds=pass_fds)
    state = {"written": 0, "stopped": "", "buffered": 0, "dropped": 0}
    chunks: "queue.Queue[bytes | None]" = queue.Queue()
    lock = threading.Lock()

    def read() -> None:
        while True:
            chunk = process.stdout.read1(1 << 16) if hasattr(process.stdout, "read1") else process.stdout.read(1 << 16)
            if not chunk:
                break
            with lock:
                if state["stopped"]:
                    continue
                if state["buffered"] + len(chunk) > TRACE_BUFFER:
                    state["dropped"] += len(chunk)
                    continue
                state["buffered"] += len(chunk)
            chunks.put(chunk)
        chunks.put(None)

    def write() -> None:
        try:
            out = log_path.open("wb")
        except OSError as error:
            with lock:
                state["stopped"] = f"the log can't be written: {error.strerror or error}"
            while chunks.get() is not None:
                pass
            return
        with out:
            checked = 0
            told = 0
            while (chunk := chunks.get()) is not None:
                with lock:
                    state["buffered"] -= len(chunk)
                    dropped = state["dropped"]
                if state["stopped"]:
                    continue
                if dropped > told:
                    out.write(f"\n[MGT Launcher: {dropped - told} bytes left out here, the disk was too slow]\n".encode())
                    told = dropped
                if state["written"] + len(chunk) > TRACE_FILE_LIMIT:
                    state["stopped"] = f"the log reached {TRACE_FILE_LIMIT / (1 << 30):g} GB"
                elif state["written"] - checked > (64 << 20):
                    checked = state["written"]
                    if shutil.disk_usage(log_path.parent).free < TRACE_MIN_FREE:
                        state["stopped"] = f"less than {TRACE_MIN_FREE >> 30} GB free on the disk"
                if state["stopped"]:
                    out.write(f"\n[MGT Launcher: the trace stops here: {state['stopped']}; the game kept running]\n".encode())
                    continue
                try:
                    out.write(chunk)
                except OSError as error:   # the disk was pulled out: the game goes on
                    state["stopped"] = f"the log can't be written: {error.strerror or error}"
                    continue
                state["written"] += len(chunk)

    reader = threading.Thread(target=read, daemon=True)
    writer = threading.Thread(target=write, daemon=True)
    reader.start()
    writer.start()
    code = process.wait()
    reader.join(timeout=30)
    writer.join(timeout=30)
    return code, state["written"], state["stopped"]



def trace_summary(folder: Path, preset: dict, env: dict, wine_root: Path, prefix, graphics: str, exe, code: int,
                  seconds: float, written: int, stopped: str) -> None:
    """summary.txt of a traced run (Mullion's own records are in the trace folder already: MULLION_DIAG_PATH)."""
    lines = [f"preset: {preset['id']} ({preset.get('title', '')})",
             f"program: {exe}", f"Wine: {wine_root}", f"Wine setup: {prefix}", f"graphics: {graphics}",
             f"exit code: {code}", f"ran: {seconds:.0f} s", f"Wine log: {written / (1 << 20):.1f} MB"
             + (f" (stopped: {stopped})" if stopped else ""),
             f"WINEDEBUG: {env.get('WINEDEBUG', '')}"]
    for key in ("DXVK_LOG_LEVEL", "MULLION_LOG_PATH"):
        if env.get(key):
            lines.append(f"{key}: {env[key]}")
    for key in sorted((preset.get("env") or {})):
        lines.append(f"{key}: {env.get(key, '')}")
    (folder / "summary.txt").write_text("\n".join(lines) + "\n")



def driver_log_environment(log_level: str, driver_log: bool, driver_lib: Path | None = None) -> dict[str, str]:
    """The Vulkan drivers' own logging, set in both directions. Play (driver_log off) keeps MoltenVK
    errors, because MGT Launcher counts error lines to tell a failed start; Log detail never raises it.

    KosmicKrisp (wolf2-test build) writes "kkdbg:" lines to stderr and, with its log on, also appends
    kk-compat.log next to its dylib. For the bundled copy that is inside the signed app
    (Resources/graphics/kosmickrisp), which must never be written to, so its log stays off for Test Run too;
    a custom copy in Drivers/ logs in its own folder."""
    if driver_log:
        mvk = {"errors": "1", "normal": "2"}.get(log_level, "3")
    else:
        mvk = "1"
    kosmic_ok = driver_log and driver_lib is not None and not inside_app_bundle(driver_lib)
    return {"MVK_CONFIG_LOG_LEVEL": mvk, "KK_COMPAT_LOG": "1" if kosmic_ok else "0"}


def setup_of_process(files: list[str], prefix_folders: set, own_server: str) -> str:
    """Whose Wine process this is, from the paths it has open (its folder, its program and the files it maps): "own" for
    the setup being started, "other" for another setup, "" when the paths don't say. The Wine server's folder counts first:
    each setup has its own (/tmp/.wine-<uid>/server-<dev>-<inode>), its programs keep files of it mapped, also after that
    server has ended. A program's folder or file inside the setup counts next (whole folder names)."""
    servers = {match.group(1) for path in files if (match := re.search(r"/\.wine-\d+/(server-[0-9a-f]+-[0-9a-f]+)(?:/|$)", path))}
    if servers:
        return "own" if own_server in servers else "other"
    inside = any(path == folder or path.startswith(folder + "/") for path in files for folder in prefix_folders)
    return "own" if inside else ""


def kill_prefix_wine(prefix: Path, wine_root: Path) -> None:
    """Stop this setup's Wine programs that are left behind after its Wine server has already exited. Other setups are left
    alone, also on the same Wine: a store launcher or a game that is open there goes on (until 2026-12-24 every start ended
    the Wine servers of all of them)."""
    try:
        own_server = wineserver_socket(prefix).parent.name
    except OSError:
        own_server = ""   # a setup that is not made yet has no programs, but a folder of that name may be a link
    folders = {folder.rstrip("/") for folder in (str(prefix), os.path.realpath(prefix))}
    needles = (str(prefix), str(wine_root))
    listing = subprocess.run(
        ["ps", "-ax", "-o", "pid=,command="],
        capture_output=True, text=True, errors="replace", check=False,
    )
    candidates = []
    for line in listing.stdout.splitlines():
        pid_text, _, command = line.strip().partition(" ")
        # A Windows program shows its Windows path ("C:\\windows\\system32\\services.exe").
        if pid_text.isdigit() and int(pid_text) != os.getpid() and (
                "winedevice" in command or "wineserver" in command or re.match(r"\s*\"?[A-Za-z]:\\", command)
                or any(needle in command for needle in needles)):
            candidates.append(pid_text)
    if not candidates:
        return
    probe = subprocess.run(
        ["lsof", "-nP", "-a", "-p", ",".join(candidates), "-d", "cwd,txt", "-Fn"],
        capture_output=True, text=True, errors="replace", check=False,
    )
    files: dict[int, list[str]] = {}
    current: list[str] = []
    for line in probe.stdout.splitlines():   # "p<pid>", then one "n<path>" per file
        if line.startswith("p"):
            current = files.setdefault(int(line[1:]), [])
        elif line.startswith("n"):
            current.append(line[1:])
    for pid, paths in files.items():
        if setup_of_process(paths, folders, own_server) == "own":
            with contextlib.suppress(ProcessLookupError, PermissionError):
                os.kill(pid, signal.SIGKILL)


def ensure_chroma_library(game: Path) -> bool:
    """DOOM calls into this library during startup. A missing file jumps to address 0."""
    dll = game / "CChromaEditorLibrary.dll"
    if dll.is_file():
        return False
    disabled = game / "CChromaEditorLibrary.dll.disabled"
    if disabled.is_file():
        disabled.replace(dll)
        return True
    return False


def is_problem(text: str) -> bool:
    folded = text.lower()
    if "exited" in folded:
        tail = folded.strip().split()[-1]
        try:
            return int(tail) != 0
        except ValueError:
            return True
    return any(needle in folded for needle in ("cannot", "failed", "not found", "error", "exception", "not saved"))


def driver_archs(library: Path) -> str:
    completed = subprocess.run(
        ["/usr/bin/lipo", "-archs", str(library)],
        capture_output=True, text=True, check=False,
    )
    found = completed.stdout.split()
    ordered = [name for name in ("arm64", "x86_64") if name in found]
    ordered.extend(name for name in found if name not in ordered)
    return ", ".join(ordered)


def driver_header(name: str, kind: str, version: str, archs: str, library: Path) -> str:
    digest = hashlib.sha256(library.read_bytes()).hexdigest()[:12]
    detail = " ".join(part for part in (kind.strip(), version.strip()) if part)
    arch = archs.strip() or driver_archs(library) or "unknown"
    label = name.strip() or "KosmicKrisp (patched)"
    return f"log driver: {label} · {detail} · {arch} · sha256 {digest} · {library}"


def secret_arguments() -> list[str]:
    """Store login arguments (Epic) from MGT_SECRET_ARGS: appended to the game, never printed."""
    raw = os.environ.pop("MGT_SECRET_ARGS", "")
    if not raw:
        return []
    try:
        values = json.loads(raw)
    except ValueError:
        return []
    return [str(value) for value in values] if isinstance(values, list) else []


def image_file_descriptors(environment: dict) -> tuple[int, ...]:
    """Open files the game process must inherit. A store client that decrypts a game's program (Xodus for the
    Xbox store) starts us with WINE_DLL_FILE_MAP="<fd>:<NT path>|..." and those descriptors open; Wine loads the
    program from them. subprocess closes every inherited descriptor unless it is listed here."""
    fds = []
    for entry in environment.get("WINE_DLL_FILE_MAP", "").split("|"):
        number = entry.split(":", 1)[0].strip()
        if number.isdigit():
            try:
                os.fstat(int(number))
            except OSError:
                continue
            fds.append(int(number))
    return tuple(fds)


def launch(game: Path | None, display: str | None, metal_hud: bool,
           msync: bool, debug: bool = False, log_level: str = "normal", game_exe: str | None = None,
           executable: Path | None = None, vulkan_name: str = "", vulkan_kind: str = "",
           vulkan_version: str = "", vulkan_archs: str = "", vulkan_lib: Path | None = None,
           vulkan_icd: Path | None = None, extra_args: str = "", extra_env: dict | None = None,
           workdir: Path | None = None, launch_title: str = "", profile: str = "generic",
           loader_debug: bool = False, log_path: Path | None = None, prefix: Path | None = None,
           driver_log: bool = True, graphics: str = "vulkan", detailed_log: bool = False,
           gog_dependencies: str = "basic", dll_overrides: str = "", hi_res: bool = False,
           capture_displays: bool = False, nvidia_dlss: bool = False, windows_version: str = "",
           trace: str = "", setup_as_is: bool = False, app_windows_version: str | None = None,
           app_windows_version_program: str = "", log_run: str = "",
           machine_name: str = "", environment_out: dict | None = None, before_start=None,
           hide_wine: bool = False, keep_wine_visible: bool = False, launcher_session: bool = False, translator: str = "fex",
           join: bool = False, cache_base: Path | None = None, cache_folder: Path | None = None,
           cache_program: str = "", virtual_monitor: str = "") -> int:
    """environment_out: nothing is started or stopped and the setup is not prepared; the environment this start would
    hand to the program is put into the dict (the per-program settings of a store launcher's games are made from
    it). What the graphics choice itself adds stays: its cache and log folders, a missing MTLd3D marker in the setup.
    translator: what runs 64-bit x86 programs, "fex" or "crossarchitecture" (apply_translator).
    hide_wine: Wine's own functions are hidden from the game unless it has anti-cheat or a choice of its own; DLSS hides
    them too. keep_wine_visible: anti-cheat is known, so neither does. launcher_session: the start of a store launcher whose games
    have their own sections in the per-program settings.
    cache_base, cache_folder: where this start keeps its shader caches (prepare_cache); without them, the usual folders.
    cache_program: the name of the game's .exe, for Mullion's Metal cache (cache_variables).
    virtual_monitor: "1280x720": a Test Run whose program sees only one screen of that size (set_virtual_monitor); not with join.
    before_start(environment, note, wine): called once the environment is complete, right before the program starts.
    join: the program is started inside the setup's Wine session that is already running (a store launcher that is
    open): nothing is stopped, the setup is not prepared, and the
    call returns as soon as the program has been handed to the session. The program is created by Wine's own
    start.exe, so the launcher's Wine gives it its folder's settings (the per-program settings file)."""
    if log_level not in {"errors", "normal", "verbose"}:
        log_level = "normal"
    if environment_out is not None:
        debug, trace = False, ""
    origin = time.monotonic()
    log_file = None
    if debug:
        ensure_support()
        log_file = (log_path or logs_folder() / "launch-trace.log").open("w", encoding="utf-8", buffering=1)
    seen: dict[str, int] = {}

    def emit(line: str, *, problem: bool = False, keep: bool = False) -> None:
        if environment_out is not None:
            return
        if not keep:
            if log_level == "errors" and not problem:
                return
            if log_level == "normal" and not problem and not line.startswith("log "):
                return
        count = seen.get(line, 0) + 1
        seen[line] = count
        if count > 2 or (count == 2 and log_level != "verbose"):
            return
        shown = line if count == 1 else f"{line} (repeating)"
        print(shown, flush=True)
        if log_file is not None and count == 1:
            log_file.write(line + "\n")
            log_file.flush()

    def mark(label: str) -> None:
        emit(f"log {time.monotonic() - origin:7.2f}s {label}", problem=is_problem(label))

    wine_root, icd, frameworks, kosmic = resolve_engine()
    requested = vulkan_lib is not None or vulkan_icd is not None
    if vulkan_lib is not None and vulkan_icd is not None and vulkan_lib.is_file() and vulkan_icd.is_file():
        icd, frameworks, kosmic = vulkan_icd, vulkan_lib.parent, vulkan_lib
        fallback = False
    elif requested:
        # The app decides the driver, including the macOS 26 gate for KosmicKrisp. Never swap silently.
        missing = vulkan_lib if vulkan_lib is None or not vulkan_lib.is_file() else vulkan_icd
        raise FileNotFoundError(f"Vulkan driver file not found: {missing}")
    else:
        vulkan_name, vulkan_kind, vulkan_version, vulkan_archs = "KosmicKrisp (patched)", "KosmicKrisp", "", ""
    ensure_support()
    emit(driver_header(vulkan_name or "KosmicKrisp (patched)", vulkan_kind or "KosmicKrisp", vulkan_version, vulkan_archs, kosmic), keep=True)

    other_game = executable is not None
    if other_game:
        exe = executable.expanduser().resolve()
        if not exe.is_file():
            raise FileNotFoundError(f"No executable at {exe}")
        if workdir is not None:
            chosen = workdir.expanduser()
            if chosen.is_dir():
                cwd = chosen.resolve()
            else:
                emit(f"log launch: working folder {chosen} is missing, using {exe.parent}", keep=True, problem=True)
                cwd = exe.parent
        else:
            cwd = exe.parent
        mark(f"executable {exe.name}")
    else:
        if game is None:
            raise FileNotFoundError("No game folder")
        game = locate_game(game)
        if ensure_chroma_library(game):
            mark("restored CChromaEditorLibrary.dll")
        elif not (game / "CChromaEditorLibrary.dll").is_file():
            mark("CChromaEditorLibrary.dll is missing")
        mark(f"game folder {game}")
        # --game-exe: another program of the game in its folder (a profile renderer, e.g. DOOMx64.exe for OpenGL).
        exe = game / (game_exe or EXE_NAME)
        if not exe.is_file():
            raise FileNotFoundError(f"No {exe.name} in {game}")
        if game_exe:
            mark(f"executable {exe.name}")
        cwd = game
    added: list[str] = []
    if extra_args.strip():
        try:
            added = shlex.split(extra_args, posix=True)
        except ValueError as error:
            emit(f"log launch: arguments were not used ({error})", keep=True, problem=True)
    if launch_title.strip():
        emit(f"log launch: shortcut {launch_title.strip()}", keep=True)
    emit(f"log launch: driver {vulkan_name or 'KosmicKrisp (patched)'} {kosmic}", keep=True)
    if added:
        emit("log launch: args " + extra_args.strip(), keep=True)
    cache, cache_problem = prepare_cache(graphics, cache_base, cache_folder, cache_program)
    if cache_problem:
        # A planned start (a launcher's game) and a plain Vulkan driver, whose cache is small, use the usual folders.
        if environment_out is None and graphics != "vulkan":
            emit(f"log launch: the shader cache can't be used, {cache_problem}; nothing started", keep=True, problem=True)
            return 1
        emit(f"log launch: the shader cache can't be used, {cache_problem}; the usual folder is used", keep=True, problem=True)
    log_dir = None
    log_preset = None
    if log_run and not debug and not trace:
        default_id, presets = log_presets()
        log_preset = next((p for p in presets if p["id"] == log_run), None)
        if log_preset is None:
            emit(f"log launch: log preset {log_run!r} not found; the default ({default_id}) instead", keep=True, problem=True)
            log_preset = next((p for p in presets if p["id"] == default_id), presets[0])
        log_dir = trace_folder(launch_title or (exe.stem if exe else "game"), log_preset["id"], "Runs")
        variables = log_run_variables(log_preset, log_dir, graphics, bool(os.environ.get("WINE_DLL_FILE_MAP")))
        if environment_out is not None:
            # Planned for a store launcher's session: the store Wine writes the game's output into the run's folder
            # (the settings patch's program log).
            variables.update({"MGT_WINE_LOG_FILE": "1", "MGT_PROGRAM_LOG_DIR": str(log_dir)})
        extra_env = {**(extra_env or {}), **variables}
        (LOGS / "Runs/.last").write_text(log_dir.name)   # its name: the Logs folder can move
        log_run_summary(log_dir, log_preset, variables, exe, graphics, environment_out is not None)
        emit(f"log launch: Run with Log {log_preset['id']} ({log_preset.get('title', '')}) into {log_dir}", keep=True)
    if extra_env:
        emit("log launch: env " + " ".join(f"{key}={value}" for key, value in extra_env.items()), keep=True)
        extra_env = expand_groups(extra_env, wine_root, emit)
        if cache:
            # The game's shader cache location decides, whatever the game, its groups or its profile still name.
            extra_env, unused = without_cache_folders(extra_env, graphics, cache)
            if unused:
                emit("log launch: not used, the shader cache location decides: " + ", ".join(unused), keep=True)
        # {gameFolder} in a group's or the game's own variables: the folder of the game's .exe, so a value follows the
        # game to another drive (shader caches next to the game). Profiles' variables get it earlier.
        if exe is not None and any("{gameFolder}" in str(value) for value in extra_env.values()):
            folder = str(exe.parent)
            extra_env = {key: str(value).replace("{gameFolder}", folder) for key, value in extra_env.items()}
            emit(f"log launch: {{gameFolder}} is {folder}", keep=True)
            if environment_out is None and (problem := make_cache_folders(extra_env)):
                emit(f"log launch: the shader caches next to the game are not used, {problem}; the usual folders are used", keep=True, problem=True)
        extra_env = with_hidden_files(extra_env, exe, emit)
        # The graphics call log (debug builds' "Log calls"; MGT DXMT's patch 0017, Mullion's 0010):
        # MGT_CALL_LOG=1 gives the driver one folder, Logs/Calls, as the Windows path it writes <program>_calls.log into.
        # A game's own MGT_CALL_LOG_DIR wins.
        if extra_env.get("MGT_CALL_LOG") == "1" and not extra_env.get("MGT_CALL_LOG_DIR"):
            calls = logs_folder("Calls")
            extra_env["MGT_CALL_LOG_DIR"] = windows_path(calls)
            emit(f"log launch: graphics call log into {calls}", keep=True)
    emit(f"log launch: working {cwd}", keep=True)
    prefix = prefix or shared_prefix()
    icd_name = "vulkan-icd.json"
    if environment_out is not None:
        icd_name = "vulkan-icd-" + hashlib.sha1(data_relative(kosmic).encode()).hexdigest()[:10] + ".json"
    environment = wine_environment(prefix, icd, frameworks, kosmic, wine_root, metal_hud, msync, icd_name=icd_name)
    if (extra_env or {}).get("MGT_FIRST_PROGRAM_NUMBER"):
        environment["MGT_FIRST_PROGRAM_NUMBER"] = str(extra_env["MGT_FIRST_PROGRAM_NUMBER"])
    if (extra_env or {}).get("MGT_STABLE_MACHINE") == "0":
        # The same switch for one game: the Mac's own values in the Wine session it starts. The setup's MachineGuid and
        # volume serials are in its registry and stay.
        for name in [name for name in environment if name.startswith("WINE_MGT_")]:
            del environment[name]
        environment["WINE_MGT_NETWORK_SEED"] = "0"
    if machine_name and not setup_as_is and "WINE_MGT_COMPUTER_NAME" in environment:
        # This game's machine name (game window › Windows PC): wineboot sets it when the setup's Wine session starts
        # (our Wine patch 0055); a session already running for another game keeps its own name until it ends.
        environment["WINE_MGT_COMPUTER_NAME"] = machine_name
        try:
            running = wineserver_socket(prefix).exists()
        except OSError:
            running = False
        emit(f"log launch: machine name {machine_name}" + (" (this setup's Wine session is already running: its"
             " name stays until it ends)" if running else ""), keep=True)
    # MSync (our Wine patches 0067-0073, on unless WINEMSYNC=0) and thread QoS (WINE_THREAD_QOS) are read by the
    # wineserver and every Wine process, which must agree: a game's own value goes in before the first Wine process
    # (the prefix steps below start the wineserver), not only into the game's environment.
    for key in ("WINEMSYNC", "WINEWFUSYNC", "WINE_THREAD_QOS"):
        if extra_env and key in extra_env:
            environment[key] = str(extra_env[key])
    # The time zone, like the sync settings, is read by the first Wine process of the session: a game's own TZ goes in
    # here, and MGT_KEEP_WINE_TIME_ZONE=1 (a game's or a group's variable) leaves the zone to Wine as before.
    if extra_env and extra_env.get("TZ"):
        environment["TZ"] = str(extra_env["TZ"])
    elif extra_env and str(extra_env.get("MGT_KEEP_WINE_TIME_ZONE", "")) == "1":
        if os.environ.get("TZ"):
            environment["TZ"] = os.environ["TZ"]
        else:
            environment.pop("TZ", None)
    zone = environment.get("TZ", "")
    whose = ("the game's own" if extra_env and extra_env.get("TZ") else
             "the Mac's" if zone == mac_time_zone() else "set outside the launcher")
    emit(f"log launch: time zone {zone} ({whose})" if zone else "log launch: time zone left to Wine", keep=True)
    # as Wine decides: unset is on, otherwise atoi() of the value
    sync_value = re.match(r"\s*[+-]?\d*", environment.get("WINEMSYNC", environment.get("WINEWFUSYNC", "1"))).group().strip()
    sync_off = not sync_value.lstrip("+-") or int(sync_value) == 0
    emit(f"log launch: MSync {'off' if sync_off else 'on'}"
         + (f", thread QoS {environment['WINE_THREAD_QOS']}" if environment.get("WINE_THREAD_QOS") else ""), keep=True)
    # Log detail: Minimal and Normal keep Wine quiet except real errors; Verbose shows Wine's
    # warnings and the drivers' debug output too. Never the module channel's warnings: its dyld error lines grow with
    # the app's path, and past Wine's line limit its debug output aborts the game. Nor the keyboard channel's: games that
    # name every possible key code each frame (Space Marine: 40,000 a second) get one warning per code Wine cannot name
    # (codes no keyboard has; Windows answers those silently). A game's own WINEDEBUG variable still wins.
    environment["WINEDEBUG"] = {"errors": "-all", "normal": "err+all,fixme-all,warn-all"}.get(
        log_level, "+timestamp,err+all,warn+all,warn-module,warn-keyboard,fixme-all")
    environment.update(driver_log_environment(log_level, driver_log, kosmic))
    for note in graphics_environment(graphics, wine_root, environment, detailed_log,
                                     (extra_env or {}).get("MGT_APPLE_OPENGL") == "1", vulkan_kind,
                                     (extra_env or {}).get("MGT_MTLD3D_SHADER_CACHE") != "0", own_cache=bool(cache)):
        emit(f"log launch: {note}", keep=True)
    # A driver from Application Support/MGT Launcher/Drivers on a Direct3D path (debug builds: DXVK on a drop-in
    # driver) gets shader cache folders of its own: one cache per driver.
    drop_in = SUPPORT / "Drivers"
    modules = os.environ.get("MGT_DXVK_ROOT", "")
    from_drop_in = [Path(p).resolve() for p in (kosmic, modules) if p and str(Path(p).resolve()).startswith(str(drop_in.resolve()) + "/")]
    if graphics == "dxvk" and from_drop_in:
        # the folder in Drivers (the driver's library sits in it; a modules folder is it)
        first = from_drop_in[0]
        driver_id = drop_in_cache_name(first if first.is_dir() else first.parent)
        if environment.get("DXVK_SHADER_CACHE_PATH"):
            folder = SUPPORT / "Driver Caches" / driver_id / "dxvk"
            folder.mkdir(parents=True, exist_ok=True)
            environment["DXVK_SHADER_CACHE_PATH"] = windows_path(folder)
        if environment.get("MESA_SHADER_CACHE_DIR"):
            folder = SUPPORT / "Driver Caches" / driver_id / "mesa"
            folder.mkdir(parents=True, exist_ok=True)
            environment["MESA_SHADER_CACHE_DIR"] = str(folder)
        emit(f"log launch: drop-in driver {driver_id}: its own shader caches in {SUPPORT / 'Driver Caches' / driver_id}", keep=True)
    if graphics in DXMTS and not cache and (own := own_dxmt_cache(graphics, wine_root, exe.name if exe else "")):
        environment["DXMT_SHADER_CACHE_PATH"] = str(own)
        emit(f"log launch: this DXMT's own shader cache in {own}", keep=True)
    dlss_folder = None
    if nvidia_dlss and graphics in MULLIONS + DXMTS + ("d3dmetal",) and not dlss_fits(extra_env, graphics):
        # The whole of DLSS, its modules too
        nvidia_dlss = False
        emit("log launch: DLSS stays off: it needs an NVIDIA RTX card, and another graphics card is chosen for this game",
             keep=True, problem=True)
    vulkan_ngx = None
    if nvidia_dlss and graphics == "vulkan":
        # a Vulkan driver with its own NGX core (MGT Kiln); any other has no DLSS
        vulkan_ngx = vulkan_dlss_folder(kosmic)
        if vulkan_ngx is None:
            nvidia_dlss = False
            emit("log launch: DLSS stays off: this Vulkan driver has no DLSS", keep=True, problem=True)
        elif not dlss_fits(extra_env):
            vulkan_ngx, nvidia_dlss = None, False
            emit("log launch: DLSS stays off: it needs an NVIDIA RTX card, and another graphics card is chosen for this game",
                 keep=True, problem=True)
        else:
            vulkan_dlss_environment(environment, vulkan_ngx)
            emit("log launch: DLSS on (the Vulkan driver's own NGX core and NVAPI; NVIDIA GPU shown to the game, "
                 "upscaling on MetalFX)", keep=True)
    if nvidia_dlss and graphics in MULLIONS + DXMTS:
        dlss_folder = dlss_environment(wine_root, environment, graphics)
        emit("log launch: DLSS on (NVIDIA GPU shown to the game, upscaling on MetalFX"
             + ("; DXMT: Direct3D 11 games only)" if graphics in DXMTS and not dxmt_dlss_has_direct3d12(dlss_folder) else ")"),
             keep=True)
        if graphics in DXMTS and (extra_env or {}).get("MGT_DXMT_FRAME_GENERATION") == "1":
            names = dxmt_stand_ins(dlss_folder, environment)
            emit(f"log launch: frame generation: the driver's own {', '.join(names)} in place of the game's" if names
                 else "log launch: frame generation: this DXMT has none", keep=True, problem=not names)
    placeholder_core = None
    if nvidia_dlss and graphics == "d3dmetal":
        placeholder_core = d3dmetal_dlss_environment(wine_root, environment)
        emit("log launch: DLSS on (D3DMetal; NVIDIA GPU shown to the game, upscaling and frame generation on MetalFX)", keep=True)
    # A Windows PC has none of Wine's own functions, and some games turn DLSS, frame generation or ray tracing off when they
    # find them: hidden for every game (--hide-wine), and with DLSS. The game's variables come later and win
    # (MGT_HIDE_WINE_EXPORTS=0). Never by itself where anti-cheat is known.
    chosen = (extra_env or {}).get("MGT_HIDE_WINE_EXPORTS")
    if chosen is not None:
        emit(f"log launch: Wine hidden from the game: {'yes' if chosen == '1' else 'no'} (its own setting)", keep=True)
    elif hide_wine or dlss_folder is not None or vulkan_ngx is not None or placeholder_core is not None:
        anti_cheat = "the app knows of anti-cheat" if keep_wine_visible else anti_cheat_beside(exe)
        if anti_cheat:
            emit(f"log launch: Wine not hidden from the game ({anti_cheat})", keep=True)
        else:
            environment["MGT_HIDE_WINE_EXPORTS"] = "1"
            emit("log launch: Wine hidden from the game", keep=True)
    environment.pop("MESA_DEBUG", None)
    if log_level == "verbose" and driver_log:
        environment["MESA_DEBUG"] = "1"
    if log_level == "verbose":
        environment["VK_LOADER_DEBUG"] = "error,warn"
    small_screen = ""   # the virtual monitor's name for the starter
    emit(f"log launch: driver log {'on' if driver_log else 'off (errors only)'}"
         f" (MVK_CONFIG_LOG_LEVEL={environment['MVK_CONFIG_LOG_LEVEL']}, KK_COMPAT_LOG={environment['KK_COMPAT_LOG']})", keep=True)
    if metal_hud:
        emit("log launch: Metal HUD on", keep=True)
    if detailed_log:
        emit("log launch: detailed log on", keep=True)
    if debug:
        mark(f"full log {log_path or LOGS / 'launch-trace.log'}")
    wine = wine_root / "bin/wine"
    wineserver = wine_root / "bin/wineserver"
    game_wine = padded_wine(wine_root, {**environment, **(extra_env or {})})

    if join and environment_out is None:
        try:
            session_open = wineserver_socket(prefix).exists()
        except OSError:
            session_open = False
        if not session_open:
            emit(f"log launch: join: no Wine session is running in {prefix}; nothing started", keep=True, problem=True)
            return 4
    if environment_out is None and not join:
        def stop(_signum, _frame):
            subprocess.run([str(wineserver), "-k"], env=environment, check=False)
            sys.exit(0)

        signal.signal(signal.SIGTERM, stop)
        # An Xbox run is stopped with SIGINT (xodus-cli passes it on). Without this only the first program ended: a game that
        # had started a second one (ARC Raiders) ran on.
        signal.signal(signal.SIGINT, stop)
        # wineserver keeps the sync mode it was started with, so replace it first.
        subprocess.run([str(wineserver), "-k"], env=environment, check=False)
        kill_prefix_wine(prefix, wine_root)
        mark("wineserver stopped")
        if setup_as_is:
            # Debug builds, a Wine's own setup (the Old Wine setup): it runs as it was; none of the
            # steps below writes into it (runtimes, machine identity, Windows version, Mac driver options, DLSS files,
            # first-start scripts, controller entries, x64 emulator).
            if not (prefix / "system.reg").is_file():
                emit(f"log launch: the Wine setup {prefix} is not there; nothing started", keep=True, problem=True)
                return 1
            mark("Wine setup used as it is (debug: the Wine's own setup; nothing in it changed)")
            print("status first-start end", flush=True)
        else:
            ensure_prefix(wine, environment, plain=gog_dependencies == "none", kind="32" if gog_dependencies == "full" else "64")
            if windows_version:
                set_windows_version(wine, environment, windows_version, mark)
            if app_windows_version is not None and exe is not None:
                # A Windows PC's version for this program ("" = the setup's: a version a PC wrote earlier is taken out)
                set_app_windows_version(wine, environment, exe.name, app_windows_version, mark)
                if app_windows_version_program:
                    # A store launcher's game: its main program too, which `exe` (the starter) is not
                    set_app_windows_version(wine, environment, app_windows_version_program, app_windows_version, mark)
            add_placeholders(prefix, mark)
            mark("prefix ready")
            set_mac_driver_options(wine, environment, hi_res, capture_displays, mark)
            if virtual_monitor:
                small_screen = set_virtual_monitor(wine, environment, virtual_monitor, mark)
            if dlss_folder is not None and install_ngx_core(prefix, dlss_folder):
                mark("DLSS core copied to the Wine setup")
            if vulkan_ngx is not None:
                install_vulkan_ngx_core(wine, environment, prefix, vulkan_ngx, mark)
            if placeholder_core is not None:
                install_placeholder_core(wine, environment, prefix, placeholder_core, mark)
            if dlss_folder is None and vulkan_ngx is None and placeholder_core is None and remove_ngx_core(prefix):
                mark("DLSS core of another game's launch removed from the Wine setup")
            if gog_dependencies == "full":
                prepare_older_prefix(wine, environment, mark)
            apply_gog_script(wine, environment, exe, mark, gog_dependencies)
            apply_amazon_setup(wine, environment, exe, mark)
            print("status first-start end", flush=True)
            first_start_shaders(environment)
            map_playstation_pads(wine, environment, mark if log_level == "verbose" else None)
            if log_level != "verbose":
                mark("controllers mapped")
    if other_game:
        chosen = profile_arguments(profile, display)
        if chosen:
            emit("log launch: profile " + profile + " " + " ".join(chosen), keep=True)
        command = [game_wine, str(exe)] + chosen + added + secret_arguments()
    else:
        command = [game_wine, str(exe)] + doom_arguments(display) + added
    if loader_debug:
        # A custom driver that fails to load is otherwise silent. The loader prints why.
        environment["VK_LOADER_DEBUG"] = "error"
    # .NET: mscoree stays off for every game (no Mono prompt, nothing changes for them) except .NET programs, which
    # get Wine's mscoree with the runtime's shared Wine Mono (share/wine/mono). MGT_DOTNET=1/0 (a profile or the
    # game's variables) decides instead of the exe's CLR header.
    dotnet_choice = (extra_env or {}).get("MGT_DOTNET")
    dotnet = dotnet_choice == "1" if dotnet_choice in ("0", "1") else is_dotnet_exe(exe)
    if dotnet:
        # The entry then names no module ("=…"): mscoree is Wine's own, the rest of the entry as before.
        environment["WINEDLLOVERRIDES"] = environment["WINEDLLOVERRIDES"].replace("mscoree=", "=", 1)
        mono = sorted((wine_root / "share/wine/mono").glob("wine-mono-*"))
        emit(f"log launch: .NET program: Wine Mono {mono[-1].name.removeprefix('wine-mono-') if mono else 'not in this runtime'}"
             + (" (MGT_DOTNET=1)" if dotnet_choice == "1" else ""), keep=True)
    # A game's own x64 emulator in its own setup (MGT_SETUP_FEX, a profile's; Kitten Space Agency); a setup left
    # naming one without the variable gets the Wine's own FEX back.
    setup_fex = (extra_env or {}).pop("MGT_SETUP_FEX", "") if extra_env else ""
    if not setup_as_is and environment_out is None and not join:
        apply_setup_fex(wine, environment, prefix, wine_root, setup_fex, lambda text: emit(f"log launch: {text}", keep=True))
    apply_translator(translator, environment, bool(setup_fex), lambda text: emit(f"log launch: {text}", keep=True))
    # Settings › Games › Metal HUD config file: wins over a launchctl MTL_HUD_CONFIG_FILE.
    hud_file =(extra_env or {}).pop("MGT_METAL_HUD_CONFIG", "") if extra_env else ""
    if metal_hud and hud_file:
        if Path(hud_file).expanduser().is_file():
            environment["MTL_HUD_CONFIG_FILE"] = str(Path(hud_file).expanduser())
            emit(f"log launch: Metal HUD config file {Path(hud_file).name}", keep=True)
        else:
            environment.pop("MTL_HUD_CONFIG_FILE", None)
            emit(f"log launch: Metal HUD config file not found ({hud_file}); Metal's own settings", keep=True)
    if metal_hud and (extra_env or {}).get("MGT_HUD_DRIVER") != "0":
        environment["MGT_HUD_DRIVERS"] = hud_driver_names(graphics, wine_root, kosmic)
    if cache:
        # Only now, after the setup's own programs were started: Wine's explorer.exe stays open and would keep the
        # game's Metal folder in use. Nothing below names another folder (without_cache_folders).
        for key, value in cache.items():
            environment[key] = join_variable(key, environment.get(key, ""), value) if key in JOINED_VARIABLES else value
        emit("log launch: shader cache " + " ".join(f"{key}={value}" for key, value in cache.items()), keep=True)
        if environment_out is None and not join and cache_folder is not None and exe is not None:
            note_cache_use(graphics, cache_folder, exe.name, launch_title.strip())
    if extra_env:
        for key, value in extra_env.items():
            # Added to ours, or the game would lose its runtime and graphics overrides.
            if key == "WINEDLLOVERRIDES":
                environment[key] += f";{value}"
            elif key == "WINEDLLPATH":
                # A game's own builtin modules (Kitten Space Agency's ksabridge) next to the launcher's
                environment[key] = f"{environment[key]}:{value}" if environment.get(key) else str(value)
            elif key in ("MTLD3D_CONFIG", "MULLION_CONFIG", "DXMT_CONFIG") and environment.get(key):
                # Later entries win, key by key: the game's own settings go after the launcher's.
                environment[key] += f";{value}"
            else:
                environment[str(key)] = str(value)
        # MGT_VIDEO_CODECS=0 (Advanced, environment variables): no decoders for one game, as before they were added.
        if extra_env.get("MGT_VIDEO_CODECS") == "0":
            environment["WINEDLLOVERRIDES"] += ";winegstreamer=d"
        dll_layers(environment, graphics, wine_root, emit)
        # MGT_MSHTML=0: no Internet Explorer engine for one game, as before 2026-12-06.
        if extra_env.get("MGT_MSHTML") == "0":
            environment["WINEDLLOVERRIDES"] += ";mshtml=d"
    if dll_overrides.strip():
        # Wine keeps the last entry for a DLL, so the user's win.
        environment["WINEDLLOVERRIDES"] += f";{dll_overrides.strip()}"
    if dll_overrides.strip() or (extra_env and "WINEDLLOVERRIDES" in extra_env):
        emit("log launch: dll overrides " + environment["WINEDLLOVERRIDES"], keep=True)
    # One graphics card in every place a program can ask. A value the user set is kept.
    pc_card, pc_version = environment.pop("MGT_PC_CARD", ""), environment.pop("MGT_PC_DRIVER_VERSION", "")
    if not (extra_env or {}).get("MGT_GPU_IDENTITY"):
        environment["MGT_GPU_IDENTITY"] = graphics_identity(
            graphics, wine_root, environment, pc_card, pc_version,
            lambda text: emit(f"log launch: graphics card: {text}", keep=True))
        if graphics in DXMTS and environment.get("DXMT_CONFIG") == DLSS_GPU and environment["MGT_GPU_IDENTITY"].startswith("1|"):
            environment.pop("DXMT_CONFIG")   # its DXGI and NVAPI read the identity, which can be another RTX card
        if graphics == "d3dmetal":
            # before the line below: a launcher's Direct3D shows its PC's card
            d3dmetal_card(environment, pc_card, lambda text: emit(f"log launch: graphics card: {text}", keep=True))
        if launcher_session and environment.get("MGT_PC_IDENTITY") != "0":
            # A store launcher takes no part in choosing the card Windows shows: a running game's own (its section of
            # the per-program settings) is shown in every place. Its Direct3D settings stay its PC's.
            environment.pop("MGT_GPU_IDENTITY")
            emit("log launch: graphics card: left to this launcher's games", keep=True)
    elif graphics == "d3dmetal":
        d3dmetal_card(environment)
    if not setup_as_is and environment_out is None and not join:
        forget_driver_in_setup(prefix, note=lambda text: emit(f"log launch: {text}", keep=True))
    declared = wine_root / "lib/wine/mgt-engine.json"
    if declared.is_file():
        # A Wine built without our patches that declares what it needs (the Xbox Wine): its
        # own libraries and codecs, as ours; only the DLL path variable and sync differ.
        engine = json.loads(declared.read_text())
        if engine.get("dll_path") == "WINEDLLPATH_PREPEND" and environment.get("WINEDLLPATH"):
            environment["WINEDLLPATH_PREPEND"] = environment.pop("WINEDLLPATH")
        if engine.get("msync") is False:
            for key in ("WINEMSYNC", "WINEESYNC", "WINEWFUSYNC"):
                environment.pop(key, None)
        emit(f"log launch: Wine declares {declared.name}: {engine.get('name', '')} (DLL path {engine.get('dll_path', 'WINEDLLPATH')}, "
             f"MSync {'off' if engine.get('msync') is False else 'as set'})", keep=True)
    if log_level == "verbose":
        emit(f"Engine: {wine_root}")
        emit(f"Game: {exe if other_game else game}")
        emit(f"Vulkan driver: {kosmic}")
    if environment_out is not None:
        environment_out.update(environment)
        return 0
    if before_start is not None:
        before_start(environment, lambda text: emit(f"log launch: {text}", keep=True), wine)
    if join:
        # Inside the open session: start.exe creates the program (so its folder's settings apply) and returns. The
        # program keeps start's output: a Test Run's detailed log sends it to Logs/wine-full.log (replaced on every
        # run, as MGT_WINE_LOG_FILE does), else nowhere.
        joined_log = None
        if detailed_log:
            joined_log = (logs_folder() / "wine-full.log").open("w", encoding="utf-8", errors="replace")
            emit(f"log launch: join: the game's output goes to {logs_folder() / 'wine-full.log'}", keep=True)
        try:
            handed = subprocess.run([game_wine, "start", "/unix", str(exe)] + added, cwd=cwd, env=environment,
                                    stdout=joined_log or subprocess.DEVNULL, stderr=joined_log or subprocess.DEVNULL,
                                    timeout=120, check=False)
        finally:
            if joined_log is not None:
                joined_log.close()
        emit(f"log launch: join: {exe.name} handed to the open session (start exited {handed.returncode})", keep=True,
             problem=handed.returncode != 0)
        return handed.returncode
    game_environment = environment
    if debug:
        game_environment = environment.copy()
        game_environment["WINEDEBUG"] = "+timestamp,+pid,+tid,+all,warn-module"
    trace_dir = None
    trace_preset = None
    if trace and not debug:
        default_id, presets = trace_presets()
        trace_preset = next((p for p in presets if p["id"] == trace), None)
        if trace_preset is None:
            emit(f"log launch: trace preset {trace!r} not found; the default ({default_id}) instead", keep=True, problem=True)
            trace_preset = next((p for p in presets if p["id"] == default_id), presets[0])
        if shutil.disk_usage(SUPPORT).free < TRACE_MIN_FREE:
            emit(f"log launch: trace off: less than {TRACE_MIN_FREE >> 30} GB free on the disk", keep=True, problem=True)
            trace_preset = None
    if trace_preset is not None:
        trace_dir = trace_folder(launch_title or (exe.stem if exe else "game"), trace_preset["id"])
        xbox = bool(os.environ.get("WINE_DLL_FILE_MAP"))
        game_environment = environment.copy()
        game_environment["WINEDEBUG"] = trace_winedebug(str(trace_preset.get("winedebug", "")), xbox)
        game_environment.update(driver_log_variables(trace_dir, graphics, str(trace_preset.get("dxvk", "info"))))
        for key, value in (trace_preset.get("env") or {}).items():
            game_environment[str(key)] = str(value)
        (LOGS / "Traces/.last").write_text(trace_dir.name)   # its name: the Logs folder can move
        emit(f"log launch: trace {trace_preset['id']} ({trace_preset.get('title', '')}) into {trace_dir}", keep=True)
        emit(f"log launch: trace WINEDEBUG={game_environment['WINEDEBUG']}", keep=True)
    elif log_dir is not None:
        # Run with Log, started on its own: the game's output is drained into the run's folder with a trace's limits
        # (its variables are in the environment already, with the game's own).
        trace_dir, trace_preset = log_dir, log_preset
    # Diagnostic: the game variable MGT_WINE_LOG_FILE=1 sends everything the game and Wine print to
    # Logs/wine-full.log (replaced on every run) instead of the launcher's log, which leaves repeating lines out.
    # For traces set with the game's own WINEDEBUG variable.
    game_output = log_file if debug else None
    full_log = None
    if not debug and trace_dir is None and (extra_env or {}).get("MGT_WINE_LOG_FILE") == "1":
        full_log = (logs_folder() / "wine-full.log").open("w", encoding="utf-8", errors="replace")
        game_output = full_log
        emit(f"log launch: the game's output goes to {LOGS / 'wine-full.log'} (MGT_WINE_LOG_FILE=1)", keep=True)
    blocked = do_not_run_names(game_environment)
    if blocked:
        emit("log launch: not started if asked (MGT_DONOTRUN): " + ", ".join(sorted(blocked)), keep=True)

    def side_programs(variable: str) -> list[list[str]]:
        chosen = []
        for words in program_entries(str((extra_env or {}).get(variable, ""))):
            path = program_path(words[0], cwd)
            name = path.replace("/", "\\").split("\\")[-1]
            if name.lower() in blocked or (name.lower() + ".exe") in blocked:
                emit(f"log launch: {variable}: {name} is also in MGT_DONOTRUN; not started", keep=True, problem=True)
            elif not program_exists(path):
                emit(f"log launch: {variable}: {words[0]} not found; the game starts without it", keep=True, problem=True)
            else:
                chosen.append([path] + words[1:])
        return chosen

    try:
        before_limit = max(1, int((extra_env or {}).get("MGT_RUNBEFORE_TIMEOUT", "60")))
    except ValueError:
        before_limit = 60
    for words in side_programs("MGT_RUNBEFORE"):
        mark(f"before the game: {words[0].replace(chr(92), '/').split('/')[-1]}")
        try:
            done = subprocess.run([game_wine] + words, cwd=cwd, env=game_environment, stdout=subprocess.DEVNULL,
                                  stderr=subprocess.DEVNULL, timeout=before_limit)
            mark(f"before the game: {words[0].replace(chr(92), '/').split('/')[-1]} exited {done.returncode}")
        except subprocess.TimeoutExpired:
            subprocess.run([str(wine), "taskkill", "/f", "/im", words[0].replace("/", "\\").split("\\")[-1]],
                           env=game_environment, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30)
            emit(f"log launch: MGT_RUNBEFORE: {words[0].replace(chr(92), '/').split('/')[-1]} still ran after {before_limit} s; stopped, the game starts",
                 keep=True, problem=True)
    beside = []
    for words in side_programs("MGT_RUNWITH"):
        mark(f"with the game: {words[0].replace(chr(92), '/').split('/')[-1]}")
        beside.append((words, subprocess.Popen([game_wine] + words, cwd=cwd, env=game_environment,
                                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)))

    # The starter (mgt-starter.c): a small Windows program of our own above the game; it says what starts, opens a window
    # and ends.
    # The app names the file it reads (MGT_STARTER_REPORT); MGT_STARTER=0: without it.
    starter_events = None
    direct_command = command
    starter = ROOT / "mgt-starter.exe"
    if exe.suffix.lower() == ".exe" and starter.is_file() \
            and (extra_env or {}).get("MGT_STARTER") != "0":
        starter_events = Path(os.environ.get("MGT_STARTER_REPORT")
                              or logs_folder("Starter") / (time.strftime("%Y-%m-%d %H-%M-%S ") + exe.stem + ".txt"))
        starter_events.parent.mkdir(parents=True, exist_ok=True)
        command = [command[0], str(starter)] + command[1:]
        game_environment = dict(game_environment, MGT_STARTER_EVENTS="Z:" + str(starter_events).replace("/", "\\"))
        game_environment.pop("MGT_STARTER_REPORT", None)
        if small_screen:
            game_environment["MGT_STARTER_DESKTOP"] = small_screen
            emit(f"log launch: virtual monitor {virtual_monitor}: the game sees only this screen", keep=True)
        emit("log launch: starter on", keep=True)
    if virtual_monitor and "MGT_STARTER_DESKTOP" not in game_environment:
        emit("log launch: virtual monitor not used: only our starter can open a program on it", keep=True, problem=True)
    mark(f"starting {exe.name}")
    # Leave the game on this process's own output. Capturing it through a pipe
    # fills the pipe and the game never opens its window.
    started_at = time.time()
    if trace_dir is not None:
        returncode, written, stopped = run_traced(command, cwd, game_environment, image_file_descriptors(game_environment),
                                                  trace_dir / "wine.log")
        completed = subprocess.CompletedProcess(command, returncode)
        trace_summary(trace_dir, trace_preset, game_environment, wine_root, prefix, graphics, exe, returncode,
                      time.time() - started_at, written, stopped)
        if stopped:
            emit(f"log launch: trace stopped writing: {stopped}", keep=True, problem=True)
    else:
        completed = None
        if starter_events is not None:
            process = subprocess.Popen(command, cwd=cwd, env=game_environment, stdout=game_output, stderr=game_output,
                                       pass_fds=image_file_descriptors(game_environment))
            completed = follow_starter(process, starter_events, command, emit, mark)
            if completed is None:
                command = direct_command
                game_environment.pop("MGT_STARTER_EVENTS", None)   # the starter's own; the game never sees it
                if game_environment.pop("MGT_STARTER_DESKTOP", None):
                    emit("log launch: virtual monitor not used: the game starts on the normal screen", keep=True, problem=True)
        if completed is None:
            completed = subprocess.run(
                command, cwd=cwd, env=game_environment,
                stdout=game_output,
                stderr=game_output,
                pass_fds=image_file_descriptors(game_environment),
            )
    if full_log is not None:
        full_log.close()
    mark(f"{exe.name} exited {completed.returncode}")
    # A launcher may have started the real game and quit: the run lasts until the prefix's programs are gone.
    # Programs started beside the game (MGT_RUNWITH) would keep it going: they end when the game's own programs have.
    if beside:
        mine = {words[0].replace("/", "\\").split("\\")[-1].lower() for words, _ in beside}
        watched = [p for p in program_names_running(wine, game_environment) if p not in mine]
        while watched:
            time.sleep(2)
            watched = [p for p in program_names_running(wine, game_environment) if p not in mine]
        for words, process in beside:
            name = words[0].replace("/", "\\").split("\\")[-1]
            subprocess.run([str(wine), "taskkill", "/f", "/im", name], env=game_environment, stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, timeout=30, check=False)
            try:
                process.wait(timeout=10)
            except subprocess.TimeoutExpired:
                process.kill()
            mark(f"with the game: {words[0].replace(chr(92), '/').split('/')[-1]} stopped with the game")
    subprocess.run([str(wineserver), "-w"], env=environment, check=False)
    if environment.get("KK_COMPAT_LOG") == "1" and (moved := move_kosmic_log(kosmic)):
        mark(f"KosmicKrisp's log moved to {moved}")
    if log_file is not None:
        log_file.close()
    return completed.returncode


def move_kosmic_log(driver_lib) -> Path | None:
    """A custom KosmicKrisp appends kk-compat.log next to its library, and its place can't be set (its source isn't in
    the project): after the run it is moved to Logs/KosmicKrisp, named after the run and the driver's folder."""
    if not driver_lib:
        return None
    source = Path(driver_lib).parent / "kk-compat.log"
    if not source.is_file():
        return None
    name = next((p.name for p in Path(driver_lib).parents if p.parent.name == "Drivers"), Path(driver_lib).parent.name)
    try:
        target = logs_folder("KosmicKrisp") / f"{time.strftime('%Y-%m-%d %H-%M-%S')} {name}.log"
        shutil.move(str(source), str(target))
        return target
    except OSError:
        return None


# ---------------------------------------------------------------- parameter groups (one-Wine plan part 2)
# A game names a group with one variable, MGT_GROUP_<NAME>=1 (=0 off; a level instead of 1 when the group has levels),
# and launch.py fills in the group's variables from the Wine that runs the game (lib/wine/mgt-groups.json): the content
# follows the Wine's version, the game's record keeps only the name. Order: the group's content, a hotfix file for
# that group version (Application Support/MGT Launcher/Groups/hotfix-<name>.json), the line's own "-NAME" and
# "+NAME=VALUE" items, then variables written out on their own lines (they win). User groups:
# Application Support/MGT Launcher/Groups/user-groups.json (a name the Wine's file has is refused).
GROUP_PREFIX = "MGT_GROUP_"
# Variables whose values are lists: a group's part and the game's own part are joined, not replaced.
JOINED_VARIABLES = {"WINEDLLOVERRIDES": ";", "DXVK_CONFIG": ";", "MTLD3D_CONFIG": ";", "MULLION_CONFIG": ";", "DXMT_CONFIG": ";"}


def mac_memory_mb() -> int:
    try:
        return int(subprocess.run(["sysctl", "-n", "hw.memsize"], capture_output=True, text=True).stdout) // (1 << 20)
    except (ValueError, OSError):
        return 0


def group_value(value: str) -> str:
    """${memoryMB*0.375} and the like: a number from this Mac, worked out at launch."""
    def number(match):
        factor = float(match.group(2) or 1)
        return str(int(mac_memory_mb() * factor))
    return re.sub(r"\$\{(memoryMB)(?:\*([0-9.]+))?\}", number, value)


def load_groups(wine_root: Path) -> tuple[dict, str]:
    """The Wine's groups (and the user's own beside them) and where they came from."""
    file = wine_root / "lib/wine/mgt-groups.json"
    groups: dict = {}
    source = ""
    if file.is_file():
        try:
            groups = json.loads(file.read_text(encoding="utf-8")).get("groups", {})
            source = str(file)
        except (OSError, ValueError):
            groups = {}
    user = LIBRARY / "Groups/user-groups.json"
    if user.is_file():
        try:
            for name, group in json.loads(user.read_text(encoding="utf-8")).get("groups", {}).items():
                if name not in groups:
                    groups[name] = dict(group, user=True)
        except (OSError, ValueError):
            pass
    return groups, source


def join_variable(key: str, first: str, second: str) -> str:
    sep = JOINED_VARIABLES[key]
    return f"{first}{sep}{second}" if first and second else (first or second)


def mullion_metal_root(folder: Path) -> Path:
    """The root of Metal's cache for Mullion: `folder` on the startup disk, else macOS's own cache folder. Metal packs
    Mullion's pipeline files in its cache folder, which fails on every other disk (macOS 27.2.1); the files themselves
    can be anywhere."""
    system = Path(os.confstr(65538) or Path.home() / "Library/Caches")   # _CS_DARWIN_USER_CACHE_DIR
    there = folder
    while not there.exists() and there != there.parent:
        there = there.parent
    try:
        return folder if there.stat().st_dev == system.stat().st_dev else system
    except OSError:
        return system


def cache_variables(graphics: str, folder: Path, program: str = "") -> dict:
    """The variables that put all of a graphics choice's shader caches into `folder`, Metal's own cache too. For
    Mullion it is the folder that gets "mullion/<exe>" (Mullion's patches 0018 and 0019), and `program` is that .exe's
    name, when it is known. Empty for a choice without them."""
    metal = {"MGT_METAL_SHADER_CACHE": str(folder / "metal")}
    if graphics in ("mullion", "mullion-next"):
        root = mullion_metal_root(folder)
        variables = {"MULLION_CACHE_ROOT": str(folder), "MULLION_METAL_CACHE_ROOT": str(root)}
        if re.fullmatch(r"[^/\\:]+\.exe", program, re.IGNORECASE):
            # Metal takes its folder only before its first use. A game that makes its window before it loads Mullion
            # (The Witcher 3) is too late for Mullion, so Wine sets the same folder when the program starts.
            variables["MGT_METAL_SHADER_CACHE"] = str(root / "mullion" / program / "com.apple.metal")
        return variables
    if graphics in DXMTS:
        return {"DXMT_SHADER_CACHE_PATH": str(folder), "DXMT_USE_DEFAULT_METAL_CACHE": "1", **metal}
    if graphics == "dxvk":
        # DXVK needs Wine's Z: drive; Metal takes a Mac path
        return {"DXVK_SHADER_CACHE_PATH": windows_path(folder / "dxvk"), **metal}
    if graphics == "vulkan":
        # MGT Kiln also keeps the shaders it converted (it makes the folder; any other Vulkan driver ignores the variable)
        return {**metal, "IDM_SHADER_CACHE": str(folder / "convert")}
    if graphics in ("mtld3d", "mtld3d-next") and ";" not in str(folder):   # ";" ends a setting
        # One file, mtld3d_shaders.bin, which MTLd3D otherwise keeps next to the game's .exe. Metal's own cache stays
        # where macOS has it. Added to the other settings in MTLD3D_CONFIG, never in their place.
        return {"MTLD3D_CONFIG": f"shaderCache.dir={windows_path(folder)}"}
    return {}


def drop_in_cache_name(folder: Path) -> str:
    """The name of the shader caches of a driver from the Drivers folder: the id its driver.json carries, which every build
    of that driver has, or else the folder's name (DriverStore.swift: cacheName)."""
    try:
        listed = json.loads((folder / "driver.json").read_text(encoding="utf-8")).get("cacheID")
    except (OSError, ValueError, AttributeError):
        listed = None
    return listed if isinstance(listed, str) and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,63}", listed) else folder.name


def own_dxmt_cache(graphics: str, wine_root: Path, program: str) -> Path | None:
    """The shader cache of MGT DXMT, or of a DXMT from the Drivers folder, when the launcher named none (a game with a cache
    system of its own, a planned start); made here. None for 3Shain's. DXMT's usual folder is one per .exe for every build
    of it, and two builds can name different shaders by the same version."""
    if graphics == "mgt-dxmt":
        try:
            name = (mullion_folder(graphics, wine_root) / "CACHE_ID").read_text(encoding="utf-8").strip()
        except OSError:
            return None
        if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,63}", name):
            return None
    else:
        modules = os.environ.get("MGT_DXMT_ROOT", "")
        if not modules or (SUPPORT / "Drivers").resolve() not in (root := Path(modules).resolve()).parents:
            return None
        name = drop_in_cache_name(root)
    folder = SUPPORT / "Driver Caches" / name / "dxmt" / (program or "game")
    folder.mkdir(parents=True, exist_ok=True)
    return folder


def without_cache_folders(extra_env: dict, graphics: str, cache: dict) -> tuple[dict, list[str]]:
    """extra_env without the variables that would name another cache folder than `cache` does, and their names."""
    owned = set(cache) - set(JOINED_VARIABLES)   # a list with the game's own settings in it stays
    if graphics in ("mullion", "mullion-next"):
        # Each would take a part of Mullion's cache out of its folder
        owned |= {"MULLION_SHADER_CACHE_PATH", "MULLION_USE_DEFAULT_METAL_CACHE", "MGT_METAL_SHADER_CACHE"}
    unused = sorted(key for key in extra_env if key in owned)
    return {key: value for key, value in extra_env.items() if key not in owned}, unused


CACHE_INFO_FILE = "mgt-cache-info.json"   # ShaderCaches.swift reads it


def prepare_cache(graphics: str, base: Path | None, folder: Path | None, program: str = "") -> tuple[dict, str]:
    """Makes a launch's shader cache folders (a driver may not make its own) and returns their variables, and what is
    wrong ("" when nothing). `base` is the shared cache folder or the game's folder: it must be there already, so a
    disk that isn't connected never gets a second cache. Nothing is ever deleted."""
    if base is None or folder is None or not (variables := cache_variables(graphics, folder, program)):
        return {}, ""
    if not base.is_absolute() or (folder != base and base not in folder.parents) or ".." in folder.parts:
        return {}, f"{folder} is not inside {base}"
    if not base.is_dir():
        return {}, f"{base} is not there"
    parts = {"dxvk": ("dxvk", "metal"), "dxmt": ("metal",), "mgt-dxmt": ("metal",), "vulkan": ("metal",)}
    for path in [folder] + [folder / part for part in parts.get(graphics, ())]:
        try:
            path.mkdir(parents=True, exist_ok=True)
        except OSError as error:
            return {}, f"{path}: {error.strerror or error}"
        if not os.access(path, os.W_OK | os.X_OK):
            return {}, f"{path} can't be written to"
    return variables, ""


def note_cache_use(graphics: str, folder: Path, program: str, title: str) -> None:
    """Writes which game uses a cache folder, and when it last did, for the Shader Cache window."""
    place = folder / "mullion" / program if graphics in ("mullion", "mullion-next") else folder
    try:
        place.mkdir(parents=True, exist_ok=True)
        file = place / CACHE_INFO_FILE
        try:
            games = [str(game) for game in json.loads(file.read_text(encoding="utf-8")).get("games", [])]
        except (OSError, ValueError, AttributeError, TypeError):
            games = []
        games = ([title] if title else []) + [game for game in games if game != title]
        temporary = file.with_name(f"{file.name}.{os.getpid()}.new")
        temporary.write_text(json.dumps({"games": games[:8], "lastUsed": int(time.time())}, ensure_ascii=False), encoding="utf-8")
        os.replace(temporary, file)
    except OSError:
        pass   # only for the window; the game starts anyway


CACHE_FOLDER_VARIABLES = ("MGT_METAL_SHADER_CACHE", "MESA_SHADER_CACHE_DIR")


def make_cache_folders(extra_env: dict) -> str:
    """Makes the shader cache folders a game's settings name by a Mac path (a driver may not make its own). When one
    can't be made or written to (a read-only disk), all of them are taken out of extra_env, so the caches stay
    together in the usual folders, and the reason is returned. Nothing is ever deleted."""
    named = [key for key in CACHE_FOLDER_VARIABLES if str(extra_env.get(key, "")).startswith("/")]
    for key in named:
        folder = Path(str(extra_env[key]))
        problem = ""
        try:
            folder.mkdir(parents=True, exist_ok=True)
            if not os.access(folder, os.W_OK | os.X_OK):
                problem = "the folder can't be written to"
        except OSError as error:
            problem = error.strerror or str(error)
        if problem:
            for name in named:
                extra_env.pop(name, None)
            return f"{folder}: {problem}"
    return ""


def expand_groups(extra_env: dict, wine_root: Path, emit) -> dict:
    """extra_env with every MGT_GROUP_* replaced by its variables (written-out variables win; lists are joined)."""
    names = [key for key in extra_env if key.startswith(GROUP_PREFIX)]
    if not names:
        return extra_env
    groups, source = load_groups(wine_root)
    from_groups: dict[str, str] = {}
    set_by: dict[str, str] = {}     # which group gave a variable its value, for the warning below
    clashes: list[str] = []
    for key in names:
        name = key[len(GROUP_PREFIX):]
        parts = [part.strip() for part in str(extra_env[key]).split(";")]
        level, changes = parts[0], [part for part in parts[1:] if part]
        if level in ("", "0", "off", "false"):
            emit(f"log launch: group {name} off", keep=True)
            continue
        group = groups.get(name)
        if group is None:
            emit(f"log launch: group {name} is not known to this Wine ({source or 'it has no groups file'}); nothing set",
                 keep=True, problem=True)
            continue
        content = dict(group.get("variables", {}))
        # A group never contains another group: one written in by hand is left out, and the log says so.
        for nested in [key for key in content if key.startswith(GROUP_PREFIX)]:
            content.pop(nested)
            emit(f"log launch: group {name} names another group, {nested}: left out (groups do not contain groups)",
                 keep=True, problem=True)
        if level not in ("1", "on", "true"):
            levels = group.get("levels", {})
            if level in levels:
                content.update(levels[level])
            else:
                emit(f"log launch: group {name} has no level {level}; its plain content is used", keep=True, problem=True)
        version = group.get("version", 1)
        note = []
        hotfix = LIBRARY / f"Groups/hotfix-{name}.json"
        if hotfix.is_file():
            try:
                fix = json.loads(hotfix.read_text(encoding="utf-8"))
                if fix.get("for_version") == version:
                    for gone in fix.get("remove", []):
                        content.pop(gone, None)
                    content.update(fix.get("add", {}))
                    note.append(f"hotfix ({fix.get('why', 'no reason given')})")
                else:
                    emit(f"log launch: hotfix for group {name} v{fix.get('for_version')} not used: the group is now v{version}",
                         keep=True, problem=True)
            except (OSError, ValueError):
                emit(f"log launch: hotfix file for group {name} could not be read", keep=True, problem=True)
        removed, added = [], []
        for change in changes:
            if change.startswith("-"):
                content.pop(change[1:].strip(), None)
                removed.append(change[1:].strip())
            elif change.startswith("+") and "=" in change:
                variable, _, value = change[1:].partition("=")
                content[variable.strip()] = value
                added.append(variable.strip())
        for variable, value in content.items():
            value = group_value(str(value))
            if variable in JOINED_VARIABLES and variable in from_groups:
                from_groups[variable] = join_variable(variable, from_groups[variable], value)
            else:
                if variable in from_groups and from_groups[variable] != value:
                    clashes.append(f"{variable}={from_groups[variable]} ({set_by[variable]}) and {value} ({name})")
                from_groups[variable] = value
            set_by[variable] = name
        emit(f"log launch: group {name} v{version}" + (" (user's)" if group.get("user") else "")
             + f" -> {len(content)} variables" + (f", -{len(removed)} ({', '.join(removed)})" if removed else "")
             + (f", +{len(added)} ({', '.join(added)})" if added else "") + (f", {', '.join(note)}" if note else ""),
             keep=True)
    if clashes:
        emit("log launch: two groups that are on give a variable different values; the later one is used: "
             + "; ".join(clashes), keep=True, problem=True)
    result = dict(from_groups)
    overridden = []
    for key, value in extra_env.items():
        if key.startswith(GROUP_PREFIX):
            continue
        if key in JOINED_VARIABLES and key in from_groups:
            result[key] = join_variable(key, from_groups[key], str(value))
        else:
            if key in from_groups and from_groups[key] != value:
                overridden.append(key)
            result[key] = value
    if overridden:
        emit("log launch: written-out variables over the groups' values: " + ", ".join(overridden), keep=True)
    return result


# ---------------------------------------------------------------- programs before and with the game
# MGT_RUNBEFORE: run each, one after another, before the game (each waited for, MGT_RUNBEFORE_TIMEOUT seconds at most,
# 60 by default). MGT_RUNWITH: start each just before the game and leave it running; stopped when the game ends.
# Entries separated by ';'; an entry is a program (a Windows path, or a path relative to the game's folder; quotes for
# spaces) and its arguments. A program named in MGT_DONOTRUN too is not started.
# Wine's own programs, never a game's (tasklist names).
WINE_OWN_PROGRAMS = {"mgt-starter.exe", "services.exe", "winedevice.exe", "plugplay.exe", "svchost.exe", "lsass.exe", "explorer.exe",
                     "rpcss.exe", "tasklist.exe", "start.exe", "conhost.exe", "wineboot.exe", "rundll32.exe",
                     "winemenubuilder.exe", "taskkill.exe", "cmd.exe", "xodus-service.exe"}


def follow_starter(process, events: Path, command: list, emit, mark):
    """The starter's lines into the log until the game's own program has ended; what it started may still run (the starter
    stays with it). None: the starter could not start the game, or did not say a word: start it without."""
    read, said, code = 0, False, None
    while True:
        over = process.poll() is not None
        lines = events.read_text(encoding="utf-8", errors="replace").split("\n")[:-1] if events.is_file() else []
        for line in lines[read:]:
            said = said or not line.startswith("began ")
            if not os.environ.get("MGT_STARTER_REPORT"):   # else the app reads the file itself and logs it
                mark(f"starter: {line}")
            if line.startswith("main-ended "):
                code = int(line.split()[1], 16)
            elif line.startswith("failed "):
                emit("log launch: the starter could not start the game; started without it", keep=True, problem=True)
                process.wait()
                return None
        read = len(lines)
        if code is not None:
            return subprocess.CompletedProcess(command, code & 0xFF)
        if over:
            if not said:
                emit("log launch: the starter did not run; the game is started without it", keep=True, problem=True)
                return None
            return subprocess.CompletedProcess(command, process.returncode)
        time.sleep(0.25)


def program_names_running(wine: Path, environment: dict) -> list[str]:
    """The programs running in the setup that are not Wine's own (lower-case names; a nameless one as "?")."""
    try:
        out = subprocess.run([str(wine), "tasklist"], env=environment, capture_output=True, text=True, timeout=30).stdout
    except (subprocess.TimeoutExpired, OSError):
        return []
    names = []
    lines = out.replace("\r", "").splitlines()
    # the rows come after the "=== ===" line (tasklist starts with an empty line and a heading)
    start = next((i + 1 for i, line in enumerate(lines) if line.startswith("====")), len(lines))
    for line in lines[start:]:
        fields = line.split()
        if not fields:
            continue
        name = fields[0].lower() if fields[0].lower().endswith(".exe") else "?"
        if name not in WINE_OWN_PROGRAMS:
            names.append(name)
    return names


def program_entries(value: str) -> list[list[str]]:
    entries = []
    for entry in value.split(";"):
        words = [word[1:-1] if word.startswith('"') and word.endswith('"') and len(word) > 1 else word
                 for word in re.findall(r'"[^"]*"|\S+', entry)]
        if words:
            entries.append(words)
    return entries


def do_not_run_names(environment: dict) -> set[str]:
    names = set()
    for item in re.split(r"[;,]", environment.get("MGT_DONOTRUN", "")):
        item = item.strip().strip('"').replace("/", "\\").split("\\")[-1].lower()
        if item:
            names.add(item if item.endswith(".exe") else item + ".exe")
    return names


def with_hidden_files(extra_env: dict, exe: Path | None, emit) -> dict:
    """MGT_HIDEFILE=name;name (our Wine, 0192): files of the game's folder the game doesn't see. Wine needs the folder:
    MGT_HIDEFILE_FOLDER, which the app gives (the game's whole folder); without a usable one, the folder of the .exe.
    A disk or a home folder is no game's folder: nothing is hidden then, and the log says so."""
    names = [item.strip().strip('"').strip() for item in re.split(r"[;,]", str(extra_env.get("MGT_HIDEFILE", "")))]
    names = [name for name in names if name]
    if not names:
        return {key: value for key, value in extra_env.items() if key not in ("MGT_HIDEFILE", "MGT_HIDEFILE_FOLDER")}
    paths = [name for name in names if "/" in name or "\\" in name]
    if paths:
        emit("log launch: MGT_HIDEFILE takes file names, no folders; not hidden: " + ", ".join(paths), keep=True, problem=True)
    given = str(extra_env.get("MGT_HIDEFILE_FOLDER", "")).strip()
    for folder in [given] + ([str(exe.parent)] if exe is not None else []):
        if folder.startswith("/") and len(Path(folder).parts) > 3 and os.path.isdir(folder):
            emit(f"log launch: hidden from the game (MGT_HIDEFILE) in {folder}: " +
                 ", ".join(name for name in names if name not in paths), keep=True)
            return {**extra_env, "MGT_HIDEFILE_FOLDER": folder}
    emit("log launch: MGT_HIDEFILE is not used: the game's folder is not known", keep=True, problem=True)
    return {key: value for key, value in extra_env.items() if key not in ("MGT_HIDEFILE", "MGT_HIDEFILE_FOLDER")}


def program_path(program: str, folder: Path) -> str:
    """A Windows path as it is; a relative one from the game's folder, given to Wine as its Z: path, so Wine lists the
    program by its name (a program started by its Mac path shows with an empty name)."""
    if re.match(r"^[A-Za-z]:[\\/]", program) or program.startswith("\\\\"):
        return program
    return "Z:" + str(folder / program.replace("\\", "/")).replace("/", "\\")


def program_exists(path: str) -> bool:
    if path.startswith(("Z:", "z:")):
        return Path(path[2:].replace("\\", "/")).is_file()
    return bool(re.match(r"^[A-Za-z]:[\\/]", path))


def wineserver_socket(prefix: Path) -> Path:
    """Where the setup's Wine server keeps its socket while it runs (/tmp/.wine-<uid>/server-<dev>-<inode>)."""
    info = prefix.stat()
    return Path(f"/tmp/.wine-{os.getuid()}") / f"server-{info.st_dev:x}-{info.st_ino:x}" / "socket"


def wait_for_wineserver_exit(prefix: Path, seconds: float = 10) -> None:
    """Until the setup's Wine server has exited and saved its registry (bounded)."""
    try:
        socket_path = wineserver_socket(prefix)
    except OSError:
        return
    deadline = time.monotonic() + seconds
    while socket_path.exists() and time.monotonic() < deadline:
        time.sleep(0.2)


def clone_fresh_setup(source: Path, target: Path, wine_root: Path) -> bool:
    """The 32-bit setup as an APFS clone of a 64-bit setup that was JUST created: about a second and no
    extra disk space until they differ. Wine is stopped first so the registry files are complete. The copy keeps
    the runtimes record but not the source's Windows version or Mac driver settings."""
    if not (source / "system.reg").is_file() or (target.exists() and any(target.iterdir())):
        return False
    subprocess.run([str(wine_root / "bin/wineserver"), "-k"], env=dict(os.environ, WINEPREFIX=str(source)), check=False,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    wait_for_wineserver_exit(source)
    if target.exists():
        target.rmdir()
    if subprocess.run(["cp", "-cR", str(source), str(target)], check=False).returncode != 0:
        shutil.rmtree(target, ignore_errors=True)
        return False
    state = installed_runtimes(target)
    kept = {key: value for key, value in state.items() if key not in ("WindowsVersion", "retinaMode", "captureDisplays")}
    (target / ".mgt-runtimes.json").write_text(json.dumps(kept, indent=1), encoding="utf-8")
    return True


def check_engine(older: bool = False, prefix: Path | None = None, setup_type: str = "", windows_version: str = "",
                 clone_from: Path | None = None, games_drive: str = "", games_folder: Path | None = None) -> int:
    """Prepares a Wine setup (the Welcome screen, Settings, New Wine Setup): the shared setup for 64-bit games, with
    `older` the one for 32-bit games (Windows 7 and the older games' runtimes); with `prefix` a custom setup of
    `setup_type` 64, 32 or plain and `windows_version`. `clone_from`: a 64-bit setup created moments ago, copied
    instead of creating Windows again. Prints "step <permille> 1000 <major step>" lines: the bar moves per installer,
    weighted by its measured time, while the text names only the major step. `games_drive` and `games_folder`: a store
    launcher's games drive, taken before a new setup's Wine runs (reserve_games_drive)."""
    wine_root, icd, frameworks, kosmic = resolve_engine()
    ensure_support()
    if prefix is None:
        prefix = shared_prefix(older)
    else:
        older = setup_type == "32"
    plain = setup_type == "plain"
    kind = "32" if older else "64"
    environment = wine_environment(prefix, icd, frameworks, kosmic, wine_root)
    wine = wine_root / "bin/wine"

    def stop(_signum, _frame):
        # Stopped by the app (Cancel): this setup's programs end too. The setup is unfinished then.
        subprocess.run([str(wine_root / "bin/wineserver"), "-k"], env=environment, check=False)
        sys.exit(143)

    signal.signal(signal.SIGTERM, stop)
    log = lambda line: print(f"log {line}", flush=True)
    has_bundle = bundled_runtimes() is not None
    system32 = prefix / "drive_c/windows/system32"
    exists = (prefix / "system.reg").is_file() and system32.is_dir() and any(system32.iterdir())
    cloning = not exists and clone_from is not None and (Path(clone_from) / "system.reg").is_file()
    version = windows_version or ("win7" if older else "")
    items = [] if plain else pending_bundled_runtimes(prefix, kind=kind)
    if cloning:
        # The clone already has what the 64-bit setup got.
        done = set(installed_runtimes(Path(clone_from)).get("bundled", {}))
        items = [item for item in items if item["id"] not in done]
    position = {}
    total = [1]
    shown = [1]

    def count(items: list) -> list:
        """The installers to run (`items` and the x64 Visual C++ registration steps after them) and the bar's
        position before each part, weighted in seconds (measured). Counted again once Windows is there, when the
        list is known for sure."""
        full = list(items)
        if not plain and has_bundle:
            full += x64_registration_items(prefix, with_runtime=any("registration" in item for item in items))
        parts = [("create", 2 if cloning else (0 if exists else 10))]
        parts += [("version", 3 if version else 0)]
        parts += [(item["id"], max(1, int(item.get("seconds", 5)))) for item in full]
        parts += [("finish", 2)]
        total[0] = sum(weight for _, weight in parts) or 1
        position.clear()
        running = 0
        for name, weight in parts:
            position[name] = running
            running += weight
        return full

    def show(part: str, text: str) -> None:
        # The bar never moves back: a part without a place, or one counted again, keeps the last position. Only
        # "Ready" at the end is full.
        shown[0] = min(999, max(shown[0], int(position.get(part, 0) * 1000 / total[0])))
        print(f"step {shown[0]} 1000 {text}", flush=True)

    count(items)

    prefix.parent.mkdir(parents=True, exist_ok=True)
    if cloning:
        show("create", "Copying Windows")
        if clone_fresh_setup(Path(clone_from), prefix, wine_root):
            log(f"setup copied from {Path(clone_from).name}")
        else:
            cloning = False
            log("copying the 64-bit setup did not work; creating Windows")
    if not cloning:
        show("create", "Creating Windows")
        prefix.mkdir(parents=True, exist_ok=True)
        created = not exists
        if created:
            if games_drive:
                reserve_games_drive(prefix, games_drive, games_folder)
            run_wineboot(wine, environment, "--init", check=True)
            if not plain:
                items = pending_bundled_runtimes(prefix, kind=kind)
        record_new_setup(prefix, environment, created)
    else:
        record_new_setup(prefix, environment, False)
    first_commands = []
    if version and has_bundle and not plain:
        # The Windows version and, for a copy, a machine id of its own run in the installers' session.
        show("version", "Switching to " + WINDOWS_VERSIONS.get(version, version))
    if not plain and (cloning or not exists):
        # A new setup is the same Windows machine as the others: MGT Launcher's MachineGuid.
        first_commands.append('reg add "HKLM\\Software\\Microsoft\\Cryptography" /v MachineGuid /t REG_SZ /d '
                              f'{machine_identity()["machineGuid"]} /f /reg:64')
        first_commands.append('reg add "HKLM\\Software\\Wine\\MGT" /v VolumeSeed /t REG_SZ /d '
                              f'{machine_identity()["volumeSeed"]} /f /reg:64')
        first_commands.append('reg add "HKLM\\Software\\Wine\\MGT" /v NetworkSeed /t REG_SZ /d '
                              f'{network_seed(machine_identity())} /f /reg:64')
    if version and (plain or not has_bundle):
        show("version", "Switching to " + WINDOWS_VERSIONS.get(version, version))
        set_windows_version(wine, environment, version, log)
    if not plain and has_bundle:
        def started(item: dict) -> None:
            show(item["id"], RUNTIME_GROUPS.get(item.get("group", ""), "Installing runtimes"))
        items = count(items)
        install_runtimes_session(wine, environment, items, started, log, first_commands=first_commands,
                                 windows_version=version if not plain else "")
        if version:
            state = installed_runtimes(prefix)
            state["WindowsVersion"] = version
            (prefix / ".mgt-runtimes.json").write_text(json.dumps(state, indent=1), encoding="utf-8")
        show("finish", "Finishing")
        ensure_windows_fonts(prefix)
    elif not plain:
        show("finish", "Installing Visual C++")
        ensure_microsoft_crt(wine, environment)
        ensure_windows_fonts(prefix)
        if older:
            prepare_older_prefix(wine, environment, log)
    if not exists:
        # Wine writes a new setup's registry when its last program has gone. A Plain Wine setup has no later step
        # that waits for that, so the caller would find a setup without system.reg (seen 2026-11-21).
        show("finish", "Finishing")
        try:
            subprocess.run([str(wine_root / "bin/wineserver"), "-w"], env=environment, check=False, timeout=90)
        except subprocess.TimeoutExpired:
            log("the new setup's programs were still running after 90 s")
    print("step 1000 1000 Ready", flush=True)
    print(f"Engine: {wine_root}")
    print(f"KosmicKrisp: {kosmic}")
    print(f"Prefix: {prefix}")
    subprocess.run([str(wine_root / "bin/wine"), "--version"], env=environment, check=True)
    return 0


def set_mac_driver_options(wine: Path, environment: dict, hi_res: bool, capture_displays: bool, note) -> None:
    """Hi Res Display (RetinaMode) and Full screen takes over the display (CaptureDisplaysForFullscreen). Wine reads both
    once per prefix, not per program, so they are set before each launch, and only written when they differ from the
    last launch in this prefix (recorded in .mgt-runtimes.json)."""
    prefix = Path(environment["WINEPREFIX"])
    state = installed_runtimes(prefix)
    options = (("RetinaMode", "retinaMode", hi_res, "Hi Res Display"),
               ("CaptureDisplaysForFullscreen", "captureDisplays", capture_displays, "Full screen takes over the display"))
    quiet = dict(environment, WINEDEBUG="-all")
    changed = False
    for value_name, key, on, title in options:
        wanted = "y" if on else "n"
        if state.get(key, "n") == wanted:
            if on:
                note(f"{title} on")
            continue
        result = subprocess.run([str(wine), "reg", "add", "HKCU\\Software\\Wine\\Mac Driver", "/v", value_name,
                                 "/t", "REG_SZ", "/d", wanted, "/f"], env=quiet, capture_output=True, timeout=120)
        if result.returncode != 0:
            note(f"{title}: the setting could not be written (exit {result.returncode})")
            continue
        state[key] = wanted
        changed = True
        note(f"{title} {'on' if on else 'off'} for this Wine setup")
    if changed:
        (prefix / ".mgt-runtimes.json").write_text(json.dumps(state, indent=1), encoding="utf-8")


def set_virtual_monitor(wine: Path, environment: dict, size: str, note) -> str:
    """Test Run on a virtual monitor: the size of Wine's virtual desktop goes into the setup's registry under a name made
    from it; the starter opens the program there. The value does nothing for a program that is not opened on it.
    Returns the name, "" when it could not be written."""
    name = f"MGT{size}"
    result = subprocess.run([str(wine), "reg", "add", "HKCU\\Software\\Wine\\Explorer\\Desktops", "/v", name, "/t", "REG_SZ",
                             "/d", size, "/f"], env=dict(environment, WINEDEBUG="-all"), capture_output=True, timeout=120)
    if result.returncode != 0:
        note(f"virtual monitor: its size could not be written (exit {result.returncode})")
        return ""
    return name


def update_prefix(prefix: Path, older: bool, setup_type: str = "") -> int:
    """Settings > Wine setups > Update: Wine's own prefix update, then the launcher's steps (Visual C++ runtime, fonts,
    and for the 32-bit setup its Windows version and runtimes). Keeps saves and everything installed."""
    if not prefix.is_dir():
        raise FileNotFoundError(f"No Wine setup at {prefix}")
    wine_root, icd, frameworks, kosmic = resolve_engine()
    ensure_support()
    environment = wine_environment(prefix, icd, frameworks, kosmic, wine_root)
    wine = wine_root / "bin/wine"
    wineserver = wine_root / "bin/wineserver"
    # A setup in use is never stopped here: the app asks first ("Stop Wine and Update") and stops it itself. A server
    # that is only lingering after its last program ended goes within seconds.
    wait_for_wineserver_exit(prefix, 15)
    try:
        session_open = wineserver_socket(prefix).exists()
    except OSError:
        session_open = False
    if session_open:
        print("log update: the Wine setup is in use (its Wine session is open); nothing changed", flush=True)
        print("status The Wine setup is in use", flush=True)
        return 5
    kill_prefix_wine(prefix, wine_root)
    print("status Updating the Wine setup", flush=True)
    try:
        code = run_wineboot(wine, environment, "-u", timeout=600)
    except subprocess.TimeoutExpired:
        code = -1
        print("log update: wineboot -u did not finish in 10 minutes; its Wine was stopped", flush=True)
        subprocess.run([str(wineserver), "-k"], env=environment, check=False)
    print(f"log update: wineboot -u exited {code}", flush=True)
    # Bounded (it had no limit): a program that stays would have kept Update waiting for ever.
    try:
        subprocess.run([str(wineserver), "-w"], env=environment, check=False, timeout=120)
    except subprocess.TimeoutExpired:
        print("log update: a Windows program was still running after 2 minutes; its Wine was stopped", flush=True)
        subprocess.run([str(wineserver), "-k"], env=environment, check=False)
    kind = "32" if older or setup_type == "32" else "64"
    ensure_prefix(wine, environment, plain=setup_type == "plain", kind=kind)
    if kind == "32":
        prepare_older_prefix(wine, environment, lambda line: print(f"log update: {line}", flush=True))
    if setup_type != "plain":
        # Shipped runtimes this setup doesn't have yet, in one session; a setup made before them gets them here.
        pending = pending_bundled_runtimes(prefix, kind=kind)
        pending += x64_registration_items(prefix, with_runtime=any("registration" in item for item in pending))
        install_runtimes_session(wine, environment, pending,
                                 lambda item: print(f"status Updating the Wine setup: {RUNTIME_GROUPS.get(item.get('group', ''), 'runtimes')}…", flush=True),
                                 lambda line: print(f"log update: {line}", flush=True))
    print("status The Wine setup is up to date", flush=True)
    return code


# Winetricks and Wine's own tools per Wine setup. Winetricks is downloaded on first use (the app asks
# first), kept in the MGT Launcher folder, and run with the game environment; graphics verbs are left out of the list
# (they copy DLLs into the setup, which breaks "graphics switch per launch, never by swapping files").
WINETRICKS = TOOLS / "winetricks"
WINETRICKS_HIDDEN = re.compile(r"^(dxvk|vkd3d|galliumnine|dxvk_nvapi|nvapi|renderer=|d3dx?vk|dgvoodoo|wined3d)", re.I)


def winetricks_version() -> str:
    try:
        found = re.search(r"^WINETRICKS_VERSION=(\S+)", WINETRICKS.read_text(encoding="utf-8", errors="replace"), re.M)
        return found.group(1) if found else ""
    except OSError:
        return ""


def download_winetricks() -> int:
    """Downloads the latest Winetricks release from its official repository (Update Winetricks uses this too)."""
    request = urllib.request.Request("https://api.github.com/repos/Winetricks/winetricks/releases/latest",
                                     headers={"User-Agent": "MGT Launcher"})
    with urllib.request.urlopen(request, timeout=30) as response:
        tag = json.loads(response.read())["tag_name"]
    url = f"https://raw.githubusercontent.com/Winetricks/winetricks/{tag}/src/winetricks"
    WINETRICKS.parent.mkdir(parents=True, exist_ok=True)
    partial = WINETRICKS.with_suffix(".part")
    with urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": "MGT Launcher"}), timeout=60) as response:
        partial.write_bytes(response.read())
    if b"WINETRICKS_VERSION=" not in partial.read_bytes()[:4000]:
        partial.unlink(missing_ok=True)
        raise ValueError("The download is not Winetricks")
    partial.chmod(0o755)
    partial.replace(WINETRICKS)
    for old in WINETRICKS.parent.glob("winetricks-verbs-*.json"):
        old.unlink(missing_ok=True)
    print(f"winetricks-version {winetricks_version()}", flush=True)
    return 0


def winetricks_environment(prefix: Path) -> dict:
    wine_root, icd, frameworks, kosmic = resolve_engine()
    environment = wine_environment(prefix, icd, frameworks, kosmic, wine_root)
    helpers = resources_root().parent / "Helpers" if resources_root() else None
    environment.update({
        "WINE": str(wine_root / "bin/wine"), "WINESERVER": str(wine_root / "bin/wineserver"),
        "WINEPREFIX": str(prefix), "WINEDEBUG": "-all",
        "PATH": ":".join(part for part in [str(helpers) if helpers else "", str(wine_root / "bin"),
                                           "/usr/bin", "/bin", "/usr/sbin", "/sbin"] if part),
        "XDG_CACHE_HOME": str(CACHE), "WINETRICKS_LATEST_VERSION_CHECK": "disabled",
        "WINETRICKS_SUPER_QUIET": "", "WINETRICKS_GUI": "none",
    })
    return environment


def winetricks_verbs() -> int:
    """The verbs Winetricks offers, as JSON lines "verb <category> <name> <description>", cached per version."""
    version = winetricks_version()
    if not version:
        raise FileNotFoundError("Winetricks is not downloaded")
    cache = WINETRICKS.parent / f"winetricks-verbs-{version}.json"
    try:
        verbs = json.loads(cache.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        verbs = []
        for category in ("dlls", "fonts", "settings", "apps"):
            listing = subprocess.run(["/bin/sh", str(WINETRICKS), category, "list"], capture_output=True, text=True,
                                     env=dict(winetricks_environment(TOOLS / "no-setup"), WINEPREFIX=""),
                                     timeout=120).stdout
            for line in listing.splitlines():
                found = re.match(r"^(\S+)\s+(.*)$", line.strip())
                if found and not line.startswith(("=", "Using", "warning", "------")):
                    verbs.append({"category": category, "name": found.group(1), "description": found.group(2).strip()})
        cache.write_text(json.dumps(verbs), encoding="utf-8")
    for verb in verbs:
        if not WINETRICKS_HIDDEN.match(verb["name"]):
            print("verb " + json.dumps(verb), flush=True)
    print(f"winetricks-version {version}", flush=True)
    return 0


def run_winetricks(prefix: Path, verbs: list, force: bool, quiet: bool) -> int:
    """Runs Winetricks verbs in one setup; every output line is passed on ("wt <line>") and the run is recorded in the
    setup's .mgt-runtimes.json ("winetricks": verbs, date, result) for Copy as Fix."""
    if not WINETRICKS.is_file():
        raise FileNotFoundError("Winetricks is not downloaded")
    blocked = [verb for verb in verbs if WINETRICKS_HIDDEN.match(verb)]
    if blocked:
        raise ValueError(f"Not offered in MGT Launcher (graphics are chosen per launch): {', '.join(blocked)}")
    wine_root = resolve_engine()[0]
    kill_prefix_wine(prefix, wine_root)
    if (prefix / "system.reg").is_file():
        keep_setup_portable(prefix, False)   # a moved or copied setup: its links to this Mac user's folders
    command = ["/bin/sh", str(WINETRICKS), "--unattended"] + (["-q"] if quiet else []) + (["--force"] if force else []) + verbs
    process = subprocess.Popen(command, env=winetricks_environment(prefix), stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                               stdin=subprocess.DEVNULL, text=True, errors="replace")
    for line in process.stdout:
        print("wt " + line.rstrip(), flush=True)
    code = process.wait()
    subprocess.run([str(wine_root / "bin/wineserver"), "-w"], env=dict(os.environ, WINEPREFIX=str(prefix)), check=False,
                   timeout=120)
    state = installed_runtimes(prefix)
    state.setdefault("winetricks", []).append({"verbs": verbs, "date": time.strftime("%Y-%m-%d %H:%M"), "exit": code})
    (prefix / ".mgt-runtimes.json").write_text(json.dumps(state, indent=1), encoding="utf-8")
    print(f"winetricks-exit {code}", flush=True)
    return code


def run_wine_tool(prefix: Path, tool: str) -> int:
    """Wine Configuration, Registry Editor or Command Prompt in one setup, with the game environment; waits until
    it is closed."""
    programs = {"winecfg": ["winecfg"], "regedit": ["regedit"], "cmd": ["start", "/wait", "cmd"]}
    if tool not in programs:
        raise ValueError(f"Unknown tool {tool}")
    if (prefix / "system.reg").is_file():
        keep_setup_portable(prefix, False)   # a moved or copied setup: its links to this Mac user's folders
    wine_root, icd, frameworks, kosmic = resolve_engine()
    environment = wine_environment(prefix, icd, frameworks, kosmic, wine_root)
    code = subprocess.run([str(wine_root / "bin/wine")] + programs[tool], env=environment, check=False).returncode
    subprocess.run([str(wine_root / "bin/wineserver"), "-w"], env=environment, check=False, timeout=60)
    return code


def backup_setup(prefix: Path, name: str) -> int:
    """Back Up This Setup Now: an APFS clone in Backups/Wine setups (no extra space until they differ),
    taken with the setup's Wine stopped."""
    wine_root = resolve_engine()[0]
    subprocess.run([str(wine_root / "bin/wineserver"), "-k"], env=dict(os.environ, WINEPREFIX=str(prefix)), check=False)
    wait_for_wineserver_exit(prefix)
    folder = SUPPORT / "Backups/Wine setups"
    folder.mkdir(parents=True, exist_ok=True)
    target = folder / f"{re.sub(r'[/:]', '-', name)} {time.strftime('%Y-%m-%d %H.%M.%S')}"
    if subprocess.run(["cp", "-cR", str(prefix), str(target)], check=False).returncode != 0:
        shutil.rmtree(target, ignore_errors=True)
        raise OSError("The backup could not be made")
    print(f"backup {target}", flush=True)
    return 0


def install_runtimes_command(prefix: Path, ids: list, repair: bool) -> int:
    """The Runtimes sheet: the chosen shipped runtimes into one setup, in one session, installed again
    when `repair`. Prints "runtime-start <id>" and "runtime-end <id> <code>" lines for the sheet, "log" lines too."""
    if not (prefix / "system.reg").is_file():
        raise FileNotFoundError(f"No Wine setup at {prefix}")
    bundle = bundled_runtimes()
    if bundle is None:
        raise FileNotFoundError("This copy of the app has no shipped runtimes")
    keep_setup_portable(prefix, False)   # a moved or copied setup: its links to this Mac user's folders
    wine_root, icd, frameworks, kosmic = resolve_engine()
    environment = wine_environment(prefix, icd, frameworks, kosmic, wine_root)
    wine = wine_root / "bin/wine"
    kill_prefix_wine(prefix, wine_root)
    items = [item for item in bundle[1] if item["id"] in ids]
    results = install_runtimes_session(wine, environment, items,
                                       lambda item: print(f"runtime-start {item['id']}", flush=True),
                                       lambda line: print(f"log {line}", flush=True), repair=repair)
    for item_id, code in results.items():
        print(f"runtime-end {item_id} {code}", flush=True)
    state = installed_runtimes(prefix)
    for item_id in results:
        state.setdefault("bundledInfo", {}).setdefault(item_id, {})["by"] = "you"
    (prefix / ".mgt-runtimes.json").write_text(json.dumps(state, indent=1), encoding="utf-8")
    return 0 if all(code in (0, 1638, 3010) for code in results.values()) else 1


def installer_log_text(log: Path) -> str:
    """An installer's own log (Inno Setup writes UTF-8 with a mark, older versions UTF-16)."""
    try:
        data = log.read_bytes()
    except OSError:
        return ""
    if data[:2] in (b"\xff\xfe", b"\xfe\xff"):
        return data.decode("utf-16", errors="replace")
    return data.decode("utf-8-sig", errors="replace")


# A WiX Burn installer's log has fixed message numbers ("[0198:01AC][2026-12-01T12:59:22]i301: Applying execute
# package"): where each step of it begins. It says nothing in between, so there is no percentage.
BURN_STEPS = (("Checking", {"i100"}), ("Downloading", {"i338"}), ("Installing", {"i301"}), ("Finishing", {"i399", "i007"}))


def burn_step(text: str) -> int:
    """How far a Burn installer is, by its log: the number of the last of BURN_STEPS that has begun (0: none)."""
    seen = set(re.findall(r"^\[[0-9A-Fa-f]+:[0-9A-Fa-f]+\]\[[^\]]*\]([a-z]\d{3}):", text, re.MULTILINE))
    return max((number for number, (_, marks) in enumerate(BURN_STEPS, 1) if marks & seen), default=0)


def uninstall_version(prefix: Path, display_name: str) -> str:
    """The version Windows' list of installed programs holds for `display_name` (DisplayVersion of its Uninstall key
    in the setup's system.reg), or "" when it is not listed."""
    try:
        text = (prefix / "system.reg").read_text(encoding="utf-8", errors="replace")
    except OSError:
        return ""
    wanted = f'"DisplayName"="{display_name}"'.lower()
    for section in text.split("\n[")[1:]:
        header, _, body = section.partition("\n")
        if "\\uninstall\\" not in header.lower():
            continue
        lines = body.split("\n\n", 1)[0].splitlines()
        if not any(line.strip().lower() == wanted for line in lines):
            continue
        for line in lines:
            if line.startswith('"DisplayVersion"="'):
                return line[len('"DisplayVersion"="'):].rstrip().rstrip('"')
    return ""


# Store launchers (Rockstar Games Launcher): which games a launcher has installed, read from the launcher's own
# records in its setup's registry file (no Wine is started), and the settings file of that setup,
# <setup>/mgt-programs.conf, which the launcher's Wine reads whenever a Windows program is started
# (runtime/wines/rockstar): a section per Mac folder, lines NAME=value and -NAME, the longest matching folder wins.
# Everything launcher-specific is the profile's "launcherGames" block.
PROGRAM_SETTINGS_FILE = "mgt-programs.conf"
PROGRAM_SETTINGS_LIMIT = 65000   # the Wine side reads 65535 bytes and cuts a longer file off
# Read by the Wine server or by every program of a session alike, or the session's own link: never per program.
SESSION_WIDE_VARIABLES = ("WINEPREFIX", "WINESERVER", "WINEMSYNC", "WINEESYNC", "WINEWFUSYNC", "WINE_THREAD_QOS", "TZ",
                          "USER", "PATH", "WINE_MGT_", "WINEBOOT_HIDE_DIALOG", "MGT_PROGRAM_NAMES", "MGT_PROGRAM_SETTINGS",
                          "MGT_GAME_DISPLAY")


def registry_text(value: str) -> str | None:
    """A string value as Wine writes it in a .reg file ("C:\\\\a\\\\b", with \\" and \\xNNNN), or None for other kinds."""
    value = value.strip()
    if len(value) < 2 or not (value.startswith('"') and value.endswith('"')):
        return None
    out, i, body = [], 0, value[1:-1]
    while i < len(body):
        char = body[i]
        if char == "\\" and i + 1 < len(body):
            following = body[i + 1]
            if following == "x":
                digits = re.match(r"[0-9a-fA-F]{1,4}", body[i + 2:i + 6])
                if digits:
                    out.append(chr(int(digits.group(), 16)))
                    i += 2 + len(digits.group())
                    continue
            if following == "0":
                break   # the text ends at its first NUL; what follows is whatever was in memory
            out.append({"n": "\n", "r": "\r", "t": "\t"}.get(following, following))
            i += 2
            continue
        out.append(char)
        i += 1
    return "".join(out)


def registry_readable(prefix: Path) -> bool:
    """Whether the setup's system.reg could be read as a Wine registry file: only then may an empty list of records
    mean "nothing installed" (the app takes tiles out of a launcher's tab on that)."""
    try:
        with open(prefix / "system.reg", "rb") as file:
            return file.read(13) == b"WINE REGISTRY"
    except OSError:
        return False


def registry_keys(prefix: Path, parent: str) -> dict[str, dict[str, str]]:
    """The keys directly under `parent` ("Software\\Wow6432Node\\Rockstar Games") in the setup's system.reg, each with
    its string values. Names are compared without case, as Windows does."""
    try:
        text = (prefix / "system.reg").read_text(encoding="utf-8", errors="replace")
    except OSError:
        return {}
    wanted = parent.strip("\\").lower() + "\\"
    found: dict[str, dict[str, str]] = {}
    for section in text.split("\n[")[1:]:
        header, _, body = section.partition("\n")
        key = header.rsplit("]", 1)[0].replace("\\\\", "\\")
        if not key.lower().startswith(wanted) or "\\" in key[len(wanted):] or not key[len(wanted):]:
            continue
        values: dict[str, str] = {}
        for line in body.split("\n\n", 1)[0].splitlines():
            match = re.match(r'"((?:[^"\\]|\\.)*)"=(.*)$', line)
            if match:
                value = registry_text(match.group(2))
                if value is not None:
                    values[match.group(1).replace("\\\\", "\\").lower()] = value
        found[key[len(wanted):]] = values
    return found


def mac_path(prefix: Path, windows: str) -> Path | None:
    """The Mac file or folder a Windows path of this setup stands for (through the setup's drive links), with every
    link followed: the form the launcher's Wine compares a started program with. None when the drive is not there."""
    windows = windows.strip().strip('"')
    if len(windows) < 2 or windows[1] != ":":
        return None
    drive = prefix / "dosdevices" / (windows[0].lower() + ":")
    if not drive.exists():
        return None
    rest = windows[2:].replace("\\", "/").strip("/")
    return Path(os.path.realpath(drive / rest if rest else drive))


def install_file_program(folder: Path, relative: str) -> Path | None:
    """The program a game's own install file names as its start (EA's __Installer\\installerdata.xml): the first
    <launcher> that is neither a trial nor hidden. Its <filePath> is "[registry value]Game\\Bin\\Game.exe", with the
    game's folder in the registry value. None when the file or the program is missing, damaged or outside the folder."""
    import xml.etree.ElementTree as ElementTree
    try:
        path = folder.joinpath(*[part for part in relative.replace("\\", "/").split("/") if part])
        if not path.is_file() or path.stat().st_size > 8_000_000:
            return None
        data = path.read_bytes()
        text = data.decode("utf-16") if data[:2] in (b"\xff\xfe", b"\xfe\xff") else data.decode("utf-8-sig")
        if "<!DOCTYPE" in text or "<!ENTITY" in text:
            return None
        # Read as text: its own encoding line may name another encoding.
        root = ElementTree.fromstring(re.sub(r"^\s*<\?xml[^>]*\?>", "", text))
        inside = Path(os.path.realpath(folder))
        for launcher in root.iter():
            if launcher.tag.rsplit("}", 1)[-1] != "launcher":
                continue
            values = {item.tag.rsplit("}", 1)[-1]: (item.text or "").strip() for item in launcher}
            if values.get("trial") == "1" or values.get("hidden") == "1":
                continue
            match = re.fullmatch(r"\[[^\]]+\]([^\[\]:]+\.exe)", values.get("filePath", ""), re.IGNORECASE)
            parts = [part for part in match.group(1).replace("\\", "/").split("/") if part] if match else []
            if not parts or ".." in parts:
                continue
            program = Path(os.path.realpath(inside.joinpath(*parts)))
            if program.is_file() and inside in program.parents:
                return program
    except (OSError, ValueError, ElementTree.ParseError):
        pass
    return None


def readable_name(key: str, folder: str) -> str:
    """A game's name when its launcher recorded none: the key's, but the folder's when the key is only a number or a
    {...} id (Ubisoft Connect's "2010" in "G:\\Far Cry Primal")."""
    last = re.split(r"[\\/]", folder.strip().strip('"').rstrip("\\/"))[-1]
    return last if re.fullmatch(r"\d+|\{.*\}", key) and last and not last.endswith(":") else key


def launcher_records(prefix: Path, spec: dict) -> tuple[list[Path], list[dict]]:
    """What a store launcher has recorded in its setup: the Mac folders of its own parts, and its installed games
    ({"id", "name", "version", "folder", "program"}; folder and program as Mac paths, "missing" when the folder is
    not there, e.g. its disk is away)."""
    products = registry_keys(prefix, str(spec.get("key", "")))
    listed = registry_keys(prefix, str(spec.get("uninstallKey", ""))) if spec.get("uninstallKey") else {}
    # A product and its entry in Windows' list of installed programs are matched by their folder: the two key names
    # can differ (Rockstar: a short name here, the full title there). The name is the fallback.
    location_value = str(spec.get("locationValue", "InstallLocation")).lower()
    place = lambda path: path.strip().strip('"').rstrip("\\/").replace("/", "\\").lower()
    by_folder = {place(values[location_value]): values for values in listed.values() if values.get(location_value)}
    listed = {name.lower(): values for name, values in listed.items()}
    own = {str(name).lower() for name in spec.get("ownKeys", [])}
    folder_value = str(spec.get("folderValue", "InstallFolder")).lower()
    # A key that also lists other programs (Windows' list of installed programs): only the entries whose values
    # contain these texts are the launcher's games.
    only = {str(name).lower(): str(text).lower() for name, text in (spec.get("onlyWhen") or {}).items()}
    own_folders: list[Path] = []
    games: list[dict] = []
    # A launcher whose games are started by a code of its own (Battle.net's `--exec="launch OSI"`): each game's code,
    # from the launcher's own catalog first, else the profile's table of codes seen in the launcher's log ("known").
    codes = spec.get("launchCodes") if isinstance(spec.get("launchCodes"), dict) else None
    known_codes = {str(key).lower(): str(value) for key, value in ((codes or {}).get("known") or {}).items()}
    catalog = catalog_launch_codes(prefix, str(codes["catalog"])) if codes and codes.get("catalog") and products else None
    code_of = lambda uid: (catalog or {}).get(uid.lower()) or known_codes.get(uid.lower()) or ""
    for name, values in sorted(products.items(), key=lambda item: item[0].lower()):
        folder = mac_path(prefix, values.get(folder_value, ""))
        if name.lower() in own:
            if folder is not None:
                own_folders.append(folder)
            continue
        if not values.get(folder_value) or any(text not in values.get(value, "").lower() for value, text in only.items()):
            continue
        entry = by_folder.get(place(values[folder_value])) or listed.get(name.lower(), {})
        # DisplayIcon: the main program, sometimes with ",0" after it
        icon = re.sub(r",\s*-?\d+$", "", entry.get(str(spec.get("programValue", "DisplayIcon")).lower(), "").strip()).strip('"')
        program = mac_path(prefix, icon) if icon.lower().endswith(".exe") else None
        # The launcher's own starter for the game, when the profile names one ("Play*.exe": Rockstar's PlayGTAV.exe):
        # the program that asks the launcher to start the title. The main program started directly does not always
        # go through the launcher (GTA V Enhanced, 2026-11-28). Only when exactly one file fits.
        starter = None
        pattern = str(spec.get("starterPattern", "")).lower()
        if pattern and folder is not None and folder.is_dir():
            fits = sorted(item for item in folder.iterdir() if item.is_file() and fnmatch.fnmatch(item.name.lower(), pattern))
            if len(fits) == 1:
                starter = fits[0]
        # Or the program the game's own install file names, which is what the launcher itself starts.
        if starter is None and spec.get("installFile") and folder is not None:
            starter = install_file_program(folder, str(spec["installFile"]))
        code = None
        if codes is not None:
            uid = launcher_uid(entry or values, codes)
            if uid:
                code = code_of(uid)
        games.append({
            "id": name,
            "name": entry.get(str(spec.get("nameValue", "DisplayName")).lower(), "") or readable_name(name, values[folder_value]),
            "version": entry.get(str(spec.get("versionValue", "DisplayVersion")).lower(), ""),
            "windowsFolder": values.get(folder_value, ""),
            "folder": str(folder) if folder is not None else "",
            "program": str(program) if program is not None else "",
            "starter": str(starter) if starter is not None else "",
            "missing": folder is None or not folder.is_dir(),
            **({"launchCode": code or ""} if codes is not None else {}),
        })
    return own_folders, games + located_games(prefix, spec, games, code_of)


def wire_fields(data: bytes):
    """The (number, value) pairs of one protocol buffer message: a whole number, or bytes for a text or an inner
    message; fixed-size numbers are passed over. ValueError when the data is not such a message."""
    at = 0

    def number() -> int:
        nonlocal at
        value = shift = 0
        while True:
            if at >= len(data) or shift > 63:
                raise ValueError("cut off")
            byte = data[at]
            at += 1
            value |= (byte & 127) << shift
            if byte < 128:
                return value
            shift += 7

    while at < len(data):
        tag = number()
        kind = tag & 7
        if kind == 0:
            yield tag >> 3, number()
        elif kind in (1, 2, 5):
            length = number() if kind == 2 else 8 if kind == 1 else 4
            if at + length > len(data):
                raise ValueError("cut off")
            if kind == 2:
                yield tag >> 3, data[at:at + length]
            at += length
        else:
            raise ValueError("not a message")


def located_products(prefix: Path, spec: dict) -> list[tuple[str, str]] | None:
    """The products (id, Windows folder) in the launcher's own list of installed games: the profile's `located`
    ("file": Battle.net's ProgramData\\Battle.net\\Agent\\product.db). A game the user only showed to Battle.net
    ("Locate the game") is in it and not in Windows' list of installed programs. Of the file, per product, only the id
    and the folder are used; the rest is not kept or printed. None when the file is not there or not readable (the
    launcher replaces it while it runs): then nothing is known about located games. [] without `located`."""
    located = spec.get("located")
    if not isinstance(located, dict) or not located.get("file"):
        return []
    file = prefix / "drive_c" / str(located["file"]).replace("\\", "/")
    try:
        if file.stat().st_size > 4 << 20:
            return None
        products = []
        for field, value in wire_fields(file.read_bytes()):
            if field != 1 or not isinstance(value, bytes):
                continue
            uid = folder = ""
            for inner, part in wire_fields(value):
                if inner == 1 and isinstance(part, bytes):
                    uid = part.decode("utf-8")
                elif inner == 3 and isinstance(part, bytes):
                    folder = next((path.decode("utf-8") for number, path in wire_fields(part)
                                   if number == 1 and isinstance(path, bytes)), "")
            if uid and re.match(r"^[A-Za-z]:[\\/]", folder):
                products.append((uid, folder.replace("/", "\\")))
        return products
    except (OSError, ValueError):
        return None


def located_games(prefix: Path, spec: dict, games: list[dict], code_of) -> list[dict]:
    """Entries, as launcher_records makes them, for the located products that are not among `games` (by folder or
    name). The profile's `located.programs` names each known product and its program; another one counts when its
    folder holds a program of the folder's own name. A folder without its program yet (a download) gives none."""
    located = spec.get("located") if isinstance(spec.get("located"), dict) else {}
    programs = {str(uid).lower(): entry for uid, entry in (located.get("programs") or {}).items()}
    skipped = {str(uid).lower() for uid in located.get("ownProducts") or []}
    place = lambda path: path.strip().strip('"').rstrip("\\/").replace("/", "\\").lower()
    folders = {place(game["windowsFolder"]) for game in games}
    names = {game["id"].lower() for game in games}
    found = []
    for uid, windows in located_products(prefix, spec) or []:
        if uid.lower() in skipped or place(windows) in folders:
            continue
        entry = programs.get(uid.lower()) or {}
        name = str(entry.get("name") or windows.rstrip("\\").rsplit("\\", 1)[-1])
        relative = str(entry.get("program") or name + ".exe")
        folder = mac_path(prefix, windows)
        missing = folder is None or not folder.is_dir()
        program = None if missing else folder / relative.replace("\\", "/")
        if name.lower() in names or (program is not None and not program.is_file()):
            continue
        folders.add(place(windows))
        names.add(name.lower())
        found.append({"id": name, "name": name, "version": "", "windowsFolder": windows,
                      "folder": str(folder) if folder is not None else "",
                      "program": os.path.realpath(program) if program is not None else "", "starter": "",
                      "missing": missing, **({"launchCode": code_of(uid)} if spec.get("launchCodes") else {})})
    return found


def launcher_uid(values: dict[str, str], codes: dict) -> str:
    """A game's id in its launcher's own records, taken from one of its registry values by a pattern (the profile's
    launchCodes.idFrom: {"UninstallString": "--uid=([^\\s\\"]+)"}). "" when none fits."""
    for name, pattern in (codes.get("idFrom") or {}).items():
        match = re.search(str(pattern), values.get(str(name).lower(), ""))
        if match:
            return match.group(1)
    return ""


def catalog_launch_codes(prefix: Path, folder: str) -> dict[str, str] | None:
    """The launch code of each game id, from the game catalog a launcher keeps in its cache (the profile's
    launchCodes.catalog, a Windows folder inside each user's profile: Battle.net's "AppData\\Local\\Battle.net\\Cache").
    The catalog is the store's own: JSON pieces with a "fragment_id", each listing products; a product's "id" is the
    code its launcher starts it with, and the ids of its installs are under base.types.<type>.uid. Only the release
    install ("retail") of a product counts: the launcher only selects the others. Only files of at most 4 MB that are
    such a piece are used; nothing else in the folder is kept, printed or changed. None when there is no such folder."""
    users = prefix / "drive_c" / "users"
    roots = [user / folder.replace("\\", "/") for user in sorted(users.iterdir()) if user.is_dir()] if users.is_dir() else []
    roots = [root for root in roots if root.is_dir()]
    if not roots:
        return None
    codes: dict[str, str] = {}
    for root in roots:
        for place, _, names in os.walk(root):
            for name in names:
                path = Path(place) / name
                try:
                    if path.is_symlink() or path.stat().st_size > 4 << 20:
                        continue
                    data = path.read_bytes()
                except OSError:
                    continue
                if b'"fragment_id"' not in data:
                    continue
                try:
                    piece = json.loads(data)
                except ValueError:
                    continue
                if not isinstance(piece, dict) or "fragment_id" not in piece:
                    continue
                for product in piece.get("products") or []:
                    if not isinstance(product, dict) or not isinstance(product.get("id"), str):
                        continue
                    types = ((product.get("base") or {}).get("types") or {}) if isinstance(product.get("base"), dict) else {}
                    retail = types.get("retail") if isinstance(types, dict) else None
                    if isinstance(retail, dict) and isinstance(retail.get("uid"), str) and retail["uid"]:
                        codes.setdefault(retail["uid"].lower(), product["id"])
    return codes


def program_settings_text(sections: list[tuple[Path, dict]], base: dict) -> tuple[str, list[str]]:
    """The settings file's text. `base` is the environment the session's programs start with (the launcher's);
    `sections` are (Mac folder, the environment the programs in it shall have). Every section names every variable in
    which any section differs from the base, so a program gets its folder's settings whichever program started it.
    Returns the text and the names left out (not writable in the file)."""
    names: set[str] = set()
    for _, wanted in sections:
        names.update(key for key in set(wanted) | set(base) if wanted.get(key) != base.get(key))
    skipped = sorted(name for name in names if any(name.startswith(prefix) for prefix in SESSION_WIDE_VARIABLES)
                     or not re.fullmatch(r"[A-Za-z0-9_]+", name))
    names -= set(skipped)
    lines = ["# Written by MGT Launcher at every start of this setup's launcher and when a game's settings change.",
             "# Format 1: [a Mac folder or program], NAME=value, -NAME (remove). Changes made here are lost."]
    for folder, wanted in sections:
        lines.append(f"[{folder}]")
        for name in sorted(names):
            value = wanted.get(name)
            if value is None:
                lines.append(f"-{name}")
            elif "\n" in str(value) or "\r" in str(value):
                skipped.append(name)
            else:
                lines.append(f"{name}={value}")
    return "\n".join(lines) + "\n", sorted(set(skipped))


def named_folders(prefix: Path, spec: dict, key: str) -> list[Path]:
    """The Mac folders of the Windows folders a profile names under `key` ("ownFolders", "gamesFolders"), also of those
    that do not exist yet: the Wine side reads the file at every program start and skips a folder that is not there."""
    return [folder for folder in (mac_path(prefix, str(windows)) for windows in spec.get(key) or []) if folder is not None]


def write_program_settings(prefix: Path, spec: dict, base: dict, game_environment, note, default: dict | None = None) -> int:
    """Writes <setup>/mgt-programs.conf: the launcher's own folders (its records' and its profile's) keep `base`; every
    installed game gets game_environment(game) (a dict, or None to leave the game to the section it falls under).
    `default` is for every other program ("[/]") and for folders where the launcher puts games inside its own: so the
    launcher's settings reach only the launcher, also when a game was installed a moment ago. It also makes the
    launcher's section name all its own variables without any game: a service gets its Mac side from the session but
    a new Windows side, and a setting on one side only (MGT_FEX_MAPJIT) ends it at once. Without a known folder of the
    launcher there is no "[/]", which would take the launcher's settings away. Returns the number of games with a
    section."""
    recorded, games = launcher_records(prefix, spec)
    own_folders = list(dict.fromkeys(named_folders(prefix, spec, "ownFolders") + recorded))
    sections: list[tuple[Path, dict]] = [(folder, base) for folder in own_folders]
    if default is not None and own_folders:
        sections.insert(0, (Path("/"), default))
        sections += [(folder, default) for folder in named_folders(prefix, spec, "gamesFolders")]
        # Programs outside those folders that keep the launcher's settings (Windows' msiexec.exe, in which the .NET
        # steps of the EA app's installer packages run).
        sections += [(program, base) for program in named_folders(prefix, spec, "ownPrograms")]
    shared = list(sections)
    written = 0
    for game in games:
        if game["missing"]:
            note(f"per-program settings: {game['id']}: its folder is not there; no section")
            continue
        wanted = game_environment(game)
        if wanted is not None:
            sections.append((Path(game["folder"]), wanted))
            written += 1
    text, skipped = program_settings_text(sections, base)
    target = prefix / PROGRAM_SETTINGS_FILE
    if len(text.encode()) > PROGRAM_SETTINGS_LIMIT and written and len(shared) > len(own_folders):
        # The launcher's and the default sections stay: without them the launcher's service does not run.
        note(f"per-program settings: the file would be {len(text.encode())} bytes, more than this Wine reads "
             f"({PROGRAM_SETTINGS_LIMIT}); the games' own sections are left out, they run with the defaults")
        sections, written = shared, 0
        text, skipped = program_settings_text(sections, base)
    if len(text.encode()) > PROGRAM_SETTINGS_LIMIT:
        note(f"per-program settings: the file would be {len(text.encode())} bytes, more than this Wine reads "
             f"({PROGRAM_SETTINGS_LIMIT}); not written, the games run with the launcher's settings")
        target.unlink(missing_ok=True)
        return 0
    temporary = target.with_suffix(".conf.new")
    temporary.write_text(text, encoding="utf-8")
    os.replace(temporary, target)
    note(f"per-program settings: {len(own_folders)} launcher folder(s), {written} game(s), "
         f"{max(0, text.count(chr(10)) - 2 - len(sections))} lines" + (f"; left out: {', '.join(skipped)}" if skipped else ""))
    return written



# A store launcher's install alert and install trace (runtime/wines/rockstar patch 0005; Ubisoft's and the EA app's
# Wines take the same ntdll). <setup>/mgt-watch.conf lists registry keys, one per line, in the form Windows' kernel
# names them; a program that creates, changes or deletes a key or value under one makes the Wine add a line to
# <setup>/mgt-alerts, which the app watches while the launcher's session is open, to read the launcher's games again.
# Without the file the Wine does nothing of it. A "save" line (patch 0007) also makes the Wine write its registry
# file within seconds after a change there, so the app reads a new game's records at once; the launcher's own keys
# ("ownKeys", written at every start) are plain lines inside it: the longest line decides. The profile's
# launcherGames "watch" block: "keys" (keys of the setup's HKEY_LOCAL_MACHINE; default: "key" and "uninstallKey"),
# "files" (Windows files of the launcher's records: the trace names the files opened in their folders).
WATCH_FILE = "mgt-watch.conf"


def write_watch_file(prefix: Path, spec: dict, note) -> None:
    watch = spec.get("watch")
    target = prefix / WATCH_FILE
    if not isinstance(watch, dict):
        target.unlink(missing_ok=True)
        return
    keys = watch.get("keys") or [spec.get("key"), spec.get("uninstallKey")]
    nt = lambda key: "\\Registry\\Machine\\" + str(key).strip().strip("\\")
    lines = ["save " + nt(key) for key in keys if key and str(key).strip("\\ ")]
    if spec.get("key"):
        lines += [nt(str(spec["key"]).strip("\\") + "\\" + str(own).strip("\\")) for own in spec.get("ownKeys") or []]
    text = "# Written by MGT Launcher at every start of this setup's launcher. Changes made here are lost.\n" \
           + "".join(line + "\n" for line in dict.fromkeys(lines))
    try:
        if target.is_file() and target.read_text(encoding="utf-8") == text:
            return
        temporary = target.with_name(WATCH_FILE + ".new")
        temporary.write_text(text, encoding="utf-8")
        os.replace(temporary, target)
        note(f"install alert: {len(lines)} registry key(s) watched")
    except OSError as error:
        note(f"install alert: the watch file was not written ({error})")


def wine_unix_forms(prefix: Path, windows: str) -> list[str]:
    """The Mac paths under which the Wine names a Windows path of this setup: through the drive link
    (<setup>/dosdevices/g:/…, as a program opens it) and through where the link leads (<setup>/drive_c/…, the games
    folder; as the Wine server gives names back), each also with the setup's own links resolved."""
    windows = windows.strip().strip('"')
    if len(windows) < 2 or windows[1] != ":" or not windows[0].isalpha():
        return []
    rest = [part for part in windows[2:].replace("/", "\\").split("\\") if part]
    forms: list[str] = []
    for setup in dict.fromkeys([str(prefix), os.path.realpath(prefix)]):
        link = Path(setup) / "dosdevices" / (windows[0].lower() + ":")
        forms.append(str(link.joinpath(*rest)))
        if link.is_symlink():
            forms.append(str(Path(os.path.realpath(link)).joinpath(*rest)))
            forms.append(str(Path(os.path.normpath(link.parent / os.readlink(link))).joinpath(*rest)))
    return list(dict.fromkeys(form.rstrip("/") or "/" for form in forms))


def store_trace_environment(prefix: Path, spec: dict, note) -> dict:
    """The variables that turn the Wine's install trace on for one launcher session (a debug-only switch on the
    launcher's tab): its file in Logs/Traces, the games drive (files made, renamed and deleted there, folders listed)
    and the folders of the watched files (which files are opened there, names only). Never contents, and no account
    folders (the Wine side leaves out Windows' users folders)."""
    watch = spec.get("watch") if isinstance(spec.get("watch"), dict) else {}
    folders: list[str] = []
    letter_file = prefix / GAMES_DRIVE_FILE
    letter = (letter_file.read_text(encoding="utf-8").strip()[:1] if letter_file.is_file() else "") \
        or str(spec.get("gamesDrive") or "")[:1]
    if letter:
        folders += wine_unix_forms(prefix, letter + ":\\")
    opens: list[str] = []
    for file in watch.get("files") or []:
        folder = str(file).replace("/", "\\").rsplit("\\", 1)[0]
        opens += wine_unix_forms(prefix, folder)
    stamp = time.strftime("%Y-%m-%d %H-%M-%S")
    trace = logs_folder("Traces") / f"{prefix.name} store trace {stamp}.txt"
    note(f"store trace on: {trace}")
    return {"MGT_STORE_TRACE": str(trace), "MGT_STORE_TRACE_FOLDERS": "|".join(dict.fromkeys(folders)),
            "MGT_STORE_TRACE_OPENS": "|".join(dict.fromkeys(opens))}


def program_arguments(text: str, game: dict) -> dict:
    """A game's tile arguments for the launcher's Wine (runtime/wines/rockstar patch 0006): added to the command line
    of the game's own program (its record's, by file name) whoever starts it, also the launcher; not twice. In Windows'
    quoting, as the Wine adds them to the command line as they are."""
    try:
        words = shlex.split(text or "", posix=True)
    except ValueError:
        return {}
    name = Path(game.get("program") or "").name
    if not words or not name:
        return {}
    return {"MGT_PROGRAM_ARGUMENTS": subprocess.list2cmdline(words), "MGT_PROGRAM_ARGUMENTS_FOR": name}

def session_windows(prefix: Path, action: str, parts: list, title: str = "", window_class: str = "", wait: int = 0) -> int:
    """Minimizes or reports a store launcher's main window inside its open Wine session, with the app's small
    Windows helper (engine/mgt-windows.exe; its source says which window and why a helper). Prints "windows main
    minimized|was-minimized|shown|none" ("windows none" when no session is open or the helper is not in this app);
    for "list", "window <class>|<title>|<size>|minimized 0/1" per window of the launcher's programs."""
    helper = ROOT / "mgt-windows.exe"
    try:
        session_open = wineserver_socket(prefix).exists()
    except OSError:
        session_open = False
    if action not in ("minimize-main", "state", "list") or not parts or not helper.is_file() or not session_open \
            or (action != "list" and not (title or window_class)):
        print("windows none", flush=True)
        return 0
    wine_root, icd, frameworks, kosmic = resolve_engine()
    # A driver file of its own name: the session's own (vulkan-icd.json) is not written again.
    environment = wine_environment(prefix, icd, frameworks, kosmic, wine_root, icd_name="vulkan-icd-tool.json")
    environment["WINEDEBUG"] = "-all"
    # A file per run: a minimize-main may still be waiting while another run asks.
    result = prefix / f"drive_c/windows/temp/mgt-windows-{os.getpid()}.txt"
    result.parent.mkdir(parents=True, exist_ok=True)
    result.unlink(missing_ok=True)
    wait = max(0, min(wait, 900)) if action == "minimize-main" else 0
    try:
        subprocess.run([str(wine_root / "bin/wine"), str(helper), action, f"C:\\windows\\temp\\{result.name}", str(wait),
                        title or "-", window_class or "-"] + [str(part) for part in parts],
                       env=environment, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=wait + 60, check=False)
        answer = result.read_text(encoding="utf-8", errors="replace").strip()
    except (OSError, subprocess.TimeoutExpired):
        answer = ""
    result.unlink(missing_ok=True)
    if action == "list":
        for line in answer.splitlines():
            print(f"window {line}", flush=True)
        return 0
    print(f"windows {answer or 'none'}", flush=True)
    return 0


GAMES_DRIVE_FILE = ".mgt-games-drive"   # in the setup: the letter chosen for it (GamesDrive.swift reads it too)


def save_games_drive_letter(prefix: Path, letter: str | None) -> None:
    file = prefix / GAMES_DRIVE_FILE
    if letter is None:
        file.unlink(missing_ok=True)
        return
    temporary = file.with_name(GAMES_DRIVE_FILE + ".new")
    temporary.write_text(letter.upper() + "\n", encoding="utf-8")
    os.replace(temporary, file)


def saved_games_drive_letter(prefix: Path) -> str:
    """The letter kept for the setup's games drive, lowercase; "" when none is."""
    try:
        return (prefix / GAMES_DRIVE_FILE).read_text(encoding="utf-8").strip()[:1].lower()
    except OSError:
        return ""


HELD_DRIVE = "../.mgt-games-drive-not-chosen"   # GamesDrive.swift knows it too (`held`)


def is_held_drive(link: Path) -> bool:
    """A games drive's letter kept free while no folder is chosen: a link to nothing, which no program sees as a drive."""
    try:
        return os.readlink(link) == HELD_DRIVE
    except OSError:
        return False


def hold_games_drive_letter(devices: Path, letter: str) -> None:
    """Keeps the letter saved for a setup's games drive from Wine's disks while no folder is chosen; a letter that was
    kept before another one was chosen is free again. A letter a connected disk has is left alone."""
    try:
        for link in devices.iterdir():
            if link.name.lower() != f"{letter}:" and is_held_drive(link):
                link.unlink()
        if re.fullmatch(r"[d-y]", letter) and not any(os.path.lexists(devices / f"{letter}{end}") for end in (":", "::")):
            (devices / f"{letter}:").symlink_to(HELD_DRIVE)
    except OSError:
        pass


def reserve_games_drive(prefix: Path, letter: str, folder: Path | None) -> bool:
    """The games drive of a setup that is about to be made, before its Wine runs for the first time. Wine gives every
    disk and mounted disk image the first letter from C: on that has no link in dosdevices (mountmgr's add_drive), also
    while it makes the setup, so a letter linked later may be taken by then. Wine makes drive_c, C: and Z: only when it
    makes the dosdevices folder itself (ntdll's setup_config_dir): here that folder is made as Wine makes it, plus the
    games drive (without a folder the letter is only held). A setup that has drives already is left alone. Returns
    whether the letter is taken now."""
    letter = letter.strip().rstrip(":").lower()
    folder = folder.expanduser() if folder is not None else None
    if folder is not None and not folder.is_dir():
        folder = None
    devices = prefix / "dosdevices"
    if not re.fullmatch(r"[d-y]", letter) or os.path.lexists(devices):
        return False
    making = prefix / ".dosdevices.new"
    try:
        prefix.mkdir(parents=True, exist_ok=True)
        (prefix / "drive_c").mkdir(exist_ok=True)
        shutil.rmtree(making, ignore_errors=True)
        making.mkdir()
        (making / "c:").symlink_to("../drive_c")
        (making / "z:").symlink_to("/")
        (making / f"{letter}:").symlink_to(folder or HELD_DRIVE)
        save_games_drive_letter(prefix, letter)
        os.rename(making, devices)
    except OSError as error:
        shutil.rmtree(making, ignore_errors=True)
        print(f"log games drive {letter.upper()}: not reserved before Windows was set up: {error}", flush=True)
        return False
    print(f"log games drive {letter.upper()}: " + (f"reserved for {folder}" if folder else "held, no folder yet"), flush=True)
    return True


def set_games_drive(prefix: Path, letter: str, folder: Path | None, new: bool = False, instead_of: str = "") -> int:
    """A Mac folder (or a whole disk) as drive `letter` of the setup, or the drive taken away when folder is None.
    Only a drive this function made (a link) is ever replaced; Wine's own drives are left alone, also a letter Wine
    gave a disk (it has a second link, "x::", to the disk's device).
    `new`: the setup's first games drive; `instead_of`: it replaces that letter. The letter must be free for both, and
    it is kept in the setup. The old link goes last: whatever fails before, the old letter is still there and in use."""
    letter = letter.strip().rstrip(":").lower()
    old = instead_of.strip().rstrip(":").lower()
    if not re.fullmatch(r"[d-y]", letter) or (old and (not re.fullmatch(r"[d-y]", old) or old == letter)):
        print(f"problem: {(letter if not old else old + ' to ' + letter)!r} is not a drive letter a games folder can have", flush=True)
        return 1
    devices = prefix / "dosdevices"
    if not devices.is_dir():
        print(f"problem: {prefix} is not a Wine setup", flush=True)
        return 1
    link = devices / f"{letter}:"
    if is_held_drive(link):
        link.unlink()   # kept for this; the next start keeps it again when no folder comes
    if os.path.lexists(devices / f"{letter}::") or ((new or old) and os.path.lexists(link)):
        print(f"problem: drive {letter.upper()}: is already used in this setup", flush=True)
        return 1
    if link.exists() and not link.is_symlink():
        print(f"problem: drive {letter.upper()}: of this setup is not a link; left alone", flush=True)
        return 1
    if folder is None:
        if link.is_symlink():
            link.unlink()
        print(f"games drive {letter.upper()}: removed", flush=True)
        return 0
    folder = folder.expanduser()
    # A new letter for the folder in use: the folder may be on a disk that is away.
    if not folder.is_dir() and not old:
        print(f"problem: the folder {folder} is not there", flush=True)
        return 1
    if not new and not old:
        if link.is_symlink():
            link.unlink()
        link.symlink_to(folder)
        print(f"games drive {letter.upper()}: {folder}", flush=True)
        return 0
    old_link = devices / f"{old}:"
    if old and (not old_link.is_symlink() or os.path.lexists(devices / f"{old}::")):
        print(f"problem: drive {old.upper()}: of this setup is not a games drive; left alone", flush=True)
        return 1
    file = prefix / GAMES_DRIVE_FILE
    before = file.read_text(encoding="utf-8").strip() if file.is_file() else None
    made = False
    try:
        link.symlink_to(folder)
        made = True
        save_games_drive_letter(prefix, letter)
        if old:
            old_link.unlink()
    except OSError as error:
        # The new link first: the old letter counts again even when the saved one can't be written back.
        if made:
            try:
                link.unlink(missing_ok=True)
                save_games_drive_letter(prefix, before)
            except OSError as second:
                print(f"log games drive: the old letter could not be saved again: {second}", flush=True)
        print(f"problem: drive {letter.upper()}: could not be made: {error}", flush=True)
        return 1
    print(f"games drive {letter.upper()}: {folder}" + (f" (instead of {old.upper()}:)" if old else ""), flush=True)
    return 0


# Text edits of a game's files (a profile's installer "edits": Kitten Space Agency's shaders; the format is the native Mac port's,
# src/game/changes/**/*.edits: its README describes the format, KsaPort.Cli ShaderEdits.cs the rules this follows).
# Every file's original is kept in `originals` before its first change; restore_edits puts them back and removes the files
# that "file" steps added (listed beside `originals`).
EDIT_GROUPS = ("fixes", "features", "optimizations")
SHADOW_EDIT_MARKERS = ("!PORT_SKIP_UNLIT_SHADOWS", "(PORT_SKIP_UNLIT_SHADOWS &&")


def _edit_steps(folder: Path) -> list[dict]:
    steps = []
    for group in EDIT_GROUPS:
        directory = folder / group
        if not directory.is_dir():
            raise FileNotFoundError(f"{directory} is missing")
        files = [_parse_edits(file.read_text(encoding="utf-8"), f"{group}/{file.name}")
                 for file in sorted(directory.glob("*.edits"))]
        # A group's files by name, each after the files whose steps it needs (none fits: the check below says what misses)
        made = {step["id"] for step in steps}
        while files:
            ready = next((n for n, file in enumerate(files)
                          if all(need in made or any(need == own["id"] for own in file)
                                 for step in file for need in step["needs"])), 0)
            file = files.pop(ready)
            steps += file
            made.update(step["id"] for step in file)
    ids = set()
    for step in steps:
        if step["id"] in ids:
            raise ValueError(f"{step['source']}: {step['id']} is there twice")
        for need in step["needs"]:
            if need not in ids:
                raise ValueError(f"{step['source']}: {step['id']} needs {need}, which no earlier step is")
        ids.add(step["id"])
    return steps


def _parse_edits(text: str, source: str) -> list[dict]:
    lines = text.replace("\r\n", "\n").split("\n")
    steps, step, i = [], None, 0
    while i < len(lines):
        line = lines[i]
        if not line.startswith("@@"):
            if line.strip() and not (step is None and line.startswith("#")):
                raise ValueError(f"{source}, line {i + 1}: text outside a block")
            i += 1
            continue
        directive, _, rest = line[3:].partition(" ") if len(line) > 3 else ("", "", "")

        def block() -> str:
            nonlocal i
            start = i + 1
            while i + 1 < len(lines) and not lines[i + 1].startswith("@@"):
                i += 1
            part = lines[start:i + 1]
            while part and not part[-1].strip():
                part.pop()
            if not part:
                raise ValueError(f"{source}, line {i + 1}: {directive} without text")
            return "\n".join(part)

        if directive == "#":
            pass
        elif directive in ("edit", "check", "code", "file"):
            ident, _, path = rest.partition(" ")
            step = {"kind": directive, "id": ident, "path": path, "source": source, "what": "", "needs": [],
                    "find": None, "replace": None, "text": None, "earlier": [], "done_if": "", "done_if_line": "",
                    "contains": [], "counts": []}
            steps.append(step)
        elif step is None:
            raise ValueError(f"{source}, line {i + 1}: @@ {directive} outside a step")
        elif directive == "what":
            step["what"] = rest
        elif directive == "needs":
            step["needs"] = rest.split()
        elif directive == "done-if":
            step["done_if"] = rest
        elif directive == "done-if-line":
            step["done_if_line"] = rest
        elif directive in ("find", "replace", "text"):
            step[directive] = block()
        elif directive == "earlier":
            step["earlier"].append(block())
        elif directive == "contains":
            step["contains"].append((rest or step["path"], block()))
        elif directive == "counts":
            words = rest.split()
            path = step["path"]
            if words and "=" not in words[0]:
                path = words.pop(0)
            for word in words:
                name, _, numbers = word.partition("=")
                step["counts"].append((path, name, [int(n) for n in numbers.split(",")]))
        else:
            raise ValueError(f"{source}, line {i + 1}: unknown @@ {directive}")
        i += 1
    for step in steps:
        wanted = {"edit": ("find", "replace"), "file": ("text",)}.get(step["kind"], ())
        if any(step[part] is None for part in wanted):
            raise ValueError(f"{source}: {step['id']} needs {' and '.join(wanted)}")
    return steps


def _as_bytes(text: str) -> str:
    """An edit's text as the bytes the file holds, one char each (latin-1): every other byte is kept."""
    return text.encode("utf-8").decode("latin-1")


def _edit_file(path: Path, step: dict, keep) -> tuple[str, str]:
    if not path.is_file():
        return "WARN", "not found"
    text = path.read_bytes().decode("latin-1")
    nl = "\r\n" if "\r\n" in text else "\n"
    lines = lambda t: _as_bytes(t).replace("\n", nl)
    find, replace = lines(step["find"]), lines(step["replace"])
    if replace in text:
        return "OK", f"already {step['what']}"
    what = step["what"]
    earlier = [e for e in map(lines, step["earlier"]) if text.count(e) == 1]
    if earlier:
        find = max(earlier, key=len)
        what = f"updated: {what}"
    elif (step["done_if"] and _as_bytes(step["done_if"]) in text) or (
            step["done_if_line"] and re.search(rf"^[ \t]*{re.escape(_as_bytes(step['done_if_line']))}", text, re.M)):
        return "OK", f"already {step['what']}"
    if text.count(find) != 1:
        return "WARN", f"the code changed in this game version, skipped: {step['what']}"
    keep(path)
    at = text.index(find)
    path.write_bytes((text[:at] + replace + text[at + len(find):]).encode("latin-1"))
    return "FIXED", what


def _added_list(originals: Path) -> Path:
    return originals.with_name(".mgt-added-files.json")


def _added_files(originals: Path) -> dict[str, str]:
    """The files that "file" steps added to the game: path under the edits' target, SHA-256 of what was written."""
    try:
        added = json.loads(_added_list(originals).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}
    return added if isinstance(added, dict) else {}


def _add_file(target: Path, step: dict, originals: Path, keep) -> tuple[str, str]:
    """A whole file of the edits' own. A file of the game's with that name is kept like any other original."""
    path = target / step["path"]
    data = (step["text"] + "\n").encode("utf-8")
    if path.is_file() and path.read_bytes() == data:
        return "OK", f"already {step['what']}"
    added = _added_files(originals)
    if path.is_file() and step["path"] not in added:
        keep(path)
    # Listed before it is written: an interrupted run leaves nothing that Undo does not know
    added[step["path"]] = hashlib.sha256(data).hexdigest()
    _added_list(originals).write_text(json.dumps(added, indent=1), encoding="utf-8")
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)
    return "FIXED", step["what"]


def _check_holds(target: Path, step: dict) -> bool:
    texts: dict[str, str | None] = {}

    def text(rel: str) -> str | None:
        if rel not in texts:
            full = target / rel
            texts[rel] = full.read_bytes().decode("latin-1").replace("\r\n", "\n") if full.is_file() else None
        return texts[rel]

    for rel, expected in step["contains"]:
        if _as_bytes(expected) not in (text(rel) or "\0"):
            return False
    for rel, word, counts in step["counts"]:
        t = text(rel)
        if t is None:
            return False
        allowed = counts if any(marker in t for marker in SHADOW_EDIT_MARKERS) else counts[:1]
        if len(re.findall(rf"\b{re.escape(word)}\b", t, re.A)) not in allowed:
            return False
    return True


def apply_edits(edits: Path, target: Path, originals: Path) -> int:
    """Makes the edits on the files under `target`; prints one "edit <STATUS> <file>: <what>" line per edit and an
    "edits <fixed> <ok> <warn> <skipped>" line. A file's original goes to `originals` before its first change."""
    steps = _edit_steps(edits)
    if not target.is_dir():
        print(f"log edits: {target} not found", flush=True)
        return 1
    originals.mkdir(parents=True, exist_ok=True)

    def keep(path: Path) -> None:
        copy = originals / path.relative_to(target)
        if not copy.exists():
            copy.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(path, copy)

    status: dict[str, str] = {}
    tally = {"FIXED": 0, "OK": 0, "WARN": 0, "SKIP": 0}
    for n, step in enumerate(steps):
        name = Path(step["path"]).name
        if any(status.get(need) not in ("FIXED", "OK") for need in step["needs"]):
            status[step["id"]] = "SKIP"
            if step["kind"] != "check":
                tally["SKIP"] += 1
                print(f"edit SKIP {name}: {step['what']}, as an edit it needs was not made", flush=True)
        elif step["kind"] == "check":
            status[step["id"]] = "OK" if _check_holds(target, step) else "WARN"
            if status[step["id"]] == "WARN":
                print(f"edit WARN {name}: the code changed in this game version, skipped: {step['what']}", flush=True)
        elif step["kind"] == "code":
            # Made by the port's own program in code (Baked Milky Way): not by MGT Launcher
            status[step["id"]] = "SKIP"
            tally["SKIP"] += 1
            print(f"edit SKIP {name}: {step['what']} (made by the port's own program only)", flush=True)
        else:
            result, line = (_add_file(target, step, originals, keep) if step["kind"] == "file"
                            else _edit_file(target / step["path"], step, keep))
            status[step["id"]] = result
            tally[result] += 1
            print(f"edit {result} {name}: {line}", flush=True)
        print(f"step {n + 1} {len(steps)} Editing", flush=True)
    print(f"edits {tally['FIXED']} {tally['OK']} {tally['WARN']} {tally['SKIP']}", flush=True)
    print(f"log edits: {tally['FIXED']} made, {tally['OK']} there already, {tally['WARN']} no longer fit, "
          f"{tally['SKIP']} skipped; originals in {originals}", flush=True)
    return 0


def restore_edits(target: Path, originals: Path) -> int:
    """Puts the kept originals back under `target` and removes `originals`, and the files the edits added."""
    for relative, digest in _added_files(originals).items():
        path = target / relative
        # Only what the edits wrote: a file changed since then is not ours to remove
        if path.is_file() and hashlib.sha256(path.read_bytes()).hexdigest() == digest:
            path.unlink()
    _added_list(originals).unlink(missing_ok=True)
    if not originals.is_dir():
        print("log edits: nothing to restore", flush=True)
        return 0
    count = 0
    for copy in sorted(p for p in originals.rglob("*") if p.is_file()):
        destination = target / copy.relative_to(originals)
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(copy, destination)
        count += 1
    shutil.rmtree(originals)
    print(f"log edits: {count} original files put back", flush=True)
    return 0


def enable_dotnet(wine: Path, environment: dict, wine_root: Path) -> None:
    """Wine's .NET (the runtime's shared Wine Mono) for one installer whose own steps are .NET code. mscoree is off for
    everything else, so a setup made without it also lacks Mono's registry entries (InstallRoot): its small support
    package adds them, once per setup. 64-bit and 32-bit, as an installer may use either."""
    environment["WINEDLLOVERRIDES"] = environment["WINEDLLOVERRIDES"].replace("mscoree=", "=", 1)

    def registered() -> bool:
        return all(subprocess.run([str(wine), "reg", "query", r"HKLM\Software\Microsoft\.NETFramework", "/v",
                                   "InstallRoot", f"/reg:{bits}"], env=environment, stdout=subprocess.DEVNULL,
                                  stderr=subprocess.DEVNULL, check=False).returncode == 0 for bits in (64, 32))

    if registered():
        return
    support = sorted((wine_root / "share/wine/mono").glob("wine-mono-*/support/winemono-support.msi"))
    if not support:
        raise FileNotFoundError("The installer needs .NET, and this Wine has none (Wine Mono)")
    print("status Preparing .NET for the installer", flush=True)
    path = "Z:" + str(support[-1]).replace("/", "\\")
    code = subprocess.run([str(wine), "msiexec", "/i", path, "/qn"], env=environment, check=False).returncode
    print(f"log installer: Wine's .NET added to the setup (exit {code})", flush=True)
    if not registered():
        raise FileNotFoundError("Wine's .NET could not be added to the setup; the installer needs it")


# Run a Command: which Wine and setup run is the launcher's business, not a variable's.
COMMAND_VARIABLES_REFUSED = ("WINEPREFIX", "WINELOADER", "WINESERVER", "WINEARCH")
COMMAND_OUTPUT_LINES = 5000


def setup_folder(path: str, prefix: Path) -> Path:
    """The Mac folder a Windows path's file is in (C: in the setup, Z: the whole Mac); the setup's C: when there is none."""
    drive, rest = path[:1].lower(), path[2:].replace("\\", "/").lstrip("/")
    root = Path("/") if drive == "z" else prefix / "drive_c" if drive == "c" else prefix / "dosdevices" / f"{drive}:"
    folder = (root / rest).parent
    return folder if folder.is_dir() else prefix / "drive_c"


def run_command(command: str, prefix: Path, setup_type: str = "", arguments: str = "",
                variables: dict | None = None) -> int:
    """Run a Command: a file on the Mac (.exe, .msi, .bat, .cmd), a Windows path, or the name of a program Windows has
    (regedit, winecfg, cmd), once, in a Wine setup, with arguments and variables. What a program without a window prints
    is in the log as "log > <line>". Arguments and values can hold a key: the log has only how many, and the names."""
    command = command.strip().strip('"').strip()
    wine_root, icd, frameworks, kosmic = resolve_engine()
    ensure_support()

    def emit(line: str, keep: bool = False, problem: bool = False) -> None:
        print(line, flush=True)

    windows = re.match(r"^[A-Za-z]:[\\/]", command) is not None
    on_mac = command.startswith(("/", "~"))
    if on_mac:
        file = Path(command).expanduser().resolve()
        if not file.is_file():
            raise FileNotFoundError(f"No file at {file}")
        name, program, folder = file.name, windows_path(file), file.parent
    elif windows:
        name, program, folder = re.split(r"[\\/]", command)[-1], command, setup_folder(command, prefix)
    elif re.fullmatch(r"[\w .+-]+", command):
        name, program, folder = command, command, prefix / "drive_c"
    else:
        raise ValueError(f"Not a file and not a Windows program's name: {command}")
    words = split_command_arguments(arguments)
    own = dict(variables or {})
    refused = [key for key in own if key.upper() in COMMAND_VARIABLES_REFUSED]
    for key in refused:
        del own[key]
    if refused:
        emit("log command: not used, the launcher sets them: " + ", ".join(refused))
    own = expand_groups(own, wine_root, emit)
    environment = wine_environment(prefix, icd, frameworks, kosmic, wine_root)
    environment.setdefault("FEX_X87REDUCEDPRECISION", "0")   # as for an installer (run_installer)
    # Read by the first Wine program of the session, which prepares the setup.
    environment.update({key: value for key, value in own.items() if key in ("WINEMSYNC", "WINEWFUSYNC", "WINE_THREAD_QOS", "TZ")})
    wine, wineserver = wine_root / "bin/wine", wine_root / "bin/wineserver"

    def stop(_signum, _frame):
        subprocess.run([str(wineserver), "-k"], env=environment, check=False)
        os._exit(0)

    signal.signal(signal.SIGTERM, stop)
    print("status Preparing the Wine setup", flush=True)
    ensure_prefix(wine, environment, plain=setup_type == "plain", kind="32" if setup_type == "32" else "64")
    environment.update(own)
    kind = os.path.splitext(name)[1].lower()
    if kind in (".msi", ".bat", ".cmd"):
        # msiexec and cmd read the line as it was typed (NAME="two words"), and a program started from the Mac gets its
        # words quoted anew. So the line goes in a variable, which cmd puts in its place.
        environment["MGT_COMMAND_LINE"] = ("msiexec /i " if kind == ".msi" else "") + f'"{program}" {arguments.strip()}'.rstrip()
        line = [str(wine), "cmd", "/c", "%MGT_COMMAND_LINE%"]
    elif name.lower() in ("cmd", "cmd.exe") and not words:
        line = [str(wine), "start", "/wait", "cmd"]   # a window to type in
    else:
        line = [str(wine), program] + words
    emit(f"log command: {name} in {prefix}" + (f", {len(words)} argument{'s' if len(words) > 1 else ''}" if words else "")
         + (", variables " + " ".join(sorted(own)) if own else ""))
    print(f"status Running {name}", flush=True)
    process = subprocess.Popen(line, cwd=folder if folder.is_dir() else None, env=environment,
                               stdin=subprocess.DEVNULL, stdout=subprocess.PIPE)
    reader = threading.Thread(target=print_command_output, args=(process.stdout,), daemon=True)
    reader.start()
    code = process.wait()
    # It may hand over to another program and quit: wait until the setup's programs are gone.
    subprocess.run([str(wineserver), "-w"], env=environment, check=False)
    reader.join(timeout=5)
    emit(f"log command: {name} ended, exit {code}")
    if on_mac and kind != "":
        state = installed_runtimes(prefix)
        state.setdefault("installers", []).append({"name": name, "date": time.strftime("%Y-%m-%d %H:%M"), "exit": code})
        (prefix / ".mgt-runtimes.json").write_text(json.dumps(state, indent=1), encoding="utf-8")
    return code


def split_command_arguments(text: str) -> list[str]:
    """Words as Windows reads them: spaces part them, double quotes hold one together; a backslash is a backslash
    (C:\\Temp), and \\" is a quote."""
    words, word, quoted, started = [], "", False, False
    index = 0
    while index < len(text):
        char = text[index]
        if slashes := re.match(r'(\\+)"', text[index:]):
            # Before a quote two backslashes are one; an odd one makes the quote a letter.
            count = len(slashes.group(1))
            word, started, index = word + "\\" * (count // 2), True, index + count
            if count % 2:
                word, index = word + '"', index + 1
            continue
        if char == '"':
            quoted, started = not quoted, True
        elif char.isspace() and not quoted:
            if started:
                words.append(word)
            word, started = "", False
        else:
            word, started = word + char, True
        index += 1
    return words + ([word] if started else [])


def print_command_output(stream) -> None:
    """A text program's lines into the log: UTF-8, or Windows' western code page; the first COMMAND_OUTPUT_LINES."""
    count = 0
    for raw in stream:
        count += 1
        if count > COMMAND_OUTPUT_LINES:
            if count == COMMAND_OUTPUT_LINES + 1:
                print(f"log > … more than {COMMAND_OUTPUT_LINES} lines; the rest is left out", flush=True)
            continue
        raw = raw.rstrip(b"\r\n")
        try:
            line = raw.decode("utf-8")
        except UnicodeDecodeError:
            line = raw.decode("cp1252", errors="replace")
        print(f"log > {line}", flush=True)


def run_installer(installer: Path, prefix: Path, setup_type: str = "", arguments: list[str] | None = None,
                  log: Path | None = None, expected_files: int = 0, registry_name: str = "",
                  dotnet: bool = False, log_kind: str = "") -> int:
    """Runs an .exe, .msi or .bat in a game's Wine prefix, without graphics overrides, from the file's own folder,
    and records it in the prefix's .mgt-runtimes.json.
    A profile's silent install (the install window of a game that comes as an installer file) adds: `arguments` for
    the installer; `log`, the installer's own log as a Mac path, read while it runs for "step <done> <of> Installing"
    lines (one per file the installer names, against `expected_files`); `registry_name`, the program's name in
    Windows' list of installed programs, whose version is printed as "version <text>" at the end."""
    installer = installer.expanduser().resolve()
    if not installer.is_file():
        raise FileNotFoundError(f"No installer at {installer}")
    wine_root, icd, frameworks, kosmic = resolve_engine()
    ensure_support()
    environment = wine_environment(prefix, icd, frameworks, kosmic, wine_root)
    # Delphi programs, Inno Setup's installers among them, copy text eight bytes at a time through the x87 unit. Our FEX's
    # reduced x87 precision (its default for 32-bit programs, FEX patch 0014) rounds every fourth letter then: such an
    # installer looked for "lerndl320dll" and stopped with "Path not fpund.". An installer needs no fast x87.
    environment.setdefault("FEX_X87REDUCEDPRECISION", "0")
    wine = wine_root / "bin/wine"
    wineserver = wine_root / "bin/wineserver"

    def stop(_signum, _frame):
        subprocess.run([str(wineserver), "-k"], env=environment, check=False)
        sys.exit(0)

    signal.signal(signal.SIGTERM, stop)
    print("status Preparing the Wine setup", flush=True)
    ensure_prefix(wine, environment, plain=setup_type == "plain", kind="32" if setup_type == "32" else "64")
    burn = log_kind == "burn"
    # "phase <n> <of> <text>": a Burn installer's steps, after our own step for .NET.
    first, shown = (1 if dotnet else 0), 0
    if dotnet:
        if burn:
            print(f"phase 1 {len(BURN_STEPS) + 1} Preparing .NET", flush=True)
        enable_dotnet(wine, environment, wine_root)
    kind = installer.suffix.lower()
    if kind == ".msi":
        command = [str(wine), "msiexec", "/i", str(installer)]
    elif kind == ".bat":
        command = [str(wine), "cmd", "/c", str(installer)]
    else:
        command = [str(wine), str(installer)]
    command += list(arguments or [])
    print(f"log installer: {installer} in {prefix}" + (f" with {' '.join(arguments)}" if arguments else ""), flush=True)
    print(f"status Running {installer.name}", flush=True)
    if log is None:
        completed = subprocess.run(command, cwd=installer.parent, env=environment)
        code = completed.returncode
    else:
        # A silent install shows no window of its own: its log says how far it is.
        log.unlink(missing_ok=True)
        process = subprocess.Popen(command, cwd=installer.parent, env=environment)
        last = -1
        while process.poll() is None:
            time.sleep(1)
            if burn:
                number = burn_step(installer_log_text(log))
                if number > shown:
                    shown = number
                    print(f"phase {first + number} {first + len(BURN_STEPS)} {BURN_STEPS[number - 1][0]}", flush=True)
                continue
            done = installer_log_text(log).count("Dest filename:")
            if done != last:
                last = done
                total = max(expected_files, done + 1)
                print(f"step {min(done, total - 1)} {total} Installing", flush=True)
        code = process.returncode
    # An installer may hand over to another process and quit: wait until the prefix's programs are gone.
    subprocess.run([str(wineserver), "-w"], env=environment, check=False)
    print(f"log installer: {installer.name} exited {code}", flush=True)
    if log is not None:
        text = installer_log_text(log)
        print(f"log installer: {text.count('Dest filename:')} files named in its log", flush=True)
        if code != 0:
            for line in text.splitlines()[-12:]:
                print(f"log installer log: {line}", flush=True)
    if registry_name:
        print(f"version {uninstall_version(prefix, registry_name)}", flush=True)
    state = installed_runtimes(prefix)
    state.setdefault("installers", []).append(
        {"name": installer.name, "date": time.strftime("%Y-%m-%d %H:%M"), "exit": code})
    (prefix / ".mgt-runtimes.json").write_text(json.dumps(state, indent=1), encoding="utf-8")
    return code


def parsed_env(entries: list[str]) -> dict[str, str]:
    values: dict[str, str] = {}
    for entry in entries:
        key, separator, value = entry.partition("=")
        key = key.strip()
        if separator and key:
            values[key] = value
    return values


def _u16(data: bytes, offset: int) -> int:
    return int.from_bytes(data[offset:offset + 2], "little")


def _u32(data: bytes, offset: int) -> int:
    return int.from_bytes(data[offset:offset + 4], "little")


def best_pe_icon(data: bytes) -> bytes:
    """Return the largest RT_ICON image, PNG bytes or a BMP-wrapped DIB."""
    if len(data) < 0x40 or data[:2] != b"MZ":
        return b""
    pe = _u32(data, 0x3C)
    if pe <= 0 or pe + 24 > len(data) or data[pe:pe + 4] != b"PE\0\0":
        return b""
    coff = pe + 4
    section_count = _u16(data, coff + 2)
    optional_size = _u16(data, coff + 16)
    optional = coff + 20
    magic = _u16(data, optional)
    if magic == 0x20B:
        directory = optional + 112
    elif magic == 0x10B:
        directory = optional + 96
    else:
        return b""
    if directory + 24 > len(data):
        return b""
    resource_rva = _u32(data, directory + 16)
    if resource_rva == 0:
        return b""
    sections: list[tuple[int, int, int]] = []
    table = optional + optional_size
    for index in range(section_count):
        start = table + index * 40
        if start + 24 > len(data):
            break
        virtual_size = _u32(data, start + 8)
        virtual_address = _u32(data, start + 12)
        raw_size = _u32(data, start + 16)
        raw_pointer = _u32(data, start + 20)
        sections.append((virtual_address, max(virtual_size, raw_size), raw_pointer))

    def file_offset(rva: int) -> int | None:
        for virtual, size, raw in sections:
            if size and virtual <= rva < virtual + size:
                return raw + (rva - virtual)
        return None

    def directory_entries(rva: int) -> list[tuple[int, int]]:
        offset = file_offset(rva)
        if offset is None or offset + 16 > len(data):
            return []
        count = _u16(data, offset + 12) + _u16(data, offset + 14)
        entries: list[tuple[int, int]] = []
        cursor = offset + 16
        for _ in range(count):
            if cursor + 8 > len(data):
                break
            entries.append((_u32(data, cursor), _u32(data, cursor + 4)))
            cursor += 8
        return entries

    icons: list[bytes] = []
    for type_id, type_offset in directory_entries(resource_rva):
        if type_id & 0x80000000 or type_id != 3 or type_offset & 0x80000000 == 0:
            continue
        for name_id, name_offset in directory_entries(resource_rva + (type_offset & 0x7FFFFFFF)):
            if name_id & 0x80000000 or name_offset & 0x80000000 == 0:
                continue
            for _, language_offset in directory_entries(resource_rva + (name_offset & 0x7FFFFFFF)):
                if language_offset & 0x80000000:
                    continue
                entry = file_offset(resource_rva + language_offset)
                if entry is None or entry + 16 > len(data):
                    continue
                data_rva = _u32(data, entry)
                data_size = _u32(data, entry + 4)
                blob_at = file_offset(data_rva)
                if blob_at is None or data_size <= 0 or blob_at + data_size > len(data):
                    continue
                icons.append(data[blob_at:blob_at + data_size])
                break
    best = b""
    best_score = -1
    for blob in icons:
        if blob.startswith(b"\x89PNG\r\n\x1a\n") and len(blob) >= 24:
            width = int.from_bytes(blob[16:20], "big")
            height = int.from_bytes(blob[20:24], "big")
            score = width * height + 1_000_000
            candidate = blob
        elif len(blob) >= 16:
            width = abs(int.from_bytes(blob[4:8], "little", signed=True))
            height = abs(int.from_bytes(blob[8:12], "little", signed=True))
            score = width * max(height // 2, 1) + _u16(blob, 14)
            candidate = dib_to_bmp(blob)
        else:
            continue
        if candidate and score > best_score:
            best, best_score = candidate, score
    return best


def dib_to_bmp(blob: bytes) -> bytes:
    if len(blob) < 40:
        return b""
    header_size = _u32(blob, 0)
    if header_size < 40 or header_size > len(blob):
        return b""
    height = int.from_bytes(blob[8:12], "little", signed=True)
    bitcount = _u16(blob, 14)
    fixed = bytearray(blob)
    if height > 0 and height % 2 == 0:
        fixed[8:12] = (height // 2).to_bytes(4, "little", signed=True)
    colors = 0
    if bitcount <= 8:
        colors = _u32(blob, 32) or (1 << bitcount)
    offset = 14 + header_size + colors * 4
    header = struct.pack("<2sIHHI", b"BM", 14 + len(fixed), 0, 0, offset)
    return header + bytes(fixed)


def extract_icon(exe: Path, destination: Path) -> str:
    try:
        blob = best_pe_icon(exe.read_bytes())
    except OSError:
        return ""
    if not blob:
        return ""
    destination.parent.mkdir(parents=True, exist_ok=True)
    destination.write_bytes(blob)
    return str(destination)


def run_launch(parser, args, **more) -> int:
    """A launch as the command line describes it (`more`: launch()'s environment_out or before_start)."""
    if args.modules_root:
        args.graphics = use_modules_root(args.modules_root, args.graphics)
    vulkan = dict(
        vulkan_name=args.vulkan_name, vulkan_kind=args.vulkan_kind,
        vulkan_version=args.vulkan_version, vulkan_archs=args.vulkan_archs,
        vulkan_lib=args.vulkan_lib, vulkan_icd=args.vulkan_icd,
        extra_args=args.exe_args, extra_env=parsed_env(args.env),
        workdir=args.workdir, launch_title=args.launch_title,
        loader_debug=args.loader_debug, log_path=args.log_file, prefix=args.prefix,
        driver_log=args.driver_log == "on", graphics=args.graphics, detailed_log=args.detailed_log,
        gog_dependencies=args.gog_dependencies, dll_overrides=args.dll_overrides, hi_res=args.hi_res, capture_displays=args.capture_displays,
        nvidia_dlss=args.nvidia_dlss, hide_wine=args.hide_wine, keep_wine_visible=args.keep_wine_visible, translator=args.translator, windows_version=args.windows_version, trace=args.trace, log_run=args.log_run,
        setup_as_is=args.setup_as_is, app_windows_version=args.app_windows_version,
        # A file name only: it becomes part of a registry key.
        app_windows_version_program=args.app_windows_version_program
        if re.fullmatch(r"[^\\/\[\]\"\r\n]+\.exe", args.app_windows_version_program, re.IGNORECASE) else "",
        machine_name=re.sub(r"[^A-Z0-9-]", "", args.machine_name.upper())[:15],
        join=args.join_session and "environment_out" not in more,
        cache_base=args.cache_base, cache_folder=args.cache_folder, cache_program=args.cache_program,
        virtual_monitor=args.virtual_monitor if re.fullmatch(r"[1-9]\d{2,3}x[1-9]\d{2,3}", args.virtual_monitor) else "",
    )
    if args.detailed_log:
        args.log_level = "verbose"
    if args.exe is not None:
        return launch(None, display=args.display, metal_hud=args.metal_hud, msync=args.msync,
                      debug=args.debug, log_level=args.log_level, executable=args.exe,
                      profile=args.profile, **vulkan, **more)
    if args.game is None:
        parser.error("--game is required")
    return launch(args.game, display=args.display, metal_hud=args.metal_hud, msync=args.msync,
                  debug=args.debug, log_level=args.log_level, game_exe=args.game_exe, **vulkan, **more)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--game", type=Path, default=None,
                        help="Folder that contains DOOMx64vk.exe")
    parser.add_argument("--update-prefix", type=Path, default=None,
                        help="Update this Wine setup (wineboot -u and the launcher's steps); --older for the 32-bit one")
    parser.add_argument("--older", action="store_true", help="With --update-prefix or --check: the 32-bit games setup")
    parser.add_argument("--run-command", default=None,
                        help="Run a file (.exe, .msi, .bat, .cmd), a Windows path or a Windows program's name once in --prefix")
    parser.add_argument("--command-args", default="", help="With --run-command: its arguments as one text")
    parser.add_argument("--run-installer", type=Path, default=None,
                        help="Run this .exe, .msi or .bat in --prefix, without graphics overrides")
    parser.add_argument("--installer-arg", action="append", default=[],
                        help="With --run-installer: one argument for the installer (--installer-arg=/VERYSILENT); repeat")
    parser.add_argument("--installer-log", type=Path, default=None,
                        help="With --run-installer: the installer's own log (Mac path); read for progress lines")
    parser.add_argument("--installer-files", type=int, default=0,
                        help="With --installer-log: how many files the installer is expected to name")
    parser.add_argument("--installer-registry-name", default="",
                        help="With --run-installer: print the installed version of this program at the end")
    parser.add_argument("--installer-log-kind", default="", choices=("", "burn"),
                        help="With --installer-log: the kind of log; \"burn\" (WiX) prints its steps as \"phase\" lines")
    parser.add_argument("--installer-dotnet", action="store_true",
                        help="With --run-installer: turn on Wine's .NET for this installer (its own steps are .NET code)")
    parser.add_argument("--apply-edits", type=Path, default=None,
                        help="A folder of .edits files (fixes/, features/, optimizations/): make them under --edit-target")
    parser.add_argument("--restore-edits", action="store_true",
                        help="Put the originals in --edit-originals back under --edit-target")
    parser.add_argument("--edit-target", type=Path, default=None, help="With --apply-edits or --restore-edits")
    parser.add_argument("--edit-originals", type=Path, default=None, help="With --apply-edits or --restore-edits")
    parser.add_argument("--game-exe", default=None,
                        help="With --game: start this program of the game's folder instead of DOOMx64vk.exe")
    parser.add_argument("--exe", type=Path, default=None,
                        help="Start this Windows executable with the same Wine and Vulkan setup")
    parser.add_argument("--display", default=None, choices=tuple(DISPLAY_MODES),
                        help="Test Run only: start in a window, borderless, or exclusive full screen")
    parser.add_argument("--modules-root", type=Path, default=None,
                        help="Debug builds: a folder in Application Support/MGT Launcher/Drivers whose modules replace "
                             "this graphics path's (Mullion, MTLd3D, DXVK, D3DMetal, WineMetalGL) for this launch")
    parser.add_argument("--graphics", default="vulkan", choices=("vulkan", "mgt-dxmt", "mullion", "mullion-next", "d3dmetal", "dxmt", "wined3d", "dxvk",
                                                                 "mtld3d", "mtld3d-next"),
                        help="Graphics backend for this launch")
    parser.add_argument("--translator", default="fex", choices=("fex", "crossarchitecture"),
                        help="What runs the game's 64-bit x86 code: FEX, or Apple's CrossArchitecture (macOS 26.4)")
    parser.add_argument("--logs-folder", type=Path, default=None,
                        help="The Logs folder the app uses (central logging); without it, the support folder's")
    parser.add_argument("--cache-base", type=Path, default=None,
                        help="The shared shader cache folder or the game's folder, which must be there")
    parser.add_argument("--cache-folder", type=Path, default=None,
                        help="Inside --cache-base: where this launch keeps its shader caches")
    parser.add_argument("--cache-program", default="", help="The name of the game's .exe, for Mullion's Metal cache")
    parser.add_argument("--setup-type", default="", choices=("", "64", "32", "plain"),
                        help="A custom Wine setup's type, with --check --prefix or --update-prefix")
    parser.add_argument("--windows-version", default="", choices=("",) + tuple(WINDOWS_VERSIONS),
                        help="The Windows version a custom Wine setup reports (launch, --check)")
    parser.add_argument("--launcher-games", type=Path, default=None, metavar="SPEC.json",
                        help="With --prefix: print the games a store launcher has installed (the profile's launcherGames block)")
    parser.add_argument("--launcher-plan", type=Path, default=None, metavar="PLAN.json",
                        help="A store launcher's session: write the setup's per-program settings file before the start")
    parser.add_argument("--write-program-settings", action="store_true",
                        help="With --launcher-plan and --prefix: only write the per-program settings file")
    parser.add_argument("--join-session", action="store_true",
                        help="Start the program inside the setup's Wine session that is already running (an open store launcher)")
    parser.add_argument("--session-windows", default="", metavar="ACTION",
                        help="With --prefix, --window-program and --main-title/--main-class: minimize-main or state of a store launcher's main window in its open session; list: its programs' windows")
    parser.add_argument("--window-program", action="append", default=[], metavar="PATH-PART",
                        help="A part of the program path of the windows --session-windows acts on (repeatable)")
    parser.add_argument("--main-title", default="", help="The launcher's main window: its exact title")
    parser.add_argument("--main-class", default="", help="The launcher's main window: its window class")
    parser.add_argument("--main-wait", type=int, default=0, metavar="SECONDS",
                        help="minimize-main: how long to wait for the main window (at most 900)")
    parser.add_argument("--games-drive", default="", metavar="LETTER",
                        help="With --prefix: make --games-folder a drive of the setup (without --games-folder: remove it)")
    parser.add_argument("--games-folder", type=Path, default=None)
    parser.add_argument("--games-drive-new", action="store_true",
                        help="With --games-drive: the setup's first games drive; its letter must be free and is kept")
    parser.add_argument("--games-drive-instead-of", default="", metavar="LETTER",
                        help="With --games-drive: the letter this one replaces; the new one must be free and is kept")
    parser.add_argument("--machine-name", default="", help="This game's Windows computer name (1-15 letters, digits, hyphens)")
    parser.add_argument("--app-windows-version", default=None, choices=("",) + tuple(WINDOWS_VERSIONS),
                        help="A Windows PC's Windows version for this game's program only; empty: the setup's")
    parser.add_argument("--app-windows-version-program", default="",
                        help="Another program's file name --app-windows-version is also for (a launcher game's main program)")
    parser.add_argument("--gog-dependencies", default="basic", choices=("basic", "full", "none"),
                        help="Which of a GOG game's listed dependencies to install")
    parser.add_argument("--detailed-log", action="store_true", help="Test Run only: most detail in the log")
    parser.add_argument("--setup-as-is", action="store_true",
                        help="Debug builds: run in a Wine's own setup (the Old Wine setup) and change nothing in it")
    parser.add_argument("--trace", default="", help="Run with Trace: a preset id (engine/trace-presets.json); its own folder in Logs/Traces")
    parser.add_argument("--log-run", default="", help="Run with Log: a preset id (engine/log-presets.json); its own folder in Logs/Runs")
    parser.add_argument("--trace-presets", action="store_true", help="Print the trace presets as JSON")
    parser.add_argument("--metal-hud", action="store_true", help="Show the Metal performance HUD")
    parser.add_argument("--msync", action="store_true", help="Use Wine msync for thread waiting")
    parser.add_argument("--log-level", default="normal", choices=("errors", "normal", "verbose"),
                        help="errors shows problems, normal adds launcher steps, verbose adds the game console")
    parser.add_argument("--debug", action="store_true",
                        help="Write a timestamped Wine trace to the launch log")
    parser.add_argument("--check", action="store_true", help="Create the Wine prefix and print the engine")
    parser.add_argument("--clone-from", type=Path, default=None,
                        help="With --check: copy this just-created setup instead of creating Windows again")
    parser.add_argument("--runtimes", default=None,
                        help="Install these shipped runtimes (comma list of ids) into --prefix, in one session")
    parser.add_argument("--repair", action="store_true", help="With --runtimes: reinstall them")
    parser.add_argument("--winetricks-download", action="store_true", help="Download or update Winetricks")
    parser.add_argument("--winetricks-verbs", action="store_true", help="Print the Winetricks verbs offered")
    parser.add_argument("--winetricks", default=None, help="Run these Winetricks verbs (comma list) in --prefix")
    parser.add_argument("--force", action="store_true", help="With --winetricks: install again")
    parser.add_argument("--quiet", action="store_true", help="With --winetricks: silent installs (-q)")
    parser.add_argument("--wine-tool", default=None, help="winecfg, regedit or cmd in --prefix")
    parser.add_argument("--backup-setup", default=None, metavar="NAME", help="Back up --prefix (APFS clone)")
    parser.add_argument("--prefix", type=Path, default=None, help="Wine prefix for this game")
    parser.add_argument("--download-wine", action="store_true", help="Download Wine if it is missing")
    parser.add_argument("--gog-user", action="store_true", help="Print the signed-in GOG user name")
    parser.add_argument("--gog-library", action="store_true", help="Print the owned GOG games as JSON")
    parser.add_argument("--setup-wine", action="store_true",
                        help="Download Wine if needed and create the prefix")
    parser.add_argument("--update-wine", action="store_true",
                        help="Download the latest Wine again and keep the prefix")
    parser.add_argument("--kill-wine", action="store_true",
                        help="Stop the Wine processes for this launcher")
    parser.add_argument("--gog-auth", default=None, help="Exchange a GOG sign-in code")
    parser.add_argument("--gog-download", type=Path, default=None,
                        help="Install the owned GOG copy of --gog-id into this folder")
    parser.add_argument("--with-dlc", action="store_true", help="Also download the DLC with --gog-download")
    parser.add_argument("--gog-update", type=Path, default=None,
                        help="Update the GOG game in this folder (its top folder) in place")
    parser.add_argument("--gog-check-update", type=Path, default=None,
                        help="Compare the GOG game in this folder with the newest build (prints gog-update JSON)")
    parser.add_argument("--gog-repair", type=Path, default=None,
                        help="Verify and repair the GOG game installed in this folder")
    parser.add_argument("--gog-id", default=GOG_APP_ID, help="GOG product id for --gog-download")
    parser.add_argument("--gog-title", default="DOOM (2016)", help="Game name to print while downloading")
    parser.add_argument("--wine-latest", action="store_true",
                        help="Print the latest Wine version and the installed one")
    parser.add_argument("--profile", default="generic", choices=("generic",) + tuple(PROFILES),
                        help="Built-in game profile for --exe (display mode cvars)")
    parser.add_argument("--loader-debug", action="store_true",
                        help="Print Vulkan loader errors (used for custom drivers)")
    parser.add_argument("--log-file", type=Path, default=None, help="Trace file for --debug")
    parser.add_argument("--gog-save-sync", type=Path, default=None,
                        help="Sync this DOOM save folder with GOG cloud saves")
    parser.add_argument("--gog-save-force", choices=("upload", "download"), default=None,
                        help="Replace one side when the saves are in conflict")
    parser.add_argument("--vulkan-name", default="", help="Name of the Vulkan driver to print in the log")
    parser.add_argument("--vulkan-kind", default="", help="KosmicKrisp, MoltenVK, or Unrecognized")
    parser.add_argument("--vulkan-version", default="", help="Detected driver version")
    parser.add_argument("--vulkan-archs", default="", help="Architectures in the driver")
    parser.add_argument("--vulkan-lib", type=Path, default=None, help="Vulkan driver dylib")
    parser.add_argument("--vulkan-icd", type=Path, default=None, help="Vulkan ICD json for --vulkan-lib")
    parser.add_argument("--driver-log", default="on", choices=("on", "off"),
                        help="The Vulkan driver's own log output (on for Test Run, off for Play)")
    parser.add_argument("--exe-args", default="", help="Extra arguments for the executable, split like a shell")
    parser.add_argument("--env", action="append", default=[], help="Extra environment entry KEY=VALUE")
    parser.add_argument("--hi-res", action="store_true",
                        help="Hi Res Display: Wine's Retina mode for this launch (full display resolution)")
    parser.add_argument("--hide-wine", action="store_true",
                        help="Wine's own functions are hidden from this game, unless anti-cheat is beside it (MGT_HIDE_WINE_EXPORTS=0 or 1 wins)")
    parser.add_argument("--keep-wine-visible", action="store_true",
                        help="Neither --hide-wine nor DLSS hides Wine from this game (anti-cheat is known)")
    parser.add_argument("--nvidia-dlss", action="store_true",
                        help="DLSS on MGT DXMT, Mullion, DXMT (Direct3D 11 only), D3DMetal or a Vulkan driver with its own NGX core: the game sees an NVIDIA GPU and DLSS runs on MetalFX (per game)")
    parser.add_argument("--capture-displays", action="store_true",
                        help="Full screen takes over the display: Wine's CaptureDisplaysForFullscreen for this launch")
    parser.add_argument("--virtual-monitor", default="",
                        help="Test Run: the program sees one screen of this size (1280x720) and opens as a window")
    parser.add_argument("--dll-overrides", default="", help="Extra Wine DLL overrides, added last: dinput8=n,b;xinput1_3=n")
    parser.add_argument("--workdir", type=Path, default=None, help="Working folder for --exe")
    parser.add_argument("--launch-title", default="", help="Shortcut name to print in the log")
    parser.add_argument("--extract-icon", nargs=2, metavar=("EXE", "DEST"),
                        help="Write the executable's icon to DEST and print the path")
    args = parser.parse_args()
    use_logs_folder(args.logs_folder or (Path(os.environ["MGT_LOGS"]) if os.environ.get("MGT_LOGS") else None))
    if args.extract_icon:
        exe_path, dest_path = args.extract_icon
        written = extract_icon(Path(exe_path), Path(dest_path))
        print(written or "")
        return 0 if written else 1
    try:
        if args.kill_wine:
            kill_wine()
            return 0
        if args.gog_auth:
            gog_auth(args.gog_auth)
            return 0
        if args.update_prefix is not None:
            return update_prefix(args.update_prefix, args.older, args.setup_type)
        if args.winetricks_download:
            return download_winetricks()
        if args.winetricks_verbs:
            return winetricks_verbs()
        if args.winetricks is not None:
            if args.prefix is None:
                parser.error("--winetricks needs --prefix")
            return run_winetricks(args.prefix, [part for part in args.winetricks.split(",") if part], args.force,
                                  args.quiet)
        if args.wine_tool is not None:
            if args.prefix is None:
                parser.error("--wine-tool needs --prefix")
            return run_wine_tool(args.prefix, args.wine_tool)
        if args.backup_setup is not None:
            if args.prefix is None:
                parser.error("--backup-setup needs --prefix")
            return backup_setup(args.prefix, args.backup_setup)
        if args.runtimes is not None:
            if args.prefix is None:
                parser.error("--runtimes needs --prefix")
            return install_runtimes_command(args.prefix, [part for part in args.runtimes.split(",") if part], args.repair)
        if args.apply_edits is not None or args.restore_edits:
            if args.edit_target is None or args.edit_originals is None:
                parser.error("--apply-edits and --restore-edits need --edit-target and --edit-originals")
            if args.restore_edits:
                return restore_edits(args.edit_target, args.edit_originals)
            return apply_edits(args.apply_edits, args.edit_target, args.edit_originals)
        if args.run_command is not None:
            if args.prefix is None:
                parser.error("--run-command needs --prefix")
            return run_command(args.run_command, args.prefix, args.setup_type, args.command_args, parsed_env(args.env))
        if args.run_installer is not None:
            if args.prefix is None:
                parser.error("--run-installer needs --prefix")
            return run_installer(args.run_installer, args.prefix, args.setup_type, arguments=args.installer_arg,
                                 log=args.installer_log, expected_files=args.installer_files,
                                 registry_name=args.installer_registry_name, dotnet=args.installer_dotnet,
                                 log_kind=args.installer_log_kind)
        if args.gog_download is not None:
            return gog_download(args.gog_download, args.gog_id, args.gog_title, with_dlc=args.with_dlc)
        if args.gog_update is not None:
            return gog_download(args.gog_update, args.gog_id, args.gog_title, mode="update")
        if args.gog_check_update is not None:
            return gog_check_update(args.gog_check_update, args.gog_id)
        if args.gog_repair is not None:
            return gog_download(args.gog_repair, args.gog_id, args.gog_title, mode="repair")
        if args.wine_latest:
            return print_latest_wine()
        if args.gog_save_sync is not None:
            return gog_save_sync(args.gog_save_sync, args.gog_save_force)
        if args.download_wine:
            root = installed_wine() or download_wine()
            print(f"ready {wine_version_text()}", flush=True)
            return 0 if root else 1
        if args.trace_presets:
            default_id, presets = trace_presets()
            print(json.dumps({"default": default_id, "presets": presets}), flush=True)
            return 0
        if args.gog_user:
            return gog_user()
        if args.gog_library:
            return gog_library()
        if args.setup_wine or args.update_wine:
            setup_wine(force=args.update_wine)
            return 0
        if args.check:
            return check_engine(older=args.older, prefix=args.prefix, setup_type=args.setup_type,
                                windows_version=args.windows_version, clone_from=args.clone_from,
                                games_drive=args.games_drive, games_folder=args.games_folder)
        if args.launcher_games is not None:
            # The games a store launcher has installed, from its records in the setup's registry file (no Wine).
            if args.prefix is None:
                parser.error("--launcher-games needs --prefix")
            spec = json.loads(args.launcher_games.read_text(encoding="utf-8"))
            # Readable before and after the records were read (Wine replaces the file whole, by renaming).
            # A launcher's own list of games that can't be read says nothing either: no tile goes because of it.
            readable = lambda: registry_readable(args.prefix) and located_products(args.prefix, spec) is not None
            read_before = readable()
            own_folders, games = launcher_records(args.prefix, spec)
            print(json.dumps({"launcherFolders": [str(folder) for folder in own_folders], "games": games,
                              "registryRead": read_before and readable()}), flush=True)
            return 0
        if args.session_windows:
            if args.prefix is None:
                parser.error("--session-windows needs --prefix")
            return session_windows(args.prefix, args.session_windows, args.window_program, args.main_title,
                                   args.main_class, args.main_wait)
        if args.games_drive:
            if args.prefix is None:
                parser.error("--games-drive needs --prefix")
            return set_games_drive(args.prefix, args.games_drive, args.games_folder, args.games_drive_new,
                                   args.games_drive_instead_of)
        more = {}
        if args.launcher_plan is not None:
            # A store launcher's session: the plan holds, as launch.py
            # arguments, how the launcher itself starts and how each of its games would start on its own. The setup's
            # settings file is written from the environments those starts would get, at every start of the session
            # and, with --write-program-settings, when a game's settings were saved.
            plan = json.loads(args.launcher_plan.read_text(encoding="utf-8"))

            dlss_folders: list[Path] = []
            placeholder_wanted: list[bool] = []   # a game of the launcher has DLSS on D3DMetal

            def planned(words: list, launcher: bool = False) -> dict | None:
                try:
                    wanted: dict = {}
                    with own_modules_root():
                        run_launch(parser, parser.parse_args([str(word) for word in words]), environment_out=wanted,
                                   launcher_session=launcher)
                    if wanted.get("MULLION_ENABLE_NVEXT") == "1" or wanted.get("DXMT_ENABLE_NVEXT") == "1":
                        # A game of the launcher with DLSS on: its Mullion's or DXMT's NGX folder (dlss_environment put it last)
                        paths = (wanted.get("WINEDLLPATH_PREPEND") or wanted.get("WINEDLLPATH") or "").split(":")
                        dlss_folders.extend(Path(path) for path in paths if path.endswith("/nvext"))
                    elif wanted.get("D3DM_ENABLE_METALFX") == "1":
                        placeholder_wanted.append(True)
                    return wanted
                except (FileNotFoundError, ValueError, OSError, SystemExit) as error:
                    print(f"log launch: per-program settings: a planned start could not be read ({error})", flush=True)
                    return None

            def write_settings(_environment: dict, note, wine: Path | None = None) -> None:
                base = planned(plan.get("launcher", []), launcher=True)
                if base is None or args.prefix is None:
                    note("per-program settings: not written (the launcher's own start could not be planned)")
                    return
                games = plan.get("games", {})
                default = planned(plan["default"]) if plan.get("default") else None
                spec = plan.get("launcherGames", {})

                def game_settings(game: dict) -> dict | None:
                    if game["id"] not in games:
                        note(f"per-program settings: {game['id']}: {runs_on(plan.get('default') or [], default)}")
                        return default
                    words = [str(word) for word in games[game["id"]]]
                    wanted = planned(words)
                    note(f"per-program settings: {game['id']}: {runs_on(words, wanted)}")
                    if wanted is not None and wanted.get("MGT_WINE_LOG_FILE") == "1":
                        # The game's own Wine log, also when the launcher starts it: the store Wines' settings patch
                        # puts Logs/Wine/<program>-<date>-<time>-<pid>.log on the new program's stderr. The server's
                        # lines (+server) still go where the launcher's session writes.
                        # A Run with Log names its own folder.
                        wanted.setdefault("MGT_PROGRAM_LOG_DIR", str(logs_folder("Wine")))
                    if wanted is not None and spec.get("argumentsThroughWine"):
                        # The tile's arguments reach the game also when the launcher starts it (its section).
                        try:
                            wanted.update(program_arguments(parser.parse_args(words).exe_args, game))
                        except SystemExit:
                            pass
                    return wanted

                write_program_settings(args.prefix, spec, base, game_settings, note, default)
                write_watch_file(args.prefix, spec, note)
                if plan.get("trace") and not args.write_program_settings:
                    # Only for the session's start: every program of the session inherits them (the settings file
                    # names no trace variable, so no section takes them away).
                    _environment.update(store_trace_environment(args.prefix, spec, note))
                # DLSS needs its signed core as a real file in the setup's System32 (install_ngx_core); a launcher's
                # own start takes it out (DLSS off), so it is put back when one of its games has DLSS on.
                if dlss_folders and (dlss_folders[0] / "aarch64-windows/nvngx.dll").is_file():
                    if install_ngx_core(args.prefix, dlss_folders[0]):
                        note("DLSS core put into the launcher's setup (a game of it has DLSS on)")
                elif placeholder_wanted and (files := placeholder_core_folder()) is not None:
                    # Only games on D3DMetal have it on: its placeholder. With one on Mullion too, Mullion's signed core
                    # above does for both (Wine loads each game's own from its DLL path).
                    install_placeholder_core(wine, _environment, args.prefix, files, note)

            if args.write_program_settings:
                write_settings({}, lambda text: print(f"log launch: {text}", flush=True))
                return 0
            more["before_start"] = write_settings
            more["launcher_session"] = True
        return run_launch(parser, args, **more)
    except (FileNotFoundError, ValueError, OSError, subprocess.CalledProcessError) as error:
        launching = args.exe is not None or args.game is not None
        print(f"{'Cannot launch' if launching else 'Cannot continue'}: {error}", file=sys.stderr)
        return 1


def stop_when_app_is_gone() -> None:
    """A safety net for a crash or force-quit of the app: nothing it started may run on without it. The app passes its
    process id (MGT_APP_PID); every 2 s a thread looks whether that process is still there. When it is gone, this run
    gets SIGTERM, as from the app's own Stop: its handler stops its Wine (`wineserver -k`), and a run without one ends.
    If it has not ended 15 s later, it is ended at once. The id is taken out of the environment, so no Windows program
    sees it. Started by hand (no MGT_APP_PID): nothing is watched."""
    try:
        app = int(os.environ.pop("MGT_APP_PID", "") or 0)
    except ValueError:
        app = 0
    if app <= 1:
        return
    import threading

    class Quiet:
        """Output to the app, dropped once the app is gone: a write to its closed pipe would end this run before
        its Wine is stopped."""

        def __init__(self, stream):
            self._stream = stream
            self._broken = False

        def write(self, text):
            if not self._broken:
                try:
                    return self._stream.write(text)
                except OSError:
                    self._broken = True
            return len(text)

        def flush(self):
            if not self._broken:
                try:
                    self._stream.flush()
                except OSError:
                    self._broken = True

        def __getattr__(self, name):
            return getattr(self._stream, name)

    sys.stdout = Quiet(sys.stdout)
    sys.stderr = Quiet(sys.stderr)

    def gone() -> bool:
        try:
            os.kill(app, 0)
        except ProcessLookupError:
            return True
        except PermissionError:
            return False
        # The app's id can come back for another program only after the app is gone; the parent changes then too
        # when the app started this run itself.
        return os.getppid() == 1 and parent == app

    def watch() -> None:
        while not gone():
            time.sleep(2)
        print("log launch: the app is gone; this run stops its Wine", flush=True)
        os.kill(os.getpid(), signal.SIGTERM)
        time.sleep(15)
        os._exit(143)

    parent = os.getppid()
    threading.Thread(target=watch, daemon=True, name="app-watch").start()


if __name__ == "__main__":
    stop_when_app_is_gone()
    sys.exit(main())
