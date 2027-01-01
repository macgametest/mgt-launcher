// The Mac half's shared declarations.
#pragma once
#import <Metal/Metal.h>
#include "../shared/calls.h"
#include "../shared/stream.h"

#define HANDLE_OF(obj) ((uint64_t)(uintptr_t)(__bridge_retained void *)(obj))
#define OBJ(type, h) ((__bridge type)(void *)(uintptr_t)(h))

extern id<MTLDevice> ue5m_device;
extern int ue5m_log_on;
void ue5m_mlog(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
#define MTRACE(...) do { if (ue5m_log_on) ue5m_mlog(__VA_ARGS__); } while (0)
void ue5m_fence_changed(void);

// queue.m
@interface UE5MQueue : NSObject {
@public
    id<MTLFence> fence[2];      // encoders wait for the one before them (replay.m)
    uint32_t fence_next;
}
@property(nonatomic, strong) id<MTLCommandQueue> queue;
@property(nonatomic) uint32_t type;
@end
id<MTLCommandBuffer> ue5m_command_buffer(UE5MQueue *q);
int ue5m_queue_create(void *p);
int ue5m_submit(void *p);
int ue5m_queue_signal(void *p);
int ue5m_queue_wait(void *p);

// replay.m: plays a submission's records into a command buffer (the driver and the replay tool both use it)
// what replay did, for the present log: draws and dispatches played and skipped
extern _Atomic uint64_t ue5m_played, ue5m_skipped;
extern _Atomic int64_t ue5m_live_bytes;     // buffers and textures alive (views.m)
// profile counters (UE5M_LOG): summed between two logs in present (swapchain.m)
struct ue5m_prof {
    _Atomic uint64_t submits, records, render_enc, compute_enc, blit_enc, draws, dispatches;
    _Atomic uint64_t replay_ns, gpu_ns, pipelines, pipeline_ns, commit_wait_ns, present_ns;
};
extern struct ue5m_prof ue5m_prof;
uint64_t ue5m_now_ns(void);
void ue5m_stall_report(double seconds);
void ue5m_inflight(id<MTLCommandBuffer> cb, int add);   // queue.m: labelled command buffers in flight   // queue.m: what the GPU waits for
// returns the command buffer to commit (with UE5M_PROF_SPLIT=1 it commits others before it, one per pass or dispatch)
id<MTLCommandBuffer> ue5m_replay(UE5MQueue *q, id<MTLCommandBuffer> cb, const uint8_t *data, size_t size, uint32_t count);

// resource.m
MTLPixelFormat ue5m_format(uint32_t dxgi);
int ue5m_buffer_create(void *p);
int ue5m_texture_create(void *p);
int ue5m_heap_create(void *p);

// swapchain.m
int ue5m_swapchain_create(void *p);
int ue5m_swapchain_resize(void *p);
int ue5m_present(void *p);

// converter.m: root signatures and pipelines through Apple's Metal Shader Converter (weak-linked)
int ue5m_converter_load(void);
int ue5m_rootsig_create(void *p);
int ue5m_pipeline_create(void *p);
MTLCompareFunction ue5m_compare(uint32_t f);
@interface UE5MRootSig : NSObject {
@public
    uint8_t kind[64];           // IRRootParameterType of each root parameter
    uint32_t offset[64];        // its place in the top-level argument buffer
    uint32_t count, size;
    // static samplers: the converter reaches them through pointers after the parameters, to a table of ours
    uint32_t nstatic, static_offset[16];
    uint64_t static_value[16];
}
@property(nonatomic) struct IRRootSignature *ir;
@property(nonatomic, strong) id<MTLBuffer> static_samplers;
@end
@interface UE5MPipeline : NSObject {
@public
    int is_compute, needs_draw_params, has_depth, front_ccw, wireframe, depth_clip;
    uint32_t tg[3], vertex_slots;
    uint64_t hash[2];       // FNV-1a of the DXIL as the Windows half names it: compute or vertex, pixel
    MTLCullMode cull;
    float depth_bias, depth_bias_clamp, slope_bias;
}
@property(nonatomic, strong) id<MTLRenderPipelineState> render;
@property(nonatomic, strong) id<MTLComputePipelineState> compute;
@property(nonatomic, strong) id<MTLDepthStencilState> depth;
@property(nonatomic, strong) UE5MRootSig *rootsig;
@end

// views.m: what every buffer and texture is known by (residency, GPU addresses), views and samplers
void ue5m_track(id<MTLResource> r);                 // a new buffer or texture
int ue5m_live(uint64_t handle);                      // a buffer or texture handle not released
id<MTLTexture> ue5m_view_with_id(id resource, uint64_t rid);   // a view entry's texture
void ue5m_track_heap(id<MTLHeap> h);                // a new heap (its resources are resident with it)
void ue5m_untrack(id obj);                          // one let go (UC_RELEASE)
id<MTLBuffer> ue5m_buffer_at(uint64_t va, uint64_t *offset);   // the buffer holding a GPU address
void ue5m_residency_for(id<MTLCommandQueue> q);     // a new queue sees every resource
void ue5m_residency_commit(void);                   // before a submit: what was added or let go
int ue5m_view_create(void *p);
int ue5m_sampler_create(void *p);
