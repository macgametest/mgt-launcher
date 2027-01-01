# patches/fex-one: the debug Wine's FEX (Highball's FEX + the main FEX's carried patches)

Applied after `patches/fex-xbox` (FEX-2610 + Highball's 34) by
`MGT_FEX_NAME=fex-one MGT_FEX_EXTRA_PATCHES=fex-one FRESH=1 scripts/build-fex-xbox.sh` -> `out/fex-one`.
The scratch tree is `work/fex-one-src` (tag `hb-fex` = the base); these files are its commits, in order.
"main FEX NNNN" = `patches/fex/NNNN-...`; "(fitted)" and "half" are said in each commit message.

- Group 1 (0001-0008): 0028, 0032, 0031 (fitted), 0034, 0003, 0005, 0029, 0024 (fitted).
- The carry of 2026-11-24 (0009-0014), each a behaviour a test showed missing on the base:
  - 0023, the file-read half: a file read into write-protected code is let through (test `readintocode`; DEATHLOOP).
    Its other half overlaps Highball's 0013 and is not carried.
  - 0004, the StoreDF half: the direction flag survives a fault (test `skipped64` dfstate).
  - 0025 (fitted) + 0026: code that another view of its data rewrote is checked (test `skipped64` viewcode; needs
    Wine 1034 in `patches/wine-one`).
  - 0007 + 0021: 32-bit x87 in reduced precision, as on the main Wine (test `skipped32` x87; the fidelity program
    `x87test32` then no longer matches Highball's reference, as on the main Wine).
- Not carried: speed patches still to be measured side by side; 0017, 0040, 0041 wait for a plan.

## fex-one-2 (2026-11-25, one-Wine plan step 3)
The series of fex-one plus: our names for Highball's switches (MGT_* read first, HB_* as the fallback for one release).

## One FEX for every program (2026-12-17): 0025 to 0045
0025 to 0043 were Battle.net's own FEX (`fex-bnet`, trial patches 0001 to 0019 in the same order). 0044 chooses their defaults
when a program starts, so one FEX serves every program:
- **Every program:** 0025, 0027, 0031, 0034, 0035, 0036, 0038, 0042, 0045.
- **A 64-bit program in Battle.net's setup only** (`MGT_BATTLENET_WINE=1`, which the Wine's patches 0114 to 0116 read too): 0026,
  0028, 0030, 0043, and one check per block (0033, 0040). A variable of its own wins over each.
- **Only when asked by variable:** 0037 and 0041 (`MGT_FEX_BLOCK_STORES=1`), and the diagnosis 0029, 0032, 0039 (`MGT_FEX_DIAG`).

| Patch | What |
|---|---|
| 0025 | mgt 0019's decoded-byte copy through an index: linear compile time for blocks with a code check per instruction |
| 0026 | the code buffers stay MAP_JIT (`HB_FEX_MAPJIT`) with `MGT_FEX_PROTECTED_CODE=0`; only the code checks follow the switch. Goes with Battle.net pack patch 0007 |
| 0027 | `MOV FS/GS, r`, `POP FS/GS` and `0x67 MOVS/STOS` in 64-bit mode run instead of failing to decode (a thread that ran one never came back). After FEX-D2 e7d5550607 (MIT), written for this tree |
| 0028 | the protected-code settings are off unless `MGT_FEX_PROTECTED_CODE` is set to something other than 0. Goes with Battle.net pack patch 0010 |
| 0029 | diagnosis, off by default: `MGT_FEX_DIAG=<existing folder>` gets `fex-events-<pid>.txt` and, with `FEX_BLOCKJITNAMING=1`, FEX's block map as `fex-blocks-<pid>.map` |
| 0030 | debug register values are kept and read back, no breakpoint is armed unless `MGT_FEX_DEBUG_REGISTERS=1` |
| 0031 | a block split at a jump target keeps its "check every instruction" flag (multiblock on ran the second half unchecked) |
| 0032 | diagnosis: with `MGT_FEX_DIAG`, a counters line every 10 s in the events file: translations, and what threw translations away |
| 0033 | code in section views that share their section (mapped twice: one view runs it, one writes it). `MGT_FEX_SHARED_VIEWS=check` (a check before every instruction), `block` (one check per block start; the default since 0043), `track` (no check: the other views are write-protected in 16 KB chunks, a write throws the translations away), `trust` (nothing: only to measure). `track` and `trust` are for comparing only |
| 0034 | selectors read as on Windows in 64-bit mode: `MOV r, FS/GS` gives the selector (was a constant 0), `PUSH FS/GS` pushes it (was the base), and a new thread starts with CS 0x33, SS/DS/ES/GS 0x2b, FS 0x53 (was 0x30 and zeros) |
| 0035 | a read or execute fault does not take the thread list lock (a memory hook holds it while it waits for the code lock; a translation that faults while reading code holds the code lock: a deadlock); diagnosis of long waits |
| 0036 | a thread that gets an exception in the middle of a translation gives the code lock back before the program's handlers run; an exception raised by reading the instruction the thread is about to run goes to the program at that instruction, as an execute access |
| 0037 | a block checked at its start ends after an instruction that stores (off by default since 0041) |
| 0038 | a translation whose read of code past the first instruction raised an exception (a guard page) starts again and ends its block before that address |
| 0039 | diagnosis: which code checks fail, by entry; single failed checks with their bytes with `MGT_FEX_DIAG_CHECKS=1` |
| 0040 | a block that ends in code that cannot be read is checked before every instruction (its check at the block start compared with a made-up byte and failed on every entry) |
| 0041 | the rule of 0037 only with `MGT_FEX_BLOCK_STORES=1`: with it a loop with 4 stores in 10 instructions cost 2.3 times, without it 1.1 |
| 0042 | a translation started again (0038) asks again which memory is code; it read the guard page a second time |
| 0043 | the defaults of Battle.net's FEX: one check per block for code in shared section views (`MGT_FEX_SHARED_VIEWS=check` is the way back), blocks of at most 250 instructions (`FEX_MAXINST`), strict split locks (`FEX_STRICTINPROCESSSPLITLOCKS=0` turns them off) |
| 0044 | Battle.net's defaults behind `MGT_BATTLENET_WINE=1`, 64-bit programs only; `MGT_FEX_DEBUG_REGISTERS=0` arms no breakpoint for any program |
| 0045 | a write fault waits on the thread list lock itself; 0035's tries 10 ms apart only with the diagnosis on |
