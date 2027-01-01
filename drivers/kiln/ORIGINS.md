# Kiln: where its parts come from

Kiln is a Vulkan driver on Metal 4 for id Tech's Vulkan games under Wine. It is built from three sources, kept
unchanged in `sources/` at the commits `common.sh` names, one file of a fourth (copied into `src/`), and our own code.

| Part | Origin | Licence | Used as |
|---|---|---|---|
| `src/render/` of DOOM Eternal Recomp | [NightSightProductions/DOOM-Eternal-Recomp](https://github.com/NightSightProductions/DOOM-Eternal-Recomp), commit `ee26950b3c` | MIT (`LICENSE-DOOM-Eternal-Recomp.txt` beside the library) | Nine files compiled as they are, plus `patches/0001-renderer-under-wine.patch`, `patches/0002-fixed-driver-ids.patch`, `patches/0003-defer-hook-and-rt-text.patch` and `patches/0004-ray-tracing.patch`: `rn_device`, `rn_resource`, `rn_descriptor`, `rn_image`, `rn_format`, `rn_mtl`, `rn_query`, `rn_copy`, `rn_rt` (ray tracing: buffer device addresses, acceleration structures, pipelines, the trace; 0004 makes its kernel per pipeline from our run-time conversion). Nothing from the recompiled game (`gen/`, the `framework` submodule) is fetched or used |
| `runtime/spvfix.c` of Recomp-Framework | [NightSightProductions/Recomp-Framework](https://github.com/NightSightProductions/Recomp-Framework), commit `c9854e39` | MIT (the notice is at the top of `src/spvfix.c`) | `src/spvfix.c`, unchanged below its licence: a plain store beside atomics on the same buffer becomes atomic (id Tech 6's particle counter reset) |
| SPIRV-Cross | [KhronosGroup/SPIRV-Cross](https://github.com/KhronosGroup/SPIRV-Cross), tag `vulkan-sdk-1.4.363.0` | Apache 2.0 (`LICENSE-SPIRV-Cross.txt`) | Core, GLSL and MSL compiled into the library, unchanged |
| Vulkan headers | [KhronosGroup/Vulkan-Headers](https://github.com/KhronosGroup/Vulkan-Headers), tag `vulkan-sdk-1.4.363.0` | Apache 2.0 / MIT (`LICENSE-Vulkan-Headers.md`) | Headers only, at build time |
| NVIDIA's NVAPI headers | [NVIDIA/nvapi](https://github.com/NVIDIA/nvapi), R570, as Mullion's source keeps them (`sources/mullion/external/nvapi`) | MIT (`nvext/LICENSE-NVAPI.txt`) | `nvapi.h` and `nvapi_interface.h` at build time (`ngx/nvapi.c`): the ids, structures and names |
| `ngx/` | ours | the project's | DLSS (`build-ngx.sh`): our NGX core (`nvngx.c`; NGX's Vulkan functions and its parameter object, in the method order DOOM Eternal's own NGX shows, read from DOOM Eternal Recomp's `src/render/rn_metalfx.m` and `tools/native.txt`; the quality modes' scales are that file's), signed with our NGX certificate; our NVAPI (`nvapi.c`) |
| `src/` | ours | the project's | The loader interface and instance / device functions (`icd.m`), command recording, render passes, draws, copies and clears (`cmd.m`), pipelines (`pipeline.m`), the shader conversion (`convert.cpp`, `shader.m`), the queue and swap chain (`swap.m`), the fence watch (`fencewatch.m`, IDM_LOG=1) |

Parts of ours follow the renderer's files that are not compiled, and say so where they do: `cmd.m` (rn_draw.m's
argument buffer encoding, rn_pass.m's lazy render passes, rn_debug.m's encoder order), `pipeline.m` (rn_pipeline.m's
graphics and compute pipelines), `convert.cpp` (the conversion of `tools/shaders.py`; `convcache.cpp` keeps what it converted, under the id in `CONVERTER_ID`), `swap.m` (rn_frame.m's present), `dump.m` (rn_debug.m's frame dump: its PNG writer, saved formats and depth picture).
`upload.m` holds three pieces of rn_upload.m and rn_frame.m as they are.
`rtconv.cpp` ports two of the renderer's tools to run time: `tools/rt_shaders.py` (the SPIR-V rewrite of ray tracing
stages for SPIRV-Cross) and `tools/rt_glue.py` (the Metal glue: the modules, the trace and the kernel; its texts
copied). `rtprog.m` builds one kernel per ray tracing pipeline from them in the background; `rtapi.m` is the loader
interface of rn_rt.m's functions (`IDM_RT=1`, Apple GPU family 9 or later).
`metalfx.m` (DLSS on MetalFX, behind NVIDIA's VK_NVX_binary_import with our marker module) is rn_metalfx.m's scaler,
its formats and sizes, the copy for an output MetalFX cannot write and the sharpening pass (AMD FidelityFX RCAS, MIT),
there fed by the recompiled game's NGX calls, here by our core's request (`src/mfx.h`).
`framegen.m` (DLSS frame generation, asked for by NVIDIA's Streamline plugin through our NGX core) is ours: MetalFX's
frame interpolator makes the frame between two on the game's command buffer (macOS 27).
Since the version on Metal 4 (patches 0025 to 0031), these follow DOOM: The Dark Ages Recomp (NightSightProductions, MIT) and say
so where they do: the guards of indirect draws, empty descriptor slots and shader sources (`cmd.m`, `shader.m`, `guardmsl.c`), the
min/max sampler probe (`icd.m`), the present's own queue, and full builds in a chain of updates.
`hudline.m` (the line on the Metal HUD) is ours; that the HUD's label interface exists and how it is called is known from
DXMT's source (LGPL 2.1), none of whose code is here.
