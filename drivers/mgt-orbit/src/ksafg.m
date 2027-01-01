// Kitten Space Agency: frame generation. For each frame the game shows, one more between the last one and this one, made by
// MetalFX's frame interpolator from the two scenes without the interface (the hooks mark where the interface begins:
// vkCmdMarkUiKSA) and this frame's depth and motion (ksafx.m hands them over). The interface stays as drawn. The way the
// frame is finished (what the motion does not explain and smoke are held to this frame) and its shaders are the Mac port's
// (src/game/driver/presentation/interpolate.mm, MIT, see ORIGINS.md); the encoding, the order and the showing (swap.m) are
// Kiln's. On while the hooks mark the interface: the tab's Frame Generation row.
// IDM_KSA_FG=0: off. IDM_KSA_FG_SCALE=<0.5 to 1>: the made frame's size. IDM_KSA_FG_SHOT=<n>: every n-th with its two neighbours saved.
#import <CoreGraphics/CoreGraphics.h>
#import <MetalFX/MetalFX.h>
#include <pthread.h>
#include <stdlib.h>
#include "ksafx.h"
#include "ksafg_msl.h"
#define KSA_EXPORT __attribute__((visibility("default")))
#define RW (MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite)
typedef struct { float out[2], mask[2], hold, miss_from, miss_gain, cluster_from, cluster_gain, pad; } Finish;
_Static_assert(sizeof(Finish) == 40, "the finish kernel's Params");
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static struct {
    id<MTLComputePipelineState> inputs, shrink, unexplained, finish; bool failed;
    void *maker; uint32_t in_w, in_h, w, h; MTLPixelFormat cf; bool refused;   // id<MTLFXFrameInterpolatorBase>, retained
    void *depth, *motion, *reactive[2], *miss, *color[2], *between;            // id<MTLTexture>, retained
    void *scene; void *out[3]; uint64_t out_val[3];                            // the scene at the window's size; the frames shown, and when their copy has run
    KsaFgFrame f, last;
    uint64_t taken, scened, shown, prev, made;    // serials: the frame taken, with its scene, presented; the one color[cur ^ 1] holds
    int cur, at; uint32_t idle, unmarked;         // idle: upscales since the interface was marked; unmarked: frames shown since then
} g;
static id<MTLTexture> T(void *p) { return (__bridge id<MTLTexture>)p; }
static bool on(void) {
    static int v = -1;
    if (v < 0) {
        const char *e = getenv("IDM_KSA_FG"); id<MTLDevice> d = RN_OBJ(id<MTLDevice>, rn_gpu.mtl);
        double hz = 0; CGDisplayModeRef m = CGDisplayCopyDisplayMode(CGMainDisplayID());
        if (m) { hz = CGDisplayModeGetRefreshRate(m); CGDisplayModeRelease(m); }
        // (two frames for each of the game's, each on a refresh of its own: on a 60 Hz display the game runs at 30 at most)
        v = rn_m4 && !(e && *e == '0') && [MTLFXFrameInterpolatorDescriptor supportsMetal4FX:d];
        IDM_LOG("ksa: frame generation %s (main display %.0f Hz)\n", v ? "on" : "off", hz);
    }
    return v;
}
static bool kernels(void) {
    if (g.finish || g.failed) return !g.failed;
    NSError *e = nil; id<MTLDevice> d = RN_OBJ(id<MTLDevice>, rn_gpu.mtl);
    id<MTLLibrary> l = [d newLibraryWithSource:@(ksafg_msl) options:nil error:&e];
#define K(x) if (l) g.x = [d newComputePipelineStateWithFunction:[l newFunctionWithName:@#x] error:&e];
    K(inputs) K(shrink) K(unexplained) K(finish)
#undef K
    g.failed = !g.inputs || !g.shrink || !g.unexplained || !g.finish;
    if (g.failed) IDM_LOG("ksa: frame generation's shaders did not compile: %s\n", e.localizedDescription.UTF8String);
    return !g.failed;
}
void idm_ksafg_take(RnCmd *cmd, id<MTLTexture> depth, id<MTLTexture> motion, id<MTLTexture> reactive, const KsaFgFrame *f) {
    pthread_mutex_lock(&lock);
    if (g.scene && g.idle++ < 120 && kernels()) {   // (nothing is kept until the interface has been marked once)
        MTLPixelFormat R = MTLPixelFormatR32Float, M = MTLPixelFormatRG16Float;
        if (!g.depth || T(g.depth).width != f->in_w || T(g.depth).height != f->in_h) {
            idm_ksa_retire(&g.depth); idm_ksa_retire(&g.motion); idm_ksa_retire(&g.miss); idm_ksa_retire(&g.reactive[0]); idm_ksa_retire(&g.reactive[1]);
            g.depth = idm_ksa_tex(R, f->in_w, f->in_h, RW); g.motion = idm_ksa_tex(M, f->in_w, f->in_h, RW);
            g.miss = idm_ksa_tex(MTLPixelFormatR8Unorm, reactive.width, reactive.height, RW);
            for (int i = 0; i < 2; i++) g.reactive[i] = idm_ksa_tex(reactive.pixelFormat, reactive.width, reactive.height, MTLTextureUsageShaderRead);
            g.prev = 0;
        }
        float p[4] = {f->cw, f->ch, f->in_w, f->in_h}; id<MTLTexture> t[4] = {depth, motion, T(g.depth), T(g.motion)};
        idm_ksa_run(cmd, g.inputs, t, 4, p, sizeof p, f->in_w, f->in_h);
        g.last = g.f; g.f = *f; g.taken++;
        idm_ksa_copy(cmd, reactive, T(g.reactive[g.taken & 1]));
    }
    pthread_mutex_unlock(&lock);
}
// The composite is done, the interface comes next in the same pass: the scene as it is now
void idm_ksa_pass_copy(VkCommandBuffer cb, id<MTLTexture> (^to)(id<MTLTexture>));   // tess_cmd.h
void idm_split_ready(void);
void idm_ksa_mark(VkCommandBuffer cb) {
    if (!on()) return;
    idm_split_ready();   // (a pass opened before this cannot be split: the first mark finds none)
    idm_ksa_pass_copy(cb, ^id<MTLTexture>(id<MTLTexture> src) {
        pthread_mutex_lock(&lock);
        g.idle = g.unmarked = 0;
        if (!idm_ksa_is_tex(g.scene, src)) {
            idm_ksa_retire(&g.scene); g.prev = 0;
            g.scene = idm_ksa_tex(src.pixelFormat, src.width, src.height, MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView);
            IDM_LOG("ksa: frame generation: the scene is %lux%lu, format %lu\n", (unsigned long)src.width, (unsigned long)src.height, (unsigned long)src.pixelFormat);
        }
        g.scened = g.taken;
        id<MTLTexture> t = T(g.scene);
        pthread_mutex_unlock(&lock);
        return t;
    });
}
void idm_sec_mark(VkCommandBuffer cb);   // secondary.m
KSA_EXPORT void vkCmdMarkUiKSA(VkCommandBuffer cb) { if (cb) idm_sec_mark(cb); }

// Switched off while the game runs: its images are given back, some 100 to 300 MB
static void drop(void) {   // under the lock
    void **all[] = {&g.depth, &g.motion, &g.reactive[0], &g.reactive[1], &g.miss, &g.color[0], &g.color[1], &g.between, &g.scene, &g.out[0], &g.out[1], &g.out[2]};
    for (size_t i = 0; i < sizeof all / sizeof *all; i++) idm_ksa_retire(all[i]);
    if (g.maker) rn_defer_release(g.maker);
    g.maker = NULL; g.in_w = g.in_h = g.w = g.h = 0; g.refused = false; g.prev = 0;
    IDM_LOG("ksa: frame generation: off, its images given back\n");
}
static bool prepare(id<MTLTexture> shown) {   // under the lock
    // (its time follows its pixels: up to 2560 wide at the window's size, above that 2560, not under half)
    static double asked = -1; if (asked < 0) { const char *e = getenv("IDM_KSA_FG_SCALE"); asked = e && *e ? MIN(MAX(atof(e), 0.5), 1.0) : 0; }
    double scale = asked > 0 ? asked : MIN(MAX(2560.0 / shown.width, 0.5), 1.0);
    uint32_t w = MIN((uint32_t)shown.width, MAX((uint32_t)lround(shown.width * scale), g.f.in_w)), h = MIN((uint32_t)shown.height, MAX((uint32_t)lround(shown.height * scale), g.f.in_h));
    if (g.maker && g.w == w && g.h == h && g.in_w == g.f.in_w && g.in_h == g.f.in_h && g.cf == shown.pixelFormat && idm_ksa_is_tex(g.out[0], shown)) return true;
    if (g.refused && g.w == w && g.h == h && g.in_w == g.f.in_w && g.in_h == g.f.in_h && g.cf == shown.pixelFormat) return false;
    if (g.maker) rn_defer_release(g.maker);
    g.maker = NULL; g.prev = 0; g.w = w; g.h = h; g.in_w = g.f.in_w; g.in_h = g.f.in_h; g.cf = shown.pixelFormat;
    MTLFXFrameInterpolatorDescriptor *d = [MTLFXFrameInterpolatorDescriptor new];
    d.colorTextureFormat = d.outputTextureFormat = shown.pixelFormat; d.depthTextureFormat = MTLPixelFormatR32Float; d.motionTextureFormat = MTLPixelFormatRG16Float;
    d.inputWidth = g.in_w; d.inputHeight = g.in_h; d.outputWidth = w; d.outputHeight = h;
    id<MTLFXFrameInterpolatorBase> n = nil;
    @try { n = (id<MTLFXFrameInterpolatorBase>)[d newFrameInterpolatorWithDevice:shown.device compiler:idm_ksa_compiler()]; }
    @catch (NSException *e) { IDM_LOG("ksa: frame generation: %s\n", e.reason.UTF8String); }
    IDM_LOG("ksa: frame generation: %ux%u -> %ux%u, shown at %lux%lu %s\n", g.in_w, g.in_h, w, h, (unsigned long)shown.width, (unsigned long)shown.height, n ? "made" : "REFUSED");
    g.refused = !n;
    if (!n) return false;
    g.maker = (void *)CFBridgingRetain(n);
    for (int i = 0; i < 2; i++) { idm_ksa_retire(&g.color[i]); g.color[i] = idm_ksa_tex(shown.pixelFormat, w, h, RW | n.colorTextureUsage); }
    idm_ksa_retire(&g.between); g.between = idm_ksa_tex(shown.pixelFormat, w, h, RW | n.outputTextureUsage);
    for (int i = 0; i < 3; i++) { idm_ksa_retire(&g.out[i]); g.out[i] = idm_ksa_tex(shown.pixelFormat, shown.width, shown.height, RW); g.out_val[i] = 0; }
    return true;
}
static void keep(void *cb, RnCmd *cmd, id<MTLTexture> from, const char *name) {   // IDM_KSA_FG_SHOT
    const char *dir = getenv("IDM_DUMP_DIR"); if (!dir) return;
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:from.pixelFormat width:from.width height:from.height mipmapped:NO];
    td.storageMode = MTLStorageModeShared; td.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> t = [from.device newTextureWithDescriptor:td]; if (!t) return;
    rn_resident((__bridge void *)t, true); rn_resident_commit();
    idm_ksa_copy(cmd, from, t);
    NSString *path = [NSString stringWithFormat:@"%s/fg%05llu-%s.png", dir, (unsigned long long)g.made, name];
    extern void idm_png_save(id<MTLTexture> t, NSString *path);   // dump.m
    rn_cb_done(cb, ^(double t0, double t1, NSError *err) { (void)t0; (void)t1; if (!err) idm_png_save(t, path); rn_resident((__bridge void *)t, false); });
}
static id<MTLTexture> between(id<MTLTexture> shown, int *slot) {   // under the lock
    id<MTLTexture> result = nil;
    if (g.taken == g.shown || !g.taken) return nil;   // (no new 3D view in this frame)
    g.shown = g.taken;
    if (g.scened != g.taken || T(g.scene).width != shown.width || T(g.scene).height != shown.height) { g.prev = 0; return nil; }   // (a loading screen)
    id<MTLTexture> scene = T(g.scene);
    if (scene.pixelFormat != shown.pixelFormat) {
        IDM_ONCE(2, "ksa: frame generation: the scene's format %lu read as the window's %lu\n", (unsigned long)scene.pixelFormat, (unsigned long)shown.pixelFormat);
        scene = [scene newTextureViewWithPixelFormat:shown.pixelFormat];
    }
    if (!scene || !prepare(shown)) return nil;
    void *cb = rn_cb_new(); RnCmd c = {0}; c.mtl = cb; c.prof = -1;
    id<MTLTexture> now = T(g.color[g.cur]), was = T(g.color[g.cur ^ 1]);
    id<MTLTexture> s2[2] = {scene, now}; float none = 0;
    if (now.width == scene.width && now.height == scene.height && scene.pixelFormat == T(g.scene).pixelFormat) idm_ksa_copy(&c, scene, now);
    else idm_ksa_run(&c, g.shrink, s2, 2, &none, sizeof none, now.width, now.height);
    if (!g.f.reset && g.prev && g.prev + 1 == g.taken) {
        id<MTLFXFrameInterpolatorBase> m = (__bridge id<MTLFXFrameInterpolatorBase>)g.maker;
        m.colorTexture = now; m.prevColorTexture = was; m.depthTexture = T(g.depth); m.motionTexture = T(g.motion); m.outputTexture = T(g.between);
        m.uiTexture = nil; m.uiTextureComposited = NO; m.motionVectorScaleX = m.motionVectorScaleY = 1;
        m.deltaTime = g.f.delta; m.nearPlane = g.f.near_plane; m.farPlane = g.f.far_plane; m.fieldOfView = g.f.fov * 57.29578f;
        m.aspectRatio = (float)shown.width / (float)shown.height; m.depthReversed = YES; m.shouldResetHistory = NO;
        m.jitterOffsetX = g.f.jitter_x * g.in_w / g.f.cw; m.jitterOffsetY = g.f.jitter_y * g.in_h / g.f.ch;
        if (idm_stream) idm_order_join(cb);
        m.fence = (__bridge id<MTLFence>)rn_order_fence_obj();
        [(id<MTL4FXFrameInterpolator>)m encodeToCommandBuffer:(__bridge id<MTL4CommandBuffer>)rn_cb_mtl4(cb)];
        if (idm_stream) idm_order_join(cb);
        Finish p = {{shown.width, shown.height}, {g.f.cw, g.f.ch}, 4, 0.06f, 10, 0.15f, 2, 0};
        id<MTLTexture> u[4] = {T(g.motion), was, now, T(g.miss)};
        idm_ksa_run(&c, g.unexplained, u, 4, &p, sizeof p, g.f.cw, g.f.ch);
        g.at = (g.at + 1) % 3;
        if (g.out_val[g.at] && !rn_present_wait(g.out_val[g.at], 100)) IDM_ONCE(4, "ksa: frame generation: a made frame was not shown in 0.1 s\n");
        id<MTLTexture> out = T(g.out[g.at]), mask = T(g.reactive[g.taken & 1]);
        bool fits = g.last.cw == g.f.cw && g.last.ch == g.f.ch;
        id<MTLTexture> e[7] = {T(g.between), shown, scene, mask, fits ? T(g.reactive[~g.taken & 1]) : mask, out, T(g.miss)};
        idm_ksa_run(&c, g.finish, e, 7, &p, sizeof p, shown.width, shown.height);
        g.made++;
        static int every = -1; if (every < 0) { const char *v = getenv("IDM_KSA_FG_SHOT"); every = v && *v ? atoi(v) : 0; }
        if (every > 0 && g.made % (uint64_t)every == 0) { keep(cb, &c, was, "a-before"); keep(cb, &c, out, "b-made"); keep(cb, &c, now, "c-after"); keep(cb, &c, shown, "d-shown"); }
        static uint64_t ran; static double ms; uint64_t made = g.made;
        rn_cb_done(cb, ^(double t0, double t1, NSError *err) {
            if (!err) { ms += (t1 - t0) * 1e3; ran++; }
            if (made % 600 == 0 && ran) { IDM_LOG("ksa: frame generation: %llu frames made, %.2f ms of GPU time each lately\n", (unsigned long long)made, ms / ran); ms = 0; ran = 0; }
        });
        result = out; *slot = g.at;
    }
    g.prev = g.taken; g.cur ^= 1;
    rn_cb_commit(cb);
    return result;
}
// swap.m, before the frame is shown, under the submit lock: the frame to show first, or nil. *slot: for idm_ksafg_shown
id<MTLTexture> idm_ksafg_between(id<MTLTexture> shown, int *slot) {
    if (!g.scene || !shown) return nil;
    id<MTLTexture> made = nil;
    pthread_mutex_lock(&lock);
    @autoreleasepool { if (++g.unmarked > 240) drop(); else made = between(shown, slot); }
    pthread_mutex_unlock(&lock);
    return made;
}
void idm_ksafg_shown(int slot, uint64_t value) { g.out_val[slot] = value; }
