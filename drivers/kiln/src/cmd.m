// Kiln: command buffers. A command buffer records straight into a Metal command buffer from
// vkBeginCommandBuffer; vkQueueSubmit commits it (swap.m). The argument buffer ring, the descriptor set encoding and
// the draw and dispatch bodies are DOOM Eternal Recomp's (src/render/rn_draw.m, rn_pass.m, rn_debug.m; MIT), here
// reading the state the game set through the API instead of the engine's own fields.
#import <Metal/Metal.h>
#include <pthread.h>
#include <os/lock.h>
#include <stdatomic.h>
#include "idm.h"
#include "conv.h"   // IDM_DRAW_INFO_INDEX
#include <sys/stat.h>

#define VKCMD(cb) IdmCmd *ic = (IdmCmd *)(cb); RnCmd *cmd = &ic->rn; (void)cmd; idm_cur_cmd = __func__; IDM_STREAM(cb)
static id<MTLDevice> dev(void) { return RN_OBJ(id<MTLDevice>, rn_gpu.mtl); }

bool idm_has_stencil(uint32_t f) { return f == MTLPixelFormatDepth32Float_Stencil8 || f == MTLPixelFormatStencil8 || f == MTLPixelFormatX32_Stencil8; }
bool idm_is_depth(uint32_t f) { return f == MTLPixelFormatDepth32Float || f == MTLPixelFormatDepth16Unorm || f == MTLPixelFormatDepth32Float_Stencil8; }
static bool is_uint(MTLPixelFormat f) {
    switch (f) {
    case MTLPixelFormatR8Uint: case MTLPixelFormatRG8Uint: case MTLPixelFormatRGBA8Uint: case MTLPixelFormatR16Uint:
    case MTLPixelFormatRG16Uint: case MTLPixelFormatRGBA16Uint: case MTLPixelFormatR32Uint: case MTLPixelFormatRG32Uint:
    case MTLPixelFormatRGBA32Uint: case MTLPixelFormatRGB10A2Uint: return true;
    default: return false;
    }
}
static bool is_sint(MTLPixelFormat f) {
    switch (f) {
    case MTLPixelFormatR8Sint: case MTLPixelFormatRG8Sint: case MTLPixelFormatRGBA8Sint: case MTLPixelFormatR16Sint:
    case MTLPixelFormatRG16Sint: case MTLPixelFormatRGBA16Sint: case MTLPixelFormatR32Sint: case MTLPixelFormatRG32Sint:
    case MTLPixelFormatRGBA32Sint: return true;
    default: return false;
    }
}

// ---------------- what rn_debug.m gave the renderer's files: encoder order, no capture, no profiler ----------------
// Metal's hazard tracking is on by default (correctness first); IDM_UNTRACKED=1 turns it off for the
// renderer's own faster way. Either way every encoder waits for the one before (the order fence below): the driver's
// own helper buffers are untracked, and Vulkan's barriers between passes, dispatches and copies all hold.
_Bool rn_untracked(void) {
    static int v = -1;
    if (v < 0) { const char *e = getenv("IDM_UNTRACKED"); v = e && *e == '1'; IDM_LOG("hazard tracking %s\n", v ? "off (IDM_UNTRACKED=1)" : "on"); }
    return v;
}
_Bool rn_dbg_capturing(void) { return false; }
_Bool rn_prof_on(void) { return false; }
void rn_prof_name(RnCmd *c, const char *n) { (void)c; (void)n; }
void rn_dbg_present(void *cb, void *t) { (void)cb; (void)t; }
static id<MTLFence> order_fence(void) {
    static id<MTLFence> f; static dispatch_once_t once;
    dispatch_once(&once, ^{ f = [dev() newFence]; f.label = @"encoder order"; });
    return f;
}
void *rn_order_fence_obj(void) { return (__bridge void *)order_fence(); }
// Each speed change has a switch, on unless it is 0. Logged once.
bool idm_switch(const char *name, int *state) {
    if (*state < 0) { const char *e = getenv(name); int v = !(e && !strcmp(e, "0")); IDM_LOG("%s %s\n", name, v ? "on" : "off"); *state = v; }
    return *state;
}
bool idm_overlap_on(void) { static int v = -1; return idm_switch("IDM_OVERLAP", &v) && !(idm_try_off & IDM_TRY_OVERLAP); }   // (Metal 4: dispatches run side by side unless a barrier says otherwise)
static bool ahead_on(void) { static int v = -1; return idm_switch("IDM_COUNT_AHEAD", &v) && !(idm_try_off & IDM_TRY_AHEAD); }   // (on Metal 4 too)
bool idm_rt_full_on(void) { return !(idm_try_off & IDM_TRY_RTFULL); }   // rn_rt.m: full builds in a chain of updates (IDM_GUARD_TRY: off in its turn)
bool idm_prep_on(void) { static int v = -1; return idm_switch("IDM_RT_PREP", &v) && !(idm_try_off & IDM_TRY_PREP) && !rn_m4; }   // rn_rt.m: the step before builds as jobs that may overlap
static bool pass_overlap_on(void) { static int v = -1; return idm_switch("IDM_PASS_OVERLAP", &v) && !(idm_try_off & IDM_TRY_PASS); }   // (on Metal 4 too)
// The second order fence: each render pass updates it when its vertex stage is done (and its lists, when made ahead).
// A pass whose vertex stage needs nothing of the passes before it (no barrier for that stage since the last pass
// began) waits with that stage for this one only, with its pixel stage for the first one as ever. Whatever an earlier
// barrier asked for holds: that pass's vertex stage waited for everything before it, and later ones wait for it.
static id<MTLFence> vertex_fence(void) {
    static id<MTLFence> f; static dispatch_once_t once;
    dispatch_once(&once, ^{ f = [dev() newFence]; f.label = @"vertex order"; });
    return f;
}
static _Atomic uint64_t passes_free, passes_full, lists_ahead, dispatch_n, barrier_n, barrier_big, side_n, gate_n, stream_miss;
void idm_speed_stats(uint64_t out[8]) { out[0] = passes_free; out[1] = passes_full; out[2] = lists_ahead; out[3] = dispatch_n; out[4] = barrier_n; out[5] = barrier_big; out[6] = side_n; out[7] = gate_n; }
// ---- the second queue family's own order (idm.h) ----
__thread uint8_t idm_stream;
static bool async_on(void) { static int v = -1; return idm_switch("IDM_ASYNC", &v) && !rn_m4; }
static id<MTLFence> side_fence(void) {
    static id<MTLFence> f; static dispatch_once_t once;
    dispatch_once(&once, ^{ f = [dev() newFence]; f.label = @"second family's order"; });
    return f;
}
// IDM_ASYNC_ALL=1 (debugging, the order test): every encoder of the second family apart, not only its ray tracing work
static bool async_all(void) { static int v = -1; if (v < 0) { const char *e = getenv("IDM_ASYNC_ALL"); v = e && *e == '1'; if (v) IDM_LOG("IDM_ASYNC_ALL=1: all of the second queue family's work in its own order (debugging)\n"); } return v; }
void *idm_side_fence(void) { return (__bridge void *)side_fence(); }
// Metal 4: one order (the second family's own order needed Metal 3's queues): no gates
void idm_order_join(void *mtl_cb) { (void)mtl_cb; }
void *idm_gate(bool to_side) { (void)to_side; return NULL; }
// Metal 4 stages: work of compute encoders (dispatches, copies, structure builds), a render pass's stages before its
// pixels', and all of a render pass's
#define M4_WORK (MTLStageDispatch | MTLStageBlit | MTLStageAccelerationStructure)
#define M4_VERTEX (MTLStageVertex | MTLStageObject | MTLStageMesh)
#define M4_DRAW (M4_VERTEX | MTLStageFragment)
static void fence_wait(void *enc, int kind, id<MTLFence> f) {
    if (kind == RN_ENC_RENDER) [(__bridge id<MTL4RenderCommandEncoder>)enc waitForFence:f beforeEncoderStages:M4_VERTEX];
    else [(__bridge id<MTL4ComputeCommandEncoder>)enc waitForFence:f beforeEncoderStages:M4_WORK];
}
static void fence_update(void *enc, int kind, id<MTLFence> f) {
    if (kind == RN_ENC_RENDER) [(__bridge id<MTL4RenderCommandEncoder>)enc updateFence:f afterEncoderStages:MTLStageFragment];
    else [(__bridge id<MTL4ComputeCommandEncoder>)enc updateFence:f afterEncoderStages:M4_WORK];
}
// Metal 4 has no hazard tracking, and a fence holds between encoders: every encoder also starts with a barrier on all
// the work committed to the queue before it (earlier encoders of its own command buffer and earlier command buffers),
// its memory made visible (after DOOM The Dark Ages Recomp's rn_mtl.m, MIT: "the fence alone doesn't hold across
// command buffers"). Vulkan's order between passes, dispatches and copies holds as on Metal 3's order fence.
// IDM_QUEUE_BARRIER=0 (debugging): fences only.
static _Atomic uint64_t n_queue_barrier;
static void queue_barrier(void *enc, int kind) {
    static int on = -1;
    if (!idm_switch("IDM_QUEUE_BARRIER", &on)) return;
    [(__bridge id<MTL4CommandEncoder>)enc barrierAfterQueueStages:M4_WORK | M4_DRAW beforeStages:kind == RN_ENC_RENDER ? M4_DRAW : M4_WORK
                                              visibilityOptions:MTL4VisibilityOptionDevice];
    n_queue_barrier++;
}
uint64_t idm_queue_barriers(void) { return n_queue_barrier; }
// A queue barrier on some stages only. A pass with no barrier for its vertex stage since the pass
// before (pass overlap, 1.82's Metal 3 fences): its vertex stage waits for earlier compute work and earlier passes'
// vertex stages, its fragment stage for everything. The compute encoder of count draws' lists ahead of their pass waits
// for earlier compute work and vertex stages (and fragment stages if the pass had a barrier for them).
static void queue_barrier_st(void *enc, MTLStages after, MTLStages before) {
    static int on = -1;
    if (!idm_switch("IDM_QUEUE_BARRIER", &on)) return;
    [(__bridge id<MTL4CommandEncoder>)enc barrierAfterQueueStages:after beforeStages:before visibilityOptions:MTL4VisibilityOptionDevice];
    n_queue_barrier++;
}
// Inside a compute encoder (Metal 4 runs its dispatches and copies side by side): what is encoded after waits for what
// came before, memory visible. Vulkan's barriers between dispatches and copies, and Kiln's own steps that read what
// the step before wrote.
static void enc_barrier(void *enc) {
    if (enc) [(__bridge id<MTL4ComputeCommandEncoder>)enc barrierAfterEncoderStages:M4_WORK beforeEncoderStages:M4_WORK visibilityOptions:MTL4VisibilityOptionDevice];
}
static bool for_vertex(VkPipelineStageFlags dst) {   // do a barrier's later stages hold any of a pass's stages before its pixels'?
    return (dst & ~(VkPipelineStageFlags)(VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT | VK_PIPELINE_STAGE_EARLY_FRAGMENT_TESTS_BIT | VK_PIPELINE_STAGE_LATE_FRAGMENT_TESTS_BIT |
        VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT | VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT | VK_PIPELINE_STAGE_TRANSFER_BIT | VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT |
        VK_PIPELINE_STAGE_HOST_BIT | VK_PIPELINE_STAGE_RAY_TRACING_SHADER_BIT_KHR | VK_PIPELINE_STAGE_ACCELERATION_STRUCTURE_BUILD_BIT_KHR)) != 0;
}
#define VERTEX_STAGES (MTLRenderStageVertex | MTLRenderStageObject | MTLRenderStageMesh)
// Every encoder waits for the one before it to finish: Vulkan's barriers between passes, dispatches and copies hold.
__thread const char *idm_cur_cmd;
// IDM_STRICT (debugging, off by default): ordering stricter than Vulkan asks, to tell a race from a wrong result.
// Bits: 1 = a memory barrier before every dispatch (dispatches never overlap or see stale memory), 2 = every submit
// waits until the GPU has finished it (the game cannot write memory the GPU is still reading), 4 = a memory barrier
// before every draw (draws in one pass never overlap). IDM_STRICT=3 is the first test; 7 adds the draws (slow).
// IDM_ZERO_MEM=1 (debugging, off by default): each new vkAllocateMemory is cleared to zero before the game gets it, as
// Windows hands out video memory. Metal does not clear a heap; memory the process freed may come back with old bytes,
// which a shader reading memory the game never wrote takes as NaN or huge values. Device memory: a buffer placed over
// the whole heap, filled on the GPU (the allocation waits for it); host-visible memory: cleared on the CPU.
static int zero_mem = -1;
bool idm_zero_mem_on(void) {
    if (zero_mem < 0) { const char *e = getenv("IDM_ZERO_MEM"); zero_mem = e && *e == '1'; if (zero_mem) IDM_LOG("IDM_ZERO_MEM=1: new memory cleared to zero\n"); }
    return zero_mem;
}
static _Atomic uint64_t n_zeroed, n_zero_fail;
void idm_zero_memory(void *mem) {
    RnMemory *m = mem;
    if (!m || !idm_zero_mem_on()) return;
    if (m->map) { memset(m->map, 0, m->size); n_zeroed++; return; }
    if (!m->heap) return;
    @autoreleasepool {
        id<MTLHeap> h = RN_OBJ(id<MTLHeap>, m->heap);
        NSUInteger len = (NSUInteger)(MIN(m->size, (uint64_t)h.size) & ~3ull);
        id<MTLBuffer> b = len ? [h newBufferWithLength:len options:MTLResourceStorageModePrivate offset:0] : nil;
        if (!b) { if (!n_zero_fail++) IDM_LOG("IDM_ZERO_MEM: a heap of %llu bytes could not be cleared\n", (unsigned long long)m->size); return; }
        rn_resident_commit();
        id<MTLCommandBuffer> cb = [RN_OBJ(id<MTLCommandQueue>, rn_gpu.queues[0].mtl) commandBuffer];   // (debugging: a Metal 3 queue, waited for)
        id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
        [e fillBuffer:b range:NSMakeRange(0, len) value:0];
        [e endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        uint64_t k = ++n_zeroed;
        if (k == 1 || k % 500 == 0) IDM_LOG("IDM_ZERO_MEM: %llu allocations cleared (this one %llu MB of device memory)\n", (unsigned long long)k, (unsigned long long)(m->size >> 20));
    }
}
int idm_strict(void) {
    static int v = -1;
    if (v < 0) {
        const char *e = getenv("IDM_STRICT"); v = e && *e ? atoi(e) & 7 : 0;
        if (v) IDM_LOG("IDM_STRICT=%d: stricter order (debugging):%s%s%s\n", v, v & 1 ? " a barrier before every dispatch;" : "",
                       v & 2 ? " each submit waits for the GPU;" : "", v & 4 ? " a barrier before every draw;" : "");
    }
    return v;
}
bool idm_skipped(const char *name) {
    static char list[1024]; static int n = -1;
    if (n < 0) {
        const char *e = getenv("IDM_SKIP");
        snprintf(list, sizeof list, ",%s,", e && *e ? e : "");
        n = e && *e ? 1 : 0;
        if (n) IDM_LOG("IDM_SKIP: draws and dispatches of %s are left out (debugging)\n", e);
    }
    if (!n || !name || !*name) return false;
    char key[80]; snprintf(key, sizeof key, ",%s,", name);
    return strstr(list, key) != NULL;
}
void rn_order_begin(void *enc, int kind) {
    id<MTLFence> f = order_fence(); if (!enc) return;
    if (idm_detail) {   // the GPU failure report gives encoders by label: name the Vulkan command that opened it
        const char *c = idm_cur_cmd ? idm_cur_cmd : "?";
        if (!strncmp(c, "idm_", 4)) c += 4;
        ((__bridge id<MTL4CommandEncoder>)enc).label = [NSString stringWithFormat:@"%s, opened in %s",
            kind == RN_ENC_RENDER ? "render" : kind == RN_ENC_COMPUTE ? "compute" : "copy", c];
    }
    // The second family's ray tracing work (builds, refits, copies, the step before them) keeps only that family's
    // order: beside the first family's work it costs 37 to 55 % less (measured). Its
    // dispatches and copies stay in line: large compute beside large compute takes up to twice as long.
    bool apart = idm_stream == 2 && (kind == RN_ENC_ACCEL || async_all());
    if (!apart) fence_wait(enc, kind, f);
    if (idm_stream) { fence_wait(enc, kind, side_fence()); if (apart) side_n++; }
    queue_barrier(enc, kind);
}
void rn_order_end(void *enc, int kind) {
    if (!enc) return;
    bool apart = idm_stream == 2 && (kind == RN_ENC_ACCEL || async_all());
    if (!apart) fence_update(enc, kind, order_fence());
    if (idm_stream) fence_update(enc, kind, side_fence());
}

// a render pass that ends without a draw is encoded only for what its load and store actions do
static bool pass_has_effect(MTLRenderPassDescriptor *rp) {
    for (int i = 0; i < 8; i++) {
        MTLRenderPassColorAttachmentDescriptor *a = rp.colorAttachments[i];
        if (a.texture && (a.loadAction == MTLLoadActionClear || a.resolveTexture)) return true;
    }
    return (rp.depthAttachment.texture && (rp.depthAttachment.loadAction == MTLLoadActionClear || rp.depthAttachment.resolveTexture)) ||
           (rp.stencilAttachment.texture && rp.stencilAttachment.loadAction == MTLLoadActionClear);
}
static bool idm_count_seen;   // a count draw has been made: render encoders give their store actions at their end
// The open render encoder's store actions: the pass's own (end), or every attachment stored (a split)
static void pass_store(IdmCmd *ic, id<MTL4RenderCommandEncoder> __unsafe_unretained e, bool split) {
    MTLRenderPassDescriptor *o = RN_OBJ(MTLRenderPassDescriptor *, ic->pass_rp);
    for (int i = 0; i < 8; i++)
        if (o.colorAttachments[i].texture) [e setColorStoreAction:split ? MTLStoreActionStore : o.colorAttachments[i].storeAction atIndex:i];
    if (o.depthAttachment.texture) [e setDepthStoreAction:split ? MTLStoreActionStore : o.depthAttachment.storeAction];
    if (o.stencilAttachment.texture) [e setStencilStoreAction:split ? MTLStoreActionStore : o.stencilAttachment.storeAction];
}
static void pass_wait(IdmCmd *ic, id<MTL4RenderCommandEncoder> __unsafe_unretained e) {   // a pass of the game begins (rn_order_begin's part)
    bool free_ = pass_overlap_on() && ic->vtx_free && !idm_strict();
    if (idm_detail) { const char *c = idm_cur_cmd ? idm_cur_cmd : "?"; if (!strncmp(c, "idm_", 4)) c += 4; e.label = [NSString stringWithFormat:@"render, opened in %s", c]; }
    [e waitForFence:vertex_fence() beforeEncoderStages:M4_VERTEX];
    [e waitForFence:order_fence() beforeEncoderStages:free_ ? MTLStageFragment : M4_VERTEX];
    if (free_) {
        queue_barrier_st((__bridge void *)e, M4_WORK | M4_VERTEX, M4_VERTEX);
        queue_barrier_st((__bridge void *)e, M4_WORK | M4_DRAW, MTLStageFragment);
    } else queue_barrier((__bridge void *)e, RN_ENC_RENDER);
    if (free_) passes_free++; else passes_full++;
    ic->list_full = !free_;
    ic->vtx_free = true;   // (until a barrier for the vertex stage)
}
// ---- count draws' lists ahead of their pass ----
// Vulkan allows no dispatch or copy inside a render pass, so what a count draw reads was written before its pass began:
// its step (count_split) can run before the pass. Metal's encoders follow each other in a command buffer, so a pass that
// will hold count draws starts a new one, and the steps go into one compute encoder at the end of the one before, which
// stays open while the pass records. Which passes: those that had to be split once (their first pipeline and
// attachments), learnt as the game runs; the first time, and any other, are split as before.
#define AHEAD_N 4096
static _Atomic uint64_t ahead_keys[AHEAD_N];
static uint64_t pass_key(IdmCmd *ic) {
    uint64_t h = 1469598103934665603ull; const char *s = ic->gfx ? ic->gfx->rn.name : "";
    for (; s && *s; s++) h = (h ^ (uint8_t)*s) * 1099511628211ull;
    const uint32_t w[4] = {ic->rn.rt_w, ic->rn.rt_h, ic->rn.rt_depth, ic->rn.rt_samples};
    for (int i = 0; i < 4; i++) h = (h ^ w[i]) * 1099511628211ull;
    for (int i = 0; i < 8; i++) h = (h ^ ic->rn.rt_color[i]) * 1099511628211ull;
    return h ? h : 1;
}
static bool ahead_known(uint64_t k) {
    for (uint32_t i = 0; i < 16; i++) { uint64_t v = ahead_keys[(k + i) % AHEAD_N]; if (v == k) return true; if (!v) return false; }
    return false;
}
static void ahead_learn(uint64_t k) {
    for (uint32_t i = 0; i < 16; i++) { uint64_t v = 0; if (atomic_compare_exchange_strong(&ahead_keys[(k + i) % AHEAD_N], &v, k) || v == k) return; }
}
static void *cb_make(void) { return idm_detail && !rn_m4 ? idm_cb_watched() : rn_cb_new(); }
static void count_ahead(IdmCmd *ic) {   // before a pass's encoder is made
    ic->has_list = false;
    if (!idm_count_seen || ic->resumed || !ahead_on()) return;
    ic->pass_key = pass_key(ic);
    if (!ahead_known(ic->pass_key)) return;
    void *next = cb_make();
    if (!next) return;
    if (ic->nchain == ic->cap_chain) {
        uint32_t cap = ic->cap_chain ? ic->cap_chain * 2 : 16;
        void **c = realloc(ic->chain, cap * sizeof *c);
        if (!c) { rn_cb_drop(next); return; }
        ic->chain = c; ic->cap_chain = cap;
    }
    ic->chain[ic->nchain++] = ic->rn.mtl; ic->rn.mtl = next;
    ic->has_list = true;
}
static id<MTL4ComputeCommandEncoder> list_encoder(IdmCmd *ic) {   // the open pass's, made at its first count draw (unretained)
    if (ic->list_enc) return RN_OBJ(id<MTL4ComputeCommandEncoder>, ic->list_enc);
    RnCmd *cmd = &ic->rn;
    void *mtl = cmd->mtl; int prof = cmd->prof;
    cmd->mtl = ic->chain[ic->nchain - 1];
    ic->list_enc = idm_prof_encoder(cmd, RN_ENC_COMPUTE, "(Kiln: count draws' lists ahead of a pass)", true);
    cmd->mtl = mtl; cmd->prof = prof;
    id<MTL4ComputeCommandEncoder> e = RN_OBJ(id<MTL4ComputeCommandEncoder>, ic->list_enc);
    if (idm_detail) e.label = @"compute, count draws' lists";
    [e waitForFence:vertex_fence() beforeEncoderStages:M4_WORK];
    if (ic->list_full) [e waitForFence:order_fence() beforeEncoderStages:M4_WORK];
    queue_barrier_st((__bridge void *)e, ic->list_full ? M4_WORK | M4_DRAW : M4_WORK | M4_VERTEX, M4_WORK);   // (fences don't hold across command buffers)
    idm_prof_start(NULL, (__bridge void *)e);
    return e;
}
static void list_end(IdmCmd *ic) {
    ic->has_list = false;
    if (!ic->list_enc) return;
    id<MTL4ComputeCommandEncoder> e = RN_OBJ(id<MTL4ComputeCommandEncoder>, ic->list_enc);
    [e updateFence:vertex_fence() afterEncoderStages:M4_WORK];   // (the pass after it waits for this with its vertex stage)
    idm_prof_stop((__bridge void *)e);
    [e endEncoding];
    RN_RELEASE(ic->list_enc); ic->list_enc = NULL;
}
void *rn_render_enc(RnCmd *cmd) {
    if (cmd->enc || !cmd->pend_rp || cmd->enc_kind != RN_ENC_RENDER) return cmd->enc_kind == RN_ENC_RENDER ? cmd->enc : NULL;
    MTLRenderPassDescriptor *rp = (__bridge_transfer MTLRenderPassDescriptor *)cmd->pend_rp; cmd->pend_rp = NULL;
    IdmCmd *ic = (IdmCmd *)cmd;
    if (ic->pass_rp) RN_RELEASE(ic->pass_rp);
    ic->pass_rp = NULL; ic->store_deferred = false;
    if (idm_count_seen) {   // a count draw may split this pass (count_split): its store actions are given when it ends
        ic->pass_rp = RN_RETAIN([rp copy]);
        for (int i = 0; i < 8; i++) if (rp.colorAttachments[i].texture) rp.colorAttachments[i].storeAction = MTLStoreActionUnknown;
        if (rp.depthAttachment.texture) rp.depthAttachment.storeAction = MTLStoreActionUnknown;
        if (rp.stencilAttachment.texture) rp.stencilAttachment.storeAction = MTLStoreActionUnknown;
        ic->store_deferred = true;
    }
    count_ahead(ic);          // a pass known for count draws: in a command buffer of its own, their lists in the one before
    idm_prof_render(cmd, rp, NULL);   // (RT_RN_GPUPROF: this pass's GPU time; after the copy above, which a split's next piece starts from)
    void *e = rn_cb_encoder(cmd->mtl, RN_ENC_RENDER, rp, cmd->at);
    if (!e) { IDM_ONCE(8, "render pass: no encoder\n"); cmd->enc_kind = RN_ENC_NONE; return NULL; }
    cmd->enc = e;
    cmd->rs.valid = false;
    { void *pb = idm_probe_buffer();   // (debugging, with IDM_MSL_LOAD: a buffer a hand-edited fragment shader reports through)
      if (pb) rn_bind_buffer(e, cmd->at, RN_FRAG, RN_OBJ(id<MTLBuffer>, pb), 0, IDM_PROBE_INDEX); }
    pass_wait(ic, RN_OBJ(id<MTL4RenderCommandEncoder>, cmd->enc));
    idm_prof_start(cmd, cmd->enc);
    return cmd->enc;
}
static void dbg_reset(RnCmd *cmd) {   // the frame dump's notes on the open encoder (dump.m)
    memset(cmd->dbg_tex, 0, sizeof cmd->dbg_tex); cmd->dbg_depth = NULL; cmd->dbg_draws = 0; cmd->dbg_clear = 0;
    ((IdmCmd *)cmd)->dbg_npipe = ((IdmCmd *)cmd)->dbg_more = 0;
}
void rn_rt_flush(RnCmd *cmd);         // rn_rt.m: a batch of structure builds encoded
void rn_rt_batch_drop(RnCmd *cmd);
static void clamp_reset(IdmCmd *ic, bool keep);   // the indirect dispatch counts checked so far no longer hold
void rn_enc_end(RnCmd *cmd) {
    if (cmd->rt_batch) rn_rt_flush(cmd);   // (its compute encoder is the open one, enc_kind RN_ENC_ACCEL)
    if (cmd->pend_rp) {
        if (pass_has_effect(RN_OBJ(MTLRenderPassDescriptor *, cmd->pend_rp))) rn_render_enc(cmd);
        else RN_RELEASE(cmd->pend_rp);
    }
    if (!cmd->enc) { cmd->enc_kind = RN_ENC_NONE; dbg_reset(cmd); return; }
    int kind = cmd->enc_kind;
    IdmCmd *ic = (IdmCmd *)cmd;
    if (kind == RN_ENC_RENDER && ic->store_deferred) pass_store(ic, RN_OBJ(id<MTL4RenderCommandEncoder>, cmd->enc), false);
    if (ic->pass_rp) RN_RELEASE(ic->pass_rp);
    ic->pass_rp = NULL; ic->store_deferred = false;
    list_end(ic); ic->comp_big = false;
    if (idm_stream != ic->stream) {   // (a Vulkan command that records without IDM_STREAM: its encoders would be in the wrong order)
        if (!stream_miss++) IDM_LOG("order: an encoder of a command buffer of stream %u ends in stream %u, opened in %s (a fault of Kiln's)\n", ic->stream, idm_stream, idm_cur_cmd ? idm_cur_cmd : "?");
        idm_stream = ic->stream;
    }
    if (kind == RN_ENC_RENDER) [RN_OBJ(id<MTL4RenderCommandEncoder>, cmd->enc) updateFence:vertex_fence() afterEncoderStages:M4_VERTEX];
    rn_order_end(cmd->enc, kind);
    idm_prof_stop(cmd->enc);
    [RN_OBJ(id<MTL4CommandEncoder>, cmd->enc) endEncoding];
    RN_RELEASE(cmd->enc);
    cmd->enc_kind = RN_ENC_NONE;
    cmd->prof = -1;
    ((IdmCmd *)cmd)->last_comp_pipe = NULL;
    ((IdmCmd *)cmd)->arg_told_r = ((IdmCmd *)cmd)->arg_told_m = ((IdmCmd *)cmd)->arg_told_c = 0;
    clamp_reset((IdmCmd *)cmd, true);
    if (idm_dump_capturing()) idm_dump_enc_end((IdmCmd *)cmd, kind);
    dbg_reset(cmd);
}

// ---------------- argument buffer ring (rn_draw.m) ----------------
#define RING_SIZE (64u << 20)
static id<MTLBuffer> ring;
static uint64_t ring_head;
typedef struct RingMark { void *event; uint64_t value, head; } RingMark;
#define NMARK 64
static RingMark marks[NMARK];
static uint32_t mark_first, mark_n;
static pthread_mutex_t mark_mu = PTHREAD_MUTEX_INITIALIZER;
static uint64_t ring_limit = RING_SIZE;
static uint32_t ring_frame;
static void spill_mark(void *event, uint64_t value);
// every submit marks the ring head with a value its completion signals: space before a mark is free once it has run
void rn_ring_mark(void *event, uint64_t value) {
    pthread_mutex_lock(&mark_mu);
    if (mark_n == NMARK) { mark_first = (mark_first + 1) % NMARK; mark_n--; }
    marks[(mark_first + mark_n++) % NMARK] = (RingMark){event, value, __atomic_load_n(&ring_head, __ATOMIC_RELAXED)};
    __atomic_add_fetch(&ring_frame, 1, __ATOMIC_RELAXED);
    spill_mark(event, value);
    pthread_mutex_unlock(&mark_mu);
}
static void ring_wait(uint64_t need) {
    pthread_mutex_lock(&mark_mu);
    while (need > __atomic_load_n(&ring_limit, __ATOMIC_RELAXED)) {
        if (!mark_n) break;   // nothing submitted to wait for: one frame alone fills the ring (the caller overflows)
        RingMark *m = &marks[mark_first];
        id<MTLSharedEvent> ev = RN_OBJ(id<MTLSharedEvent>, m->event);
        if (ev.signaledValue < m->value && ![ev waitUntilSignaledValue:m->value timeoutMS:1000]) { IDM_LOG("argument ring: GPU wait timed out\n"); break; }
        __atomic_store_n(&ring_limit, m->head + RING_SIZE, __ATOMIC_RELAXED);
        mark_first = (mark_first + 1) % NMARK; mark_n--;
    }
    pthread_mutex_unlock(&mark_mu);
}
// Overflow (DOOM Eternal Recomp 7398428, MIT): a frame whose argument buffers don't fit in the ring (the Icon of Sin's
// arena draws some 36,000 times a frame) used to lap itself: with no older frame to wait for, the ring handed out memory
// the same frame's earlier draws still pointed at, and the GPU read addresses out of overwritten argument buffers. Such
// a frame now takes the rest from overflow buffers of 64 MB, made when first needed, free again once the frame that used
// them has run on the GPU, released after 600 frames unused.
#define SPILL_SIZE (64u << 20)
#define NSPILL 16
typedef struct Spill { id<MTLBuffer> buf; void *event; uint64_t value, used; int state; uint32_t idle; } Spill;   // state: 0 free, 1 this frame's, 2 in flight
static Spill spills[NSPILL];
static int spill_cur = -1;
static bool spilling;   // (__atomic builtins) this frame has outgrown the ring
static pthread_mutex_t spill_mu = PTHREAD_MUTEX_INITIALIZER;
static bool spill_alloc(uint32_t size, uint8_t **cpu, id<MTLBuffer> __unsafe_unretained *buf, uint64_t *at) {
    pthread_mutex_lock(&spill_mu);
    Spill *s = spill_cur >= 0 ? &spills[spill_cur] : NULL;
    if (!s || s->used + size > SPILL_SIZE) {
        s = NULL;
        for (int i = 0; i < NSPILL && !s; i++) {
            Spill *c = &spills[i];
            if (c->buf && c->state == 2 && RN_OBJ(id<MTLSharedEvent>, c->event).signaledValue >= c->value) c->state = 0;
            if (c->buf && c->state == 0) s = c;
        }
        for (int i = 0; i < NSPILL && !s; i++) if (!spills[i].buf) {
            s = &spills[i];
            s->buf = [dev() newBufferWithLength:SPILL_SIZE options:MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined |
                                                                  MTLResourceHazardTrackingModeUntracked];
            if (!s->buf) { s = NULL; break; }
            s->buf.label = @"argument buffers (overflow)";
            rn_resident((__bridge void *)s->buf, true);
            IDM_LOG("argument ring: a frame needs more than %u MB: overflow buffer %d (%u MB)\n", RING_SIZE >> 20, i + 1, SPILL_SIZE >> 20);
        }
        if (!s) { pthread_mutex_unlock(&spill_mu); return false; }
        s->used = 0; s->state = 1; s->idle = 0; spill_cur = (int)(s - spills);
    }
    *at = s->used; s->used += size; *buf = s->buf; *cpu = (uint8_t *)s->buf.contents + *at;
    pthread_mutex_unlock(&spill_mu);
    return true;
}
uint32_t idm_spill_count(void) { uint32_t n = 0; pthread_mutex_lock(&spill_mu); for (int i = 0; i < NSPILL; i++) n += spills[i].buf != nil; pthread_mutex_unlock(&spill_mu); return n; }   // (the memory line)
// a frame was submitted (under mark_mu): its overflow buffers are in flight until its mark signals
static void spill_mark(void *event, uint64_t value) {
    pthread_mutex_lock(&spill_mu);
    for (int i = 0; i < NSPILL; i++) {
        Spill *s = &spills[i];
        if (!s->buf) continue;
        if (s->state == 1) { s->state = 2; s->event = event; s->value = value; s->idle = 0; }
        else if (s->state == 2 && RN_OBJ(id<MTLSharedEvent>, s->event).signaledValue >= s->value) s->state = 0;
        if (s->state == 0 && ++s->idle > 600) { rn_resident((__bridge void *)s->buf, false); s->buf = nil; }
    }
    spill_cur = -1;
    __atomic_store_n(&spilling, false, __ATOMIC_RELAXED);
    pthread_mutex_unlock(&spill_mu);
}
// size bytes of argument buffer memory: the buffer it is in (the ring, or an overflow buffer) and the offset there
static uint64_t ring_alloc_shared(uint32_t size, uint8_t **cpu, id<MTLBuffer> __unsafe_unretained *buf) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        ring = [dev() newBufferWithLength:RING_SIZE options:MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined |
                                                           MTLResourceHazardTrackingModeUntracked];
        ring.label = @"argument buffers";
        rn_resident((__bridge void *)ring, true);
    });
    size = (size + 255) & ~255u;
    uint64_t at;
    if (__atomic_load_n(&spilling, __ATOMIC_RELAXED) && spill_alloc(size, cpu, buf, &at)) return at;
    for (;;) {
        uint64_t h = __atomic_load_n(&ring_head, __ATOMIC_RELAXED), o = h % RING_SIZE;
        uint64_t n = o + size > RING_SIZE ? h + (RING_SIZE - o) + size : h + size;
        if (n > __atomic_load_n(&ring_limit, __ATOMIC_RELAXED)) {
            ring_wait(n);
            if (n > __atomic_load_n(&ring_limit, __ATOMIC_RELAXED)) {   // nothing left to wait for: this frame alone fills the ring
                __atomic_store_n(&spilling, true, __ATOMIC_RELAXED);
                if (spill_alloc(size, cpu, buf, &at)) return at;
                IDM_ONCE(4, "argument ring: no overflow buffer left: a frame overwrites its own argument buffers\n");
                __atomic_store_n(&ring_limit, n, __ATOMIC_RELAXED);
            }
        }
        if (__atomic_compare_exchange_n(&ring_head, &h, n, false, __ATOMIC_RELAXED, __ATOMIC_RELAXED)) { at = (n - size) % RING_SIZE; break; }
    }
    *cpu = (uint8_t *)ring.contents + at;
    *buf = ring;
    return at;
}
#define RING_CHUNK (256u << 10)
static uint64_t ring_alloc(uint32_t size, uint8_t **cpu, id<MTLBuffer> __unsafe_unretained *buf) {
    static __thread uint64_t at, end; static __thread uint8_t *base; static __thread uint32_t frame;
    static __thread id<MTLBuffer> __unsafe_unretained chunk_buf;
    size = (size + 255) & ~255u;
    if (size > RING_CHUNK / 4) return ring_alloc_shared(size, cpu, buf);
    uint32_t f = __atomic_load_n(&ring_frame, __ATOMIC_RELAXED);
    if (!base || at + size > end || frame != f) { at = ring_alloc_shared(RING_CHUNK, &base, &chunk_buf); end = at + RING_CHUNK; base -= at; frame = f; }
    *cpu = base + at; *buf = chunk_buf;
    uint64_t r = at; at += size;
    return r;
}
static uint64_t ring_address(id<MTLBuffer> __unsafe_unretained buf, uint64_t at) { return buf.gpuAddress + at; }
void rn_cb_done(void *cb, void (^h)(double gpu_start, double gpu_end, NSError *err));   // rn_mtl.m: when it has run

// ---------------- a command buffer's own argument memory ----------------
// The ring's marks free memory in submit order: right for the renderer's own frames, which record and submit as one. A
// Vulkan game records command buffers on its threads while other submits and the present go out; such a command
// buffer's argument buffers lay before a mark that was not its own, and the ring handed them out again before the
// command buffer had run (DOOM Eternal with +com_skipIntroVideo 1: 32 command buffers a frame recorded across four
// marks, each mark a new 256 KB chunk per recording thread, 25 to 41 MB of ring a frame; draws read other draws'
// tables and the GPU hung).
// So what a command buffer's own commands take (a draw's or dispatch's small sets, a mesh draw's arguments,
// vkCmdUpdateBuffer's bytes, vkCmdFillBuffer's pattern) belongs to that command buffer: pieces of 64 KB out of 64 MB
// buffers, taken as it records, given back when its Metal command buffer has completed on the GPU, or at once when the
// recording is dropped. No mark and no other command buffer can free them. A buffer is added when none is free; from
// four on, a recording first waits up to a second for the GPU to give pieces back. IDM_CMD_ARGS=0: the ring, as before.
// (Ray tracing's tables come from the renderer's own code without a command buffer: still the ring.)
#define ARG_PIECE (64u << 10)
#define ARG_SLAB (64u << 20)
#define ARG_SLABS 16
#define ARG_SOFT 4
typedef struct IdmArgPiece { struct IdmArgPiece *next; uint32_t slab, at; } IdmArgPiece;
static id<MTLBuffer> arg_slab[ARG_SLABS];
static uint8_t *arg_base[ARG_SLABS];
static uint32_t arg_nslab;                       // (__atomic builtins: read without the lock by arg_declare)
static IdmArgPiece *arg_free;
static uint64_t arg_flying;                      // pieces of submitted command buffers the GPU has not given back
static uint64_t arg_st[3];                       // pieces taken, waits for the GPU, ns waited
static pthread_mutex_t arg_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t arg_cv = PTHREAD_COND_INITIALIZER;
static bool arg_on(void) {
    static int on = -1;
    if (on < 0) {
        const char *e = getenv("IDM_CMD_ARGS"); on = !(e && !strcmp(e, "0"));
        if (!on) IDM_LOG("IDM_CMD_ARGS=0: command buffers take their argument buffers from the ring, as before (debugging)\n");
    }
    return on;
}
static bool arg_grow(void) {   // (under arg_mu)
    uint32_t n = arg_nslab;
    if (n == ARG_SLABS) return false;
    id<MTLBuffer> b = [dev() newBufferWithLength:ARG_SLAB options:MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined |
                                                                  MTLResourceHazardTrackingModeUntracked];
    IdmArgPiece *ps = b ? calloc(ARG_SLAB / ARG_PIECE, sizeof *ps) : NULL;
    if (!ps) return false;
    b.label = @"argument buffers (command buffers)";
    rn_resident((__bridge void *)b, true);
    arg_slab[n] = b; arg_base[n] = (uint8_t *)b.contents;
    for (uint32_t i = ARG_SLAB / ARG_PIECE; i-- > 0;) { ps[i].slab = n; ps[i].at = i * ARG_PIECE; ps[i].next = arg_free; arg_free = &ps[i]; }
    __atomic_store_n(&arg_nslab, n + 1, __ATOMIC_RELEASE);
    if (n) IDM_LOG("argument buffers: %u MB in use by command buffers not yet run: buffer %u (%u MB)\n", n * (ARG_SLAB >> 20), n + 1, ARG_SLAB >> 20);
    return true;
}
static IdmArgPiece *arg_take(void) {
    pthread_mutex_lock(&arg_mu);
    bool waited = false;
    while (!arg_free) {
        if (arg_nslab < ARG_SOFT || !arg_flying || waited) { if (!arg_grow()) break; continue; }
        struct timespec ts; clock_gettime(CLOCK_REALTIME, &ts); ts.tv_sec += 1;
        uint64_t t = rn_now();
        pthread_cond_timedwait(&arg_cv, &arg_mu, &ts);
        arg_st[1]++; arg_st[2] += rn_now() - t;
        waited = true;
    }
    IdmArgPiece *p = arg_free;
    if (p) { arg_free = p->next; arg_st[0]++; }
    else IDM_ONCE(4, "argument buffers: %u MB in use and no more to be had: the ring instead\n", ARG_SLABS * (ARG_SLAB >> 20));
    pthread_mutex_unlock(&arg_mu);
    return p;
}
static void arg_give(IdmArgPiece *list, bool flew) {
    pthread_mutex_lock(&arg_mu);
    while (list) { IdmArgPiece *n = list->next; list->next = arg_free; arg_free = list; list = n; if (flew) arg_flying--; }
    pthread_cond_broadcast(&arg_cv);
    pthread_mutex_unlock(&arg_mu);
}
// size bytes for one of ic's commands. own: its own memory (every encoder declares those buffers once: arg_declare);
// else the ring or an overflow buffer, as ring_alloc gives it
static uint64_t cmd_arg_alloc(IdmCmd *ic, uint32_t size, uint8_t **cpu, id<MTLBuffer> __unsafe_unretained *buf, bool *own) {
    uint32_t sz = (size + 255) & ~255u;
    if (sz <= ARG_PIECE && arg_on()) {
        IdmArgPiece *p = ic->arg_pieces;
        if (!p || ic->arg_at + sz > ARG_PIECE) {
            p = arg_take();
            if (p) { p->next = ic->arg_pieces; ic->arg_pieces = p; ic->arg_at = 0; }
        }
        if (p) {
            uint64_t at = p->at + ic->arg_at;
            ic->arg_at += sz;
            *buf = arg_slab[p->slab]; *cpu = arg_base[p->slab] + at; *own = true;
            return at;
        }
    }
    *own = false;
    return size > RING_CHUNK / 4 ? ring_alloc_shared(size, cpu, buf) : ring_alloc(size, cpu, buf);
}
// the open encoder is told of the command buffers' argument buffers it has not been told of (as of the ring, once)
// (Metal 4: every buffer is in the residency set, nothing to declare)
static void arg_declare(id<MTL4CommandEncoder> __unsafe_unretained e, bool compute, MTLRenderStages stages, uint32_t *told) {
    (void)e; (void)compute; (void)stages; *told = __atomic_load_n(&arg_nslab, __ATOMIC_ACQUIRE);
}
// Metal 4 binds by GPU address through the command buffer's argument tables. Bytes (push constants, a draw's info,
// a dispatch's parameters) are copied into the command buffer's own argument memory (cmd_arg_alloc), never the ring.
static uint64_t cmd_bytes(IdmCmd *ic, const void *bytes, uint32_t len) {
    uint8_t *cpu; id<MTLBuffer> __unsafe_unretained buf; bool own;
    uint64_t at = cmd_arg_alloc(ic, len, &cpu, &buf, &own);
    memcpy(cpu, bytes, len);
    return buf.gpuAddress + at;
}
static void bind_bytes(IdmCmd *ic, int stage, const void *bytes, uint32_t len, uint32_t index) {
    rn_bind_address(NULL, ic->rn.at, stage, cmd_bytes(ic, bytes, len), index);
}
// vkQueueSubmit: its pieces go back when its Metal command buffer has completed
void idm_args_submit(IdmCmd *ic) {
    IdmArgPiece *list = ic->arg_pieces;
    if (!list || !ic->closed) return;
    ic->arg_pieces = NULL; ic->arg_at = 0;
    uint64_t n = 0;
    for (IdmArgPiece *p = list; p; p = p->next) n++;
    pthread_mutex_lock(&arg_mu); arg_flying += n; pthread_mutex_unlock(&arg_mu);
    rn_cb_done(ic->closed, ^(double t0, double t1, NSError *err) { (void)t0; (void)t1; (void)err; arg_give(list, true); });
}
static void cmd_args_drop(IdmCmd *ic) {   // a recording dropped: nothing will run from them
    if (ic->arg_pieces) arg_give(ic->arg_pieces, false);
    ic->arg_pieces = NULL; ic->arg_at = 0;
}
// pieces taken, waits for the GPU, ns waited, MB of buffers, pieces with the GPU
void idm_args_stats(uint64_t out[5]) {
    pthread_mutex_lock(&arg_mu);
    memcpy(out, arg_st, sizeof arg_st); out[3] = (uint64_t)arg_nslab * (ARG_SLAB >> 20); out[4] = arg_flying;
    pthread_mutex_unlock(&arg_mu);
}


// ---------------- descriptor sets as argument buffers (rn_draw.m) ----------------
typedef struct Uses { id<MTLResource> __unsafe_unretained r[256]; uint32_t n; id<MTLResource> __unsafe_unretained w[64]; uint32_t nw; } Uses;
static void use(Uses *u, id<MTLResource> __unsafe_unretained r, bool write) {
    if (!r) return;
    if (write) { if (u->nw < 64) u->w[u->nw++] = r; return; }
    for (uint32_t i = u->n; i-- > 0 && i + 8 >= u->n;) if (u->r[i] == r) return;
    if (u->n < 256) u->r[u->n++] = r;
}
static bool is_dynamic(VkDescriptorType t) { return t == VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER_DYNAMIC || t == VK_DESCRIPTOR_TYPE_STORAGE_BUFFER_DYNAMIC; }
// a dynamic buffer's offset: Vulkan orders them by binding number, then array element
static uint32_t dyn_index(const RnSetLayout *l, uint32_t binding, uint32_t element) {
    uint32_t n = 0;
    for (uint32_t i = 0; i < l->nbind && l->bind[i].binding < binding; i++) if (is_dynamic(l->bind[i].descriptorType)) n += l->bind[i].descriptorCount;
    return n + element;
}
uint64_t rn_accel_rid(void *accel, void **mtl);   // rn_rt.m
void rn_wr_note(uint32_t kind, uint64_t addr, uint64_t len, uint64_t who);   // rn_rt.m: the write watch
void rn_wr_past(uint32_t kind, uint64_t off, uint64_t len, uint64_t size, uint64_t who);
extern int rn_wr_on;
void rn_wr_image(uint32_t kind, void *image);
// an image or texel buffer a shader may write: noted for the write watch
static void wr_storage(const RnSlot *s) {
    if (!rn_wr_on) return;
    RnImageView *v = s->obj;
    if (!v) return;
    if (v->image) { rn_wr_image(10, v->image); return; }
    void *tx = __atomic_load_n(&v->tex, __ATOMIC_ACQUIRE);
    if (!tx) return;
    id<MTLTexture> __unsafe_unretained t = (__bridge id<MTLTexture>)tx;
    id<MTLBuffer> b = t.buffer;   // a storage texel buffer: its bytes in the game's buffer
    if (b) rn_wr_note(13, b.gpuAddress + t.bufferOffset, t.bufferBytesPerRow, t.pixelFormat);
}
// a buffer a shader may write: past its end? noted for the write watch (RT_RN_RT_WATCH=1)
static void wr_shader(const RnShaderInfo *si, const RnSlot *s, uint64_t addr, uint64_t dyn) {
    RnBuffer *b = s->obj;
    if (!b || !addr || s->type == VK_DESCRIPTOR_TYPE_ACCELERATION_STRUCTURE_KHR) return;
    uint64_t off = s->offset + dyn, len = s->range != VK_WHOLE_SIZE ? s->range : b->size > off ? b->size - off : 0;
    uint32_t kind = si->rt_index ? 6 : 5;
    if (off + len > b->size) rn_wr_past(kind, off, len, b->size, si->hash);
    if (rn_wr_on) rn_wr_note(kind, addr, len, si->hash);
}
static uint64_t buffer_address(const RnSlot *s, Uses *u, bool write, uint64_t dyn) {
    if (s->type == VK_DESCRIPTOR_TYPE_ACCELERATION_STRUCTURE_KHR) {   // an argument buffer holds its resource ID (rn_draw.m's)
        void *m = NULL; uint64_t rid = rn_accel_rid(s->obj, &m);
        if (u && m) use(u, (__bridge id<MTLResource>)m, false);
        return rid;
    }
    RnBuffer *b = s->obj;
    if (!b || !b->mtl) return 0;
    id<MTLBuffer> __unsafe_unretained m = (__bridge id<MTLBuffer>)b->mtl;
    if (b->gpu_of != b->mtl) { b->gpu = m.gpuAddress; b->gpu_of = b->mtl; }
    if (u) use(u, m, write);
    return b->gpu + b->offset + s->offset + dyn;
}
static uint64_t texture_id(const RnSlot *s, Uses *u, bool write) {
    RnImageView *v = s->obj;
    void *tx = v ? __atomic_load_n(&v->tex, __ATOMIC_ACQUIRE) : NULL;   // NULL: destroyed (icd.m, view_retire)
    if (!tx) return 0;
    id<MTLTexture> __unsafe_unretained t = (__bridge id<MTLTexture>)tx;
    if (v->rid_of != tx) { v->rid = t.gpuResourceID._impl; v->rid_of = tx; }
    if (u) use(u, t, write);
    return v->rid;   // (0 if it was destroyed meanwhile: as empty)
}
static uint64_t sampler_id(const RnSlot *s) {
    RnSampler *sm = s->sampler;
    void *m = sm ? __atomic_load_n(&sm->mtl, __ATOMIC_ACQUIRE) : NULL;   // NULL: destroyed (icd.m)
    if (!m) return 0;
    if (sm->rid_of != m) { sm->rid = ((__bridge id<MTLSamplerState>)m).gpuResourceID._impl; sm->rid_of = m; }
    return sm->rid;
}
// ---------------- min/max samplers done in the shader (convert.cpp's minmax_pass) ----------------
// The samplers a game made with a min or max reduction mode, and each one's mode as the shaders read it (1 min, 2 max,
// +4: it filters between two levels). Kept only while the shaders follow the mode themselves (icd.m, minmax_setup).
// encode_set writes a sampler's mode into the sampler's slot of its set's table of 32-bit values (field 'z').
#define NMM 64
static void *_Atomic mm_smp[NMM];
static _Atomic uint32_t mm_mode[NMM], mm_live, mm_top;
void idm_minmax_note(void *sampler, uint32_t mode) {   // mode 0: forget it
    uint32_t top = atomic_load(&mm_top);
    for (uint32_t i = 0; i < top; i++)
        if (atomic_load(&mm_smp[i]) == sampler) {
            if (mode) atomic_store(&mm_mode[i], mode);
            else { atomic_store(&mm_mode[i], 0); atomic_store(&mm_smp[i], NULL); atomic_fetch_sub(&mm_live, 1); }
            return;
        }
    if (!mode) return;
    for (uint32_t i = 0; i < NMM; i++) {
        void *none = NULL;
        if (!atomic_compare_exchange_strong(&mm_smp[i], &none, sampler)) continue;
        atomic_store(&mm_mode[i], mode);
        atomic_fetch_add(&mm_live, 1);
        for (uint32_t t = atomic_load(&mm_top); t < i + 1 && !atomic_compare_exchange_weak(&mm_top, &t, i + 1); ) ;
        return;
    }
    IDM_ONCE(1, "min/max samplers: more than %d alive, the rest are read as averages\n", NMM);
}
uint32_t idm_minmax_live(void) { return atomic_load(&mm_live); }
static inline uint32_t sampler_mode(const RnSlot *s) {
    if (!atomic_load_explicit(&mm_live, memory_order_relaxed) || !s->sampler) return 0;
    uint32_t top = atomic_load_explicit(&mm_top, memory_order_relaxed);
    for (uint32_t i = 0; i < top; i++) if (atomic_load_explicit(&mm_smp[i], memory_order_relaxed) == (void *)s->sampler) return atomic_load(&mm_mode[i]);
    return 0;
}
void idm_minmax_report(void) {
    extern void idm_convert_minmax_stats(uint64_t out[2]);
    static uint64_t said[3];
    uint64_t now[3]; idm_convert_minmax_stats(now); now[2] = idm_minmax_live();
    if (!now[0] && !now[2]) return;
    if (!memcmp(now, said, sizeof now)) return;
    memcpy(said, now, sizeof now);
    IDM_LOG("min/max in the shaders: %llu samples in %llu shaders read their sampler's mode; %llu min/max samplers alive\n",
            (unsigned long long)now[0], (unsigned long long)now[1], (unsigned long long)now[2]);
}
// ---------------- stores past a storage buffer's bound range (convert.cpp's guard_writes) ----------------
// A guarded shader reads each buffer's bound range from a table after its argument buffer's members (field 'z': one
// uint per 8-byte slot) and counts the stores it drops in a counter of its own (field 'd'): one buffer of counters,
// a counter per shader hash (slot 0: shaders past the limit). Logged when they change (idm_drop_report).
#define NDROP 65536
static id<MTLBuffer> drop_buf;
static uint64_t drop_hash[NDROP];
static uint8_t drop_used[NDROP];
static uint32_t drop_seen[NDROP], drop_n;
static pthread_mutex_t drop_mu = PTHREAD_MUTEX_INITIALIZER;
static uint64_t drop_addr(uint64_t hash) {
    static __thread uint64_t last_hash, last_addr;
    if (last_addr && last_hash == hash) return last_addr;
    pthread_mutex_lock(&drop_mu);
    if (!drop_buf) {
        drop_buf = [dev() newBufferWithLength:NDROP * 8 options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked];
        drop_buf.label = @"dropped writes";
        memset(drop_buf.contents, 0, NDROP * 8);
        rn_resident((__bridge void *)drop_buf, true);
    }
    uint32_t i = 1 + (uint32_t)((hash * 0x9e3779b97f4a7c15ull) >> 40) % (NDROP - 1);
    while (drop_used[i] && drop_hash[i] != hash) i = i + 1 < NDROP ? i + 1 : 1;
    if (!drop_used[i]) {
        if (drop_n >= NDROP / 2) i = 0;
        else { drop_used[i] = 1; drop_hash[i] = hash; drop_n++; }
    }
    uint64_t a = drop_buf.gpuAddress + 8ull * i;   // {count, a bit per store that dropped one} (convert.cpp)
    pthread_mutex_unlock(&drop_mu);
    last_hash = hash; last_addr = a;
    return a;
}
// the counts since the last report (at most every 2 s from the queue; final: at device destroy, with the totals)
void idm_drop_report(int final) {
    static uint64_t last; static int lines;
    uint64_t now = rn_now();
    if (!final && now - last < 2000000000ull) return;
    last = now;
    uint64_t total = 0; uint32_t shaders = 0, changed = 0; char list[320] = ""; int at = 0;
    pthread_mutex_lock(&drop_mu);
    const uint32_t *c = drop_buf ? drop_buf.contents : NULL;
    for (uint32_t i = 0; c && i < NDROP; i++) {
        uint32_t n = c[2 * i], stores = c[2 * i + 1];
        if (!n) continue;
        total += n; shaders++;
        if (n == drop_seen[i]) continue;
        if (changed++ < 4 && at < (int)sizeof list - 60)
            at += snprintf(list + at, sizeof list - at, " %016llx +%u (stores 0x%x)", i ? (unsigned long long)drop_hash[i] : 0ull, n - drop_seen[i], stores);
        drop_seen[i] = n;
    }
    pthread_mutex_unlock(&drop_mu);
    if (changed && lines < 300) {
        lines++;
        IDM_LOG("stores past a buffer's bound range dropped: %llu in all, by %u shader(s); since the last line:%s%s\n",
                (unsigned long long)total, shaders, list, changed > 4 ? " ..." : "");
    }
    if (final) {
        uint64_t g[3]; idm_guard_stats(g);
        IDM_LOG("at device destroy: stores guarded against their buffer's bound range: %llu in %llu shaders (%llu left as they are); "
                "dropped: %llu, by %u shader(s)\n", (unsigned long long)g[1], (unsigned long long)g[0], (unsigned long long)g[2],
                (unsigned long long)total, shaders);
    }
}
// the bound range of a buffer slot, as the shader may use it (0: none)
static uint32_t bound_range(const RnSlot *s, uint64_t dyn) {
    RnBuffer *b = s->obj;
    if (!b || !b->mtl || s->type == VK_DESCRIPTOR_TYPE_ACCELERATION_STRUCTURE_KHR) return 0;
    uint64_t off = s->offset + dyn;
    if (off >= b->size) return 0;
    uint64_t len = b->size - off;
    if (s->range != VK_WHOLE_SIZE && s->range < len) len = s->range;
    return len > 0xffffffffull ? 0xffffffffu : (uint32_t)len;
}
// a set's argument buffer at cpu (GPU address gpu). No set: only the size table's place and the counter
// ---------------- empty descriptor slots (after DOOM The Dark Ages Recomp's rn_draw.m, MIT) ----------------
// Vulkan lets a shader hold a descriptor it never reads, and Windows drivers shrug at a read of an empty one (a quad
// whose texture index names a bindless slot not filled yet). Here an empty slot was 0 in the argument buffer, and a
// read through a null handle faults Apple's GPU, which the queue reports as a hang. Empty slots hold placeholders
// instead: a 1x1 texture, 1 MB of zeroes, a default sampler. A store buffer's bound range stays 0, so a guarded
// shader still drops its stores. IDM_NIL_SLOTS=0: 0 as before. Counted for the log (idm_nil_slots).
static uint64_t nil_tex, nil_buf, nil_smp;
static id<MTLTexture> nil_tex_obj; static id<MTLBuffer> nil_buf_obj; static id<MTLSamplerState> nil_smp_obj;
static uint64_t n_nil_tex, n_nil_buf, n_nil_smp;   // (plain: a table of tens of thousands of slots is written every frame, and a lost count is nothing)
uint64_t idm_nil_slots(uint64_t *bufs, uint64_t *smps) { if (bufs) *bufs = n_nil_buf; if (smps) *smps = n_nil_smp; return n_nil_tex; }
static void nil_init(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        static int on = -1;
        if (!idm_switch("IDM_NIL_SLOTS", &on)) return;
        id<MTLDevice> d = RN_OBJ(id<MTLDevice>, rn_gpu.mtl);
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:1 height:1 mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite; td.storageMode = MTLStorageModeShared;
        td.hazardTrackingMode = MTLHazardTrackingModeUntracked;
        nil_tex_obj = [d newTextureWithDescriptor:td];
        { const uint32_t zero = 0; [nil_tex_obj replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&zero bytesPerRow:4]; }   // (a read gives 0)
        nil_buf_obj = [d newBufferWithLength:1 << 20 options:MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeUntracked];
        MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new]; sd.supportArgumentBuffers = YES;
        nil_smp_obj = [d newSamplerStateWithDescriptor:sd];
        if (nil_tex_obj) { nil_tex_obj.label = @"kiln empty slot"; rn_resident((__bridge void *)nil_tex_obj, true); nil_tex = nil_tex_obj.gpuResourceID._impl; }
        if (nil_buf_obj) { nil_buf_obj.label = @"kiln empty slot"; rn_resident((__bridge void *)nil_buf_obj, true); nil_buf = nil_buf_obj.gpuAddress; }
        if (nil_smp_obj) nil_smp = nil_smp_obj.gpuResourceID._impl;
        rn_resident_commit();
        IDM_LOG("empty descriptor slots: placeholders (texture %d, buffer %d, sampler %d)\n", nil_tex_obj != nil, nil_buf_obj != nil, nil_smp_obj != nil);
    });
}
// the value an empty slot of this kind holds (0 with IDM_NIL_SLOTS=0). The placeholders are resident and untracked:
// no encoder has to be told of them.
static inline uint64_t nil_slot(char kind) {
    switch (kind) {
    case 'b': case 'B': n_nil_buf += nil_buf != 0; return nil_buf;
    case 's': n_nil_smp += nil_smp != 0; return nil_smp;
    default: n_nil_tex += nil_tex != 0; return nil_tex;
    }
}
static void encode_set(uint8_t *cpu, uint64_t gpu, const RnShaderInfo *si, uint32_t s, RnSet *set, Uses *u, const uint32_t *dyn) {
    const RnSetLayout *l = set ? set->layout : NULL;
    uint32_t *sizes = NULL;
    nil_init();
    for (uint32_t f = 0; f < si->nfield; f++)
        if (si->field[f].set == s && si->field[f].kind == 'z') {
            sizes = (uint32_t *)(cpu + 8ull * si->field[f].binding);
            *(uint64_t *)(cpu + si->field[f].offset) = gpu + 8ull * si->field[f].binding;
        }
    for (uint32_t f = 0; f < si->nfield; f++) {
        const RnField *fl = &si->field[f];
        if (fl->set != s || fl->kind == 'z') continue;
        uint64_t *out = (uint64_t *)(cpu + fl->offset);
        if (fl->kind == 'd') { out[0] = drop_addr(si->hash); continue; }
        uint32_t base = set ? rn_slot_of(l, fl->binding, 0, set->nslot) : UINT32_MAX, k = 0;
        if (base != UINT32_MAX) {
            uint32_t n = MIN(fl->count, set->nslot - base);
            const RnSlot *sl = &set->slot[base];
            switch (fl->kind) {
            case 'b': case 'B':
                for (; k < n; k++) {
                    uint32_t di = dyn && is_dynamic(sl[k].type) ? dyn_index(l, fl->binding, k) : UINT32_MAX;
                    out[k] = buffer_address(&sl[k], u, fl->kind == 'B', di < 16 ? dyn[di] : 0);
                    if (fl->kind == 'B') wr_shader(si, &sl[k], out[k], di < 16 ? dyn[di] : 0);
                    if (sizes) sizes[fl->offset / 8 + k] = out[k] ? bound_range(&sl[k], di < 16 ? dyn[di] : 0) : 0;
                    if (!out[k] && sl[k].type != VK_DESCRIPTOR_TYPE_ACCELERATION_STRUCTURE_KHR) out[k] = nil_slot('b');   // (a structure's id is no address)
                }
                break;
            case 's':
                for (; k < n; k++) {
                    out[k] = sampler_id(&sl[k]);
                    if (sizes) sizes[fl->offset / 8 + k] = out[k] ? sampler_mode(&sl[k]) : 0;   // (min/max in the shader)
                    if (!out[k]) out[k] = nil_slot('s');
                }
                break;
            default:
                for (; k < n; k++) {
                    out[k] = texture_id(&sl[k], u, fl->kind == 'w');
                    if (fl->kind == 'w' && out[k]) wr_storage(&sl[k]);
                    if (!out[k]) out[k] = nil_slot('t');
                }
                break;
            }
        }
        for (; k < fl->count; k++) { out[k] = nil_slot(fl->kind); if (sizes && (fl->kind == 'b' || fl->kind == 'B' || fl->kind == 's')) sizes[fl->offset / 8 + k] = 0; }
    }
}
// big sets (bindless tables): one argument buffer each, reached through residency. It is written in place: when a
// draw is recorded with the set at a newer version, and again at submit for the sets a command buffer's draws used
// that the game changed after recording (Vulkan's update-after-bind: the GPU must see the set as it is at submit; a
// copy made at recording showed old textures). IDM_TABLE_COPY=1: the earlier way, a new copy per version at recording
// and none at submit.
#define BIG_SET 4096
typedef struct BigSet { RnSet *set; uint64_t sig, version, used; void *buf; uint32_t size, s; RnShaderInfo fields; } BigSet;
#define NBIG 512
static BigSet big[NBIG];
static uint64_t big_epoch, big_clock;
static pthread_mutex_t big_mu = PTHREAD_MUTEX_INITIALIZER;
static int table_copy = -1;
static _Atomic uint64_t n_table_record, n_table_submit, n_table_over, n_table_other;
// A copy's fields carry the set number of the shader it was made for, and a shader of the same layout that has the
// table at another set number shares the copy: a copy is always written with its own number (e->s). (Written with
// the asking draw's number it matched no field: nothing was written and the copy was still taken as current, so the
// GPU read textures the game had replaced, and ids Metal had given to other textures since.) Counted, said once.
uint64_t idm_big_other(void) { return n_table_other; }
static uint64_t set_sig(const RnShaderInfo *si, uint32_t s) {
    if (si->set_sig[s]) return si->set_sig[s];
    uint64_t h = 0xcbf29ce484222325ull ^ si->set_size[s];
    for (uint32_t f = 0; f < si->nfield; f++) if (si->field[f].set == s) {
        const RnField *fl = &si->field[f];
        uint64_t v = (uint64_t)fl->binding | (uint64_t)fl->kind << 16 | (uint64_t)fl->offset << 24 | (uint64_t)fl->count << 44;
        h = (h ^ v) * 0x100000001b3ull;
    }
    ((RnShaderInfo *)si)->set_sig[s] = h | 1;
    return h | 1;
}
static id<MTLBuffer> big_buffer(uint32_t size) {
    return [dev() newBufferWithLength:size options:MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined |
                                                   MTLResourceHazardTrackingModeUntracked];
}
static void *big_set_locked(const RnShaderInfo *si, uint32_t s, RnSet *set, uint64_t sig, uint64_t *version, uint32_t *idx) {
    pthread_mutex_lock(&big_mu);
    BigSet *e = NULL, *lru = &big[0];
    for (int i = 0; i < NBIG && !e; i++) {
        if (big[i].set == set && big[i].sig == sig) e = &big[i];
        else if (lru->set && (!big[i].set || big[i].used < lru->used)) lru = &big[i];
    }
    if (!e) {
        e = lru;
        if (e->buf) { rn_defer_retire(e->buf); e->buf = NULL; __atomic_add_fetch(&big_epoch, 1, __ATOMIC_RELEASE); }
        free(e->fields.field);
        // the set's fields, kept with the copy (the shader info is its pipeline's; it may go before a submit)
        RnShaderInfo f = {0};
        f.hash = si->hash;   // (the dropped write counter: the first shader's, for every shader with this layout)
        f.field = malloc(sizeof *f.field * (si->nfield ? si->nfield : 1));
        for (uint32_t k = 0; k < si->nfield; k++) if (si->field[k].set == s) f.field[f.nfield++] = si->field[k];
        *e = (BigSet){set, sig, ~0ull, 0, RN_RETAIN(big_buffer(si->set_size[s])), si->set_size[s], s, f};
        rn_resident(e->buf, true);
    }
    if (e->version != set->version) {
        if (table_copy && e->version != ~0ull) {
            rn_defer_retire(e->buf); e->buf = NULL; __atomic_add_fetch(&big_epoch, 1, __ATOMIC_RELEASE);
            e->buf = RN_RETAIN(big_buffer(e->size));
            rn_resident(e->buf, true);
        }
        e->version = set->version;
        if (e->s != s && !n_table_other++)
            IDM_LOG("a large table's copy, made for set number %u, is also used at set number %u by a shader of the same layout\n", e->s, s);
        encode_set(RN_OBJ(id<MTLBuffer>, e->buf).contents, RN_OBJ(id<MTLBuffer>, e->buf).gpuAddress, &e->fields, e->s, set, NULL, NULL);
        n_table_record++;
    }
    e->used = ++big_clock;
    idm_ledger_used(set);
    void *b = e->buf;
    *version = e->version;
    *idx = (uint32_t)(e - big);
    pthread_mutex_unlock(&big_mu);
    return b;
}
static void *big_set(const RnShaderInfo *si, uint32_t s, RnSet *set, uint32_t *idx) {
    if (table_copy < 0) { const char *v = getenv("IDM_TABLE_COPY"); table_copy = v && *v && strcmp(v, "0"); }
    uint64_t sig = set_sig(si, s), ver = __atomic_load_n(&set->version, __ATOMIC_ACQUIRE);
    uint64_t ep = __atomic_load_n(&big_epoch, __ATOMIC_ACQUIRE);
    static __thread struct { RnSet *set; uint64_t sig, version, epoch; void *buf; uint32_t idx; } tc[8];
    static __thread uint32_t next;
    for (int i = 0; i < 8; i++)
        if (tc[i].set == set && tc[i].sig == sig && tc[i].version == ver && tc[i].epoch == ep) { *idx = tc[i].idx; return tc[i].buf; }
    uint64_t v; void *b = big_set_locked(si, s, set, sig, &v, idx);
    ep = __atomic_load_n(&big_epoch, __ATOMIC_ACQUIRE);
    tc[next % 8].set = set; tc[next % 8].sig = sig; tc[next % 8].version = v; tc[next % 8].epoch = ep; tc[next % 8].buf = b;
    tc[next % 8].idx = *idx; next++;
    return b;
}
static void table_used(IdmCmd *ic, RnSet *set, uint64_t sig, uint32_t idx) {
    if (!ic) return;
    for (uint32_t i = ic->ntables; i-- > 0;) if (ic->tables[i].idx == idx && ic->tables[i].set == set && ic->tables[i].sig == sig) return;
    if (ic->ntables < 64) { ic->tables[ic->ntables].set = set; ic->tables[ic->ntables].sig = sig; ic->tables[ic->ntables].idx = idx; ic->ntables++; }
    else if (!ic->tables_over++) n_table_over++;
}
void idm_cmd_tables_refresh(IdmCmd *ic) {
    if (!ic->ntables) return;
    pthread_mutex_lock(&big_mu);
    for (uint32_t i = 0; i < ic->ntables; i++) {
        BigSet *e = &big[ic->tables[i].idx];
        RnSet *set = ic->tables[i].set;
        if (e->set != set || e->sig != ic->tables[i].sig || !e->buf) continue;   // the copy went to another set meanwhile
        uint64_t v = __atomic_load_n(&set->version, __ATOMIC_ACQUIRE);
        if (e->version == v) continue;
        if (table_copy > 0) {   // the earlier way: counted, not written (the GPU sees the copy made at recording)
            n_table_submit++;
            IDM_DETAIL(4, "a large table changed after draws using it were recorded (IDM_TABLE_COPY: the old copy is used)\n");
            continue;
        }
        e->version = v;
        encode_set(RN_OBJ(id<MTLBuffer>, e->buf).contents, RN_OBJ(id<MTLBuffer>, e->buf).gpuAddress, &e->fields, e->s, set, NULL, NULL);
        n_table_submit++;
        IDM_DETAIL(4, "a large table changed after draws using it were recorded: written again at submit\n");
    }
    pthread_mutex_unlock(&big_mu);
}
// debugging (ledger.m, with the probe's lines): the ids the GPU's copies of a large table hold at element el of a
// binding. Returns how many copies have that element (-1: the copies are being written right now); differ: those
// holding another id than want, behind: those of them not written since the set last changed, other: the first such id
int idm_big_peek(void *set_, uint32_t binding, uint32_t el, uint64_t want, uint32_t *differ, uint32_t *behind, uint64_t *other) {
    RnSet *set = set_;
    *differ = *behind = 0; *other = 0;
    if (pthread_mutex_trylock(&big_mu)) return -1;
    int n = 0;
    uint64_t v = __atomic_load_n(&set->version, __ATOMIC_ACQUIRE);
    for (int i = 0; i < NBIG; i++) {
        const BigSet *e = &big[i];
        if (e->set != set || !e->buf) continue;
        const uint8_t *cpu = RN_OBJ(id<MTLBuffer>, e->buf).contents;
        for (uint32_t f = 0; f < e->fields.nfield; f++) {
            const RnField *fl = &e->fields.field[f];
            if (fl->binding != binding || fl->kind == 's' || fl->kind == 'z' || fl->kind == 'd' || fl->kind == 'b' || fl->kind == 'B' || el >= fl->count) continue;
            uint64_t id; memcpy(&id, cpu + fl->offset + 8ull * el, 8);
            n++;
            if (id != want && !(!want && nil_tex && id == nil_tex)) { if (!(*differ)++) *other = id; if (e->version != v) (*behind)++; }   // (an empty slot's placeholder is right)
            break;
        }
    }
    pthread_mutex_unlock(&big_mu);
    return n;
}
// debugging (ledger.m, every 600 frames): every texture element of the copies written at the set's present version
// against the set's slots now. copies: all of this set's; fresh: those at its version; bad: their elements that differ
bool idm_big_audit(void *set_, uint32_t *copies, uint32_t *fresh, uint64_t *bad) {
    RnSet *set = set_;
    *copies = *fresh = 0; *bad = 0;
    if (pthread_mutex_trylock(&big_mu)) return false;
    uint64_t v = __atomic_load_n(&set->version, __ATOMIC_ACQUIRE), found = 0; uint32_t nf = 0;
    const RnSetLayout *l = set->layout;
    for (int i = 0; i < NBIG; i++) {
        const BigSet *e = &big[i];
        if (e->set != set || !e->buf) continue;
        (*copies)++;
        if (e->version != v) continue;
        nf++;
        const uint8_t *cpu = RN_OBJ(id<MTLBuffer>, e->buf).contents;
        for (uint32_t f = 0; f < e->fields.nfield; f++) {
            const RnField *fl = &e->fields.field[f];
            if (fl->kind == 's' || fl->kind == 'z' || fl->kind == 'd' || fl->kind == 'b' || fl->kind == 'B') continue;
            uint32_t base = rn_slot_of(l, fl->binding, 0, set->nslot);
            if (base == UINT32_MAX) continue;
            uint32_t n = MIN(fl->count, set->nslot - base);
            for (uint32_t k = 0; k < n; k++) {
                uint64_t id; memcpy(&id, cpu + fl->offset + 8ull * k, 8);
                uint64_t now = texture_id(&set->slot[base + k], NULL, false);
                if (id != now && !(!now && nil_tex && id == nil_tex)) found++;   // (an empty slot's placeholder is right)
            }
        }
    }
    bool same = __atomic_load_n(&set->version, __ATOMIC_ACQUIRE) == v;   // (written meanwhile: the count says nothing)
    pthread_mutex_unlock(&big_mu);
    if (same) { *fresh = nf; *bad = found; }
    return same;
}
// Small sets (the ring): Vulkan lets a game write a set after a draw using it is recorded, until submit (update-after-bind,
// with descriptor indexing); the draw must see the set as it is at submit. Each set written into the ring is noted with
// its version; at submit those the game changed are written again in place (the ring space is not reused before the
// GPU has run the command buffer). IDM_LATE_SETS=0: counted only, not written (the earlier way).
static int late_mode = -1;
static _Atomic uint64_t n_late, n_late_uab, n_late_over;
static void late_note(IdmCmd *ic, RnSet *set, uint64_t version, const RnShaderInfo *si, uint32_t s, uint8_t *cpu, uint64_t gpu, const uint32_t *dyn) {
    if (!ic) return;
    if (ic->nlate == ic->cap_late) {
        uint32_t cap = ic->cap_late ? ic->cap_late * 2 : 1024;
        IdmLate *p = cap <= (1u << 20) ? realloc(ic->late, (size_t)cap * sizeof *p) : NULL;
        if (!p) { if (!ic->late_over++) n_late_over++; return; }
        ic->late = p; ic->cap_late = cap;
    }
    IdmLate *l = &ic->late[ic->nlate++];
    l->set = set; l->version = version; l->si = si; l->s = s; l->cpu = cpu; l->gpu = gpu;
    memcpy(l->dyn, dyn, sizeof l->dyn);
}
void idm_cmd_late_refresh(IdmCmd *ic) {
    if (late_mode < 0) { const char *v = getenv("IDM_LATE_SETS"); late_mode = !(v && !strcmp(v, "0")); }
    for (uint32_t i = 0; i < ic->nlate; i++) {
        IdmLate *l = &ic->late[i];
        if (__atomic_load_n(&l->set->version, __ATOMIC_ACQUIRE) == l->version) continue;
        n_late++;
        if (l->set->layout && (l->set->layout->flags & VK_DESCRIPTOR_SET_LAYOUT_CREATE_UPDATE_AFTER_BIND_POOL_BIT)) n_late_uab++;
        if (!late_mode) { IDM_DETAIL(4, "a small set changed after draws using it were recorded (IDM_LATE_SETS=0: the old contents are used)\n"); continue; }
        encode_set(l->cpu, l->gpu, l->si, l->s, l->set, NULL, l->dyn);
        IDM_DETAIL(4, "a small set changed after draws using it were recorded: written again at submit\n");
    }
    ic->nlate = 0;
}
void idm_late_stats(uint64_t out[3]) { out[0] = n_late; out[1] = n_late_uab; out[2] = n_late_over; }
// a buffer for a stage: the renderer binds its own stages, the object and mesh stages are bound here
static void bind_buffer(id<MTL4CommandEncoder> __unsafe_unretained e, void **tabs, int stage, id<MTLBuffer> __unsafe_unretained b,
                        uint64_t at, uint32_t index) {
    rn_bind_buffer((__bridge void *)e, tabs, stage, b, at, index);   // (Metal 4: the task and mesh stages have tables 3 and 4)
}
static void bind_sets(IdmCmd *ic, id<MTL4CommandEncoder> __unsafe_unretained e, void **tabs, const RnShaderInfo *si, int stage, RnSet **sets,
                      uint32_t (*dyn)[16], Uses *u) {
    for (uint32_t s = 0; s < RN_SETS; s++) {
        if (si->set_index[s] < 0 || !si->set_size[s]) continue;
        RnSet *set = sets[s];
        id<MTLBuffer> __unsafe_unretained buf; uint64_t at = 0;
        if (set && si->set_size[s] > BIG_SET) {
            uint32_t idx;
            buf = (__bridge id<MTLBuffer>)big_set(si, s, set, &idx);
            table_used(ic, set, set_sig(si, s), idx);
        }
        else {
            uint8_t *cpu; bool own; at = cmd_arg_alloc(ic, si->set_size[s], &cpu, &buf, &own);
            uint64_t gpu = ring_address(buf, at);
            if (!si->set_gaps[s]) {
                uint64_t covered = 0;
                for (uint32_t f = 0; f < si->nfield; f++) if (si->field[f].set == s) covered += 8ull * si->field[f].count;
                ((RnShaderInfo *)si)->set_gaps[s] = covered == si->set_size[s] ? 1 : 2;
            }
            if (!set || si->set_gaps[s] == 2) memset(cpu, 0, si->set_size[s]);
            if (set) {
                uint64_t version = __atomic_load_n(&set->version, __ATOMIC_ACQUIRE);   // (read first: a write during encoding counts as late)
                encode_set(cpu, gpu, si, s, set, u, dyn[s]);
                late_note(ic, set, version, si, s, cpu, gpu, dyn[s]);
            } else encode_set(cpu, gpu, si, s, NULL, NULL, NULL);
            if (u && !own && buf != ring) use(u, buf, false);   // an overflow buffer is declared like any other resource
        }
        bind_buffer(e, tabs, stage, buf, at, (uint32_t)si->set_index[s]);
    }
}

// ---------------- command pools and buffers ----------------
VkResult VKAPI_CALL idm_CreateCommandPool(VkDevice d, const VkCommandPoolCreateInfo *ci, const VkAllocationCallbacks *a, VkCommandPool *out) {
    (void)d; (void)a;
    IdmCmdPool *p = calloc(1, sizeof *p);
    p->family = ci->queueFamilyIndex;
    pthread_mutex_init(&p->mu, NULL);
    *out = (VkCommandPool)p;
    return VK_SUCCESS;
}
uint8_t idm_cmd_family(RnCmd *cmd) { IdmCmdPool *p = ((IdmCmd *)cmd)->pool; return p ? (uint8_t)p->family : 0; }
static void cmd_icb_drop(IdmCmd *ic);   // (below, with the count draws)
// drop what a command buffer recorded and never submitted
static void cmd_drop(IdmCmd *ic) {
    RnCmd *cmd = &ic->rn;
    cmd_args_drop(ic);
    cmd_icb_drop(ic);
    @autoreleasepool {
        if (cmd->mtl) {
            RN_RELEASE(cmd->pend_rp);
            rn_rt_batch_drop(cmd);
            if (cmd->enc) { idm_prof_forget(cmd->enc); [RN_OBJ(id<MTL4CommandEncoder>, cmd->enc) endEncoding]; RN_RELEASE(cmd->enc); }
            clamp_reset(ic, false);
            if (ic->list_enc) { idm_prof_forget(ic->list_enc); [RN_OBJ(id<MTL4CommandEncoder>, ic->list_enc) endEncoding]; RN_RELEASE(ic->list_enc); ic->list_enc = NULL; }
            cmd->enc_kind = RN_ENC_NONE;
            rn_cb_drop(cmd->mtl); cmd->mtl = NULL;
        }
        for (uint32_t i = 0; i < ic->nchain; i++) rn_cb_drop(ic->chain[i]);
        ic->nchain = 0;
        if (ic->closed) { rn_cb_drop(ic->closed); ic->closed = NULL; }
    }
}
static void cmd_free(IdmCmd *ic) { cmd_drop(ic); free(ic->late); free(ic->chain); free(ic->clamp); free(ic); }
void VKAPI_CALL idm_DestroyCommandPool(VkDevice d, VkCommandPool pool, const VkAllocationCallbacks *a) {
    (void)d; (void)a;
    IdmCmdPool *p = (IdmCmdPool *)pool;
    if (!p) return;
    for (IdmCmd *c = p->cmds, *n; c; c = n) { n = c->pool_next; cmd_free(c); }
    pthread_mutex_destroy(&p->mu);
    free(p);
}
VkResult VKAPI_CALL idm_ResetCommandPool(VkDevice d, VkCommandPool pool, VkCommandPoolResetFlags f) {
    (void)d; (void)f;
    IdmCmdPool *p = (IdmCmdPool *)pool;
    pthread_mutex_lock(&p->mu);
    for (IdmCmd *c = p->cmds; c; c = c->pool_next) cmd_drop(c);
    pthread_mutex_unlock(&p->mu);
    return VK_SUCCESS;
}
VkResult VKAPI_CALL idm_AllocateCommandBuffers(VkDevice d, const VkCommandBufferAllocateInfo *ai, VkCommandBuffer *out) {
    (void)d;
    IdmCmdPool *p = (IdmCmdPool *)ai->commandPool;
    if (ai->level != VK_COMMAND_BUFFER_LEVEL_PRIMARY) IDM_ONCE(4, "secondary command buffers are not supported\n");
    for (uint32_t i = 0; i < ai->commandBufferCount; i++) {
        IdmCmd *c = calloc(1, sizeof *c);
        c->rn.magic = IDM_MAGIC; c->rn.level = ai->level; c->rn.prof = -1;
        c->pool = p;
        pthread_mutex_lock(&p->mu); c->pool_next = p->cmds; p->cmds = c; pthread_mutex_unlock(&p->mu);
        out[i] = (VkCommandBuffer)c;
    }
    return VK_SUCCESS;
}
void VKAPI_CALL idm_FreeCommandBuffers(VkDevice d, VkCommandPool pool, uint32_t n, const VkCommandBuffer *cbs) {
    (void)d;
    IdmCmdPool *p = (IdmCmdPool *)pool;
    for (uint32_t i = 0; i < n; i++) {
        IdmCmd *c = (IdmCmd *)cbs[i];
        if (!c) continue;
        pthread_mutex_lock(&p->mu);
        for (IdmCmd **pp = &p->cmds; *pp; pp = &(*pp)->pool_next) if (*pp == c) { *pp = c->pool_next; break; }
        pthread_mutex_unlock(&p->mu);
        cmd_free(c);
    }
}
VkResult VKAPI_CALL idm_BeginCommandBuffer(VkCommandBuffer cb, const VkCommandBufferBeginInfo *bi) {
    VKCMD(cb); (void)bi;
    if (idm_drawlog_active) idm_drawlog_begin(ic);
    cmd_drop(ic);
    memset(&ic->submits, 0, sizeof *ic - offsetof(IdmCmd, submits));   // the bound state
    clamp_reset(ic, false);   // (its memory is kept, what it held is not)
    ic->cmp_mask = ic->wr_mask = 0xff;
    cmd->rs.valid = false;
    // the second queue family's command buffers: an order of their own (idm.h), chosen for the whole recording
    ic->stream = ic->pool && ic->pool->family == 1 && async_on() ? ((idm_try_off & IDM_TRY_ASYNC) ? 1 : 2) : 0;
    idm_stream = ic->stream;
    @autoreleasepool {
        rn_resident_commit();
        cmd->mtl = cb_make();
    }
    cmd->prof = -1;
    return cmd->mtl ? VK_SUCCESS : VK_ERROR_OUT_OF_DEVICE_MEMORY;
}
static void rb_encode(IdmCmd *ic, id<MTLCommandBuffer> cb);
static void watch_end(IdmCmd *ic);   // IDM_WATCH, below
VkResult VKAPI_CALL idm_EndCommandBuffer(VkCommandBuffer cb) {
    VKCMD(cb);
    @autoreleasepool {
        watch_end(ic);
        rn_enc_end(cmd);
        if (ic->nrb && cmd->mtl && !rn_m4) rb_encode(ic, RN_OBJ(id<MTLCommandBuffer>, cmd->mtl));
    }
    ic->closed = cmd->mtl; cmd->mtl = NULL;
    ic->pass = NULL; ic->fb = NULL;
    return VK_SUCCESS;
}
VkResult VKAPI_CALL idm_ResetCommandBuffer(VkCommandBuffer cb, VkCommandBufferResetFlags f) { (void)f; VKCMD(cb); cmd_drop(ic); return VK_SUCCESS; }
void VKAPI_CALL idm_CmdExecuteCommands(VkCommandBuffer cb, uint32_t n, const VkCommandBuffer *cbs) {
    (void)cb; (void)n; (void)cbs; IDM_ONCE(4, "vkCmdExecuteCommands: secondary command buffers are not supported\n");
}

// ---------------- bound state ----------------
void VKAPI_CALL idm_CmdBindPipeline(VkCommandBuffer cb, VkPipelineBindPoint bp, VkPipeline p) {
    VKCMD(cb);
    if (bp == VK_PIPELINE_BIND_POINT_COMPUTE) ic->comp = (IdmPipeline *)p;
    else if (bp == VK_PIPELINE_BIND_POINT_GRAPHICS) ic->gfx = (IdmPipeline *)p;
    else if (bp == VK_PIPELINE_BIND_POINT_RAY_TRACING_KHR) cmd->rt_pipe = (void *)p;   // (rn_rt.m's)
}
void VKAPI_CALL idm_CmdBindDescriptorSets(VkCommandBuffer cb, VkPipelineBindPoint bp, VkPipelineLayout layout, uint32_t first, uint32_t n,
                                          const VkDescriptorSet *sets, uint32_t ndyn, const uint32_t *dyn) {
    VKCMD(cb);
    if (bp == VK_PIPELINE_BIND_POINT_RAY_TRACING_KHR) {   // rn_rt.m reads them at the trace (no dynamic offsets, as upstream)
        for (uint32_t i = 0; i < n && first + i < RN_SETS; i++) cmd->rt_sets[first + i] = (void *)sets[i];
        if (ndyn) IDM_ONCE(4, "rt: %u dynamic offsets on the ray tracing bind point (left out)\n", ndyn);
        return;
    }
    IdmPipelineLayout *l = (IdmPipelineLayout *)layout;
    RnSet **to = bp == VK_PIPELINE_BIND_POINT_COMPUTE ? ic->comp_sets : ic->gfx_sets;
    uint32_t (*to_dyn)[16] = bp == VK_PIPELINE_BIND_POINT_COMPUTE ? ic->comp_dyn : ic->gfx_dyn;
    uint32_t used = 0;
    for (uint32_t i = 0; i < n && first + i < RN_SETS; i++) {
        uint32_t s = first + i;
        to[s] = (RnSet *)sets[i];
        uint32_t k = l && s < l->nset ? l->ndyn[s] : 0;
        for (uint32_t j = 0; j < k && used < ndyn; j++, used++) if (j < 16) to_dyn[s][j] = dyn[used];
        if (k > 16) IDM_ONCE(4, "a set with %u dynamic buffers (16 are taken)\n", k);
    }
}
void VKAPI_CALL idm_CmdBindVertexBuffers(VkCommandBuffer cb, uint32_t first, uint32_t n, const VkBuffer *b, const VkDeviceSize *off) {
    VKCMD(cb);
    for (uint32_t i = 0; i < n && first + i < 16; i++) {
        ic->vb[first + i].b = (RnBuffer *)b[i]; ic->vb[first + i].off = off[i];
        ic->vb_dirty |= 1u << (first + i);
    }
}
void VKAPI_CALL idm_CmdBindIndexBuffer(VkCommandBuffer cb, VkBuffer b, VkDeviceSize off, VkIndexType t) {
    VKCMD(cb); ic->ib = (RnBuffer *)b; ic->ib_off = off; ic->ib32 = t == VK_INDEX_TYPE_UINT32;
}
void VKAPI_CALL idm_CmdPushConstants(VkCommandBuffer cb, VkPipelineLayout l, VkShaderStageFlags st, uint32_t off, uint32_t size, const void *v) {
    VKCMD(cb); (void)l; (void)st;
    if (off >= sizeof ic->push) return;
    memcpy((uint8_t *)ic->push + off, v, MIN(size, (uint32_t)sizeof ic->push - off));
}
void VKAPI_CALL idm_CmdSetViewport(VkCommandBuffer cb, uint32_t first, uint32_t n, const VkViewport *v) { VKCMD(cb); if (first == 0 && n) ic->vp = v[0]; }
void VKAPI_CALL idm_CmdSetScissor(VkCommandBuffer cb, uint32_t first, uint32_t n, const VkRect2D *r) { VKCMD(cb); if (first == 0 && n) ic->sc = r[0]; }
// the cull mode and front face of draws whose pipeline has them dynamic (Indiana Jones and the Great Circle sets them
// per draw; they were stubs). Both faces culled: drawn with none, as for a pipeline's (Metal culls one face at most).
void VKAPI_CALL idm_CmdSetCullMode(VkCommandBuffer cb, VkCullModeFlags m) {
    VKCMD(cb);
    ic->cull = m == VK_CULL_MODE_FRONT_BIT ? MTLCullModeFront : m == VK_CULL_MODE_BACK_BIT ? MTLCullModeBack : MTLCullModeNone;
    if (m == VK_CULL_MODE_FRONT_AND_BACK) IDM_ONCE(4, "vkCmdSetCullMode: both faces culled (drawn with none)\n");
}
void VKAPI_CALL idm_CmdSetFrontFace(VkCommandBuffer cb, VkFrontFace f) { VKCMD(cb); ic->ccw = f == VK_FRONT_FACE_COUNTER_CLOCKWISE; }
void VKAPI_CALL idm_CmdSetDepthBias(VkCommandBuffer cb, float c, float clamp, float slope) { VKCMD(cb); ic->bias[0] = c; ic->bias[1] = clamp; ic->bias[2] = slope; }
void VKAPI_CALL idm_CmdSetLineWidth(VkCommandBuffer cb, float w) { (void)cb; (void)w; }
void VKAPI_CALL idm_CmdSetBlendConstants(VkCommandBuffer cb, const float c[4]) { VKCMD(cb); memcpy(ic->blend, c, sizeof ic->blend); }
void VKAPI_CALL idm_CmdSetStencilCompareMask(VkCommandBuffer cb, VkStencilFaceFlags f, uint32_t m) { VKCMD(cb); if (f & VK_STENCIL_FACE_FRONT_BIT) ic->cmp_mask = m; }
void VKAPI_CALL idm_CmdSetStencilWriteMask(VkCommandBuffer cb, VkStencilFaceFlags f, uint32_t m) { VKCMD(cb); if (f & VK_STENCIL_FACE_FRONT_BIT) ic->wr_mask = m; }
void VKAPI_CALL idm_CmdSetStencilReference(VkCommandBuffer cb, VkStencilFaceFlags f, uint32_t r) { VKCMD(cb); if (f & VK_STENCIL_FACE_FRONT_BIT) ic->sref = r; }

// ---------------- render passes ----------------
static id<MTLBuffer> visibility(void) {   // occlusion queries count into it (not read yet: see vkCmdEndQuery)
    static id<MTLBuffer> b; static dispatch_once_t once;
    dispatch_once(&once, ^{ b = [dev() newBufferWithLength:4096 options:MTLResourceStorageModePrivate]; rn_resident((__bridge void *)b, true); });
    return b;
}
static MTLLoadAction load_of(VkAttachmentLoadOp op) {
    return op == VK_ATTACHMENT_LOAD_OP_CLEAR ? MTLLoadActionClear : op == VK_ATTACHMENT_LOAD_OP_LOAD ? MTLLoadActionLoad : MTLLoadActionDontCare;
}
static MTLStoreAction store_of(VkAttachmentStoreOp op, bool resolve) {
    bool store = op == VK_ATTACHMENT_STORE_OP_STORE;
    if (resolve) return store ? MTLStoreActionStoreAndMultisampleResolve : MTLStoreActionMultisampleResolve;
    return store ? MTLStoreActionStore : MTLStoreActionDontCare;
}
// a render pass starts at its first draw or clear (rn_render_enc): one that ends with neither costs nothing unless
// its load or store actions do something
static void pass_open(IdmCmd *ic, MTLRenderPassDescriptor *rp, uint32_t w, uint32_t h, uint32_t samples) {
    RnCmd *cmd = &ic->rn;
    cmd->pend_rp = RN_RETAIN(rp);
    ic->resumed = false;
    cmd->enc_kind = RN_ENC_RENDER;
    cmd->rs.valid = false;
    cmd->rt_w = w; cmd->rt_h = h;
    for (int i = 0; i < 8; i++) cmd->rt_color[i] = (uint32_t)rp.colorAttachments[i].texture.pixelFormat;
    cmd->rt_depth = (uint32_t)rp.depthAttachment.texture.pixelFormat;
    cmd->rt_stencil = (uint32_t)rp.stencilAttachment.texture.pixelFormat;
    cmd->rt_samples = samples ? samples : 1;
    if (idm_dump_capturing()) {   // the targets, saved at the pass's end (dump.m)
        for (int i = 0; i < 8; i++) {
            cmd->dbg_tex[i] = (__bridge void *)rp.colorAttachments[i].texture;
            if (rp.colorAttachments[i].loadAction == MTLLoadActionClear) cmd->dbg_clear |= 1u << i;
        }
        cmd->dbg_depth = (__bridge void *)rp.depthAttachment.texture;
    }
}
void VKAPI_CALL idm_CmdClearAttachments(VkCommandBuffer, uint32_t, const VkClearAttachment *, uint32_t, const VkClearRect *);
void VKAPI_CALL idm_CmdBeginRenderPass(VkCommandBuffer cb, const VkRenderPassBeginInfo *bi, VkSubpassContents contents) {
    VKCMD(cb); (void)contents;
    IdmRenderPass *pass = (IdmRenderPass *)bi->renderPass;
    IdmFramebuffer *fb = (IdmFramebuffer *)bi->framebuffer;
    if (!cmd->mtl || !pass || !fb) return;
    @autoreleasepool {
        rn_enc_end(cmd);
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        const VkClearValue *cv = bi->pClearValues;
        // A render area smaller than the framebuffer (a shadow atlas tile): Metal's load and store actions take the
        // whole attachment, so the area is cleared by drawing and everything else is loaded and stored as it was.
        const VkRect2D *ra = &bi->renderArea;
        bool part = ra->offset.x > 0 || ra->offset.y > 0 || ra->offset.x + (int64_t)ra->extent.width < (int64_t)fb->w ||
                    ra->offset.y + (int64_t)ra->extent.height < (int64_t)fb->h;
        VkClearAttachment clr[IDM_ATT]; uint32_t nclr = 0;
        uint32_t ncv = bi->clearValueCount, samples = 1, used = 0;
        for (uint32_t i = 0; i < pass->ncolor; i++) {
            uint32_t a = pass->color[i];
            if (a == VK_ATTACHMENT_UNUSED || a >= fb->n || !fb->view[a]) continue;
            id<MTLTexture> t = RN_OBJ(id<MTLTexture>, fb->view[a]->tex);
            if (!t) continue;
            const VkAttachmentDescription *ad = &pass->att[a];
            MTLRenderPassColorAttachmentDescriptor *c = rp.colorAttachments[i];
            c.texture = t;
            if (rn_wr_on) rn_wr_image(9, fb->view[a]->image);
            c.loadAction = load_of(ad->loadOp);
            if (part && c.loadAction == MTLLoadActionClear && a < ncv)
                clr[nclr++] = (VkClearAttachment){VK_IMAGE_ASPECT_COLOR_BIT, i, cv[a]};
            if (part) c.loadAction = MTLLoadActionLoad;
            if (c.loadAction == MTLLoadActionClear && a < ncv) {
                const VkClearColorValue *v = &cv[a].color;
                if (is_uint(t.pixelFormat)) c.clearColor = MTLClearColorMake(v->uint32[0], v->uint32[1], v->uint32[2], v->uint32[3]);
                else if (is_sint(t.pixelFormat)) c.clearColor = MTLClearColorMake(v->int32[0], v->int32[1], v->int32[2], v->int32[3]);
                else c.clearColor = MTLClearColorMake(v->float32[0], v->float32[1], v->float32[2], v->float32[3]);
            }
            uint32_t r = pass->resolve[i];
            bool resolve = r != VK_ATTACHMENT_UNUSED && r < fb->n && fb->view[r] && fb->view[r]->tex;
            if (resolve) { c.resolveTexture = RN_OBJ(id<MTLTexture>, fb->view[r]->tex); if (rn_wr_on) rn_wr_image(9, fb->view[r]->image); }
            c.storeAction = store_of(part ? VK_ATTACHMENT_STORE_OP_STORE : ad->storeOp, resolve);
            samples = (uint32_t)t.sampleCount; used++;
        }
        uint32_t a = pass->depth;
        if (a != VK_ATTACHMENT_UNUSED && a < fb->n && fb->view[a] && fb->view[a]->tex) {
            id<MTLTexture> t = RN_OBJ(id<MTLTexture>, fb->view[a]->tex);
            const VkAttachmentDescription *ad = &pass->att[a];
            MTLPixelFormat pf = t.pixelFormat;
            if (rn_wr_on) rn_wr_image(9, fb->view[a]->image);
            VkImageAspectFlags clear_aspects = 0;
            if (idm_is_depth(pf)) {
                rp.depthAttachment.texture = t;
                rp.depthAttachment.loadAction = part ? MTLLoadActionLoad : load_of(ad->loadOp);
                rp.depthAttachment.storeAction = store_of(part ? VK_ATTACHMENT_STORE_OP_STORE : ad->storeOp, false);
                if (a < ncv) rp.depthAttachment.clearDepth = cv[a].depthStencil.depth;
                if (part && ad->loadOp == VK_ATTACHMENT_LOAD_OP_CLEAR) clear_aspects |= VK_IMAGE_ASPECT_DEPTH_BIT;
            }
            if (idm_has_stencil(pf)) {
                rp.stencilAttachment.texture = t;
                rp.stencilAttachment.loadAction = part ? MTLLoadActionLoad : load_of(ad->stencilLoadOp);
                rp.stencilAttachment.storeAction = store_of(part ? VK_ATTACHMENT_STORE_OP_STORE : ad->stencilStoreOp, false);
                if (a < ncv) rp.stencilAttachment.clearStencil = cv[a].depthStencil.stencil;
                if (part && ad->stencilLoadOp == VK_ATTACHMENT_LOAD_OP_CLEAR) clear_aspects |= VK_IMAGE_ASPECT_STENCIL_BIT;
            }
            if (clear_aspects && a < ncv) clr[nclr++] = (VkClearAttachment){clear_aspects, 0, cv[a]};
            samples = (uint32_t)t.sampleCount; used++;
        }
        if (!used) {
            rp.renderTargetWidth = MAX(fb->w, 1u); rp.renderTargetHeight = MAX(fb->h, 1u);
            rp.defaultRasterSampleCount = MAX(pass->samples, 1u);
            samples = MAX(pass->samples, 1u);
        }
        if (fb->layers > 1) rp.renderTargetArrayLength = fb->layers;
        rp.visibilityResultBuffer = visibility();
        if (for_vertex(pass->dep_in)) ic->vtx_free = false;
        pass_open(ic, rp, fb->w, fb->h, samples);
        ic->pass = pass; ic->fb = fb;
        if (idm_drawlog_active) idm_drawlog_pass(ic);
        if (nclr) {
            VkClearRect rect = {*ra, 0, fb->layers};
            idm_CmdClearAttachments(cb, nclr, clr, 1, &rect);
        }
    }
}
void VKAPI_CALL idm_CmdNextSubpass(VkCommandBuffer cb, VkSubpassContents c) { (void)cb; (void)c; IDM_ONCE(4, "vkCmdNextSubpass: one subpass only\n"); }
static void rb_pass_snap(IdmCmd *ic, id<MTLCommandBuffer> cb);
void VKAPI_CALL idm_CmdEndRenderPass(VkCommandBuffer cb) {
    VKCMD(cb);
    @autoreleasepool {
        rn_enc_end(cmd);
        if (ic->nrb && cmd->mtl && !rn_m4) rb_pass_snap(ic, RN_OBJ(id<MTLCommandBuffer>, cmd->mtl));
    }
    if (ic->pass && for_vertex(ic->pass->dep_out)) ic->vtx_free = false;
    ic->pass = NULL; ic->fb = NULL;
}

// ---------------- dynamic rendering (VK_KHR_dynamic_rendering, Vulkan 1.3's vkCmdBeginRendering) ----------------
// The attachments come with the call: a render pass and a framebuffer of the command buffer's own are made from them
// and the render pass path above runs as it is (one subpass; a render area smaller than the targets, clears and
// resolves as there). A suspended pass stores and a resumed one loads. Pipelines take their formats from
// VkPipelineRenderingCreateInfo (pipeline.m).
static uint32_t dyn_att(IdmCmd *ic, RnImageView *v, VkAttachmentLoadOp load, VkAttachmentStoreOp store, VkRenderingFlags fl,
                        const VkClearValue *clear, VkClearValue *cv) {
    IdmRenderPass *p = &ic->dyn_pass; IdmFramebuffer *f = &ic->dyn_fb;
    if (!v || p->natt >= IDM_ATT * 2) return VK_ATTACHMENT_UNUSED;
    uint32_t k = p->natt++;
    if (fl & VK_RENDERING_RESUMING_BIT) load = VK_ATTACHMENT_LOAD_OP_LOAD;
    if (fl & VK_RENDERING_SUSPENDING_BIT) store = VK_ATTACHMENT_STORE_OP_STORE;
    p->att[k] = (VkAttachmentDescription){.format = v->ci.format, .samples = v->image && v->image->ci.samples ? v->image->ci.samples : VK_SAMPLE_COUNT_1_BIT,
        .loadOp = load, .storeOp = store, .stencilLoadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE, .stencilStoreOp = VK_ATTACHMENT_STORE_OP_DONT_CARE};
    f->view[k] = v; f->n = p->natt;
    if (clear) cv[k] = *clear;
    if (v->image && !f->w) {
        uint32_t l = v->ci.subresourceRange.baseMipLevel;
        f->w = MAX(v->image->ci.extent.width >> l, 1u); f->h = MAX(v->image->ci.extent.height >> l, 1u);
    }
    return k;
}
void VKAPI_CALL idm_CmdBeginRendering(VkCommandBuffer cb, const VkRenderingInfo *ri) {
    VKCMD(cb);
    IdmRenderPass *p = &ic->dyn_pass; IdmFramebuffer *f = &ic->dyn_fb;
    memset(p, 0, sizeof *p); memset(f, 0, sizeof *f);
    p->depth = VK_ATTACHMENT_UNUSED;
    for (int i = 0; i < 8; i++) p->color[i] = p->resolve[i] = VK_ATTACHMENT_UNUSED;
    VkClearValue cv[IDM_ATT * 2]; memset(cv, 0, sizeof cv);
    VkRenderingFlags fl = ri->flags;
    p->ncolor = p->info.ncolor = MIN(ri->colorAttachmentCount, 8u);
    for (uint32_t i = 0; i < p->ncolor; i++) {
        const VkRenderingAttachmentInfo *a = &ri->pColorAttachments[i];
        uint32_t k = dyn_att(ic, (RnImageView *)a->imageView, a->loadOp, a->storeOp, fl, &a->clearValue, cv);
        p->color[i] = k;
        if (k == VK_ATTACHMENT_UNUSED) continue;
        p->info.color[i] = rn_mtl_format(p->att[k].format);
        p->samples = MAX(p->samples, (uint32_t)p->att[k].samples);
        if (a->resolveMode != VK_RESOLVE_MODE_NONE && a->resolveImageView)
            p->resolve[i] = dyn_att(ic, (RnImageView *)a->resolveImageView, VK_ATTACHMENT_LOAD_OP_DONT_CARE, VK_ATTACHMENT_STORE_OP_STORE, 0, NULL, cv);
    }
    const VkRenderingAttachmentInfo *da = ri->pDepthAttachment && ri->pDepthAttachment->imageView ? ri->pDepthAttachment : NULL;
    const VkRenderingAttachmentInfo *sa = ri->pStencilAttachment && ri->pStencilAttachment->imageView ? ri->pStencilAttachment : NULL;
    if (da && sa && da->imageView != sa->imageView) IDM_ONCE(2, "vkCmdBeginRendering: depth and stencil in two views: the depth view's is used\n");
    if (da || sa) {
        const VkRenderingAttachmentInfo *z = da ? da : sa;
        uint32_t k = dyn_att(ic, (RnImageView *)z->imageView, z->loadOp, z->storeOp, fl, NULL, cv);
        if (k != VK_ATTACHMENT_UNUSED) {
            p->depth = k; p->info.depth = rn_mtl_format(p->att[k].format);
            p->samples = MAX(p->samples, (uint32_t)p->att[k].samples);
            if (da) cv[k].depthStencil.depth = da->clearValue.depthStencil.depth;
            if (sa && (!da || sa->imageView == da->imageView)) {
                p->att[k].stencilLoadOp = fl & VK_RENDERING_RESUMING_BIT ? VK_ATTACHMENT_LOAD_OP_LOAD : sa->loadOp;
                p->att[k].stencilStoreOp = fl & VK_RENDERING_SUSPENDING_BIT ? VK_ATTACHMENT_STORE_OP_STORE : sa->storeOp;
                cv[k].depthStencil.stencil = sa->clearValue.depthStencil.stencil;
            }
        }
    }
    if (!p->samples) p->samples = 1;
    if (!f->w) {   // no attachments: the render area
        f->w = MAX((uint32_t)(ri->renderArea.offset.x + (int32_t)ri->renderArea.extent.width), 1u);
        f->h = MAX((uint32_t)(ri->renderArea.offset.y + (int32_t)ri->renderArea.extent.height), 1u);
    }
    f->layers = MAX(ri->layerCount, 1u);
    if (ri->viewMask) IDM_ONCE(2, "vkCmdBeginRendering: a view mask (multiview) left out\n");
    IDM_ONCE(2, "vkCmdBeginRendering used (first: %u colour targets%s, %ux%u)\n", p->ncolor, p->depth != VK_ATTACHMENT_UNUSED ? " and depth" : "", f->w, f->h);
    VkRenderPassBeginInfo bi = {.sType = VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO, .renderPass = (VkRenderPass)p,
        .framebuffer = (VkFramebuffer)f, .renderArea = ri->renderArea, .clearValueCount = p->natt, .pClearValues = cv};
    idm_CmdBeginRenderPass(cb, &bi, VK_SUBPASS_CONTENTS_INLINE);
}
void VKAPI_CALL idm_CmdEndRendering(VkCommandBuffer cb) { idm_CmdEndRenderPass(cb); }

// ---------------- draws ----------------
static struct { _Atomic uint64_t draws, no_enc, no_pipe, no_index; } st;
void idm_draw_stats(uint64_t out[7]) {
    out[0] = st.draws; out[1] = st.no_pipe; out[2] = st.no_enc; out[3] = st.no_index;
    out[4] = n_table_record; out[5] = n_table_submit; out[6] = n_table_over;
}
// the render state of a draw on the open pass (rn_draw.m's draw body, from the API's state); mesh: a mesh shader draw
// indirect: the GPU decides the draw's range (an indirect draw): its vertex reads are checked (vchk.m)
static id<MTL4ComputeCommandEncoder> blit_on(RnCmd *cmd);
// ---------------- IDM_WATCH: what the watched draws' storage buffers hold, and when it changes ----------------
// A host-visible buffer is read where the CPU sees it: when the draw is recorded, at vkQueueSubmit and once the GPU
// is done (or failed). Per buffer: its words, the largest, how many exceed 0xffff, and as a light list (a count in
// the low 8 bits of every 64th word): the largest count and how many lists are not empty; a hash shows a change.
typedef struct WatchStat { uint32_t words, maxw, big, maxc, lists; uint64_t hash; } WatchStat;
typedef struct WatchRec {
    void *cb; char pipe[20]; uint32_t binding; const uint32_t *p; uint32_t len; int shared; uint64_t size, off;
    WatchStat st[3]; bool submitted;
    RnBuffer *b; void *rb;   // a GPU-only buffer: copied into rb (shared) at the end of the command buffer
} WatchRec;
// the commands that write into a watched GPU-only range, per command buffer: copies (and, from a host-visible
// buffer, its words when recorded, at submit and after the GPU), fills, updates, dispatches that bind it writable
typedef struct WatchW { void *cb; char what[160]; const uint32_t *src; uint32_t len; WatchStat st[3]; bool submitted; } WatchW;
#define NWATCHW 512
static WatchW wwr[NWATCHW];
static uint32_t nwwr;
typedef struct WatchBuf { RnBuffer *b; uint64_t off, len; uint32_t binding; } WatchBuf;   // off: in the buffer (Vulkan's)
static WatchBuf wbuf[32];
static uint32_t nwbuf;
#define NWATCH 256
static WatchRec wrec[NWATCH];
static _Atomic uint32_t nwrec;
static pthread_mutex_t watch_mu = PTHREAD_MUTEX_INITIALIZER;
static bool watched(const char *name) {
    static char list[1024]; static int n = -1;
    if (n < 0) { const char *e = getenv("IDM_WATCH"); snprintf(list, sizeof list, ",%s,", e && *e ? e : ""); n = e && *e && idm_detail && !rn_m4;   // (its read-backs are Metal 3's)
                 if (e && *e && rn_m4) IDM_LOG("IDM_WATCH: not on Metal 4\n"); }
    if (!n || !name || !*name) return false;
    char key[80]; snprintf(key, sizeof key, ",%s,", name);
    return strstr(list, key) != NULL;
}
static void watch_stat(const uint32_t *p, uint32_t len, WatchStat *s) {
    memset(s, 0, sizeof *s);
    if (!p) return;
    uint32_t n = MIN(len, 4u << 20) / 4;
    uint64_t h = 0xcbf29ce484222325ull;
    s->words = n;
    for (uint32_t i = 0; i < n; i++) {
        uint32_t w = p[i];
        h = (h ^ w) * 0x100000001b3ull;
        if (w > s->maxw) s->maxw = w;
        if (w > 0xffff) s->big++;
        if (!(i & 63)) { uint32_t c = w & 255; if (c > s->maxc) s->maxc = c; if (c) s->lists++; }
    }
    s->hash = h;
}
static void watch_draw(IdmCmd *ic, IdmPipeline *ip) {
    RnPipeline *p = &ip->rn;
    const RnShaderInfo *si = p->stage[RN_FRAG];
    RnSet *set = ic->gfx_sets[0];
    if (!si || !set || !watched(p->name)) return;
    pthread_mutex_lock(&watch_mu);
    for (uint32_t i = 0; i < nwrec; i++) if (wrec[i].cb == ic->rn.mtl && !strcmp(wrec[i].pipe, p->name)) { pthread_mutex_unlock(&watch_mu); return; }   // once per command buffer
    const RnSetLayout *l = set->layout;
    for (uint32_t f = 0; f < si->nfield; f++) {
        const RnField *fl = &si->field[f];
        if (fl->set != 0 || (fl->kind != 'b' && fl->kind != 'B')) continue;
        uint32_t base = rn_slot_of(l, fl->binding, 0, set->nslot);
        if (base == UINT32_MAX) continue;
        const RnSlot *sl = &set->slot[base];
        if (sl->type != VK_DESCRIPTOR_TYPE_STORAGE_BUFFER && sl->type != VK_DESCRIPTOR_TYPE_STORAGE_BUFFER_DYNAMIC) continue;
        RnBuffer *b = sl->obj;
        uint32_t di = is_dynamic(sl->type) ? dyn_index(l, fl->binding, 0) : UINT32_MAX;
        uint64_t dyn = di < 16 ? ic->gfx_dyn[0][di] : 0;
        WatchRec *r = NULL;   // a free record (one whose command buffer is done), else a new one
        for (uint32_t i = 0; i < nwrec && !r; i++) if (!wrec[i].cb) r = &wrec[i];
        if (!r) { if (nwrec == NWATCH) { IDM_ONCE(1, "watch: all %d records in use\n", NWATCH); break; } r = &wrec[nwrec++]; }
        memset(r, 0, sizeof *r);
        r->cb = ic->rn.mtl; snprintf(r->pipe, sizeof r->pipe, "%s", p->name); r->binding = fl->binding;
        if (b && b->mtl) {
            id<MTLBuffer> __unsafe_unretained m = (__bridge id<MTLBuffer>)b->mtl;
            r->len = bound_range(sl, dyn); r->size = b->size; r->off = b->offset + sl->offset + dyn;
            r->shared = m.storageMode == MTLStorageModeShared ? 1 : m.storageMode == MTLStorageModePrivate ? 0 : 2;
            if (r->shared == 1 && r->off < m.length) { r->p = (const uint32_t *)((uint8_t *)m.contents + r->off); r->len = (uint32_t)MIN((uint64_t)r->len, m.length - r->off); }
            if (r->shared == 0) {
                r->b = b;
                bool known = false;
                for (uint32_t i = 0; i < nwbuf; i++) if (wbuf[i].b == b && wbuf[i].off == sl->offset + dyn) known = true;
                if (!known && nwbuf < 32) {
                    wbuf[nwbuf++] = (WatchBuf){b, sl->offset + dyn, r->len, fl->binding};
                    idm_log_detail("[kiln] watch: GPU-only range %u of buffer %p: binding %u, %u bytes at %llu (writers are logged from now on)\n",
                                   nwbuf, (void *)b, fl->binding, r->len, (unsigned long long)(sl->offset + dyn));
                }
            }
        } else r->shared = -1;
        if (r->shared != 0) r->b = NULL;
        watch_stat(r->p, r->len, &r->st[0]);
    }
    pthread_mutex_unlock(&watch_mu);
}
static int watch_hit(const RnBuffer *b, uint64_t off, uint64_t len) {   // the watched range [off, off + len) of b overlaps, or -1
    for (uint32_t i = 0; i < nwbuf; i++)
        if (wbuf[i].b == b && off < wbuf[i].off + wbuf[i].len && off + len > wbuf[i].off) return (int)i;
    return -1;
}
static void watch_writer(void *cb, const uint32_t *src, uint32_t len, const char *fmt, ...) __attribute__((format(printf, 4, 5)));
static void watch_writer(void *cb, const uint32_t *src, uint32_t len, const char *fmt, ...) {
    pthread_mutex_lock(&watch_mu);
    WatchW *w = NULL;
    for (uint32_t i = 0; i < nwwr && !w; i++) if (!wwr[i].cb) w = &wwr[i];
    if (!w && nwwr < NWATCHW) w = &wwr[nwwr++];
    if (w) {
        memset(w, 0, sizeof *w);
        w->cb = cb; w->src = src; w->len = len;
        va_list a; va_start(a, fmt); vsnprintf(w->what, sizeof w->what, fmt, a); va_end(a);
        watch_stat(src, len, &w->st[0]);
    } else IDM_ONCE(1, "watch: all %d writer records in use\n", NWATCHW);
    pthread_mutex_unlock(&watch_mu);
}
// vkCmdCopyBuffer into a watched range: the source as the CPU sees it (when host-visible)
static void watch_copy(IdmCmd *ic, RnBuffer *s, RnBuffer *d, uint32_t n, const VkBufferCopy *r) {
    if (!nwbuf || !d) return;
    for (uint32_t i = 0; i < n; i++) {
        int k = watch_hit(d, r[i].dstOffset, r[i].size);
        if (k < 0) continue;
        const uint32_t *src = NULL; const char *kind = "no buffer";
        if (s && s->mtl) {
            id<MTLBuffer> __unsafe_unretained m = (__bridge id<MTLBuffer>)s->mtl;
            kind = m.storageMode == MTLStorageModeShared ? "host-visible" : "GPU-only";
            if (m.storageMode == MTLStorageModeShared && s->offset + r[i].srcOffset + r[i].size <= m.length) src = (const uint32_t *)((uint8_t *)m.contents + s->offset + r[i].srcOffset);
        }
        watch_writer(ic->rn.mtl, src, (uint32_t)MIN(r[i].size, (VkDeviceSize)UINT32_MAX),
                     "vkCmdCopyBuffer %llu bytes from a %s buffer (%llu bytes, at %llu) to binding %u's range at +%lld",
                     (unsigned long long)r[i].size, kind, (unsigned long long)(s ? s->size : 0), (unsigned long long)r[i].srcOffset,
                     wbuf[k].binding, (long long)(r[i].dstOffset - wbuf[k].off));
    }
}
// a dispatch whose pipeline binds a watched range as a storage buffer it may write
static void watch_dispatch(IdmCmd *ic, IdmPipeline *ip) {
    if (!nwbuf) return;
    const RnShaderInfo *si = ip->rn.stage[RN_COMP];
    for (uint32_t f = 0; si && f < si->nfield; f++) {
        const RnField *fl = &si->field[f];
        if (fl->kind != 'B' || fl->set >= RN_SETS || !ic->comp_sets[fl->set]) continue;
        RnSet *set = ic->comp_sets[fl->set];
        uint32_t base = rn_slot_of(set->layout, fl->binding, 0, set->nslot);
        if (base == UINT32_MAX) continue;
        const RnSlot *sl = &set->slot[base];
        uint32_t di = is_dynamic(sl->type) ? dyn_index(set->layout, fl->binding, 0) : UINT32_MAX;
        uint64_t off = sl->offset + (di < 16 ? ic->comp_dyn[fl->set][di] : 0);
        RnBuffer *b = sl->obj;
        if (!b) continue;
        uint64_t len = sl->range == VK_WHOLE_SIZE ? b->size - MIN(off, b->size) : sl->range;
        int k = watch_hit(b, off, len);
        if (k >= 0) watch_writer(ic->rn.mtl, NULL, 0, "dispatch %s writes set %u binding %u: %llu bytes at +%lld of binding %u's range",
                                 ip->rn.name, fl->set, fl->binding, (unsigned long long)len, (long long)(off - wbuf[k].off), wbuf[k].binding);
    }
}
// at vkEndCommandBuffer: the watched GPU-only ranges its draws read, copied out after all its work
static void watch_end(IdmCmd *ic) {
    if (!nwrec || !ic->rn.mtl) return;
    pthread_mutex_lock(&watch_mu);
    for (uint32_t i = 0; i < nwrec; i++) {
        WatchRec *r = &wrec[i];
        if (r->cb != ic->rn.mtl || !r->b || !r->b->mtl || !r->len || r->rb) continue;
        id<MTLBuffer> rb = [dev() newBufferWithLength:r->len options:MTLResourceStorageModeShared];
        if (!rb) continue;
        id<MTL4ComputeCommandEncoder> e = blit_on(&ic->rn);
        [e copyFromBuffer:(__bridge id<MTLBuffer>)r->b->mtl sourceOffset:r->off toBuffer:rb destinationOffset:0 size:r->len];
        r->rb = (__bridge_retained void *)rb;
    }
    pthread_mutex_unlock(&watch_mu);
}
static void watch_line(const WatchRec *r, const char *when, const WatchStat *s) {
    idm_log_detail("[kiln] watch %s binding %u %s: %u words, largest %u, %u over 0xffff; as light lists: largest count %u, %u not empty; hash %016llx\n",
                   r->pipe, r->binding, when, s->words, s->maxw, s->big, s->maxc, s->lists, (unsigned long long)s->hash);
}
void idm_watch_submit(void *cb) {
    if (!nwrec) return;
    bool any = false;
    pthread_mutex_lock(&watch_mu);
    for (uint32_t i = 0; i < nwrec; i++) if (wrec[i].cb == cb && !wrec[i].submitted) { wrec[i].submitted = true; watch_stat(wrec[i].p, wrec[i].len, &wrec[i].st[1]); any = true; }
    for (uint32_t i = 0; i < nwwr; i++) if (wwr[i].cb == cb && !wwr[i].submitted) { wwr[i].submitted = true; watch_stat(wwr[i].src, wwr[i].len, &wwr[i].st[1]); any = true; }
    pthread_mutex_unlock(&watch_mu);
    if (!any) return;
    [RN_OBJ(id<MTLCommandBuffer>, cb) addCompletedHandler:^(id<MTLCommandBuffer> c) {
        pthread_mutex_lock(&watch_mu);
        static _Atomic int ncb;
        bool failed_cb = c.status == MTLCommandBufferStatusError;
        int seq = ++ncb;
        bool odd_cb = false;
        WatchStat gs[NWATCH]; bool has_gs[NWATCH] = {0};
        for (uint32_t i = 0; i < nwrec; i++) if (wrec[i].cb == (__bridge void *)c && wrec[i].rb) {
            id<MTLBuffer> rb = (__bridge_transfer id<MTLBuffer>)wrec[i].rb; wrec[i].rb = NULL;
            if (!failed_cb) { watch_stat((const uint32_t *)rb.contents, wrec[i].len, &gs[i]); has_gs[i] = true; if (gs[i].maxc >= 64 || gs[i].big) odd_cb = true; }
        }
        for (uint32_t i = 0; i < nwwr; i++) if (wwr[i].cb == (__bridge void *)c) {
            WatchW *w = &wwr[i];
            if (w->src) { watch_stat(w->src, w->len, &w->st[2]); if (w->st[0].hash != w->st[1].hash || w->st[1].hash != w->st[2].hash) odd_cb = true; }
        }
        bool say = seq <= 60 || failed_cb || odd_cb;
        for (uint32_t i = 0; i < nwwr; i++) if (wwr[i].cb == (__bridge void *)c) {
            WatchW *w = &wwr[i];
            if (say) {
                idm_log_detail("[kiln] watch writer (command buffer %d, %s): %s\n", seq, failed_cb ? "FAILED" : "done", w->what);
                if (w->src) for (int k = 0; k < 3; k++)
                    idm_log_detail("[kiln] watch writer (command buffer %d) source %s: %u words, largest %u, %u over 0xffff; as light lists: largest count %u, %u not empty; hash %016llx\n",
                                   seq, k == 0 ? "recorded" : k == 1 ? "at submit" : "after GPU", w->st[k].words, w->st[k].maxw, w->st[k].big, w->st[k].maxc, w->st[k].lists, (unsigned long long)w->st[k].hash);
            }
            w->cb = NULL;
        }
        for (uint32_t i = 0; i < nwrec; i++) {
            WatchRec *r = &wrec[i];
            if (r->cb != (__bridge void *)c) continue;
            if (has_gs[i] && say)
                idm_log_detail("[kiln] watch %s binding %u (command buffer %d) GPU copy at its end: %u words, largest %u, %u over 0xffff; as light lists: largest count %u, %u not empty; hash %016llx\n",
                               r->pipe, r->binding, seq, gs[i].words, gs[i].maxw, gs[i].big, gs[i].maxc, gs[i].lists, (unsigned long long)gs[i].hash);
            watch_stat(r->p, r->len, &r->st[2]);
            // logged: the first 40, and any whose command buffer failed, whose words changed between recording and
            // the GPU's end, or that look unlike a light list (a count of 64 or more, words over 0xffff)
            static _Atomic int nlogged;
            bool failed = c.status == MTLCommandBufferStatusError;
            bool odd = r->st[0].hash != r->st[1].hash || r->st[1].hash != r->st[2].hash || r->st[1].maxc >= 64 || r->st[1].big;
            if (!(nlogged < 40 || failed || odd || say) || nlogged >= 4000) { r->cb = NULL; continue; }
            nlogged++;
            idm_log_detail("[kiln] watch %s binding %u: %s, buffer %llu bytes, bound %u at %llu; command buffer %s\n", r->pipe, r->binding,
                           r->shared == 1 ? "host-visible" : r->shared == 0 ? "GPU-only (copied at the command buffer's end)" : r->shared < 0 ? "NO BUFFER" : "managed (not read)",
                           (unsigned long long)r->size, r->len, (unsigned long long)r->off, c.status == MTLCommandBufferStatusError ? "FAILED" : "done");
            if (r->p) { watch_line(r, "recorded", &r->st[0]); watch_line(r, "at submit", &r->st[1]); watch_line(r, "after GPU", &r->st[2]); }
            r->cb = NULL;
        }
        pthread_mutex_unlock(&watch_mu);
    }];
}
// A vertex shader's draw info (convert.cpp): {the draw's index in a multi-draw (gl_DrawID), 0, the GPU address of a
// count draw's count, 0 for none}. {0, 0, 0} for every other draw (draw_prepare).
static void draw_info(IdmCmd *ic, id<MTL4RenderCommandEncoder> __unsafe_unretained e, uint32_t index, uint64_t count_at) {
    uint32_t v[4] = {index, 0, (uint32_t)count_at, (uint32_t)(count_at >> 32)};
    (void)e; bind_bytes(ic, RN_VERT, v, sizeof v, IDM_DRAW_INFO_INDEX);
    ic->di_set = index || count_at;
}
static void draw_index(IdmCmd *ic, id<MTL4RenderCommandEncoder> __unsafe_unretained e, uint32_t i, bool first);   // (count draws' part)
static id<MTL4RenderCommandEncoder> draw_prepare(IdmCmd *ic, bool mesh, bool indirect) {
    RnCmd *cmd = &ic->rn;
    IdmPipeline *ip = ic->gfx;
    if (cmd->enc_kind != RN_ENC_RENDER) { st.no_enc++; IDM_ONCE(20, "draw outside a render pass skipped\n"); return nil; }
    if (!ip || !ip->rn.mtl) { st.no_pipe++; return nil; }
    if (ip->mesh != mesh) { st.no_pipe++; IDM_ONCE(8, "a %s draw with a %s pipeline skipped\n", mesh ? "mesh" : "vertex", ip->mesh ? "mesh" : "vertex"); return nil; }
    RnPipeline *p = &ip->rn;
    if (idm_skipped(p->name)) { IDM_ONCE(8, "IDM_SKIP: a draw of pipeline %s left out\n", p->name); return nil; }
    id<MTL4RenderCommandEncoder> __unsafe_unretained e = RN_OBJ(id<MTL4RenderCommandEncoder>, rn_render_enc(cmd));
    if (!e) return nil;
    __typeof__(cmd->rs) *rs = &cmd->rs;
    bool all = !rs->valid; rs->valid = true;
    if (all) { rs->ring = false; ic->ring_mesh = false; ic->arg_told_r = ic->arg_told_m = 0; ic->vb_dirty = 0xffff; }
    void *pso = p->mtl;
    int vc = mesh || !ip->nva ? 0 : idm_vtx_check();
    bool checked = vc == 2 || (vc == 1 && indirect);
    if (checked) { void *c = idm_vchk_pipeline(ip); if (c) pso = c; else checked = false; }
    if (all || rs->pipe != pso) {
        [e setRenderPipelineState:RN_OBJ(id<MTLRenderPipelineState>, pso)]; rs->pipe = pso;
        if (idm_detail) [e insertDebugSignpost:[NSString stringWithFormat:@"draw %s", p->name]];   // named if the GPU kills it
    }
    void *dss = ip->stencil && (ip->dyn & (IDM_DYN_CMP_MASK | IDM_DYN_WR_MASK))
        ? idm_pipeline_dss(ip, ip->dyn & IDM_DYN_CMP_MASK ? ic->cmp_mask : ip->cmp_mask, ip->dyn & IDM_DYN_WR_MASK ? ic->wr_mask : ip->wr_mask)
        : p->dss;
    if (all || rs->dss != dss) { [e setDepthStencilState:RN_OBJ(id<MTLDepthStencilState>, dss)]; rs->dss = dss; }
    uint32_t cull = ip->dyn & IDM_DYN_CULL ? ic->cull : (uint32_t)p->cull;
    bool ccw = ip->dyn & IDM_DYN_FRONT ? ic->ccw : p->ccw;
    uint32_t raster = cull | (uint32_t)ccw << 4 | (uint32_t)p->clip << 5 | (uint32_t)p->fill_lines << 6;
    if (all || rs->raster != raster) {
        [e setCullMode:(MTLCullMode)cull];
        [e setFrontFacingWinding:ccw ? MTLWindingCounterClockwise : MTLWindingClockwise];
        [e setDepthClipMode:p->clip ? MTLDepthClipModeClip : MTLDepthClipModeClamp];
        [e setTriangleFillMode:p->fill_lines ? MTLTriangleFillModeLines : MTLTriangleFillModeFill];
        rs->raster = raster;
    }
    const VkViewport *vp = ip->dyn & IDM_DYN_VIEWPORT ? &ic->vp : &ip->vp;
    if (all || memcmp(&ic->last_vp, vp, sizeof *vp)) {
        [e setViewport:(MTLViewport){vp->x, vp->y, vp->width, vp->height, vp->minDepth, vp->maxDepth}];
        ic->last_vp = *vp;
    }
    const VkRect2D *sr = ip->dyn & IDM_DYN_SCISSOR ? &ic->sc : &ip->sc;
    int64_t sx = MAX(sr->offset.x, 0), sy = MAX(sr->offset.y, 0);
    sx = MIN(sx, (int64_t)cmd->rt_w); sy = MIN(sy, (int64_t)cmd->rt_h);
    int64_t sw = MAX(MIN((int64_t)sr->extent.width + MIN(sr->offset.x, 0), (int64_t)cmd->rt_w - sx), 0);
    int64_t sh = MAX(MIN((int64_t)sr->extent.height + MIN(sr->offset.y, 0), (int64_t)cmd->rt_h - sy), 0);
    if (!sw || !sh) return nil;
    if (all || ic->last_sc.x != sx || ic->last_sc.y != sy || ic->last_sc.w != sw || ic->last_sc.h != sh) {
        [e setScissorRect:(MTLScissorRect){(NSUInteger)sx, (NSUInteger)sy, (NSUInteger)sw, (NSUInteger)sh}];
        ic->last_sc.x = (uint32_t)sx; ic->last_sc.y = (uint32_t)sy; ic->last_sc.w = (uint32_t)sw; ic->last_sc.h = (uint32_t)sh;
    }
    float bias[3] = {0, 0, 0};
    if (p->depth_bias) memcpy(bias, ip->dyn & IDM_DYN_BIAS ? ic->bias : ip->bias, sizeof bias);
    if (all || memcmp(ic->last_bias, bias, sizeof bias)) { [e setDepthBias:bias[0] slopeScale:bias[2] clamp:bias[1]]; memcpy(ic->last_bias, bias, sizeof bias); }
    uint32_t sref = ip->dyn & IDM_DYN_REF ? ic->sref : ip->sref;
    if (all || ic->last_sref != sref) { [e setStencilReferenceValue:sref]; ic->last_sref = sref; }
    if (p->blend_const) {
        const float *b = ip->dyn & IDM_DYN_BLEND ? ic->blend : p->blend;
        [e setBlendColorRed:b[0] green:b[1] blue:b[2] alpha:b[3]];
    }
    for (uint32_t m = mesh ? 0 : ic->vb_dirty; m; m &= m - 1) {
        int i = __builtin_ctz(m);
        RnBuffer *b = ic->vb[i].b;
        if (b && b->mtl) rn_bind_address(NULL, cmd->at, RN_VERT, RN_OBJ(id<MTLBuffer>, b->mtl).gpuAddress + b->offset + ic->vb[i].off, RN_VB_INDEX(i));
    }
    if (!mesh) ic->vb_dirty = 0;
    if (checked) {   // each binding's bound length, from where the draw reads it (vchk.m's idm_len)
        uint32_t len[16] = {0};
        for (uint32_t i = 0; i < 16; i++) {
            RnBuffer *b = ic->vb[i].b;
            if (!(ip->vb_used >> i & 1) || !b || !b->mtl) continue;
            uint64_t start = b->offset + ic->vb[i].off, ml = RN_OBJ(id<MTLBuffer>, b->mtl).length;
            uint64_t l = MIN(ml > start ? ml - start : 0, b->size > ic->vb[i].off ? b->size - ic->vb[i].off : 0);
            len[i] = (uint32_t)MIN(l, 0xffffffffull);
        }
        bind_bytes(ic, RN_VERT, len, sizeof len, ip->vchk_len_index);
    }
    if (!mesh && (all || ic->di_set)) {   // the draw info: none (draw_info)
        if (ip->vb_used >> (30 - IDM_DRAW_INFO_INDEX) & 1)
            IDM_ONCE(4, "pipeline %s: vertex binding %d shares the draw info's buffer index %d\n", p->name, 30 - IDM_DRAW_INFO_INDEX, IDM_DRAW_INFO_INDEX);
        draw_info(ic, e, 0, 0);
    }
    if (ip->zero_slot >= 0) {   // inputs with no attribute read zeros (pipeline.m); a binding there is set again later
        static const float zero[4];
        bind_bytes(ic, RN_VERT, zero, sizeof zero, ip->zero_slot);
        int b = 30 - ip->zero_slot;   // RN_VB_INDEX's binding
        if (b >= 0 && b < 16) ic->vb_dirty |= 1u << b;   // (vb[16])
    }
    Uses u = {0};
    MTLRenderStages stages = mesh ? MTLRenderStageObject | MTLRenderStageMesh | MTLRenderStageFragment : MTLRenderStageVertex | MTLRenderStageFragment;
    if (p->stage[RN_VERT]) bind_sets(ic, e, cmd->at, p->stage[RN_VERT], RN_VERT, ic->gfx_sets, ic->gfx_dyn, &u);
    if (ip->task) bind_sets(ic, e, cmd->at, ip->task, IDM_TASK, ic->gfx_sets, ic->gfx_dyn, &u);
    if (ip->mesh_si) bind_sets(ic, e, cmd->at, ip->mesh_si, IDM_MESH, ic->gfx_sets, ic->gfx_dyn, &u);
    if (p->stage[RN_FRAG]) bind_sets(ic, e, cmd->at, p->stage[RN_FRAG], RN_FRAG, ic->gfx_sets, ic->gfx_dyn, &u);
    (void)u; (void)stages;   // (Metal 4: everything is resident; nothing to declare)
    if (mesh) ic->ring_mesh = true; else rs->ring = true;
    arg_declare(e, false, stages, mesh ? &ic->arg_told_m : &ic->arg_told_r);
    {   // push constants: one copy for every stage that reads them
        const RnShaderInfo *ps[4] = {p->stage[RN_VERT], ip->task, ip->mesh_si, p->stage[RN_FRAG]};
        const int pst[4] = {RN_VERT, IDM_TASK, IDM_MESH, RN_FRAG};
        uint64_t at = 0;
        for (int k = 0; k < 4; k++) {
            if (!ps[k] || ps[k]->push_index < 0) continue;
            if (!at) at = cmd_bytes(ic, ic->push, sizeof ic->push);
            rn_bind_address(NULL, cmd->at, pst[k], at, (uint32_t)ps[k]->push_index);
        }
    }
    st.draws++;
    idm_prof_name(cmd, p->name);
    idm_hw_work(cmd->mtl, p->name, false);
    if (idm_dump_capturing()) {
        idm_dump_note(ic, p->name);
        const RnShaderInfo *stages[2] = {mesh ? ip->mesh_si : p->stage[RN_VERT], p->stage[RN_FRAG]};
        idm_dump_sets(p->name, stages, ic->gfx_sets);
    }
    if (idm_detail) watch_draw(ic, ip);
    if (idm_strict() & 4) [e barrierAfterEncoderStages:MTLStageVertex | MTLStageFragment beforeEncoderStages:MTLStageVertex | MTLStageFragment
                                     visibilityOptions:MTL4VisibilityOptionDevice];
    return e;
}
static bool index_buffer(IdmCmd *ic, id<MTLBuffer> __unsafe_unretained *b, uint64_t *off) {
    if (!ic->ib || !ic->ib->mtl) { st.no_index++; return false; }
    *b = RN_OBJ(id<MTLBuffer>, ic->ib->mtl); *off = ic->ib->offset + ic->ib_off;
    return true;
}
void VKAPI_CALL idm_CmdDraw(VkCommandBuffer cb, uint32_t vc, uint32_t inst, uint32_t first, uint32_t first_inst) {
    VKCMD(cb);
    if (!vc || !inst) return;
    @autoreleasepool {
        id<MTL4RenderCommandEncoder> e = draw_prepare(ic, false, false);
        if (e && idm_drawlog_active) idm_drawlog_draw(ic, 'D', vc, inst, first, 0, first_inst);
        if (e) [e drawPrimitives:(MTLPrimitiveType)ic->gfx->rn.prim vertexStart:first vertexCount:vc instanceCount:inst baseInstance:first_inst];
    }
}
void VKAPI_CALL idm_CmdDrawIndexed(VkCommandBuffer cb, uint32_t count, uint32_t inst, uint32_t first, int32_t vo, uint32_t first_inst) {
    VKCMD(cb);
    if (!count || !inst) return;
    @autoreleasepool {
        id<MTLBuffer> __unsafe_unretained ib; uint64_t off;
        if (!index_buffer(ic, &ib, &off)) return;
        id<MTL4RenderCommandEncoder> e = draw_prepare(ic, false, false);
        if (!e) return;
        if (idm_drawlog_active) idm_drawlog_draw(ic, 'I', count, inst, first, vo, first_inst);
        uint32_t isz = ic->ib32 ? 4 : 2;
        uint64_t start = off + (uint64_t)first * isz;
        [e drawIndexedPrimitives:(MTLPrimitiveType)ic->gfx->rn.prim indexCount:count indexType:ic->ib32 ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16
                     indexBuffer:ib.gpuAddress + start indexBufferLength:ib.length > start ? ib.length - start : 0 instanceCount:inst baseVertex:vo baseInstance:first_inst];
    }
}
void VKAPI_CALL idm_CmdDrawIndirect(VkCommandBuffer cb, VkBuffer buf, VkDeviceSize off, uint32_t n, uint32_t stride) {
    VKCMD(cb);
    if (idm_drawlog_active) idm_drawlog_note(ic, "DrawIndirect %s buf=%p+%llu n=%u", ic->gfx ? ic->gfx->rn.name : "-", (void *)buf, (unsigned long long)off, n);
    RnBuffer *b = (RnBuffer *)buf;
    if (!n || !b || !b->mtl) return;
    @autoreleasepool {
        id<MTL4RenderCommandEncoder> e = draw_prepare(ic, false, true);
        if (!e) return;
        id<MTLBuffer> m = RN_OBJ(id<MTLBuffer>, b->mtl);
        for (uint32_t i = 0; i < n; i++) {
            if (i) draw_index(ic, e, i, i == 1);
            [e drawPrimitives:(MTLPrimitiveType)ic->gfx->rn.prim indirectBuffer:m.gpuAddress + b->offset + off + (uint64_t)i * stride];
        }
    }
}
// IDM_LOG=1: the vertex bindings of indexed indirect draws (DOOM Eternal's menu read past a 192-byte vertex buffer under
// Metal's shader validation, 2026-12-09): each binding the pipeline declares, with the game's buffer size, the Metal
// buffer's length and the offsets. A binding with no buffer, no Metal buffer, or a Metal buffer shorter than where the
// draw starts reading or than the game's buffer is always logged (up to 200); others once per pipeline and buffers (up to 300).
static void vb_log(IdmCmd *ic, RnBuffer *ind, VkDeviceSize off, uint32_t n, uint32_t stride, id<MTLBuffer> ib, uint64_t ioff) {
    IdmPipeline *ip = ic->gfx;
    if (!ip) return;
    static _Atomic int bad_lines, ok_lines;
    static uint64_t seen[512]; static _Atomic uint32_t nseen; static os_unfair_lock mu = OS_UNFAIR_LOCK_INIT;
    char buf[1800]; int len = 0; bool bad = false; uint64_t key = 1469598103934665603ull;
    for (const char *c = ip->rn.name; *c; c++) key = (key ^ (uint8_t)*c) * 1099511628211ull;
    for (uint32_t i = 0; i < 16; i++) {
        if (!(ip->vb_used >> i & 1)) continue;
        RnBuffer *b = ic->vb[i].b; id<MTLBuffer> m = b && b->mtl ? RN_OBJ(id<MTLBuffer>, b->mtl) : nil;
        uint64_t start = (b ? b->offset : 0) + ic->vb[i].off;
        bool short_ = m && (m.length < start + MAX(ip->vb_stride[i], 1u) || (b && m.length < b->offset + b->size));
        if (!b || !m || short_) bad = true;
        key = (key ^ (uint64_t)(uintptr_t)b) * 1099511628211ull;
        if (len < (int)sizeof buf - 200)
            len += snprintf(buf + len, sizeof buf - len, " | b%u: vk %p size %llu, metal %p length %lu (%s), at %llu (buffer offset %llu + bind %llu), stride %u%s%s",
                            i, (void *)b, b ? (unsigned long long)b->size : 0ull, (__bridge void *)m, m ? (unsigned long)m.length : 0ul,
                            !b ? "NO BUFFER" : !m ? "NO METAL BUFFER" : b->placed ? "placed" : b->mem ? "in shared memory" : "own",
                            (unsigned long long)start, b ? (unsigned long long)b->offset : 0ull, (unsigned long long)ic->vb[i].off,
                            ip->vb_stride[i], ip->vb_inst[i] ? " per instance" : "", short_ ? " SHORT" : "");
    }
    if (!bad) {
        bool fresh = true;
        os_unfair_lock_lock(&mu);
        for (uint32_t k = 0; k < nseen && k < 512; k++) if (seen[k] == key) { fresh = false; break; }
        if (fresh && nseen < 512) seen[nseen++] = key;
        os_unfair_lock_unlock(&mu);
        if (!fresh || ok_lines++ >= 300) return;
    } else if (bad_lines++ >= 200) return;
    id<MTLBuffer> im = RN_OBJ(id<MTLBuffer>, ind->mtl);
    idm_log_detail("[kiln] vertex bindings%s: indexed indirect draw x%u (stride %u) of pipeline %s (vertex shader %016llx); index buffer %p length %lu at %llu (%s); "
                   "indirect buffer length %lu at %llu (%s)%s\n", bad ? " WRONG" : "", n, stride, ip->rn.name,
                   ip->rn.stage[RN_VERT] ? (unsigned long long)ip->rn.stage[RN_VERT]->hash : 0ull, (__bridge void *)ib, (unsigned long)ib.length,
                   (unsigned long long)ioff, ic->ib32 ? "32-bit" : "16-bit", (unsigned long)im.length, (unsigned long long)(ind->offset + off),
                   im.storageMode == MTLStorageModeShared ? "CPU-visible" : "GPU-only", len ? buf : " | no vertex bindings declared");
}
// IDM_LOG=1: the indirect arguments of an indexed indirect draw, and the indices they point at, read back once the GPU
// is done (DOOM Eternal's menu: are the counts the game's own, or wrong?). Every such draw (up to 4 per command buffer)
// until 40 that draw something are logged; those with 0 indices are only counted (a line every 100 draws read back).
static _Atomic uint32_t rb_total, rb_zero, rb_logged;   // draws read back, with 0 indices, logged (with indices)
static void rb_note(IdmCmd *ic, RnBuffer *ind, uint64_t off, id<MTLBuffer> ib, uint64_t ioff) {
    IdmPipeline *ip = ic->gfx;
    if (!ip || ic->nrb >= 4 || rn_m4) return;
    if (rb_logged >= 40 || rb_total >= 20000) return;   // every draw until 40 with indices are logged
    IdmRb *r = &ic->rb[ic->nrb++];
    memset(r, 0, sizeof *r);
    r->ind = ind->mtl; r->ind_at = ind->offset + off;
    r->ib = (__bridge void *)ib; r->ib_at = ioff; r->ib_len = ib.length; r->ib32 = ic->ib32;
    for (uint32_t i = 0; i < 16; i++) {
        if (!(ip->vb_used >> i & 1)) continue;
        RnBuffer *b = ic->vb[i].b;
        if (b && b->mtl) r->vb_len = (uint32_t)MIN(RN_OBJ(id<MTLBuffer>, b->mtl).length - MIN(RN_OBJ(id<MTLBuffer>, b->mtl).length, b->offset + ic->vb[i].off), 0xffffffffull);
        r->vb_stride = ip->vb_stride[i];
        break;   // the first binding
    }
    snprintf(r->pipe, sizeof r->pipe, "%.16s", ip->rn.name);
    r->vs = ip->rn.stage[RN_VERT] ? ip->rn.stage[RN_VERT]->hash : 0;
}
// the arguments as the draw used them: copied when its render pass ends (nothing inside a pass rewrites them; the game
// may reset them later in the same command buffer, as DOOM Eternal's culling does)
static void rb_pass_snap(IdmCmd *ic, id<MTLCommandBuffer> cb) {
    id<MTLBlitCommandEncoder> bl = nil;
    for (uint32_t i = 0; i < ic->nrb; i++) {
        IdmRb *r = &ic->rb[i];
        if (r->pass_buf || !r->ind || r->ind_at % 4) continue;
        id<MTLBuffer> o = [dev() newBufferWithLength:32 options:MTLResourceStorageModeShared];
        if (!o) continue;
        if (!bl) { bl = [cb blitCommandEncoder]; if (!bl) return; bl.label = @"kiln readback (pass end)"; }
        [bl copyFromBuffer:(__bridge id<MTLBuffer>)r->ind sourceOffset:r->ind_at toBuffer:o destinationOffset:0 size:20];
        r->pass_buf = (void *)CFBridgingRetain(o);
    }
    [bl endEncoding];
}
static void rb_encode(IdmCmd *ic, id<MTLCommandBuffer> cb) {
    uint32_t n = ic->nrb; ic->nrb = 0;
    if (!n || !cb) return;
    struct { IdmRb r[4]; } rbs; memcpy(rbs.r, ic->rb, sizeof rbs.r);
    IdmRb *rb = rbs.r;
    id<MTLBuffer> args = [dev() newBufferWithLength:n * 32 options:MTLResourceStorageModeShared];
    id<MTLBlitCommandEncoder> bl = args ? [cb blitCommandEncoder] : nil;
    if (!bl) return;
    bl.label = @"kiln readback";
    NSMutableArray *ibs = [NSMutableArray array];
    for (uint32_t i = 0; i < n; i++) {
        if (rb[i].ind_at % 4) { memset(&rb[i], 0, sizeof rb[i]); [ibs addObject:NSNull.null]; continue; }
        [bl copyFromBuffer:(__bridge id<MTLBuffer>)rb[i].ind sourceOffset:rb[i].ind_at toBuffer:args destinationOffset:i * 32 size:20];
        [ibs addObject:(__bridge id<MTLBuffer>)rb[i].ib];
    }
    [bl endEncoding];
    [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
        const IdmRb *rb = rbs.r;
        if (done.status != MTLCommandBufferStatusCompleted) {
            idm_log_detail("[kiln] indirect readback: lost (its command buffer failed)\n");
            for (uint32_t i = 0; i < n; i++) if (rb[i].pass_buf) CFRelease(rb[i].pass_buf);
            return;
        }
        const uint32_t *a = args.contents;
        // the arguments the draw used: the render pass's copy when there is one
        struct { const uint32_t *u[4]; } drawn = {{0}};
        for (uint32_t i = 0; i < n; i++) drawn.u[i] = rb[i].pass_buf ? (const uint32_t *)((__bridge id<MTLBuffer>)rb[i].pass_buf).contents : &a[i * 8];
        id<MTLCommandBuffer> c2 = [done.commandQueue commandBuffer];
        id<MTLBuffer> idx = [dev() newBufferWithLength:n * 256 options:MTLResourceStorageModeShared];
        id<MTLBlitCommandEncoder> b2 = c2 && idx ? [c2 blitCommandEncoder] : nil;
        struct { uint64_t at4[4], len[4]; } w = {{0}, {0}}; uint64_t *at4 = w.at4, *len = w.len;
        for (uint32_t i = 0; i < n; i++) {
            if (!rb[i].ind) continue;
            uint32_t t = ++rb_total; if (!drawn.u[i][0]) rb_zero++;
            if (t % 100 == 0) idm_log_detail("[kiln] indirect readback: %u draws read back, %u with 0 indices, %u with indices logged\n", t, (unsigned)rb_zero, (unsigned)rb_logged);
        }
        for (uint32_t i = 0; b2 && i < n; i++) {
            if (!rb[i].ind || !drawn.u[i][0]) continue;
            uint64_t at = rb[i].ib_at + (uint64_t)drawn.u[i][2] * (rb[i].ib32 ? 4 : 2);
            at4[i] = at & ~3ull;
            if (at4[i] >= rb[i].ib_len) continue;
            len[i] = MIN(256ull, (rb[i].ib_len - at4[i]) & ~3ull);
            if (len[i]) [b2 copyFromBuffer:ibs[i] sourceOffset:at4[i] toBuffer:idx destinationOffset:i * 256 size:len[i]];
        }
        [b2 endEncoding];
        [c2 addCompletedHandler:^(id<MTLCommandBuffer> d2) {
            const IdmRb *rb = rbs.r; const uint64_t *at4 = w.at4, *len = w.len;
            bool ok = d2.status == MTLCommandBufferStatusCompleted;
            for (uint32_t i = 0; i < n; i++) {
                if (!rb[i].ind || !drawn.u[i][0] || rb_logged++ >= 40) continue;
                const uint32_t *v = drawn.u[i], *e = &a[i * 8]; int32_t voff = (int32_t)v[3];
                uint32_t isz = rb[i].ib32 ? 4 : 2;
                uint64_t at = rb[i].ib_at + (uint64_t)v[2] * isz;
                uint32_t verts = rb[i].vb_stride ? rb[i].vb_len / rb[i].vb_stride : 0;
                char s32[400] = "", s16[400] = ""; int l32 = 0, l16 = 0; uint64_t hi32 = 0, hi16 = 0;
                const uint8_t *p = ok && len[i] ? (const uint8_t *)idx.contents + i * 256 + (at - at4[i]) : NULL;
                uint64_t have = p ? len[i] - (at - at4[i]) : 0;
                for (uint32_t k = 0; p && k < 24 && (k + 1) * 4 <= have && k < v[0]; k++) {
                    uint32_t x; memcpy(&x, p + k * 4, 4); hi32 = MAX(hi32, x);
                    l32 += snprintf(s32 + l32, sizeof s32 - l32, " %u", x);
                }
                for (uint32_t k = 0; p && k < 24 && (k + 1) * 2 <= have && k < v[0]; k++) {
                    uint16_t x; memcpy(&x, p + k * 2, 2); hi16 = MAX(hi16, x);
                    l16 += snprintf(s16 + l16, sizeof s16 - l16, " %u", x);
                }
                idm_log_detail("[kiln] indirect readback: pipeline %s (vertex shader %016llx): indexCount %u instanceCount %u firstIndex %u "
                               "vertexOffset %d firstInstance %u (%s; at the end of its command buffer: %u %u %u %d %u); %s indices from byte %llu of %llu; "
                               "vertex buffer %u bytes = %u vertices (stride %u); first indices read as 32-bit:%s (highest %llu)%s; "
                               "as 16-bit:%s (highest %llu)%s\n",
                               rb[i].pipe, (unsigned long long)rb[i].vs, v[0], v[1], v[2], voff, v[4],
                               rb[i].pass_buf ? "as the draw used them, at the end of its render pass" : "NO render pass copy: these are the command buffer's end",
                               e[0], e[1], e[2], (int32_t)e[3], e[4], rb[i].ib32 ? "32-bit" : "16-bit",
                               (unsigned long long)at, (unsigned long long)rb[i].ib_len, rb[i].vb_len, verts, rb[i].vb_stride,
                               l32 ? s32 : " (none read)", (unsigned long long)hi32, (int64_t)hi32 + voff >= verts && l32 ? " PAST THE VERTEX BUFFER" : "",
                               l16 ? s16 : " (none read)", (unsigned long long)hi16, (int64_t)hi16 + voff >= verts && l16 ? " past the vertex buffer" : "");
            }
            for (uint32_t i = 0; i < n; i++) if (rb[i].pass_buf) CFRelease(rb[i].pass_buf);
        }];
        [c2 commit];
    }];
}
void VKAPI_CALL idm_CmdDrawIndexedIndirect(VkCommandBuffer cb, VkBuffer buf, VkDeviceSize off, uint32_t n, uint32_t stride) {
    VKCMD(cb);
    if (idm_drawlog_active) idm_drawlog_note(ic, "DrawIndexedIndirect %s buf=%p+%llu n=%u", ic->gfx ? ic->gfx->rn.name : "-", (void *)buf, (unsigned long long)off, n);
    RnBuffer *b = (RnBuffer *)buf;
    if (!n || !b || !b->mtl) return;
    @autoreleasepool {
        id<MTLBuffer> __unsafe_unretained ib; uint64_t ioff;
        if (!index_buffer(ic, &ib, &ioff)) return;
        id<MTL4RenderCommandEncoder> e = draw_prepare(ic, false, true);
        if (!e) return;
        id<MTLBuffer> m = RN_OBJ(id<MTLBuffer>, b->mtl);
        if (idm_detail) { vb_log(ic, b, off, n, stride, ib, ioff); rb_note(ic, b, off, ib, ioff); }
        for (uint32_t i = 0; i < n; i++) {
            if (i) draw_index(ic, e, i, i == 1);
            [e drawIndexedPrimitives:(MTLPrimitiveType)ic->gfx->rn.prim indexType:ic->ib32 ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16
                         indexBuffer:ib.gpuAddress + ioff indexBufferLength:ib.length > ioff ? ib.length - ioff : 0
                      indirectBuffer:m.gpuAddress + b->offset + off + (uint64_t)i * stride];
        }
    }
}

// ---------------- draws with a count from a buffer (VK_KHR_draw_indirect_count) ----------------
// Metal has none. Before each, a small GPU step writes the draws below the count into an indirect command buffer and
// the render encoder runs that range (one call: the CPU no longer makes up to max draws; 250 count draws of 1,600
// records: 2 ms of CPU, 9 ms of GPU with the splits). A pipeline whose vertex shader reads gl_DrawID cannot (an
// inherited buffer cannot change per command): the step writes a copy of the records with those at or past the count
// zeroed (0 instances: Metal skips such a draw at almost no cost) and every record of the copy is drawn, each told its
// index (draw_ids). The step cannot run inside a render pass: an open pass is split around it
// (every attachment stored, then loaded again; render encoders give their store actions at their end once count draws
// appear: rn_render_enc). 240 splits of a 1080p pass of 5 targets take 4 ms of GPU time, the draws of stale records
// 16-38 ms per 400,000 (measured). Where a pass cannot be split (opened before the first
// count draw), the records are drawn from the engine's buffer and each vertex shader drops a draw at or past the
// count (convert.cpp).
static id<MTLBuffer> draw_ids(void) {   // {i, 0, 0, 0} for i below 65536: a draw's info at an offset (draw_info's form)
    static id<MTLBuffer> b; static dispatch_once_t once;
    dispatch_once(&once, ^{
        b = [dev() newBufferWithLength:65536 * 16 options:MTLResourceStorageModeShared];
        uint32_t *v = b.contents; memset(v, 0, 65536 * 16);
        for (uint32_t i = 0; i < 65536; i++) v[i * 4] = i;
        rn_resident((__bridge void *)b, true); rn_resident_commit();   // (Metal 4: bound by address)
    });
    return b;
}
static void draw_index(IdmCmd *ic, id<MTL4RenderCommandEncoder> __unsafe_unretained e, uint32_t i, bool first) {
    if (i >= 65536) { draw_info(ic, e, i, 0); return; }
    (void)e; (void)first; rn_bind_address(NULL, ic->rn.at, RN_VERT, draw_ids().gpuAddress + (uint64_t)i * 16, IDM_DRAW_INFO_INDEX);
    ic->di_set = true;
}
// the kernel's parameters (CP in its source)
typedef struct { uint64_t src, cnt, dst, ib, range; uint32_t max, stride, words, mode, base, prim, ib32, pad; uint64_t stats; uint32_t guard, pad2; uint64_t tally; } CountP;
// (After DOOM The Dark Ages Recomp's indirect draw guard, rn_draw.m, MIT; its limits): the GPU writes these
// records (particles, GPU-driven surfaces), and a garbage one asks for millions of indices or an offset far outside
// the buffers: the fetch faults, the command buffer dies and, repeated, the GPU. The kernel that copies or encodes the
// records leaves such a record out and counts it. Off unless IDM_DRAW_GUARD=1 since its first use: its rule took real draws
// of Indiana Jones and the Great Circle for garbage (16.9 million records in 3 minutes: grass and trees were gone).
static id<MTLBuffer> guard_stats;   // shared: [0] records left out so far
static bool draw_guard_on(void) {
    static int on = -1; static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *dg = getenv("IDM_DRAW_GUARD"); on = dg && !strcmp(dg, "1");
        IDM_LOG("draw record guard: %s (IDM_DRAW_GUARD=1 for it)\n", on ? "on" : "off");
        if (!on) return;
        guard_stats = [dev() newBufferWithLength:16 options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked];
        if (!guard_stats) { on = 0; return; }
        memset(guard_stats.contents, 0, 16);
        rn_resident((__bridge void *)guard_stats, true); rn_resident_commit();
    });
    return on > 0;
}
uint32_t idm_draw_guard_dropped(void) { return guard_stats ? *(const uint32_t *)guard_stats.contents : 0; }
// What the game's GPU-driven draws (the count draws Kiln writes itself) ask for, for the log: draws, and
// triangles (indices or vertices times instances, / 3), each as two 32-bit words (low, carry). On an M4 the min/max
// samplers average, which hides objects that are in view; with them done in the shaders those objects are drawn: this
// says how much more the GPU is asked to draw. Count draws checked in the vertex shaders and plain indirect draws are
// not in it. Off unless IDM_DRAW_TALLY=1.
static id<MTLBuffer> tally_buf;
static bool draw_tally_on(void) {
    static int on = -1; static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *t = getenv("IDM_DRAW_TALLY"); on = t && !strcmp(t, "1");
        if (!on) return;
        tally_buf = [dev() newBufferWithLength:16 options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked];
        if (!tally_buf) { on = 0; return; }
        memset(tally_buf.contents, 0, 16);
        rn_resident((__bridge void *)tally_buf, true); rn_resident_commit();
    });
    return on > 0;
}
// draws and triangles so far (0, 0 when off)
void idm_draw_tally(uint64_t out[2]) {
    out[0] = out[1] = 0;
    if (!tally_buf) return;
    const volatile uint32_t *t = tally_buf.contents;
    out[0] = ((uint64_t)t[1] << 32) | t[0]; out[1] = ((uint64_t)t[3] << 32) | t[2];
}
static id<MTLComputePipelineState> count_pso(void) {
    static id<MTLComputePipelineState> p; static dispatch_once_t once;
    dispatch_once(&once, ^{
        // mode 0: a copy of the records, those at or past the count zeroed. mode 1: the draws below the count written
        // into the indirect command buffer from base, and its range {base, count} (the render encoder runs that range)
        NSString *src = @"#include <metal_stdlib>\nusing namespace metal;\n"
            "struct CP { ulong src, cnt, dst, ib, range; uint max, stride, words, mode, base, prim, ib32, pad; ulong stats; uint guard, pad2; ulong tally; };\n"
            "struct IC { command_buffer cmds; };\n"
            // a record no draw of the game's can mean (words 5: indices, instances, first index, vertex offset, first instance; 4: without the offset)
            "static bool absurd(constant CP& p, device const uint* a) {\n"
            "    if (p.guard == 0u || a[0] == 0u || a[1] == 0u) return false;\n"
            "    bool bad = a[0] > (1u << 24) || a[1] > (1u << 20) || a[2] > (3u << 30);\n"
            "    if (p.words == 4u) bad = bad || a[3] > (1u << 24);\n"
            "    else bad = bad || int(a[3]) > (1 << 28) || int(a[3]) < -(1 << 28) || a[4] > (1u << 24);\n"
            "    if (bad) atomic_fetch_add_explicit(reinterpret_cast<device atomic_uint*>(p.stats), 1u, memory_order_relaxed);\n"
            "    return bad;\n"
            "}\n"
            "static void add64(device atomic_uint* t, uint v) {\n"
            "    uint old = atomic_fetch_add_explicit(&t[0], v, memory_order_relaxed);\n"
            "    if (old + v < old) atomic_fetch_add_explicit(&t[1], 1u, memory_order_relaxed);\n"
            "}\n"
            "static void tally(constant CP& p, uint i, uint n, device const uint* a) {\n"
            "    device atomic_uint* t = reinterpret_cast<device atomic_uint*>(p.tally);\n"
            "    if (i == 0u && n != 0u) add64(t, n);\n"
            "    if (i < n) { ulong tri = (ulong(a[0]) * ulong(a[1])) / 3ul; if (tri != 0ul) add64(t + 2, uint(min(tri, 0xffffffful))); }\n"
            "}\n"
            "kernel void count_step(constant CP& p [[buffer(0)]], device const IC& ic [[buffer(1)]], uint i [[thread_position_in_grid]]) {\n"
            "    uint n = min(*reinterpret_cast<device const uint*>(p.cnt), p.max);\n"
            "    if (p.tally != 0ul) tally(p, i, n, reinterpret_cast<device const uint*>(p.src + ulong(min(i, max(n, 1u) - 1u)) * ulong(p.stride)));\n"
            "    if (p.mode == 0u) {\n"
            "        if (i >= p.max) return;\n"
            "        device uint* d = reinterpret_cast<device uint*>(p.dst) + i * p.words;\n"
            "        if (i < n) { device const uint* s = reinterpret_cast<device const uint*>(p.src + ulong(i) * ulong(p.stride));\n"
            "                     bool bad = absurd(p, s);\n"
            "                     for (uint w = 0; w < p.words; w++) d[w] = bad ? 0u : s[w]; }\n"
            "        else for (uint w = 0; w < p.words; w++) d[w] = 0u;\n"
            "        return;\n"
            "    }\n"
            "    if (i == 0u) { device uint* r = reinterpret_cast<device uint*>(p.range); r[0] = p.base; r[1] = n; }\n"
            "    if (i >= p.max) return;\n"
            "    render_command c(ic.cmds, p.base + i);\n"
            "    if (i >= n) { if (p.pad != 0u) c.reset(); return; }\n"
            "    device const uint* a = reinterpret_cast<device const uint*>(p.src + ulong(i) * ulong(p.stride));\n"
            "    if (absurd(p, a)) { c.reset(); return; }\n"
            "    primitive_type pt = primitive_type(p.prim);\n"
            "    if (p.words == 4u) c.draw_primitives(pt, a[2], a[0], a[1], a[3]);\n"
            "    else if (p.ib32 != 0u) c.draw_indexed_primitives(pt, a[0], reinterpret_cast<device const uint*>(p.ib) + a[2], a[1], a[3], a[4]);\n"
            "    else c.draw_indexed_primitives(pt, a[0], reinterpret_cast<device const ushort*>(p.ib) + a[2], a[1], a[3], a[4]);\n"
            "}\n";
        NSError *err = nil;
        id<MTLLibrary> lib = [dev() newLibraryWithSource:src options:nil error:&err];
        id<MTLFunction> f = [lib newFunctionWithName:@"count_step"];
        p = f ? [dev() newComputePipelineStateWithFunction:f error:&err] : nil;
        if (!p) IDM_LOG("count draws: the kernel failed: %s\n", err.localizedDescription.UTF8String ?: "?");
    });
    return p;
}
// The indirect command buffer the count draws' draws are written into: a ring of ICB_N commands (pipeline and buffers
// inherited from the render encoder), each count draw taking max of them; a region comes round again after ICB_N
// (about 10 of the game's frames)
// Metal keeps 696 bytes for each command (its size property says one), so the 4,194,304
// commands held until now cost 2.8 GB of GPU memory and 2.5 GB of the process's footprint, most of it never used. Now
// 1,048,576 (IDM_ICB_N=<commands>, 65,536 to 4,194,304), and the ring knows what is in flight: each recording's
// commands are held until its Metal command buffer has finished (or the recording is dropped), and a count draw that
// finds no room goes from a zeroed copy of its records, the way of a count draw too large for the ring. A region is
// never given out again while a command buffer may still read it (before, it came round after ICB_N whatever ran).
#define ICB_N_MAX (4u << 20)
static uint32_t icb_cap(void) {
    static uint32_t n;
    if (!n) { const char *e = getenv("IDM_ICB_N"); uint64_t v = e && *e ? strtoull(e, NULL, 0) : 1u << 20;
              v = (v + 65535) & ~65535ull; n = (uint32_t)(v < 65536 ? 65536 : v > ICB_N_MAX ? ICB_N_MAX : v); }
    return n;
}
static id<MTLIndirectCommandBuffer> count_icb(id<MTLBuffer> __unsafe_unretained *ref) {
    static id<MTLIndirectCommandBuffer> icb; static id<MTLBuffer> r; static dispatch_once_t once;
    dispatch_once(&once, ^{
        MTLIndirectCommandBufferDescriptor *d = [MTLIndirectCommandBufferDescriptor new];
        d.commandTypes = MTLIndirectCommandTypeDraw | MTLIndirectCommandTypeDrawIndexed;
        d.inheritPipelineState = YES; d.inheritBuffers = YES;
        icb = [dev() newIndirectCommandBufferWithDescriptor:d maxCommandCount:icb_cap() options:MTLResourceStorageModePrivate];
        if (icb) { r = [dev() newBufferWithLength:8 options:MTLResourceStorageModeShared]; *(MTLResourceID *)r.contents = icb.gpuResourceID;
                   rn_resident((__bridge void *)icb, true); rn_resident((__bridge void *)r, true); rn_resident_commit(); }   // (Metal 4: resident)
        IDM_LOG("count draws: indirect command buffer of %u commands, about %.0f MB of GPU memory (696 bytes a command; IDM_ICB_N=<commands>)%s\n", icb_cap(),
                icb_cap() * 696.0 / 1048576.0, icb ? "" : " (not made)");
    });
    *ref = r;
    return icb;
}
static os_unfair_lock icb_mu = OS_UNFAIR_LOCK_INIT;
// What is held: a list of regions, each a recording's (several takes in a row by one recording are one
// region). A take looks from where the last one ended, steps over the regions still held and gives up after one turn
// of the ring; so a recording the game keeps for long holds only its own commands, not the ring.
#define ICB_SEGS 4096
typedef struct IcbSeg { uint32_t lo, hi; uint64_t tok; } IcbSeg;
static IcbSeg icb_seg[ICB_SEGS]; static uint32_t icb_seg_n, icb_pos;
static uint64_t icb_tok_next = 1, icb_taken, icb_full, icb_held, icb_peak;
static bool icb_take(IdmCmd *ic, uint32_t n, uint32_t *base) {   // n commands in a row; false: no room now
    uint32_t cap = icb_cap();
    os_unfair_lock_lock(&icb_mu);
    uint32_t pos = icb_pos, own = UINT32_MAX; uint64_t turned = 0; bool ok = false;
    while (turned < cap) {
        if (pos + n > cap) { turned += cap - pos; pos = 0; continue; }   // (from the start again past the end)
        uint32_t hit = UINT32_MAX; own = UINT32_MAX;
        for (uint32_t i = 0; i < icb_seg_n; i++) {
            if (icb_seg[i].lo < pos + n && pos < icb_seg[i].hi) { hit = i; break; }
            if (icb_seg[i].hi == pos && ic->icb_tok && icb_seg[i].tok == ic->icb_tok) own = i;
        }
        if (hit == UINT32_MAX) { ok = true; break; }
        turned += icb_seg[hit].hi - pos; pos = icb_seg[hit].hi;
    }
    if (ok && own == UINT32_MAX && icb_seg_n == ICB_SEGS) ok = false;
    if (!ok) { icb_full++; os_unfair_lock_unlock(&icb_mu); return false; }
    if (!ic->icb_tok) ic->icb_tok = icb_tok_next++;
    if (own != UINT32_MAX) icb_seg[own].hi = pos + n;
    else icb_seg[icb_seg_n++] = (IcbSeg){pos, pos + n, ic->icb_tok};
    icb_pos = pos + n; icb_taken += n; icb_held += n;
    if (icb_held > icb_peak) icb_peak = icb_held;
    os_unfair_lock_unlock(&icb_mu);
    *base = pos;
    return true;
}
static void icb_give(uint64_t tok) {   // that recording's commands are free again
    os_unfair_lock_lock(&icb_mu);
    for (uint32_t i = 0; i < icb_seg_n; )
        if (icb_seg[i].tok == tok) { icb_held -= icb_seg[i].hi - icb_seg[i].lo; icb_seg[i] = icb_seg[--icb_seg_n]; } else i++;
    os_unfair_lock_unlock(&icb_mu);
}
// vkQueueSubmit: its commands go back when its last Metal command buffer has completed (as its argument memory)
void idm_icb_submit(IdmCmd *ic) {
    uint64_t tok = ic->icb_tok;
    if (!tok) return;
    ic->icb_tok = 0;
    if (!ic->closed) { icb_give(tok); return; }
    rn_cb_done(ic->closed, ^(double t0, double t1, NSError *err) { (void)t0; (void)t1; (void)err; icb_give(tok); });
}
static void cmd_icb_drop(IdmCmd *ic) {   // a recording dropped: nothing will run from them
    if (ic->icb_tok) icb_give(ic->icb_tok);
    ic->icb_tok = 0;
}
// for the log: the ring's size, commands taken so far, the most held at once since the last call, count draws that
// found no room so far, commands held now
void idm_icb_stats(uint64_t out[5]) {
    os_unfair_lock_lock(&icb_mu);
    out[0] = icb_cap(); out[1] = icb_taken; out[2] = icb_peak; out[3] = icb_full; out[4] = icb_held;
    icb_peak = icb_held;
    os_unfair_lock_unlock(&icb_mu);
}
// Before a count draw: the step that writes its draws (mode 1: into the indirect command buffer; mode 0: a zeroed copy
// of its records), the pass split around it. false: none (the pass was opened before count draws were seen, or no
// kernel): the caller draws from the engine's records.
static _Atomic uint64_t count_splits, count_unsplit, count_icb_n, count_copy_n;
// IDM_COUNT_ICB_RANGE=cpu: the render encoder runs the whole {base, max} the CPU knows, the step making the commands
// past the count no-ops, instead of reading {base, count} the step wrote (to rule out a stale read of that range)
static bool count_cpu_range(void) {
    static int v = -1;
    if (v < 0) { const char *e = getenv("IDM_COUNT_ICB_RANGE"); v = e && !strcmp(e, "cpu");
                 if (v) IDM_LOG("IDM_COUNT_ICB_RANGE=cpu: count draws run {base, max}, the commands past the count reset\n"); }
    return v;
}
typedef struct CountStep { id<MTLBuffer> __unsafe_unretained buf; uint64_t at; uint32_t base, max; } CountStep;
// IDM_COUNT_PEEK=<pipeline>: that pipeline's count draws also copied (mode 0) into a buffer of their own, logged
// when the GPU has run them: the count read and each record below it (the first 40 count draws, then every 500th)
static void count_peek(IdmCmd *ic, id<MTL4ComputeCommandEncoder> __unsafe_unretained ce, const void *cpv, size_t cpsz, uint32_t max,
                       uint32_t words, id<MTLBuffer> __unsafe_unretained cm, id<MTLBuffer> __unsafe_unretained m) {
    static const char *want; static int read; static _Atomic uint32_t seen;
    if (!read) { want = getenv("IDM_COUNT_PEEK"); read = 1; if (want && *want) IDM_LOG("IDM_COUNT_PEEK: count draws of %s logged\n", want); }
    if (!want || !*want || strcmp(ic->gfx->rn.name, want)) return;
    uint32_t k = ++seen;
    if (k > 40 && k % 500) return;
    id<MTLBuffer> pb = [dev() newBufferWithLength:(max * words + 4) * 4 options:MTLResourceStorageModeShared];
    if (!pb) return;
    CountP cp;
    memcpy(&cp, cpv, MIN(cpsz, sizeof cp));
    cp.mode = 0; cp.dst = pb.gpuAddress; cp.range = 0; cp.tally = 0;
    rn_resident((__bridge void *)pb, true); rn_resident_commit();
    rn_bind_address(NULL, ic->rn.at, RN_COMP, cmd_bytes(ic, &cp, sizeof cp), 0);
    [ce dispatchThreads:MTLSizeMake(max, 1, 1) threadsPerThreadgroup:MTLSizeMake(MIN(max, 64u), 1, 1)];
    NSString *name = [NSString stringWithUTF8String:ic->gfx->rn.name];
    bool ib32 = ic->ib32; uint32_t prim = (uint32_t)ic->gfx->rn.prim;
    (void)cm; (void)m;
    rn_cb_done(ic->rn.mtl, ^(double t0, double t1, NSError *err) {
        (void)t0; (void)t1; (void)err;
        const uint32_t *r = pb.contents;
        char line[2048]; int o = snprintf(line, sizeof line, "count peek #%u %s (prim %u, %s indices): up to %u:", k, name.UTF8String, prim, ib32 ? "32-bit" : "16-bit", max);
        for (uint32_t i = 0; i < max && i < 16 && o < (int)sizeof line - 80; i++) {
            const uint32_t *a = r + i * words;
            bool zero = true; for (uint32_t w = 0; w < words; w++) if (a[w]) zero = false;
            if (zero) { o += snprintf(line + o, sizeof line - o, " [%u] -", i); continue; }
            if (words == 5) o += snprintf(line + o, sizeof line - o, " [%u] idx %u inst %u first %u vofs %d finst %u", i, a[0], a[1], a[2], (int32_t)a[3], a[4]);
            else o += snprintf(line + o, sizeof line - o, " [%u] verts %u inst %u first %u finst %u", i, a[0], a[1], a[2], a[3]);
        }
        IDM_LOG("%s\n", line);
        rn_resident((__bridge void *)pb, false);
    });
}
static bool count_split(IdmCmd *ic, id<MTLBuffer> __unsafe_unretained m, uint64_t src, uint64_t cnt, id<MTLBuffer> __unsafe_unretained cm,
                        uint32_t max, uint32_t stride, uint32_t words, bool use_icb, uint64_t ib, bool ib32, id<MTLBuffer> __unsafe_unretained ibuf,
                        CountStep *out) {
    RnCmd *cmd = &ic->rn;
    bool open = cmd->enc != NULL;
    bool ahead = open && ic->has_list && count_pso();   // (the pass stays whole)
    if (!ahead && ((open && !ic->store_deferred) || !count_pso())) { count_unsplit++; return false; }
    id<MTLBuffer> __unsafe_unretained icref = nil;
    id<MTLIndirectCommandBuffer> icb = use_icb ? count_icb(&icref) : nil;
    if (use_icb && (!icb || max > icb_cap() / 4)) use_icb = false;
    uint32_t base = 0;
    if (use_icb && !icb_take(ic, max, &base)) {   // no room: what is in flight holds the ring
        use_icb = false;
        IDM_ONCE(4, "count draws: the indirect command buffer (%u commands) is full of command buffers not finished: this count draw (up to %u) from a "
                    "zeroed copy (IDM_ICB_N=<commands> for a larger one)\n", icb_cap(), max);
    }
    uint8_t *cpu; id<MTLBuffer> __unsafe_unretained rb; bool own;
    uint64_t at = cmd_arg_alloc(ic, use_icb ? 8 : max * words * 4, &cpu, &rb, &own);
    MTLRenderPassDescriptor *resume = nil;
    if (open && !ahead) {   // the pass so far: every attachment stored; the rest loads them again
        if (!ic->resumed && ahead_on()) ahead_learn(ic->pass_key);
        ic->resumed = true;
        id<MTL4RenderCommandEncoder> e = RN_OBJ(id<MTL4RenderCommandEncoder>, cmd->enc);
        pass_store(ic, e, true);
        resume = [RN_OBJ(MTLRenderPassDescriptor *, ic->pass_rp) copy];
        for (int i = 0; i < 8; i++) if (resume.colorAttachments[i].texture) resume.colorAttachments[i].loadAction = MTLLoadActionLoad;
        if (resume.depthAttachment.texture) resume.depthAttachment.loadAction = MTLLoadActionLoad;
        if (resume.stencilAttachment.texture) resume.stencilAttachment.loadAction = MTLLoadActionLoad;
        RN_RELEASE(ic->pass_rp); ic->store_deferred = false;
        [e updateFence:vertex_fence() afterEncoderStages:M4_VERTEX];
        rn_order_end(cmd->enc, RN_ENC_RENDER);
        idm_prof_stop(cmd->enc);
        [e endEncoding];
        RN_RELEASE(cmd->enc);
        ic->arg_told_r = ic->arg_told_m = ic->arg_told_c = 0;
        ic->last_comp_pipe = NULL;
        count_splits++;
    }
    id<MTL4ComputeCommandEncoder> ce;
    if (ahead) { ce = list_encoder(ic); lists_ahead++; }
    else {
        ce = (__bridge_transfer id<MTL4ComputeCommandEncoder>)idm_prof_encoder(cmd, RN_ENC_COMPUTE, "(Kiln: a count draw's list)", false);
        cmd->prof = -1;
        ic->vtx_free = false;   // the pass, or its next piece, waits for the step with its vertex stage
        if (ce) { rn_order_begin((__bridge void *)ce, RN_ENC_COMPUTE); idm_prof_start(NULL, (__bridge void *)ce); }
    }
    if (ce) {
        CountP cp =
            {src, cnt, use_icb ? 0 : rb.gpuAddress + at, ib, use_icb ? rb.gpuAddress + at : 0, max, stride, words, use_icb, base,
             (uint32_t)ic->gfx->rn.prim, ib32, count_cpu_range() ? 1u : 0u, draw_guard_on() ? guard_stats.gpuAddress : 0, draw_guard_on(), 0,
             draw_tally_on() ? tally_buf.gpuAddress : 0};
        [ce setComputePipelineState:count_pso()];
        rn_bind_address(NULL, cmd->at, RN_COMP, cmd_bytes(ic, &cp, sizeof cp), 0);
        rn_bind_address(NULL, cmd->at, RN_COMP, (icref ?: rb).gpuAddress, 1);
        (void)m; (void)cm; (void)ibuf;   // (resident)
        [ce dispatchThreads:MTLSizeMake(max, 1, 1) threadsPerThreadgroup:MTLSizeMake(MIN(max, 64u), 1, 1)];
        count_peek(ic, ce, &cp, sizeof cp, max, words, cm, m);
        if (!ahead) { rn_order_end((__bridge void *)ce, RN_ENC_COMPUTE); idm_prof_stop((__bridge void *)ce); [ce endEncoding]; }
    }
    if (resume) cmd->pend_rp = RN_RETAIN(resume);   // (enc_kind stays RN_ENC_RENDER: the next draw opens it, rn_render_enc)
    if (!ce) { IDM_ONCE(4, "count draws: no compute encoder\n"); count_unsplit++; return false; }
    if (use_icb) count_icb_n++; else count_copy_n++;
    out->buf = rb; out->at = at; out->base = use_icb ? base : UINT32_MAX; out->max = max;
    return true;
}
static _Atomic uint64_t count_calls, count_max;
// IDM_COUNT_ICB=0: every count draw from a zeroed copy (1.30's way), to compare. IDM_COUNT_ICB_SKIP=<hash,...>: those
// pipelines' count draws from zeroed copies, the rest from the indirect command buffer (to find which pipeline's
// draws go wrong there). IDM_COUNT_ICB_SKIP_FILE=<file>: the same list read from a file, again whenever it changes
// (checked every 2 s), so one run can try several lists. IDM_COUNT_ICB_BLEND=0: the count draws of every pipeline that
// blends from zeroed copies (DOOM: The Dark Ages' fires: squares with the indirect command buffer, flames without;
// which pipeline was never found, and fire, smoke and glows blend while the level geometry does not)
static bool count_icb_blend_ok(void) {
    static int ok = -1;
    if (ok < 0) { const char *v = getenv("IDM_COUNT_ICB_BLEND"); ok = !(v && !strcmp(v, "0")); if (!ok) IDM_LOG("IDM_COUNT_ICB_BLEND=0: count draws of pipelines that blend from zeroed copies\n"); }
    return ok;
}
static bool count_icb_wanted(const char *name) {
    static int on = -1; static char skip[8192]; static const char *file; static uint64_t checked; static struct timespec mt;
    static os_unfair_lock mu = OS_UNFAIR_LOCK_INIT;
    os_unfair_lock_lock(&mu);
    if (on < 0) {
        const char *v = getenv("IDM_COUNT_ICB"), *k = getenv("IDM_COUNT_ICB_SKIP"), *f = getenv("IDM_COUNT_ICB_SKIP_FILE");
        snprintf(skip, sizeof skip, ",%s,", k && *k ? k : "");
        on = !(v && !strcmp(v, "0"));
        file = f && *f ? f : NULL;
        if (!on) IDM_LOG("IDM_COUNT_ICB=0: count draws from zeroed copies, not the indirect command buffer\n");
        else if (k && *k) IDM_LOG("IDM_COUNT_ICB_SKIP: count draws of %s from zeroed copies\n", k);
    }
    uint64_t now = file ? rn_now() : 0;
    if (on && file && now - checked > 2000000000ull) {
        checked = now;
        struct stat st;
        if (stat(file, &st) == 0 && (st.st_mtimespec.tv_sec != mt.tv_sec || st.st_mtimespec.tv_nsec != mt.tv_nsec)) {
            mt = st.st_mtimespec;
            char buf[8000] = {0};
            FILE *fp = fopen(file, "r");
            size_t n = fp ? fread(buf, 1, sizeof buf - 1, fp) : 0;
            if (fp) fclose(fp);
            buf[n] = 0;
            for (char *c = buf; *c; c++) if (*c == '\n' || *c == '\r' || *c == ' ') *c = ',';
            snprintf(skip, sizeof skip, ",%s,", buf);
            IDM_LOG("IDM_COUNT_ICB_SKIP_FILE: count draws of %s from zeroed copies\n", *buf ? buf : "(none)");
        }
    }
    bool r = on && (!name || !*name || skip[1] == ',' || ({ char key[40]; snprintf(key, sizeof key, ",%s,", name); strstr(skip, key) == NULL; }));
    os_unfair_lock_unlock(&mu);
    return r;
}
// Each pipeline's first count draw of each kind and way, logged once (to pick pipelines for IDM_COUNT_ICB_SKIP): the
// pass it draws in (first colour target's Metal pixel format and size, depth format) and whether it blends
static void count_note(IdmCmd *ic, bool indexed, uint32_t max, uint32_t stride, char way) {
    static uint64_t seen[1024]; static uint32_t nseen; static os_unfair_lock mu = OS_UNFAIR_LOCK_INIT;
    uint64_t h = strtoull(ic->gfx->rn.name, NULL, 16) * 31 + (uint64_t)way * 2 + indexed;
    bool fresh = true;
    os_unfair_lock_lock(&mu);
    for (uint32_t i = 0; i < nseen; i++) if (seen[i] == h) { fresh = false; break; }
    if (fresh && nseen < 1024) seen[nseen++] = h; else fresh = false;
    os_unfair_lock_unlock(&mu);
    if (!fresh) return;
    MTLRenderPassDescriptor *rp = ic->pass_rp ? RN_OBJ(MTLRenderPassDescriptor *, ic->pass_rp) : nil;
    id<MTLTexture> c0 = rp.colorAttachments[0].texture, dt = rp.depthAttachment.texture;
    int ncol = 0; for (int i = 0; i < 8; i++) ncol += rp.colorAttachments[i].texture != nil;
    IDM_LOG("count draws of pipeline %s%s: %s, up to %u (stride %u), %s; pass: %d colour target(s), c0 %dx%d format %d, depth "
            "format %d\n", ic->gfx->rn.name, ic->gfx->blends ? " (blends)" : "", indexed ? "indexed" : "not indexed", max, stride,
            way == 'i' ? "indirect command buffer" : way == 'z' ? "zeroed copy" : "vertex shaders' check",
            ncol, c0 ? (int)c0.width : 0, c0 ? (int)c0.height : 0, c0 ? (int)c0.pixelFormat : 0, dt ? (int)dt.pixelFormat : 0);
}
// A count draw's way: 'i' its draws from the indirect command buffer (step.at: the range), 'z' the zeroed copy, 'v' the
// engine's records with the vertex shaders' check
static id<MTL4RenderCommandEncoder> count_draw(IdmCmd *ic, RnBuffer *b, VkDeviceSize off, RnBuffer *cbuf, VkDeviceSize coff, uint32_t max,
                                              uint32_t stride, bool indexed, char *way, CountStep *step, uint32_t *args_stride, uint64_t *count_at) {
    if (!max || !b || !b->mtl || !cbuf || !cbuf->mtl) return nil;
    RnCmd *cmd = &ic->rn;
    if (cmd->enc_kind != RN_ENC_RENDER || !ic->gfx) return draw_prepare(ic, false, true);   // (skipped there, and logged)
    idm_count_seen = true;
    id<MTLBuffer> m = RN_OBJ(id<MTLBuffer>, b->mtl), cm = RN_OBJ(id<MTLBuffer>, cbuf->mtl);
    uint64_t src = m.gpuAddress + b->offset + off, cnt = cm.gpuAddress + cbuf->offset + coff;
    uint32_t words = indexed ? 5 : 4;
    id<MTLBuffer> __unsafe_unretained ib = nil; uint64_t ioff = 0, ib_at = 0;
    if (indexed) { if (!index_buffer(ic, &ib, &ioff)) return nil; ib_at = ib.gpuAddress + ioff; }
    bool use_icb = count_icb_wanted(ic->gfx->rn.name) && !ic->gfx->vs_draw_id && (!ic->gfx->blends || count_icb_blend_ok()) && idm_probe_on();
    if (ic->gfx->vs_draw_id) IDM_ONCE(8, "count draws: pipeline %s reads gl_DrawID: its draws come from a zeroed copy\n", ic->gfx->rn.name);
    bool stepped = count_split(ic, m, src, cnt, cm, max, stride, words, use_icb, ib_at, ic->ib32, ib, step);
    id<MTL4RenderCommandEncoder> e = draw_prepare(ic, false, true);
    if (!e) return nil;
    *way = !stepped ? 'v' : step->base != UINT32_MAX ? 'i' : 'z';
    count_note(ic, indexed, max, stride, *way);
    uint64_t n = ++count_calls, all = (count_max += max);
    IDM_ONCE(8, "%s: pipeline %s, up to %u draws, %s\n", indexed ? "vkCmdDrawIndexedIndirectCount" : "vkCmdDrawIndirectCount", ic->gfx->rn.name, max,
             *way == 'i' ? "written by the GPU into an indirect command buffer" : *way == 'z' ? "past the count zeroed first" : "the count in the vertex shader");
    if (!(n & (n - 1)) && n >= 1024)
        IDM_LOG("count draws so far: %llu (up to %llu draws): %llu from the indirect command buffer, %llu from zeroed copies, %llu with the "
                "vertex shaders' check; passes split for them %llu\n", (unsigned long long)n, (unsigned long long)all, (unsigned long long)count_icb_n,
                (unsigned long long)count_copy_n, (unsigned long long)count_unsplit, (unsigned long long)count_splits);
    if (*way == 'i') { }   // (Metal 4: the index buffer is resident)
    else if (*way == 'z') { *args_stride = words * 4; *count_at = 0; }
    else {
        step->buf = m; step->at = b->offset + off; *args_stride = stride; *count_at = cnt;
    }
    return e;
}
static void count_run(IdmCmd *ic, id<MTL4RenderCommandEncoder> __unsafe_unretained e, const CountStep *step) {   // way 'i'
    id<MTLBuffer> __unsafe_unretained r;
    id<MTLIndirectCommandBuffer> icb = count_icb(&r);
    if (count_cpu_range()) [e executeCommandsInBuffer:icb withRange:NSMakeRange(step->base, step->max)];
    else [e executeCommandsInBuffer:icb indirectBuffer:step->buf.gpuAddress + step->at];
    (void)ic;
}
void VKAPI_CALL idm_CmdDrawIndirectCount(VkCommandBuffer cb, VkBuffer buf, VkDeviceSize off, VkBuffer cbuf, VkDeviceSize coff, uint32_t max, uint32_t stride) {
    VKCMD(cb);
    if (idm_drawlog_active) idm_drawlog_note(ic, "DrawIndirectCount %s buf=%p+%llu max=%u", ic->gfx ? ic->gfx->rn.name : "-", (void *)buf, (unsigned long long)off, max);
    @autoreleasepool {
        char way; CountStep st = {0}; uint32_t ast = 0; uint64_t cnt = 0;
        id<MTL4RenderCommandEncoder> e = count_draw(ic, (RnBuffer *)buf, off, (RnBuffer *)cbuf, coff, max, stride, false, &way, &st, &ast, &cnt);
        if (!e) return;
        if (way == 'i') { count_run(ic, e, &st); return; }
        for (uint32_t i = 0; i < max; i++) {
            if (cnt) draw_info(ic, e, i, cnt); else draw_index(ic, e, i, !i);
            [e drawPrimitives:(MTLPrimitiveType)ic->gfx->rn.prim indirectBuffer:st.buf.gpuAddress + st.at + (uint64_t)i * ast];
        }
    }
}
void VKAPI_CALL idm_CmdDrawIndexedIndirectCount(VkCommandBuffer cb, VkBuffer buf, VkDeviceSize off, VkBuffer cbuf, VkDeviceSize coff, uint32_t max, uint32_t stride) {
    VKCMD(cb);
    if (idm_drawlog_active) idm_drawlog_note(ic, "DrawIndexedIndirectCount %s buf=%p+%llu max=%u", ic->gfx ? ic->gfx->rn.name : "-", (void *)buf, (unsigned long long)off, max);
    @autoreleasepool {
        id<MTLBuffer> __unsafe_unretained ib; uint64_t ioff;
        if (!index_buffer(ic, &ib, &ioff)) return;
        char way; CountStep st = {0}; uint32_t ast = 0; uint64_t cnt = 0;
        id<MTL4RenderCommandEncoder> e = count_draw(ic, (RnBuffer *)buf, off, (RnBuffer *)cbuf, coff, max, stride, true, &way, &st, &ast, &cnt);
        if (!e) return;
        if (way == 'i') { count_run(ic, e, &st); return; }
        MTLIndexType it = ic->ib32 ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16;
        MTLPrimitiveType pt = (MTLPrimitiveType)ic->gfx->rn.prim;
        for (uint32_t i = 0; i < max; i++) {
            if (cnt) draw_info(ic, e, i, cnt); else draw_index(ic, e, i, !i);
            [e drawIndexedPrimitives:pt indexType:it indexBuffer:ib.gpuAddress + ioff indexBufferLength:ib.length > ioff ? ib.length - ioff : 0
                      indirectBuffer:st.buf.gpuAddress + st.at + (uint64_t)i * ast];
        }
    }
}

// ---------------- mesh shader draws (VK_EXT_mesh_shader, VK_NV_mesh_shader) ----------------
static MTLSize wg_size(const uint32_t wg[3]) { return MTLSizeMake(MAX(wg[0], 1u), MAX(wg[1], 1u), MAX(wg[2], 1u)); }
void VKAPI_CALL idm_CmdDrawMeshTasksEXT(VkCommandBuffer cb, uint32_t x, uint32_t y, uint32_t z) {
    VKCMD(cb);
    if (!x || !y || !z) return;
    @autoreleasepool {
        id<MTL4RenderCommandEncoder> e = draw_prepare(ic, true, false);
        if (!e) return;
        IdmPipeline *ip = ic->gfx;
        if (ip->nv) { IDM_ONCE(4, "vkCmdDrawMeshTasksEXT with NV shaders skipped\n"); return; }
        [e drawMeshThreadgroups:MTLSizeMake(x, y, z) threadsPerObjectThreadgroup:wg_size(ip->obj_wg) threadsPerMeshThreadgroup:wg_size(ip->mesh_wg)];
    }
}
void VKAPI_CALL idm_CmdDrawMeshTasksIndirectEXT(VkCommandBuffer cb, VkBuffer buf, VkDeviceSize off, uint32_t n, uint32_t stride) {
    VKCMD(cb);
    RnBuffer *b = (RnBuffer *)buf;
    if (!n || !b || !b->mtl) return;
    @autoreleasepool {
        id<MTL4RenderCommandEncoder> e = draw_prepare(ic, true, false);
        if (!e) return;
        IdmPipeline *ip = ic->gfx;
        if (ip->nv) { IDM_ONCE(4, "vkCmdDrawMeshTasksIndirectEXT with NV shaders skipped\n"); return; }
        id<MTLBuffer> m = RN_OBJ(id<MTLBuffer>, b->mtl);
        // VkDrawMeshTasksIndirectCommandEXT is Metal's threadgroup count (three uints)
        for (uint32_t i = 0; i < n; i++)
            [e drawMeshThreadgroupsWithIndirectBuffer:m.gpuAddress + b->offset + off + (uint64_t)i * stride
                          threadsPerObjectThreadgroup:wg_size(ip->obj_wg) threadsPerMeshThreadgroup:wg_size(ip->mesh_wg)];
    }
}
// NV's draws: the first stage reads {count, first} from its idm_draw buffer (nvmesh.cpp) at buf + at. count: a direct
// draw's; 0 for an indirect one, where only the GPU knows it: as many task workgroups as NV allows, those at or past
// count doing nothing. Without a task shader the grid object (pipeline.m) starts count mesh workgroups.
static void nv_draw(IdmCmd *ic, id<MTL4RenderCommandEncoder> __unsafe_unretained e, id<MTLBuffer> __unsafe_unretained buf, uint64_t at, uint32_t count) {
    IdmPipeline *ip = ic->gfx;
    if (!ip->nv || ip->draw_index < 0) { IDM_ONCE(4, "vkCmdDrawMeshTasks*NV without NV shaders skipped\n"); return; }
    if (ip->grid) {
        rn_bind_address(NULL, ic->rn.at, IDM_TASK, buf.gpuAddress + at, 0);
        rn_bind_address(NULL, ic->rn.at, IDM_MESH, buf.gpuAddress + at, (uint32_t)ip->draw_index);
        [e drawMeshThreadgroups:MTLSizeMake(1, 1, 1) threadsPerObjectThreadgroup:MTLSizeMake(1, 1, 1) threadsPerMeshThreadgroup:wg_size(ip->mesh_wg)];
    } else {
        rn_bind_address(NULL, ic->rn.at, IDM_TASK, buf.gpuAddress + at, (uint32_t)ip->draw_index);
        [e drawMeshThreadgroups:MTLSizeMake(count ? count : 65535, 1, 1) threadsPerObjectThreadgroup:wg_size(ip->obj_wg)
          threadsPerMeshThreadgroup:wg_size(ip->mesh_wg)];
    }
}
void VKAPI_CALL idm_CmdDrawMeshTasksNV(VkCommandBuffer cb, uint32_t count, uint32_t first) {
    VKCMD(cb);
    if (!count) return;
    @autoreleasepool {
        id<MTL4RenderCommandEncoder> e = draw_prepare(ic, true, false);
        if (!e) return;
        uint8_t *cpu; id<MTLBuffer> __unsafe_unretained rb; bool own; uint64_t at = cmd_arg_alloc(ic, 8, &cpu, &rb, &own);   // (the ring is resident for these stages: draw_prepare)
        (void)own;   // (Metal 4: resident)
        uint32_t info[2] = {count, first};
        memcpy(cpu, info, sizeof info);
        nv_draw(ic, e, rb, at, count);
    }
}
void VKAPI_CALL idm_CmdDrawMeshTasksIndirectNV(VkCommandBuffer cb, VkBuffer buf, VkDeviceSize off, uint32_t n, uint32_t stride) {
    VKCMD(cb);
    RnBuffer *b = (RnBuffer *)buf;
    if (!n || !b || !b->mtl) return;
    @autoreleasepool {
        id<MTL4RenderCommandEncoder> e = draw_prepare(ic, true, false);
        if (!e) return;
        id<MTLBuffer> m = RN_OBJ(id<MTLBuffer>, b->mtl);
        for (uint32_t i = 0; i < n; i++) nv_draw(ic, e, m, b->offset + off + (uint64_t)i * stride, 0);   // {taskCount, firstTask}
    }
}

// ---------------- compute (rn_draw.m's dispatch body) ----------------
static id<MTL4ComputeCommandEncoder> compute_on(RnCmd *cmd) {
    if (cmd->enc && cmd->enc_kind == RN_ENC_COMPUTE) return RN_OBJ(id<MTL4ComputeCommandEncoder>, cmd->enc);
    rn_enc_end(cmd);
    cmd->enc = idm_prof_encoder(cmd, RN_ENC_COMPUTE, NULL, idm_overlap_on()); cmd->enc_kind = RN_ENC_COMPUTE;
    rn_order_begin(cmd->enc, RN_ENC_COMPUTE);
    idm_prof_start(cmd, cmd->enc);
    return RN_OBJ(id<MTL4ComputeCommandEncoder>, cmd->enc);
}
// Dispatches overlap where the game gave no barrier (Vulkan's own rule; until now each waited for the one before).
// Small ones gain most (1150 of 64 to 8192 threads: 3.6-6.8 ms one by one, 0.4-4.2 ms together); from about 32,768
// threads each fills the GPU by itself and several at once take longer (up to 30 %: they share its caches), so two such
// in a row keep their order. IDM_OVERLAP_BIG=<threads>: that limit (0: none).
static void overlap_size(IdmCmd *ic, id<MTL4ComputeCommandEncoder> __unsafe_unretained e, uint64_t threads) {
    static int64_t lim = -1;
    if (lim < 0) { const char *v = getenv("IDM_OVERLAP_BIG"); lim = v && *v ? MAX(atoll(v), 0) : 32768; if (v && *v) IDM_LOG("IDM_OVERLAP_BIG=%lld\n", lim); }
    if (!lim || threads < (uint64_t)lim || !idm_overlap_on()) return;
    if (ic->comp_big) { rn_enc_barrier((__bridge void *)e, RN_ENC_COMPUTE); barrier_big++; }
    ic->comp_big = true;
}
// ---------------- the size check of indirect dispatches ----------------
// After DOOM The Dark Ages Recomp's rn_clamp.m (NightSightProductions, MIT): its design, limits and grouping, written
// here for Metal 3 encoders. An indirect dispatch's group counts are written by the GPU (tile classification ->
// lighting, particles): a garbage count asks for billions of threadgroups, the GPU's firmware cannot stop them ("CDM
// Kill timeout") and resets the GPU, which can take WindowServer down. So a kernel copies the counts into memory of
// ours first, zeroed when they are absurd (over 2^22 groups in all), and the dispatch reads the copy. The recomp also
// zeroes a dimension over 65535, the limit a Vulkan device states; DOOM: The Dark Ages dispatches 66,000 to 108,000
// groups in one dimension every frame (three of its shaders), so here only the sum counts.
// IDM_CLAMP_MAX=<groups>: another limit.
//
// The copy needs a barrier before the dispatch that reads it, and dispatches cannot overlap across one. Counts are
// therefore checked in groups: between two of the game's barriers no count can change (Vulkan wants a barrier between
// a write and the dispatch that reads it), so the first indirect dispatch after a barrier checks every count the
// dispatches after it read the last time, and one barrier serves them all. Which those are is remembered by the buffer
// and the first count's offset. A count that was not expected gets its own check and is expected from then on: nothing
// is dispatched unchecked.
// IDM_CLAMP=0: off (the game's own counts). IDM_CLAMP_EACH=1: each dispatch checked by itself. IDM_CLAMP_CHECK=1: each
// count taken from a group is compared with the game's own right before its dispatch; the log says how many differ
// (there should be none).
// What was zeroed is kept for the log (idm_clamp_report): the three counts, their offset, the shader that last
// dispatched from there, and whether the check was that dispatch's own or made ahead for a group. A count zeroed ahead
// is only known to have been dispatched with IDM_CLAMP_LOG=1 (one small step more per grouped dispatch).
#define CL_RING 256u         // zeroed counts kept for the log
#define CL_GROUP_MAX 512u    // counts in one group
#define CL_GROUPS 4u         // groups (buffers) open at once in a command buffer
#define CL_KNOWN 512u        // remembered groups
#define CL_KEEP_USES 240u    // a count not read for this many uses of its group is dropped from it
typedef struct ClGroup {
    RnBuffer *buf; void *mtl;    // (mtl: the Metal buffer it was made for: the game may bind other memory meanwhile)
    uint64_t first;
    uint32_t n, next;            // next: where the next dispatch's count is expected
    uint32_t off[CL_GROUP_MAX];
    void *at_buf[CL_GROUP_MAX]; uint64_t at[CL_GROUP_MAX];   // the checked copy: buffer (unretained) and offset
    uint64_t tag[CL_GROUP_MAX];  // the shader that dispatches from there (its hash; 0: not known yet)
    bool used[CL_GROUP_MAX];
} ClGroup;
typedef struct ClState { uint32_t n; ClGroup group[CL_GROUPS]; } ClState;
typedef struct ClKnown { RnBuffer *buf; uint64_t first, last; uint32_t uses, n; uint32_t off[CL_GROUP_MAX], seen[CL_GROUP_MAX]; uint64_t tag[CL_GROUP_MAX]; } ClKnown;
static ClKnown *cl_known[CL_KNOWN];
static uint64_t cl_clock;
static os_unfair_lock cl_mu = OS_UNFAIR_LOCK_INIT;
static _Atomic uint64_t cl_n_group, cl_n_alone, cl_n_hit, cl_n_checked;
// shared: [0] counts zeroed so far, [1] IDM_CLAMP_CHECK: counts that differed, [2] records written, [3] zeroed ahead of
// their dispatch, [4] IDM_CLAMP_LOG: of those, dispatched; from word 16: CL_RING records of 8 words (x, y, z, offset,
// the shader's hash in two, 1 = the dispatch's own check, times dispatched after a check ahead)
static id<MTLBuffer> cl_stats;
static int cl_each = -1, cl_compare = -1, cl_log = -1; static uint32_t cl_limit;
static id<MTLComputePipelineState> cl_pso(int which) {   // 0 the check, 1 the comparison, 2 IDM_CLAMP_LOG's step
    static id<MTLComputePipelineState> pso[3];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        static int on = -1;
        if (!idm_switch("IDM_CLAMP", &on)) return;
        NSString *src = @"#include <metal_stdlib>\nusing namespace metal;\n"
            // the counts, or 0 0 0 when they are absurd; w: 0, or 1 + the place of the record kept of it
            "static uint4 checked(device const uint *s, device atomic_uint *st, uint off, uint2 tag, uint own) {\n"
            "  uint3 g = uint3(s[0], s[1], s[2]);\n"
            "  bool bad = g.x > LIMIT || g.y > LIMIT || g.z > LIMIT || ulong(g.x) * ulong(g.y) * ulong(g.z) > ulong(LIMIT);\n"
            "  if (!bad) return uint4(g, 0u);\n"
            "  if (!st) return uint4(0u, 0u, 0u, 1u);\n"
            "  atomic_fetch_add_explicit(st, 1u, memory_order_relaxed);\n"
            "  if (own == 0u) atomic_fetch_add_explicit(st + 3, 1u, memory_order_relaxed);\n"
            "  uint r = atomic_fetch_add_explicit(st + 2, 1u, memory_order_relaxed) % 256u;\n"
            "  device uint *rec = reinterpret_cast<device uint *>(st) + 16u + r * 8u;\n"
            "  rec[0] = g.x; rec[1] = g.y; rec[2] = g.z; rec[3] = off; rec[4] = tag.x; rec[5] = tag.y; rec[6] = own; rec[7] = 0u;\n"
            "  return uint4(0u, 0u, 0u, r + 1u);\n"
            "}\n"
            "kernel void idm_clamp_groups(device const uint *src [[buffer(0)]], device const uint *off [[buffer(1)]],\n"
            "                             device uint4 *dst [[buffer(2)]], device atomic_uint *st [[buffer(3)]],\n"
            "                             device const uint2 *tag [[buffer(4)]], uint i [[thread_position_in_grid]]) {\n"
            "  dst[i] = checked(src + off[i] / 4, st, off[i], tag[i], i == 0u ? 1u : 0u);\n"   // (the first is the dispatch at hand)
            "}\n"
            "kernel void idm_clamp_differ(device const uint *src [[buffer(0)]], device const uint4 *copy [[buffer(1)]],\n"
            "                             device atomic_uint *st [[buffer(3)]]) {\n"
            "  if (any(checked(src, nullptr, 0u, uint2(0u), 0u).xyz != copy->xyz)) atomic_fetch_add_explicit(st + 1, 1u, memory_order_relaxed);\n"
            "}\n"
            "kernel void idm_clamp_used(device const uint4 *copy [[buffer(1)]], device atomic_uint *st [[buffer(3)]]) {\n"
            "  uint w = copy->w;\n"
            "  if (w == 0u) return;\n"
            "  atomic_fetch_add_explicit(st + 4, 1u, memory_order_relaxed);\n"
            "  atomic_fetch_add_explicit(st + 16u + (w - 1u) * 8u + 7u, 1u, memory_order_relaxed);\n"
            "}\n";
        const char *lv = getenv("IDM_CLAMP_MAX"); unsigned long long limit = lv && *lv ? strtoull(lv, NULL, 0) : 1ull << 22;
        if (limit < 1 || limit > 0xffffffffull) limit = 1ull << 22;
        src = [NSString stringWithFormat:@"#define LIMIT %lluu\n%@", limit, src];
        cl_limit = (uint32_t)limit;
        NSError *e = nil;
        id<MTLLibrary> lib = [dev() newLibraryWithSource:src options:nil error:&e];
        NSString *names[3] = {@"idm_clamp_groups", @"idm_clamp_differ", @"idm_clamp_used"};
        for (int i = 0; i < 3 && lib; i++) {
            id<MTLFunction> f = [lib newFunctionWithName:names[i]];
            if (f) pso[i] = [dev() newComputePipelineStateWithFunction:f error:&e];
        }
        cl_stats = [dev() newBufferWithLength:64 + CL_RING * 32 options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked];
        if (!cl_stats || !pso[1] || !pso[2]) pso[0] = nil;
        const char *v = getenv("IDM_CLAMP_EACH"); cl_each = v && *v == '1';
        v = getenv("IDM_CLAMP_CHECK"); cl_compare = v && *v == '1';
        v = getenv("IDM_CLAMP_LOG"); cl_log = v && *v == '1';
        if (pso[0]) { memset(cl_stats.contents, 0, cl_stats.length); rn_resident((__bridge void *)cl_stats, true); rn_resident_commit(); }
        IDM_LOG("indirect dispatch clamp: %s (over %u groups in all: 0)%s%s\n", pso[0] ? (cl_each ? "on, each by itself" : "on, in groups") : (e.localizedDescription.UTF8String ?: "not made"), cl_limit,
                pso[0] && cl_compare ? ", comparing each grouped count (IDM_CLAMP_CHECK)" : "",
                pso[0] && cl_log ? ", counting the dispatches of counts zeroed ahead (IDM_CLAMP_LOG)" : "");
    });
    return pso[which];
}
// for the log: counts zeroed so far; *differed: IDM_CLAMP_CHECK's count; st: groups, checked alone, served by a group, counts checked
uint32_t idm_clamp_zeroed(uint32_t *differed, uint64_t st[4]) {
    if (st) { st[0] = cl_n_group; st[1] = cl_n_alone; st[2] = cl_n_hit; st[3] = cl_n_checked; }
    if (!cl_stats) { if (differed) *differed = 0; return 0; }
    const uint32_t *v = cl_stats.contents;
    if (differed) *differed = v[1];
    return v[0];
}
// For the log: what was zeroed since the last call, the same ones together (at most 12 lines a call, 240 in all), and
// the sums. Called with the guards' line and at device destroy.
void idm_clamp_report(void) {
    static os_unfair_lock mu = OS_UNFAIR_LOCK_INIT; static uint32_t last, lines, last_all;
    if (!cl_stats) return;
    const uint32_t *v = cl_stats.contents;
    os_unfair_lock_lock(&mu);
    uint32_t now = v[2], all = v[0];
    if (all != last_all) {
        last_all = all;
        IDM_LOG("indirect dispatch clamp: %u counts zeroed so far: %u at their own dispatch (those ran as 0), %u checked ahead for a group%s\n",
                all, all - v[3], v[3], cl_log ? "" : " (whether those were then dispatched: IDM_CLAMP_LOG=1)");
        if (cl_log) IDM_LOG("indirect dispatch clamp: of the counts zeroed ahead, %u were then dispatched (as 0)\n", v[4]);
    }
    uint32_t n = MIN(now - last, CL_RING), shown = 0;
    struct { uint32_t r[8]; uint32_t times, used; } agg[12];
    for (uint32_t k = 0; k < n; k++) {
        const uint32_t *r = v + 16 + ((now - n + k) % CL_RING) * 8;
        uint32_t j = 0;
        while (j < shown && memcmp(agg[j].r, r, 28)) j++;
        if (j == shown) { if (shown == 12) continue; memcpy(agg[shown].r, r, 32); agg[shown].times = agg[shown].used = 0; shown++; }
        agg[j].times++; agg[j].used += r[7];
    }
    last = now;
    for (uint32_t j = 0; j < shown && lines < 240; j++, lines++) {
        char used[64] = ""; if (cl_log && !agg[j].r[6]) snprintf(used, sizeof used, ", then dispatched %u times", agg[j].used);
        IDM_LOG("indirect dispatch clamp: zeroed %u x %u x %u (%#x %#x %#x) at offset %u, shader %016llx, %s, %u times%s\n",
                agg[j].r[0], agg[j].r[1], agg[j].r[2], agg[j].r[0], agg[j].r[1], agg[j].r[2], agg[j].r[3],
                (unsigned long long)agg[j].r[4] | (unsigned long long)agg[j].r[5] << 32,
                agg[j].r[6] ? "at its own dispatch" : "checked ahead", agg[j].times, used);
    }
    os_unfair_lock_unlock(&mu);
}
static uint32_t cl_slot(const RnBuffer *b, uint64_t first) { return (uint32_t)((((uintptr_t)b >> 4) ^ first) * 0x9E3779B97F4A7C15ull >> 40) % CL_KNOWN; }
// the remembered group (cl_mu held); make: in the place of the one unused for longest when there is none
static ClKnown *cl_find(RnBuffer *b, uint64_t first, bool make) {
    uint32_t h = cl_slot(b, first), oldest = h;
    for (uint32_t i = 0; i < 8; i++) {
        uint32_t s = (h + i) % CL_KNOWN;
        ClKnown *k = cl_known[s];
        if (k && k->buf == b && k->first == first) return k;
        if (!k) { if (cl_known[oldest]) oldest = s; }
        else if (cl_known[oldest] && k->last < cl_known[oldest]->last) oldest = s;
    }
    if (!make) return NULL;
    ClKnown *k = cl_known[oldest];
    if (!k) k = cl_known[oldest] = malloc(sizeof *k);
    k->buf = b; k->first = first; k->uses = k->n = 0; k->last = ++cl_clock;
    return k;
}
// a group is over: what its dispatches read is what it will hold the next time
static void cl_remember(const ClGroup *g) {
    os_unfair_lock_lock(&cl_mu);
    ClKnown *k = cl_find(g->buf, g->first, true);
    k->uses++; k->last = ++cl_clock;
    for (uint32_t i = 0, at = 0; i < g->n; i++) {
        if (!g->used[i]) continue;
        uint32_t j = at;   // (mostly in the remembered order)
        while (j < k->n && k->off[j] != g->off[i]) j++;
        if (j == k->n) for (j = 0; j < k->n && k->off[j] != g->off[i];) j++;
        if (j == k->n) { if (k->n == CL_GROUP_MAX) continue; k->off[k->n++] = g->off[i]; }
        k->seen[j] = k->uses; k->tag[j] = g->tag[i];
        at = j + 1;
    }
    uint32_t n = 0;
    for (uint32_t i = 0; i < k->n; i++) {
        if (k->uses - k->seen[i] > CL_KEEP_USES) continue;
        k->off[n] = k->off[i]; k->tag[n] = k->tag[i]; k->seen[n++] = k->seen[i];
    }
    k->n = n;
    os_unfair_lock_unlock(&cl_mu);
}
// the game's barrier, or the compute encoder ends: counts may have been written, so nothing checked before holds
static void clamp_reset(IdmCmd *ic, bool keep) {
    ClState *c = ic->clamp;
    if (!c) return;
    for (uint32_t i = 0; keep && i < c->n; i++) cl_remember(&c->group[i]);
    c->n = 0;
}
// the check of n counts of m (the game's buffer, from base) at the offsets off: their copies are at *dbuf, *dat + 16 i
// (tag: for the log, the shader that dispatches from each)
static bool cl_check(IdmCmd *ic, id<MTL4ComputeCommandEncoder> __unsafe_unretained e, id<MTLBuffer> __unsafe_unretained m, uint64_t base,
                     const uint32_t *off, const uint64_t *tag, uint32_t n, id<MTLBuffer> __unsafe_unretained *dbuf, uint64_t *dat) {
    uint32_t tags = (4 * n + 7) & ~7u, list = (tags + 8 * n + 15) & ~15u;   // the offsets, the tags, then the copies
    uint8_t *cpu; bool own; id<MTLBuffer> __unsafe_unretained rb;
    uint64_t at = cmd_arg_alloc(ic, list + 16 * n, &cpu, &rb, &own);
    if (!rb) return false;
    memcpy(cpu, off, 4ull * n);
    memcpy(cpu + tags, tag, 8ull * n);
    memset(cpu + list, 0, 16ull * n);   // (a check that never ran dispatches nothing)
    [e setComputePipelineState:cl_pso(0)];
    ic->last_comp_pipe = NULL;
    void **t = ic->rn.at;
    rn_bind_address(NULL, t, RN_COMP, m.gpuAddress + base, 0);
    rn_bind_address(NULL, t, RN_COMP, rb.gpuAddress + at, 1);
    rn_bind_address(NULL, t, RN_COMP, rb.gpuAddress + at + list, 2);
    rn_bind_address(NULL, t, RN_COMP, cl_stats.gpuAddress, 3);
    rn_bind_address(NULL, t, RN_COMP, rb.gpuAddress + at + tags, 4);
    enc_barrier((__bridge void *)e);   // (Metal 4: after what the encoder ran before, which may have written the counts)
    [e dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(MIN(n, 32u), 1, 1)];
    rn_enc_barrier(ic->rn.enc, RN_ENC_COMPUTE);   // (the dispatches' argument reads wait for the copies)
    ic->comp_big = false;
    cl_n_checked += n;
    *dbuf = rb; *dat = at + list;
    return true;
}
// The checked copy of the counts at off in b, for the indirect dispatch about to be encoded on e: *cbuf, *coff. false:
// no check (dispatch from the game's own). It may encode the check into e, with its own pipeline and bindings: call
// it before the dispatch's are set.
static bool clamp_counts(IdmCmd *ic, id<MTL4ComputeCommandEncoder> __unsafe_unretained e, RnBuffer *b, uint64_t off, uint64_t tag,
                         id<MTLBuffer> __unsafe_unretained *cbuf, uint64_t *coff) {
    if (!cl_pso(0) || (idm_try_off & IDM_TRY_CLAMP)) return false;   // (IDM_GUARD_TRY: off in its turn)
    id<MTLBuffer> __unsafe_unretained m = RN_OBJ(id<MTLBuffer>, b->mtl);
    uint64_t base = b->offset;
    if ((base + off) % 4 || base + off + 12 > m.length) return false;   // (not a place three counts can be read from as such)
    if (cl_each || off > UINT32_MAX || off % 4 || base % 4 || off + 12 > b->size) {
        uint32_t zero = 0;
        cl_n_alone++;
        return cl_check(ic, e, m, base + off, &zero, &tag, 1, cbuf, coff);
    }
    ClState *c = ic->clamp;
    if (!c) { c = ic->clamp = malloc(sizeof *c); if (!c) return false; c->n = 0; }
    ClGroup *g = NULL;
    for (uint32_t i = 0; i < c->n && !g; i++) if (c->group[i].buf == b && c->group[i].mtl == b->mtl) g = &c->group[i];
    if (g) {
        uint32_t i = g->next;
        while (i < g->n && g->off[i] != off) i++;
        if (i >= g->n) for (i = 0; i < g->n && g->off[i] != off;) i++;
        if (i < g->n) {
            g->next = i + 1; g->used[i] = true; g->tag[i] = tag;
            cl_n_hit++;
            *cbuf = (__bridge id<MTLBuffer>)g->at_buf[i]; *coff = g->at[i];
            if (cl_log) {   // was it zeroed ahead? Then it is dispatched as 0 now
                [e setComputePipelineState:cl_pso(2)];
                ic->last_comp_pipe = NULL;
                rn_bind_address(NULL, ic->rn.at, RN_COMP, (*cbuf).gpuAddress + *coff, 1);
                rn_bind_address(NULL, ic->rn.at, RN_COMP, cl_stats.gpuAddress, 3);
                [e dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
            }
            if (cl_compare) {
                [e setComputePipelineState:cl_pso(1)];
                ic->last_comp_pipe = NULL;
                rn_bind_address(NULL, ic->rn.at, RN_COMP, m.gpuAddress + base + off, 0);
                rn_bind_address(NULL, ic->rn.at, RN_COMP, (*cbuf).gpuAddress + *coff, 1);
                rn_bind_address(NULL, ic->rn.at, RN_COMP, cl_stats.gpuAddress, 3);
                [e dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
            }
            return true;
        }
        uint32_t o = (uint32_t)off;   // not expected
        cl_n_alone++;
        if (!cl_check(ic, e, m, base, &o, &tag, 1, cbuf, coff)) return false;
        if (g->n < CL_GROUP_MAX) {
            g->off[g->n] = o; g->tag[g->n] = tag; g->at_buf[g->n] = (__bridge void *)*cbuf; g->at[g->n] = *coff; g->used[g->n] = true;
            g->next = ++g->n;
        }
        return true;
    }
    if (c->n == CL_GROUPS) {   // (more buffers than that between two barriers: the first one's group makes room)
        cl_remember(&c->group[0]);
        memmove(&c->group[0], &c->group[1], (CL_GROUPS - 1) * sizeof(ClGroup));
        c->n--;
    }
    g = &c->group[c->n];
    g->buf = b; g->mtl = b->mtl; g->first = off;
    g->off[0] = (uint32_t)off; g->tag[0] = tag; g->n = 1;
    os_unfair_lock_lock(&cl_mu);
    const ClKnown *k = cl_find(b, off, false);
    for (uint32_t i = 0; k && i < k->n && g->n < CL_GROUP_MAX; i++)   // (the size: a new buffer may have the address of an old one)
        if (k->off[i] != off && k->off[i] % 4 == 0 && k->off[i] + 12ull <= b->size && base + k->off[i] + 12ull <= m.length) { g->tag[g->n] = k->tag[i]; g->off[g->n++] = k->off[i]; }
    os_unfair_lock_unlock(&cl_mu);
    if (!cl_check(ic, e, m, base, g->off, g->tag, g->n, cbuf, coff)) return false;
    c->n++;
    for (uint32_t i = 0; i < g->n; i++) { g->at_buf[i] = (__bridge void *)*cbuf; g->at[i] = *coff + 16ull * i; }
    memset(g->used, 0, g->n);
    g->used[0] = true; g->next = 1;
    cl_n_group++;
    return true;
}
static id<MTL4ComputeCommandEncoder> dispatch_prepare(IdmCmd *ic, MTLSize *tg, RnBuffer *ind, uint64_t ind_off, id<MTLBuffer> __unsafe_unretained *cbuf, uint64_t *coff) {
    RnCmd *cmd = &ic->rn;
    IdmPipeline *ip = ic->comp;
    if (!cmd->mtl || !ip || !ip->rn.mtl || !ip->rn.compute) { IDM_ONCE(20, "dispatch without a compute pipeline skipped\n"); return nil; }
    if (cmd->enc_kind == RN_ENC_RENDER) { IDM_ONCE(4, "dispatch inside a render pass skipped\n"); return nil; }
    if (idm_skipped(ip->rn.name)) { IDM_ONCE(8, "IDM_SKIP: a dispatch of pipeline %s left out\n", ip->rn.name); return nil; }
    if (idm_prof_split(cmd, ip->rn.name)) rn_enc_end(cmd);   // (RT_RN_GPUPROF_EACH=1: each compute pipeline timed by itself)
    id<MTL4ComputeCommandEncoder> e = compute_on(cmd);
    const RnShaderInfo *si = ip->rn.stage[RN_COMP];
    if (ind && !clamp_counts(ic, e, ind, ind_off, strtoull(ip->rn.name, NULL, 16), cbuf, coff)) *cbuf = nil;   // (before the dispatch's own pipeline and buffers)
    if (ic->last_comp_pipe != ip->rn.mtl) { [e setComputePipelineState:RN_OBJ(id<MTLComputePipelineState>, ip->rn.mtl)]; ic->last_comp_pipe = ip->rn.mtl; }
    bind_sets(ic, e, cmd->at, si, RN_COMP, ic->comp_sets, ic->comp_dyn, NULL);   // (Metal 4: everything resident, no uses to gather)
    arg_declare(e, true, 0, &ic->arg_told_c);
    if (si->push_index >= 0) bind_bytes(ic, RN_COMP, ic->push, sizeof ic->push, (uint32_t)si->push_index);
    if (!idm_overlap_on()) { enc_barrier((__bridge void *)e); barrier_n++; }   // IDM_OVERLAP=0: each dispatch waits for the one before
    *tg = MTLSizeMake(MAX(si->wg[0], 1u), MAX(si->wg[1], 1u), MAX(si->wg[2], 1u));
    idm_prof_name(cmd, ip->rn.name);
    idm_hw_work(cmd->mtl, ip->rn.name, ind != NULL);
    if (idm_dump_capturing()) idm_dump_note(ic, ip->rn.name);
    if (idm_detail) [e insertDebugSignpost:[NSString stringWithFormat:@"dispatch %s", ip->rn.name ?: "?"]];   // named if the GPU kills it
    if (idm_detail && nwbuf) watch_dispatch(ic, ip);
    if (idm_strict() & 1) rn_enc_barrier(cmd->enc, RN_ENC_COMPUTE);
    dispatch_n++;
    return e;
}
void VKAPI_CALL idm_CmdDispatch(VkCommandBuffer cb, uint32_t x, uint32_t y, uint32_t z) {
    VKCMD(cb);
    if (!x || !y || !z) return;
    @autoreleasepool {
        MTLSize tg; id<MTL4ComputeCommandEncoder> e = dispatch_prepare(ic, &tg, NULL, 0, NULL, NULL);
        if (e) overlap_size(ic, e, (uint64_t)x * y * z * (tg.width * tg.height * tg.depth));
        if (e) [e dispatchThreadgroups:MTLSizeMake(x, y, z) threadsPerThreadgroup:tg];
        if (e) idm_prof_dispatch(cmd, (double)x * y * z * (double)(tg.width * tg.height * tg.depth));
        if (e && idm_detail) idm_cbw_dispatch(cmd->mtl, ic->comp->rn.name, x, y, z, NULL, 0);
    }
}
void VKAPI_CALL idm_CmdDispatchIndirect(VkCommandBuffer cb, VkBuffer buf, VkDeviceSize off) {
    VKCMD(cb);
    RnBuffer *b = (RnBuffer *)buf;
    if (!b || !b->mtl) return;
    @autoreleasepool {
        id<MTLBuffer> __unsafe_unretained cbuf = nil; uint64_t coff = 0;   // the checked copy of the counts (clamp_counts)
        MTLSize tg; id<MTL4ComputeCommandEncoder> e = dispatch_prepare(ic, &tg, b, off, &cbuf, &coff);
        if (!e) return;
        id<MTLBuffer> m = RN_OBJ(id<MTLBuffer>, b->mtl);
        if (cbuf) [e dispatchThreadgroupsWithIndirectBuffer:cbuf.gpuAddress + coff threadsPerThreadgroup:tg];
        else [e dispatchThreadgroupsWithIndirectBuffer:m.gpuAddress + b->offset + off threadsPerThreadgroup:tg];
        idm_prof_dispatch(cmd, 0);
        if (idm_detail) idm_cbw_dispatch(cmd->mtl, ic->comp->rn.name, 0, 0, 0, (__bridge void *)m, b->offset + off);
    }
}

// ---------------- barriers (rn_frame.m's rn_cmd_barrier) ----------------
// Encoders already run one after another; what is left is inside one: a memory barrier between compute dispatches,
// a new encoder for copies.
void VKAPI_CALL idm_CmdPipelineBarrier(VkCommandBuffer cb, VkPipelineStageFlags src, VkPipelineStageFlags dst, VkDependencyFlags f,
                                       uint32_t nm, const VkMemoryBarrier *m, uint32_t nb, const VkBufferMemoryBarrier *b,
                                       uint32_t ni, const VkImageMemoryBarrier *im) {
    VKCMD(cb); (void)src; (void)f; (void)nm; (void)m; (void)nb; (void)b; (void)ni; (void)im;
    if (for_vertex(dst)) ic->vtx_free = false;
    if (!cmd->enc) return;
    @autoreleasepool {
        if (cmd->enc_kind == RN_ENC_COMPUTE) { rn_enc_barrier(cmd->enc, RN_ENC_COMPUTE); ic->comp_big = false; barrier_n++; clamp_reset(ic, true); }
        else if (cmd->enc_kind == RN_ENC_BLIT) rn_enc_end(cmd);
        else if (cmd->enc_kind == RN_ENC_RENDER) IDM_ONCE(4, "a barrier inside a render pass (not ordered)\n");
    }
}

// ---------------- transfers ----------------
void rn_copy_image(uint64_t cmdh, uint64_t src, uint64_t dst, uint32_t count, uint64_t regions);          // rn_copy.m
void rn_copy_buffer(uint64_t cmdh, uint64_t src, uint64_t dst, uint32_t count, uint64_t regions);
void rn_copy_buffer_to_image(uint64_t cmdh, uint64_t buf, uint64_t img, uint32_t count, uint64_t regions);
static id<MTL4ComputeCommandEncoder> blit_on_(RnCmd *cmd);
static id<MTL4ComputeCommandEncoder> blit_on(RnCmd *cmd) {
    id<MTL4ComputeCommandEncoder> b = blit_on_(cmd);
    if (b && idm_detail) {
        const char *c = idm_cur_cmd ? idm_cur_cmd : "?";
        if (!strncmp(c, "idm_", 4)) c += 4;
        [b insertDebugSignpost:[NSString stringWithFormat:@"copy %s", c]];
    }
    return b;
}
static id<MTL4ComputeCommandEncoder> blit_on_(RnCmd *cmd) {
    if (cmd->enc && cmd->enc_kind == RN_ENC_BLIT) return RN_OBJ(id<MTL4ComputeCommandEncoder>, cmd->enc);
    rn_enc_end(cmd);
    cmd->enc = idm_prof_encoder(cmd, RN_ENC_BLIT, NULL, false); cmd->enc_kind = RN_ENC_BLIT;
    rn_order_begin(cmd->enc, RN_ENC_BLIT);
    idm_prof_start(cmd, cmd->enc);
    return RN_OBJ(id<MTL4ComputeCommandEncoder>, cmd->enc);
}
void VKAPI_CALL idm_CmdCopyBuffer(VkCommandBuffer cb, VkBuffer s, VkBuffer d, uint32_t n, const VkBufferCopy *r) {
    VKCMD(cb); if (!cmd->mtl) return;
    if (idm_drawlog_active && n) idm_drawlog_note(ic, "CopyBuffer %p+%llu to %p+%llu, %llu bytes (%u regions)", (void *)s, (unsigned long long)r[0].srcOffset, (void *)d, (unsigned long long)r[0].dstOffset, (unsigned long long)r[0].size, n);
    if (nwbuf) watch_copy(ic, (RnBuffer *)s, (RnBuffer *)d, n, r);
    @autoreleasepool { rn_copy_buffer(U(cmd), U(s), U(d), n, U(r)); }
}
// A copy between a compressed (BC) image and an uncompressed one of the block's size (Vulkan: one texel per block; the
// extent in the source's texels). Indiana Jones and the Great Circle fills its terrain caches (7168x7168 BC3/BC4/BC5)
// so; Metal's texture-to-texture copy does not convert, and the terrain stayed flat colour. Here through a buffer:
// the source's bytes into it, a barrier, then into the destination (blocks <-> texels). false: not such a copy.
static uint64_t n_bc_copies;
static bool copy_block_compatible(RnCmd *cmd, RnImage *si, RnImage *di, uint32_t n, const VkImageCopy *r) {
    bool sbc = si->ci.format >= 131 && si->ci.format <= 146, dbc = di->ci.format >= 131 && di->ci.format <= 146;
    if (sbc == dbc || !si->tex || !di->tex) return false;
    id<MTLTexture> s = RN_OBJ(id<MTLTexture>, si->tex), d = RN_OBJ(id<MTLTexture>, di->tex);
    if (s.textureType == MTLTextureType3D || d.textureType == MTLTextureType3D) return false;
    uint32_t bw, bh, bytes, ub, x1, x2;
    rn_block_of((sbc ? s : d).pixelFormat, &bw, &bh, &bytes);
    rn_block_of((sbc ? d : s).pixelFormat, &x1, &x2, &ub);
    if (bw != 4 || ub != bytes) return false;
    // each region: its blocks (columns, rows), layers; the buffer holds them all
    NSUInteger total = 0;
    for (uint32_t i = 0; i < n; i++) {
        uint32_t cols = sbc ? (r[i].extent.width + 3) / 4 : r[i].extent.width, rows = sbc ? (r[i].extent.height + 3) / 4 : r[i].extent.height;
        total += (NSUInteger)cols * rows * bytes * MAX(r[i].srcSubresource.layerCount, 1u);
    }
    if (!total) return true;
    id<MTLBuffer> buf = [RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newBufferWithLength:total options:MTLResourceStorageModePrivate];
    if (!buf) return false;
    void *bp = RN_RETAIN(buf);
    rn_resident(bp, true); rn_resident_commit();
    rn_wr_image(8, di);
    id<MTL4ComputeCommandEncoder> b = blit_on(cmd);
    NSUInteger off = 0;
    for (uint32_t i = 0; i < n; i++) {
        const VkImageCopy *c = &r[i];
        uint32_t sm = c->srcSubresource.mipLevel;
        if (sm >= s.mipmapLevelCount) continue;
        uint32_t cols = sbc ? (c->extent.width + 3) / 4 : c->extent.width, rows = sbc ? (c->extent.height + 3) / 4 : c->extent.height;
        NSUInteger lw = MAX(s.width >> sm, 1u), lh = MAX(s.height >> sm, 1u);   // the source level, in its texels
        NSUInteger w = MIN((NSUInteger)c->extent.width, lw - MIN((NSUInteger)c->srcOffset.x, lw));
        NSUInteger h = MIN((NSUInteger)c->extent.height, lh - MIN((NSUInteger)c->srcOffset.y, lh));
        for (uint32_t l = 0; l < MAX(c->srcSubresource.layerCount, 1u); l++) {
            if (w && h)
                [b copyFromTexture:s sourceSlice:c->srcSubresource.baseArrayLayer + l sourceLevel:sm sourceOrigin:MTLOriginMake(c->srcOffset.x, c->srcOffset.y, 0)
                        sourceSize:MTLSizeMake(w, h, 1) toBuffer:buf destinationOffset:off destinationBytesPerRow:(NSUInteger)cols * bytes destinationBytesPerImage:0];
            off += (NSUInteger)cols * rows * bytes;
        }
    }
    if (rn_m4) rn_enc_barrier(cmd->enc, RN_ENC_BLIT);
    else { rn_enc_end(cmd); b = blit_on(cmd); }
    off = 0;
    for (uint32_t i = 0; i < n; i++) {
        const VkImageCopy *c = &r[i];
        uint32_t sm = c->srcSubresource.mipLevel, dm = c->dstSubresource.mipLevel;
        uint32_t cols = sbc ? (c->extent.width + 3) / 4 : c->extent.width, rows = sbc ? (c->extent.height + 3) / 4 : c->extent.height;
        uint32_t nl = MAX(c->srcSubresource.layerCount, 1u);
        if (sm >= s.mipmapLevelCount || dm >= d.mipmapLevelCount) { off += (NSUInteger)cols * rows * bytes * nl; continue; }
        NSUInteger lw = MAX(d.width >> dm, 1u), lh = MAX(d.height >> dm, 1u);   // the destination level, in its texels
        NSUInteger ew = dbc ? (NSUInteger)cols * 4 : cols, eh = dbc ? (NSUInteger)rows * 4 : rows;
        NSUInteger w = MIN(ew, lw - MIN((NSUInteger)c->dstOffset.x, lw)), h = MIN(eh, lh - MIN((NSUInteger)c->dstOffset.y, lh));
        for (uint32_t l = 0; l < nl; l++) {
            if (w && h)
                [b copyFromBuffer:buf sourceOffset:off sourceBytesPerRow:(NSUInteger)cols * bytes sourceBytesPerImage:0 sourceSize:MTLSizeMake(w, h, 1)
                        toTexture:d destinationSlice:c->dstSubresource.baseArrayLayer + l destinationLevel:dm destinationOrigin:MTLOriginMake(c->dstOffset.x, c->dstOffset.y, 0)];
            off += (NSUInteger)cols * rows * bytes;
        }
    }
    rn_defer_retire(bp);
    uint64_t k = ++n_bc_copies;
    if (k == 1 || k % 1000 == 0)
        IDM_LOG("copy: %llu copies between a compressed image and an uncompressed one (format %u to %u, %u region(s) in this one) through a buffer\n",
                (unsigned long long)k, si->ci.format, di->ci.format, n);
    return true;
}
void VKAPI_CALL idm_CmdCopyImage(VkCommandBuffer cb, VkImage s, VkImageLayout sl, VkImage d, VkImageLayout dl, uint32_t n, const VkImageCopy *r) {
    VKCMD(cb); (void)sl; (void)dl; if (!cmd->mtl) return;
    if (idm_drawlog_active && n) idm_drawlog_note(ic, "CopyImage i%p to i%p, %ux%u (%u regions)", (void *)s, (void *)d, r[0].extent.width, r[0].extent.height, n);
    @autoreleasepool {
        if (s && d && copy_block_compatible(cmd, (RnImage *)s, (RnImage *)d, n, r)) return;
        rn_copy_image(U(cmd), U(s), U(d), n, U(r));
    }
}
void VKAPI_CALL idm_CmdCopyBufferToImage(VkCommandBuffer cb, VkBuffer b, VkImage im, VkImageLayout l, uint32_t n, const VkBufferImageCopy *r) {
    VKCMD(cb); (void)l; if (!cmd->mtl) return;
    if (idm_drawlog_active && n) idm_drawlog_note(ic, "CopyBufferToImage %p+%llu to i%p (%ux%u of the image), %ux%u at %d,%d level %u (%u regions)", (void *)b, (unsigned long long)r[0].bufferOffset, (void *)im, ((RnImage *)im)->ci.extent.width, ((RnImage *)im)->ci.extent.height, r[0].imageExtent.width, r[0].imageExtent.height, r[0].imageOffset.x, r[0].imageOffset.y, r[0].imageSubresource.mipLevel, n);
    @autoreleasepool { rn_copy_buffer_to_image(U(cmd), U(b), U(im), n, U(r)); }
}
static MTLBlitOption aspect_option(MTLPixelFormat pf, VkImageAspectFlags a) {
    if (pf != MTLPixelFormatDepth32Float_Stencil8) return MTLBlitOptionNone;
    return a & VK_IMAGE_ASPECT_STENCIL_BIT ? MTLBlitOptionStencilFromDepthStencil : MTLBlitOptionDepthFromDepthStencil;
}
void VKAPI_CALL idm_CmdCopyImageToBuffer(VkCommandBuffer cb, VkImage img, VkImageLayout l, VkBuffer buf, uint32_t n, const VkBufferImageCopy *r) {
    VKCMD(cb); (void)l;
    RnImage *im = (RnImage *)img; RnBuffer *bb = (RnBuffer *)buf;
    if (!cmd->mtl || !im || !im->tex || !bb || !bb->mtl) return;
    @autoreleasepool {
        id<MTLTexture> t = RN_OBJ(id<MTLTexture>, im->tex); id<MTLBuffer> d = RN_OBJ(id<MTLBuffer>, bb->mtl);
        uint32_t bw, bh, bytes; rn_block_of(t.pixelFormat, &bw, &bh, &bytes);
        bool is3d = t.textureType == MTLTextureType3D;
        id<MTL4ComputeCommandEncoder> b = nil;
        for (uint32_t i = 0; i < n; i++, r++) {
            uint32_t mip = r->imageSubresource.mipLevel;
            if (mip >= t.mipmapLevelCount) continue;
            uint32_t mw = MAX((uint32_t)t.width >> mip, 1u), mh = MAX((uint32_t)t.height >> mip, 1u), md = is3d ? MAX((uint32_t)t.depth >> mip, 1u) : 1;
            uint32_t x = r->imageOffset.x, y = r->imageOffset.y, z = is3d ? r->imageOffset.z : 0;
            uint32_t w = MIN(r->imageExtent.width, mw - MIN(x, mw)), h = MIN(r->imageExtent.height, mh - MIN(y, mh));
            uint32_t dd = MIN(MAX(r->imageExtent.depth, 1u), md - MIN(z, md));
            if (!w || !h || !dd) continue;
            uint32_t row = r->bufferRowLength ? r->bufferRowLength : r->imageExtent.width;
            uint32_t rows = r->bufferImageHeight ? r->bufferImageHeight : r->imageExtent.height;
            NSUInteger bpr = (NSUInteger)((row + bw - 1) / bw) * bytes, bpi = (NSUInteger)((rows + bh - 1) / bh) * bpr;
            uint32_t layers = is3d ? 1 : MAX(r->imageSubresource.layerCount, 1u);
            MTLBlitOption o = aspect_option(t.pixelFormat, r->imageSubresource.aspectMask);
            if (o == MTLBlitOptionStencilFromDepthStencil) { bpr = (NSUInteger)row; bpi = (NSUInteger)rows * bpr; }
            {   // the bytes it writes: past the end of the buffer? (the write watch)
                uint32_t ew = o == MTLBlitOptionStencilFromDepthStencil ? 1 : bw, eh = o == MTLBlitOptionStencilFromDepthStencil ? 1 : bh;
                uint64_t eb = o == MTLBlitOptionStencilFromDepthStencil ? 1 : bytes;
                uint64_t len = bpi * (layers - 1) + bpi * (dd - 1) + bpr * ((h + eh - 1) / eh - 1) + (uint64_t)((w + ew - 1) / ew) * eb;
                uint64_t who = (uint64_t)t.pixelFormat << 48 | (uint64_t)t.width << 24 | t.height;
                if (r->bufferOffset + len > bb->size) rn_wr_past(3, r->bufferOffset, len, bb->size, who);
                if (rn_wr_on) rn_wr_note(3, d.gpuAddress + bb->offset + r->bufferOffset, len, who);
            }
            for (uint32_t k = 0; k < layers; k++) {
                if (!b) b = blit_on(cmd);
                [b copyFromTexture:t sourceSlice:is3d ? 0 : r->imageSubresource.baseArrayLayer + k sourceLevel:mip sourceOrigin:MTLOriginMake(x, y, z)
                        sourceSize:MTLSizeMake(w, h, dd) toBuffer:d destinationOffset:bb->offset + r->bufferOffset + bpi * k
                 destinationBytesPerRow:bpr destinationBytesPerImage:bpi options:o];
            }
        }
    }
}
void VKAPI_CALL idm_CmdFillBuffer(VkCommandBuffer cb, VkBuffer buf, VkDeviceSize off, VkDeviceSize size, uint32_t data) {
    VKCMD(cb);
    if (idm_drawlog_active) idm_drawlog_note(ic, "FillBuffer %p+%llu, %llu bytes of %08x", (void *)buf, (unsigned long long)off, (unsigned long long)size, data);
    RnBuffer *bb = (RnBuffer *)buf;
    if (!cmd->mtl || !bb || !bb->mtl) return;
    if (size == VK_WHOLE_SIZE) size = (bb->size - off) & ~3ull;
    if (!size) return;
    if (nwbuf) { int k = watch_hit(bb, off, size); if (k >= 0) watch_writer(cmd->mtl, NULL, 0, "vkCmdFillBuffer %llu bytes of %08x at +%lld of binding %u's range", (unsigned long long)size, data, (long long)(off - wbuf[k].off), wbuf[k].binding); }
    @autoreleasepool {
        id<MTLBuffer> d = RN_OBJ(id<MTLBuffer>, bb->mtl);
        if (off + size > bb->size) rn_wr_past(1, off, size, bb->size, data);
        if (rn_wr_on) rn_wr_note(1, d.gpuAddress + bb->offset + off, size, data);
        id<MTL4ComputeCommandEncoder> b = blit_on(cmd);
        uint8_t b0 = data & 0xff;
        if (data == b0 * 0x01010101u) { [b fillBuffer:d range:NSMakeRange(bb->offset + off, size) value:b0]; return; }
        // a 32-bit pattern: written into the ring, copied from there in pieces
        for (VkDeviceSize done = 0; done < size;) {
            uint32_t part = (uint32_t)MIN(size - done, (VkDeviceSize)ARG_PIECE);
            uint8_t *cpu; id<MTLBuffer> __unsafe_unretained rb; bool own; uint64_t at = cmd_arg_alloc(ic, part, &cpu, &rb, &own);
            for (uint32_t k = 0; k < part / 4; k++) ((uint32_t *)cpu)[k] = data;
            [b copyFromBuffer:rb sourceOffset:at toBuffer:d destinationOffset:bb->offset + off + done size:part];
            done += part;
        }
    }
}
void VKAPI_CALL idm_CmdUpdateBuffer(VkCommandBuffer cb, VkBuffer buf, VkDeviceSize off, VkDeviceSize size, const void *data) {
    VKCMD(cb);
    if (idm_drawlog_active) idm_drawlog_note(ic, "UpdateBuffer %p+%llu, %llu bytes", (void *)buf, (unsigned long long)off, (unsigned long long)size);
    RnBuffer *bb = (RnBuffer *)buf;
    if (!cmd->mtl || !bb || !bb->mtl || !size) return;
    if (nwbuf) { int k = watch_hit(bb, off, size); if (k >= 0) watch_writer(cmd->mtl, NULL, 0, "vkCmdUpdateBuffer %llu bytes at +%lld of binding %u's range", (unsigned long long)size, (long long)(off - wbuf[k].off), wbuf[k].binding); }
    @autoreleasepool {
        uint8_t *cpu; id<MTLBuffer> __unsafe_unretained rb; bool own; uint64_t at = cmd_arg_alloc(ic, (uint32_t)size, &cpu, &rb, &own);
        memcpy(cpu, data, size);
        if (off + size > bb->size) rn_wr_past(2, off, size, bb->size, 0);
        if (rn_wr_on) rn_wr_note(2, RN_OBJ(id<MTLBuffer>, bb->mtl).gpuAddress + bb->offset + off, size, 0);
        [blit_on(cmd) copyFromBuffer:rb sourceOffset:at toBuffer:RN_OBJ(id<MTLBuffer>, bb->mtl) destinationOffset:bb->offset + off size:size];
    }
}

// ---------------- the driver's own shaders: scaled blits, clears inside a pass ----------------
static id<MTLLibrary> own_library(void) {
    static id<MTLLibrary> lib; static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *src = @"#include <metal_stdlib>\nusing namespace metal;\n"
            "struct VO { float4 p [[position]]; float2 uv; };\n"
            // one triangle over the viewport; uv runs from r.xy (top left) to r.zw (bottom right); z at buffer(1)
            "vertex VO idm_quad_vs(uint i [[vertex_id]], constant float4 &r [[buffer(0)]], constant float &z [[buffer(1)]]) {\n"
            "  float2 t = float2((i << 1) & 2, i & 2); VO o; o.p = float4(t * float2(2, -2) + float2(-1, 1), z, 1);\n"
            "  o.uv = mix(r.xy, r.zw, t); return o; }\n"
            "fragment float4 idm_blit_fs(VO i [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) {\n"
            "  return t.sample(s, i.uv, level(0)); }\n";
        NSError *err = nil;
        lib = [dev() newLibraryWithSource:src options:nil error:&err];
        if (!lib) IDM_LOG("own shaders: %s\n", err.localizedDescription.UTF8String);
    });
    return lib;
}
static id<MTLRenderPipelineState> blit_pipeline(MTLPixelFormat pf) {
    static NSMutableDictionary<NSNumber *, id<MTLRenderPipelineState>> *cache; static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&mu);
    if (!cache) cache = [NSMutableDictionary new];
    id<MTLRenderPipelineState> ps = cache[@(pf)];
    if (!ps) {
        MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = [own_library() newFunctionWithName:@"idm_quad_vs"];
        d.fragmentFunction = [own_library() newFunctionWithName:@"idm_blit_fs"];
        d.colorAttachments[0].pixelFormat = pf;
        NSError *err = nil;
        ps = [dev() newRenderPipelineStateWithDescriptor:d error:&err];
        if (ps) cache[@(pf)] = ps; else IDM_ONCE(8, "blit pipeline (format %lu): %s\n", (unsigned long)pf, err.localizedDescription.UTF8String);
    }
    pthread_mutex_unlock(&mu);
    return ps;
}
void VKAPI_CALL idm_CmdBlitImage(VkCommandBuffer cb, VkImage src, VkImageLayout sl, VkImage dst, VkImageLayout dl, uint32_t n, const VkImageBlit *r, VkFilter filter) {
    VKCMD(cb); (void)sl; (void)dl;
    if (idm_drawlog_active) idm_drawlog_note(ic, "BlitImage i%p to i%p (%u regions)", (void *)src, (void *)dst, n);
    RnImage *si = (RnImage *)src, *di = (RnImage *)dst;
    if (!cmd->mtl || !si || !di || !si->tex || !di->tex) return;
    if (rn_wr_on) rn_wr_image(11, di);
    @autoreleasepool {
        id<MTLTexture> s = RN_OBJ(id<MTLTexture>, si->tex), d = RN_OBJ(id<MTLTexture>, di->tex);
        if (idm_is_depth(d.pixelFormat) || s.textureType == MTLTextureType3D || d.textureType == MTLTextureType3D) {
            IDM_ONCE(4, "vkCmdBlitImage: depth or 3D images are not blitted\n"); return;
        }
        id<MTLRenderPipelineState> ps = blit_pipeline(d.pixelFormat);
        if (!ps) return;
        static id<MTLSamplerState> samplers[2]; static dispatch_once_t once;
        dispatch_once(&once, ^{
            for (int k = 0; k < 2; k++) {
                MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
                sd.minFilter = sd.magFilter = k ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
                sd.sAddressMode = sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
                sd.supportArgumentBuffers = YES;   // (Metal 4: bound by its resource id)
                samplers[k] = [dev() newSamplerStateWithDescriptor:sd];
            }
        });
        id<MTLSamplerState> smp = samplers[filter == VK_FILTER_LINEAR];
        for (uint32_t i = 0; i < n; i++, r++) {
            uint32_t sm = r->srcSubresource.mipLevel, dm = r->dstSubresource.mipLevel;
            if (sm >= s.mipmapLevelCount || dm >= d.mipmapLevelCount) continue;
            float sw = MAX((float)(s.width >> sm), 1.f), sh = MAX((float)(s.height >> sm), 1.f);
            int32_t dx0 = r->dstOffsets[0].x, dx1 = r->dstOffsets[1].x, dy0 = r->dstOffsets[0].y, dy1 = r->dstOffsets[1].y;
            float u0 = r->srcOffsets[0].x / sw, u1 = r->srcOffsets[1].x / sw, v0 = r->srcOffsets[0].y / sh, v1 = r->srcOffsets[1].y / sh;
            if (dx1 < dx0) { int32_t t = dx0; dx0 = dx1; dx1 = t; float f = u0; u0 = u1; u1 = f; }
            if (dy1 < dy0) { int32_t t = dy0; dy0 = dy1; dy1 = t; float f = v0; v0 = v1; v1 = f; }
            if (dx1 <= dx0 || dy1 <= dy0) continue;
            for (uint32_t l = 0; l < MAX(r->dstSubresource.layerCount, 1u); l++) {
                id<MTLTexture> sv = [s newTextureViewWithPixelFormat:s.pixelFormat textureType:MTLTextureType2D
                                                              levels:NSMakeRange(sm, 1) slices:NSMakeRange(r->srcSubresource.baseArrayLayer + l, 1)];
                MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[0].texture = d;
                rp.colorAttachments[0].level = dm;
                rp.colorAttachments[0].slice = r->dstSubresource.baseArrayLayer + l;
                rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                rn_enc_end(cmd);
                id<MTL4RenderCommandEncoder> e = (__bridge_transfer id<MTL4RenderCommandEncoder>)rn_cb_encoder(cmd->mtl, RN_ENC_RENDER, rp, NULL);
                rn_order_begin((__bridge void *)e, RN_ENC_RENDER);
                [e setRenderPipelineState:ps];
                [e setViewport:(MTLViewport){dx0, dy0, dx1 - dx0, dy1 - dy0, 0, 1}];
                float rect[4] = {u0, v0, u1, v1}, z = 0;
                rn_bind_address(NULL, NULL, RN_VERT, cmd_bytes(ic, rect, sizeof rect), 0);   // (the encoder has the thread's spare tables)
                rn_bind_address(NULL, NULL, RN_VERT, cmd_bytes(ic, &z, sizeof z), 1);
                rn_bind_texture(NULL, NULL, RN_FRAG, sv, 0);
                [(__bridge id<MTL4ArgumentTable>)rn_spare_tables()[RN_FRAG] setSamplerState:smp.gpuResourceID atIndex:0];
                [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                rn_defer_release(RN_RETAIN(sv));   // (Metal 4 command buffers don't keep it alive)
                rn_order_end((__bridge void *)e, RN_ENC_RENDER);
                [e endEncoding];
            }
        }
    }
}
// a resolve: a render pass over the multisampled image that stores it resolved, with no draw
void VKAPI_CALL idm_CmdResolveImage(VkCommandBuffer cb, VkImage src, VkImageLayout sl, VkImage dst, VkImageLayout dl, uint32_t n, const VkImageResolve *r) {
    VKCMD(cb); (void)sl; (void)dl;
    RnImage *si = (RnImage *)src, *di = (RnImage *)dst;
    if (!cmd->mtl || !si || !di || !si->tex || !di->tex) return;
    if (rn_wr_on) rn_wr_image(11, di);
    @autoreleasepool {
        id<MTLTexture> s = RN_OBJ(id<MTLTexture>, si->tex), d = RN_OBJ(id<MTLTexture>, di->tex);
        rn_enc_end(cmd);
        for (uint32_t i = 0; i < n; i++, r++) {
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            MTLRenderPassColorAttachmentDescriptor *c = rp.colorAttachments[0];
            c.texture = s; c.slice = r->srcSubresource.baseArrayLayer;
            c.resolveTexture = d; c.resolveLevel = r->dstSubresource.mipLevel; c.resolveSlice = r->dstSubresource.baseArrayLayer;
            c.loadAction = MTLLoadActionLoad; c.storeAction = MTLStoreActionStoreAndMultisampleResolve;
            id<MTL4RenderCommandEncoder> e = (__bridge_transfer id<MTL4RenderCommandEncoder>)rn_cb_encoder(cmd->mtl, RN_ENC_RENDER, rp, NULL);
            rn_order_begin((__bridge void *)e, RN_ENC_RENDER); rn_order_end((__bridge void *)e, RN_ENC_RENDER);
            [e endEncoding];
        }
    }
}
// clears outside a pass: a render pass per mip level and layer whose only work is its clear
static void clear_pass(RnCmd *cmd, MTLRenderPassDescriptor *rp) {
    rn_enc_end(cmd);
    idm_prof_render(cmd, rp, "(Kiln: a clear outside a pass)");
    id<MTL4RenderCommandEncoder> e = (__bridge_transfer id<MTL4RenderCommandEncoder>)rn_cb_encoder(cmd->mtl, RN_ENC_RENDER, rp, NULL);
    if (!e) { cmd->prof = -1; return; }
    rn_order_begin((__bridge void *)e, RN_ENC_RENDER);
    idm_prof_start(cmd, (__bridge void *)e); cmd->prof = -1;
    rn_order_end((__bridge void *)e, RN_ENC_RENDER);
    idm_prof_stop((__bridge void *)e);
    [e endEncoding];
}
static void each_subresource(id<MTLTexture> t, const VkImageSubresourceRange *r, void (^f)(uint32_t level, uint32_t slice, uint32_t plane)) {
    uint32_t levels = r->levelCount == VK_REMAINING_MIP_LEVELS ? (uint32_t)t.mipmapLevelCount - r->baseMipLevel : r->levelCount;
    bool is3d = t.textureType == MTLTextureType3D, cube = t.textureType == MTLTextureTypeCube || t.textureType == MTLTextureTypeCubeArray;
    uint32_t total = is3d ? 1 : (uint32_t)t.arrayLength * (cube ? 6 : 1);
    uint32_t layers = r->layerCount == VK_REMAINING_ARRAY_LAYERS ? total - r->baseArrayLayer : r->layerCount;
    for (uint32_t m = r->baseMipLevel; m < r->baseMipLevel + levels && m < t.mipmapLevelCount; m++) {
        uint32_t planes = is3d ? MAX((uint32_t)t.depth >> m, 1u) : 1;
        for (uint32_t l = r->baseArrayLayer; l < r->baseArrayLayer + layers && l < total; l++)
            for (uint32_t z = 0; z < planes; z++) f(m, l, z);
    }
}
void VKAPI_CALL idm_CmdClearColorImage(VkCommandBuffer cb, VkImage img, VkImageLayout l, const VkClearColorValue *v, uint32_t n, const VkImageSubresourceRange *r) {
    VKCMD(cb); (void)l;
    if (idm_drawlog_active) idm_drawlog_note(ic, "ClearColorImage i%p to %g,%g,%g,%g", (void *)img, v->float32[0], v->float32[1], v->float32[2], v->float32[3]);
    RnImage *im = (RnImage *)img;
    if (!cmd->mtl || !im || !im->tex) return;
    if (rn_wr_on) rn_wr_image(11, im);
    @autoreleasepool {
        id<MTLTexture> t = RN_OBJ(id<MTLTexture>, im->tex);
        if (!(t.usage & MTLTextureUsageRenderTarget)) { IDM_ONCE(8, "vkCmdClearColorImage: format %lu cannot be cleared\n", (unsigned long)t.pixelFormat); return; }
        MTLClearColor c = is_uint(t.pixelFormat) ? MTLClearColorMake(v->uint32[0], v->uint32[1], v->uint32[2], v->uint32[3])
                        : is_sint(t.pixelFormat) ? MTLClearColorMake(v->int32[0], v->int32[1], v->int32[2], v->int32[3])
                        : MTLClearColorMake(v->float32[0], v->float32[1], v->float32[2], v->float32[3]);
        for (uint32_t i = 0; i < n; i++)
            each_subresource(t, &r[i], ^(uint32_t level, uint32_t slice, uint32_t plane) {
                MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[0].texture = t; rp.colorAttachments[0].level = level;
                rp.colorAttachments[0].slice = t.textureType == MTLTextureType3D ? 0 : slice; rp.colorAttachments[0].depthPlane = plane;
                rp.colorAttachments[0].loadAction = MTLLoadActionClear; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                rp.colorAttachments[0].clearColor = c;
                clear_pass(cmd, rp);
            });
    }
}
void VKAPI_CALL idm_CmdClearDepthStencilImage(VkCommandBuffer cb, VkImage img, VkImageLayout l, const VkClearDepthStencilValue *v, uint32_t n, const VkImageSubresourceRange *r) {
    VKCMD(cb); (void)l;
    RnImage *im = (RnImage *)img;
    if (!cmd->mtl || !im || !im->tex) return;
    if (rn_wr_on) rn_wr_image(11, im);
    @autoreleasepool {
        id<MTLTexture> t = RN_OBJ(id<MTLTexture>, im->tex);
        for (uint32_t i = 0; i < n; i++) {
            VkImageAspectFlags a = r[i].aspectMask;
            each_subresource(t, &r[i], ^(uint32_t level, uint32_t slice, uint32_t plane) {
                (void)plane;
                MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                if (idm_is_depth(t.pixelFormat)) {
                    rp.depthAttachment.texture = t; rp.depthAttachment.level = level; rp.depthAttachment.slice = slice;
                    rp.depthAttachment.loadAction = a & VK_IMAGE_ASPECT_DEPTH_BIT ? MTLLoadActionClear : MTLLoadActionLoad;
                    rp.depthAttachment.storeAction = MTLStoreActionStore; rp.depthAttachment.clearDepth = v->depth;
                }
                if (idm_has_stencil(t.pixelFormat)) {
                    rp.stencilAttachment.texture = t; rp.stencilAttachment.level = level; rp.stencilAttachment.slice = slice;
                    rp.stencilAttachment.loadAction = a & VK_IMAGE_ASPECT_STENCIL_BIT ? MTLLoadActionClear : MTLLoadActionLoad;
                    rp.stencilAttachment.storeAction = MTLStoreActionStore; rp.stencilAttachment.clearStencil = v->stencil;
                }
                clear_pass(cmd, rp);
            });
        }
    }
}
// clears inside the open pass (rn_pass.m's depth rectangle, for colors too): a triangle over each rectangle, at the
// clear depth, writing only what is cleared
typedef struct ClearKey { uint32_t color[8], depth, stencil, samples, mask; } ClearKey;
static id<MTLRenderPipelineState> clear_pipeline(const ClearKey *k) {
    static struct { ClearKey k; void *ps; } cache[64]; static int n;
    static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&mu);
    id<MTLRenderPipelineState> ps = nil;
    for (int i = 0; i < n && !ps; i++) if (!memcmp(&cache[i].k, k, sizeof *k)) ps = RN_OBJ(id<MTLRenderPipelineState>, cache[i].ps);
    if (!ps) {
        // a fragment function that writes each cleared target with its value, typed for its format
        NSMutableString *src = [NSMutableString stringWithString:@"#include <metal_stdlib>\nusing namespace metal;\nstruct CO {\n"];
        bool any = false;
        for (int i = 0; i < 8; i++) if (k->color[i] && (k->mask >> i & 1)) {
            MTLPixelFormat f = (MTLPixelFormat)k->color[i];
            [src appendFormat:@"  %s c%d [[color(%d)]];\n", is_uint(f) ? "uint4" : is_sint(f) ? "int4" : "float4", i, i];
            any = true;
        }
        [src appendString:@"};\nfragment CO idm_clear_fs(constant uint4 *v [[buffer(0)]]) {\n  CO o;\n"];
        for (int i = 0; i < 8; i++) if (k->color[i] && (k->mask >> i & 1)) {
            MTLPixelFormat f = (MTLPixelFormat)k->color[i];
            [src appendFormat:@"  o.c%d = %s;\n", i, is_uint(f) ? [NSString stringWithFormat:@"v[%d]", i].UTF8String
                                                   : is_sint(f) ? [NSString stringWithFormat:@"as_type<int4>(v[%d])", i].UTF8String
                                                   : [NSString stringWithFormat:@"as_type<float4>(v[%d])", i].UTF8String];
        }
        [src appendString:@"  return o;\n}\n"];
        NSError *err = nil;
        id<MTLLibrary> fl = any ? [dev() newLibraryWithSource:src options:nil error:&err] : nil;
        if (any && !fl) IDM_ONCE(4, "clear shader: %s\n", err.localizedDescription.UTF8String);
        MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = [own_library() newFunctionWithName:@"idm_quad_vs"];
        if (fl) d.fragmentFunction = [fl newFunctionWithName:@"idm_clear_fs"];
        for (int i = 0; i < 8; i++) {
            d.colorAttachments[i].pixelFormat = (MTLPixelFormat)k->color[i];
            d.colorAttachments[i].writeMask = fl && (k->mask >> i & 1) ? MTLColorWriteMaskAll : MTLColorWriteMaskNone;
        }
        d.depthAttachmentPixelFormat = (MTLPixelFormat)k->depth; d.stencilAttachmentPixelFormat = (MTLPixelFormat)k->stencil;
        d.rasterSampleCount = MAX(k->samples, 1u);
        ps = [dev() newRenderPipelineStateWithDescriptor:d error:&err];
        if (!ps) IDM_ONCE(4, "clear pipeline: %s\n", err.localizedDescription.UTF8String);
        else if (n < 64) { cache[n].k = *k; cache[n].ps = RN_RETAIN(ps); n++; }
    }
    pthread_mutex_unlock(&mu);
    return ps;
}
static id<MTLDepthStencilState> clear_dss(bool depth, bool stencil) {
    static void *cache[4]; static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
    int k = depth | stencil << 1;
    pthread_mutex_lock(&mu);
    if (!cache[k]) {
        MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
        dd.depthCompareFunction = MTLCompareFunctionAlways; dd.depthWriteEnabled = depth;
        if (stencil) {
            MTLStencilDescriptor *s = [MTLStencilDescriptor new];
            s.stencilCompareFunction = MTLCompareFunctionAlways; s.depthStencilPassOperation = MTLStencilOperationReplace;
            dd.frontFaceStencil = s; dd.backFaceStencil = s;
        }
        cache[k] = RN_RETAIN([dev() newDepthStencilStateWithDescriptor:dd]);
    }
    pthread_mutex_unlock(&mu);
    return RN_OBJ(id<MTLDepthStencilState>, cache[k]);
}
void VKAPI_CALL idm_CmdClearAttachments(VkCommandBuffer cb, uint32_t na, const VkClearAttachment *a, uint32_t nr, const VkClearRect *r) {
    VKCMD(cb);
    if (idm_drawlog_active) idm_drawlog_note(ic, "ClearAttachments %u attachments, %u rectangles", na, nr);
    if (cmd->enc_kind != RN_ENC_RENDER || !ic->pass) return;
    @autoreleasepool {
        ClearKey k = {.depth = cmd->rt_depth, .stencil = cmd->rt_stencil, .samples = cmd->rt_samples};
        memcpy(k.color, cmd->rt_color, sizeof k.color);
        uint32_t v[8][4] = {{0}}; float z = 0; uint32_t sref = 0; bool depth = false, stencil = false;
        for (uint32_t i = 0; i < na; i++) {
            if (a[i].aspectMask & VK_IMAGE_ASPECT_COLOR_BIT && a[i].colorAttachment < 8) {
                k.mask |= 1u << a[i].colorAttachment; memcpy(v[a[i].colorAttachment], a[i].clearValue.color.uint32, 16);
            }
            if (a[i].aspectMask & VK_IMAGE_ASPECT_DEPTH_BIT && k.depth) { depth = true; z = a[i].clearValue.depthStencil.depth; }
            if (a[i].aspectMask & VK_IMAGE_ASPECT_STENCIL_BIT && k.stencil) { stencil = true; sref = a[i].clearValue.depthStencil.stencil; }
        }
        if (!k.mask && !depth && !stencil) return;
        id<MTLRenderPipelineState> ps = clear_pipeline(&k);
        id<MTL4RenderCommandEncoder> e = RN_OBJ(id<MTL4RenderCommandEncoder>, rn_render_enc(cmd));
        if (!ps || !e) return;
        cmd->rs.valid = false;   // the draws' cached state no longer holds
        [e setRenderPipelineState:ps];
        [e setDepthStencilState:clear_dss(depth, stencil)];
        [e setStencilReferenceValue:sref];
        [e setCullMode:MTLCullModeNone];
        [e setDepthBias:0 slopeScale:0 clamp:0];
        float full[4] = {0, 0, 1, 1};
        bind_bytes(ic, RN_VERT, full, sizeof full, 0);
        bind_bytes(ic, RN_VERT, &z, sizeof z, 1);
        bind_bytes(ic, RN_FRAG, v, sizeof v, 0);
        for (uint32_t i = 0; i < nr; i++) {
            int32_t x0 = MAX(r[i].rect.offset.x, 0), y0 = MAX(r[i].rect.offset.y, 0);
            int32_t x1 = MIN(r[i].rect.offset.x + (int32_t)r[i].rect.extent.width, (int32_t)cmd->rt_w);
            int32_t y1 = MIN(r[i].rect.offset.y + (int32_t)r[i].rect.extent.height, (int32_t)cmd->rt_h);
            if (x1 <= x0 || y1 <= y0) continue;
            [e setViewport:(MTLViewport){x0, y0, x1 - x0, y1 - y0, 0, 1}];
            [e setScissorRect:(MTLScissorRect){(NSUInteger)x0, (NSUInteger)y0, (NSUInteger)(x1 - x0), (NSUInteger)(y1 - y0)}];
            [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        }
    }
}

// ---------------- queries ----------------
void rn_query_set(void *pool, uint32_t i, uint64_t v);   // rn_query.m
// Occlusion queries answer "visible" (1) once the command buffer has run: the samples are not counted yet.
void VKAPI_CALL idm_CmdBeginQuery(VkCommandBuffer cb, VkQueryPool p, uint32_t q, VkQueryControlFlags f) { VKCMD(cb); (void)f; ic->occ_pool = (void *)p; ic->occ_query = q; }
void VKAPI_CALL idm_CmdEndQuery(VkCommandBuffer cb, VkQueryPool p, uint32_t q) {
    VKCMD(cb);
    ic->occ_pool = NULL;
    if (!cmd->mtl) return;
    void *pool = (void *)p;
    rn_cb_done(cmd->mtl, ^(double s0, double e0, NSError *err) { (void)s0; (void)e0; (void)err; rn_query_set(pool, q, 1); });
}
void VKAPI_CALL idm_CmdResetQueryPool(VkCommandBuffer cb, VkQueryPool p, uint32_t first, uint32_t n) { IDM_CALL(vkCmdResetQueryPool, U(cb), U(p), first, n); }
void VKAPI_CALL idm_CmdWriteTimestamp(VkCommandBuffer cb, VkPipelineStageFlagBits s, VkQueryPool p, uint32_t q) { IDM_CALL(vkCmdWriteTimestamp, U(cb), s, U(p), q); }
void VKAPI_CALL idm_CmdCopyQueryPoolResults(VkCommandBuffer cb, VkQueryPool p, uint32_t first, uint32_t n, VkBuffer b, VkDeviceSize off,
                                            VkDeviceSize stride, VkQueryResultFlags f) {
    IDM_CALL(vkCmdCopyQueryPoolResults, U(cb), U(p), first, n, U(b), off, stride, f);
}

// argument buffer memory by GPU address (rn_mtl.m's rn_bind_bytes on Metal 4; rn_draw.m)
// (rn_ring_buffer: the buffer this thread's last rn_ring_gpu memory is in, to bind or declare on Metal 3)
static __thread id<MTLBuffer> __unsafe_unretained ring_last;
uint64_t rn_ring_gpu(uint32_t size, uint8_t **cpu) { id<MTLBuffer> __unsafe_unretained b; uint64_t at = ring_alloc(size, cpu, &b); ring_last = b; return ring_address(b, at); }
void *rn_ring_buffer(void) { return (__bridge void *)(ring_last ?: ring); }
// rn_rt.m: one module's set encoded for a trace, at a GPU address (the trace kernel finds it through its table); its
// resources declared on the compute encoder. A large set is its argument buffer of its own, as for a dispatch.
uint64_t rn_rt_set(void *encp, const RnShaderInfo *si, uint32_t s, RnSet *set) {
    id<MTL4ComputeCommandEncoder> __unsafe_unretained e = (__bridge id<MTL4ComputeCommandEncoder>)encp;
    if (s >= RN_SETS || !si->set_size[s]) return 0;
    if (set && si->set_size[s] > BIG_SET) {
        uint32_t idx;
        id<MTLBuffer> __unsafe_unretained b = (__bridge id<MTLBuffer>)big_set(si, s, set, &idx);
        (void)e;
        return b ? b.gpuAddress : 0;   // (Metal 4: resident)
    }
    uint8_t *cpu; id<MTLBuffer> __unsafe_unretained rb;
    uint64_t at = ring_alloc(si->set_size[s], &cpu, &rb);
    memset(cpu, 0, si->set_size[s]);
    encode_set(cpu, ring_address(rb, at), si, s, set, NULL, NULL);
    return ring_address(rb, at);
}

// ---------------- the ring's marks, from the queue (swap.m) ----------------
void idm_submit_mark(void *last_cb) {
    static id<MTLSharedEvent> ev; static uint64_t v; static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&mu);
    if (!ev) ev = [dev() newSharedEvent];
    uint64_t value = ++v;
    (void)last_cb; rn_queue_signal((__bridge void *)ev, value);   // (Metal 4: called after the commit; the queue signals once it has run)
    rn_ring_mark((__bridge void *)ev, value);
    pthread_mutex_unlock(&mu);
    idm_drop_report(0);
}
