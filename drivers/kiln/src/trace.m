// IDM_TRACE=1: every device function Kiln hands out goes through a small trampoline that counts the call, calls the
// function (its arguments untouched, up to 8 stack arguments) and logs a result other than VK_SUCCESS. The log gets
// the first calls in order (repeats folded into "x N") and, every two seconds, the functions called since the last
// report: what a game does while it seems stuck, vkCmd* included (Wine's +vulkan does not trace those). A debugging
// aid; off by default.
#import <Foundation/Foundation.h>
#include <pthread.h>
#include <stdatomic.h>
#include <string.h>
#include <unistd.h>
#include "idm.h"
#include "trace_gen.h"   // made at build (tools/probe_gen.py ... results): the commands returning a VkResult

#define TRACE_N 2048
#define TRACE_SEQ 6000   // lines of the call sequence

const void *idm_trace_target[TRACE_N];
static const char *trace_name[TRACE_N];
static _Atomic uint64_t trace_count[TRACE_N];
static uint64_t trace_seen[TRACE_N];
static bool trace_isres[TRACE_N];
static uint32_t trace_n;
static pthread_mutex_t trace_mu = PTHREAD_MUTEX_INITIALIZER;
static int seq_last = -1; static uint64_t seq_rep; static uint32_t seq_lines;

// the trampolines: entry i is "mov w17, #i; b common". common keeps x0-x8 and q0-q7, asks for the target, copies the
// caller's first 64 bytes of stack arguments under its own frame, calls the target with the registers as they came,
// then reports the result (x0) and returns it
__asm__(
    ".text\n"
    ".p2align 3\n"
    ".globl _idm_trace_tramp\n"
    "_idm_trace_tramp:\n"
    ".set tr_i, 0\n"
    ".rept 2048\n"
    "  movz w17, #tr_i\n"
    "  b Ltrace_common\n"
    "  .set tr_i, tr_i + 1\n"
    ".endr\n"
    "Ltrace_common:\n"
    "  stp x29, x30, [sp, #-16]!\n"
    "  mov x29, sp\n"
    "  sub sp, sp, #288\n"
    "  stp x0, x1, [sp, #64]\n"
    "  stp x2, x3, [sp, #80]\n"
    "  stp x4, x5, [sp, #96]\n"
    "  stp x6, x7, [sp, #112]\n"
    "  str x8, [sp, #128]\n"
    "  stp q0, q1, [sp, #144]\n"
    "  stp q2, q3, [sp, #176]\n"
    "  stp q4, q5, [sp, #208]\n"
    "  stp q6, q7, [sp, #240]\n"
    "  stp x19, x20, [sp, #272]\n"
    "  mov w20, w17\n"
    "  mov w0, w17\n"
    "  bl _idm_trace_hit\n"
    "  mov x19, x0\n"
    "  ldp x0, x1, [x29, #16]\n"
    "  stp x0, x1, [sp, #0]\n"
    "  ldp x0, x1, [x29, #32]\n"
    "  stp x0, x1, [sp, #16]\n"
    "  ldp x0, x1, [x29, #48]\n"
    "  stp x0, x1, [sp, #32]\n"
    "  ldp x0, x1, [x29, #64]\n"
    "  stp x0, x1, [sp, #48]\n"
    "  ldp q6, q7, [sp, #240]\n"
    "  ldp q4, q5, [sp, #208]\n"
    "  ldp q2, q3, [sp, #176]\n"
    "  ldp q0, q1, [sp, #144]\n"
    "  ldr x8, [sp, #128]\n"
    "  ldp x6, x7, [sp, #112]\n"
    "  ldp x4, x5, [sp, #96]\n"
    "  ldp x2, x3, [sp, #80]\n"
    "  ldp x0, x1, [sp, #64]\n"
    "  blr x19\n"
    "  str x0, [sp, #64]\n"
    "  mov x1, x0\n"
    "  mov w0, w20\n"
    "  bl _idm_trace_ret\n"
    "  ldr x0, [sp, #64]\n"
    "  ldp x19, x20, [sp, #272]\n"
    "  mov sp, x29\n"
    "  ldp x29, x30, [sp], #16\n"
    "  ret\n");
extern char idm_trace_tramp[];

// The last calls before the game goes quiet: a ring of the last LAST_N calls (function, thread, and the result of
// those returning one), written to the log at the first report with no calls (a game that stops calling and spins:
// what it did just before). Indiana Jones and the Great Circle, 2026-12-10.
#define LAST_N 1024
typedef struct { uint16_t fn; uint8_t ret_entry; int32_t r; uint32_t tid; } LastCall;
static LastCall last_ring[LAST_N];
static _Atomic uint64_t last_head;
static void last_put(uint32_t i, bool ret_entry, int32_t r) {
    uint64_t k = atomic_fetch_add_explicit(&last_head, 1, memory_order_relaxed);
    LastCall *c = &last_ring[k % LAST_N];
    c->fn = (uint16_t)i; c->ret_entry = ret_entry; c->r = r; c->tid = pthread_mach_thread_np(pthread_self());
}
// each thread's call in progress (every function, those returning nothing too): a thread stuck inside Kiln shows at
// the quiet reports with the function and how long it has been there
#define CALL_SLOTS 256
static struct { _Atomic uint32_t tid; _Atomic uint32_t fn; _Atomic uint64_t t0; } in_call[CALL_SLOTS];
static __thread int my_call = -1;
static void call_enter(uint32_t i) {
    if (my_call < 0) {
        uint32_t tid = pthread_mach_thread_np(pthread_self());
        for (int k = 0; k < CALL_SLOTS && my_call < 0; k++) { uint32_t z = 0; if (atomic_compare_exchange_strong(&in_call[k].tid, &z, tid)) my_call = k; }
        if (my_call < 0) my_call = CALL_SLOTS;   // full: this thread untracked
    }
    if (my_call >= CALL_SLOTS) return;
    atomic_store_explicit(&in_call[my_call].t0, rn_now(), memory_order_relaxed);
    atomic_store_explicit(&in_call[my_call].fn, i + 1, memory_order_release);
}
static void call_exit(void) { if (my_call >= 0 && my_call < CALL_SLOTS) atomic_store_explicit(&in_call[my_call].fn, 0, memory_order_release); }
static void call_dump(void) {
    uint64_t now = rn_now(); int n = 0;
    for (int k = 0; k < CALL_SLOTS; k++) {
        uint32_t f = atomic_load(&in_call[k].fn); if (!f) continue;
        n++; IDM_LOG("trace: thread %u is inside %s for %.1f s\n", atomic_load(&in_call[k].tid), trace_name[f - 1], (now - atomic_load(&in_call[k].t0)) / 1e9);
    }
    if (!n) IDM_LOG("trace: no thread is inside a Kiln call\n");
}
void idm_pipe_inflight_dump(void);   // pipeline.m: threads still inside vkCreateGraphicsPipelines
static void last_dump(void) {
    idm_pipe_inflight_dump();
    call_dump();
    uint64_t h = atomic_load(&last_head), from = h > LAST_N ? h - LAST_N : 0;
    IDM_LOG("trace: the last %llu calls before the quiet (thread, function, result; repeats folded):\n", (unsigned long long)(h - from));
    for (uint64_t k = from; k < h; ) {
        LastCall c = last_ring[k % LAST_N]; uint64_t n = 1;
        while (k + n < h) { LastCall d = last_ring[(k + n) % LAST_N]; if (d.fn != c.fn || d.tid != c.tid || d.ret_entry != c.ret_entry || d.r != c.r) break; n++; }
        if (c.ret_entry) IDM_LOG("trace last: %5u %s returned %d%s\n", c.tid, trace_name[c.fn], c.r, n > 1 ? " (repeated)" : "");
        else if (n > 1) IDM_LOG("trace last: %5u %s x %llu\n", c.tid, trace_name[c.fn], (unsigned long long)n);
        else IDM_LOG("trace last: %5u %s\n", c.tid, trace_name[c.fn]);
        k += n;
    }
}
static void seq_flush(void) {
    if (seq_last < 0) return;
    if (seq_rep > 1) IDM_LOG("trace: %s x %llu\n", trace_name[seq_last], (unsigned long long)seq_rep);
    else IDM_LOG("trace: %s\n", trace_name[seq_last]);
    seq_lines++;
}
static int cmp_name(const void *a, const void *b) { return strcmp(*(const char *const *)a, *(const char *const *)b); }
// a result other than VK_SUCCESS: the first 300 in the log, then counted in the reports
static _Atomic uint32_t ret_said;
void idm_trace_ret(uint32_t i, uint64_t r) {
    call_exit();
    if (!trace_isres[i]) return;
    last_put(i, true, (int32_t)r);
    if ((int32_t)r == VK_SUCCESS) return;
    if (atomic_fetch_add(&ret_said, 1) < 300) IDM_LOG("trace: %s returned %d\n", trace_name[i], (int)(int32_t)r);
}
const void *idm_trace_hit(uint32_t i) {
    atomic_fetch_add_explicit(&trace_count[i], 1, memory_order_relaxed);
    last_put(i, false, 0);
    call_enter(i);
    if (seq_lines < TRACE_SEQ) {
        pthread_mutex_lock(&trace_mu);
        if ((int)i == seq_last) seq_rep++;
        else { seq_flush(); seq_last = (int)i; seq_rep = 1; }
        if (seq_lines == TRACE_SEQ) IDM_LOG("trace: the sequence ends here (%d lines); reports every two seconds follow\n", TRACE_SEQ);
        pthread_mutex_unlock(&trace_mu);
    }
    return idm_trace_target[i];
}
static void *reporter(void *x) {
    (void)x;
    for (uint32_t round = 1;; round++) {
        sleep(2);
        pthread_mutex_lock(&trace_mu);
        if (seq_lines < TRACE_SEQ) { seq_flush(); seq_last = -1; seq_rep = 0; }   // the run so far, before the report
        uint32_t n = trace_n;
        pthread_mutex_unlock(&trace_mu);
        char line[1024]; size_t len = 0; uint64_t total = 0; uint32_t shown = 0;
        uint64_t d[TRACE_N];
        for (uint32_t i = 0; i < n; i++) { uint64_t c = atomic_load(&trace_count[i]); d[i] = c - trace_seen[i]; trace_seen[i] = c; total += d[i]; }
        for (; shown < 12; shown++) {   // the largest first
            uint32_t best = UINT32_MAX;
            for (uint32_t i = 0; i < n; i++) if (d[i] && (best == UINT32_MAX || d[i] > d[best])) best = i;
            if (best == UINT32_MAX) break;
            int k = snprintf(line + len, sizeof line - len, "%s%s %llu", shown ? ", " : "", trace_name[best], (unsigned long long)d[best]);
            if (k < 0 || (size_t)k >= sizeof line - len) break;
            len += (size_t)k; d[best] = 0;
        }
        static bool quiet = true;
        static uint32_t quiet_for;
        if (total) IDM_LOG("trace: report %u (2 s): %llu calls: %s\n", round, (unsigned long long)total, line);
        else {
            IDM_LOG("trace: report %u (2 s): no calls\n", round);
            if (!quiet) { last_dump(); quiet_for = 0; }
            else if (++quiet_for % 5 == 0) { idm_pipe_inflight_dump(); call_dump(); }   // every 10 quiet seconds: still the same ones?
        }
        quiet = total == 0;
    }
    return NULL;
}
bool idm_trace_on(void) {
    static int v = -1;
    if (v < 0) {
        const char *e = getenv("IDM_TRACE"); v = e && *e == '1';
        if (v) {
            IDM_LOG("trace: on (IDM_TRACE=1): every device function counted, the first calls in order\n");
            pthread_t t; pthread_create(&t, NULL, reporter, NULL); pthread_detach(t);
        }
    }
    return v;
}
PFN_vkVoidFunction idm_trace_wrap(const char *name, PFN_vkVoidFunction f) {
    if (!f || !name) return f;
    pthread_mutex_lock(&trace_mu);
    uint32_t i = 0;
    while (i < trace_n && (idm_trace_target[i] != (const void *)f || strcmp(trace_name[i], name))) i++;
    if (i == trace_n) {
        if (trace_n == TRACE_N) { pthread_mutex_unlock(&trace_mu); IDM_ONCE(1, "trace: no trampoline left for %s\n", name); return f; }
        trace_name[i] = strdup(name); idm_trace_target[i] = (const void *)f;
        trace_isres[i] = bsearch(&name, trace_result_cmds, sizeof trace_result_cmds / sizeof *trace_result_cmds, sizeof *trace_result_cmds, cmp_name) != NULL;
        trace_n++;
    }
    pthread_mutex_unlock(&trace_mu);
    return (PFN_vkVoidFunction)(void *)(idm_trace_tramp + 8 * i);
}
