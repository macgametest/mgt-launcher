// The GPU hang watch (Metal 4; on unless RT_RN_HANGWATCH=0). A game froze with the GPU fully busy, no
// error and no reset: one command buffer never finished and everything after it waited. This finds which one and
// where, without the game's help:
// - every command buffer of the Metal 4 queue keeps a record: when it was made and committed, on which thread, and its
//   encoders (kind; a render pass's size and attachments; its draws or dispatches, indirect ones, its first pipeline);
// - the command buffer itself writes two GPU marks (MTL4CommandBuffer writeTimestampIntoHeap: a timestamp once the
//   work before it in the command buffer is done): one before its first encoder (it has started on the GPU) and one
//   after its last (its work is done). RT_RN_HANGWATCH=2 adds one before every encoder after the first, which tells
//   how many of its encoders finished; it makes the encoders of a command buffer run one after another (slower, and
//   timing changes), so it is for a second look;
// - a thread checks every 0.25 s: when the oldest committed command buffer is not finished RT_RN_HANGWATCH_MS (3000)
//   after its commit, it is logged once with the command buffers behind it, what their marks say (not started, started
//   and not finished, finished but not reported) and the encoders of those that started and did not finish; again at
//   ten times that, and when it finishes after all.
// Marks are a ring of 65,536 timestamps (16 counter heaps): a command buffer older than the ring (about 10 s of play)
// reads "unknown". Without the marks (RT_RN_HANGWATCH=1 is the default) the cost is a record per command buffer and
// two timestamps.
// A command buffer that comes back with a GPU error is always logged with its encoders; each queue (the
// game's, the present's) has its own oldest one; a report ends with the steps the queues were given (rn_mtl.m) and
// carries the time of day; when the queue is given up (rn_lost) there is a last report and the watch stops.
#import <Metal/Metal.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdatomic.h>
#include "idm.h"

#define HW_HEAPS 16
#define HW_PER_HEAP 4096
#define HW_ENTRIES (HW_HEAPS * HW_PER_HEAP)
#define HW_CHUNK 512              // marks are invalidated a chunk at a time, two chunks ahead of use
#define HW_ENC 128                // encoders kept per command buffer (the rest counted)
#define HW_SHOW 160               // encoder lines in a report at most

typedef struct { uint8_t kind, ncol, depth; uint16_t w, h; uint32_t work, ind; char name[20]; } HwEnc;
typedef struct HwRec {
    uint64_t made_ns, commit_ns, cseq, done_at_commit;
    uint32_t tid, nenc, nmarks;
    uint8_t q;                    // 0 the game's queue, 1 the present's
    uint64_t start, end;          // mark tickets + 1 (0: none)
    struct { uint64_t t; uint32_t before; } marks[HW_ENC];   // RT_RN_HANGWATCH=2: a mark before encoder `before`
    HwEnc enc[HW_ENC];
    int logged;
    struct HwRec *prev, *next;    // the committed, unfinished list (commit order); the free list
} HwRec;

static int hw_level;              // 0 off, 1 records and two marks, 2 a mark between encoders too
static uint64_t hw_ns = 3000000000ull;
static id<MTL4CounterHeap> hw_heap[HW_HEAPS];
static _Atomic uint64_t hw_next;
static os_unfair_lock hw_mu = OS_UNFAIR_LOCK_INIT;
static HwRec *hw_head, *hw_tail, *hw_free;
static uint64_t hw_cseq, hw_done, hw_unsub;

static uint32_t tid(void) { uint64_t t = 0; pthread_threadid_np(NULL, &t); return (uint32_t)t; }
static HwRec *rec_of(void *cb) { void **p = rn_cb_watch(cb); return p ? (HwRec *)*p : NULL; }

// a mark on the command buffer (no encoder open): its ticket + 1
static uint64_t mark(void *cb) {
    id<MTL4CommandBuffer> b = (__bridge id<MTL4CommandBuffer>)rn_cb_mtl4(cb);
    if (!b) return 0;
    uint64_t t = atomic_fetch_add(&hw_next, 1);
    uint32_t i = (uint32_t)(t % HW_ENTRIES);
    if (i % HW_CHUNK == 0) {
        uint32_t c = (i + 2 * HW_CHUNK) % HW_ENTRIES;
        [hw_heap[c / HW_PER_HEAP] invalidateCounterRange:NSMakeRange(c % HW_PER_HEAP, HW_CHUNK)];
    }
    [b writeTimestampIntoHeap:hw_heap[i / HW_PER_HEAP] atIndex:i % HW_PER_HEAP];
    return t + 1;
}
// 1 written by the GPU, 0 not yet, -1 unknown (none, or the ring has gone past it)
static int mark_state(uint64_t t1) {
    if (!t1) return -1;
    uint64_t t = t1 - 1;
    if (atomic_load(&hw_next) - t > HW_ENTRIES - 2 * HW_CHUNK) return -1;
    uint32_t i = (uint32_t)(t % HW_ENTRIES);
    NSData *d = [hw_heap[i / HW_PER_HEAP] resolveCounterRange:NSMakeRange(i % HW_PER_HEAP, 1)];
    if (d.length < sizeof(MTL4TimestampHeapEntry)) return -1;
    return ((const MTL4TimestampHeapEntry *)d.bytes)->timestamp ? 1 : 0;
}

// ---- the hooks (rn_mtl.m) ----
static void on_made(void *cb) {
    void **p = rn_cb_watch(cb);
    if (!p) return;
    os_unfair_lock_lock(&hw_mu);
    HwRec *r = hw_free;
    if (r) hw_free = r->next;
    hw_unsub++;
    os_unfair_lock_unlock(&hw_mu);
    if (!r) r = malloc(sizeof *r);
    if (!r) return;
    r->made_ns = rn_now(); r->commit_ns = r->cseq = r->done_at_commit = 0;
    r->tid = tid(); r->nenc = r->nmarks = 0; r->logged = 0; r->prev = r->next = NULL;
    r->start = mark(cb); r->end = 0;
    *p = r;
}
static void on_encoder(void *cb, int kind, MTLRenderPassDescriptor *rp) {
    HwRec *r = rec_of(cb);
    if (!r) return;
    if (hw_level >= 2 && r->nenc && r->nmarks < HW_ENC) { r->marks[r->nmarks].t = mark(cb); r->marks[r->nmarks].before = r->nenc; r->nmarks++; }
    if (r->nenc++ >= HW_ENC) return;
    HwEnc *e = &r->enc[r->nenc - 1];
    memset(e, 0, sizeof *e);
    e->kind = (uint8_t)kind;
    if (rp) {
        for (int c = 0; c < 8; c++) {
            id<MTLTexture> t = rp.colorAttachments[c].texture;
            if (!t) continue;
            if (!e->ncol) { NSUInteger l = rp.colorAttachments[c].level; e->w = (uint16_t)MIN(MAX(t.width >> l, 1ul), 65535ul); e->h = (uint16_t)MIN(MAX(t.height >> l, 1ul), 65535ul); }
            e->ncol++;
        }
        id<MTLTexture> dt = rp.depthAttachment.texture ?: rp.stencilAttachment.texture;
        if (dt) { e->depth = 1; if (!e->ncol) { NSUInteger l = rp.depthAttachment.level; e->w = (uint16_t)MIN(MAX(dt.width >> l, 1ul), 65535ul); e->h = (uint16_t)MIN(MAX(dt.height >> l, 1ul), 65535ul); } }
    }
}
static void on_commit(void *cb) {
    HwRec *r = rec_of(cb);
    if (!r) return;
    r->end = mark(cb);
    os_unfair_lock_lock(&hw_mu);
    r->commit_ns = rn_now(); r->cseq = rn_cb_cseq(cb); r->q = (uint8_t)rn_cb_which(cb); r->done_at_commit = hw_done; hw_cseq++;
    if (hw_unsub) hw_unsub--;
    r->prev = hw_tail; r->next = NULL;
    if (hw_tail) hw_tail->next = r; else hw_head = r;
    hw_tail = r;
    os_unfair_lock_unlock(&hw_mu);
}
static void give_back(HwRec *r) { r->next = hw_free; hw_free = r; }   // under hw_mu
static const char *mark_word(int s);
static int encoders_done(const HwRec *r);
static void list_encoders(const HwRec *r, int done);
static uint32_t behind_of(const HwRec *r) { uint32_t n = 0; for (HwRec *o = r->next; o; o = o->next) n++; return n; }
static void on_finished(void *cb, NSError *err) {
    void **p = rn_cb_watch(cb);
    HwRec *r = p ? (HwRec *)*p : NULL;
    if (!r) return;
    *p = NULL;
    os_unfair_lock_lock(&hw_mu);
    if (r->prev) r->prev->next = r->next; else hw_head = r->next;
    if (r->next) r->next->prev = r->prev; else hw_tail = r->prev;
    hw_done++;
    if (r->logged)
        IDM_LOG("hang watch: command buffer #%llu finished after all, %.1f s after its commit%s%s\n", (unsigned long long)r->cseq,
                (rn_now() - r->commit_ns) / 1e9, err ? "; error: " : "", err ? err.localizedDescription.UTF8String : "");
    if (err) {   // Always, with what it was (the first 40; rn_mtl.m logs the error itself and counts on)
        static uint32_t shown;
        if (shown++ < 40) {
            int st = mark_state(r->start), en = mark_state(r->end);
            IDM_LOG("hang watch: the command buffer with the GPU error, #%llu of the %s queue: committed %.0f ms before, recorded for %.0f ms on thread %u; "
                    "GPU marks: started %s, finished %s; %u committed after it not finished; its %u encoders:\n", (unsigned long long)r->cseq, r->q ? "present's" : "game's",
                    (rn_now() - r->commit_ns) / 1e6, (r->commit_ns - r->made_ns) / 1e6, r->tid, mark_word(st), mark_word(en), behind_of(r), r->nenc);
            list_encoders(r, hw_level >= 2 ? encoders_done(r) : -1);
        }
    }
    give_back(r);
    os_unfair_lock_unlock(&hw_mu);
}
static void on_dropped(void *cb) {
    void **p = rn_cb_watch(cb);
    HwRec *r = p ? (HwRec *)*p : NULL;
    if (!r) return;
    *p = NULL;
    os_unfair_lock_lock(&hw_mu);
    if (hw_unsub) hw_unsub--;
    give_back(r);
    os_unfair_lock_unlock(&hw_mu);
}
// a draw or dispatch recorded into cb's open encoder (cmd.m)
void idm_hw_work(void *cb, const char *name, bool indirect) {
    if (!hw_level) return;
    HwRec *r = rec_of(cb);
    if (!r || !r->nenc || r->nenc > HW_ENC) return;
    HwEnc *e = &r->enc[r->nenc - 1];
    e->work++;
    if (indirect) e->ind++;
    if (!e->name[0] && name) snprintf(e->name, sizeof e->name, "%s", name);
}

// ---- the report ----
static void enc_line(const HwRec *r, uint32_t k, const char *note) {
    const HwEnc *e = &r->enc[k];
    const char *first = e->name[0] ? e->name : "none named";
    switch (e->kind) {
    case RN_ENC_RENDER:
        IDM_LOG("hang watch:       encoder %u%s: render %ux%u, %u colour%s: %u draws, first pipeline %s\n", k, note, e->w, e->h, e->ncol,
                e->depth ? " + depth" : "", e->work, first);
        break;
    case RN_ENC_COMPUTE:
        IDM_LOG("hang watch:       encoder %u%s: compute: %u dispatches (%u indirect), first pipeline %s\n", k, note, e->work, e->ind, first);
        break;
    case RN_ENC_BLIT: IDM_LOG("hang watch:       encoder %u%s: copies\n", k, note); break;
    default: IDM_LOG("hang watch:       encoder %u%s: acceleration structures\n", k, note); break;
    }
}
static const char *mark_word(int s) { return s > 0 ? "yes" : s == 0 ? "no" : "unknown"; }
// how many of r's encoders the GPU finished (RT_RN_HANGWATCH=2), -1 unknown
static int encoders_done(const HwRec *r) {
    int done = -1;
    for (uint32_t m = 0; m < r->nmarks; m++) {
        int s = mark_state(r->marks[m].t);
        if (s == 1) done = (int)r->marks[m].before;
        else break;
    }
    return done;
}
static void list_encoders(const HwRec *r, int done) {
    uint32_t n = MIN(r->nenc, (uint32_t)HW_ENC), from = 0, to = n;
    if (done >= 0) { from = done > 3 ? (uint32_t)done - 3 : 0; to = MIN(n, (uint32_t)done + 12); }
    if (to - from > HW_SHOW) to = from + HW_SHOW;
    for (uint32_t k = from; k < to; k++) enc_line(r, k, done >= 0 && k == (uint32_t)done ? " (the first one not finished)" : "");
    if (to < r->nenc) IDM_LOG("hang watch:       ... %u more encoders\n", r->nenc - to);
}
// Every unfinished command buffer is read, not only the oldest few: Metal 4 hands command buffers to the
// kernel in batches and may report a batch done only when all of it is, so the one still running can be far behind the
// oldest (in the Great Circle: the first 12 of 79 had all finished their work).
#define HW_LINES 100
static void report(HwRec *r, uint64_t now, const char *why) {   // under hw_mu
    uint32_t behind = 0, n[4] = {0};   // not started, running, finished not reported, unknown
    for (HwRec *o = r->next; o; o = o->next) behind++;
    char wall[16]; rn_wall(wall);
    IDM_LOG("hang watch (%s, at %s): command buffer #%llu of the %s queue has not finished %.1f s after its commit (recorded for %.0f ms on thread %u, %u encoders); "
            "%u committed after it have not finished either; %llu finished since its commit; %llu made and not committed\n",
            why, wall, (unsigned long long)r->cseq, r->q ? "present's" : "game's", (now - r->commit_ns) / 1e9, (r->commit_ns - r->made_ns) / 1e6, r->tid, r->nenc,
            behind, (unsigned long long)(hw_done - r->done_at_commit), (unsigned long long)hw_unsub);
    IDM_LOG("hang watch:   GPU marks (started: before its first encoder; finished: after its last)%s\n",
            hw_level >= 2 ? "; encoders finished, from the marks between them (RT_RN_HANGWATCH=2)" : "");
    HwRec *running[4]; int done_at[4]; uint32_t nrun = 0, shown = 0;
    HwRec *first_idle = NULL;
    for (HwRec *o = r; o; o = o->next) {
        int s = mark_state(o->start), e = mark_state(o->end), done = hw_level >= 2 ? encoders_done(o) : -1;
        int k = s == 0 ? 0 : s > 0 && e == 0 ? 1 : s > 0 && e > 0 ? 2 : 3;
        n[k]++;
        if (k == 0 && !first_idle) first_idle = o;
        if (k == 1 && nrun < 4) { running[nrun] = o; done_at[nrun] = done < 0 ? 0 : done; nrun++; }
        if (shown >= HW_LINES) continue;
        shown++;
        const char *what = k == 0 ? "not started on the GPU" : k == 1 ? "started, not finished: running or waiting"
                         : k == 2 ? "its work finished; Metal has not reported it" : "unknown";
        char enc[96] = "";
        if (hw_level >= 2 && k == 1) snprintf(enc, sizeof enc, "; %d of %u encoders finished", done < 0 ? 0 : done, o->nenc);
        IDM_LOG("hang watch:     #%llu%s committed %.0f ms ago, %u encoders: started %s, finished %s: %s%s\n", (unsigned long long)o->cseq,
                o->q ? " (present's queue)" : "", (now - o->commit_ns) / 1e6, o->nenc, mark_word(s), mark_word(e), what, enc);
    }
    if (behind + 1 > shown) IDM_LOG("hang watch:     ... %u more committed after these (counted below)\n", behind + 1 - shown);
    IDM_LOG("hang watch:   all %u unfinished: %u not started, %u started and not finished, %u finished and not reported, %u unknown\n",
            behind + 1, n[0], n[1], n[2], n[3]);
    for (uint32_t i = 0; i < nrun; i++) {
        IDM_LOG("hang watch:   started and not finished: #%llu (%u encoders), its encoders:\n", (unsigned long long)running[i]->cseq, running[i]->nenc);
        list_encoders(running[i], hw_level >= 2 ? done_at[i] : -1);
    }
    if (!nrun) {
        IDM_LOG("hang watch:   none has started and not finished; the oldest one's encoders:\n");
        list_encoders(r, -1);
        if (first_idle && first_idle != r) {
            IDM_LOG("hang watch:   the first one not started: #%llu, its encoders:\n", (unsigned long long)first_idle->cseq);
            list_encoders(first_idle, -1);
        }
    }
    rn_qstep_dump("this report", 200);   // What the queues were given, with times
}
static bool hw_stop;
static void on_lost(const char *why) {   // rn_mtl.m: the game's queue is given up
    (void)why;
    os_unfair_lock_lock(&hw_mu);
    HwRec *o = hw_head;
    while (o && o->q) o = o->next;
    if (o && o->commit_ns) report(o, rn_now(), "the queue is given up");
    else IDM_LOG("hang watch: the queue is given up with no command buffer of the game's queue unfinished\n");
    hw_stop = true;
    os_unfair_lock_unlock(&hw_mu);
}
static void *watch(void *arg) {
    (void)arg;
    for (;;) {
        usleep(250000);
        os_unfair_lock_lock(&hw_mu);
        uint64_t now = rn_now();
        if (hw_stop) { os_unfair_lock_unlock(&hw_mu); continue; }
        for (int q = 0; q < 2; q++) {   // each queue's oldest (one may wait while the other goes on)
            HwRec *o = hw_head;
            while (o && o->q != q) o = o->next;
            if (!o || !o->commit_ns) continue;
            uint64_t age = now - o->commit_ns;
            if (o->logged == 0 && age >= hw_ns) { o->logged = 1; report(o, now, "first look"); }
            else if (o->logged == 1 && age >= 10 * hw_ns) { o->logged = 2; report(o, now, "still"); }
        }
        os_unfair_lock_unlock(&hw_mu);
    }
    return NULL;
}

// at vkCreateDevice (Metal 4 only)
void idm_hw_init(void) {
    static bool done; if (done || !rn_m4) return; done = true;
    const char *e = getenv("RT_RN_HANGWATCH");
    int level = e && *e ? atoi(e) : 1;
    if (level <= 0) { IDM_LOG("hang watch off (RT_RN_HANGWATCH=0)\n"); return; }
    const char *ms = getenv("RT_RN_HANGWATCH_MS");
    if (ms && atoll(ms) > 0) hw_ns = (uint64_t)atoll(ms) * 1000000ull;
    id<MTLDevice> dev = RN_OBJ(id<MTLDevice>, rn_gpu.mtl);
    MTL4CounterHeapDescriptor *d = [MTL4CounterHeapDescriptor new];
    d.type = MTL4CounterHeapTypeTimestamp; d.count = HW_PER_HEAP;
    for (int k = 0; k < HW_HEAPS; k++) {
        NSError *err = nil;
        hw_heap[k] = [dev newCounterHeapWithDescriptor:d error:&err];
        if (!hw_heap[k]) { IDM_LOG("hang watch: no counter heap (%s): off\n", err.localizedDescription.UTF8String ?: "?"); return; }
        [hw_heap[k] invalidateCounterRange:NSMakeRange(0, HW_PER_HEAP)];
    }
    hw_level = level >= 2 ? 2 : 1;
    rn_cbw_made = on_made; rn_cbw_encoder = on_encoder; rn_cbw_commit = on_commit; rn_cbw_finished = on_finished; rn_cbw_dropped = on_dropped;
    rn_lost_hook = on_lost;
    pthread_t t; pthread_create(&t, NULL, watch, NULL); pthread_detach(t);
    IDM_LOG("hang watch on (RT_RN_HANGWATCH=%d): a command buffer not finished %.1f s after its commit is logged with its encoders; "
            "GPU marks at each command buffer's start and end%s\n", hw_level, hw_ns / 1e9,
            hw_level >= 2 ? " and between its encoders (they run one after another)" : "");
}
