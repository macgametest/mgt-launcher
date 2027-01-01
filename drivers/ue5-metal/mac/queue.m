// Command queues: each D3D12 queue is one Metal queue. ExecuteCommandLists is one command buffer.
#include "ue5m_mac.h"
#include <pthread.h>
#include <execinfo.h>
#include <objc/runtime.h>

@implementation UE5MQueue
@end

int ue5m_queue_create(void *p) {
    struct uc_object *a = p;
    UE5MQueue *q = [UE5MQueue new];
    q.queue = [ue5m_device newCommandQueueWithMaxCommandBufferCount:256];
    q.type = (uint32_t)a->a;
    if (!q.queue) return 1;
    ue5m_residency_for(q.queue);
    q->fence[0] = [ue5m_device newFence]; q->fence[1] = [ue5m_device newFence];
    a->handle = HANDLE_OF(q);
    return 0;
}

// the stall watchdog (UE5M_LOG): command buffers made and done, and the last GPU waits on events
static _Atomic uint64_t cb_made, cb_done, submit_in, submit_replayed, submit_out;
static struct { __unsafe_unretained id<MTLSharedEvent> event; __unsafe_unretained UE5MQueue *queue; uint64_t value; } waits[64];
static _Atomic unsigned wait_at;
static pthread_mutex_t waits_lock = PTHREAD_MUTEX_INITIALIZER;
static NSMutableSet *wait_events;    // keeps the events the ring names alive

// UE5M_PROF_SPLIT: the labelled command buffers not done yet, oldest first
static NSMutableArray<id<MTLCommandBuffer>> *inflight;
void ue5m_inflight(id<MTLCommandBuffer> cb, int add) {
    pthread_mutex_lock(&waits_lock);
    if (!inflight) inflight = [NSMutableArray new];
    if (add) [inflight addObject:cb]; else [inflight removeObjectIdenticalTo:cb];
    pthread_mutex_unlock(&waits_lock);
}

void ue5m_stall_report(double seconds) {
    ue5m_mlog("no present for %.0f s: %llu command buffers made, %llu done; submits %llu in, %llu replayed, %llu out", seconds,
              (unsigned long long)cb_made, (unsigned long long)cb_done, (unsigned long long)submit_in,
              (unsigned long long)submit_replayed, (unsigned long long)submit_out);
    pthread_mutex_lock(&waits_lock);
    for (unsigned i = 0; i < 64; i++) {
        if (!waits[i].event) continue;
        uint64_t now = waits[i].event.signaledValue;
        if (now < waits[i].value)
            ue5m_mlog("  queue %p waits for event %p to reach %llu: it is at %llu", (__bridge void *)waits[i].queue,
                      (__bridge void *)waits[i].event, (unsigned long long)waits[i].value, (unsigned long long)now);
    }
    NSUInteger n = inflight.count;
    NSCountedSet *kinds = [NSCountedSet new];
    for (id<MTLCommandBuffer> cb in inflight)
        [kinds addObject:[NSString stringWithFormat:@"queue %p status %lu", (__bridge void *)cb.commandQueue, (unsigned long)cb.status]];
    for (NSString *k in kinds) ue5m_mlog("  %lu command buffers: %s", (unsigned long)[kinds countForObject:k], k.UTF8String);
    for (id<MTLCommandBuffer> cb in inflight)
        if (cb.status >= MTLCommandBufferStatusCommitted) { ue5m_mlog("  oldest committed not done: %s", cb.label.UTF8String); break; }
    NSMutableSet *queues = [NSMutableSet new];
    for (NSUInteger i = 0; i < n; i++) {     // the oldest of each queue, and its event's value now
        id<MTLCommandBuffer> cb = inflight[i];
        if ([queues containsObject:cb.commandQueue]) continue;
        [queues addObject:cb.commandQueue];
        ue5m_mlog("  oldest not done (%lu in flight, status %lu): %s", (unsigned long)n, (unsigned long)cb.status, cb.label.UTF8String);
        NSData *bt = objc_getAssociatedObject(cb, &cb_made);
        char **sym = bt ? backtrace_symbols((void *const *)bt.bytes, (int)(bt.length / sizeof(void *))) : NULL;
        for (int k = 0; sym && k < (int)(bt.length / sizeof(void *)); k++) ue5m_mlog("    made at %s", sym[k]);
        free(sym);
    }
    for (unsigned i = 0; i < 64; i++)
        if (waits[i].event) ue5m_mlog("  event %p is at %llu", (__bridge void *)waits[i].event, (unsigned long long)waits[i].event.signaledValue);
    pthread_mutex_unlock(&waits_lock);
}

id<MTLCommandBuffer> ue5m_command_buffer(UE5MQueue *q) {
    id<MTLCommandBuffer> cb = [q.queue commandBufferWithUnretainedReferences];
    cb_made++;
    if (ue5m_log_on) {
        cb.label = [NSString stringWithFormat:@"queue %p: work", (__bridge void *)q];
        void *frames[16]; int n = backtrace(frames, 16);      // where it was made, for the stall report
        objc_setAssociatedObject(cb, &cb_made, [NSData dataWithBytes:frames length:n * sizeof(void *)], OBJC_ASSOCIATION_RETAIN);
        ue5m_inflight(cb, 1);
    }
    [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
        cb_done++;
        if (ue5m_log_on) ue5m_inflight(done, 0);
        if (done.error) ue5m_mlog("command buffer failed: %s", done.error.localizedDescription.UTF8String);
        if (done.GPUEndTime > done.GPUStartTime) ue5m_prof.gpu_ns += (uint64_t)((done.GPUEndTime - done.GPUStartTime) * 1e9);
        ue5m_fence_changed();
    }];
    return cb;
}

int ue5m_submit(void *p) {
    struct uc_submit *s = p;
    submit_in++;
    @autoreleasepool {
        UE5MQueue *q = OBJ(UE5MQueue *, s->queue);
        uint64_t t0 = ue5m_now_ns();
        ue5m_residency_commit();
        id<MTLCommandBuffer> cb = ue5m_command_buffer(q);
        if (ue5m_log_on) cb.label = [NSString stringWithFormat:@"queue %p: submit of %u lists", (__bridge void *)q, s->count];
        id<MTLCommandBuffer> given = cb;
        cb = ue5m_replay(q, cb, s->data, s->size, s->count);
        submit_replayed++;
        if (cb != given) { static int said; if (said++ < 5) ue5m_mlog("submit: replay returned another command buffer"); }
        uint64_t t1 = ue5m_now_ns();
        @try { [cb commit]; }
        @catch (NSException *x) {
            static long n;
            if (++n <= 20 || !(n % 1000)) ue5m_mlog("submit %ld: commit refused: %s: %s", n, x.name.UTF8String, x.reason.UTF8String);
        }
        if (cb.status < MTLCommandBufferStatusCommitted) { static int said; if (said++ < 5) ue5m_mlog("submit: status %lu after commit", (unsigned long)cb.status); }
        submit_out++;
        ue5m_prof.submits++;
        ue5m_prof.replay_ns += t1 - t0;
        ue5m_prof.commit_wait_ns += ue5m_now_ns() - t1;
    }
    return 0;
}

int ue5m_queue_signal(void *p) {
    struct uc_object *a = p;
    @autoreleasepool {
        id<MTLCommandBuffer> cb = ue5m_command_buffer(OBJ(UE5MQueue *, a->handle));
        if (ue5m_log_on) cb.label = [NSString stringWithFormat:@"queue %p: signal %p to %llu", (__bridge void *)OBJ(UE5MQueue *, a->handle),
                                     (__bridge void *)OBJ(id<MTLSharedEvent>, a->a), (unsigned long long)a->b];
        [cb encodeSignalEvent:OBJ(id<MTLSharedEvent>, a->a) value:a->b];
        [cb commit];
    }
    return 0;
}

int ue5m_queue_wait(void *p) {
    struct uc_object *a = p;
    @autoreleasepool {
        id<MTLCommandBuffer> cb = ue5m_command_buffer(OBJ(UE5MQueue *, a->handle));
        id<MTLSharedEvent> ev = OBJ(id<MTLSharedEvent>, a->a);
        if (ue5m_log_on) {
            pthread_mutex_lock(&waits_lock);
            if (!wait_events) wait_events = [NSMutableSet new];
            [wait_events addObject:ev];
            unsigned i = wait_at++ % 64;
            waits[i].event = ev; waits[i].queue = OBJ(UE5MQueue *, a->handle); waits[i].value = a->b;
            pthread_mutex_unlock(&waits_lock);
        }
        if (ue5m_log_on) cb.label = [NSString stringWithFormat:@"queue %p: wait for %p to reach %llu (at %llu when sent)",
                                     (__bridge void *)OBJ(UE5MQueue *, a->handle), (__bridge void *)ev, (unsigned long long)a->b,
                                     (unsigned long long)ev.signaledValue];
        [cb encodeWaitForEvent:ev value:a->b];
        [cb commit];
    }
    return 0;
}
