// Kiln: DLSS frame generation on MetalFX. Kiln's NGX core (ngx/nvngx.c) hands over each evaluation of NVIDIA's
// Streamline plugin (sl.dlss_g, the game's own) as an IdmMfgRequest (mfx.h), the way DLSS goes (metalfx.m); the frame
// half way between the one before and this one is made by MetalFX's frame interpolator on the game's command buffer.
// macOS 27: the interpolator keeps the frame before by itself, and takes the camera and the part of depth and motion a
// frame fills. Streamline shows the frames and paces them.
// On Metal 4 MetalFX's Metal 4 interpolator (made with a Metal 4 compiler, encoded on the
// Metal 4 command buffer), ordered by the order fence as the upscaler (metalfx.m).
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#include <stdlib.h>
#include <string.h>
#include "idm.h"
#include "mfx.h"

id<MTLTexture> view_tex(uint64_t v);                                // metalfx.m
id<MTLTexture> new_tex(id<MTLTexture> like, MTLTextureUsage usage);

typedef struct Fg {
    void *obj;              // id<MTLFXFrameInterpolator>, or id<MTL4FXFrameInterpolator> on Metal 4
    MTLPixelFormat cf, df, mf, of, uf;
    uint32_t w, h, ow, oh;
    void *tmp;              // id<MTLTexture>: its output when the game's lacks the usage
    uint64_t made, frames;
    bool failed;
} Fg;

void *idm_fg_new(void) {
    if (@available(macOS 27.0, *)) {
        id<MTLDevice> dv = RN_OBJ(id<MTLDevice>, rn_gpu.mtl);
        if (rn_m4 ? [MTLFXFrameInterpolatorDescriptor supportsMetal4FX:dv] : [MTLFXFrameInterpolatorDescriptor supportsDevice:dv]) {
            IDM_LOG("frame generation: made (MetalFX's frame interpolator%s)\n", rn_m4 ? ", Metal 4" : "");
            return calloc(1, sizeof(Fg));
        }
    }
    IDM_LOG("frame generation: not on this Mac (it needs macOS 27 and MetalFX's frame interpolator)\n");
    return NULL;
}
static void drop(Fg *g) {   // may still be in flight
    if (g->obj) rn_defer_release(g->obj);
    if (g->tmp) rn_defer_retire(g->tmp);
    g->obj = g->tmp = NULL;
}
void idm_fg_free(void *p) {
    Fg *g = p; if (!g) return;
    IDM_LOG("frame generation: released after %llu frames made of %llu\n", (unsigned long long)g->made, (unsigned long long)g->frames);
    drop(g); free(g);
}
static void copy(RnCmd *cmd, id<MTLTexture> from, id<MTLTexture> to) {
    if (from.width != to.width || from.height != to.height || from.pixelFormat != to.pixelFormat) {
        IDM_ONCE(8, "frame generation: a copy %lux%lu format %lu to %lux%lu format %lu is not possible\n", (unsigned long)from.width, (unsigned long)from.height,
                 (unsigned long)from.pixelFormat, (unsigned long)to.width, (unsigned long)to.height, (unsigned long)to.pixelFormat);
        return;
    }
    id<MTL4ComputeCommandEncoder> b = (__bridge_transfer id<MTL4ComputeCommandEncoder>)rn_cb_encoder(cmd->mtl, RN_ENC_BLIT, nil, NULL);
    rn_order_begin((__bridge void *)b, RN_ENC_BLIT);
    [b copyFromTexture:from toTexture:to];
    rn_order_end((__bridge void *)b, RN_ENC_BLIT);
    [b endEncoding];
}
void idm_fg_launch(IdmCmd *ic, void *p, const IdmMfgRequest *q) {
    RnCmd *cmd = &ic->rn; Fg *g = p;
    if (!q || q->magic != IDM_MFG_MAGIC || q->size != sizeof *q) { IDM_ONCE(4, "frame generation: a launch that is not ours, ignored\n"); return; }
    if (!cmd->mtl || ic->pass) { IDM_ONCE(4, "frame generation: a launch outside a recording or inside a render pass, ignored\n"); return; }
    if (@available(macOS 27.0, *)) @autoreleasepool {
        rn_enc_end(cmd);
        id<MTLTexture> back = view_tex(q->backbuffer), clean = view_tex(q->hudless), depth = view_tex(q->depth), mv = view_tex(q->motion);
        id<MTLTexture> out = view_tex(q->interpolated), real = view_tex(q->real);
        g->frames++;
        if (q->interpolate && back && depth && mv && out && !g->failed) {
            if (clean && (clean.width != back.width || clean.height != back.height)) clean = nil;
            id<MTLTexture> color = clean ?: back, ui = clean && clean != back ? back : nil;
            uint32_t w = (uint32_t)MIN(depth.width, mv.width), h = (uint32_t)MIN(depth.height, mv.height);
            if (g->obj && (g->cf != color.pixelFormat || g->df != depth.pixelFormat || g->mf != mv.pixelFormat || g->of != out.pixelFormat ||
                           g->uf != (ui ? ui.pixelFormat : MTLPixelFormatInvalid) || g->w != w || g->h != h || g->ow != out.width || g->oh != out.height)) drop(g);
            bool fresh = !g->obj;
            if (fresh) {
                MTLFXFrameInterpolatorDescriptor *d = [MTLFXFrameInterpolatorDescriptor new];
                d.colorTextureFormat = color.pixelFormat; d.outputTextureFormat = out.pixelFormat;
                d.depthTextureFormat = depth.pixelFormat; d.motionTextureFormat = mv.pixelFormat;
                if (ui) d.uiTextureFormat = ui.pixelFormat;
                d.inputWidth = w; d.inputHeight = h; d.outputWidth = out.width; d.outputHeight = out.height;
                d.requiresPrevColorTexture = NO;
                id<MTLFXFrameInterpolatorBase> n = nil;
                static id<MTL4Compiler> compiler;   // (Metal 4: the interpolator's pipelines are built with it)
                if (rn_m4 && !compiler) compiler = [color.device newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:nil];
                @try { n = rn_m4 ? (id<MTLFXFrameInterpolatorBase>)(compiler ? [d newFrameInterpolatorWithDevice:color.device compiler:compiler] : nil)
                                 : (id<MTLFXFrameInterpolatorBase>)[d newFrameInterpolatorWithDevice:color.device]; } @catch (NSException *e) { IDM_LOG("frame generation: %s\n", e.reason.UTF8String); }
                IDM_LOG("frame generation: interpolator %ux%u -> %lux%lu %s (color %lu depth %lu motion %lu output %lu, with UI %s)\n", w, h, (unsigned long)out.width,
                        (unsigned long)out.height, n ? "made" : "REFUSED", (unsigned long)color.pixelFormat, (unsigned long)depth.pixelFormat, (unsigned long)mv.pixelFormat,
                        (unsigned long)out.pixelFormat, ui ? "taken from the shown frame" : "not told apart");
                if (!n) g->failed = true;
                else {
                    g->obj = (void *)CFBridgingRetain(n);
                    g->cf = color.pixelFormat; g->df = depth.pixelFormat; g->mf = mv.pixelFormat; g->of = out.pixelFormat; g->uf = ui ? ui.pixelFormat : MTLPixelFormatInvalid;
                    g->w = w; g->h = h; g->ow = (uint32_t)out.width; g->oh = (uint32_t)out.height;
                }
            }
            if (g->obj) {
                id<MTLFXFrameInterpolatorBase> s = (__bridge id<MTLFXFrameInterpolatorBase>)g->obj;
                bool fits = (out.usage & s.outputTextureUsage) == s.outputTextureUsage;
                if (!fits && !g->tmp) g->tmp = (void *)CFBridgingRetain(new_tex(out, s.outputTextureUsage | MTLTextureUsageShaderRead));
                id<MTLTexture> dst = fits ? out : (__bridge id<MTLTexture>)g->tmp;
                s.colorTexture = color; s.depthTexture = depth; s.motionTexture = mv; s.outputTexture = dst;
                s.uiTexture = ui; s.uiTextureComposited = ui != nil;
                // (the part a frame fills: all of it is the interpolator's size. A 0 would leave the motion out)
                s.contentWidth = q->content_w && q->content_w <= w ? q->content_w : w; s.contentHeight = q->content_h && q->content_h <= h ? q->content_h : h;
                s.motionContentOffsetX = q->motion_x; s.motionContentOffsetY = q->motion_y; s.depthContentOffsetX = q->depth_x; s.depthContentOffsetY = q->depth_y;
                s.motionVectorScaleX = q->mv_scale_x; s.motionVectorScaleY = q->mv_scale_y;
                s.jitterOffsetX = q->jitter_x; s.jitterOffsetY = q->jitter_y;
                s.deltaTime = q->delta; s.nearPlane = q->near_plane; s.farPlane = q->far_plane; s.fieldOfView = q->fov; s.aspectRatio = q->aspect;
                simd_float4x4 wv = matrix_identity_float4x4, vc = matrix_identity_float4x4;   // (both identity: none given)
                if (q->has_camera) { memcpy(&wv, q->world_to_view, sizeof wv); memcpy(&vc, q->view_to_clip, sizeof vc); }
                s.worldToViewMatrix = wv; s.viewToClipMatrix = vc;
                s.depthReversed = q->depth_reversed != 0;
                s.shouldResetHistory = q->reset != 0 || fresh;
                if (idm_stream) idm_order_join(cmd->mtl);   // (a second-family command buffer: both orders together before and after)
                s.fence = (__bridge id<MTLFence>)rn_order_fence_obj();
                if (rn_m4) [(id<MTL4FXFrameInterpolator>)s encodeToCommandBuffer:(__bridge id<MTL4CommandBuffer>)rn_cb_mtl4(cmd->mtl)];
                else [(id<MTLFXFrameInterpolator>)s encodeToCommandBuffer:(__bridge id<MTLCommandBuffer>)cmd->mtl];
                if (idm_stream) idm_order_join(cmd->mtl);
                if (!fits) copy(cmd, dst, out);
                g->made++; idm_try_made();
            }
        } else if (out && back && out != back) copy(cmd, back, out);   // (nothing made: the shown frame, never an old one)
        if (real && back && real != back) copy(cmd, back, real);
    }
}
