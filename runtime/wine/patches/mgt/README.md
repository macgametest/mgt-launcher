# patches/wine-one: the debug Wine (the Xbox Wine base + the main Wine's carried patches)

Builds 1 and 2 of the one-Wine plan (2026-11-24): the commits of branch `one-1122`
over `base-1122` in `work/wine-hb-1122` (work tree `work/wine-one-1122`), written out with `git format-patch` so the
series is in this repository (the work trees are not). File order = commit order.

- "main Wine NNNN-..." = `patches/wine/NNNN-...` carried unchanged (58 patches).
- "(fitted)", "(dnsapi part)", "(the fitted hunk)" = carried with hand changes, said in the commit message: 0009, 1018
  (two commits), 1061, 1064, 1077 + 1080 (one commit).
- "Take Highball 0032 ... out again" = the base's 64-bit-only winevulkan fix, replaced by main 1026 (a superset).
- Build 3 (2026-11-24, after the first protected games on the debug Wine): 1048's context half (one line:
  a converted x64 context says it has the segment registers; the base's NtGetContextThread left ds and gs at 0), the
  MSync block 1039-1046 unchanged (with 1045: on unless WINEMSYNC=0, as on the main Wine; mgt-engine.json says
  `"msync": true`), and the diagnostic 1019 (`MGT_DIAG_CONTEXT`).
- The carry of 2026-11-24 (after the skipped patches were tested behaviour by behaviour, not just read): 1034
  fitted into the base's `notify_map_view_of_section`
  (every data section view is told to the emulator with its section and offset: FEX 0025 needs it to see a rewrite
  through a second view) and the WoW64 half of 1032 (the 32-bit emulator is told about data views mapped executable;
  without it a 32-bit program that runs code from such a view crashed). Tests: `skipped64` viewcode, `skipped32`
  mapexec.
- Not here on purpose: the 22 patches whose job the base does itself, the 3 tied to our own FEX,
  the other 9 not needed, 0007 (needs a plan), and 1048's call-checker half (new behaviour on the base).

Build: `MGT_HB_BRANCH=one-1122 MGT_HB_STAGE="$PWD/work/one-stage" MGT_HB_NAME="MGT Wine (debug) 11.22"
MGT_HB_FEX="$PWD/out/fex-one" MGT_HB_MSYNC=true scripts/build-wine-hb.sh` -> `work/one-stage/out/wine` (Highball's FEX, our signed loader; `base-1122`, `work/hb-stage`,
`out/wine`, `out/xbox-pack` untouched). To rebuild the branch from these files: `git checkout -b one-1122 base-1122`,
`git am patches/wine-one/*.patch`.
Test: mgt-launcher `scripts/wine_fex_suite.py --wine debug` (then `--matrix main xbox debug`).

## wine-one-2 (2026-11-25, one-Wine plan step 3)
The series of wine-one plus: our names for Highball's switches (MGT_* read first, HB_* as the fallback for one release); MGT_DONOTRUN in kernelbase; the arm64 loader link flags in configure (replaces the sed in build-wine-hb.sh).
