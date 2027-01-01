// The queue and the swap chain.
//
// vkQueueSubmit commits the Metal command buffers the command buffers recorded, in order, on the one Metal queue; the
// last carries the argument ring's mark and the fence's signal. One queue runs everything in submission order, so
// semaphores need nothing. A swap chain's images are textures of ours; vkQueuePresentKHR copies the image into the
// layer's next drawable (rn_frame.m's present) and presents it. Acquire hands out the images in turn: the copy of an
// image is committed before anything drawn into it later.
// The copy has a Metal 4 queue of its own (rn_mtl.m; RT_RN_PRESENT_QUEUE=0: the game's, as above). It waits for
// what the game's queue was given before the present (an event); the game's queue never waits for it or for a
// drawable. An image handed out again waits on the CPU, at acquire, for its last copy (at most a second).
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#include <pthread.h>
#include "idm.h"
#include <mach/mach.h>
#include <sys/sysctl.h>

static pthread_mutex_t submit_mu = PTHREAD_MUTEX_INITIALIZER;

// ---------------- submission ----------------
// vkQueueSubmit and vkQueueSubmit2 (vk12.m) as batches. Binary semaphores need nothing (one queue, in order). A
// timeline semaphore's wait for a value nothing has scheduled yet waits on the CPU before the lock (vk12.m); its
// signal goes on the last command buffer gathered when its batch ends, or, with none, into the queue after what is
// committed.
static void commit_gathered(void **cbs, uint32_t *ncb) {
    for (uint32_t j = 0; j < *ncb; j++) { idm_cbw_committed(cbs[j]); idm_try_commit(cbs[j]); rn_cb_commit(cbs[j]); }
    *ncb = 0;
}
// IDM_SUBMIT_TRACE=1 (debugging): each submit, present and wait with its thread, queue and semaphores, into the log
bool idm_sync_trace(void) { static int on = -1; if (on < 0) { const char *e = getenv("IDM_SUBMIT_TRACE"); on = e && *e == '1'; } return on; }
static void trace_submit(VkQueue q, uint32_t nb, const IdmBatch *bt, VkFence fence) {
    for (uint32_t i = 0; i < nb; i++) {
        char t[600]; int n = 0;
        for (uint32_t w = 0; w < bt[i].nwait && n < 260; w++) { RnSync *s = (RnSync *)bt[i].wait[w]; bool tl = idm_tl_is(s);
            n += snprintf(t + n, sizeof t - n, " wait %s%04lx=%llu(sched %llu)", tl ? "T" : "b", ((uintptr_t)s >> 4) & 0xffff, tl && bt[i].wait_val ? bt[i].wait_val[w] : 0ull, (unsigned long long)s->next); }
        for (uint32_t w = 0; w < bt[i].nsig && n < 540; w++) { RnSync *s = (RnSync *)bt[i].sig[w]; bool tl = idm_tl_is(s);
            n += snprintf(t + n, sizeof t - n, " signal %s%04lx=%llu", tl ? "T" : "b", ((uintptr_t)s >> 4) & 0xffff, tl && bt[i].sig_val ? bt[i].sig_val[w] : 0ull); }
        t[n] = 0;
        uint64_t th; pthread_threadid_np(NULL, &th);
        fprintf(stderr, "[trace] %.3f ms t%llu q%04lx submit %u cb%s%s\n", rn_now() / 1e6, (unsigned long long)th % 10000, ((uintptr_t)q >> 4) & 0xffff, bt[i].ncb, t, fence ? " fence" : "");
    }
}
// A batch may wait for a timeline value that nothing has signaled or scheduled yet: vkQueueSubmit returns at once then,
// and the batch, with all that follows on its queue, is kept here until the signal is in (2026-12-17: NVIDIA's frame
// generation plugin holds the game's queue that way for work its own thread submits later; waiting inside the submit
// kept that thread from it). IDM_DEFER=0: waits inside the submit as before.
typedef struct Pend {
    struct Pend *next; VkQueue q; uint64_t id;
    IdmBatch b; RnSync *f; uint64_t fv;     // a batch, and the fence's value when the fence is on it
    IdmSwapchain *sc; uint32_t idx;         // or a present
} Pend;
static Pend *pend, **pend_end = &pend; static uint64_t pend_ids, pend_n, pend_most;
static bool defer_on(void) { static int on = -1; if (on < 0) { const char *e = getenv("IDM_DEFER"); on = !(e && *e == '0'); } return on; }
static void present_one(IdmSwapchain *s, uint32_t idx, id<CAMetalDrawable> dr);
static void present_gate(const IdmBatch *waits);
// ---- the second queue family beside the first (idm.h): which order a semaphore's last signal came from ----
// 0 the main order (also a second-family command buffer in line), 1 the second family's own, 3 not known (both).
#define STREAM_N 2048
static struct { const void *s; uint8_t st; } stream_tab[STREAM_N];
static uint32_t stream_slot(const void *s) { return (uint32_t)((((uintptr_t)s >> 4) * 2654435761u) % STREAM_N); }
static uint8_t stream_of(const void *s) {
    if (idm_tl_is((RnSync *)s)) return 3;   // (a timeline semaphore's values come from any batch: both orders)
    for (uint32_t i = 0, k = stream_slot(s); i < 8; i++, k = (k + 1) % STREAM_N) if (stream_tab[k].s == s) return stream_tab[k].st;
    return 3;
}
static void stream_set(const void *s, uint8_t st) {
    uint32_t k = stream_slot(s);
    for (uint32_t i = 0; i < 8; i++) { uint32_t j = (k + i) % STREAM_N; if (stream_tab[j].s == s || !stream_tab[j].s) { stream_tab[j].s = s; stream_tab[j].st = st; return; } }
    stream_tab[k].s = s; stream_tab[k].st = st;   // (full here: the oldest of the row is forgotten and reads as not known)
}
// what a batch has to wait for across the orders: bit 1 a gate for its second-family command buffers, bit 0 one for the others
static int batch_gates(const IdmBatch *b, uint8_t *sig_stream) {
    bool side = false, main_ = false;
    for (uint32_t k = 0; k < b->ncb; k++) { IdmCmd *ic = (IdmCmd *)b->cb[k]; if (!ic || !ic->closed) continue; if (ic->stream == 2) side = true; else main_ = true; }
    int g = 0;
    static int nogate = -1; if (nogate < 0) { const char *e = getenv("IDM_ASYNC_NOGATE"); nogate = e && *e == '1'; if (nogate) IDM_LOG("IDM_ASYNC_NOGATE=1: no gates between the orders (debugging: the order test must fail)\n"); }
    for (uint32_t w = 0; w < b->nwait && !nogate; w++) { if (!b->wait[w]) continue; uint8_t st = stream_of((const void *)b->wait[w]); if (side && st != 1) g |= 2; if (main_ && st != 0) g |= 1; }
    *sig_stream = side && !main_ ? 1 : main_ && !side ? 0 : 3;
    return g;
}
static void submit_locked(uint32_t nb, const IdmBatch *bt, RnSync *f, uint64_t fv, dispatch_semaphore_t __strong *strict) {
    void *cbs[256]; uint32_t ncb = 0;
    dispatch_semaphore_t strict_done = nil;
    @autoreleasepool {
    for (uint32_t i = 0; i < nb; i++) {
        uint8_t sig_stream; int gates = batch_gates(&bt[i], &sig_stream);
        if (gates && ncb > 250) commit_gathered(cbs, &ncb);
        for (int g = 2; g; g >>= 1) if (gates & g) { void *gc = idm_gate(g == 2); if (gc) cbs[ncb++] = gc; }   // (in commit order: before this batch's own)
        for (uint32_t g = 0; g < bt[i].nsig; g++) if (bt[i].sig[g]) stream_set((const void *)bt[i].sig[g], sig_stream);
        uint32_t from = ncb;
        for (uint32_t k = 0; k < bt[i].ncb; k++) {
            IdmCmd *ic = (IdmCmd *)bt[i].cb[k];
            if (!ic) continue;
            if (!ic->closed) {
                IDM_ONCE(8, "a command buffer submitted %s (skipped: it is recorded for one submit)\n",
                         ic->submits ? "again without being recorded again" : "before it was ended");
                continue;
            }
            for (uint32_t j = 0; j < ic->nchain; j++) idm_watch_submit(ic->chain[j]);
            idm_watch_submit(ic->closed);
            if (idm_drawlog_active) idm_drawlog_submit(ic);   // IDM_DRAW_LOG (drawlog.m, debugging)
            idm_cmd_tables_refresh(ic);   // large tables the game changed after recording: as they are now, before the GPU runs
            idm_cmd_late_refresh(ic);     // and the small sets
            idm_args_submit(ic);
            idm_icb_submit(ic);
            for (uint32_t j = 0; j <= ic->nchain; j++) {
                if (ncb == 256) { idm_prof_batch(&bt[i], cbs + from, ncb - from); commit_gathered(cbs, &ncb); from = 0; }   // (more than a submit is likely to hold: commit what is gathered so far)
                cbs[ncb++] = j < ic->nchain ? ic->chain[j] : ic->closed;
            }
            ic->nchain = 0;
            ic->closed = NULL;
            ic->submits++;
        }
        idm_prof_batch(&bt[i], cbs + from, ncb - from);
        for (uint32_t g = 0; bt[i].sig_val && g < bt[i].nsig; g++) {
            RnSync *s = (RnSync *)bt[i].sig[g];
            if (!idm_tl_is(s)) continue;
            uint64_t v = bt[i].sig_val[g];
            idm_tl_scheduled(s, v);
            commit_gathered(cbs, &ncb);   // Metal 4: the queue signals once what is committed before has run
            rn_queue_signal(s->event, v);
        }
    }
        void *last = ncb ? cbs[ncb - 1] : NULL;
        if (last && (idm_strict() & 2)) {   // IDM_STRICT bit 2: wait below, after the lock, until the GPU has finished it
            strict_done = dispatch_semaphore_create(0); *strict = strict_done;
            dispatch_semaphore_t sd = strict_done;
            rn_cb_done(last, ^(double t0, double t1, NSError *err) { (void)t0; (void)t1; (void)err; dispatch_semaphore_signal(sd); });
        }
        // Metal 4: the ring's mark and the fence are signalled by the queue, after the command buffers are committed
        uint32_t n = ncb;
        commit_gathered(cbs, &ncb);
        if (last) idm_submit_mark(NULL);
        if (f) {
            uint64_t v = fv ? fv : ++f->next;
            rn_queue_signal(f->event, v);
            f->target = v;
            idm_fw_note(IDM_FW_SUBMIT, f, v, n);
        } else idm_fw_note(IDM_FW_SUBMIT, NULL, 0, n);
    }
}
static bool pend_signals(const Pend *until, const void *sem) {   // a batch kept back (before `until`) signals this binary semaphore
    for (const Pend *p = pend; p && p != until; p = p->next)
        for (uint32_t g = 0; g < p->b.nsig; g++) if ((const void *)p->b.sig[g] == sem) return true;
    return false;
}
static bool pend_ready(const Pend *until, const IdmBatch *b) {
    for (uint32_t w = 0; w < b->nwait; w++) {
        RnSync *s = (RnSync *)b->wait[w];
        if (!s) continue;
        if (b->wait_val && idm_tl_is(s)) { if (!idm_tl_reached(s, b->wait_val[w])) return false; }
        else if (until != pend && pend && pend_signals(until, s)) return false;
    }
    return true;
}
static bool pend_queue_busy(const Pend *until, VkQueue q) {
    for (const Pend *p = pend; p && p != until; p = p->next) if (p->q == q) return true;
    return false;
}
static void pend_run(void) {   // under the lock: what has become ready, each queue in its order, until nothing more does
    for (bool again = pend != NULL; again;) {
        again = false;
        for (Pend **at = &pend; *at;) {
            Pend *p = *at;
            if (pend_queue_busy(p, p->q) || !pend_ready(p, &p->b)) { at = &p->next; continue; }
            *at = p->next; if (!*at) pend_end = at;
            pend_n--; again = true;
            if (p->sc) { present_gate(&p->b); present_one(p->sc, p->idx, nil); }
            else { dispatch_semaphore_t none = nil; submit_locked(1, &p->b, p->f, p->fv, &none); }
            free(p);
        }
    }
}
static void pend_force(uint64_t id) {   // (a signal that never comes: after 5 s it goes on without it, as before)
    for (Pend *p = pend; p; p = p->next) if (p->id == id) {
        for (uint32_t w = 0; w < p->b.nwait; w++) { RnSync *s = (RnSync *)p->b.wait[w];
            if (s && p->b.wait_val && idm_tl_is(s) && !idm_tl_reached(s, p->b.wait_val[w]))
                IDM_ONCE(8, "timeline: a batch was kept 5 s for value %llu (now scheduled %llu): submitted without it\n", (unsigned long long)p->b.wait_val[w], (unsigned long long)s->next); }
        p->b.nwait = 0; break;
    }
    pend_run();
}
static void pend_add(VkQueue q, const IdmBatch *b, RnSync *f, IdmSwapchain *sc, uint32_t idx) {
    size_t n = sizeof(Pend) + b->ncb * 8 + (b->nwait + b->nsig) * 16;
    Pend *p = calloc(1, n); uint64_t *x = (uint64_t *)(p + 1);
#define KEEP(field, count) if (b->field) { memcpy(x, b->field, (count) * 8); p->b.field = (void *)x; x += (count); }
    p->b.ncb = b->ncb; p->b.nwait = b->nwait; p->b.nsig = b->nsig;
    KEEP(cb, b->ncb) KEEP(wait, b->nwait) KEEP(wait_val, b->nwait) KEEP(sig, b->nsig) KEEP(sig_val, b->nsig)
#undef KEEP
    p->q = q; p->id = ++pend_ids; p->sc = sc; p->idx = idx;
    if (f) { p->f = f; p->fv = f->target = ++f->next; }   // (not signaled until it has run)
    *pend_end = p; pend_end = &p->next;
    if (++pend_n > pend_most) { pend_most = pend_n; IDM_ONCE(12, "submits kept until their timeline signal is in: %llu at once\n", (unsigned long long)pend_n); }
    uint64_t id = p->id;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        pthread_mutex_lock(&submit_mu);
        for (Pend *e = pend; e; e = e->next) if (e->id == id) { pend_force(id); break; }
        pthread_mutex_unlock(&submit_mu);
    });
}
void idm_pend_signaled(void) {   // the host signaled a timeline semaphore (vk12.m)
    if (!pend) return;
    pthread_mutex_lock(&submit_mu); pend_run(); pthread_mutex_unlock(&submit_mu);
}
void idm_pend_drain(VkQueue q) {   // before a wait for a queue, or for all (NULL): what is kept back has to be in first
    for (int i = 0; i < 60000; i++) {
        pthread_mutex_lock(&submit_mu); pend_run();
        bool busy = q ? pend_queue_busy(NULL, q) : pend != NULL;
        pthread_mutex_unlock(&submit_mu);
        if (!busy) return;
        usleep(100);
    }
}
VkResult idm_submit(VkQueue q, uint32_t nb, const IdmBatch *bt, VkFence fence) {
    idm_cur_cmd = __func__;
    if (idm_sync_trace()) trace_submit(q, nb, bt, fence);
    RnSync *f = (RnSync *)fence;
    dispatch_semaphore_t strict_done = nil;
    static int delay = -1;
    if (delay < 0) { const char *e = getenv("IDM_SUBMIT_DELAY"); delay = e && *e ? atoi(e) : 0; if (delay) IDM_LOG("IDM_SUBMIT_DELAY: each submit waits %d ms (debugging)\n", delay); }
    if (delay) usleep((useconds_t)delay * 1000);
    if (!defer_on())
        for (uint32_t i = 0; i < nb; i++)
            for (uint32_t w = 0; bt[i].wait_val && w < bt[i].nwait; w++)
                if (idm_tl_is((void *)bt[i].wait[w])) idm_tl_wait_scheduled((void *)bt[i].wait[w], bt[i].wait_val[w]);
    pthread_mutex_lock(&submit_mu);
    bool now = true;
    if (defer_on()) { now = !pend_queue_busy(NULL, q); for (uint32_t i = 0; i < nb && now; i++) now = pend_ready(NULL, &bt[i]); }
    if (now) submit_locked(nb, bt, f, 0, &strict_done);
    else for (uint32_t i = 0; i < nb; i++) {   // batch by batch: those before the one that waits still go
        RnSync *bf = i + 1 == nb ? f : NULL;
        if (!pend_queue_busy(NULL, q) && pend_ready(NULL, &bt[i])) submit_locked(1, &bt[i], bf, 0, &strict_done);
        else pend_add(q, &bt[i], bf, NULL, 0);
    }
    if (pend) pend_run();
    pthread_mutex_unlock(&submit_mu);
    if (strict_done && dispatch_semaphore_wait(strict_done, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)))
        IDM_ONCE(8, "IDM_STRICT: a submit not finished after 2 s; going on\n");
    if (rn_lost) { IDM_ONCE(1, "vkQueueSubmit answers VK_ERROR_DEVICE_LOST from now on (the GPU queue was given up)\n"); return VK_ERROR_DEVICE_LOST; }
    return VK_SUCCESS;
}
VkResult VKAPI_CALL idm_QueueSubmit(VkQueue q, uint32_t n, const VkSubmitInfo *si, VkFence fence) {
    IdmBatch b[n ? n : 1];
    for (uint32_t i = 0; i < n; i++) {
        const VkTimelineSemaphoreSubmitInfo *tl = NULL;
        for (const VkBaseInStructure *x = si[i].pNext; x; x = x->pNext)
            if (x->sType == VK_STRUCTURE_TYPE_TIMELINE_SEMAPHORE_SUBMIT_INFO) tl = (const VkTimelineSemaphoreSubmitInfo *)x;
        b[i] = (IdmBatch){si[i].commandBufferCount, si[i].pCommandBuffers,
            si[i].waitSemaphoreCount, si[i].pWaitSemaphores,
            tl && tl->waitSemaphoreValueCount >= si[i].waitSemaphoreCount ? tl->pWaitSemaphoreValues : NULL,
            si[i].signalSemaphoreCount, si[i].pSignalSemaphores,
            tl && tl->signalSemaphoreValueCount >= si[i].signalSemaphoreCount ? tl->pSignalSemaphoreValues : NULL};
    }
    return idm_submit(q, n, b, fence);
}
VkResult VKAPI_CALL idm_QueueWaitIdle(VkQueue q) {
    idm_pend_drain(q);
    @autoreleasepool { rn_wait_idle(); }
    return VK_SUCCESS;
}

// ---------------- swap chains ----------------
static bool layer_format(MTLPixelFormat pf) {
    return pf == MTLPixelFormatBGRA8Unorm || pf == MTLPixelFormatBGRA8Unorm_sRGB || pf == MTLPixelFormatRGBA16Float ||
           pf == MTLPixelFormatRGB10A2Unorm || pf == MTLPixelFormatBGR10A2Unorm;
}
static RnImage *swap_image(VkFormat f, MTLPixelFormat pf, uint32_t w, uint32_t h, VkImageUsageFlags usage) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:w height:h mipmapped:NO];
    d.storageMode = MTLStorageModePrivate;
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
    if (pf != MTLPixelFormatBGRA8Unorm_sRGB) d.usage |= MTLTextureUsageShaderWrite;
    if (rn_untracked()) d.hazardTrackingMode = MTLHazardTrackingModeUntracked;
    RnImage *im = calloc(1, sizeof *im);
    im->ci = (VkImageCreateInfo){.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .imageType = VK_IMAGE_TYPE_2D, .format = f,
        .extent = {w, h, 1}, .mipLevels = 1, .arrayLayers = 1, .samples = VK_SAMPLE_COUNT_1_BIT, .usage = usage};
    im->format = (uint32_t)pf;
    im->desc = RN_RETAIN(d);
    im->tex = RN_RETAIN([RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newTextureWithDescriptor:d]);
    rn_resident(im->tex, true);
    return im;
}
static void swap_free(IdmSwapchain *s) {
    if (!s) return;
    for (uint32_t i = 0; i < s->n; i++) if (s->img[i]) {
        rn_defer_retire(s->img[i]->tex);
        RN_RELEASE(s->img[i]->desc);
        free(s->img[i]);
    }
    free(s);
}

VkResult VKAPI_CALL idm_CreateSwapchainKHR(VkDevice d, const VkSwapchainCreateInfoKHR *ci, const VkAllocationCallbacks *a, VkSwapchainKHR *out) {
    (void)d; (void)a;
    idm_rt_gate("at swap chain creation");   // rtdiag.m, IDM_LOG=1
    idm_hud_line();   // The driver's name on the Metal HUD (hudline.m)
    IdmSwapchain *old = (IdmSwapchain *)ci->oldSwapchain;
    if (old) old->retired = true;
    IdmSwapchain *s = calloc(1, sizeof *s);
    s->surface = (RnSurface *)ci->surface;
    s->format = ci->imageFormat;
    s->pf = rn_mtl_format(ci->imageFormat);
    s->extent = ci->imageExtent;
    s->mode = ci->presentMode;
    s->n = MIN(MAX(ci->minImageCount, 2u), 4u);
    if (!layer_format((MTLPixelFormat)s->pf)) IDM_LOG("swap chain: format %d (Metal %u) is not one a layer shows\n", ci->imageFormat, s->pf);
    @autoreleasepool {
        for (uint32_t i = 0; i < s->n; i++) s->img[i] = swap_image(s->format, (MTLPixelFormat)s->pf, s->extent.width, s->extent.height, ci->imageUsage);
        CAMetalLayer *layer = s->surface ? (__bridge CAMetalLayer *)s->surface->layer : nil;
        if (layer) {
            if (layer_format((MTLPixelFormat)s->pf)) layer.pixelFormat = (MTLPixelFormat)s->pf;
            layer.framebufferOnly = NO;   // the drawable is a copy destination
            layer.drawableSize = CGSizeMake(s->extent.width, s->extent.height);
            layer.displaySyncEnabled = s->mode == VK_PRESENT_MODE_FIFO_KHR || s->mode == VK_PRESENT_MODE_FIFO_RELAXED_KHR;
            layer.maximumDrawableCount = 3;
            // The colour space the game asked for (the renderer offers sRGB and HDR10 for A2B10G10R10): HDR10 is PQ-encoded
            // Rec.2020, shown as ITU-R 2100 PQ with extended dynamic range, as rn_frame.m does; with no EDR headroom
            // (HDR off for the display in System Settings) macOS tone-maps it to SDR.
            s->hdr = ci->imageColorSpace == VK_COLOR_SPACE_HDR10_ST2084_EXT;
            if (s->hdr && s->pf != MTLPixelFormatRGB10A2Unorm && s->pf != MTLPixelFormatBGR10A2Unorm)
                IDM_LOG("swap chain: HDR10 asked with format %d, not a 10-bit one\n", ci->imageFormat);
            if (ci->imageColorSpace != VK_COLOR_SPACE_SRGB_NONLINEAR_KHR && !s->hdr)
                IDM_LOG("swap chain: colour space %d is shown as sRGB\n", ci->imageColorSpace);
            layer.wantsExtendedDynamicRangeContent = s->hdr;
            CGColorSpaceRef cs = CGColorSpaceCreateWithName(s->hdr ? kCGColorSpaceITUR_2100_PQ : kCGColorSpaceSRGB);
            layer.colorspace = cs; CGColorSpaceRelease(cs);
            idm_swap_hdr_metadata(s);
        } else IDM_LOG("swap chain: the surface has no layer\n");
    }
    IDM_LOG("swap chain: %ux%u, %u images, format %d, %s, present mode %d\n", s->extent.width, s->extent.height, s->n, s->format,
            s->hdr ? "HDR10 (PQ, Rec.2020)" : "SDR", s->mode);
    *out = (VkSwapchainKHR)s;
    return VK_SUCCESS;
}
extern float rn_hdr_max_nits, rn_hdr_min_nits;
void idm_swap_hdr_metadata(IdmSwapchain *s) {
    CAMetalLayer *layer = s && s->surface ? (__bridge CAMetalLayer *)s->surface->layer : nil;
    if (!layer) return;
    @autoreleasepool {
        layer.EDRMetadata = s->hdr ? [CAEDRMetadata HDR10MetadataWithMinLuminance:rn_hdr_min_nits maxLuminance:rn_hdr_max_nits
                                                               opticalOutputScale:100] : nil;
    }
}
void VKAPI_CALL idm_DestroySwapchainKHR(VkDevice d, VkSwapchainKHR s, const VkAllocationCallbacks *a) {
    (void)d; (void)a;
    idm_pend_drain(NULL);
    @autoreleasepool { swap_free((IdmSwapchain *)s); }
}
VkResult VKAPI_CALL idm_GetSwapchainImagesKHR(VkDevice d, VkSwapchainKHR sw, uint32_t *count, VkImage *out) {
    (void)d;
    IdmSwapchain *s = (IdmSwapchain *)sw;
    if (!out) { *count = s->n; return VK_SUCCESS; }
    uint32_t n = MIN(*count, s->n);
    for (uint32_t i = 0; i < n; i++) out[i] = (VkImage)s->img[i];
    *count = n;
    return n < s->n ? VK_INCOMPLETE : VK_SUCCESS;
}
VkResult VKAPI_CALL idm_AcquireNextImageKHR(VkDevice d, VkSwapchainKHR sw, uint64_t timeout, VkSemaphore sem, VkFence fence, uint32_t *index) {
    (void)d; (void)timeout; (void)sem;
    IdmSwapchain *s = (IdmSwapchain *)sw;
    if (s->retired) return VK_ERROR_OUT_OF_DATE_KHR;
    if (rn_lost) return VK_ERROR_DEVICE_LOST;
    *index = s->next;
    s->next = (s->next + 1) % s->n;
    {   // The image's last copy into its drawable (the present's queue) has run before the game draws into it again
        static _Atomic uint64_t late; uint64_t cv = s->copy_val[*index];
        if (cv && !rn_present_wait(cv, 0)) {
            uint64_t t0 = rn_now(); bool ok = rn_present_wait(cv, 1000);
            if (!ok) { late++; char w[16]; rn_wall(w);
                       IDM_ONCE(40, "acquire (at %s): image %u's copy to its drawable has not run after 1 s (%llu times so far): the present's queue waits; going on\n", w, *index, (unsigned long long)late); }
            else if (rn_now() - t0 > 100000000ull) IDM_ONCE(40, "acquire: waited %.0f ms for image %u's copy to its drawable\n", (rn_now() - t0) / 1e6, *index);
        }
    }
    RnSync *f = (RnSync *)fence;
    if (f) f->target = 0;   // signaled now: the image is ready once what was committed before runs
    if (f) idm_fw_note(IDM_FW_ACQUIRE, f, 0, 0);
    return VK_SUCCESS;
}
VkResult VKAPI_CALL idm_AcquireNextImage2KHR(VkDevice d, const VkAcquireNextImageInfoKHR *ai, uint32_t *index) {
    return idm_AcquireNextImageKHR(d, ai->swapchain, ai->timeout, ai->semaphore, ai->fence, index);
}

static void present_gate(const IdmBatch *waits) {   // under the lock: the picture may come from the second family's own order
    bool need = false;
    for (uint32_t w = 0; w < waits->nwait && !need; w++) need = waits->wait[w] && stream_of((const void *)waits->wait[w]) != 0;
    if (need) { void *gc = idm_gate(false); uint32_t n = 1; if (gc) commit_gathered(&gc, &n); }
}
// Memory every 600 frames (the M4 slows down a minute or two into the Great Circle and recovers after a reload;
// 1 GB more was seen after quitting to the menu and going on). GPU: what the Metal device has allocated (every
// buffer, texture and heap of Kiln's and the game's). Process: its footprint (what Activity Monitor shows as Memory:
// the game, Wine and Kiln). Mac: swap in use, memory compressed, free. Each with its change since the last line.
// IDM_MEM_LINE=0: off.
void idm_m4_mem_line(const char *why);
static void mem_line(double nfr) {
    static int on = -1;
    if (on < 0) { const char *e = getenv("IDM_MEM_LINE"); on = !(e && !strcmp(e, "0")); }
    if (!on || nfr <= 0) return;
    static double l_gpu = -1, l_fp = -1;
    double gpu = (double)RN_OBJ(id<MTLDevice>, rn_gpu.mtl).currentAllocatedSize / 1073741824.0;
    task_vm_info_data_t ti; mach_msg_type_number_t n = TASK_VM_INFO_COUNT; double fp = 0;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&ti, &n) == KERN_SUCCESS) fp = (double)ti.phys_footprint / 1073741824.0;
    struct xsw_usage sw = {0}; size_t sl = sizeof sw; sysctlbyname("vm.swapusage", &sw, &sl, NULL, 0);
    vm_statistics64_data_t vs; mach_msg_type_number_t vn = HOST_VM_INFO64_COUNT; vm_size_t page = 0; double comp = 0, freeg = 0;
    if (host_page_size(mach_host_self(), &page) == KERN_SUCCESS && host_statistics64(mach_host_self(), HOST_VM_INFO64, (host_info64_t)&vs, &vn) == KERN_SUCCESS) {
        comp = (double)vs.compressor_page_count * page / 1073741824.0;
        freeg = (double)(vs.free_count + vs.inactive_count + vs.purgeable_count) * page / 1073741824.0;
    }
    IDM_LOG("memory: GPU %.2f GiB (%+.2f), process %.2f GiB (%+.2f); Mac: swap %.2f GiB, compressed %.2f GiB, free %.2f GiB (IDM_MEM_LINE=0: off)\n",
            gpu, l_gpu < 0 ? 0.0 : gpu - l_gpu, fp, l_fp < 0 ? 0.0 : fp - l_fp, (double)sw.xsu_used / 1073741824.0, comp, freeg);
    l_gpu = gpu; l_fp = fp;
    idm_m4_mem_line("");
}
// The driver's own memory, beside the line above (and at level loads and device destroy: the
// highest of each). Allocators: Metal 4 command allocators made, idle in the pool and the memory those hold;
// command buffers live; the residency set; the sparse buffers' page heaps and what is mapped in them; the argument
// ring's overflow buffers; objects waiting to be released; queue barriers a frame.
static uint64_t m4_peak[8];
void idm_m4_mem_line(const char *why) {
    uint64_t a[6], rs[2]; rn_mtl_stats(a); rn_resident_stats(rs);
    extern _Atomic int64_t rn_mem_sparse_heaps, rn_mem_sparse_mapped; extern uint64_t idm_queue_barriers(void); extern uint32_t idm_spill_count(void);
    uint64_t v[8] = { a[3], a[5], rs[0], rs[1], (uint64_t)MAX(rn_mem_sparse_heaps, 0), (uint64_t)MAX(rn_mem_sparse_mapped, 0), idm_spill_count(), rn_defer_pending() };
    for (int i = 0; i < 8; i++) if (v[i] > m4_peak[i]) m4_peak[i] = v[i];
    static uint64_t lqb, lrc[2]; uint64_t qb = idm_queue_barriers(), rc[2]; rn_resident_commit_stats(rc);
    uint32_t nunsub = 0; uint64_t old_ms = rn_cb_oldest_unsubmitted_ms(&nunsub);
    IDM_LOG("memory (Metal 4)%s: allocators %llu made, %llu dropped, %llu idle holding %.1f MB; command buffers %llu live; residency set %llu allocations, %.2f GiB; "
            "sparse page heaps %.1f MB, mapped %.1f MB; argument overflow buffers %llu (64 MB each); releases waiting %llu; queue barriers %llu since the last line; "
            "residency set committed %llu times, %.1f ms; %u command buffers made and not submitted, the oldest %.1f s old\n",
            why, (unsigned long long)a[0], (unsigned long long)a[1], (unsigned long long)a[2], a[3] / 1048576.0, (unsigned long long)a[5],
            (unsigned long long)rs[0], rs[1] / 1073741824.0, v[4] / 1048576.0, v[5] / 1048576.0, (unsigned long long)v[6], (unsigned long long)v[7],
            (unsigned long long)(qb - lqb), (unsigned long long)(rc[0] - lrc[0]), (rc[1] - lrc[1]) / 1e6, nunsub, old_ms / 1000.0);
    lqb = qb; memcpy(lrc, rc, sizeof lrc);
}
void idm_m4_mem_peaks(void) {   // device destroy
    IDM_LOG("memory (Metal 4) highest: idle allocators %.1f MB, command buffers %llu live, residency set %llu allocations / %.2f GiB, sparse page heaps %.1f MB "
            "(mapped %.1f MB), overflow buffers %llu, releases waiting %llu\n", m4_peak[0] / 1048576.0, (unsigned long long)m4_peak[1], (unsigned long long)m4_peak[2],
            m4_peak[3] / 1073741824.0, m4_peak[4] / 1048576.0, m4_peak[5] / 1048576.0, (unsigned long long)m4_peak[6], (unsigned long long)m4_peak[7]);
}
static void present_one(IdmSwapchain *s, uint32_t idx, id<CAMetalDrawable> dr) {   // under the lock
        if (rn_lost) return;   // (the queue was given up; nothing more is shown)
        if (idx < s->n && s->surface && s->surface->layer) @autoreleasepool {
            CAMetalLayer *layer = (__bridge CAMetalLayer *)s->surface->layer;
            if (!dr) dr = [layer nextDrawable];
            id<MTLTexture> src = RN_OBJ(id<MTLTexture>, s->img[idx]->tex);
            if (dr && src) {
                void *cb = rn_cb_new();
                id<MTL4ComputeCommandEncoder> b = (__bridge_transfer id<MTL4ComputeCommandEncoder>)rn_cb_encoder(cb, RN_ENC_BLIT, nil, NULL);
                id<MTL4CommandQueue> pq = (__bridge id<MTL4CommandQueue>)rn_mtl_present_queue();   // The present's own queue
                if (!pq) rn_order_begin((__bridge void *)b, RN_ENC_BLIT);   // (the order fence belongs to the game's queue)
                NSUInteger w = MIN(src.width, dr.texture.width), h = MIN(src.height, dr.texture.height);
                if (dr.texture.pixelFormat == src.pixelFormat)
                    [b copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1)
                             toTexture:dr.texture destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
                else IDM_ONCE(4, "present: the image's format %lu is not the layer's %lu (not shown)\n",
                              (unsigned long)src.pixelFormat, (unsigned long)dr.texture.pixelFormat);
                static _Atomic uint64_t shown; uint64_t sf = ++shown;
                id<MTLTexture> shot = nil;
                idm_drawlog_present(sf);   // IDM_DRAW_LOG (drawlog.m, debugging): may ask for this present's picture
                if (idm_shot_due(sf)) {   // IDM_SHOT: a copy of what is shown, saved once the GPU has written it (dump.m)
                    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:src.pixelFormat width:w height:h mipmapped:NO];
                    td.storageMode = MTLStorageModeShared; td.usage = MTLTextureUsageShaderRead;
                    shot = [src.device newTextureWithDescriptor:td];
                    if (shot) { rn_resident((__bridge void *)shot, true); rn_resident_commit(); }   // (without it the copy faults on the GPU, the picture is empty and other programs' work times out)
                    if (shot) [b copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1)
                                       toTexture:shot destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
                }
                if (!pq) rn_order_end((__bridge void *)b, RN_ENC_BLIT);
                [b endEncoding];
                if (idm_sync_trace()) [dr addPresentedHandler:^(id<MTLDrawable> x) { fprintf(stderr, "[trace] on screen f%llu at %.3f ms\n", (unsigned long long)sf, x.presentedTime * 1e3); }];
                if (shot) rn_cb_done(cb, ^(double t0, double t1, NSError *err) { (void)t0; (void)t1; (void)err; idm_shot_save(shot, sf); rn_resident((__bridge void *)shot, false); });
                // Metal 4 (rn_frame.m's): the queue waits for the drawable, signals it after the copy; then it is presented
                static __weak CAMetalLayer *resident_layer;
                if (resident_layer != layer) { rn_mtl_residency((__bridge void *)layer.residencySet); resident_layer = layer; }
                id<MTL4CommandQueue> q = pq ? pq : (__bridge id<MTL4CommandQueue>)rn_mtl_queue4();
                if (pq) rn_present_after_game();   // (the copy starts once the frame's work on the game's queue has run)
                [q waitForDrawable:dr]; rn_qstep(RN_QS_WAIT_DRAWABLE, pq != nil, sf, 0);
                if (pq) rn_cb_commit_present(cb); else rn_cb_commit(cb);
                [q signalDrawable:dr]; rn_qstep(RN_QS_SIGNAL_DRAWABLE, pq != nil, sf, 0);
                [dr present]; rn_qstep(RN_QS_PRESENT, pq != nil, sf, 0);
                if (pq) s->copy_val[idx] = rn_present_copy_done();
                idm_submit_mark(NULL);
                rn_defer_drain();   // (large objects whose command buffers have run: released now)
                idm_fw_note(IDM_FW_PRESENT, NULL, idx, 1);
            } else { IDM_ONCE(8, "present: no drawable\n"); rn_qstep(RN_QS_NO_DRAWABLE, 0, 0, 0); }
            idm_dump_presented();
            idm_prof_frame();
            idm_try_present();
            static _Atomic uint64_t frames; static uint64_t t0, fr0;
            uint64_t fr = ++frames, now = rn_now();
            idm_diag_frame(fr);   // (ledger.m: the probe buffer's new records, the memory log's and the ledger's lines)
            {   // A level load (a frame 2 s after the last, or the GPU's memory 512 MB other than 60 frames
                // before): both memory lines now and 10 s later
                static uint64_t last_ns, check_fr, again_ns; static double last_gpu = -1;
                bool load = last_ns && now - last_ns > 2000000000ull;
                if (fr - check_fr >= 60) {
                    double g = (double)RN_OBJ(id<MTLDevice>, rn_gpu.mtl).currentAllocatedSize / 1048576.0;
                    if (last_gpu >= 0 && fabs(g - last_gpu) >= 512) load = true;
                    last_gpu = g; check_fr = fr;
                }
                if (load) { mem_line(1); idm_m4_mem_line(" (a level load)"); again_ns = now + 10000000000ull; }
                else if (again_ns && now >= again_ns) { mem_line(1); idm_m4_mem_line(" (10 s after a level load)"); again_ns = 0; }
                last_ns = now;
            }
            if (fr % 600 == 0 || (t0 && now - t0 >= 10000000000ull)) {   // (every 600 frames, or 10 s when slower)
                if (t0) { char w[16]; rn_wall(w); IDM_LOG("present: %llu frames, %.1f fps (at %s)\n", (unsigned long long)fr, (fr - fr0) / ((now - t0) / 1e9), w); }
                t0 = now;
                { extern void rn_rt_time_report(unsigned); rn_rt_time_report((unsigned)(fr - fr0)); }   // (RT_RN_RT_TIME=1 only)
                double nfr = (double)(fr - fr0);
                mem_line(nfr);
                { extern void idm_speed_stats(uint64_t[8]); static uint64_t l[8]; uint64_t v[8]; idm_speed_stats(v);
                  if (nfr > 0) IDM_LOG("a frame: %.1f passes overlap the one before, %.1f wait; %.1f count lists ahead of their pass; %.1f dispatches, "
                                       "%.1f barriers, %.1f between large ones; %.1f encoders of the second queue family, %.1f gates\n", (v[0] - l[0]) / nfr, (v[1] - l[1]) / nfr, (v[2] - l[2]) / nfr,
                                       (v[3] - l[3]) / nfr, (v[4] - l[4]) / nfr, (v[5] - l[5]) / nfr, (v[6] - l[6]) / nfr, (v[7] - l[7]) / nfr);
                  memcpy(l, v, sizeof l); }
                {   // What the count draws asked the GPU to draw (cmd.m, idm_draw_tally)
                    extern void idm_draw_tally(uint64_t[2]); static uint64_t lt[2]; uint64_t t[2]; idm_draw_tally(t);
                    if (nfr > 0 && (t[0] || t[1])) IDM_LOG("count draws a frame: %.0f draws, %.2f million triangles asked for (IDM_DRAW_TALLY=1)\n",
                                                         (t[0] - lt[0]) / nfr, (t[1] - lt[1]) / nfr / 1e6);
                    memcpy(lt, t, sizeof lt);
                }
                {   // The count draws' indirect command buffer (cmd.m, icb_take)
                    extern void idm_icb_stats(uint64_t[5]); static uint64_t li[5]; uint64_t v[5]; idm_icb_stats(v);
                    if (nfr > 0 && v[1]) IDM_LOG("count draws' buffer: %llu commands; a frame takes %.0f; the most held at once %llu (%.0f%%); count draws that "
                                                 "found no room: %llu since the last line, %llu in all\n", (unsigned long long)v[0], (v[1] - li[1]) / nfr,
                                                 (unsigned long long)v[2], 100.0 * v[2] / v[0], (unsigned long long)(v[3] - li[3]), (unsigned long long)v[3]);
                    memcpy(li, v, sizeof li);
                }
                {   // The ray tracing build guard's ring (rn_rt.m) and what the live command allocators hold (rn_mtl.m)
                    extern void rn_rt_guard_use(uint64_t[5]); static uint64_t lg; uint64_t v[5], h[3]; rn_rt_guard_use(v); rn_mtl_held(h);
                    if (nfr > 0 && v[1]) IDM_LOG("ray tracing guard's ring: %.0f MB; a frame takes %.2f MB; held now %.1f MB, the most at once %.1f MB; geometries too large for it: %llu\n",
                                                 v[0] / 1048576.0, (v[1] - lg) / nfr / 1048576.0, v[2] / 1048576.0, v[3] / 1048576.0, (unsigned long long)v[4]);
                    lg = v[1];
                    IDM_LOG("live command allocators: not submitted %.1f MB (as they were taken), in flight %.1f MB; the most of both %.1f MB\n",
                            h[0] / 1048576.0, h[1] / 1048576.0, h[2] / 1048576.0);
                }
                {   // Kiln's guards (cmd.m, shader.m)
                    extern uint64_t idm_nil_slots(uint64_t *, uint64_t *); extern uint32_t idm_clamp_zeroed(uint32_t *, uint64_t[4]); extern uint32_t idm_draw_guard_dropped(void);
                    extern void idm_guard_shaders(uint64_t[4]);
                    static uint64_t ln[3], lc[4]; uint64_t n[3], c[4], g[4]; uint32_t differed = 0;
                    n[0] = idm_nil_slots(&n[1], &n[2]);
                    uint32_t zeroed = idm_clamp_zeroed(&differed, c);
                    idm_guard_shaders(g);
                    if (nfr > 0) IDM_LOG("guards: a frame %.0f empty slots given a placeholder (%.0f textures, %.0f buffers, %.0f samplers); indirect dispatches: "
                                         "%.1f groups, %.1f checked alone, %.1f served by a group; so far %u counts zeroed, %u compared and different, %u draw records left out; "
                                         "shaders: %llu loops capped in %llu, %llu indices guarded in %llu\n",
                                         (n[0] - ln[0] + n[1] - ln[1] + n[2] - ln[2]) / nfr, (n[0] - ln[0]) / nfr, (n[1] - ln[1]) / nfr, (n[2] - ln[2]) / nfr,
                                         (c[0] - lc[0]) / nfr, (c[1] - lc[1]) / nfr, (c[2] - lc[2]) / nfr, zeroed, differed, idm_draw_guard_dropped(),
                                         (unsigned long long)g[0], (unsigned long long)g[1], (unsigned long long)g[2], (unsigned long long)g[3]);
                    { extern void idm_clamp_report(void); idm_clamp_report(); extern void idm_minmax_report(void); idm_minmax_report(); }   // (what was zeroed since the last line)
                    memcpy(ln, n, sizeof ln); memcpy(lc, c, sizeof lc);
                }
                fr0 = fr;
                if (idm_detail) {
                    static uint64_t last_a[5]; uint64_t a[5]; idm_args_stats(a);
                    idm_log_detail("[kiln] command buffers' argument memory: %.1f MB a frame, %llu MB of buffers, %.1f MB with the GPU now; "
                                   "waited for the GPU %llu times, %.0f ms\n", (a[0] - last_a[0]) / 16.0 / nfr, (unsigned long long)a[3],
                                   a[4] / 16.0, (unsigned long long)(a[1] - last_a[1]), (a[2] - last_a[2]) / 1e6);
                    memcpy(last_a, a, sizeof a);   // the last 600 frames' draws, and those skipped; the large tables written
                    static uint64_t last[7]; uint64_t c[7]; idm_draw_stats(c);
                    if (c[1] - last[1] || c[2] - last[2] || c[3] - last[3])
                        idm_log_detail("[kiln] draws: %llu, skipped: %llu with no pipeline (one Metal refused), %llu outside a "
                                       "render pass, %llu with no index buffer\n", (unsigned long long)(c[0] - last[0]),
                                       (unsigned long long)(c[1] - last[1]), (unsigned long long)(c[2] - last[2]), (unsigned long long)(c[3] - last[3]));
                    if (c[4] - last[4] || c[5] - last[5] || c[6] - last[6])
                        idm_log_detail("[kiln] large tables written: %llu when draws were recorded, %llu again at submit (changed "
                                       "after recording), %llu command buffers with more than 64 not followed\n",
                                       (unsigned long long)(c[4] - last[4]), (unsigned long long)(c[5] - last[5]), (unsigned long long)(c[6] - last[6]));
                    memcpy(last, c, sizeof c);
                    static uint64_t last_k[4]; uint64_t kk[4]; idm_record_stats(kk);
                    if (kk[1] - last_k[1] || kk[3] - last_k[3])
                        idm_log_detail("[kiln] records reused: %llu views, %llu samplers; made in all: %llu views, %llu samplers\n",
                                       (unsigned long long)(kk[1] - last_k[1]), (unsigned long long)(kk[3] - last_k[3]),
                                       (unsigned long long)kk[0], (unsigned long long)kk[2]);
                    memcpy(last_k, kk, sizeof kk);
                    static uint64_t last_l[3]; uint64_t l[3]; idm_late_stats(l);
                    if (l[0] - last_l[0] || l[2] - last_l[2])
                        idm_log_detail("[kiln] small sets changed after recording: %llu (%llu in update-after-bind layouts), %s; "
                                       "%llu command buffers with too many to follow\n", (unsigned long long)(l[0] - last_l[0]),
                                       (unsigned long long)(l[1] - last_l[1]), getenv("IDM_LATE_SETS") && !strcmp(getenv("IDM_LATE_SETS"), "0")
                                       ? "not written again (IDM_LATE_SETS=0)" : "written again at submit", (unsigned long long)(l[2] - last_l[2]));
                    memcpy(last_l, l, sizeof l);
                }
            }
        }
}
VkResult VKAPI_CALL idm_QueuePresentKHR(VkQueue q, const VkPresentInfoKHR *pi) {
    idm_cur_cmd = __func__;
    if (idm_sync_trace()) { uint64_t th; pthread_threadid_np(NULL, &th); fprintf(stderr, "[trace] %.3f ms t%llu q%04lx present image %u\n", rn_now() / 1e6, (unsigned long long)th % 10000, ((uintptr_t)q >> 4) & 0xffff, pi->pImageIndices[0]); }
    VkResult all = VK_SUCCESS;
    IdmBatch waits = {.nwait = pi->waitSemaphoreCount, .wait = pi->pWaitSemaphores};
    for (uint32_t i = 0; i < pi->swapchainCount; i++) {
        IdmSwapchain *s = (IdmSwapchain *)pi->pSwapchains[i];
        VkResult r = s->retired ? VK_ERROR_OUT_OF_DATE_KHR : rn_lost ? VK_ERROR_DEVICE_LOST : VK_SUCCESS;   // (a queue given up)
        if (r == VK_SUCCESS) @autoreleasepool {
            pthread_mutex_lock(&submit_mu);
            bool later = defer_on() && pend && (pend_queue_busy(NULL, q) || !pend_ready(NULL, &waits));
            if (later) pend_add(q, &waits, NULL, s, pi->pImageIndices[i]);
            pthread_mutex_unlock(&submit_mu);
            if (!later) {   // the layer may hold its next drawable back until the screen has taken one: other queues go on meanwhile
                id<CAMetalDrawable> dr = s->surface && s->surface->layer ? [(__bridge CAMetalLayer *)s->surface->layer nextDrawable] : nil;
                pthread_mutex_lock(&submit_mu); present_gate(&waits); present_one(s, pi->pImageIndices[i], dr); pthread_mutex_unlock(&submit_mu);
            }
        }
        if (pi->pResults) pi->pResults[i] = r;
        if (r != VK_SUCCESS) all = r;
    }
    return all;
}
