// d3d12core.so: the Mac half of ue5-metal. Wine calls these through __wine_unix_call_funcs, in the order of
// ../shared/calls.h. Objects cross as retained pointers (handles); UC_RELEASE lets them go.
#import <Metal/Metal.h>
#include <dlfcn.h>
#include <stdarg.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "ue5m_mac.h"
#include <mach/mach_time.h>

id<MTLDevice> ue5m_device;
int ue5m_log_on;

void ue5m_mlog(const char *fmt, ...) {
    char line[1024];
    va_list ap; va_start(ap, fmt);
    vsnprintf(line, sizeof line, fmt, ap);
    va_end(ap);
    fprintf(stderr, "[ue5m] %s\n", line);
}

// ---- fences: Metal shared events. Every change anyone may wait for moves one generation number ----
static pthread_mutex_t gen_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t gen_cond = PTHREAD_COND_INITIALIZER;
static uint64_t generation;

void ue5m_fence_changed(void) {
    pthread_mutex_lock(&gen_lock);
    generation++;
    pthread_cond_broadcast(&gen_cond);
    pthread_mutex_unlock(&gen_lock);
}

// waits until the generation is no longer `seen`, at most ms; returns the generation now
static uint64_t wait_generation(uint64_t seen, uint64_t ms) {
    struct timespec until;
    clock_gettime(CLOCK_REALTIME, &until);
    until.tv_sec += ms / 1000; until.tv_nsec += (long)(ms % 1000) * 1000000;
    if (until.tv_nsec >= 1000000000) { until.tv_sec++; until.tv_nsec -= 1000000000; }
    pthread_mutex_lock(&gen_lock);
    while (generation == seen)
        if (pthread_cond_timedwait(&gen_cond, &gen_lock, &until)) break;
    uint64_t now = generation;
    pthread_mutex_unlock(&gen_lock);
    return now;
}

static int fence_create(void *p) {
    struct uc_object *a = p;
    id<MTLSharedEvent> e = [ue5m_device newSharedEvent];
    e.signaledValue = a->a;
    a->handle = HANDLE_OF(e);
    return 0;
}

static int fence_value(void *p) {
    struct uc_object *a = p;
    a->a = OBJ(id<MTLSharedEvent>, a->handle).signaledValue;
    return 0;
}

static int fence_set(void *p) {
    struct uc_object *a = p;
    OBJ(id<MTLSharedEvent>, a->handle).signaledValue = a->a;
    ue5m_fence_changed();
    return 0;
}

static int fence_wait(void *p) {
    struct uc_object *a = p;
    id<MTLSharedEvent> e = OBJ(id<MTLSharedEvent>, a->handle);
    uint64_t want = a->a, limit = a->b, waited = 0;
    pthread_mutex_lock(&gen_lock); uint64_t seen = generation; pthread_mutex_unlock(&gen_lock);
    while (e.signaledValue < want && waited < limit) {
        seen = wait_generation(seen, 50);
        waited += 50;
    }
    a->a = e.signaledValue >= want;
    return 0;
}

static int fence_watch(void *p) {
    struct uc_object *a = p;
    a->a = wait_generation(a->a, a->b);
    return 0;
}

static int release(void *p) {
    struct uc_object *a = p;
    if (a->handle) { ue5m_untrack((__bridge id)(void *)(uintptr_t)a->handle); CFRelease((CFTypeRef)(uintptr_t)a->handle); }
    return 0;
}

// ---- the device ----
static int init(void *p) {
    struct uc_init *i = p;
    const char *v = getenv("UE5M_LOG");
    ue5m_log_on = v && *v == '1';
    ue5m_device = MTLCreateSystemDefaultDevice();
    if (!ue5m_device) return 1;
    snprintf(i->name, sizeof i->name, "%s", ue5m_device.name.UTF8String);
    i->registry_id = ue5m_device.registryID;
    i->working_set = ue5m_device.recommendedMaxWorkingSetSize;
    i->max_buffer = ue5m_device.maxBufferLength;
    i->apple_family = 7;
    for (int f = 10; f >= 7; f--)
        if ([ue5m_device supportsFamily:(MTLGPUFamily)(MTLGPUFamilyApple1 + f - 1)]) { i->apple_family = f; break; }
    i->simd_width = 32;
    i->converter = ue5m_converter_load();
    return 0;
}

static int not_yet(void *p) { return 1; }

// the clock timestamps are read from (replay.m's end_query), in ns
static int clock_now(void *p) {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    ((struct uc_object *)p)->a = mach_absolute_time() * tb.numer / tb.denom;
    return 0;
}

const void *__wine_unix_call_funcs[] = {
    [UC_INIT] = init,
    [UC_QUEUE_CREATE] = ue5m_queue_create,
    [UC_SUBMIT] = ue5m_submit,
    [UC_FENCE_CREATE] = fence_create,
    [UC_FENCE_VALUE] = fence_value,
    [UC_FENCE_SET] = fence_set,
    [UC_FENCE_WAIT] = fence_wait,
    [UC_FENCE_WATCH] = fence_watch,
    [UC_QUEUE_SIGNAL] = ue5m_queue_signal,
    [UC_QUEUE_WAIT] = ue5m_queue_wait,
    [UC_RELEASE] = release,
    [UC_BUFFER_CREATE] = ue5m_buffer_create,
    [UC_TEXTURE_CREATE] = ue5m_texture_create,
    [UC_VIEW_CREATE] = ue5m_view_create,
    [UC_SWAPCHAIN_CREATE] = ue5m_swapchain_create,
    [UC_PRESENT] = ue5m_present,
    [UC_SWAPCHAIN_RESIZE] = ue5m_swapchain_resize,
    [UC_PIPELINE_CREATE] = ue5m_pipeline_create,
    [UC_ROOTSIG_CREATE] = ue5m_rootsig_create,
    [UC_CLOCK] = clock_now,
    [UC_SAMPLER_CREATE] = ue5m_sampler_create,
    [UC_HEAP_CREATE] = ue5m_heap_create,
};
_Static_assert(sizeof(__wine_unix_call_funcs) / sizeof(__wine_unix_call_funcs[0]) == UC_COUNT, "a call has no entry");
