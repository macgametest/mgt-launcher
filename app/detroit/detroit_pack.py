#!/usr/bin/env python3
"""Detroit store of MGT Detroit: packs the tens of thousands of small files (one shader text and one compiled library per
shader) into one file with an index, store.pack, which the driver maps and searches (driver patch 0105).

  detroit_pack.py make <store folder> [--keep-loose]
        store.pack from <store>/msl/xx/<key>.z and <store>/lib/xx/<key>.metallib, together with what an older store.pack
        already holds (a loose file wins over the pack's entry). Every entry is read back and compared; only then
        are the msl and lib folders removed (--keep-loose leaves them).
  detroit_pack.py topup <store folder>
        compiles, with Apple's offline Metal compiler, a library for every text that has none (shaders the game met in
        play that the offline build did not know: its compute shaders, the driver's own helper shaders, variants made
        outside the game's shader step), then packs. Without the compiler (no Xcode) it only packs.
  detroit_pack.py info <store folder>
        what the pack holds
  detroit_pack.py unpack <store folder>
        the loose files again (for looking inside); the pack stays

The file:   "MGTDKP1\\0", u32 version 1, u32 entries, u64 index offset, u64 index size        (32 bytes)
            the data: for every entry its text (raw deflate, as the driver wrote it) and its library, one after another
            the index: entries sorted by key, 56 bytes each:
                key (the 32 bytes of the SHA-256 the files were named by), u64 text offset, u64 library offset,
                u32 text size, u32 library size (0: the store has no such part for this key)
The Metal archives of finished pipelines (<store>/archives/*.mtl4a) stay files of their own: Metal opens them by path.
A game that meets a shader the pack does not hold writes it as a loose file again; the next make takes it in.
The last line printed is "DONE ..." or "FAILED ...".
"""
import concurrent.futures, hashlib, mmap, os, shutil, struct, subprocess, sys, tempfile, zlib
from pathlib import Path

MAGIC, ENTRY = b"MGTDKP1\0", 56


def read_pack(path):
    """(the mapped file, {key: (text offset, text size, library offset, library size)}) or (None, {})."""
    if not path.exists() or path.stat().st_size < 32:
        return None, {}
    file = open(path, "rb")
    data = mmap.mmap(file.fileno(), 0, access=mmap.ACCESS_READ)
    if data[:8] != MAGIC:
        raise SystemExit(f"FAILED {path} is not a store pack")
    version, count, index_at, index_size = struct.unpack_from("<IIQQ", data, 8)
    if version != 1 or index_at + count * ENTRY > len(data):
        raise SystemExit(f"FAILED {path}: version {version} or a broken index")
    entries = {}
    for i in range(count):
        at = index_at + i * ENTRY
        text_at, lib_at, text_size, lib_size = struct.unpack_from("<QQII", data, at + 32)
        entries[bytes(data[at:at + 32])] = (text_at, text_size, lib_at, lib_size)
    return data, entries


def loose_files(store):
    """{key: [path of the text or None, path of the library or None]}"""
    found = {}
    for kind, suffix, slot in (("msl", ".z", 0), ("lib", ".metallib", 1)):
        folder = store / kind
        if not folder.is_dir():
            continue
        for sub in sorted(folder.iterdir()):
            if not sub.is_dir():
                continue
            for item in sub.iterdir():
                name = item.name
                if name.endswith(suffix) and len(name) == 64 + len(suffix):
                    try:
                        key = bytes.fromhex(name[:64])
                    except ValueError:
                        continue
                    found.setdefault(key, [None, None])[slot] = item
    return found


def command_make(store, keep_loose):
    store = Path(store)
    pack = store / "store.pack"
    old, old_entries = read_pack(pack)
    loose = loose_files(store)
    if not loose and old_entries:
        print(f"DONE {pack}: nothing new, {len(old_entries)} entries")
        return 0
    if not loose and not old_entries:
        raise SystemExit(f"FAILED nothing to pack in {store}")
    keys = sorted(set(old_entries) | set(loose))

    def part(key, slot):
        path = loose.get(key, [None, None])[slot]
        if path is not None:
            return path.read_bytes()
        if key in old_entries:
            entry = old_entries[key]
            at, size = (entry[0], entry[1]) if slot == 0 else (entry[2], entry[3])
            return bytes(old[at:at + size])
        return b""

    writing = store / "store.pack.writing"
    index = bytearray()
    with open(writing, "wb") as out:
        out.write(b"\0" * 32)
        at = 32
        for done, key in enumerate(keys, 1):
            text, lib = part(key, 0), part(key, 1)
            out.write(text)
            out.write(lib)
            index += key + struct.pack("<QQII", at, at + len(text), len(text), len(lib))
            at += len(text) + len(lib)
            if done % 5000 == 0:
                print(f"progress pack {done} {len(keys)}", flush=True)
        out.write(index)
        out.seek(0)
        out.write(MAGIC + struct.pack("<IIQQ", 1, len(keys), at, len(index)))
    new, new_entries = read_pack(writing)
    if len(new_entries) != len(keys):
        raise SystemExit("FAILED the new pack does not read back")
    # An entry that does not read back as written is taken out of the index (the driver compiles that shader itself);
    # one bad entry must not cost a whole build.
    bad = set()
    for key in keys:
        entry = new_entries[key]
        if bytes(new[entry[0]:entry[0] + entry[1]]) != part(key, 0) or bytes(new[entry[2]:entry[2] + entry[3]]) != part(key, 1):
            bad.add(key)
    if bad:
        new.close()
        good = bytearray()
        for i in range(len(keys)):
            if keys[i] not in bad:
                good += index[i * ENTRY:(i + 1) * ENTRY]
        with open(writing, "r+b") as out:
            out.seek(at)
            out.truncate()
            out.write(good)
            out.seek(0)
            out.write(MAGIC + struct.pack("<IIQQ", 1, len(keys) - len(bad), at, len(good)))
        keys = [key for key in keys if key not in bad]
        print(f"note: {len(bad)} entries did not read back and are left to the driver")
        new, new_entries = read_pack(writing)
        if not keys or len(new_entries) != len(keys):
            raise SystemExit("FAILED the pack cannot be written (the drive?)")
    texts = sum(1 for e in new_entries.values() if e[1])
    libs = sum(1 for e in new_entries.values() if e[3])
    new.close()
    if old is not None:
        old.close()
    os.replace(writing, pack)
    removed = 0
    if not keep_loose:
        for kind in ("msl", "lib"):
            if (store / kind).is_dir():
                removed += sum(len(files) for _, _, files in os.walk(store / kind))
                shutil.rmtree(store / kind)
    print(f"DONE {pack}: {len(keys)} entries ({texts} texts, {libs} libraries), {pack.stat().st_size / 1e6:.0f} MB, "
          f"every entry read back; {removed} loose files removed")
    return 0


def compile_one(job):
    """One text to <store>/lib/xx/<key>.metallib with the flags the driver's own offline step uses."""
    store, name, text = job
    flags = None
    # MGT Detroit: the key is SHA-256 of "DKK1", the language version, the text.
    for version in (0x40001, 0x40000, 0x30002, 0x30001, 0x30000):
        if hashlib.sha256(struct.pack("<II", 0x314B4B44, version) + text).hexdigest() == name:
            flags = ["-std=metal4.1" if version >= 0x40001 else "-std=metal4.0", "-fmetal-math-mode=fast",
                     "-fmetal-math-fp32-functions=fast", "-fpreserve-invariance"]
            break
    if flags is None:
        return name, "its key does not match its text"
    folder = Path(store) / "lib" / name[:2]
    folder.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as work:
        source, output = Path(work) / "s.metal", Path(work) / "s.metallib"
        source.write_bytes(text)
        done = subprocess.run(["/usr/bin/xcrun", "-sdk", "macosx", "metal", *flags, "-w", "-o", str(output), str(source)],
                              capture_output=True, text=True)
        if done.returncode != 0 or not output.exists():
            lines = (done.stderr or "").strip().splitlines()
            return name, (lines[0][:160] if lines else "the compiler failed")
        shutil.move(str(output), folder / (name + ".metallib"))
    return name, None


def command_topup(store):
    store = Path(store)
    if subprocess.run(["/usr/bin/xcrun", "-sdk", "macosx", "metal", "--version"], capture_output=True).returncode != 0:
        print("note: Apple's Metal compiler is not on this Mac; texts without a library stay as they are")
        return command_make(store, False)
    data, entries = read_pack(store / "store.pack")
    loose = loose_files(store)
    jobs = []
    for key in set(entries) | set(loose):
        text_path, lib_path = loose.get(key, [None, None])
        if lib_path is not None or (key in entries and entries[key][3]):
            continue
        packed = text_path.read_bytes() if text_path is not None else bytes(data[entries[key][0]:entries[key][0] + entries[key][1]])
        if packed:
            jobs.append((str(store), key.hex(), zlib.decompress(packed, -15)))
    if data is not None:
        data.close()
    if not jobs:
        return command_make(store, False)
    failed = []
    with concurrent.futures.ThreadPoolExecutor(max(2, (os.cpu_count() or 4) - 2)) as pool:
        for name, problem in pool.map(compile_one, jobs):
            if problem:
                failed.append((name, problem))
    for name, problem in failed[:5]:
        print(f"not compiled {name[:16]}: {problem}")
    print(f"compiled {len(jobs) - len(failed)} of {len(jobs)} texts that had no library")
    return command_make(store, False)


def command_info(store):
    pack = Path(store) / "store.pack"
    data, entries = read_pack(pack)
    if data is None:
        print(f"no pack in {store}")
        return 1
    texts = sum(e[1] for e in entries.values())
    libs = sum(e[3] for e in entries.values())
    print(f"{pack}: {len(entries)} entries, {sum(1 for e in entries.values() if e[1])} texts ({texts / 1e6:.0f} MB), "
          f"{sum(1 for e in entries.values() if e[3])} libraries ({libs / 1e6:.0f} MB), file {len(data) / 1e6:.0f} MB")
    loose = loose_files(Path(store))
    if loose:
        print(f"loose files beside it for {len(loose)} keys (taken in by the next make)")
    return 0


def command_unpack(store):
    store = Path(store)
    data, entries = read_pack(store / "store.pack")
    if data is None:
        raise SystemExit(f"FAILED no pack in {store}")
    for key, (text_at, text_size, lib_at, lib_size) in entries.items():
        name = key.hex()
        for kind, suffix, at, size in (("msl", ".z", text_at, text_size), ("lib", ".metallib", lib_at, lib_size)):
            if size:
                folder = store / kind / name[:2]
                folder.mkdir(parents=True, exist_ok=True)
                (folder / (name + suffix)).write_bytes(data[at:at + size])
    print(f"DONE {len(entries)} entries written as loose files")
    return 0


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    if len(args) == 2 and args[0] == "make":
        return command_make(args[1], "--keep-loose" in sys.argv)
    if len(args) == 2 and args[0] == "topup":
        return command_topup(args[1])
    if len(args) == 2 and args[0] == "info":
        return command_info(args[1])
    if len(args) == 2 and args[0] == "unpack":
        return command_unpack(args[1])
    print(__doc__)
    return 1


if __name__ == "__main__":
    sys.exit(main())
