// The fence watch (IDM_LOG=1): a fence the game waits on, or polls, for more than 3 s is logged with what happened to
// it: reset and not submitted since, or submitted and the GPU never reached its value; who reset and submitted it and
// when; the last command buffer committed and its state; and the last submissions, resets and presents of any kind.
// It changes nothing the game sees: a long vkWaitForFences is waited in slices of at most 0.5 s, the same in all.
// Also (IDM_LOG=1, Metal 3): the game's command buffers report each encoder's state when one fails (a GPU timeout, a
// fault); the failure is logged with the error and, per encoder, its state and the compute pipelines dispatched in it.
#import <Metal/Metal.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdatomic.h>
#include "idm.h"

#define FW_STALL_NS 3000000000ull
#define FW_SLICE_NS 500000000ull
#define FW_SLOTS 1024             // fences followed at a time (the game makes a few dozen)
#define FW_RING 32                // the last events of any kind

typedef struct {
    RnSync *f;                    // NULL: free
    uint64_t wait_since;          // the first wait or poll that found it unsignaled since it was last signaled; 0: none
    int logged;                   // stall lines given for this wait (at 3 s, then once more at 30 s)
    uint64_t reset_ns, submit_ns, acquire_ns;
    uint32_t reset_tid, submit_tid, acquire_tid, submit_ncb;
    uint64_t submit_value, resets, submits;
} FwSlot;
typedef struct { uint64_t ns; int op; void *f; uint64_t value; uint32_t ncb, tid; } FwEvent;
enum { FW_SUBMIT, FW_RESET, FW_ACQUIRE, FW_SPARSE, FW_PRESENT };
static const char *op_name[] = {"submit", "reset", "acquire", "sparse bind", "present"};

static os_unfair_lock mu = OS_UNFAIR_LOCK_INIT;
static FwSlot slots[FW_SLOTS];
static FwEvent ring[FW_RING];
static uint64_t ring_n, submit_any_ns, submits_any;
static uint32_t submit_any_tid;
static void *last_cb;             // id<MTLCommandBuffer>, retained (Metal 3 only)
static uint64_t last_cb_ns;

static uint32_t tid(void) { uint64_t t = 0; pthread_threadid_np(NULL, &t); return (uint32_t)t; }
static FwSlot *slot(RnSync *f, bool make) {   // under mu
    uint32_t h = (uint32_t)(((uintptr_t)f >> 4) * 2654435761u) % FW_SLOTS;
    for (uint32_t i = 0; i < FW_SLOTS; i++) {
        FwSlot *s = &slots[(h + i) % FW_SLOTS];
        if (s->f == f) return s;
        if (!s->f) { if (!make) return NULL; memset(s, 0, sizeof *s); s->f = f; return s; }
    }
    return NULL;
}

void idm_fw_note(int op, void *fence, uint64_t value, uint32_t ncb) {
    if (!idm_detail) return;
    uint64_t now = rn_now(); uint32_t t = tid();
    os_unfair_lock_lock(&mu);
    ring[ring_n++ % FW_RING] = (FwEvent){now, op, fence, value, ncb, t};
    if (op == FW_SUBMIT) { submit_any_ns = now; submit_any_tid = t; submits_any++; }
    FwSlot *s = fence ? slot(fence, true) : NULL;
    if (s) switch (op) {
        case FW_RESET: s->reset_ns = now; s->reset_tid = t; s->resets++; break;
        case FW_SUBMIT: case FW_SPARSE: s->submit_ns = now; s->submit_tid = t; s->submit_value = value; s->submit_ncb = ncb; s->submits++; break;
        case FW_ACQUIRE: s->acquire_ns = now; s->acquire_tid = t; break;
    }
    os_unfair_lock_unlock(&mu);
}
void idm_fw_forget(void *fence) {
    if (!idm_detail || !fence) return;
    os_unfair_lock_lock(&mu);
    FwSlot *s = slot(fence, false);
    if (s) {   // free the slot, then move the ones after it that belong earlier (open addressing)
        uint32_t i = (uint32_t)(s - slots);
        s->f = NULL;
        for (uint32_t j = (i + 1) % FW_SLOTS; slots[j].f; j = (j + 1) % FW_SLOTS) {
            FwSlot moved = slots[j]; slots[j].f = NULL;
            FwSlot *to = slot(moved.f, true); *to = moved;
        }
    }
    os_unfair_lock_unlock(&mu);
}
void idm_fw_last_cb(void *cb) {   // the last command buffer of a submit or present, before it is committed
    if (!idm_detail || !cb || rn_m4) return;
    CFRetain(cb);
    os_unfair_lock_lock(&mu);
    void *old = last_cb; last_cb = cb; last_cb_ns = rn_now();
    os_unfair_lock_unlock(&mu);
    if (old) CFRelease(old);
}

static const char *cb_status(MTLCommandBufferStatus s) {
    switch (s) {
        case MTLCommandBufferStatusNotEnqueued: return "not enqueued";
        case MTLCommandBufferStatusEnqueued: return "enqueued";
        case MTLCommandBufferStatusCommitted: return "committed, not scheduled";
        case MTLCommandBufferStatusScheduled: return "scheduled, running or waiting on the GPU";
        case MTLCommandBufferStatusCompleted: return "completed";
        case MTLCommandBufferStatusError: return "error";
    }
    return "?";
}
static double ago(uint64_t now, uint64_t t) { return t ? (now - t) / 1e6 : -1; }

static void stall_report(RnSync *f, uint64_t now, uint64_t waited, const char *call, uint32_t n, uint64_t timeout) {   // under mu
    FwSlot *s = slot(f, false);
    uint64_t target = f->target, next = f->next;
    uint64_t sig = RN_OBJ(id<MTLSharedEvent>, f->event).signaledValue;
    idm_log_detail("[kiln] fence watch: fence %p not signaled for %.1f s (thread %u, %s of %u fence(s), timeout %s%.3f s)\n",
                   (void *)f, waited / 1e9, tid(), call, n, timeout == UINT64_MAX ? "none, " : "", timeout == UINT64_MAX ? 0 : timeout / 1e9);
    if (target == UINT64_MAX)
        idm_log_detail("[kiln] fence watch:   state: reset, and nothing submitted with it since (event at %llu, last value handed out %llu)\n",
                       (unsigned long long)sig, (unsigned long long)next);
    else
        idm_log_detail("[kiln] fence watch:   state: submitted, waits for value %llu; the event is at %llu (the GPU has not reached it)\n",
                       (unsigned long long)target, (unsigned long long)sig);
    if (s)
        idm_log_detail("[kiln] fence watch:   its history: %llu resets (last %.1f ms ago, thread %u), %llu submits (last %.1f ms ago, "
                       "thread %u, value %llu, %u command buffers), last acquire %.1f ms ago (thread %u)\n",
                       (unsigned long long)s->resets, ago(now, s->reset_ns), s->reset_tid, (unsigned long long)s->submits,
                       ago(now, s->submit_ns), s->submit_tid, (unsigned long long)s->submit_value, s->submit_ncb,
                       ago(now, s->acquire_ns), s->acquire_tid);
    else idm_log_detail("[kiln] fence watch:   its history: none seen (no reset, submit or acquire since it was made)\n");
    idm_log_detail("[kiln] fence watch:   any submit: %llu in all, the last %.1f ms ago (thread %u)\n",
                   (unsigned long long)submits_any, ago(now, submit_any_ns), submit_any_tid);
    if (last_cb) {
        id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)last_cb;
        idm_log_detail("[kiln] fence watch:   the last command buffer committed (%.1f ms ago): %s%s%s\n", ago(now, last_cb_ns),
                       cb_status(cb.status), cb.error ? "; " : "", cb.error ? cb.error.localizedDescription.UTF8String : "");
    }
    uint64_t first = ring_n > FW_RING ? ring_n - FW_RING : 0;
    for (uint64_t i = first; i < ring_n; i++) {
        FwEvent *e = &ring[i % FW_RING];
        idm_log_detail("[kiln] fence watch:   %8.1f ms ago, thread %u: %s%s, fence %p, value %llu, %u command buffers\n",
                       ago(now, e->ns), e->tid, op_name[e->op], e->f == f ? " (this fence)" : "", e->f,
                       (unsigned long long)e->value, e->ncb);
    }
}
// after a wait or a poll: fences found unsignaled start (or go on with) their stall time; signaled ones end it
static void account(uint32_t n, const VkFence *fs, const bool *done, const char *call, uint64_t timeout) {
    uint64_t now = rn_now();
    os_unfair_lock_lock(&mu);
    for (uint32_t i = 0; i < n; i++) {
        RnSync *f = (RnSync *)fs[i];
        if (!f) continue;
        FwSlot *s = slot(f, !done[i]);
        if (!s) continue;
        if (done[i]) { s->wait_since = 0; s->logged = 0; continue; }
        if (!s->wait_since) s->wait_since = now;
        uint64_t w = now - s->wait_since;
        if ((s->logged == 0 && w >= FW_STALL_NS) || (s->logged == 1 && w >= 10 * FW_STALL_NS)) {
            s->logged++;
            stall_report(f, now, w, call, n, timeout);
        }
    }
    os_unfair_lock_unlock(&mu);
}
static bool fence_done(VkDevice d, VkFence f) { return f && (VkResult)IDM_CALL(vkGetFenceStatus, U(d), U(f)) == VK_SUCCESS; }

VkResult idm_fw_wait(VkDevice d, uint32_t n, const VkFence *fs, VkBool32 all, uint64_t timeout) {
    if (!idm_detail || !n) return (VkResult)IDM_CALL(vkWaitForFences, U(d), n, U(fs), all, timeout);
    uint64_t start = rn_now();
    bool done_s[16], *done = n <= 16 ? done_s : calloc(n, sizeof *done);
    VkResult r;
    for (;;) {
        uint64_t spent = rn_now() - start, left = timeout > spent ? timeout - spent : 0;
        r = (VkResult)IDM_CALL(vkWaitForFences, U(d), n, U(fs), all, left < FW_SLICE_NS ? left : FW_SLICE_NS);
        for (uint32_t i = 0; i < n; i++) done[i] = r == VK_SUCCESS && all ? true : fence_done(d, fs[i]);
        account(n, fs, done, "vkWaitForFences", timeout);
        if (r != VK_TIMEOUT || left <= FW_SLICE_NS) break;
    }
    if (done != done_s) free(done);
    return r;
}
VkResult idm_fw_status(VkDevice d, VkFence f) {
    VkResult r = (VkResult)IDM_CALL(vkGetFenceStatus, U(d), U(f));
    if (idm_detail) { bool done = r == VK_SUCCESS; account(1, &f, &done, "vkGetFenceStatus", 0); }
    return r;
}

// ---------------- failed command buffers ----------------
static void cbw_begin(void *cb);
static void cbw_done(void *cb);
static const char *enc_state(MTLCommandEncoderErrorState s) {
    switch (s) {
        case MTLCommandEncoderErrorStateUnknown: return "unknown";
        case MTLCommandEncoderErrorStateCompleted: return "completed";
        case MTLCommandEncoderErrorStateAffected: return "affected";
        case MTLCommandEncoderErrorStatePending: return "pending";
        case MTLCommandEncoderErrorStateFaulted: return "FAULTED";
    }
    return "?";
}
void *idm_cb_watched(void) {
    MTLCommandBufferDescriptor *d = [MTLCommandBufferDescriptor new];
    d.errorOptions = MTLCommandBufferErrorOptionEncoderExecutionStatus;
    id<MTLCommandBuffer> cb = [RN_OBJ(id<MTLCommandQueue>, rn_gpu.queues[0].mtl) commandBufferWithDescriptor:d];
    cbw_begin((__bridge void *)cb);
    [cb addCompletedHandler:^(id<MTLCommandBuffer> b) {
        cbw_done((__bridge void *)b);
        if (b.status != MTLCommandBufferStatusError) return;
        static _Atomic int said;
        int k = said++;
        if (k >= 20) return;
        NSError *err = b.error;
        idm_log_detail("[kiln] GPU failure %d: command buffer error %ld: %s\n", k + 1, (long)err.code,
                       err.localizedDescription.UTF8String ?: "?");
        NSArray<id<MTLCommandBufferEncoderInfo>> *infos = err.userInfo[MTLCommandBufferEncoderInfoErrorKey];
        uint32_t i = 0;
        for (id<MTLCommandBufferEncoderInfo> in in infos) {
            NSArray<NSString *> *sp = in.debugSignposts;
            NSMutableString *names = [NSMutableString string];
            NSMutableOrderedSet<NSString *> *uniq = [NSMutableOrderedSet orderedSetWithArray:sp];
            uint32_t j = 0;
            uint32_t cap = in.errorState == MTLCommandEncoderErrorStateFaulted ? 64 : 12;
            for (NSString *s in uniq) { if (j++ == cap) { [names appendFormat:@" ... (%lu kinds)", (unsigned long)uniq.count]; break; } [names appendFormat:@" %@;", s]; }
            if (in.errorState == MTLCommandEncoderErrorStateFaulted || in.errorState == MTLCommandEncoderErrorStateAffected || i < 2 || sp.count)
                idm_log_detail("[kiln] GPU failure %d:   encoder %u '%s': %s, %lu steps:%s\n", k + 1, i,
                               in.label.UTF8String ?: "", enc_state(in.errorState), (unsigned long)sp.count, names.UTF8String);
            i++;
        }
        if (!infos.count) idm_log_detail("[kiln] GPU failure %d:   no encoder states given\n", k + 1);
    }];
    return (void *)CFBridgingRetain(cb);
}

// ---------------- GPU progress watch ----------------
// The game's command buffers (IDM_LOG=1, Metal 3) carry the compute pipelines dispatched in them. Once committed, a
// thread checks every 0.25 s: a command buffer still not completed 1 s after its commit is logged once, with its
// pipelines and the number committed behind it. One queue runs them in order, so the oldest one is the one the GPU is
// on. At exit, whatever is still running is logged too (a game that quits on a hung GPU ends before macOS kills it).
typedef struct CbRec {
    void *cb;                     // key (unretained)
    NSMutableOrderedSet<NSString *> *disp;
    uint64_t serial, commit_ns;   // commit_ns 0: still recording
    uint32_t ndisp, nind;
    struct { void *buf; uint64_t off; char name[20]; } ind[16];   // indirect dispatches: the argument buffer (retained)
    bool logged;
    struct CbRec *next;
} CbRec;
static os_unfair_lock cbmu = OS_UNFAIR_LOCK_INIT;
static CbRec *cbs_head;           // newest first
static uint64_t cb_serial;
static CbRec *cbrec(void *cb) { for (CbRec *r = cbs_head; r; r = r->next) if (r->cb == cb) return r; return NULL; }   // under cbmu
void idm_cbw_dispatch(void *cb, const char *name, uint32_t x, uint32_t y, uint32_t z, void *ind_buf, uint64_t ind_off) {
    if (!idm_detail || !cb) return;
    NSString *s = ind_buf ? [NSString stringWithFormat:@"%s indirect", name ?: "?"] : [NSString stringWithFormat:@"%s %ux%ux%u", name ?: "?", x, y, z];
    os_unfair_lock_lock(&cbmu);
    CbRec *r = cbrec(cb);
    if (r && !r->commit_ns) {
        r->ndisp++;
        if (r->disp.count < 24) [r->disp addObject:s];
        if (ind_buf && r->nind < 16) {
            r->ind[r->nind].buf = (void *)CFRetain(ind_buf); r->ind[r->nind].off = ind_off;
            snprintf(r->ind[r->nind].name, sizeof r->ind[0].name, "%s", name ?: "?"); r->nind++;
        }
    }
    os_unfair_lock_unlock(&cbmu);
}
static void cbw_report(CbRec *r, uint64_t now, const char *why) {   // under cbmu
    uint32_t behind = 0;
    for (CbRec *o = cbs_head; o && o != r; o = o->next) if (o->commit_ns) behind++;
    NSMutableString *names = [NSMutableString string];
    for (NSString *s in r->disp) { if (names.length > 1500) { [names appendString:@" ..."]; break; } [names appendFormat:@" %@;", s]; }
    id<MTLCommandBuffer> b = (__bridge id<MTLCommandBuffer>)r->cb;
    idm_log_detail("[kiln] GPU watch (%s): command buffer #%llu committed %.0f ms ago is not done (%s), %u behind it; %u dispatches:%s\n",
                   why, (unsigned long long)r->serial, (now - r->commit_ns) / 1e6, cb_status(b.status), behind, r->ndisp,
                   r->ndisp ? names.UTF8String : " none (draws or copies only)");
    for (uint32_t i = 0; i < r->nind; i++) {   // what the indirect dispatches read now (the GPU may have written it)
        id<MTLBuffer> m = (__bridge id<MTLBuffer>)r->ind[i].buf;
        const uint32_t *v = m.storageMode == MTLStorageModeShared && r->ind[i].off + 12 <= m.length ? (const uint32_t *)((const char *)m.contents + r->ind[i].off) : NULL;
        if (v) idm_log_detail("[kiln] GPU watch:   indirect %s reads %u x %u x %u threadgroups now\n", r->ind[i].name, v[0], v[1], v[2]);
        else idm_log_detail("[kiln] GPU watch:   indirect %s: its buffer is not readable by the CPU (storage %lu)\n", r->ind[i].name, (unsigned long)m.storageMode);
    }
}
static void cbw_exit(void) {
    os_unfair_lock_lock(&cbmu);
    uint64_t now = rn_now(); CbRec *oldest = NULL;
    for (CbRec *r = cbs_head; r; r = r->next) if (r->commit_ns) oldest = r;
    if (oldest && now - oldest->commit_ns > 100000000ull) cbw_report(oldest, now, "at exit");
    os_unfair_lock_unlock(&cbmu);
}
static void *cbw_thread(void *arg) {
    (void)arg;
    for (;;) {
        usleep(250000);
        os_unfair_lock_lock(&cbmu);
        uint64_t now = rn_now(); CbRec *oldest = NULL;
        for (CbRec *r = cbs_head; r; r = r->next) if (r->commit_ns) oldest = r;
        if (oldest && !oldest->logged && now - oldest->commit_ns > 1000000000ull) { oldest->logged = true; cbw_report(oldest, now, "1 s"); }
        os_unfair_lock_unlock(&cbmu);
    }
    return NULL;
}
static void cbw_start(void) { pthread_t t; pthread_create(&t, NULL, cbw_thread, NULL); pthread_detach(t); atexit(cbw_exit); }
void idm_cbw_committed(void *cb) {   // before rn_cb_commit
    if (!idm_detail || !cb || rn_m4) return;
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, cbw_start);
    os_unfair_lock_lock(&cbmu);
    CbRec *r = cbrec(cb);
    if (r) { r->commit_ns = rn_now(); r->serial = ++cb_serial; }
    os_unfair_lock_unlock(&cbmu);
}
static void cbw_begin(void *cb) {
    CbRec *r = calloc(1, sizeof *r);
    r->cb = cb; r->disp = [NSMutableOrderedSet orderedSet];
    os_unfair_lock_lock(&cbmu);
    r->next = cbs_head; cbs_head = r;
    os_unfair_lock_unlock(&cbmu);
}
static void cbw_done(void *cb) {
    os_unfair_lock_lock(&cbmu);
    for (CbRec **p = &cbs_head; *p; p = &(*p)->next)
        if ((*p)->cb == cb) {
            CbRec *r = *p; *p = r->next;
            if (r->logged) idm_log_detail("[kiln] GPU watch: command buffer #%llu done after %.0f ms (%s)\n",
                                          (unsigned long long)r->serial, (rn_now() - r->commit_ns) / 1e6,
                                          cb_status(((__bridge id<MTLCommandBuffer>)cb).status));
            for (uint32_t i = 0; i < r->nind; i++) CFRelease(r->ind[i].buf);
            r->disp = nil; free(r);
            break;
        }
    os_unfair_lock_unlock(&cbmu);
}
