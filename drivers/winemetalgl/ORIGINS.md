# Patch origins: WineMetalGL

Patches for WineMetalGL (https://github.com/metalsharp/WineMetalGL, tag winemetalgl-4.8.1, commit df38fae), OpenGL on Metal. Each patch keeps the licence shown; WineMetalGL is LGPL-3.0-or-later.

## `patches/`

| Patch | Origin | Licence |
|---|---|---|
| `0001-core-buffer-object-extensions-in-core-contexts.patch` | MGT Launcher | LGPL-3.0-or-later |
| `0002-build-extra-compiler-flags-for-the-Wine-module.patch` | MGT Launcher | LGPL-3.0-or-later |
| `0003-wine-the-scale-follows-the-display-named-for-the-program.patch` | MGT Launcher | LGPL-3.0-or-later |
| `0004-wine-on-a-virtual-desktop-the-scale-is-the-window-s-own.patch` | MGT Launcher | LGPL-3.0-or-later |
| `0005-wine-the-Metal-HUD-names-the-driver.patch` | MGT Launcher | LGPL-3.0-or-later |

Gone with 4.8.1 (2026-12-15): `0003-the-Wine-module-is-never-unloaded.patch`; upstream keeps its Wine module loaded
itself since 4.5.2, and the unload test passes without it.
