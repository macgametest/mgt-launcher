#!/usr/bin/env python3
"""Windows' root certificates that a Mac lacks, for the app's Wine setups.

Wine fills a setup's Windows root list from the Mac's. Windows trusts more roots (Microsoft's list, which Windows
Update downloads on demand); a program that checks a signature made under one the Mac dropped fails in Wine.

  windows_roots.py list  <work folder> [--setup <Wine setup>]
      Downloads Microsoft's list (authrootstl.cab), checks its signature, and prints the roots Microsoft trusts for
      code signing or timestamping that the Mac (or the given setup's registry) does not have.
  windows_roots.py fetch <work folder> <out folder> <sha1> [<sha1> ...]
      Downloads those roots from Microsoft's root update server, checks each one's SHA-1, and writes
      <out>/<sha1>.crt and <out>/roots.json (the uses Microsoft's list gives each).

Nothing here runs at a build or a start: its result is read and committed.
"""
import hashlib
import json
import os
import re
import subprocess
import sys
import urllib.request
from datetime import datetime, timedelta, timezone

SERVER = "http://ctldl.windowsupdate.com/msdownload/update/v3/static/trustedr/en/"
MICROSOFT_ROOT = "3b1efd3a66ea28b16697394703a72ca340a05bd5"   # Microsoft Root Certificate Authority 2010: signs the list
CODE_SIGNING, TIMESTAMPING = "1.3.6.1.5.5.7.3.3", "1.3.6.1.5.5.7.3.8"
USE_NAMES = {CODE_SIGNING: "code signing", TIMESTAMPING: "timestamping", "1.3.6.1.5.5.7.3.1": "web sites",
             "1.3.6.1.5.5.7.3.4": "mail", "1.3.6.1.5.5.7.3.2": "client auth", "1.3.6.1.4.1.311.10.3.13": "lifetime signing"}
PROP = "1.3.6.1.4.1.311.10.11."   # + Windows' certificate property id
EKU, FRIENDLY, DISALLOWED_DATE, DISALLOWED_USES, NOT_BEFORE_DATE, NOT_BEFORE_USES = 9, 11, 104, 122, 126, 127


# A small DER reader: (tag, value bytes, children or None)
def der(data, start=0, end=None):
    end = len(data) if end is None else end
    items, i = [], start
    while i < end:
        tag = data[i]; i += 1
        length = data[i]; i += 1
        if length & 0x80:
            count = length & 0x7F
            length = int.from_bytes(data[i:i + count], "big"); i += count
        value = data[i:i + length]
        children = der(data, i, i + length) if tag & 0x20 else None
        items.append((tag, value, children))
        i += length
    return items


def oid(value):
    first = value[0]
    parts, number = [first // 40, first % 40], 0
    for byte in value[1:]:
        number = number << 7 | byte & 0x7F
        if not byte & 0x80:
            parts.append(number); number = 0
    return ".".join(map(str, parts))


def filetime(data):
    ticks = int.from_bytes(data[:8], "little")
    return (datetime(1601, 1, 1, tzinfo=timezone.utc) + timedelta(microseconds=ticks // 10)).date().isoformat()


def download(url, path):
    with urllib.request.urlopen(url, timeout=60) as response, open(path, "wb") as out:
        out.write(response.read())


def trust_list(work):
    """Microsoft's list: {sha1: {name, uses, disallowed, notBefore, notBeforeUses}} after its signature check."""
    cab, stl = os.path.join(work, "authrootstl.cab"), os.path.join(work, "authroot.stl")
    download(SERVER + "authrootstl.cab", cab)
    subprocess.run(["tar", "-xf", cab, "-C", work], check=True)
    # The list comes over plain HTTP, so its signature decides: the whole chain up to Microsoft's root, pinned by its
    # SHA-1 (the Mac does not have that root). PKCS#7, not CMS: the list sits in the signed data as it is.
    root_der, root_pem, chain = (os.path.join(work, name) for name in ("ms-root.crt", "ms-root.pem", "chain.pem"))
    download(SERVER + MICROSOFT_ROOT + ".crt", root_der)
    if hashlib.sha1(open(root_der, "rb").read()).hexdigest() != MICROSOFT_ROOT:
        sys.exit("Microsoft's root does not match its SHA-1")
    subprocess.run(["openssl", "x509", "-inform", "DER", "-in", root_der, "-out", root_pem], check=True)
    with open(chain, "w") as out:
        subprocess.run(["openssl", "pkcs7", "-inform", "DER", "-in", stl, "-print_certs"], stdout=out, check=True)
    check = subprocess.run(["openssl", "smime", "-verify", "-inform", "DER", "-in", stl, "-CAfile", root_pem,
                            "-certfile", chain, "-purpose", "any", "-out", "/dev/null"], capture_output=True, text=True)
    if check.returncode != 0:
        sys.exit(f"Microsoft's list did not pass its signature check: {check.stderr.strip()}")
    data = open(stl, "rb").read()
    content_info = der(data)[0][2]
    signed_data = content_info[1][2][0][2]
    encapsulated = signed_data[2][2]
    ctl = encapsulated[1][2][0][2]
    subjects = next(child for child in ctl if child[0] == 0x30 and child[2] and child[2][0][0] == 0x30
                    and child[2][0][2] and child[2][0][2][0][0] == 0x04 and len(child[2][0][2][0][1]) == 20)
    roots = {}
    for _, _, entry in subjects[2]:
        sha1 = entry[0][1].hex()
        info = {"name": "", "uses": [], "disallowed": None, "disallowedUses": [], "notBefore": None, "notBeforeUses": []}
        for _, _, attribute in (entry[1][2] if len(entry) > 1 else []):
            kind = oid(attribute[0][1])
            if not kind.startswith(PROP):
                continue
            prop = int(kind[len(PROP):])
            value = attribute[1][2][0][1]
            if prop == EKU:
                info["uses"] = [oid(item[1]) for item in der(value)[0][2]]
            elif prop == FRIENDLY:
                info["name"] = value.decode("utf-16-le").rstrip("\0")
            elif prop == DISALLOWED_DATE and value:   # present but empty: no date
                info["disallowed"] = filetime(value)
            elif prop == DISALLOWED_USES:
                info["disallowedUses"] = [oid(item[1]) for item in der(value)[0][2]] if value else []
            elif prop == NOT_BEFORE_DATE and value:
                info["notBefore"] = filetime(value)
            elif prop == NOT_BEFORE_USES:
                info["notBeforeUses"] = [oid(item[1]) for item in der(value)[0][2]] if value else []
        roots[sha1] = info
    return roots


def present(setup):
    """The SHA-1s a setup's Windows root list has, or the Mac's system roots."""
    if setup:
        text = open(os.path.join(setup, "system.reg"), encoding="latin-1").read()
        return {m.lower() for m in re.findall(r"SystemCertificates\\\\Root\\\\Certificates\\\\([0-9A-Fa-f]{40})\]", text)}
    out = subprocess.run(["security", "find-certificate", "-a", "-Z",
                          "/System/Library/Keychains/SystemRootCertificates.keychain"], capture_output=True, text=True).stdout
    return {m.lower() for m in re.findall(r"SHA-1 hash: ([0-9A-Fa-f]{40})", out)}


def wanted(info):
    return CODE_SIGNING in info["uses"] or TIMESTAMPING in info["uses"]


def main():
    if len(sys.argv) < 3 or sys.argv[1] not in ("list", "fetch"):
        sys.exit(__doc__)
    work = sys.argv[2]
    os.makedirs(work, exist_ok=True)
    roots = trust_list(work)
    if sys.argv[1] == "list":
        setup = sys.argv[4] if len(sys.argv) > 4 and sys.argv[3] == "--setup" else None
        have = present(setup)
        rows = [(sha1, info) for sha1, info in roots.items() if wanted(info) and sha1 not in have]
        print(f"Microsoft's list: {len(roots)} roots, {sum(wanted(i) for i in roots.values())} for code signing or "
              f"timestamping; {'the setup' if setup else 'the Mac'} has {len(have)}; missing: {len(rows)}")
        for sha1, info in sorted(rows, key=lambda row: row[1]["name"].lower()):
            uses = ", ".join(USE_NAMES.get(u, u) for u in info["uses"] if u in (CODE_SIGNING, TIMESTAMPING))
            limits = []
            if info["disallowed"]:
                scope = ", ".join(USE_NAMES.get(u, u) for u in info["disallowedUses"]) or "all uses"
                limits.append(f"not for {scope} from {info['disallowed']}")
            if info["notBefore"]:
                scope = ", ".join(USE_NAMES.get(u, u) for u in info["notBeforeUses"]) or "all uses"
                limits.append(f"only certificates issued before {info['notBefore']} ({scope})")
            print(f"{sha1}  {info['name'] or '(no name)'}  [{uses}]{'  ' + '; '.join(limits) if limits else ''}")
        return
    out, chosen = sys.argv[3], [s.lower() for s in sys.argv[4:]]
    os.makedirs(out, exist_ok=True)
    listed = {}
    for sha1 in chosen:
        if sha1 not in roots:
            sys.exit(f"{sha1} is not in Microsoft's list")
        path = os.path.join(out, sha1 + ".crt")
        download(SERVER + sha1 + ".crt", path)
        if hashlib.sha1(open(path, "rb").read()).hexdigest() != sha1:
            os.remove(path)
            sys.exit(f"{sha1}: the download does not match its SHA-1")
        listed[sha1] = roots[sha1]
    with open(os.path.join(out, "roots.json"), "w") as file:
        json.dump(listed, file, indent=1, sort_keys=True)
    print(f"{len(listed)} roots written to {out}")


if __name__ == "__main__":
    main()
