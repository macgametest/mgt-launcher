# MGT Orbit: where its parts come from

MGT Kiln (`drivers/kiln`, its ORIGINS.md names every source and licence) with what Kitten Space Agency needs. A driver of its
own: only that game's profile uses it, and MGT Kiln's other games never see its changes.

| Part | Origin | Licence |
|---|---|---|
| `kiln-src.patch` | ours: changes to `drivers/kiln/src` | the project's |
| `renderer-patches/` | ours: changes to DOOM Eternal Recomp's renderer, after MGT Kiln's own patches | the project's (the renderer: MIT) |
| `src/tess.m`, `tess_cmd.h`, `tess_msl.h` | ours: tessellation as compute steps (Metal 4 draws no patches); the way edges are divided follows the Vulkan specification's text | the project's |
| `src/detroit.m`, `src/secondary.m` | ours: Vulkan functions id Tech games do not use, secondary command buffers | the project's |
| `src/ksa.m` | ours; the functions, their arguments and `KsaFrameStats` are the interface of the [Kitten Space Agency Mac port](https://github.com/renancamm/ksa-macos-port) (v6067.1, commit 7fb19cd, `src/game/driver/exports.h`) | the project's; the interface: MIT (`LICENSE-ksa-macos-port.txt` beside the library) |
| `src/ksafx.m`, `src/ksafx_msl.h` | MetalFX for the add-on: the structs, the motion kernel and the order of the work are the port's (`src/game/driver/presentation/upscale.mm`), the encoding is ours | MIT (the port's) and the project's |
| `src/ksafg.m`, `src/ksafg_msl.h`, `src/ksafx.h` | frame generation: the shaders and the way the made frame is finished are the port's (`src/game/driver/presentation/interpolate.mm`), the encoding, order, timing and showing are ours | MIT (the port's) and the project's |
| `addon/*.cs` | ours: how the add-on starts, its settings, levels and tab, and its benchmark (`Benchmark.cs`; the scenes over the sea, the clouds and the forest start at places of the port's). The way into the game's settings window, the drawing of a row's levels and the numbers of Low, Medium and Light follow the port's tab (`src/game/hooks/tab/`, `src/shared/settings/TabPresets.cs`) | the project's; what follows the port: MIT |
| `addon/port/*.cs` | the port's changes to the game that MGT Orbit uses (MetalFX's way into the game, fixes, speed-ups) and, for our benchmark, how it makes a fresh world and places the camera (`BenchmarkWorld.cs`), each with its file named at its top, kept and changed here by us | MIT (`addon/LICENSE-ksa-macos-port.txt`) |
| `addon/shader-edits/` | the port's as they are: `light-clusters`, `cloud-edges`, `upscale`, `window-size` and the speed-ups in `optimizations/` (`cloud-noise`, `empty-cloud-space`, `far-terrain`, `terrain-cache`, `unlit-shadows`); `ocean-refraction` is our version for KSA 6121 | MIT; ours: the project's |
| `bridge/` | ours: the Wine module between the add-on and the driver; the names and arguments of the driver's functions are the port's | the project's |
| `0Harmony.dll` (added by `build-addon.sh`) | [Harmony](https://github.com/pardeike/Harmony) 2.4.3, the official package on nuget.org | MIT (`addon/LICENSE-Harmony.txt`) |

`build-addon.sh` builds the add-on from this folder alone: nothing of the port is downloaded or patched any more. The port's own driver and hooks, which MGT Launcher used until 2026-12-26 ("KSA Metal"), left this folder tree with MGT Orbit 1.0; their build scripts are in the history (`drivers/ksa-metal`).

`CONVERTER_ID`: this driver's shader converter differs from MGT Kiln's, so it has an id and a cache folder (`mgt-orbit`) of its own.
