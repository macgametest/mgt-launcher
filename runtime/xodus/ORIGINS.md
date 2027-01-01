# Patch origins: Xodus

Patches for Xodus (https://github.com/icex/xodus, revision 9e7ef3d), the Xbox sign-in and launch tools. 0001 and 0002 were written on revision a4f9d5c (their first line says so) and apply unchanged on 9e7ef3d (2026-12-19). Each patch keeps the licence shown; Xodus is GPL-3.0, like MetalHorizon, whose RAM-disk fix 0001 carries.

Sources named below:

- MetalHorizon (MetalHorizon-FH6-Mac-Launcher), GPL-3.0: https://github.com/alexandreunitypro/MetalHorizon-FH6-Mac-Launcher

## `patches/`

| Patch | Origin | Licence |
|---|---|---|
| `0001-macos-ram-disk-and-sign-in-bridge.patch` | MetalHorizon (its xodus-cli 0001: the macOS RAM-disk fix in run.rs) and MGT Launcher (the sign-in bridge change in webview.rs) | GPL-3.0 |
| `0002-ram-disk-minimum-size.patch` | MGT Launcher (changes the RAM-disk code of MetalHorizon's part of 0001) | GPL-3.0 |
| `0003-title-sign-in-retries.patch` | MGT Launcher (on the sign-in cache of xodus-service, xml.rs) | GPL-3.0 |
| `0004-one-download-queue.patch` | MGT Launcher (on the download plan of xodus-cli, download_plan.rs, and its tests) | GPL-3.0 |
