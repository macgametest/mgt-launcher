#!/usr/bin/env python3
"""check-preserve-all.py <objdump> <dll>...: fails when a preserve_all function stores into its own register save area.

clang 23 for ARM64EC (llvm-mingw 20261020) built one preserve_all function of FEX (X80SoftFloat::FPREM, patch
mgt/0022) with a spill slot inside the area its prologue saves registers to, so a register came back changed. A
preserve_all function is recognised by its prologue: "stp x19, x20, [sp, #-N]!" followed by the save of q30/q31. After
its locals are made ("sub sp, sp, #K"), a store at [sp, #off] with K <= off < K + N writes into that save area.
"""
import re
import subprocess
import sys

PROLOGUE = re.compile(r'stp x19, x20, \[sp, #-0x([0-9a-f]+)\]!')
Q30 = re.compile(r'stp q30, q31, \[sp, #0x')
LOCALS = re.compile(r'sub sp, sp, #0x([0-9a-f]+)$')
STORE = re.compile(r'(?:str[bh]?|stp|stur[bh]?) \S+(?: \S+)? \[sp(?:, #0x([0-9a-f]+))?\]')
FUNCTION = re.compile(r'^[0-9a-f]+ <(.+)>:')


def scan(objdump, dll):
    out = subprocess.run([objdump, '-d', '--no-show-raw-insn', dll], capture_output=True, text=True, check=True).stdout
    hits, functions = [], 0
    name, save, saves_q, local = None, None, False, None
    for line in out.splitlines():
        m = FUNCTION.match(line)
        if m:
            name, save, saves_q, local = m.group(1), None, False, None
            continue
        parts = line.rstrip().split('\t')
        if len(parts) < 2:
            continue
        ins = ' '.join(p.strip() for p in parts[1:])
        m = PROLOGUE.match(ins)
        if m:
            save, saves_q, local = int(m.group(1), 16), False, None
            continue
        if save and not saves_q and Q30.match(ins):
            saves_q = True
            functions += 1
            continue
        if save and saves_q and local is None:
            m = LOCALS.match(ins)
            if m:
                local = int(m.group(1), 16)
            continue
        if save and saves_q and local:
            m = STORE.match(ins)
            if m and local <= int(m.group(1) or '0', 16) < local + save:
                hits.append(f'{name}: {ins}')
    return functions, hits


def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    failed = False
    for dll in sys.argv[2:]:
        functions, hits = scan(sys.argv[1], dll)
        print(f'{dll.rsplit("/", 1)[-1]}: {functions} preserve_all functions, {len(hits)} storing into their save area')
        for h in hits:
            print('  ' + h)
        failed |= bool(hits)
    sys.exit(1 if failed else 0)


if __name__ == '__main__':
    main()
