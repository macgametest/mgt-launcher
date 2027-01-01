#!/usr/bin/env python3
"""Detroit: Become Human: writes the three files the game's own first shader step writes (4.5 min in the game),
without the game, from the game's own data files.

  ShaderCode.bin               81,647 records [u32 packed length][zlib, level 6]; a record is one compiled shader as it
                               stands in the game's data ("QDIF" header + SPIR-V). 81,632 are in BigFile_PC.*, 15 in
                               DetroitBecomeHuman.exe. Packed again they give the game's bytes exactly.
  MainPipelineStates.bin       the game's 99,445 pipeline records. They are not in the game's data as such (the game
  SecondaryPipelineStates.bin  works them out), so the recipe carries the two files (4.1 MB) as they are.

The three files are the same whatever the driver, the GPU name told to the game, or the day (checked on six folders),
so a made set is checked against the SHA-256 of the game's own files, kept in the recipe.

A fresh installation from the store brings the three files along in ShaderCache/ (seen 2026-11-21 with a fresh Epic
installation, which was also another build of the game than the recipe's: 17 shaders in the program instead of 15,
slightly longer pipeline-state files, the 81,632 shaders of the data files the same). So "provide" does not ask for
one version of the game: it takes a set that is there and can be read, and makes one from the recipe only when none is.

  detroit_gamefiles.py recipe <a ShaderCache folder the game made> <game folder> <recipe file>
        make the recipe (once, by us): the order of the shader records (16 bytes of SHA-256 each), the two
        pipeline-state files, the three files' sizes and SHA-256, and the SHA-256 of the game's data index and
        program (the version of the game the recipe is for)
  detroit_gamefiles.py make <game folder> <recipe file> <out folder> [--processes N]
        write the three files into <out folder>; a file that is already there with the right SHA-256 is left alone
  detroit_gamefiles.py check <folder> <recipe file>
        say for each of the three files whether it is the game's
  detroit_gamefiles.py provide <game folder> <recipe file> <out folder> [--processes N]
        what the installer calls: see to it that <out folder> holds the three files. In this order: a set that is in
        <out folder> and can be read stays; else a readable set in <game folder>/ShaderCache or ShaderCache.* is
        copied (an APFS clone where possible); else, for the recipe's version of the game, the files are made.
        "Can be read": ShaderCode.bin is a chain of packed records to its last byte and its records unpack to
        shaders; the two pipeline-state files unpack to the size they name.

Nothing in the game's folder is changed unless <out folder> is in it. Progress lines go to stdout as
"progress <step> <done> <total>"; the last line is "DONE ..." or "FAILED ...".
"""
import hashlib, multiprocessing, os, struct, sys, time, zlib
from pathlib import Path

MAGIC = b"MGTDGF2\0"
VERSION_FILES = ("BigFile_PC.idx", "DetroitBecomeHuman.exe")     # their SHA-256 say which version of the game this is
FILES = ("ShaderCode.bin", "MainPipelineStates.bin", "SecondaryPipelineStates.bin")
SPIRV = b"\x03\x02\x23\x07"


def file_sha(path):
    digest = hashlib.sha256()
    with open(path, "rb") as file:
        while True:
            part = file.read(1 << 22)
            if not part:
                break
            digest.update(part)
    return digest.digest()


def spirv_length(data, at):
    """Bytes of the SPIR-V module at data[at:]: through its last OpFunctionEnd; 0 when it is none."""
    words, word, end, unpack = (len(data) - at) // 4, 5, 0, struct.unpack_from
    while word < words:
        head = unpack("<I", data, at + 4 * word)[0]
        count, op = head >> 16, head & 0xFFFF
        if count == 0 or word + count > words or op > 7000:
            break
        if end and end == word and op != 54:      # after a function only another function may follow
            break
        word += count
        if op == 56:
            end = word
    return end * 4


def shaders_in(data):
    """Every compiled shader in a piece of data: (16 bytes of SHA-256, the bytes from "QDIF" to the end of the SPIR-V)."""
    at = data.find(b"QDIF")
    while at >= 0:
        code = at + struct.unpack_from("<I", data, at + 4)[0]
        if code + 20 <= len(data) and data[code:code + 4] == SPIRV:
            size = spirv_length(data, code)
            if size:
                blob = data[at:code + size]
                yield hashlib.sha256(blob).digest()[:16], blob
        at = data.find(b"QDIF", at + 4)


def blocks(blob):
    """The unpacked "segs" blocks of one container (see detroit_build.c for the format)."""
    at = 0 if blob[:4] == b"segs" else blob.find(b"segs")
    while 0 <= at and at + 16 <= len(blob):
        one, chunks, full, packed = struct.unpack_from("<HHII", blob, at + 4)
        table = (16 + 8 * chunks + 15) & ~15
        if one != 1 or chunks == 0 or at + table + packed > len(blob):
            at = blob.find(b"segs", at + 4)
            continue
        out, good = bytearray(), True
        for i in range(chunks):
            packed_size, size, offset = struct.unpack_from("<HHI", blob, at + 16 + 8 * i)
            start = at + table + (offset & ~1)
            try:
                out += zlib.decompress(blob[start:start + (packed_size or 0x10000)]) if offset & 1 \
                    else blob[start:start + (size or 0x10000)]
            except zlib.error:
                good = False
                break
        if good:
            yield bytes(out)
        at = blob.find(b"segs", at + table + packed if good else at + 4)


WANTED = frozenset()


def start_worker(wanted):
    global WANTED
    WANTED = wanted


def container_shaders(job):
    """The wanted shaders of one container, packed the way the game packs them."""
    path, offset, size = job
    with open(path, "rb") as file:
        file.seek(offset)
        blob = file.read(size)
    out = {}
    for data in ([blob] if offset < 0 else blocks(blob)):
        for sha, shader in shaders_in(data):
            if sha in WANTED and sha not in out:
                out[sha] = zlib.compress(shader, 6)
    return out


def exe_shaders(job):
    path = job[0]
    data = Path(path).read_bytes()
    return {sha: zlib.compress(shader, 6) for sha, shader in shaders_in(data) if sha in WANTED}


def read_recipe(path):
    data = Path(path).read_bytes()
    if data[:8] != MAGIC:
        raise SystemExit(f"FAILED {path} is not a recipe")
    count = struct.unpack_from("<I", data, 8)[0]
    at = 12
    order = [data[at + 16 * i:at + 16 * i + 16] for i in range(count)]
    at += 16 * count
    states = []
    for _ in range(2):
        size = struct.unpack_from("<I", data, at)[0]
        states.append(data[at + 4:at + 4 + size])
        at += 4 + size
    facts = {}
    for name in FILES + VERSION_FILES:
        size = struct.unpack_from("<Q", data, at)[0]
        facts[name] = (size, data[at + 8:at + 40])
        at += 40
    return order, states, facts


def command_recipe(cache, game, out):
    cache, game = Path(cache), Path(game)
    order = []
    with open(cache / "ShaderCode.bin", "rb") as file:
        size, at = os.path.getsize(cache / "ShaderCode.bin"), 0
        while at + 4 <= size:
            file.seek(at)
            packed = struct.unpack("<I", file.read(4))[0]
            order.append(hashlib.sha256(zlib.decompress(file.read(packed))).digest()[:16])
            at += 4 + packed
    parts = [MAGIC, struct.pack("<I", len(order))] + order
    for name in FILES[1:]:
        data = (cache / name).read_bytes()
        parts += [struct.pack("<I", len(data)), data]
    for name in FILES:
        parts += [struct.pack("<Q", os.path.getsize(cache / name)), file_sha(cache / name)]
    for name in VERSION_FILES:
        parts += [struct.pack("<Q", os.path.getsize(game / name)), file_sha(game / name)]
    Path(out).write_bytes(b"".join(parts))
    print(f"DONE recipe {out}: {len(order)} shader records, {os.path.getsize(out)} bytes")


def is_the_games(path, fact):
    return path.exists() and path.stat().st_size == fact[0] and file_sha(path) == fact[1]


def command_check(folder, recipe):
    _, _, facts = read_recipe(recipe)
    good = True
    for name in FILES:
        same = is_the_games(Path(folder) / name, facts[name])
        good &= same
        print(name + ": " + ("the game's" if same else "missing or different"))
    return 0 if good else 1


def unreadable(folder):
    """Why the three files in <folder> cannot be the game's shader files; None when they can be read as such."""
    folder = Path(folder)
    for name in FILES:
        if not (folder / name).is_file():
            return f"{name} is missing"
    code = folder / "ShaderCode.bin"
    size, at, starts = code.stat().st_size, 0, []
    with open(code, "rb") as file:
        while at + 4 <= size:
            file.seek(at)
            packed = struct.unpack("<I", file.read(4))[0]
            starts.append((at + 4, packed))
            at += 4 + packed
        if at != size or len(starts) < 1000:
            return f"ShaderCode.bin is cut short or not the game's ({len(starts)} records, {size - at} bytes off)"
        for start, packed in starts[::max(1, len(starts) // 64)] + starts[-1:]:
            file.seek(start)
            try:
                shader = zlib.decompress(file.read(packed))
            except zlib.error:
                return "ShaderCode.bin holds a record that does not unpack"
            if shader[:4] != b"QDIF" or not any(True for _ in shaders_in(shader)):
                return "ShaderCode.bin holds a record that is not a shader"
    for name in FILES[1:]:
        data = (folder / name).read_bytes()
        try:
            good = data[:4] == b"SPDQ" and len(zlib.decompress(data[12:])) == struct.unpack_from("<I", data, 8)[0]
        except (zlib.error, struct.error):
            good = False
        if not good:
            return f"{name} does not unpack"
    return None


def copy_file(source, target):
    """An APFS clone where the two are on one volume (no time, no space), else a plain copy."""
    import shutil, subprocess
    part = str(target) + ".part"
    if os.path.exists(part):
        os.remove(part)
    if subprocess.run(["/bin/cp", "-c", str(source), part], capture_output=True).returncode != 0:
        shutil.copyfile(source, part)
    os.replace(part, target)


def command_provide(game, recipe, out, processes):
    game, out = Path(game), Path(out)
    _, _, facts = read_recipe(recipe)
    known = all(is_the_games(game / name, facts[name]) for name in VERSION_FILES)
    if not known:
        print("note: this is another build of the game than the one the lists were made from; "
              "what its files hold is built, the rest is left to the game")
    if unreadable(out) is None:
        print(f"DONE {out.name}: the game's 3 shader files are there")
        return 0
    places = [game / "ShaderCache"] + sorted(p for p in game.glob("ShaderCache.*") if p.is_dir())
    for place in places:
        if place.resolve() == out.resolve() or unreadable(place) is not None:
            continue
        out.mkdir(parents=True, exist_ok=True)
        for name in FILES:
            copy_file(place / name, out / name)
        problem = unreadable(out)
        if problem:
            print(f"FAILED the copy of the game's shader files from {place.name} went wrong: {problem}")
            return 1
        print(f"DONE {out.name}: the game's 3 shader files, taken from {place.name}")
        return 0
    if known:
        return command_make(game, recipe, out, processes)
    print(f"FAILED the game's own shader files are not in its ShaderCache folder ({unreadable(game / 'ShaderCache')}) "
          "and cannot be made for this build of the game. Let the store verify or repair the installation: "
          "it brings ShaderCache/ShaderCode.bin and the two PipelineStates files back.")
    return 1


def command_make(game, recipe, out, processes):
    started = time.time()
    game, out = Path(game), Path(out)
    order, states, facts = read_recipe(recipe)
    for name in VERSION_FILES:
        if not is_the_games(game / name, facts[name]):
            raise SystemExit(f"FAILED this is another version of the game: {name} is not the one the lists were made for")
    out.mkdir(parents=True, exist_ok=True)
    kept = []
    for name, data in zip(FILES[1:], states):
        if is_the_games(out / name, facts[name]):
            kept.append(name)
            continue
        (out / name).write_bytes(data)
        if not is_the_games(out / name, facts[name]):
            raise SystemExit(f"FAILED {name} does not match the recipe")
    code = out / "ShaderCode.bin"
    if is_the_games(code, facts["ShaderCode.bin"]):
        kept.append("ShaderCode.bin")
    else:
        index = (game / "BigFile_PC.idx").read_bytes()
        count = struct.unpack_from(">I", index, 0x65)[0]
        first = len(index) - 28 * count
        jobs = []
        for i in range(count):
            kind, _, _, offset, size, _, number = struct.unpack_from(">7I", index, first + 28 * i)
            if kind == 29:
                jobs.append((str(game / ("BigFile_PC.dat" if number == 0 else "BigFile_PC.d%02d" % number)), offset, size))
        jobs.sort(key=lambda job: -job[2])
        wanted, packed = frozenset(order), {}
        with multiprocessing.Pool(processes, start_worker, (wanted,)) as pool:
            packed.update(pool.apply(exe_shaders, ((str(game / "DetroitBecomeHuman.exe"),),)))
            for done, found in enumerate(pool.imap_unordered(container_shaders, jobs, chunksize=4), 1):
                packed.update(found)
                if done % 2000 == 0 or done == len(jobs):
                    print(f"progress read {done} {len(jobs)}", flush=True)
        missing = sum(1 for sha in wanted if sha not in packed)
        if missing:
            raise SystemExit(f"FAILED {missing} of {len(wanted)} shaders are not in the game's files (another game version?)")
        with open(str(code) + ".part", "wb") as file:
            for sha in order:
                file.write(struct.pack("<I", len(packed[sha])))
                file.write(packed[sha])
        os.replace(str(code) + ".part", code)
        if not is_the_games(code, facts["ShaderCode.bin"]):
            raise SystemExit("FAILED ShaderCode.bin was written but is not byte for byte the game's")
    print(f"DONE {out}: 3 files, byte for byte the game's ({len(kept)} already there), {time.time() - started:.0f} s")
    return 0


def main():
    args = sys.argv[1:]
    processes = max(2, (os.cpu_count() or 4) - 2)
    if "--processes" in args:
        at = args.index("--processes")
        processes = int(args[at + 1])
        del args[at:at + 2]
    if len(args) == 4 and args[0] == "recipe":
        return command_recipe(args[1], args[2], args[3])
    if len(args) == 3 and args[0] == "check":
        return command_check(args[1], args[2])
    if len(args) == 4 and args[0] == "make":
        return command_make(args[1], args[2], args[3], processes)
    if len(args) == 4 and args[0] == "provide":
        return command_provide(args[1], args[2], args[3], processes)
    print(__doc__)
    return 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except SystemExit as stop:          # a "FAILED ..." message goes to stdout, where the installer reads it
        if isinstance(stop.code, str):
            print(stop.code, flush=True)
            sys.exit(1)
        raise
