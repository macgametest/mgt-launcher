// Kiln: DLSS on MetalFX. Kiln's NGX core (ngx/nvngx.c) runs a game's DLSS evaluations through
// NVIDIA's VK_NVX_binary_import (mfx.h): a module made from our marker, a function per DLSS feature, and a launch per
// evaluation, whose request this file encodes as a MetalFX temporal scaler on the game's command buffer. Any other
// module is refused. Offered only with IDM_DLSS=1 (icd.m).
//
// The scaler, its formats and sizes, the copy when the game's output cannot be MetalFX's, and the sharpening pass for
// DLSS's sharpness slider (AMD FidelityFX RCAS, MIT) are DOOM Eternal Recomp's src/render/rn_metalfx.m (MIT), there
// fed by the recompiled game's NGX calls, here by the request.
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "idm.h"
#include "mfx.h"

extern bool rn_untracked(void);

typedef struct IdmCuModule { uint32_t ours; } IdmCuModule;
void *idm_fg_new(void); void idm_fg_free(void *g); void idm_fg_launch(IdmCmd *ic, void *g, const IdmMfgRequest *q);   // framegen.m
typedef struct IdmCuFunction {
    void *fg;               // frame generation's own state (then nothing below)
    __unsafe_unretained id<MTLFXTemporalScalerBase> scaler; void *scaler_obj;   // MTLFXTemporalScaler or MTL4FXTemporalScaler
    MTLPixelFormat cf, df, mf, of;
    uint32_t w, h, ow, oh, flags;
    bool autoexp;           // made with MetalFX's auto exposure
    void *tmp;              // id<MTLTexture>: MetalFX's output when the game's can't be (usage), or when sharpening
    void *sharp;            // id<MTLTexture>: the sharpening pass's output when the game's isn't shader-writable
    uint64_t evaluations;
} IdmCuFunction;

static bool supported(void) {
    static int s = -1;
    if (s < 0) s = [MTLFXTemporalScalerDescriptor supportsDevice:RN_OBJ(id<MTLDevice>, rn_gpu.mtl)];
    return s;
}

// ---------------- the NVX functions (VK_NVX_binary_import) ----------------
VkResult VKAPI_CALL idm_CreateCuModuleNVX(VkDevice d, const VkCuModuleCreateInfoNVX *ci, const VkAllocationCallbacks *a, VkCuModuleNVX *out) {
    (void)d; (void)a; *out = VK_NULL_HANDLE;
    size_t n = strlen(IDM_MFX_MODULE);
    bool ours = ci && ci->pData && ci->dataSize >= n && !memcmp(ci->pData, IDM_MFX_MODULE, n);
    if (!ours) { IDM_ONCE(8, "metalfx: a CUDA module of %zu bytes refused (not ours)\n", ci ? ci->dataSize : (size_t)0); return VK_ERROR_INITIALIZATION_FAILED; }
    if (!supported()) { IDM_ONCE(2, "metalfx: MetalFX's temporal scaler is not offered on this Mac\n"); return VK_ERROR_FEATURE_NOT_PRESENT; }
    IdmCuModule *m = calloc(1, sizeof *m); m->ours = 1;
    IDM_ONCE(4, "metalfx: module made (DLSS on MetalFX)\n");
    *out = (VkCuModuleNVX)m;
    return VK_SUCCESS;
}
void VKAPI_CALL idm_DestroyCuModuleNVX(VkDevice d, VkCuModuleNVX m, const VkAllocationCallbacks *a) { (void)d; (void)a; free((void *)m); }
VkResult VKAPI_CALL idm_CreateCuFunctionNVX(VkDevice d, const VkCuFunctionCreateInfoNVX *ci, const VkAllocationCallbacks *a, VkCuFunctionNVX *out) {
    (void)d; (void)a; *out = VK_NULL_HANDLE;
    IdmCuModule *m = ci ? (IdmCuModule *)ci->module : NULL;
    if (!m || !m->ours || !ci->pName || (strcmp(ci->pName, IDM_MFX_FUNCTION) && strcmp(ci->pName, IDM_MFG_FUNCTION))) return VK_ERROR_INITIALIZATION_FAILED;
    if (!strcmp(ci->pName, IDM_MFG_FUNCTION)) {
        void *g = idm_fg_new();
        if (!g) return VK_ERROR_FEATURE_NOT_PRESENT;
        IdmCuFunction *n = calloc(1, sizeof *n); n->fg = g; *out = (VkCuFunctionNVX)n;
        return VK_SUCCESS;
    }
    *out = (VkCuFunctionNVX)calloc(1, sizeof(IdmCuFunction));
    return VK_SUCCESS;
}
static void drop_scaler(IdmCuFunction *f) {   // all of it may still be in flight
    if (f->scaler_obj) rn_defer_release(f->scaler_obj);
    if (f->tmp) rn_defer_retire(f->tmp);
    if (f->sharp) rn_defer_retire(f->sharp);
    f->scaler_obj = f->tmp = f->sharp = NULL; f->scaler = nil;
}
void VKAPI_CALL idm_DestroyCuFunctionNVX(VkDevice d, VkCuFunctionNVX fn, const VkAllocationCallbacks *a) {
    (void)d; (void)a;
    IdmCuFunction *f = (IdmCuFunction *)fn; if (!f) return;
    if (f->fg) { idm_fg_free(f->fg); free(f); return; }
    IDM_LOG("metalfx: feature released after %llu evaluations\n", (unsigned long long)f->evaluations);
    drop_scaler(f); free(f);
}
// VK_NVX_image_view_handle: our core passes the views themselves; a handle is the view's record, an address none
uint32_t VKAPI_CALL idm_GetImageViewHandleNVX(VkDevice d, const VkImageViewHandleInfoNVX *i) {
    (void)d; return i ? (uint32_t)(uintptr_t)i->imageView : 0;
}
uint64_t VKAPI_CALL idm_GetImageViewHandle64NVX(VkDevice d, const VkImageViewHandleInfoNVX *i) {
    (void)d; return i ? (uint64_t)i->imageView : 0;
}
VkResult VKAPI_CALL idm_GetImageViewAddressNVX(VkDevice d, VkImageView v, VkImageViewAddressPropertiesNVX *p) {
    (void)d; (void)v; (void)p; return VK_ERROR_UNKNOWN;
}

// ---------------- the sharpening pass (RCAS) ----------------
// The DLSS sharpness slider (0..1) drives a pass after MetalFX, which has no sharpening of its own: AMD FidelityFX RCAS
// (FSR 1's robust contrast-adaptive sharpening, MIT), a 5-tap cross whose negative lobe never rings past the
// neighbourhood's min/max, in a reversibly compressed range (the input is before tone mapping).
static const char *rcas_src =
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"static float3 fwd(float3 c) { return c / (1.0 + max(max(c.r, c.g), c.b)); }\n"
"static float3 inv(float3 c) { return c / max(1.0 - max(max(c.r, c.g), c.b), 1e-4); }\n"
"kernel void rcas(texture2d<float, access::read> src [[texture(0)]], texture2d<float, access::write> dst [[texture(1)]],\n"
"                 constant float &amount [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
"    uint w = src.get_width(), h = src.get_height();\n"
"    if (p.x >= w || p.y >= h) return;\n"
"    float4 ce = src.read(p);\n"
"    float3 e = fwd(max(ce.rgb, 0.0));\n"
"    float3 b = fwd(max(src.read(uint2(p.x, p.y > 0 ? p.y - 1 : 0)).rgb, 0.0));\n"
"    float3 d = fwd(max(src.read(uint2(p.x > 0 ? p.x - 1 : 0, p.y)).rgb, 0.0));\n"
"    float3 f = fwd(max(src.read(uint2(min(p.x + 1, w - 1), p.y)).rgb, 0.0));\n"
"    float3 hh = fwd(max(src.read(uint2(p.x, min(p.y + 1, h - 1))).rgb, 0.0));\n"
"    float3 mn = min(min(b, d), min(f, hh)), mx = max(max(b, d), max(f, hh));\n"
"    float3 hitMin = min(mn, e) / (4.0 * mx + 1e-5);\n"
"    float3 hitMax = (1.0 - max(mx, e)) / (4.0 * mn - 4.0 - 1e-5);\n"
"    float3 l3 = max(-hitMin, hitMax);\n"
"    float lobe = max(-0.1875, min(max(max(l3.r, l3.g), l3.b), 0.0)) * amount;\n"
"    float3 o = (lobe * (b + d + f + hh) + e) / (4.0 * lobe + 1.0);\n"
"    dst.write(float4(inv(saturate(o)), ce.a), p);\n"
"}\n";
static id<MTLComputePipelineState> rcas_pso(id<MTLDevice> dev) {
    static id<MTLComputePipelineState> pso; static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSError *e = nil;
        id<MTLLibrary> l = [dev newLibraryWithSource:@(rcas_src) options:nil error:&e];
        if (l) pso = [dev newComputePipelineStateWithFunction:[l newFunctionWithName:@"rcas"] error:&e];
        if (!pso) IDM_LOG("metalfx: sharpening pass unavailable: %s\n", e.localizedDescription.UTF8String);
    });
    return pso;
}
id<MTLTexture> new_tex(id<MTLTexture> like, MTLTextureUsage usage) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:like.pixelFormat width:like.width height:like.height mipmapped:NO];
    td.usage = usage; td.storageMode = MTLStorageModePrivate;
    if (rn_untracked()) td.hazardTrackingMode = MTLHazardTrackingModeUntracked;
    id<MTLTexture> t = [like.device newTextureWithDescriptor:td];
    rn_resident((__bridge void *)t, true); rn_resident_commit();
    return t;
}
id<MTLTexture> view_tex(uint64_t v) {
    RnImageView *rv = (RnImageView *)(uintptr_t)v;
    void *t = rv ? __atomic_load_n(&rv->tex, __ATOMIC_ACQUIRE) : NULL;   // NULL: destroyed (icd.m, view_retire)
    return t ? (__bridge id<MTLTexture>)t : nil;
}

// ---------------- debugging switches for the picture ----------------
// IDM_DLSS_SHARP=<0 to 1>: the sharpening pass's strength in place of the game's (0: no pass).
// IDM_DLSS_JITTER=<x>,<y>: factors on the game's jitter before MetalFX has it (-1,-1: reversed).
// IDM_DLSS_TRY=1 (or the evaluations a setting stays; 240 when 1): the step takes the settings below in turn, starts
// each with a dropped history, names it in the log and asks for the shown picture near its end (dump.m: saved at full
// size as "shot <program> (<pid>) f<frame> dlss <letter> <what>.png"). It tells in one run of a game which part of
// the step spoils a picture.
typedef struct MfxTry { const char *name; float sharp /* < 0: the game's */, jx, jy; bool pre1, drop, noauto; } MfxTry;
static const MfxTry tries[] = {
    {"dlss a as now", -1, 1, 1},
    {"dlss b no sharpening", 0, 1, 1},
    {"dlss c jitter reversed no sharpening", 0, -1, -1},
    {"dlss d jitter reversed sharpened", -1, -1, -1},
    {"dlss e jitter x reversed no sharpening", 0, -1, 1},
    {"dlss f jitter y reversed no sharpening", 0, 1, -1},
    {"dlss g pre-exposure 1 no sharpening", 0, 1, 1, .pre1 = true},
    {"dlss h history dropped every frame no sharpening", 0, 1, 1, .drop = true},
    {"dlss i no auto exposure no sharpening", 0, 1, 1, .noauto = true},
};
static float sw_sharp = -1, sw_jx = 1, sw_jy = 1;
static int try_every;
static void switches(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *s = getenv("IDM_DLSS_SHARP"), *j = getenv("IDM_DLSS_JITTER"), *t = getenv("IDM_DLSS_TRY");
        if (s && *s) {
            sw_sharp = (float)atof(s); sw_sharp = sw_sharp < 0 ? 0 : sw_sharp > 1 ? 1 : sw_sharp;
            IDM_LOG("metalfx: IDM_DLSS_SHARP: sharpening %.2f in place of the game's\n", sw_sharp);
        }
        if (j && *j) {
            if (sscanf(j, "%f,%f", &sw_jx, &sw_jy) < 2) sw_jy = sw_jx;
            IDM_LOG("metalfx: IDM_DLSS_JITTER: the game's jitter times %.2f %.2f\n", sw_jx, sw_jy);
        }
        if (t && *t) {
            int n = atoi(t); try_every = n > 1 ? n : n == 1 ? 240 : 0;
            if (try_every) IDM_LOG("metalfx: IDM_DLSS_TRY: %d settings in turn, %d evaluations each\n", (int)(sizeof tries / sizeof *tries), try_every);
        }
    });
}
// this evaluation's setting (NULL: IDM_DLSS_TRY is off); *first: the setting starts here
static const MfxTry *try_now(bool *first) {
    static _Atomic uint64_t count;
    *first = false;
    if (!try_every) return NULL;
    uint64_t n = atomic_fetch_add(&count, 1), at = n % (uint64_t)try_every;
    const MfxTry *t = &tries[(n / (uint64_t)try_every) % (sizeof tries / sizeof *tries)];
    if (!at) { *first = true; IDM_LOG("metalfx: try: \"%s\" from evaluation %llu\n", t->name, (unsigned long long)n + 1); }
    if (at == (uint64_t)(try_every > 16 ? try_every - 8 : try_every - 1)) idm_shot_ask(t->name);
    return t;
}

// ---------------- an evaluation ----------------
void VKAPI_CALL idm_CmdCuLaunchKernelNVX(VkCommandBuffer cb, const VkCuLaunchInfoNVX *i) {
    IdmCmd *ic = (IdmCmd *)cb; RnCmd *cmd = &ic->rn; IDM_STREAM(cb);
    IdmCuFunction *f = i ? (IdmCuFunction *)i->function : NULL;
    if (f && f->fg && i->paramCount >= 1 && i->pParams) { idm_fg_launch(ic, f->fg, (const IdmMfgRequest *)i->pParams[0]); return; }
    const IdmMfxRequest *q = i && i->paramCount >= 1 && i->pParams ? (const IdmMfxRequest *)i->pParams[0] : NULL;
    if (!f || !q || q->magic != IDM_MFX_MAGIC || q->size != sizeof *q) { IDM_ONCE(4, "metalfx: a launch that is not ours, ignored\n"); return; }
    if (!cmd->mtl) { IDM_ONCE(4, "metalfx: a launch outside a recording, ignored\n"); return; }
    if (ic->pass) { IDM_ONCE(4, "metalfx: a launch inside a render pass, ignored\n"); return; }
    id<MTLTexture> color = view_tex(q->color), out = view_tex(q->output), depth = view_tex(q->depth), mv = view_tex(q->motion);
    if (!color || !out || !depth || !mv) {
        IDM_ONCE(4, "metalfx: an input is missing (color %p out %p depth %p motion %p)\n",
                 (__bridge void *)color, (__bridge void *)out, (__bridge void *)depth, (__bridge void *)mv);
        return;
    }
    switches();
    bool first; const MfxTry *t = try_now(&first);
    bool autoexp = (q->create_flags & 64) && !(t && t->noauto);
    @autoreleasepool {
        if (f->scaler && (f->autoexp != autoexp || f->cf != color.pixelFormat || f->df != depth.pixelFormat || f->mf != mv.pixelFormat || f->of != out.pixelFormat ||
                          f->w != q->in_w || f->h != q->in_h || f->ow != q->out_w || f->oh != q->out_h || f->flags != q->create_flags)) drop_scaler(f);
        if (!f->scaler) {
            MTLFXTemporalScalerDescriptor *d = [MTLFXTemporalScalerDescriptor new];
            d.colorTextureFormat = color.pixelFormat; d.depthTextureFormat = depth.pixelFormat;
            d.motionTextureFormat = mv.pixelFormat; d.outputTextureFormat = out.pixelFormat;
            d.inputWidth = q->in_w ? q->in_w : color.width; d.inputHeight = q->in_h ? q->in_h : color.height;
            d.outputWidth = q->out_w ? q->out_w : out.width; d.outputHeight = q->out_h ? q->out_h : out.height;
            d.autoExposureEnabled = autoexp;
            id<MTLFXTemporalScalerBase> s = nil;
            static id<MTL4Compiler> compiler;
            if (rn_m4 && !compiler) compiler = [color.device newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:nil];
            @try { s = rn_m4 ? (id<MTLFXTemporalScalerBase>)[d newTemporalScalerWithDevice:color.device compiler:compiler]
                             : (id<MTLFXTemporalScalerBase>)[d newTemporalScalerWithDevice:color.device]; }
            @catch (NSException *e) { IDM_LOG("metalfx: scaler: %s\n", e.reason.UTF8String); }
            if (!s) {
                IDM_ONCE(4, "metalfx: no scaler for color %lu depth %lu motion %lu output %lu\n", (unsigned long)color.pixelFormat,
                         (unsigned long)depth.pixelFormat, (unsigned long)mv.pixelFormat, (unsigned long)out.pixelFormat);
                return;
            }
            f->scaler_obj = (void *)CFBridgingRetain(s); f->scaler = s;
            f->cf = color.pixelFormat; f->df = depth.pixelFormat; f->mf = mv.pixelFormat; f->of = out.pixelFormat;
            f->w = q->in_w; f->h = q->in_h; f->ow = q->out_w; f->oh = q->out_h; f->flags = q->create_flags; f->autoexp = autoexp;
            IDM_LOG("metalfx: scaler %ux%u -> %ux%u (color %lu depth %lu motion %lu output %lu, output usage %s, flags 0x%x)\n",
                    (unsigned)d.inputWidth, (unsigned)d.inputHeight, (unsigned)d.outputWidth, (unsigned)d.outputHeight,
                    (unsigned long)color.pixelFormat, (unsigned long)depth.pixelFormat, (unsigned long)mv.pixelFormat,
                    (unsigned long)out.pixelFormat, (out.usage & s.outputTextureUsage) == s.outputTextureUsage ? "fits" : "lacking (a copy)", q->create_flags);
        }
        id<MTLFXTemporalScalerBase> s = f->scaler;
        float sharp = t && t->sharp >= 0 ? t->sharp : sw_sharp >= 0 ? sw_sharp : q->sharpness; sharp = sharp < 0 ? 0 : sharp > 1 ? 1 : sharp;
        id<MTLComputePipelineState> rp = sharp > 0.005f ? rcas_pso(color.device) : nil;
        // MetalFX writes a texture of ours when the game's output lacks its usage (a blit copies it over), or when the
        // sharpening pass reads it; checked each evaluation, as a game may hand over other outputs
        bool fits = (out.usage & s.outputTextureUsage) == s.outputTextureUsage;
        if ((rp || !fits) && !f->tmp) f->tmp = (void *)CFBridgingRetain(new_tex(out, s.outputTextureUsage | MTLTextureUsageShaderRead));
        if (rp && !(out.usage & MTLTextureUsageShaderWrite) && !f->sharp)
            f->sharp = (void *)CFBridgingRetain(new_tex(out, MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead));
        id<MTLTexture> dst = f->tmp ? (__bridge id<MTLTexture>)f->tmp : out;
        s.colorTexture = color; s.depthTexture = depth; s.motionTexture = mv; s.outputTexture = dst;
        s.inputContentWidth = MIN(q->content_w ? q->content_w : (uint32_t)color.width, (uint32_t)s.inputWidth);
        s.inputContentHeight = MIN(q->content_h ? q->content_h : (uint32_t)color.height, (uint32_t)s.inputHeight);
        s.jitterOffsetX = (t ? t->jx : sw_jx) * q->jitter_x; s.jitterOffsetY = (t ? t->jy : sw_jy) * q->jitter_y;
        s.motionVectorScaleX = q->mv_scale_x ? q->mv_scale_x : 1; s.motionVectorScaleY = q->mv_scale_y ? q->mv_scale_y : 1;
        s.depthReversed = (q->create_flags & 8) != 0;
        s.reset = q->reset != 0 || first || (t && t->drop);
        s.preExposure = q->pre_exposure > 0 && !(t && t->pre1) ? q->pre_exposure : 1.0f;
        s.exposureTexture = (q->create_flags & 64) ? nil : view_tex(q->exposure);   // (auto exposure switched off by a try: none)
        rn_enc_end(cmd);
        void *mcb = cmd->mtl;
        bool both = idm_stream != 0;   // (a second-family command buffer: an encoder of ours before and after MetalFX's brings both orders together)
        if (both) idm_order_join(mcb);
        s.fence = (__bridge id<MTLFence>)rn_order_fence_obj();   // MetalFX waits for and updates the order fence like our encoders
        if (rn_m4) [(id<MTL4FXTemporalScaler>)s encodeToCommandBuffer:(__bridge id<MTL4CommandBuffer>)rn_cb_mtl4(mcb)];
        else [(id<MTLFXTemporalScaler>)s encodeToCommandBuffer:(__bridge id<MTLCommandBuffer>)mcb];
        id<MTLTexture> last = dst;
        if (rp) {   // RCAS: MetalFX's output -> the game's (or ours, copied over below)
            id<MTLTexture> sd = f->sharp ? (__bridge id<MTLTexture>)f->sharp : out;
            float amount = exp2f(-2.0f * (1.0f - sharp));   // in stops: slider 1 = 0 stops (full), 0.5 = -1
            id<MTL4ComputeCommandEncoder> ce = (__bridge_transfer id<MTL4ComputeCommandEncoder>)rn_cb_encoder(mcb, RN_ENC_COMPUTE, nil, NULL);
            rn_order_begin((__bridge void *)ce, RN_ENC_COMPUTE);
            [ce setComputePipelineState:rp];
            rn_bind_texture((__bridge void *)ce, NULL, RN_COMP, dst, 0); rn_bind_texture((__bridge void *)ce, NULL, RN_COMP, sd, 1);
            rn_bind_bytes((__bridge void *)ce, NULL, RN_COMP, &amount, 4, 0);
            [ce dispatchThreads:MTLSizeMake(sd.width, sd.height, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            rn_order_end((__bridge void *)ce, RN_ENC_COMPUTE);
            [ce endEncoding];
            last = sd;
        }
        if (both) idm_order_join(mcb);
        if (last != out) {
            id<MTL4ComputeCommandEncoder> b = (__bridge_transfer id<MTL4ComputeCommandEncoder>)rn_cb_encoder(mcb, RN_ENC_BLIT, nil, NULL);
            rn_order_begin((__bridge void *)b, RN_ENC_BLIT);
            [b copyFromTexture:last toTexture:out];
            rn_order_end((__bridge void *)b, RN_ENC_BLIT);
            [b endEncoding];
        }
        if (!f->evaluations++)
            IDM_LOG("metalfx: first evaluation %lux%lu (content %lux%lu) -> %lux%lu, jitter %.3f %.3f, motion scale %.3f %.3f, sharpness %.2f\n",
                    (unsigned long)color.width, (unsigned long)color.height, (unsigned long)s.inputContentWidth, (unsigned long)s.inputContentHeight,
                    (unsigned long)out.width, (unsigned long)out.height, s.jitterOffsetX, s.jitterOffsetY, s.motionVectorScaleX, s.motionVectorScaleY, sharp);
    }
}
