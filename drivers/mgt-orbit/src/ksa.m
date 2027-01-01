// Kitten Space Agency: what the Mac port's hooks and benchmark ask of the driver, answered by Kiln. The calls, their
// arguments and the structs are the Mac port's src/game/driver/exports.h (MIT, see ORIGINS.md); they come through ksabridge
// (KSA_BRIDGE_DRIVER=<this library>). A call that is not here is answered with 0 by the bridge: not offered.
#import <Metal/Metal.h>
#include <mach/mach.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdatomic.h>
#include <string.h>
#include "idm.h"
#define KSA_EXPORT __attribute__((visibility("default")))

// ---- the benchmark's instruments
typedef struct KsaFrameStats {
    uint64_t present; double cpuMs, gpuMs;
    uint32_t draws, dispatches, passes, submits;
    int64_t allocatedMb;
    int32_t thermalState; uint32_t shadersCompiled, pipelinesCreated, drawableWidth, drawableHeight, reserved;
    int64_t footprintMb; double displayMs;
    double gpuTotalMs, threadTotalMs;   // ours, after the port's 88 bytes: totals that count while they are asked for
} KsaFrameStats;
_Static_assert(sizeof(KsaFrameStats) == 104 && offsetof(KsaFrameStats, gpuTotalMs) == 88, "KsaMtlFrameStats has this layout, then ours");

static _Atomic uint64_t presents;
static _Atomic uint32_t shown_w, shown_h;
static _Atomic uint64_t last_ns, frame_ns;
void idm_ksa_present(uint32_t w, uint32_t h, uint64_t now) {   // swap.m, each present
    uint64_t was = atomic_exchange(&last_ns, now);
    if (was) atomic_store(&frame_ns, now - was);
    atomic_store(&shown_w, w); atomic_store(&shown_h, h);
    atomic_fetch_add(&presents, 1);
}
// The add-on's benchmark (addon/Benchmark.cs) asks every frame. While it does, the time the GPU worked (command buffers that
// overlap count once) and the time the calling thread, the game's main one, ran are added up; otherwise nothing is measured.
static _Atomic uint64_t asked_ns;
static os_unfair_lock gpu_mu = OS_UNFAIR_LOCK_INIT; static double gpu_end, gpu_sum;
bool idm_ksa_measuring(void) { uint64_t t = atomic_load(&asked_ns); return t && rn_now() - t < 1000000000ull; }
void idm_ksa_commit(void *cb) {   // swap.m, each command buffer about to be committed
    if (!idm_ksa_measuring()) return;
    rn_cb_done(cb, ^(double from, double to, NSError *err) {
        (void)err; os_unfair_lock_lock(&gpu_mu);
        if (to > gpu_end) { gpu_sum += to - MAX(from, gpu_end); gpu_end = to; }
        os_unfair_lock_unlock(&gpu_mu);
    });
}
static double thread_ms(void) {
    thread_basic_info_data_t t; mach_msg_type_number_t n = THREAD_BASIC_INFO_COUNT;
    if (thread_info(pthread_mach_thread_np(pthread_self()), THREAD_BASIC_INFO, (thread_info_t)&t, &n) != KERN_SUCCESS) return 0;
    return (t.user_time.seconds + t.system_time.seconds) * 1e3 + (t.user_time.microseconds + t.system_time.microseconds) / 1e3;
}
KSA_EXPORT uint32_t ksaMtlFrameStats(KsaFrameStats *out, uint32_t size) {
    KsaFrameStats s = {0};
    s.present = atomic_load(&presents);
    s.cpuMs = atomic_load(&frame_ns) / 1e6;   // the time from present to present; the GPU's own is not measured here
    s.allocatedMb = (int64_t)(RN_OBJ(id<MTLDevice>, rn_gpu.mtl).currentAllocatedSize >> 20);
    s.thermalState = (int32_t)NSProcessInfo.processInfo.thermalState;
    s.drawableWidth = atomic_load(&shown_w); s.drawableHeight = atomic_load(&shown_h);
    task_vm_info_data_t vm; mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &n) == KERN_SUCCESS) s.footprintMb = (int64_t)(vm.phys_footprint >> 20);
    if (size >= sizeof s) {
        atomic_store(&asked_ns, rn_now());
        os_unfair_lock_lock(&gpu_mu); s.gpuTotalMs = gpu_sum * 1e3; os_unfair_lock_unlock(&gpu_mu);
        s.threadTotalMs = thread_ms();
    }
    uint32_t bytes = size < sizeof s ? size : (uint32_t)sizeof s;
    if (out) memcpy(out, &s, bytes);
    return bytes;
}
KSA_EXPORT void ksaMtlScreenshot(const char *path) { if (path && *path) idm_shot_ask(strdup(path)); }   // (a string that stays: a few hundred bytes a picture, test runs only)
KSA_EXPORT void ksaMtlMarker(const char *name, bool begin) { IDM_LOG("ksa: %s %s after %llu presents\n", begin ? "begin" : "end", name, (unsigned long long)atomic_load(&presents)); }
KSA_EXPORT uint32_t ksaMtlGpuErrors(void) { return 0; }
// ---- what this driver does not do yet, said as the hooks read it: no smaller size than the view's own (dynamic resolution
// off, no rate of ours). Without these the bridge leaves the hooks' variables as they were.
KSA_EXPORT void ksaMtlFrameRateView(uint64_t swapchain, uint32_t w, uint32_t h, uint32_t out_w, uint32_t out_h, uint32_t least_w, uint32_t least_h) {}
KSA_EXPORT void ksaMtlFrameRateSize(uint32_t *w, uint32_t *h, uint32_t *level) { *w = *h = *level = 0; }
KSA_EXPORT void ksaMtlFrameRateBeginFrame(uint32_t *w, uint32_t *h, uint32_t *level) { *w = *h = *level = 0; }
