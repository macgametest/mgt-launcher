// DLSS on MetalFX: what Kiln's NGX core (ngx/nvngx.c) hands the driver (metalfx.m) through NVIDIA's own
// Vulkan extension VK_NVX_binary_import, which Wine passes on as it is. The core makes a "CUDA module" whose data
// starts with IDM_MFX_MODULE and, per DLSS feature, a function named IDM_MFX_FUNCTION; each evaluation is a
// vkCmdCuLaunchKernelNVX of that function on the game's command buffer, with pParams[0] pointing at an IdmMfxRequest.
// The driver encodes MetalFX's temporal scaler there. Any other module (real CUDA code) is refused.
// Shared by the driver (macOS) and the core (Windows): fixed-size fields only.
#pragma once
#include <stdint.h>

#define IDM_MFX_MODULE "MGT-METALFX-1"
#define IDM_MFX_FUNCTION "temporal"
#define IDM_MFG_FUNCTION "interpolate"   // DLSS frame generation: a frame between two, by MetalFX's frame interpolator (framegen.m)
#define IDM_MFG_MAGIC 0x3147464du   // "MFG1"
#define IDM_MFX_MAGIC 0x3158464du   // "MFX1"

typedef struct IdmMfxRequest {
    uint32_t magic, size;                                 // IDM_MFX_MAGIC, sizeof (IdmMfxRequest)
    uint64_t color, depth, motion, output, exposure;      // VkImageView (exposure: 0 for none)
    uint32_t in_w, in_h, out_w, out_h;                    // the feature's sizes (CreateFeature's Width/Height/OutWidth/OutHeight)
    uint32_t content_w, content_h;                        // DLSS.Render.Subrect.Dimensions (0: the whole color image)
    float jitter_x, jitter_y;                             // Jitter.Offset (pixels)
    float mv_scale_x, mv_scale_y;                         // MV.Scale
    float sharpness;                                      // Sharpness (-1..1; MetalFX's sharpening pass uses 0..1)
    float pre_exposure;                                   // DLSS.Pre.Exposure (0: 1)
    uint32_t create_flags;                                // DLSS.Feature.Create.Flags (8: depth inverted, 64: auto exposure)
    uint32_t reset;                                       // Reset
} IdmMfxRequest;

typedef struct IdmMfgRequest {
    uint32_t magic, size;                                 // IDM_MFG_MAGIC, sizeof (IdmMfgRequest)
    uint64_t backbuffer, hudless, depth, motion;          // VkImageView: the frame to show, it without its UI (0: none given), depth, motion
    uint64_t interpolated, real;                          // VkImageView: the made frame, the copy of the backbuffer (0: not asked for)
    uint32_t interpolate, reset, depth_reversed, has_camera;
    uint32_t content_w, content_h;                        // the part of depth and motion the frame fills (0: all)
    uint32_t motion_x, motion_y, depth_x, depth_y;        // where that part starts
    float mv_scale_x, mv_scale_y, jitter_x, jitter_y;     // motion times the scale is in pixels
    float delta, near_plane, far_plane, fov, aspect;      // seconds since the frame before; the camera (fov: vertical, degrees)
    float world_to_view[16], view_to_clip[16];            // row vectors, row by row (has_camera)
    uint32_t pad;
} IdmMfgRequest;

#ifdef __cplusplus
static_assert(sizeof(IdmMfgRequest) == 264, "the layout both sides use");
#else
_Static_assert(sizeof(IdmMfgRequest) == 264, "the layout both sides use");
#endif
#ifdef __cplusplus
static_assert(sizeof(IdmMfxRequest) == 104, "the layout both sides use");
#else
_Static_assert(sizeof(IdmMfxRequest) == 104, "the layout both sides use");
#endif
