// Kitten Space Agency: MetalFX for the hooks' render scale. vkCmdUpscaleKSA scales the main view's image into one of
// the window's size, between the game's scene and its final composite; vkCmdUpscaleSnapshotKSA keeps the scene as it was
// before the translucent effects (0), before the bloom (1) and after it (2), for MetalFX's reactive mask. The calls, the
// struct, the motion step and the order of the work are the Mac port's (src/game/driver/presentation/upscale.mm, exports.h,
// MIT, see ORIGINS.md); the encoding is Kiln's: its order fence, Metal 4, its residency. Left out: dynamic resolution,
// the spatial scaler past the temporal one's largest scale (stretched instead). Frame generation: ksafg.m.
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#include <math.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include "ksafx.h"
#include "ksafx_msl.h"
#define KSA_EXPORT __attribute__((visibility("default")))

typedef struct KsaUpscaleInfo {
    uint64_t color, depth, output;                       // VkImage
    uint32_t in_w, in_h; float jitter_x, jitter_y;
    float ego_from_clip[16], prev[16], prev_object[16], prev_sky[16], prev_nearby[16], object_sphere[4], body_sphere[4];
    float fov, near_plane, far_plane, delta;
    uint32_t flags;                                      // 1: drop the history, 2: spatial only
    float exposure;
    uint64_t cloud_color, cloud_motion;
    uint32_t content_w, content_h;
} KsaUpscaleInfo;
_Static_assert(sizeof(KsaUpscaleInfo) == 440 && offsetof(KsaUpscaleInfo, ego_from_clip) == 40 && offsetof(KsaUpscaleInfo, fov) == 392 &&
               offsetof(KsaUpscaleInfo, cloud_color) == 416 && offsetof(KsaUpscaleInfo, content_w) == 432, "VkUpscaleInfoKSA has this layout");
typedef struct KsaMotion {                               // the kernel's Params
    float ego_from_clip[16], scene[16], object[16], sky[16], nearby[16], sphere[4], body[4], size[2], jitter[2], reactive_gain;
    uint32_t snapshots, clouds; float cloud_seen, last_jitter[2]; uint32_t history; float pad;
} KsaMotion;
_Static_assert(sizeof(KsaMotion) == 400, "the motion kernel's Params");

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static struct {
    id<MTLComputePipelineState> motion, view, stretch; bool failed;
    void *scaler;                                        // id<MTLFXTemporalScalerBase>, retained
    uint32_t in_w, in_h, out_w, out_h; MTLPixelFormat cf, df, of; bool refused;
    void *mv, *reactive, *last, *tmp, *exposure;         // id<MTLTexture>, retained
    float exposed; bool have_last; float last_jitter[2]; uint32_t last_w, last_h;
    void *snap[3]; void *snap_cb[3];                     // the snapshots and the command buffer each was taken on
    uint64_t runs;
    void *spatial, *spatial_tmp;                         // id<MTLFXSpatialScalerBase>, its output where the game's lacks the usage; retained
    uint32_t s_cw, s_ch, s_ow, s_oh; MTLPixelFormat s_cf, s_of;
} fx;

static id<MTLTexture> T(void *p) { return (__bridge id<MTLTexture>)p; }
void idm_ksa_retire(void **p) { if (*p) rn_defer_retire(*p); *p = NULL; }
bool idm_ksa_is_tex(void *p, id<MTLTexture> t) { return p && T(p).width == t.width && T(p).height == t.height && T(p).pixelFormat == t.pixelFormat; }
void *idm_ksa_tex(MTLPixelFormat f, NSUInteger w, NSUInteger h, MTLTextureUsage usage) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:w height:h mipmapped:NO];
    d.usage = usage; d.storageMode = MTLStorageModePrivate;
    if (rn_untracked()) d.hazardTrackingMode = MTLHazardTrackingModeUntracked;
    id<MTLTexture> t = [RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newTextureWithDescriptor:d];
    if (!t) return NULL;
    rn_resident((__bridge void *)t, true); rn_resident_commit();
    return (void *)CFBridgingRetain(t);
}
static id<MTLTexture> image_tex(uint64_t im) { return im ? RN_OBJ(id<MTLTexture>, ((RnImage *)(uintptr_t)im)->tex) : nil; }
static bool kernels(void) {
    if (fx.motion || fx.failed) return !fx.failed;
    NSError *e = nil; id<MTLDevice> d = RN_OBJ(id<MTLDevice>, rn_gpu.mtl);
    id<MTLLibrary> l = [d newLibraryWithSource:@(ksa_msl) options:nil error:&e];
    if (l) {
        fx.motion = [d newComputePipelineStateWithFunction:[l newFunctionWithName:@"motion"] error:&e];
        fx.view = [d newComputePipelineStateWithFunction:[l newFunctionWithName:@"debugView"] error:&e];
        fx.stretch = [d newComputePipelineStateWithFunction:[l newFunctionWithName:@"stretch"] error:&e];
    }
    fx.failed = !fx.motion || !fx.view || !fx.stretch;
    if (fx.failed) IDM_LOG("ksa: the motion step did not compile: %s\n", e.localizedDescription.UTF8String);
    return !fx.failed;
}
void idm_ksa_copy(RnCmd *cmd, id<MTLTexture> from, id<MTLTexture> to) {
    id<MTL4ComputeCommandEncoder> b = (__bridge_transfer id<MTL4ComputeCommandEncoder>)rn_cb_encoder(cmd->mtl, RN_ENC_BLIT, nil, NULL);
    rn_order_begin((__bridge void *)b, RN_ENC_BLIT);
    [b copyFromTexture:from toTexture:to];
    rn_order_end((__bridge void *)b, RN_ENC_BLIT);
    [b endEncoding];
}
void idm_ksa_run(RnCmd *cmd, id<MTLComputePipelineState> p, id<MTLTexture> const *tex, int n, const void *bytes, uint32_t len, NSUInteger w, NSUInteger h) {
    id<MTL4ComputeCommandEncoder> e = (__bridge_transfer id<MTL4ComputeCommandEncoder>)rn_cb_encoder(cmd->mtl, RN_ENC_COMPUTE, nil, NULL);
    rn_order_begin((__bridge void *)e, RN_ENC_COMPUTE);
    [e setComputePipelineState:p];
    for (int i = 0; i < n; i++) rn_bind_texture((__bridge void *)e, NULL, RN_COMP, tex[i], (uint32_t)i);
    rn_bind_bytes((__bridge void *)e, NULL, RN_COMP, bytes, len, 0);
    [e dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    rn_order_end((__bridge void *)e, RN_ENC_COMPUTE);
    [e endEncoding];
}
id<MTL4Compiler> idm_ksa_compiler(void) {
    static id<MTL4Compiler> c;
    if (rn_m4 && !c) c = [RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:nil];
    return c;
}
static id<MTLTexture> exposure_tex(float v) {
    if (!(v > 0) || !isfinite(v)) v = 1;
    if (fx.exposure && v == fx.exposed) return T(fx.exposure);
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR16Float width:1 height:1 mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead; d.storageMode = MTLStorageModeShared;
    id<MTLTexture> t = [RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newTextureWithDescriptor:d];
    __fp16 half = (__fp16)v; [t replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&half bytesPerRow:2];
    rn_resident((__bridge void *)t, true); rn_resident_commit();
    idm_ksa_retire(&fx.exposure); fx.exposure = (void *)CFBridgingRetain(t); fx.exposed = v;
    return t;
}
static bool scaler(uint32_t iw, uint32_t ih, id<MTLTexture> color, id<MTLTexture> depth, id<MTLTexture> out) {
    uint32_t ow = (uint32_t)out.width, oh = (uint32_t)out.height;
    if (fx.in_w == iw && fx.in_h == ih && fx.out_w == ow && fx.out_h == oh && fx.cf == color.pixelFormat && fx.df == depth.pixelFormat && fx.of == out.pixelFormat) return !fx.refused;
    if (fx.scaler) rn_defer_release(fx.scaler);
    fx.scaler = NULL; idm_ksa_retire(&fx.mv); idm_ksa_retire(&fx.reactive); idm_ksa_retire(&fx.tmp); fx.refused = false;
    fx.in_w = iw; fx.in_h = ih; fx.out_w = ow; fx.out_h = oh; fx.cf = color.pixelFormat; fx.df = depth.pixelFormat; fx.of = out.pixelFormat;
    MTLFXTemporalScalerDescriptor *d = [MTLFXTemporalScalerDescriptor new];
    d.colorTextureFormat = color.pixelFormat; d.depthTextureFormat = depth.pixelFormat; d.motionTextureFormat = MTLPixelFormatRG16Float; d.outputTextureFormat = out.pixelFormat;
    d.inputWidth = iw; d.inputHeight = ih; d.outputWidth = ow; d.outputHeight = oh;
    d.autoExposureEnabled = NO; d.requiresSynchronousInitialization = YES;
    d.reactiveMaskTextureEnabled = YES; d.reactiveMaskTextureFormat = MTLPixelFormatR8Unorm;
    id<MTLFXTemporalScalerBase> s = nil;
    @try { s = rn_m4 ? (id<MTLFXTemporalScalerBase>)[d newTemporalScalerWithDevice:color.device compiler:idm_ksa_compiler()] : (id<MTLFXTemporalScalerBase>)[d newTemporalScalerWithDevice:color.device]; }
    @catch (NSException *e) { IDM_LOG("ksa: scaler: %s\n", e.reason.UTF8String); }
    IDM_LOG("ksa: MetalFX temporal %ux%u -> %ux%u %s (color %lu depth %lu output %lu)\n", iw, ih, ow, oh, s ? "made" : "REFUSED, stretched",
            (unsigned long)fx.cf, (unsigned long)fx.df, (unsigned long)fx.of);
    if (s) {
        fx.scaler = (void *)CFBridgingRetain(s);
        fx.mv = idm_ksa_tex(MTLPixelFormatRG16Float, iw, ih, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | s.motionTextureUsage);
        fx.reactive = idm_ksa_tex(MTLPixelFormatR8Unorm, iw, ih, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
        if ((out.usage & s.outputTextureUsage) != s.outputTextureUsage) fx.tmp = idm_ksa_tex(out.pixelFormat, ow, oh, s.outputTextureUsage | MTLTextureUsageShaderRead);
    }
    fx.refused = !s;
    return s != nil;
}
// MetalFX's spatial scaler from the content's size to the output's; NULL when MetalFX makes none (the image is stretched then)
static void *spatial(uint32_t cw, uint32_t ch, id<MTLTexture> color, id<MTLTexture> out) {
    uint32_t ow = (uint32_t)out.width, oh = (uint32_t)out.height;
    if (fx.s_cw == cw && fx.s_ch == ch && fx.s_ow == ow && fx.s_oh == oh && fx.s_cf == color.pixelFormat && fx.s_of == out.pixelFormat) return fx.spatial;
    if (fx.spatial) rn_defer_release(fx.spatial);
    fx.spatial = NULL; idm_ksa_retire(&fx.spatial_tmp);
    fx.s_cw = cw; fx.s_ch = ch; fx.s_ow = ow; fx.s_oh = oh; fx.s_cf = color.pixelFormat; fx.s_of = out.pixelFormat;
    MTLFXSpatialScalerDescriptor *d = [MTLFXSpatialScalerDescriptor new];
    d.colorTextureFormat = color.pixelFormat; d.outputTextureFormat = out.pixelFormat;
    d.inputWidth = cw; d.inputHeight = ch; d.outputWidth = ow; d.outputHeight = oh;
    d.colorProcessingMode = MTLFXSpatialScalerColorProcessingModeHDR;   // (the scene before the game's tone mapping)
    id<MTLFXSpatialScalerBase> s = nil;
    @try { s = rn_m4 ? (id<MTLFXSpatialScalerBase>)[d newSpatialScalerWithDevice:color.device compiler:idm_ksa_compiler()] : (id<MTLFXSpatialScalerBase>)[d newSpatialScalerWithDevice:color.device]; }
    @catch (NSException *e) { IDM_LOG("ksa: spatial scaler: %s\n", e.reason.UTF8String); }
    IDM_LOG("ksa: MetalFX spatial %ux%u -> %ux%u %s\n", cw, ch, ow, oh, s ? "made" : "REFUSED, stretched");
    if (s) {
        fx.spatial = (void *)CFBridgingRetain(s);
        if ((out.usage & s.outputTextureUsage) != s.outputTextureUsage) fx.spatial_tmp = idm_ksa_tex(out.pixelFormat, ow, oh, s.outputTextureUsage | MTLTextureUsageShaderRead);
    }
    return fx.spatial;
}

KSA_EXPORT void vkCmdUpscaleKSA(VkCommandBuffer cb, const KsaUpscaleInfo *q) {
    IdmCmd *ic = (IdmCmd *)cb; if (!ic || !q) return;
    RnCmd *cmd = &ic->rn; IDM_STREAM(cb);
    if (!cmd->mtl || ic->pass) { IDM_ONCE(4, "ksa: an upscale outside a recording or inside a render pass, ignored\n"); return; }
    pthread_mutex_lock(&lock);
    @autoreleasepool {
        id<MTLTexture> color = image_tex(q->color), depth = image_tex(q->depth), out = image_tex(q->output);
        bool had = fx.have_last; fx.have_last = false;
        if (!color || !out || !kernels()) { IDM_ONCE(4, "ksa: an upscale without its images\n"); pthread_mutex_unlock(&lock); return; }
        uint32_t cw = q->content_w ? MIN(q->content_w, q->in_w) : q->in_w, ch = q->content_h ? MIN(q->content_h, q->in_h) : q->in_h;
        cw = MIN(cw, (uint32_t)color.width); ch = MIN(ch, (uint32_t)color.height);
        bool temporal = depth && !(q->flags & 2) && depth.width >= cw && depth.height >= ch && scaler(q->in_w, q->in_h, color, depth, out);
        rn_enc_end(cmd);
        if (!temporal && (q->flags & 2) && spatial(cw, ch, color, out)) {
            id<MTLFXSpatialScalerBase> s = (__bridge id<MTLFXSpatialScalerBase>)fx.spatial;
            id<MTLTexture> dst = fx.spatial_tmp ? T(fx.spatial_tmp) : out;
            s.colorTexture = color; s.outputTexture = dst; s.inputContentWidth = cw; s.inputContentHeight = ch;
            bool both = idm_stream != 0; if (both) idm_order_join(cmd->mtl);
            s.fence = (__bridge id<MTLFence>)rn_order_fence_obj();
            if (rn_m4) [(id<MTL4FXSpatialScaler>)s encodeToCommandBuffer:(__bridge id<MTL4CommandBuffer>)rn_cb_mtl4(cmd->mtl)];
            else [(id<MTLFXSpatialScaler>)s encodeToCommandBuffer:(__bridge id<MTLCommandBuffer>)cmd->mtl];
            if (both) idm_order_join(cmd->mtl);
            if (dst != out) idm_ksa_copy(cmd, dst, out);
            pthread_mutex_unlock(&lock); return;
        }
        if (!temporal) {
            float content[2] = {cw, ch}; id<MTLTexture> t[2] = {color, out};
            idm_ksa_run(cmd, fx.stretch, t, 2, content, sizeof content, out.width, out.height);
            pthread_mutex_unlock(&lock); return;
        }
        KsaMotion p = {0};
        memcpy(p.ego_from_clip, q->ego_from_clip, 64); memcpy(p.scene, q->prev, 64); memcpy(p.object, q->prev_object, 64); memcpy(p.sky, q->prev_sky, 64); memcpy(p.nearby, q->prev_nearby, 64);
        memcpy(p.sphere, q->object_sphere, 16); memcpy(p.body, q->body_sphere, 16);
        p.size[0] = cw; p.size[1] = ch; p.jitter[0] = q->jitter_x; p.jitter[1] = q->jitter_y;
        id<MTLTexture> snap[3];
        for (int i = 0; i < 3; i++) {
            bool taken = fx.snap_cb[i] == cmd->mtl && idm_ksa_is_tex(fx.snap[i], color);
            snap[i] = taken ? T(fx.snap[i]) : color; if (taken) p.snapshots |= 1u << i;
            fx.snap_cb[i] = NULL;
        }
        id<MTLTexture> cc = image_tex(q->cloud_color), cm = image_tex(q->cloud_motion);
        p.clouds = cc && cm && cc.width == color.width && cc.height == color.height && cm.width == color.width && cm.height == color.height;
        if (!idm_ksa_is_tex(fx.last, color)) { idm_ksa_retire(&fx.last); fx.last = idm_ksa_tex(color.pixelFormat, color.width, color.height, MTLTextureUsageShaderRead); had = false; }
        p.history = had && fx.last && fx.last_w == cw && fx.last_h == ch && !(q->flags & 1);
        p.reactive_gain = 2; p.cloud_seen = 0.05f; p.last_jitter[0] = fx.last_jitter[0]; p.last_jitter[1] = fx.last_jitter[1];
        id<MTLTexture> t[10] = {depth, T(fx.mv), color, snap[0], T(fx.reactive), snap[1], snap[2], p.clouds ? cc : color, p.clouds ? cm : color, p.history ? T(fx.last) : color};
        idm_ksa_run(cmd, fx.motion, t, 10, &p, sizeof p, cw, ch);
        if (fx.last && (p.clouds || q->object_sphere[3] > 0)) {   // this frame's image for the next one's choice of motion
            idm_ksa_copy(cmd, color, T(fx.last)); fx.have_last = true;
            fx.last_jitter[0] = q->jitter_x; fx.last_jitter[1] = q->jitter_y; fx.last_w = cw; fx.last_h = ch;
        }
        static int view = -1; if (view < 0) { const char *e = getenv("IDM_KSA_MOTION"); view = e && *e == '1'; }
        if (view) { id<MTLTexture> v[3] = {depth, T(fx.mv), out}; idm_ksa_run(cmd, fx.view, v, 3, &p, sizeof p, out.width, out.height); pthread_mutex_unlock(&lock); return; }
        id<MTLFXTemporalScalerBase> s = (__bridge id<MTLFXTemporalScalerBase>)fx.scaler;
        id<MTLTexture> dst = fx.tmp ? T(fx.tmp) : out;
        s.colorTexture = color; s.depthTexture = depth; s.motionTexture = T(fx.mv); s.outputTexture = dst;
        s.inputContentWidth = cw; s.inputContentHeight = ch;
        s.jitterOffsetX = q->jitter_x; s.jitterOffsetY = q->jitter_y; s.motionVectorScaleX = 1; s.motionVectorScaleY = 1;
        s.depthReversed = YES; s.reset = (q->flags & 1) != 0 || !fx.runs;
        s.reactiveMaskTexture = T(fx.reactive); s.exposureTexture = exposure_tex(q->exposure); s.preExposure = 1;
        bool both = idm_stream != 0; if (both) idm_order_join(cmd->mtl);
        s.fence = (__bridge id<MTLFence>)rn_order_fence_obj();
        if (rn_m4) [(id<MTL4FXTemporalScaler>)s encodeToCommandBuffer:(__bridge id<MTL4CommandBuffer>)rn_cb_mtl4(cmd->mtl)];
        else [(id<MTLFXTemporalScaler>)s encodeToCommandBuffer:(__bridge id<MTLCommandBuffer>)cmd->mtl];
        if (both) idm_order_join(cmd->mtl);
        if (dst != out) idm_ksa_copy(cmd, dst, out);
        KsaFgFrame f = {q->in_w, q->in_h, cw, ch, q->jitter_x, q->jitter_y, q->fov, q->near_plane, q->far_plane, q->delta, (q->flags & 1) != 0};
        idm_ksafg_take(cmd, depth, T(fx.mv), T(fx.reactive), &f);
        if (fx.runs++ % 600 == 0) IDM_LOG("ksa: upscale %llu: content %ux%u, jitter %.3f %.3f, exposure %.3f, snapshots %u, clouds %u, history %u, reset %u, own output %d\n",
                                          (unsigned long long)fx.runs, cw, ch, q->jitter_x, q->jitter_y, q->exposure, p.snapshots, p.clouds, p.history, q->flags & 1, dst == out);
    }
    pthread_mutex_unlock(&lock);
}
KSA_EXPORT void vkCmdUpscaleSnapshotKSA(VkCommandBuffer cb, uint64_t image, uint32_t stage) {
    IdmCmd *ic = (IdmCmd *)cb; if (!ic || stage > 2) return;
    RnCmd *cmd = &ic->rn; IDM_STREAM(cb);
    id<MTLTexture> src = image_tex(image);
    if (!src || !cmd->mtl || ic->pass) { IDM_ONCE(4, "ksa: a snapshot outside a recording or inside a render pass, ignored\n"); return; }
    pthread_mutex_lock(&lock);
    @autoreleasepool {
        if (!idm_ksa_is_tex(fx.snap[stage], src)) { idm_ksa_retire(&fx.snap[stage]); fx.snap[stage] = idm_ksa_tex(src.pixelFormat, src.width, src.height, MTLTextureUsageShaderRead); }
        if (fx.snap[stage]) { rn_enc_end(cmd); idm_ksa_copy(cmd, src, T(fx.snap[stage])); fx.snap_cb[stage] = cmd->mtl; }
    }
    pthread_mutex_unlock(&lock);
}
KSA_EXPORT float ksaMtlUpscaleMaxScale(void) { return [MTLFXTemporalScalerDescriptor supportedInputContentMaxScaleForDevice:RN_OBJ(id<MTLDevice>, rn_gpu.mtl)]; }
