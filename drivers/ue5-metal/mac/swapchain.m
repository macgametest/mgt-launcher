// Swap chains: a CAMetalLayer over the window's client area, from winemac.drv's macdrv_functions table (our Wine
// publishes it with MGT_MACDRV_FUNCTIONS=1), and back buffers of our own. Present draws the back buffer into the
// layer's next drawable on the program's queue, so it follows the work submitted before it, and scales it to the
// drawable when the sizes differ.
#include "ue5m_mac.h"
#import <QuartzCore/QuartzCore.h>
#include <dlfcn.h>
#include <mach/mach_time.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

// winemac.drv's window data and functions as the table gives them (its first ten entries, the part every user reads)
struct macdrv_win_data_view { void *hwnd, *cocoa_window, *cocoa_view, *client_cocoa_view; };
struct macdrv_table {
    void (*init_display_devices)(int);
    struct macdrv_win_data_view *(*get_win_data)(void *hwnd);
    void (*release_win_data)(struct macdrv_win_data_view *);
    void *(*get_cocoa_window)(void *hwnd, int on_screen);
    void *(*create_metal_device)(void);
    void (*release_metal_device)(void *);
    void *(*view_create_metal_view)(void *view, void *device);
    void *(*view_get_metal_layer)(void *metal_view);
    void (*view_release_metal_view)(void *metal_view);
    void (*on_main_thread)(void *);
};

@interface UE5MSwapChain : NSObject {
@public
    CAMetalLayer *layer;
    void *metal_view;
    NSMutableArray<id<MTLTexture>> *buffers;
    uint32_t width, height, format;
}
@end
@implementation UE5MSwapChain
- (void)dealloc {
    struct macdrv_table *t = dlsym(RTLD_DEFAULT, "macdrv_functions");
    if (t && metal_view) t->view_release_metal_view(metal_view);
}
@end

static id<MTLRenderPipelineState> present_pipeline(MTLPixelFormat pf) {
    static id<MTLRenderPipelineState> pipes[2];
    static MTLPixelFormat formats[2];
    static id<MTLLibrary> lib;
    for (int i = 0; i < 2; i++) if (pipes[i] && formats[i] == pf) return pipes[i];
    if (!lib) {
        NSError *e = nil;
        lib = [ue5m_device newLibraryWithSource:@
            "#include <metal_stdlib>\n"
            "using namespace metal;\n"
            "struct V { float4 p [[position]]; float2 uv; };\n"
            "vertex V vs(uint i [[vertex_id]]) {\n"
            "    float2 uv = float2((i << 1) & 2, i & 2);\n"
            "    V v; v.p = float4(uv * float2(2, -2) + float2(-1, 1), 0, 1); v.uv = uv; return v; }\n"
            "fragment float4 fs(V v [[stage_in]], texture2d<float> t [[texture(0)]]) {\n"
            "    constexpr sampler s(filter::linear, address::clamp_to_edge); return t.sample(s, v.uv); }\n"
            options:nil error:&e];
        if (!lib) { ue5m_mlog("present shaders: %s", e.localizedDescription.UTF8String); return nil; }
    }
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [lib newFunctionWithName:@"vs"];
    d.fragmentFunction = [lib newFunctionWithName:@"fs"];
    d.colorAttachments[0].pixelFormat = pf;
    NSError *e = nil;
    id<MTLRenderPipelineState> p = [ue5m_device newRenderPipelineStateWithDescriptor:d error:&e];
    if (!p) { ue5m_mlog("present pipeline: %s", e.localizedDescription.UTF8String); return nil; }
    int slot = pipes[0] ? 1 : 0;
    pipes[slot] = p; formats[slot] = pf;
    return p;
}

static int make_buffers(UE5MSwapChain *c, struct uc_swapchain *s) {
    c->width = s->width; c->height = s->height; c->format = s->format;
    c->buffers = [NSMutableArray array];
    MTLPixelFormat pf = ue5m_format(s->format);
    if (pf == MTLPixelFormatInvalid) { ue5m_mlog("swap chain format %u has no Metal format", s->format); return 1; }
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:s->width height:s->height mipmapped:NO];
    d.storageMode = MTLStorageModePrivate;
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;
    for (uint32_t i = 0; i < s->count && i < 16; i++) {
        id<MTLTexture> t = [ue5m_device newTextureWithDescriptor:d];
        if (!t) return 1;
        [c->buffers addObject:t];
        ue5m_track(t);
        s->buffers[i] = HANDLE_OF(t);
        s->resource_ids[i] = t.gpuResourceID._impl;
    }
    c->layer.pixelFormat = s->format == 10 /* R16G16B16A16_FLOAT */ ? MTLPixelFormatRGBA16Float : MTLPixelFormatBGRA8Unorm;
    c->layer.drawableSize = CGSizeMake(s->width, s->height);
    return 0;
}

int ue5m_swapchain_create(void *p) {
    struct uc_swapchain *s = p;
    struct macdrv_table *t = dlsym(RTLD_DEFAULT, "macdrv_functions");
    if (!t) { ue5m_mlog("no macdrv_functions: is MGT_MACDRV_FUNCTIONS=1 set?"); return 1; }
    @autoreleasepool {
        struct macdrv_win_data_view *w = t->get_win_data((void *)(uintptr_t)s->hwnd);
        if (!w) { ue5m_mlog("window %llx has no window data", (unsigned long long)s->hwnd); return 1; }
        void *view = w->client_cocoa_view ? t->view_create_metal_view(w->client_cocoa_view, (__bridge void *)ue5m_device) : NULL;
        t->release_win_data(w);
        if (!view) { ue5m_mlog("no Metal view for window %llx", (unsigned long long)s->hwnd); return 1; }
        UE5MSwapChain *c = [UE5MSwapChain new];
        c->metal_view = view;
        c->layer = (__bridge CAMetalLayer *)t->view_get_metal_layer(view);
        c->layer.device = ue5m_device;
        c->layer.framebufferOnly = YES;
        c->layer.maximumDrawableCount = 3;
        if (make_buffers(c, s)) return 1;
        s->handle = HANDLE_OF(c);
    }
    return 0;
}

int ue5m_swapchain_resize(void *p) {
    struct uc_swapchain *s = p;
    @autoreleasepool { return make_buffers(OBJ(UE5MSwapChain *, s->handle), s); }
}

// Trial: UE5M_DUMP_DIR=<Mac folder> and UE5M_DUMP_AT=<present numbers, comma separated> save those presents' back
// buffers as PNG (8 bits a channel), for the agent to judge frames without screenshots of the desktop.
static int dump_wanted(uint64_t n) {
    const char *at = getenv("UE5M_DUMP_AT");
    if (!at || !getenv("UE5M_DUMP_DIR")) return 0;
    for (const char *q = at; *q; ) {
        char *end; unsigned long long v = strtoull(q, &end, 10);
        if (end == q) break;
        if (v == n) return 1;
        q = *end ? end + 1 : end;
    }
    return 0;
}
static void dump(UE5MQueue *q, id<MTLTexture> src, uint64_t n) {
    NSUInteger w = src.width, h = src.height, bpp = src.pixelFormat == MTLPixelFormatRGBA16Float ? 8 : 4;
    MTLPixelFormat pf = src.pixelFormat;
    if (pf != MTLPixelFormatRGB10A2Unorm && pf != MTLPixelFormatRGBA8Unorm && pf != MTLPixelFormatBGRA8Unorm &&
        pf != MTLPixelFormatRGBA16Float) { ue5m_mlog("dump: back buffer format %lu not saved", (unsigned long)pf); return; }
    id<MTLBuffer> b = [ue5m_device newBufferWithLength:w * h * bpp options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [q.queue commandBuffer];
    id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
    [e copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1)
              toBuffer:b destinationOffset:0 destinationBytesPerRow:w * bpp destinationBytesPerImage:w * h * bpp];
    [e endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    uint8_t *rgba = malloc(w * h * 4);
    const uint8_t *in = b.contents;
    for (NSUInteger i = 0; i < w * h; i++) {
        uint8_t *o = rgba + 4 * i;
        if (pf == MTLPixelFormatRGB10A2Unorm) {
            uint32_t v = ((const uint32_t *)in)[i];
            o[0] = (v >> 2) & 0xff; o[1] = (v >> 12) & 0xff; o[2] = (v >> 22) & 0xff; o[3] = 0xff;
        } else if (pf == MTLPixelFormatRGBA16Float) {
            const __fp16 *f = (const __fp16 *)in + 4 * i;
            for (int c = 0; c < 3; c++) { float x = f[c]; o[c] = x <= 0 ? 0 : x >= 1 ? 255 : (uint8_t)(x * 255 + 0.5f); }
            o[3] = 0xff;
        } else if (pf == MTLPixelFormatBGRA8Unorm) {
            o[0] = in[4 * i + 2]; o[1] = in[4 * i + 1]; o[2] = in[4 * i]; o[3] = 0xff;
        } else { memcpy(o, in + 4 * i, 3); o[3] = 0xff; }
    }
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(rgba, w, h, 8, w * 4, cs, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    CGImageRef img = CGBitmapContextCreateImage(ctx);
    NSString *path = [NSString stringWithFormat:@"%s/present-%05llu.png", getenv("UE5M_DUMP_DIR"), (unsigned long long)n];
    CGImageDestinationRef d = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path],
                                                              (__bridge CFStringRef)UTTypePNG.identifier, 1, NULL);
    if (d) { CGImageDestinationAddImage(d, img, NULL); CGImageDestinationFinalize(d); CFRelease(d); }
    CGImageRelease(img); CGContextRelease(ctx); CGColorSpaceRelease(cs); free(rgba);
    ue5m_mlog("dump: present %llu saved (%lux%lu)", (unsigned long long)n, (unsigned long)w, (unsigned long)h);
}

int ue5m_present(void *p) {
    struct uc_object *a = p;
    @autoreleasepool {
        UE5MSwapChain *c = OBJ(UE5MSwapChain *, a->handle);
        static uint64_t presents;
        presents++;
        static _Atomic uint64_t last_present_ns;
        last_present_ns = ue5m_now_ns();
        static dispatch_source_t watch;
        if (!watch && ue5m_log_on) {   // a present missing for 10 s or more: say what the GPU waits for, every 10 s
            watch = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
            dispatch_source_set_timer(watch, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), 10 * NSEC_PER_SEC, NSEC_PER_SEC);
            dispatch_source_set_event_handler(watch, ^{
                double idle = (ue5m_now_ns() - last_present_ns) / 1e9;
                if (idle >= 10) ue5m_stall_report(idle);
            });
            dispatch_resume(watch);
        }
        static uint64_t last_t, last_n;
        if (presents <= 3 || presents == 10 || presents == 100 || !(presents % 250)) {
            static mach_timebase_info_data_t tb;
            if (!tb.denom) mach_timebase_info(&tb);
            uint64_t now = mach_absolute_time() * tb.numer / tb.denom;
            double fps = last_t && now > last_t ? (presents - last_n) * 1e9 / (double)(now - last_t) : 0;
            ue5m_mlog("present %llu: %llu draws and dispatches played, %llu skipped so far; %lld MB alive; %.1f presents/s",
                      presents, (unsigned long long)ue5m_played, (unsigned long long)ue5m_skipped,
                      (long long)(ue5m_live_bytes >> 20), fps);
            last_t = now; last_n = presents;
        }
        if (a->b >= c->buffers.count) return 1;
        id<MTLTexture> src = c->buffers[a->b];
        c->layer.displaySyncEnabled = a->c > 0;
        id<CAMetalDrawable> drawable = [c->layer nextDrawable];
        if (!drawable) { MTRACE("present: no drawable"); return 0; }
        id<MTLRenderPipelineState> pipe = present_pipeline(c->layer.pixelFormat);
        if (!pipe) return 1;
        id<MTLCommandBuffer> cb = ue5m_command_buffer(OBJ(UE5MQueue *, a->a));
        if (ue5m_log_on) cb.label = [NSString stringWithFormat:@"present %llu", (unsigned long long)presents];
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = drawable.texture;
        rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
        [e setRenderPipelineState:pipe];
        [e setFragmentTexture:src atIndex:0];
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [e endEncoding];
        [cb presentDrawable:drawable];
        [cb addCompletedHandler:^(id<MTLCommandBuffer> done) { (void)drawable; (void)src; }];
        [cb commit];
        if (dump_wanted(presents)) dump(OBJ(UE5MQueue *, a->a), src, presents);
        // the profile: every 2 seconds, what the last ones cost (UE5M_LOG)
        static uint64_t prof_t, prof_n;
        uint64_t now = ue5m_now_ns();
        if (!prof_t) { prof_t = now; prof_n = presents; }
        else if (ue5m_log_on && now - prof_t >= 2000000000ull) {
            double sec = (now - prof_t) / 1e9;
            struct ue5m_prof *q = &ue5m_prof;
            uint64_t v[13] = {q->submits, q->records, q->render_enc, q->compute_enc, q->blit_enc, q->draws, q->dispatches,
                              q->replay_ns, q->gpu_ns, q->pipelines, q->pipeline_ns, q->commit_wait_ns, q->present_ns};
            q->submits = q->records = q->render_enc = q->compute_enc = q->blit_enc = q->draws = q->dispatches = 0;
            q->replay_ns = q->gpu_ns = q->pipelines = q->pipeline_ns = q->commit_wait_ns = q->present_ns = 0;
            double n = (double)(presents - prof_n);
            ue5m_mlog("profile %.1fs, %.0f presents (%.2f/s); per present: %.1f submits, %.0f records, encoders %.0f render "
                      "%.0f compute %.0f blit, %.0f draws %.0f dispatches; replay CPU %.1f ms, GPU %.1f ms, commit %.2f ms; "
                      "%llu pipelines made in %.0f ms (all threads)", sec, n, n / sec,
                      v[0] / n, v[1] / n, v[2] / n, v[3] / n, v[4] / n, v[5] / n, v[6] / n, v[7] / n / 1e6, v[8] / n / 1e6,
                      v[11] / n / 1e6, (unsigned long long)v[9], v[10] / 1e6);
            prof_t = now; prof_n = presents;
        }
    }
    return 0;
}
