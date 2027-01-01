# Battle.net's own Wine

The one Wine with five files changed (eight Wine patches and the trial FEX) (only for Battle.net's Wine; Battle.net's own programs are 32-bit, the games
it starts, such as Diablo II: Resurrected and Diablo IV, 64-bit):

| Patch | File | What |
|---|---|---|
| 0001 | `ntdll.so` | settings per program, from `mgt-programs.conf` in the setup (Rockstar's, a link) |
| 0002 | 32-bit `kernelbase.dll` | `VirtualProtect` reports an old `PAGE_WRITECOPY` as `PAGE_READWRITE` (wine-staging ntdll-WRITECOPY 0010 and 0011). Without it the sign-in page's Chromium renderer stops at `libcef+0x16d00e1` and restarts in a loop (WineHQ 56486, 59631, 59839) |
| 0003 | 32-bit `kernelbase.dll` | the launcher table gives `Battle.net.exe` `--disable-gpu-compositing` too (as MetalSharp 0190); without it the sign-in page is black |
| 0004 | `wineserver` | every file and folder reads back as full access (SYSTEM, Administrators, Users, Interactive, the owner, Everyone; inherited on folders). Wine keeps no file permissions, so Battle.net's Agent never saw the ones it set, marked each game non-playable ("Permissions check failure (2123)") and showed Update instead of Play. Nothing is stored or refused |
| 0005 | 64-bit `ntdll.dll` | the x64 half of the ARM64EC exception dispatcher passes `Wow64PrepareForException` the exception record where the dispatcher keeps it (after the xcontext, 0x670), not 0x1a0 bytes below it (a plain CONTEXT's 0x4d0, from before Wine 11.22's xstate change). Blizzard's protected loader (D2R, Diablo IV) hooks it and stops with an int3. A trial here first; meant for the one Wine and upstream |
| 0007 | `ntdll.so` | the emulator's code buffers stay MAP_JIT when `MGT_FEX_PROTECTED_CODE=0` (only the code checks and the direct continue follow the switch); without it each page FEX writes code into flips between writable and executable, a fault each way through one lock. Goes with FEX trial 0002 (`runtime/fex/trial`, `fex-bnet`). A trial |
| 0008 | `ntdll.so` | Rockstar's 0005, unchanged: the store launcher's alerts on watched registry keys (`mgt-watch.conf` → `mgt-alerts`) and the debug store trace, so Battle.net's tiles come and go while it is open (profile `watch`) |
| 0009 | `ntdll.so`, `wineserver` | Rockstar's 0007, unchanged: a watched game entry is saved to disk within seconds |
| 0011 | 64-bit `ntdll.dll` | the wait queue's lock (`RtlWaitOnAddress`, `RtlWakeAddress*`) spins on a plain read and tries the exchange only when the lock reads free; the release is one store. On ARM64 the old form's exchanges are load-exclusive loops, so many waiters could keep the holder's release failing (D2R: a dozen worker threads busy in this lock). No new system call, unlike parked 0006. Wine main has the old form. A trial |

**Its own FEX is gone (2026-12-17):** the FEX patches this pack carried are in the one FEX (`runtime/fex/patches/mgt`, 0025 to 0045),
with their defaults behind `MGT_BATTLENET_WINE=1`. The pack itself is neither built nor in the app since debug 850: the one Wine's
patches 0106 to 0117 took its place.

0002, 0003 and 0004 are not in the one Wine on purpose: 0002 and 0004 are not exact Windows behaviour and could change
what protected games see; nothing else needs them. Built with `runtime/wines/build-pack.sh battlenet` (no longer from Rockstar's
pack: it has files Rockstar's has not), after every build of the one Wine. Debug and release builds carry it (since 2026-12-14).

`parked/0006` (`RtlWaitOnAddress`'s lock yields after a short spin): D2R no longer started with it (2026-12-05); not built.
