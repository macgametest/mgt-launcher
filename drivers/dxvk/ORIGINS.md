# Patch origins: DXVK and its KosmicKrisp

Patches for MetalSharp's DXVK-MacOS (tag v3.1.1-macos.3, commit a7ed93c) and for the KosmicKrisp build used only with it (Mesa 26.3.1). Each patch keeps the licence shown: DXVK is zlib, its dxbc-spirv subproject MIT, Mesa MIT.

Sources named below:

- DXVK-MacOS (MetalSharp): https://github.com/metalsharp/DXVK-MacOS

`kosmickrisp/not-ported-26.3/` is not applied by the build.

## `patches/`

| Patch | Origin | Licence |
|---|---|---|
| `0001-KosmicKrisp-and-unmapped-memory.patch` | MGT Launcher | zlib |

## `patches-dxvk-macos/`

| Patch | Origin | Licence |
|---|---|---|
| `dxbc-spirv-moltenvk.patch` | MetalSharp (DXVK-MacOS, its patches/dxbc-spirv-moltenvk.patch at v3.1.1-macos.3, copied as is) | MIT (as dxbc-spirv) |

## `kosmickrisp/patches/`

| Patch | Origin | Licence |
|---|---|---|
| `0001-advertise-fillModeNonSolid.patch` | MGT Launcher | MIT |
| `0002-timestamp-pools-in-several-counter-heaps.patch` | MGT Launcher | MIT |

## `kosmickrisp/not-ported-26.3/`

| Patch | Origin | Licence |
|---|---|---|
| `0002-command-buffer-stats.patch` | MGT Launcher (not applied) | MIT |
| `0003-share-one-command-buffer-across-encoders.patch` | MGT Launcher (not applied) | MIT |
