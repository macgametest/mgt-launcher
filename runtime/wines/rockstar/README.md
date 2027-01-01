# wine-rockstar: patches only the Wine copy `Debug Wine (Rockstar)` carries

On top of the one Wine (`patches/wine` + `wine-one*`), for the copy the Rockstar Games Launcher runs on.

| Patch | What | Test |
|---|---|---|
| 0001 | ntdll (host side): when a Windows program is created, settings for it are read from `<setup>/mgt-programs.conf` (a section per Mac folder or program, `NAME=value`, `-NAME`; the longest match wins) and applied to both sides of its environment. Without the file nothing changes. | without a game |
| 0002 | winemac (Windows side, `winemac.drv`, 64- and 32-bit): Quit from the Mac's menu bar ends the whole session of a store launcher (`wineboot --end-session`) when the launcher's profile sets `MGT_QUIT_ENDS_SESSION=1`; without the variable nothing changes. Originals beside the libraries as `winemac.drv.orig`. | without a game |
| 0003 | winemac (host side, `winemac.so`): ActivateKeyboardLayout posts the IME open state only when it changed; a non-IME layout is remembered as active (with patch 1025), so asking again stops early. GTA V Enhanced's worker thread flooded its own queue (~79,000 posts a second). A candidate for every Wine; built and installed like 0001 (`winemac.so.orig` kept) | mgt-launcher suite `kblayout`, `keynames` |
| 0004 | win32u (host side, `win32u.so`): with `MGT_KEEP_MINIMIZED=1` (MGT Launcher gives it to a store launcher's own programs) and the file `mgt-keep-minimized` in the setup (the tab's switch "Minimize launcher for games"; checked at each restore command, so a change applies at once), a minimized window is restored by `WM_SYSCOMMAND SC_RESTORE` only when the Mac asks (a Dock click, delivered by the driver); a program's sent or posted SC_RESTORE leaves it minimized. ShowWindow and minimizing unchanged. Rockstar's Launcher.exe sends SC_RESTORE to its minimized main window at every game start and end (traced 2026-11-28). Built in the clone with `MACOSX_DEPLOYMENT_TARGET=15.0` (`make -o dlls/ntdll/ntdll.so -o dlls/ntdll/unix/version.o dlls/win32u/win32u.so`), then strip -S, rpath, signed; `win32u.so.orig` kept | without a game |
| 0005 | ntdll (host side): with `<setup>/mgt-watch.conf` (registry keys, Wine's kernel names, one per line), creating a key under one, setting or deleting a value there or deleting such a key appends a line to `<setup>/mgt-alerts` (emptied past 64 KiB), which the app watches. With `MGT_STORE_TRACE=<file>` (debug): those values, files created/overwritten/renamed/deleted under `MGT_STORE_TRACE_FOLDERS`, files opened under `MGT_STORE_TRACE_OPENS` ('|' between folders), folder listings (not Windows', not users'), each program's start (secret-looking arguments blanked) and exit. Linked into Ubisoft's and the EA app's packs (off there without the file and the variable). | a game-free test program |
| 0006 | ntdll (host side, on 0001): a program whose file name is in `MGT_PROGRAM_ARGUMENTS_FOR` (`;` between names) gets `MGT_PROGRAM_ARGUMENTS` appended to its command line, once, whoever started it; both come from its game's section of `mgt-programs.conf`. So a store launcher's game gets the tile's arguments though the launcher restarts it. Linked into Ubisoft's and the EA app's packs. | a game-free test program |
| 0007 | ntdll and wineserver (on 0005): a `save <key>` line in `mgt-watch.conf` makes a change there ask the server to write the registry soon (`NtFlushKey`); the server's `flush_key` moves its periodic save (every 30 s) to a second later, at most once every 10 s, writing only modified branches (Windows writes a flushed hive to disk). A launcher's new game entries reach the app within seconds. The pack carries its own `wineserver`; Ubisoft's and the EA app's take both files |

It was built and installed as one library, `ntdll.so`, in a clone of the stage. The app writes the file:
`app/engine/launch.py` (`write_program_settings`; the "Store launchers" comment there gives the format).

**Re-make the Rockstar Wine with `scripts/make-rockstar-wine.sh`** (`build`: applies this folder in order to the build
copy and builds the five libraries; `build --new-base <stage> --clone <folder>` after a Debug Wine update; `install`:
the Debug Wine + those libraries, the one before moved aside).
Proved 2026-11-28: a fresh copy of `work/one-stage-2` gives the installed code (only build ids, build times and the
minimum macOS differ); the tests of 0001-0004 pass on its install (group C: only the known `skipped32` fails).

A rebuild of the Rockstar Wine must apply this folder; the installed original is kept beside the library as `ntdll.so.orig`.
