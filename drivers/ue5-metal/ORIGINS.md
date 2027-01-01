# ue5-metal (trial): where its parts come from

ue5-metal is a trial Direct3D 12 driver for Unreal Engine 5 games under Wine, on Metal. Its code is our own; how it
drives Apple's shader converter follows SH2-Recomp's renderer, which is fetched pinned, and this file names each piece
when it is used.

| Part | Origin | Licence | Used as |
|---|---|---|---|
| SH2-Recomp | [NightSightProductions/SH2-Recomp](https://github.com/NightSightProductions/SH2-Recomp), commit `718fc0fd55` (`build.sh`, `sources/sh2-recomp`) | MIT (`LICENSE-SH2-Recomp.txt` beside the library) | Fetched only, without its `framework` submodule; nothing compiled from it. `mac/converter.m` follows the shape of `src/render/rn_shader.m` and `rn_pipeline.m` (one converter per thread, the reflection read after linking, dual-source blending as a function constant), written anew, nothing copied. Nothing from the recompiled game is fetched or used |
| Metal Shader Converter 4.0 beta 3 | Apple ([developer.apple.com/metal/shader-converter](https://developer.apple.com/metal/shader-converter/)), its pkg unpacked into `build/<target>/ue5-metal/msc`, not installed | headers: Apache 2.0 (`LICENSE-metal_irconverter-headers.txt` beside the library); the library: Apple's licence | `metal_irconverter.h` at build time; `libmetalirconverter.dylib` weak-linked and copied, as Apple signed it, beside `d3d12core.so` in the trial's out folder. The runtime header's descriptor and draw-argument layouts are followed in `mac/views.m` and `mac/replay.m`, not included. Debug-only until the owner decides its licence question |
| MinGW-w64 headers | llvm-mingw's (`build/toolchain/llvm-mingw`) | public domain / ZPL | `d3d12.h`, `dxgi*.h`, `d3d12sdklayers.h` at build time; `tools/gen_stubs.py` reads their method tables to generate `stubs.c` |
| `win/`, `mac/`, `shared/`, `tools/` | ours | the project's | The Windows half (`d3d12core.dll`: device, queues, fences, resources, descriptor heaps, views, command lists recorded into a stream, root signatures and their RTS0 serializer, pipelines, swap chains; `d3d12.dll` forwarding to it with Windows' ordinals 101 and 102; `dxgi.dll`), and the Mac half (`d3d12core.so`: Metal objects, the stream's replay, present into winemac.drv's Metal view) |

Read but not copied: Mullion's `winemetal` (how a Metal layer is had for a window through winemac.drv's
`macdrv_functions`, `src/winemetal/unix/winemetal_unix.c`); `mac/swapchain.m` declares that table's first ten entries
as our Wine publishes them (`runtime/wine/patches/mgt/0010-*`). Wine's `dlls/d3d12/d3d12.spec` for the two ordinals.

Microsoft's dxc 1.10.2611 (`downloads/dxc_2026_11_26.zip`, MIT / LLVM / Microsoft licences) compiles the trial's test
shaders to DXIL; it is not part of the driver.
