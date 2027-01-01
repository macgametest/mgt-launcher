// Kiln: the GPU pass timer, for finding which passes of a frame the GPU's time goes to (debugging only; nothing
// happens unless RT_RN_GPUPROF is set). After the pass profiler of DOOM Eternal Recomp's rn_debug.m (MIT), which Kiln
// does not compile: a counter sample pair per encoder, named by the first pipeline it runs, is theirs; the split into
// vertex and fragment stage, the copies, the busy time and the targets in the name are ours.
//
//   RT_RN_GPUPROF=1     on; a report every 300 frames
//   RT_RN_GPUPROF=<n>   on; a report every n frames (n > 1)
//   With it, per queue family (0 graphics, 1 compute): submits and GPU time a frame, and for three frames before each
//                       report every submit in order: family, waits, signals, when it ran on the GPU ("gpu order:").
//   RT_RN_GPUPROF_EACH=1  with it: a compute encoder ends when the next dispatch has another pipeline, so every
//                       compute pipeline is timed by itself (more encoders than the game asked for: the sums shift a
//                       little; compare with a run without it). The report then lists 70 kinds.
//
// Every render pass, compute encoder and copy encoder Kiln opens for the game's command buffers gets GPU timestamps
// at its stage boundaries (a render pass: start and end of its vertex stage and of its fragment stage). The times
// are summed per kind of encoder: a render pass by its targets' size, how many colour targets, depth or not, and the
// first pipeline it draws with (the shader hash, as the frame dump names it); a compute encoder by its first
// pipeline. The report says, for the 40 largest, ms per frame, encoders per frame, and draws per frame or dispatches
// per frame with the threads they ran (direct dispatches only; indirect ones are counted, their size is the GPU's).
// Stages of different encoders overlap on the GPU (a pass's vertex stage runs while an earlier pass's fragments are
// shaded), so the sum is more than the frame's GPU time: "busy" is the time at least one timed stage ran.
// Not timed: MetalFX's upscaling, ray tracing's builds and traces (RT_RN_RT_TIME=1 times those), the present.
//
// Metal 4: an encoder takes no sample buffer; timestamps are written into a counter heap by the encoder
// itself (writeTimestampWithGranularity:, precise), one where its work starts (after the waits it was given: the
// order fence, a pass's barriers) and one where it ends; a render pass gets two at its end, after its vertex stage
// and after its fragment stage. So on Metal 4 "vertex" is from the pass's start until its vertex work is done and
// "fragment" from then until its fragments are done: the two add up to the pass's time (on Metal 3 they overlap).
// The timestamps are in the GPU's ticks (MTLDevice queryTimestampFrequency); read from the heap on the CPU when the
// command buffer's commit feedback comes. RT_RN_GPUPROF_RELAXED=1: relaxed timestamps (less exact, may cost less).
#import <Metal/Metal.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include "idm.h"

#define PROF_N 8192        // encoders in flight at most
#define PROF_PER_SB 1024   // encoders a sample buffer (4 samples each: Metal caps a buffer at 4096 timestamps)
static id<MTLCounterSampleBuffer> prof_sb[PROF_N / PROF_PER_SB];
static id<MTL4CounterHeap> prof_heap[PROF_N / PROF_PER_SB];   // Metal 4
static double prof_tick_ns = 1;                               // ns a timestamp tick (Metal 4)
static MTL4TimestampGranularity prof_gran = MTL4TimestampGranularityPrecise;
static void *prof_enc[PROF_N];                                // Metal 4: the encoder a slot times (until it ends)
static uint8_t prof_started[PROF_N];
typedef struct { const char *name; uint16_t w, h; uint8_t kind, ncol, depth, fam; } ProfKey;
static ProfKey prof_e[PROF_N];
static struct ProfWork { uint32_t n, ind; double threads; } prof_w[PROF_N];   // draws or dispatches, indirect ones, threads of the direct ones
static int prof_each;
static _Atomic uint32_t prof_next;
static int prof_state = -1;   // -1 not asked yet, 0 off, 1 on
static int prof_every = 300;
static pthread_mutex_t prof_mu = PTHREAD_MUTEX_INITIALIZER;
static void prof_at_exit(void);

bool idm_prof_on(void) {
    int on = __atomic_load_n(&prof_state, __ATOMIC_ACQUIRE);
    if (on >= 0) return on;
    pthread_mutex_lock(&prof_mu);
    if (prof_state < 0) {
        const char *e = getenv("RT_RN_GPUPROF");
        int v = 0;
        if (e && *e && strcmp(e, "0")) {
            id<MTLDevice> dev = RN_OBJ(id<MTLDevice>, rn_gpu.mtl);
            if (atoi(e) > 1) prof_every = atoi(e);
            const char *ea = getenv("RT_RN_GPUPROF_EACH"); prof_each = ea && *ea == '1';
            if (rn_m4) {
                MTL4CounterHeapDescriptor *d = [MTL4CounterHeapDescriptor new];
                d.type = MTL4CounterHeapTypeTimestamp; d.count = 4 * PROF_PER_SB;
                uint64_t f = [dev queryTimestampFrequency]; if (f) prof_tick_ns = 1e9 / (double)f;
                const char *er = getenv("RT_RN_GPUPROF_RELAXED"); if (er && *er == '1') prof_gran = MTL4TimestampGranularityRelaxed;
                v = 1;
                for (int k = 0; k < PROF_N / PROF_PER_SB; k++) {
                    NSError *err = nil; prof_heap[k] = [dev newCounterHeapWithDescriptor:d error:&err];
                    if (!prof_heap[k]) { IDM_LOG("gpu timer: %s\n", err.localizedDescription.UTF8String ?: "no counter heap"); v = 0; break; }
                    [prof_heap[k] invalidateCounterRange:NSMakeRange(0, 4 * PROF_PER_SB)];
                }
                if (v) IDM_LOG("gpu timer: Metal 4 counter heaps, %llu timestamp ticks a second, %s timestamps\n", (unsigned long long)f,
                               prof_gran == MTL4TimestampGranularityPrecise ? "precise" : "relaxed (RT_RN_GPUPROF_RELAXED=1)");
            }
            else if ([dev supportsCounterSampling:MTLCounterSamplingPointAtStageBoundary])
                for (id<MTLCounterSet> cs in dev.counterSets) if ([cs.name isEqualToString:MTLCommonCounterSetTimestamp]) {
                    MTLCounterSampleBufferDescriptor *d = [MTLCounterSampleBufferDescriptor new];
                    d.counterSet = cs; d.sampleCount = 4 * PROF_PER_SB; d.storageMode = MTLStorageModeShared;
                    v = 1;
                    for (int k = 0; k < PROF_N / PROF_PER_SB; k++) {
                        NSError *err = nil; prof_sb[k] = [dev newCounterSampleBufferWithDescriptor:d error:&err];
                        if (!prof_sb[k]) { IDM_LOG("gpu timer: %s\n", err.localizedDescription.UTF8String); v = 0; break; }
                    }
                    break;
                }
            if (v) atexit(prof_at_exit);
            IDM_LOG("gpu timer %s (RT_RN_GPUPROF): GPU time of every render pass, compute encoder and copy encoder, a report every %d frames%s\n",
                    v ? "on" : "not available", prof_every, prof_each ? "; a compute encoder for each pipeline (RT_RN_GPUPROF_EACH=1)" : "");
        }
        __atomic_store_n(&prof_state, v, __ATOMIC_RELEASE);
    }
    pthread_mutex_unlock(&prof_mu);
    return prof_state;
}

// pipeline names live as long as their pipeline; the report may come later: each name is kept once
static const char *intern(const char *s) {
    static struct { uint64_t h; char *s; } tab[4096];
    if (!s || !*s) return NULL;
    uint64_t h = 1469598103934665603ull; for (const char *p = s; *p; p++) h = (h ^ (uint8_t)*p) * 1099511628211ull;
    const char *r = NULL;
    pthread_mutex_lock(&prof_mu);
    for (uint32_t i = 0, k = (uint32_t)(h % 4096); i < 4096; i++, k = (k + 1) % 4096) {
        if (!tab[k].s) { tab[k].h = h; tab[k].s = strdup(s); r = tab[k].s; break; }
        if (tab[k].h == h && !strcmp(tab[k].s, s)) { r = tab[k].s; break; }
    }
    pthread_mutex_unlock(&prof_mu);
    return r ? r : "(other pipelines)";
}

// ---- the sums, until the next report ----
#define PROF_KINDS 2048
static struct ProfSum { ProfKey k; bool used; double v, f, threads; uint32_t n, work, ind; } prof_s[PROF_KINDS];
#define PROF_IV (1u << 18)
static struct ProfIv { uint64_t a, b; } *prof_iv, *prof_cb;   // timed stages; command buffers on the GPU
static uint32_t prof_niv, prof_ncb, prof_lost, prof_iv_full;
static bool key_same(const ProfKey *a, const ProfKey *b) {
    return a->name == b->name && a->w == b->w && a->h == b->h && a->kind == b->kind && a->ncol == b->ncol && a->depth == b->depth && a->fam == b->fam;
}
static void iv_add(struct ProfIv **v, uint32_t *n, uint64_t a, uint64_t b) {
    if (!*v) *v = malloc(PROF_IV * sizeof **v);
    if (*v && *n < PROF_IV) (*v)[(*n)++] = (struct ProfIv){a, b}; else prof_iv_full++;
}
static bool span(const MTLCounterResultTimestamp *t, double *ns) {
    if (t[0].timestamp == MTLCounterErrorValue || t[1].timestamp == MTLCounterErrorValue || t[1].timestamp < t[0].timestamp) return false;
    *ns = (double)(t[1].timestamp - t[0].timestamp);   // stage-boundary timestamps on Apple GPUs are nanoseconds
    return true;
}
static void resolve(uint32_t i, double g0, double g1) {
    ProfKey k = prof_e[i]; struct ProfWork w = prof_w[i];
    int ns = k.kind == RN_ENC_RENDER ? 4 : 2;
    double v = 0, f = 0;
    bool ok;
    MTLCounterResultTimestamp t4[4] = {{0}};
    const MTLCounterResultTimestamp *t = t4;
    if (rn_m4) {   // three entries for a render pass (start, vertex done, fragments done), two for others
        int nm = k.kind == RN_ENC_RENDER ? 3 : 2;
        NSRange r = NSMakeRange(4 * (i % PROF_PER_SB), nm);
        NSData *d = prof_started[i] ? [prof_heap[i / PROF_PER_SB] resolveCounterRange:r] : nil;
        const MTL4TimestampHeapEntry *e = d.bytes;
        ok = d && d.length >= nm * sizeof(MTL4TimestampHeapEntry);
        for (int j = 0; ok && j < nm; j++) ok = e[j].timestamp != 0 && (j == 0 || e[j].timestamp >= e[0].timestamp);
        if (ok) {
            uint64_t a = (uint64_t)((double)e[0].timestamp * prof_tick_ns), b = (uint64_t)((double)e[1].timestamp * prof_tick_ns);
            t4[0].timestamp = a; t4[1].timestamp = b;
            if (nm == 3) { uint64_t c = (uint64_t)((double)e[2].timestamp * prof_tick_ns); if (c < b) c = b;
                           t4[2].timestamp = b; t4[3].timestamp = c; }
            v = (double)(b - a); f = nm == 3 ? (double)(t4[3].timestamp - b) : 0;
        }
        [prof_heap[i / PROF_PER_SB] invalidateCounterRange:r];
        prof_started[i] = 0;
    } else {
        NSData *d = [prof_sb[i / PROF_PER_SB] resolveCounterRange:NSMakeRange(4 * (i % PROF_PER_SB), ns)];
        if (d.length >= ns * sizeof(MTLCounterResultTimestamp)) memcpy(t4, d.bytes, ns * sizeof(MTLCounterResultTimestamp));
        ok = d.length >= ns * sizeof(MTLCounterResultTimestamp) && span(t, &v) && (ns == 2 || span(t + 2, &f));
    }
    pthread_mutex_lock(&prof_mu);
    if (!ok) prof_lost++;
    else {
        uint32_t h = (uint32_t)((((uintptr_t)k.name >> 4) * 2654435761u) ^ ((uint32_t)k.w * 40503u) ^ ((uint32_t)k.h << 12) ^ ((uint32_t)k.kind << 28) ^
                                ((uint32_t)k.ncol << 24) ^ k.depth ^ ((uint32_t)k.fam << 20)) % PROF_KINDS;
        for (uint32_t n = 0; n < PROF_KINDS; n++, h = (h + 1) % PROF_KINDS)
            if (!prof_s[h].used || key_same(&prof_s[h].k, &k)) { prof_s[h].used = true; prof_s[h].k = k; prof_s[h].v += v; prof_s[h].f += f; prof_s[h].n++;
                                                                 prof_s[h].work += w.n; prof_s[h].ind += w.ind; prof_s[h].threads += w.threads; break; }
        iv_add(&prof_iv, &prof_niv, t[0].timestamp, t[1].timestamp);
        if (ns == 4) iv_add(&prof_iv, &prof_niv, t[2].timestamp, t[3].timestamp);
    }
    if (g1 > g0 && g0 > 0) iv_add(&prof_cb, &prof_ncb, (uint64_t)(g0 * 1e9), (uint64_t)(g1 * 1e9));
    pthread_mutex_unlock(&prof_mu);
}
static int take(RnCmd *cmd, int kind, const char *name) {
    uint32_t i = atomic_fetch_add(&prof_next, 1) % PROF_N;
    prof_e[i] = (ProfKey){.name = name, .kind = (uint8_t)kind, .fam = idm_cmd_family(cmd)}; prof_w[i] = (struct ProfWork){0};
    cmd->prof = (int)i;
    prof_enc[i] = NULL; prof_started[i] = 0;
    rn_cb_done(cmd->mtl, ^(double g0, double g1, NSError *err) { (void)err; resolve(i, g0, g1); });
    return (int)i;
}

// before a render encoder is made from rp. name: NULL for a pass of the game (its first draw names it)
void idm_prof_render(RnCmd *cmd, MTLRenderPassDescriptor *rp, const char *name) {
    cmd->prof = -1;
    if (!idm_prof_on() || !cmd->mtl) return;
    int i = take(cmd, RN_ENC_RENDER, name);
    ProfKey *k = &prof_e[i];
    for (int c = 0; c < 8; c++) {
        id<MTLTexture> t = rp.colorAttachments[c].texture;
        if (!t) continue;
        if (!k->ncol) { NSUInteger l = rp.colorAttachments[c].level; k->w = (uint16_t)MIN(MAX(t.width >> l, 1ul), 65535ul); k->h = (uint16_t)MIN(MAX(t.height >> l, 1ul), 65535ul); }
        k->ncol++;
    }
    id<MTLTexture> dt = rp.depthAttachment.texture ?: rp.stencilAttachment.texture;
    if (dt) { k->depth = 1; if (!k->ncol) { NSUInteger l = rp.depthAttachment.level; k->w = (uint16_t)MIN(MAX(dt.width >> l, 1ul), 65535ul); k->h = (uint16_t)MIN(MAX(dt.height >> l, 1ul), 65535ul); } }
    if (rn_m4) return;   // (Metal 4: the encoder writes its own timestamps, idm_prof_start and idm_prof_stop)
    MTLRenderPassSampleBufferAttachmentDescriptor *a = rp.sampleBufferAttachments[0];
    NSUInteger j = 4 * ((NSUInteger)i % PROF_PER_SB);
    a.sampleBuffer = prof_sb[i / PROF_PER_SB];
    a.startOfVertexSampleIndex = j; a.endOfVertexSampleIndex = j + 1; a.startOfFragmentSampleIndex = j + 2; a.endOfFragmentSampleIndex = j + 3;
}
// a compute or copy encoder on cmd's command buffer (+1 retained, as rn_cb_encoder), timed when the timer is on
void *idm_prof_encoder(RnCmd *cmd, int kind, const char *name, bool together) {
    cmd->prof = -1;
    together = together && kind == RN_ENC_COMPUTE && !rn_m4;
    if (!idm_prof_on() || !cmd->mtl || (kind != RN_ENC_COMPUTE && kind != RN_ENC_BLIT)) {
        if (together && cmd->mtl) return RN_RETAIN([RN_OBJ(id<MTLCommandBuffer>, cmd->mtl) computeCommandEncoderWithDispatchType:MTLDispatchTypeConcurrent]);
        return rn_cb_encoder(cmd->mtl, kind, nil, cmd->at);
    }
    int i = take(cmd, kind, name);
    if (rn_m4) {   // (a copy encoder is a compute encoder on Metal 4; idm_prof_start writes its first timestamp)
        void *e4 = rn_cb_encoder(cmd->mtl, kind, nil, cmd->at);
        prof_enc[i] = e4;
        return e4;
    }
    id<MTLCommandBuffer> cb = RN_OBJ(id<MTLCommandBuffer>, cmd->mtl);
    NSUInteger j = 4 * ((NSUInteger)i % PROF_PER_SB);
    id e;
    if (kind == RN_ENC_COMPUTE) {
        MTLComputePassDescriptor *d = [MTLComputePassDescriptor computePassDescriptor];
        if (together) d.dispatchType = MTLDispatchTypeConcurrent;
        d.sampleBufferAttachments[0].sampleBuffer = prof_sb[i / PROF_PER_SB];
        d.sampleBufferAttachments[0].startOfEncoderSampleIndex = j; d.sampleBufferAttachments[0].endOfEncoderSampleIndex = j + 1;
        e = [cb computeCommandEncoderWithDescriptor:d];
    } else {
        MTLBlitPassDescriptor *d = [MTLBlitPassDescriptor blitPassDescriptor];
        d.sampleBufferAttachments[0].sampleBuffer = prof_sb[i / PROF_PER_SB];
        d.sampleBufferAttachments[0].startOfEncoderSampleIndex = j; d.sampleBufferAttachments[0].endOfEncoderSampleIndex = j + 1;
        e = [cb blitCommandEncoderWithDescriptor:d];
    }
    return e ? RN_RETAIN(e) : NULL;
}
// ---- Metal 4: the encoder writes its own timestamps ----
static int slot_of(void *enc) {   // the slot timing this encoder, -1 none (slots are few in flight on one thread: a scan)
    if (!enc) return -1;
    uint32_t top = MIN(atomic_load(&prof_next), (uint32_t)PROF_N);
    uint32_t last = atomic_load(&prof_next);
    for (uint32_t n = 0; n < 1024 && n < top; n++) { uint32_t i = (last - 1 - n) % PROF_N; if (prof_enc[i] == enc) return (int)i; }
    return -1;
}
// after the encoder was made and given its waits: its first timestamp. cmd->prof names the slot of a render pass
// (idm_prof_render); a compute or copy encoder made by idm_prof_encoder is found by itself
void idm_prof_start(RnCmd *cmd, void *enc) {
    if (prof_state != 1 || !rn_m4 || !enc) return;
    int i = slot_of(enc);
    if (i < 0 && cmd && cmd->prof >= 0 && !prof_enc[cmd->prof] && prof_e[cmd->prof].kind == RN_ENC_RENDER) { i = cmd->prof; prof_enc[i] = enc; }
    if (i < 0 || prof_started[i]) return;
    id<MTL4CounterHeap> h = prof_heap[i / PROF_PER_SB]; NSUInteger j = 4 * ((NSUInteger)i % PROF_PER_SB);
    if (prof_e[i].kind == RN_ENC_RENDER)
        [RN_OBJ(id<MTL4RenderCommandEncoder>, enc) writeTimestampWithGranularity:prof_gran afterStage:MTLRenderStageVertex intoHeap:h atIndex:j];
    else [RN_OBJ(id<MTL4ComputeCommandEncoder>, enc) writeTimestampWithGranularity:prof_gran intoHeap:h atIndex:j];
    prof_started[i] = 1;
}
// before the encoder's endEncoding: its last timestamps (a render pass: after its vertex stage, after its fragment stage)
void idm_prof_stop(void *enc) {
    if (prof_state != 1 || !rn_m4 || !enc) return;
    int i = slot_of(enc);
    if (i < 0) return;
    prof_enc[i] = NULL;
    if (!prof_started[i]) return;
    id<MTL4CounterHeap> h = prof_heap[i / PROF_PER_SB]; NSUInteger j = 4 * ((NSUInteger)i % PROF_PER_SB);
    if (prof_e[i].kind == RN_ENC_RENDER) {
        id<MTL4RenderCommandEncoder> e = RN_OBJ(id<MTL4RenderCommandEncoder>, enc);
        [e writeTimestampWithGranularity:prof_gran afterStage:MTLRenderStageVertex intoHeap:h atIndex:j + 1];
        [e writeTimestampWithGranularity:prof_gran afterStage:MTLRenderStageFragment intoHeap:h atIndex:j + 2];
    } else [RN_OBJ(id<MTL4ComputeCommandEncoder>, enc) writeTimestampWithGranularity:prof_gran intoHeap:h atIndex:j + 1];
}
// an encoder ended without being run (a command buffer dropped): its slot no longer names it
void idm_prof_forget(void *enc) {
    if (prof_state != 1 || !rn_m4 || !enc) return;
    int i = slot_of(enc); if (i >= 0) { prof_enc[i] = NULL; prof_started[i] = 0; }
}
// a draw or dispatch on cmd's open encoder: the first one names it
void idm_prof_name(RnCmd *cmd, const char *pipeline) {
    if (prof_state != 1 || cmd->prof < 0) return;
    ProfKey *k = &prof_e[cmd->prof];
    if (!k->name) k->name = intern(pipeline);
    prof_w[cmd->prof].n++;
}
// a dispatch on cmd's open encoder: its threads (0: indirect, the size is in a buffer)
void idm_prof_dispatch(RnCmd *cmd, double threads) {
    if (prof_state != 1 || cmd->prof < 0) return;
    if (threads > 0) prof_w[cmd->prof].threads += threads; else prof_w[cmd->prof].ind++;
}
// RT_RN_GPUPROF_EACH=1: cmd's open compute encoder was named by another pipeline (the caller ends it)
bool idm_prof_split(RnCmd *cmd, const char *pipeline) {
    if (prof_state != 1 || !prof_each || cmd->prof < 0 || !cmd->enc || cmd->enc_kind != RN_ENC_COMPUTE) return false;
    const char *n = prof_e[cmd->prof].name;
    return n && pipeline && strcmp(n, pipeline) != 0;
}

static int sum_cmp(const void *a, const void *b) {
    const struct ProfSum *x = a, *y = b; double p = x->v + x->f, q = y->v + y->f; return p < q ? 1 : p > q ? -1 : 0;
}
static int iv_cmp(const void *a, const void *b) { const struct ProfIv *x = a, *y = b; return x->a < y->a ? -1 : x->a > y->a ? 1 : 0; }
static double busy(struct ProfIv *v, uint32_t n) {   // ns covered by at least one interval
    if (!n) return 0;
    qsort(v, n, sizeof *v, iv_cmp);
    double sum = 0; uint64_t a = v[0].a, b = v[0].b;
    for (uint32_t i = 1; i < n; i++) { if (v[i].a > b) { sum += (double)(b - a); a = v[i].a; b = v[i].b; } else if (v[i].b > b) b = v[i].b; }
    return sum + (double)(b - a);
}
static uint64_t prof_frames, prof_told;   // presents; the last one a report covered
// ---- time per queue family, and the order of submits in three frames before each report ----
static struct { double ns; uint64_t submits, cbs; } prof_fam[4];
static _Atomic uint64_t prof_batch;
static bool order_now(void) { uint64_t m = prof_frames % (uint64_t)prof_every; return m + 4 >= (uint64_t)prof_every && m + 1 < (uint64_t)prof_every; }
// swap.m, under the submit lock: a batch about to be committed, its Metal command buffers in order
void idm_prof_batch(const IdmBatch *b, void *const *cbs, uint32_t n) {
    if (!idm_prof_on()) return;
    uint8_t fam = b->ncb && b->cb[0] ? MIN(idm_cmd_family((RnCmd *)b->cb[0]), 3) : 3;
    pthread_mutex_lock(&prof_mu); prof_fam[fam].submits++; prof_fam[fam].cbs += b->ncb; pthread_mutex_unlock(&prof_mu);
    for (uint32_t i = 0; i < n; i++)
        rn_cb_done(cbs[i], ^(double g0, double g1, NSError *err) {
            (void)err; double d = (g1 - g0) * 1e9;
            if (d > 0) { pthread_mutex_lock(&prof_mu); prof_fam[fam].ns += d; pthread_mutex_unlock(&prof_mu); }
        });
    if (!order_now()) return;
    uint64_t no = ++prof_batch; char t[400]; int at = 0;
    for (int way = 0; way < 2; way++) for (uint32_t w = 0; w < (way ? b->nsig : b->nwait) && at < 340; w++) {
        RnSync *s = (RnSync *)(way ? b->sig[w] : b->wait[w]); const uint64_t *v = way ? b->sig_val : b->wait_val; bool tl = s && idm_tl_is(s);
        at += snprintf(t + at, sizeof t - at, " %s %s%05lx=%llu", way ? "signal" : "wait", tl ? "T" : "b", ((uintptr_t)s >> 4) & 0xfffff, tl && v ? (unsigned long long)v[w] : 0ull);
    }
    t[at] = 0;
    IDM_LOG("gpu order: frame %llu submit %llu family %u, %u command buffers%s\n", (unsigned long long)prof_frames, (unsigned long long)no, fam, b->ncb, t);
    if (!n) return;
    rn_cb_done(cbs[0], ^(double g0, double g1, NSError *err) { (void)g1; (void)err; IDM_LOG("gpu order: submit %llu starts %.3f ms\n", (unsigned long long)no, g0 * 1e3); });
    rn_cb_done(cbs[n - 1], ^(double g0, double g1, NSError *err) { (void)g0; (void)err; IDM_LOG("gpu order: submit %llu ends %.3f ms\n", (unsigned long long)no, g1 * 1e3); });
}
#define FAM_TAG(k) ((k)->fam == 0 ? "" : (k)->fam == 1 ? "(compute queue)  " : "(another queue)  ")
// the sums since the last report, as ms a frame over the frames since then (a program that never presents: one frame)
static void report(void) {
    uint64_t fr = prof_frames, first = prof_told < prof_frames ? prof_told + 1 : prof_frames;
    double per = fr > prof_told ? (double)(fr - prof_told) : 1;
    prof_told = fr;
    struct ProfSum *s = malloc(sizeof prof_s);
    if (!s) return;
    pthread_mutex_lock(&prof_mu);
    memcpy(s, prof_s, sizeof prof_s); memset(prof_s, 0, sizeof prof_s);
    struct ProfIv *iv = prof_iv, *cbv = prof_cb; uint32_t niv = prof_niv, ncb = prof_ncb, lost = prof_lost, full = prof_iv_full;
    typeof(prof_fam) fam; memcpy(fam, prof_fam, sizeof fam); memset(prof_fam, 0, sizeof prof_fam);
    prof_iv = prof_cb = NULL; prof_niv = prof_ncb = prof_lost = prof_iv_full = 0;
    pthread_mutex_unlock(&prof_mu);
    qsort(s, PROF_KINDS, sizeof *s, sum_cmp);
    double fpn = per * 1e6, sum[4] = {0}; uint32_t n = 0, kinds = 0;   // render vertex, render fragment, compute, copies
    for (int i = 0; i < PROF_KINDS && s[i].used; i++) {
        kinds++; n += s[i].n;
        if (s[i].k.kind == RN_ENC_RENDER) { sum[0] += s[i].v; sum[1] += s[i].f; } else sum[s[i].k.kind == RN_ENC_COMPUTE ? 2 : 3] += s[i].v;
    }
    IDM_LOG("gpu timer: frames %llu to %llu, ms a frame: all stages summed %.2f (render vertex %.2f, render fragment %.2f, compute %.2f, copies %.2f); "
            "at least one timed stage running %.2f; command buffers on the GPU %.2f; %.1f encoders a frame of %u kinds, %u not read%s\n",
            (unsigned long long)first, (unsigned long long)fr, (sum[0] + sum[1] + sum[2] + sum[3]) / fpn, sum[0] / fpn, sum[1] / fpn,
            sum[2] / fpn, sum[3] / fpn, busy(iv, niv) / fpn, busy(cbv, ncb) / fpn, (double)n / per, kinds, lost, full ? " (the busy times are short: too many intervals)" : "");
    for (int i = 0; i < 4; i++) if (fam[i].submits)
        IDM_LOG("gpu timer: queue family %d%s: %.2f ms a frame on the GPU, %.1f submits, %.1f command buffers\n", i, i == 3 ? " (or no command buffer)" : "",
                fam[i].ns / fpn, (double)fam[i].submits / per, (double)fam[i].cbs / per);
    for (int i = 0; i < (prof_each ? 70 : 40) && i < PROF_KINDS && s[i].used; i++) {
        const ProfKey *k = &s[i].k;
        if (k->kind == RN_ENC_RENDER)
            IDM_LOG("gpu timer:   %6.2f ms (vertex %5.2f, fragment %5.2f)  %5.1f a frame  %srender %ux%u, %u colour%s  %s  (%.1f draws a frame)\n", (s[i].v + s[i].f) / fpn,
                    s[i].v / fpn, s[i].f / fpn, (double)s[i].n / per, FAM_TAG(k), k->w, k->h, k->ncol, k->depth ? " + depth" : "", k->name ? k->name : "(no draw)",
                    (double)s[i].work / per);
        else if (k->kind == RN_ENC_COMPUTE)
            IDM_LOG("gpu timer:   %6.2f ms                                 %5.1f a frame  %scompute  %s  (%.1f dispatches a frame, %.1f of them indirect; %.0f thousand threads in the direct ones)\n",
                    s[i].v / fpn, (double)s[i].n / per, FAM_TAG(k), k->name ? k->name : "(no dispatch)", (double)s[i].work / per, (double)s[i].ind / per,
                    s[i].threads / per / 1000);
        else
            IDM_LOG("gpu timer:   %6.2f ms                                 %5.1f a frame  %scopies\n", s[i].v / fpn, (double)s[i].n / per, FAM_TAG(k));
    }
    free(s); free(iv); free(cbv);
}
// swap.m, at every present
void idm_prof_frame(void) {
    if (prof_state != 1) return;
    if (++prof_frames % (uint64_t)prof_every == 0) report();
}
// what was timed after the last report (and all of it, for a program that never presents)
static void prof_at_exit(void) {
    pthread_mutex_lock(&prof_mu);
    bool any = false; for (int i = 0; i < PROF_KINDS && !any; i++) any = prof_s[i].used;
    pthread_mutex_unlock(&prof_mu);
    if (any) report();
}
