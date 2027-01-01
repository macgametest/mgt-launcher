// A tessellated draw (cmd.m includes this; tess.m has the pipelines). Before the pass, or between its pieces (Vulkan
// allows no dispatch inside one, so a split changes no order): read the draw's arguments, vertex stage, control stage,
// count, sum, make the triangles. Then one indirect draw of them.
// Its memory belongs to the command buffer, which is not recorded again before the GPU is done with it. Several such
// draws in one take turns: the steps wait for the vertex stage before them.
typedef struct { uint64_t src, hdr, factors, offs, sums, corners, stats, pad; uint32_t indexed, isz, avail, cp, op, capp, capc, tgv, tgc, spacing, ccw, pad2; } TessP;
typedef struct TessMem { void *buf; uint64_t size; } TessMem;
static _Atomic uint32_t tess_capp = 32768, tess_capc = 6 << 20;   // patches and corners a draw has room for
static _Atomic uint64_t tess_draws;
void idm_split_ready(void) { idm_count_seen = true; }   // passes from now on can be split
static void tess_mem_free(void *m) { TessMem *t = m; if (!t) return; if (t->buf) rn_defer_retire(t->buf); free(t); }
static uint32_t *tess_stats(uint64_t *gpu) {   // the most patches and corners any draw asked for (the GPU writes them)
    static id<MTLBuffer> b; static dispatch_once_t once;
    dispatch_once(&once, ^{ b = [dev() newBufferWithLength:256 options:MTLResourceStorageModeShared]; memset(b.contents, 0, 256); rn_resident((__bridge void *)b, true); });
    *gpu = b.gpuAddress; return b.contents;
}
static uint32_t tess_room(_Atomic uint32_t *cap, uint32_t want, uint32_t top, const char *what) {
    uint32_t c = *cap;
    if (want > c) {
        uint32_t n = (uint32_t)MIN((uint64_t)want + want / 4, (uint64_t)top);
        if (n > c) { *cap = n; IDM_LOG("tessellation: a draw asked for %u %s, there was room for %u: %u from now on\n", want, what, c, n); c = n; }
        else IDM_ONCE(4, "tessellation: a draw asked for %u %s, there is room for %u: the rest is not drawn\n", want, what, c);
    }
    return c;
}
static id<MTL4ComputeCommandEncoder> pass_step(IdmCmd *ic, const char *name, MTLRenderPassDescriptor *__strong *resume) {   // as count_split does it
    RnCmd *cmd = &ic->rn;
    if (cmd->enc && !ic->store_deferred) { IDM_ONCE(4, "tessellation: this pass was opened before the first tessellated pipeline was made: its draw is left out\n"); return nil; }
    if (cmd->enc) {
        if (ic->has_list) list_end(ic);
        ic->resumed = true;
        id<MTL4RenderCommandEncoder> e = RN_OBJ(id<MTL4RenderCommandEncoder>, cmd->enc);
        pass_store(ic, e, true);
        MTLRenderPassDescriptor *r = [RN_OBJ(MTLRenderPassDescriptor *, ic->pass_rp) copy];
        for (int i = 0; i < 8; i++) if (r.colorAttachments[i].texture) r.colorAttachments[i].loadAction = MTLLoadActionLoad;
        if (r.depthAttachment.texture) r.depthAttachment.loadAction = MTLLoadActionLoad;
        if (r.stencilAttachment.texture) r.stencilAttachment.loadAction = MTLLoadActionLoad;
        *resume = r;
        RN_RELEASE(ic->pass_rp); ic->pass_rp = NULL; ic->store_deferred = false;
        [e updateFence:vertex_fence() afterEncoderStages:M4_VERTEX];
        rn_order_end(cmd->enc, RN_ENC_RENDER);
        idm_prof_stop(cmd->enc);
        [e endEncoding];
        RN_RELEASE(cmd->enc); cmd->enc = NULL;
        ic->arg_told_r = ic->arg_told_m = 0;
    }
    ic->arg_told_c = 0; ic->last_comp_pipe = NULL;
    id<MTL4ComputeCommandEncoder> ce = (__bridge_transfer id<MTL4ComputeCommandEncoder>)idm_prof_encoder(cmd, RN_ENC_COMPUTE, name, false);
    cmd->prof = -1;
    ic->vtx_free = false;   // the pass, or its next piece, waits for the steps with its vertex stage
    if (ce) { [ce waitForFence:vertex_fence() beforeEncoderStages:M4_WORK]; rn_order_begin((__bridge void *)ce, RN_ENC_COMPUTE); idm_prof_start(NULL, (__bridge void *)ce); }
    return ce;
}
static void tess_draw(IdmCmd *ic, uint64_t src, bool indexed) {   // src: the draw's arguments as Vulkan has them, on the GPU
    RnCmd *cmd = &ic->rn; const IdmTess *t = ic->gfx->tess;
    if (cmd->enc_kind != RN_ENC_RENDER) { st.no_enc++; return; }
    if (!ic->gfx->rn.mtl) { st.no_pipe++; return; }
    id<MTLBuffer> __unsafe_unretained ib = nil; uint64_t ioff = 0;
    if (indexed && !index_buffer(ic, &ib, &ioff)) return;
    uint64_t sg; const uint32_t *want = tess_stats(&sg);
    uint32_t np = tess_room(&tess_capp, want[0], 4u << 20, "patches"), nc = tess_room(&tess_capc, want[1], 64u << 20, "corners");
#define UP(x) (((uint64_t)(x) + 255) & ~255ull)
    uint64_t vb = UP((uint64_t)np * t->cp * t->vsize), cb = UP((uint64_t)np * t->op * t->csize), fb = UP((uint64_t)np * 8), ob = UP((uint64_t)np * 4), sb = UP(((uint64_t)np + 63) / 64 * 4);
    uint64_t size = 1024 + vb + cb + fb + ob + sb + UP((uint64_t)nc * 12);
#undef UP
    TessMem *m = ic->tess ?: (ic->tess = calloc(1, sizeof *m));
    if (!m) return;
    if (m->size < size) {
        if (m->buf) rn_defer_retire(m->buf);
        id<MTLBuffer> b = [dev() newBufferWithLength:size options:MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeUntracked];
        m->buf = b ? RN_RETAIN(b) : NULL; m->size = b ? size : 0;
        if (!b) { IDM_ONCE(4, "tessellation: no memory (%llu MB)\n", (unsigned long long)(size >> 20)); return; }
        b.label = @"kiln tessellation"; rn_resident(m->buf, true);
        IDM_ONCE(6, "tessellation: %llu MB for a command buffer (%u patches, %u corners)\n", (unsigned long long)(size >> 20), np, nc);
    }
    MTLRenderPassDescriptor *resume = nil;
    id<MTL4ComputeCommandEncoder> ce = pass_step(ic, "(Kiln: tessellation)", &resume);
    uint64_t hdr = RN_OBJ(id<MTLBuffer>, m->buf).gpuAddress, vo = hdr + 1024, co = vo + vb, fo = co + cb, oo = fo + fb, so = oo + ob, cr = so + sb;
    if (ce) {
        uint32_t isz = indexed ? (ic->ib32 ? 4 : 2) : 0;
        TessP p = {src, hdr, fo, oo, so, cr, sg, 0, indexed, isz, isz && ib.length > ioff ? (uint32_t)MIN((ib.length - ioff) / isz, 0xffffffffull) : 0,
                   t->cp, t->op, np, nc, t->vs_group, t->cs_group, t->spacing, t->ccw, 0};
        uint64_t pa = cmd_bytes(ic, &p, sizeof p); MTLSize one = MTLSizeMake(1, 1, 1);
#define KERNEL(k) [ce setComputePipelineState:RN_OBJ(id<MTLComputePipelineState>, idm_tess_kernel(k))]; rn_bind_address(NULL, cmd->at, RN_COMP, pa, 0)
#define NEXT() enc_barrier((__bridge void *)ce)
#define STAGE(si) bind_sets(ic, ce, cmd->at, si, RN_COMP, ic->gfx_sets, ic->gfx_dyn, NULL); arg_declare(ce, true, 0, &ic->arg_told_c); \
        if ((si)->push_index >= 0) bind_bytes(ic, RN_COMP, ic->push, sizeof ic->push, (uint32_t)(si)->push_index)
        KERNEL(0); [ce dispatchThreads:one threadsPerThreadgroup:one]; NEXT();
        [ce setComputePipelineState:RN_OBJ(id<MTLComputePipelineState>, t->vs_pso)]; STAGE(t->vs);
        rn_bind_address(NULL, cmd->at, RN_COMP, vo, 28); rn_bind_address(NULL, cmd->at, RN_COMP, hdr + 256, 20);
        rn_bind_address(NULL, cmd->at, RN_COMP, indexed ? ib.gpuAddress + ioff : hdr, 21);
        [ce dispatchThreadsWithIndirectBuffer:hdr]; NEXT();
        [ce setComputePipelineState:RN_OBJ(id<MTLComputePipelineState>, t->cs_pso)]; STAGE(t->cs);
        rn_bind_address(NULL, cmd->at, RN_COMP, vo, 22); rn_bind_address(NULL, cmd->at, RN_COMP, fo, 26);
        rn_bind_address(NULL, cmd->at, RN_COMP, co, 28); rn_bind_address(NULL, cmd->at, RN_COMP, hdr + 512, 29);
        [ce dispatchThreadsWithIndirectBuffer:hdr + 24]; NEXT();
        KERNEL(1); [ce dispatchThreadsWithIndirectBuffer:hdr + 48]; NEXT();
        KERNEL(2); [ce dispatchThreads:one threadsPerThreadgroup:one]; NEXT();
        KERNEL(3); [ce dispatchThreadsWithIndirectBuffer:hdr + 72];
#undef KERNEL
#undef NEXT
#undef STAGE
        rn_order_end((__bridge void *)ce, RN_ENC_COMPUTE); idm_prof_stop((__bridge void *)ce); [ce endEncoding];
    }
    if (resume) cmd->pend_rp = RN_RETAIN(resume);   // (the next draw opens it: rn_render_enc)
    if (!ce) return;
    id<MTL4RenderCommandEncoder> e = draw_prepare(ic, false, true);
    if (!e) return;
    static const int at[3] = {19, 22, 26}; const uint64_t what[3] = {cr, co, fo};
    for (int i = 0; i < 3; i++) { rn_bind_address(NULL, cmd->at, RN_VERT, what[i], (uint32_t)at[i]); ic->vb_dirty |= 1u << (30 - at[i]); }   // (a vertex buffer's place: set again later)
    [e drawPrimitives:MTLPrimitiveTypeTriangle indirectBuffer:hdr + 96];
    tess_draws++;
    IDM_ONCE(4, "pipeline %s: a tessellated draw (%u control points, spacing %u, %s)\n", ic->gfx->rn.name, t->op, t->spacing, t->ccw ? "ccw" : "cw");
}
static bool tess_direct(IdmCmd *ic, bool indexed, uint32_t a, uint32_t b, uint32_t c, uint32_t d, uint32_t e) {
    if (!ic->gfx || !ic->gfx->tess) return false;
    uint32_t v[5] = {a, b, c, d, e};
    @autoreleasepool { tess_draw(ic, cmd_bytes(ic, v, sizeof v), indexed); }
    return true;
}
static bool tess_indirect(IdmCmd *ic, bool indexed, RnBuffer *b, uint64_t off, uint32_t n, uint32_t stride) {
    if (!ic->gfx || !ic->gfx->tess) return false;
    @autoreleasepool { for (uint32_t i = 0; i < n; i++) tess_draw(ic, RN_OBJ(id<MTLBuffer>, b->mtl).gpuAddress + b->offset + off + (uint64_t)i * stride, indexed); }
    return true;
}
// KSA's frame generation (ksafg.m): between two draws of the open pass, its first colour target copied into to(target)
void idm_ksa_pass_copy(VkCommandBuffer cb, id<MTLTexture> (^to)(id<MTLTexture>)) {
    VKCMD(cb);
    if (!cmd->mtl || !cmd->enc || cmd->enc_kind != RN_ENC_RENDER || !ic->pass_rp || !ic->store_deferred) { IDM_ONCE(4, "ksa: the interface's mark found no pass to split\n"); return; }
    @autoreleasepool {
        MTLRenderPassColorAttachmentDescriptor *c = RN_OBJ(MTLRenderPassDescriptor *, ic->pass_rp).colorAttachments[0];
        id<MTLTexture> src = c.texture, dst = src && src.sampleCount == 1 && !c.resolveTexture ? to(src) : nil;
        if (!dst) { IDM_ONCE(4, "ksa: the interface's mark: a target that cannot be copied (%lu samples)\n", (unsigned long)src.sampleCount); return; }
        MTLRenderPassDescriptor *resume = nil;
        id<MTL4ComputeCommandEncoder> ce = pass_step(ic, "(Kiln: the scene without the interface)", &resume);
        if (ce) { [ce copyFromTexture:src toTexture:dst]; rn_order_end((__bridge void *)ce, RN_ENC_COMPUTE); idm_prof_stop((__bridge void *)ce); [ce endEncoding]; }
        if (resume) cmd->pend_rp = RN_RETAIN(resume);
    }
}
