// Plays a submission (the records of its command lists, ../shared/stream.h) into one Metal command buffer.
// Draws and dispatches follow the converter's runtime binding (metal_irconverter_runtime.h): the shader-visible heaps
// at 0 and 1, the root parameters (the top-level argument buffer) at 2, draw arguments at 4, the index type at 5, vertex
// buffers from 6. Shaders reach resources through the heaps, which Metal's hazard tracking does not see, so every
// encoder waits for the one before it (two fences on the queue, taking turns).
#include "ue5m_mac.h"
#include <mach/mach_time.h>
#define FMT_MTL(name) MTLPixelFormat##name
#include "../shared/formats.h"

_Atomic uint64_t ue5m_played, ue5m_skipped;
struct ue5m_prof ue5m_prof;
uint64_t ue5m_now_ns(void) {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return mach_absolute_time() * tb.numer / tb.denom;
}

enum { BIND_VIEWS = 0, BIND_SAMPLERS = 1, BIND_ROOT = 2, BIND_DRAW_ARGS = 4, BIND_UNIFORMS = 5, BIND_VERTEX = 6 };

struct vbv { uint64_t va; uint32_t size, stride; };     // D3D12_VERTEX_BUFFER_VIEW
struct stage_state {
    __unsafe_unretained UE5MPipeline *pipeline;
    __unsafe_unretained UE5MRootSig *rootsig;
    uint8_t root[1024];
    int root_dirty;
};

// what is open on the command buffer (at most one encoder at a time), and the state draws use
struct replay {
    __unsafe_unretained UE5MQueue *q;
    id<MTLCommandBuffer> cb;
    id<MTLBlitCommandEncoder> blit;
    char what[192]; int what_n, draws;        // UE5M_PROF_SPLIT: what the open command buffer holds
    id<MTLRenderCommandEncoder> render;
    id<MTLComputeCommandEncoder> compute;
    struct stage_state gfx, cmp;
    __unsafe_unretained id<MTLBuffer> views, samplers;
    struct op_render_targets rts;
    int pass_dirty, state_dirty, heaps_dirty;
    uint32_t vb_dirty, rt_w, rt_h;
    struct vbv vb[16];
    struct op_index_buffer ib;
    uint32_t topology;
    float viewport[16][6]; uint32_t nviewports;
    int32_t scissor[16][4]; uint32_t nscissors;
    float blend[4];
    uint32_t stencil_ref;
};

static void order_wait(struct replay *r, id<MTLCommandEncoder> e) {
    id<MTLFence> f = r->q->fence[r->q->fence_next & 1];
    if ([e conformsToProtocol:@protocol(MTLRenderCommandEncoder)])
        [(id<MTLRenderCommandEncoder>)e waitForFence:f beforeStages:MTLRenderStageVertex];
    else if ([e conformsToProtocol:@protocol(MTLComputeCommandEncoder)]) [(id<MTLComputeCommandEncoder>)e waitForFence:f];
    else [(id<MTLBlitCommandEncoder>)e waitForFence:f];
}
static id<MTLFence> order_next(struct replay *r) { return r->q->fence[++r->q->fence_next & 1]; }

static void end_encoders(struct replay *r) {
    if (r->blit) { [r->blit updateFence:order_next(r)]; [r->blit endEncoding]; r->blit = nil; }
    if (r->compute) { [r->compute updateFence:order_next(r)]; [r->compute endEncoding]; r->compute = nil; }
    if (r->render) {
        [r->render updateFence:order_next(r) afterStages:MTLRenderStageVertex | MTLRenderStageFragment];
        [r->render endEncoding]; r->render = nil;
    }
}
// UE5M_PROF_SPLIT=1 (trial): each render pass and each dispatch in a command buffer of its own, and those that take
// the GPU 2 ms or more are logged with their shaders, to find where a frame's GPU time goes
static int split_on(void) {
    static int on = -1;
    if (on < 0) { const char *v = getenv("UE5M_PROF_SPLIT"); on = v && *v == '1'; }
    return on;
}
static void note(struct replay *r, const char *fmt, ...) {
    if (r->what_n >= (int)sizeof r->what - 1) return;
    va_list ap; va_start(ap, fmt);
    int n = vsnprintf(r->what + r->what_n, sizeof r->what - r->what_n, fmt, ap);
    va_end(ap);
    if (n > 0) r->what_n = MIN(r->what_n + n, (int)sizeof r->what - 1);
}
static void cut(struct replay *r) {
    if (!split_on() || !r->what_n) return;
    end_encoders(r);
    if (r->draws) note(r, " (%d draws)", r->draws);
    NSString *what = [NSString stringWithUTF8String:r->what];
    r->cb.label = what;
    [r->cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
        double ms = (done.GPUEndTime - done.GPUStartTime) * 1e3;
        if (ms >= 2.0) ue5m_mlog("slow %.1f ms: %s", ms, what.UTF8String);
    }];
    [r->cb commit];
    r->cb = ue5m_command_buffer(r->q);
    r->what_n = 0; r->what[0] = 0; r->draws = 0;
}
static id<MTLBlitCommandEncoder> blit(struct replay *r) {
    if (!r->blit) { end_encoders(r); r->blit = [r->cb blitCommandEncoder]; order_wait(r, r->blit); ue5m_prof.blit_enc++; }
    return r->blit;
}
static id<MTLRenderCommandEncoder> render_pass(struct replay *r, MTLRenderPassDescriptor *p) {
    cut(r);
    end_encoders(r);
    r->render = [r->cb renderCommandEncoderWithDescriptor:p];
    order_wait(r, r->render);
    ue5m_prof.render_enc++;
    return r->render;
}

// a texture as a view describes it: in the view's format when that differs
static id<MTLTexture> view_texture(const struct rt_view *v) {
    id<MTLTexture> t = OBJ(id<MTLTexture>, v->texture);
    MTLPixelFormat pf = ue5m_format(v->format);
    if (pf != MTLPixelFormatInvalid && pf != t.pixelFormat && (t.usage & MTLTextureUsagePixelFormatView))
        return [t newTextureViewWithPixelFormat:pf];
    return t;
}
static void attach(MTLRenderPassAttachmentDescriptor *a, id<MTLTexture> t, const struct rt_view *v) {
    a.texture = t;
    a.level = v->mip;
    if (t.textureType == MTLTextureType3D) a.depthPlane = v->depth_plane;
    else a.slice = v->first_slice;
    a.storeAction = MTLStoreActionStore;
}

// a texture the program released before the work that names it was submitted: said, and the work skipped
static int dead(uint64_t handle, const char *what) {
    if (handle && ue5m_live(handle)) return 0;
    static long n;
    if (++n <= 10 || !(n % 1000)) ue5m_mlog("replay: %s names a %s texture (%llx): skipped (%ld)", what,
                                           handle ? "released" : "missing", (unsigned long long)handle, n);
    return 1;
}

static int clear_by_kernel(struct replay *r, id<MTLTexture> base, MTLPixelFormat pf, uint32_t mip, uint32_t first,
                           uint32_t slices, const float color[4]);
static int clear_by_draw(struct replay *r, id<MTLTexture> t, const struct rt_view *view, const float color[4]);
static __thread char clear_what[256];   // the last clear on this thread, said if its replay does not come back
static void clear_rtv(struct replay *r, const struct op_clear *c) {
    if (dead(c->view.texture, "a render target clear")) return;
    end_encoders(r);
    MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
    id<MTLTexture> t = view_texture(&c->view);
    id<MTLTexture> placed = OBJ(id<MTLTexture>, c->view.texture);
    // Apple's driver crashes in a render pass that clears a heap-placed target to black
    // (AGX::Framebuffer::isFastClearToBlackEOT2Allowed reads a null pointer): those are cleared by a kernel, or by
    // a draw when they take no shader writes
    if (placed.heap && (placed.usage & MTLTextureUsageShaderWrite) && placed.textureType != MTLTextureType3D &&
        clear_by_kernel(r, placed, t.pixelFormat, c->view.mip, c->view.first_slice, c->view.slices ? c->view.slices : 1, c->color))
        return;
    if (placed.heap && clear_by_draw(r, t, &c->view, c->color)) return;
    if (ue5m_log_on) {
        id<MTLTexture> base = OBJ(id<MTLTexture>, c->view.texture);
        snprintf(clear_what, sizeof clear_what, "clear %lux%lu type %lu format %lu (view %lu), usage %lx, %s, storage %lu, "
                 "mip %u slice %u+%u, color %g %g %g %g", (unsigned long)base.width, (unsigned long)base.height,
                 (unsigned long)base.textureType, (unsigned long)base.pixelFormat, (unsigned long)t.pixelFormat,
                 (unsigned long)base.usage, base.heap ? "placed" : "own memory", (unsigned long)base.storageMode,
                 c->view.mip, c->view.first_slice, c->view.slices, c->color[0], c->color[1], c->color[2], c->color[3]);
    }
    attach(p.colorAttachments[0], t, &c->view);
    p.colorAttachments[0].loadAction = MTLLoadActionClear;
    p.colorAttachments[0].clearColor = MTLClearColorMake(c->color[0], c->color[1], c->color[2], c->color[3]);
    if (c->view.slices > 1 && t.textureType != MTLTextureType3D) p.renderTargetArrayLength = c->view.slices;
    render_pass(r, p);
    end_encoders(r);
}

static void clear_dsv(struct replay *r, const struct op_clear *c) {
    if (dead(c->view.texture, "a depth clear")) return;
    end_encoders(r);
    MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
    id<MTLTexture> t = OBJ(id<MTLTexture>, c->view.texture);
    const struct format *f = format_of(c->view.format);
    int depth = !f || (f->kind & FK_DEPTH) || t.pixelFormat == MTLPixelFormatDepth32Float || t.pixelFormat == MTLPixelFormatDepth16Unorm;
    int stencil = t.pixelFormat == MTLPixelFormatDepth32Float_Stencil8;
    if (depth) {
        attach(p.depthAttachment, t, &c->view);
        p.depthAttachment.loadAction = (c->flags & 1) ? MTLLoadActionClear : MTLLoadActionLoad;
        p.depthAttachment.clearDepth = c->depth;
    }
    if (stencil) {
        attach(p.stencilAttachment, t, &c->view);
        p.stencilAttachment.loadAction = (c->flags & 2) ? MTLLoadActionClear : MTLLoadActionLoad;
        p.stencilAttachment.clearStencil = c->stencil;
    }
    if (c->view.slices > 1) p.renderTargetArrayLength = c->view.slices;
    render_pass(r, p);
    end_encoders(r);
}

static void copy_texture(struct replay *r, const struct op_copy_texture *c) {
    const struct copy_place *d = &c->dst, *s = &c->src;
    if ((!s->is_buffer && dead(s->resource, "a copy source")) || (!d->is_buffer && dead(d->resource, "a copy destination"))) return;
    uint32_t box[6] = {0, 0, 0, s->width, s->height, s->depth};
    if (c->has_box) memcpy(box, c->box, sizeof box);
    MTLSize size = MTLSizeMake(box[3] - box[0], box[4] - box[1], box[5] - box[2]);
    id<MTLBlitCommandEncoder> b = blit(r);
    if (s->is_buffer && d->is_buffer) { ue5m_mlog("replay: a footprint-to-footprint copy"); return; }
    if (s->is_buffer) {
        const struct format *f = format_of(s->format);
        uint32_t bytes = f ? f->bytes : 4, block = f ? f->block : 1;
        uint64_t rows = (s->height + block - 1) / block;
        uint64_t off = s->offset + (uint64_t)box[2] * s->row_pitch * rows + (box[1] / block) * (uint64_t)s->row_pitch +
                       (box[0] / block) * (uint64_t)bytes;
        id<MTLTexture> t = OBJ(id<MTLTexture>, d->resource);
        MTLBlitOption o = MTLBlitOptionNone;
        if (t.pixelFormat == MTLPixelFormatDepth32Float_Stencil8) o = d->row_pitch ? MTLBlitOptionStencilFromDepthStencil : MTLBlitOptionDepthFromDepthStencil;
        [b copyFromBuffer:OBJ(id<MTLBuffer>, s->resource) sourceOffset:off sourceBytesPerRow:s->row_pitch
            sourceBytesPerImage:(uint64_t)s->row_pitch * rows sourceSize:size toTexture:t
            destinationSlice:d->slice destinationLevel:d->mip destinationOrigin:MTLOriginMake(c->x, c->y, c->z) options:o];
    } else if (d->is_buffer) {
        const struct format *f = format_of(d->format);
        uint32_t bytes = f ? f->bytes : 4, block = f ? f->block : 1;
        uint64_t rows = (d->height + block - 1) / block;
        uint64_t off = d->offset + (uint64_t)c->z * d->row_pitch * rows + (c->y / block) * (uint64_t)d->row_pitch +
                       (c->x / block) * (uint64_t)bytes;
        id<MTLTexture> t = OBJ(id<MTLTexture>, s->resource);
        MTLBlitOption o = MTLBlitOptionNone;
        if (t.pixelFormat == MTLPixelFormatDepth32Float_Stencil8) o = s->row_pitch ? MTLBlitOptionStencilFromDepthStencil : MTLBlitOptionDepthFromDepthStencil;
        [b copyFromTexture:t sourceSlice:s->slice sourceLevel:s->mip sourceOrigin:MTLOriginMake(box[0], box[1], box[2])
            sourceSize:size toBuffer:OBJ(id<MTLBuffer>, d->resource) destinationOffset:off
            destinationBytesPerRow:d->row_pitch destinationBytesPerImage:(uint64_t)d->row_pitch * rows options:o];
    } else {
        [b copyFromTexture:OBJ(id<MTLTexture>, s->resource) sourceSlice:s->slice sourceLevel:s->mip
            sourceOrigin:MTLOriginMake(box[0], box[1], box[2]) sourceSize:size toTexture:OBJ(id<MTLTexture>, d->resource)
            destinationSlice:d->slice destinationLevel:d->mip destinationOrigin:MTLOriginMake(c->x, c->y, c->z)];
    }
}

// Timestamps are the CPU's clock when the submission is played (in ns, as GetTimestampFrequency says): increasing,
// never zero; not yet the GPU's own. Occlusion and statistics stay zero until draws come.
static void end_query(const struct op_query *q) {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    if (q->type != 2 /* TIMESTAMP */) return;
    uint64_t *at = (uint64_t *)OBJ(id<MTLBuffer>, q->heap).contents + q->index;
    *at = mach_absolute_time() * tb.numer / tb.denom;
}

// ---- draws and dispatches ----

static void set_rootsig(struct stage_state *s, UE5MRootSig *rs) {
    s->rootsig = rs;
    memset(s->root, 0, sizeof s->root);
    for (uint32_t k = 0; rs && k < rs->nstatic; k++)
        if (rs->static_offset[k] + 8 <= sizeof s->root) memcpy(s->root + rs->static_offset[k], &rs->static_value[k], 8);
    s->root_dirty = 1;
}
static void root_arg(struct replay *r, const struct record *rec, const struct op_root *o) {
    struct stage_state *s = o->compute ? &r->cmp : &r->gfx;
    UE5MRootSig *rs = s->rootsig;
    if (!rs || o->index >= rs->count) return;
    uint32_t at = rs->offset[o->index];
    if (rec->op == OP_ROOT_CONSTANTS) {
        at += 4 * o->offset;
        if (at + 4 * o->count <= sizeof s->root) memcpy(s->root + at, o + 1, 4 * o->count);
    } else if (at + 8 <= sizeof s->root) memcpy(s->root + at, &o->value, 8);
    s->root_dirty = 1;
}

static MTLPrimitiveType primitive(uint32_t t, int *ok) {
    *ok = 1;
    switch (t) {
    case 1: return MTLPrimitiveTypePoint;
    case 2: return MTLPrimitiveTypeLine;
    case 3: return MTLPrimitiveTypeLineStrip;
    case 5: return MTLPrimitiveTypeTriangleStrip;
    case 4: return MTLPrimitiveTypeTriangle;
    default: *ok = 0; return MTLPrimitiveTypeTriangle;
    }
}

// a render pass for the render targets set; loads and stores what is there
static int open_pass(struct replay *r) {
    MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
    uint32_t w = 0, h = 0, layers = 1;
    for (uint32_t i = 0; i < r->rts.count; i++) {
        const struct rt_view *v = &r->rts.color[i];
        if (!v->texture || dead(v->texture, "a render target")) continue;
        id<MTLTexture> t = view_texture(v);
        attach(p.colorAttachments[i], t, v);
        p.colorAttachments[i].loadAction = MTLLoadActionLoad;
        if (!w) { w = v->width; h = v->height; layers = v->slices; }
    }
    if (r->rts.has_depth && r->rts.depth.texture && !dead(r->rts.depth.texture, "a depth target")) {
        const struct rt_view *v = &r->rts.depth;
        id<MTLTexture> t = OBJ(id<MTLTexture>, v->texture);
        attach(p.depthAttachment, t, v);
        p.depthAttachment.loadAction = MTLLoadActionLoad;
        if (t.pixelFormat == MTLPixelFormatDepth32Float_Stencil8) {
            attach(p.stencilAttachment, t, v);
            p.stencilAttachment.loadAction = MTLLoadActionLoad;
        }
        if (!w) { w = v->width; h = v->height; layers = v->slices; }
    }
    if (!w) {   // no attachments: as large as the first viewport
        w = r->nviewports ? (uint32_t)(r->viewport[0][0] + r->viewport[0][2]) : 1;
        h = r->nviewports ? (uint32_t)(r->viewport[0][1] + r->viewport[0][3]) : 1;
        p.renderTargetWidth = w ? w : 1; p.renderTargetHeight = h ? h : 1;
        p.defaultRasterSampleCount = 1;
    }
    if (layers > 1) p.renderTargetArrayLength = layers;
    r->rt_w = w; r->rt_h = h;
    render_pass(r, p);
    if (split_on()) note(r, "pass %ux%u", w, h);
    r->pass_dirty = 0;
    r->state_dirty = r->heaps_dirty = r->gfx.root_dirty = 1;
    r->vb_dirty = ~0u;
    return r->render != nil;
}

static void flush_render(struct replay *r) {
    id<MTLRenderCommandEncoder> e = r->render;
    UE5MPipeline *pl = r->gfx.pipeline;
    if (r->state_dirty) {
        [e setRenderPipelineState:pl.render];
        if (pl.depth) [e setDepthStencilState:pl.depth];
        [e setCullMode:pl->cull];
        [e setFrontFacingWinding:pl->front_ccw ? MTLWindingCounterClockwise : MTLWindingClockwise];
        [e setTriangleFillMode:pl->wireframe ? MTLTriangleFillModeLines : MTLTriangleFillModeFill];
        [e setDepthClipMode:pl->depth_clip ? MTLDepthClipModeClip : MTLDepthClipModeClamp];
        [e setDepthBias:pl->depth_bias slopeScale:pl->slope_bias clamp:pl->depth_bias_clamp];
        MTLViewport vp[16]; MTLScissorRect sc[16];
        uint32_t nv = r->nviewports ? r->nviewports : 1, ns = r->nscissors ? r->nscissors : 1;
        for (uint32_t i = 0; i < nv; i++) {
            const float *v = r->viewport[i];
            vp[i] = r->nviewports ? (MTLViewport){v[0], v[1], v[2], v[3], v[4], v[5]} : (MTLViewport){0, 0, r->rt_w, r->rt_h, 0, 1};
        }
        for (uint32_t i = 0; i < ns; i++) {
            int32_t x0 = 0, y0 = 0, x1 = (int32_t)r->rt_w, y1 = (int32_t)r->rt_h;
            if (r->nscissors) {
                const int32_t *s = r->scissor[i];
                x0 = s[0] < 0 ? 0 : s[0]; y0 = s[1] < 0 ? 0 : s[1];
                x1 = s[2] > (int32_t)r->rt_w ? (int32_t)r->rt_w : s[2]; y1 = s[3] > (int32_t)r->rt_h ? (int32_t)r->rt_h : s[3];
                if (x0 > x1) x0 = x1; if (y0 > y1) y0 = y1;
            }
            sc[i] = (MTLScissorRect){(NSUInteger)x0, (NSUInteger)y0, (NSUInteger)(x1 - x0), (NSUInteger)(y1 - y0)};
        }
        [e setViewports:vp count:nv];
        [e setScissorRects:sc count:ns];
        [e setBlendColorRed:r->blend[0] green:r->blend[1] blue:r->blend[2] alpha:r->blend[3]];
        [e setStencilReferenceValue:r->stencil_ref];
        r->state_dirty = 0;
    }
    if (r->heaps_dirty) {
        if (r->views) { [e setVertexBuffer:r->views offset:0 atIndex:BIND_VIEWS]; [e setFragmentBuffer:r->views offset:0 atIndex:BIND_VIEWS]; }
        if (r->samplers) { [e setVertexBuffer:r->samplers offset:0 atIndex:BIND_SAMPLERS]; [e setFragmentBuffer:r->samplers offset:0 atIndex:BIND_SAMPLERS]; }
        r->heaps_dirty = 0;
    }
    if (r->gfx.root_dirty && r->gfx.rootsig && r->gfx.rootsig->size) {
        uint32_t n = MIN(r->gfx.rootsig->size, (uint32_t)sizeof r->gfx.root);
        [e setVertexBytes:r->gfx.root length:n atIndex:BIND_ROOT];
        [e setFragmentBytes:r->gfx.root length:n atIndex:BIND_ROOT];
        r->gfx.root_dirty = 0;
    }
    uint32_t slots = pl->vertex_slots & r->vb_dirty;
    for (uint32_t i = 0; slots >> i; i++) if (slots & (1u << i)) {
        uint64_t off = 0;
        id<MTLBuffer> b = r->vb[i].va ? ue5m_buffer_at(r->vb[i].va, &off) : nil;
        if (b) [e setVertexBuffer:b offset:off attributeStride:r->vb[i].stride atIndex:BIND_VERTEX + i];
        r->vb_dirty &= ~(1u << i);
    }
}

// a draw's state, ready on a render encoder; 0: the draw is skipped
static int ready_draw(struct replay *r) {
    UE5MPipeline *pl = r->gfx.pipeline;
    if (!pl || !pl.render) {
        static int said; if (!said) { said = 1; ue5m_mlog("replay: draws without a made pipeline are skipped"); }
        ue5m_skipped++;
        return 0;
    }
    if (r->pass_dirty || !r->render) { if (!open_pass(r)) return 0; }
    flush_render(r);
    ue5m_played++; ue5m_prof.draws++;
    return 1;
}

static void note_draw(struct replay *r, uint64_t verts) {
    if (!split_on()) return;
    UE5MPipeline *pl = r->gfx.pipeline;
    if (r->draws++ < 3) note(r, " vs %016llx ps %016llx x%llu", (unsigned long long)pl->hash[0], (unsigned long long)pl->hash[1],
                             (unsigned long long)verts);
}
static void draw(struct replay *r, const struct op_draw *d, int indexed) {
    if (!d->count || !d->instances || !ready_draw(r)) return;
    note_draw(r, (uint64_t)d->count * d->instances);
    int ok; MTLPrimitiveType pt = primitive(r->topology, &ok);
    if (!ok) { static int said; if (!said) { said = 1; ue5m_mlog("replay: topology %u is not drawn", r->topology); } return; }
    id<MTLRenderCommandEncoder> e = r->render;
    if (!indexed) {
        uint32_t args[4] = {d->count, d->instances, d->first, d->first_instance};
        uint16_t none = 0;
        [e setVertexBytes:args length:sizeof args atIndex:BIND_DRAW_ARGS];
        [e setVertexBytes:&none length:2 atIndex:BIND_UNIFORMS];
        [e drawPrimitives:pt vertexStart:d->first vertexCount:d->count instanceCount:d->instances baseInstance:d->first_instance];
        return;
    }
    uint64_t off = 0;
    id<MTLBuffer> ib = r->ib.address ? ue5m_buffer_at(r->ib.address, &off) : nil;
    if (!ib) return;
    MTLIndexType it = r->ib.format == 57 ? MTLIndexTypeUInt16 : MTLIndexTypeUInt32;
    uint32_t args[5] = {d->count, d->instances, d->first, (uint32_t)d->base_vertex, d->first_instance};
    uint16_t type = (uint16_t)(it + 1);
    [e setVertexBytes:args length:sizeof args atIndex:BIND_DRAW_ARGS];
    [e setVertexBytes:&type length:2 atIndex:BIND_UNIFORMS];
    [e drawIndexedPrimitives:pt indexCount:d->count indexType:it indexBuffer:ib
           indexBufferOffset:off + (uint64_t)d->first * (it == MTLIndexTypeUInt16 ? 2 : 4)
               instanceCount:d->instances baseVertex:d->base_vertex baseInstance:d->first_instance];
}

static id<MTLComputeCommandEncoder> compute_encoder(struct replay *r) {
    if (!r->compute) {
        end_encoders(r);
        r->compute = [r->cb computeCommandEncoder];
        order_wait(r, r->compute);
        ue5m_prof.compute_enc++;
        r->heaps_dirty = r->cmp.root_dirty = 1;
    }
    return r->compute;
}

// ---- ClearUnorderedAccessView{Uint,Float}: a fill for raw buffers, else a small kernel over the view ----

static NSString *const clear_source = @
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "struct P { uint4 u; float4 f; uint4 size; };\n"
    "kernel void fill(device uint *b [[buffer(0)]], constant P &p [[buffer(1)]], uint i [[thread_position_in_grid]])"
    " { if (i < p.size.x) b[i] = p.u.x; }\n"
    "#define K(T, N, V) \\\n"
    "kernel void c2d_##N(texture2d<T, access::write> t [[texture(0)]], constant P &p [[buffer(1)]], uint2 g [[thread_position_in_grid]])"
    " { if (g.x < p.size.x && g.y < p.size.y) t.write(V, g); } \\\n"
    "kernel void c2da_##N(texture2d_array<T, access::write> t [[texture(0)]], constant P &p [[buffer(1)]], uint3 g [[thread_position_in_grid]])"
    " { if (all(g < p.size.xyz)) t.write(V, g.xy, g.z); } \\\n"
    "kernel void c3d_##N(texture3d<T, access::write> t [[texture(0)]], constant P &p [[buffer(1)]], uint3 g [[thread_position_in_grid]])"
    " { if (all(g < p.size.xyz)) t.write(V, g); } \\\n"
    "kernel void cbuf_##N(texture_buffer<T, access::write> t [[texture(0)]], constant P &p [[buffer(1)]], uint g [[thread_position_in_grid]])"
    " { if (g < p.size.x) t.write(V, g); }\n"
    "K(float, f, p.f)\n"
    "K(uint, u, p.u)\n"
    "K(int, i, as_type<int4>(p.u))\n"
    "vertex float4 fill_vs(uint v [[vertex_id]]) { float2 p = float2((v << 1) & 2, v & 2); return float4(p * 2 - 1, 0, 1); }\n"
    "fragment float4 fill_f(constant P &p [[buffer(1)]]) { return p.f; }\n"
    "fragment uint4 fill_u(constant P &p [[buffer(1)]]) { return p.u; }\n"
    "fragment int4 fill_i(constant P &p [[buffer(1)]]) { return as_type<int4>(p.u); }\n";

static id<MTLLibrary> clear_library(void) {
    static id<MTLLibrary> lib;
    @synchronized ([UE5MPipeline class]) {
        if (!lib) {
            NSError *e = nil;
            lib = [ue5m_device newLibraryWithSource:clear_source options:nil error:&e];
            if (!lib) ue5m_mlog("clear kernels not made: %s", e.localizedDescription.UTF8String);
        }
        return lib;
    }
}
static id<MTLComputePipelineState> clear_kernel(NSString *name) {
    static NSMutableDictionary<NSString *, id<MTLComputePipelineState>> *made;
    id<MTLLibrary> lib = clear_library();
    if (!lib) return nil;
    @synchronized ([UE5MPipeline class]) {
        if (!made) made = [NSMutableDictionary new];
        id<MTLComputePipelineState> ps = made[name];
        if (!ps) {
            NSError *e = nil;
            ps = [ue5m_device newComputePipelineStateWithFunction:[lib newFunctionWithName:name] error:&e];
            if (ps) made[name] = ps; else ue5m_mlog("clear kernel %s: %s", name.UTF8String, e.localizedDescription.UTF8String);
        }
        return ps;
    }
}

static char sample_kind(MTLPixelFormat f) {       // 'u', 'i' or 'f': what a shader reads the format as
    switch (f) {
    case MTLPixelFormatR8Uint: case MTLPixelFormatR16Uint: case MTLPixelFormatRG8Uint: case MTLPixelFormatR32Uint:
    case MTLPixelFormatRG16Uint: case MTLPixelFormatRGBA8Uint: case MTLPixelFormatRGB10A2Uint: case MTLPixelFormatRG32Uint:
    case MTLPixelFormatRGBA16Uint: case MTLPixelFormatRGBA32Uint: return 'u';
    case MTLPixelFormatR8Sint: case MTLPixelFormatR16Sint: case MTLPixelFormatRG8Sint: case MTLPixelFormatR32Sint:
    case MTLPixelFormatRG16Sint: case MTLPixelFormatRGBA8Sint: case MTLPixelFormatRG32Sint: case MTLPixelFormatRGBA16Sint:
    case MTLPixelFormatRGBA32Sint: return 'i';
    default: return 'f';
    }
}

static void clear_uav(struct replay *r, const struct op_clear_uav *c) {
    // Float on an integer format converts the values; Uint on a float format writes their bits (D3D12's rules)
    struct { uint32_t u[4]; float f[4]; uint32_t size[4]; } prm;
    memcpy(prm.u, c->values, 16); memcpy(prm.f, c->values, 16);
    if (c->is_float)
        for (int i = 0; i < 4; i++) prm.u[i] = prm.f[i] <= 0 ? 0 : prm.f[i] >= 4294967295.0f ? 0xffffffffu : (uint32_t)prm.f[i];
    id obj = c->resource ? OBJ(id, c->resource) : nil;
    if (!c->gpu_entry[1]) {                            // a raw or structured buffer: its range as 32-bit values
        uint64_t off = 0, size = c->gpu_entry[2] & 0xffffffffull;
        id<MTLBuffer> b = ue5m_buffer_at(c->gpu_entry[0], &off);
        if (!b || !size) return;
        if (off + size > b.length) size = b.length - off;
        uint32_t v = prm.u[0];
        if ((v & 0xff) * 0x01010101u == v) {
            [blit(r) fillBuffer:b range:NSMakeRange(off, size) value:(uint8_t)v];
            return;
        }
        id<MTLComputePipelineState> k = clear_kernel(@"fill");
        if (!k) return;
        prm.size[0] = (uint32_t)(size / 4);
        id<MTLComputeCommandEncoder> e = compute_encoder(r);
        [e setComputePipelineState:k];
        [e setBuffer:b offset:off atIndex:0];
        [e setBytes:&prm length:sizeof prm atIndex:1];
        [e dispatchThreads:MTLSizeMake(prm.size[0], 1, 1) threadsPerThreadgroup:MTLSizeMake(MIN(256, prm.size[0]), 1, 1)];
        r->heaps_dirty = r->cmp.root_dirty = 1;
        return;
    }
    id<MTLTexture> t = obj ? ue5m_view_with_id(obj, c->gpu_entry[1]) : nil;
    if (!t) { static int said; if (!said++) ue5m_mlog("replay: a UAV clear's view was not found"); return; }
    const char *shape; MTLSize grid;
    switch (t.textureType) {
    case MTLTextureType2D: shape = "c2d"; grid = MTLSizeMake(t.width, t.height, 1); break;
    case MTLTextureType2DArray: shape = "c2da"; grid = MTLSizeMake(t.width, t.height, t.arrayLength); break;
    case MTLTextureType3D: shape = "c3d"; grid = MTLSizeMake(t.width, t.height, t.depth); break;
    case MTLTextureTypeTextureBuffer: shape = "cbuf"; grid = MTLSizeMake(t.width, 1, 1); break;
    default: { static int said; if (!said++) ue5m_mlog("replay: UAV clears of texture type %lu are not played yet", (unsigned long)t.textureType); return; }
    }
    char kind = sample_kind(t.pixelFormat);
    if (kind == 'i' && c->is_float) for (int i = 0; i < 4; i++) prm.u[i] = (uint32_t)(int32_t)prm.f[i];
    id<MTLComputePipelineState> k = clear_kernel([NSString stringWithFormat:@"%s_%c", shape, kind]);
    if (!k) return;
    prm.size[0] = (uint32_t)grid.width; prm.size[1] = (uint32_t)grid.height; prm.size[2] = (uint32_t)grid.depth;
    id<MTLComputeCommandEncoder> e = compute_encoder(r);
    [e setComputePipelineState:k];
    [e setTexture:t atIndex:0];
    [e setBytes:&prm length:sizeof prm atIndex:1];
    MTLSize tg = grid.height > 1 ? MTLSizeMake(8, 8, 1) : MTLSizeMake(64, 1, 1);
    [e dispatchThreads:grid threadsPerThreadgroup:tg];
    r->heaps_dirty = r->cmp.root_dirty = 1;
}

static int clear_by_kernel(struct replay *r, id<MTLTexture> base, MTLPixelFormat pf, uint32_t mip, uint32_t first,
                           uint32_t slices, const float color[4]) {
    float c[4] = {color[0], color[1], color[2], color[3]};
    if (pf != base.pixelFormat && !(base.usage & MTLTextureUsagePixelFormatView)) {
        // an sRGB view of a texture that has no views of other formats: the texture itself, the color encoded here
        if (pf == MTLPixelFormatBGRA8Unorm_sRGB || pf == MTLPixelFormatRGBA8Unorm_sRGB)
            for (int i = 0; i < 3; i++) c[i] = c[i] <= 0.0031308f ? c[i] * 12.92f : 1.055f * powf(c[i], 1 / 2.4f) - 0.055f;
        pf = base.pixelFormat;
    }
    uint32_t layers = base.textureType == MTLTextureType2DArray ? (uint32_t)base.arrayLength : 1;
    if (first >= layers) return 0;
    if (first + slices > layers) slices = layers - first;
    MTLTextureType type = slices > 1 ? MTLTextureType2DArray : MTLTextureType2D;
    id<MTLTexture> v = nil;
    if (pf == base.pixelFormat && mip == 0 && first == 0 && slices == layers && base.mipmapLevelCount == 1) v = base;
    else v = [base newTextureViewWithPixelFormat:pf textureType:type levels:NSMakeRange(mip, 1) slices:NSMakeRange(first, slices)];
    if (!v) { static int said; if (!said++) ue5m_mlog("replay: no view for a kernel clear (format %lu, usage %lx)", (unsigned long)pf, (unsigned long)base.usage); return 0; }
    char kind = sample_kind(pf);
    id<MTLComputePipelineState> k = clear_kernel([NSString stringWithFormat:@"%s_%c", v.textureType == MTLTextureType2DArray ? "c2da" : "c2d", kind]);
    if (!k) return 0;
    struct { uint32_t u[4]; float f[4]; uint32_t size[4]; } prm;
    for (int i = 0; i < 4; i++) {
        prm.f[i] = c[i];
        prm.u[i] = kind == 'i' ? (uint32_t)(int32_t)c[i] : c[i] <= 0 ? 0 : (uint32_t)c[i];
    }
    prm.size[0] = (uint32_t)v.width; prm.size[1] = (uint32_t)v.height; prm.size[2] = slices; prm.size[3] = 0;
    id<MTLComputeCommandEncoder> e = compute_encoder(r);
    [e setComputePipelineState:k];
    [e setTexture:v atIndex:0];
    [e setBytes:&prm length:sizeof prm atIndex:1];
    [e dispatchThreads:MTLSizeMake(v.width, v.height, slices) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    r->heaps_dirty = r->cmp.root_dirty = 1;
    return 1;
}

// a clear as a draw of the clear color over the whole target (no Clear load action: see clear_rtv)
static int clear_by_draw(struct replay *r, id<MTLTexture> t, const struct rt_view *view, const float color[4]) {
    static NSMutableDictionary<NSNumber *, id<MTLRenderPipelineState>> *made;
    id<MTLLibrary> lib = clear_library();
    if (!lib) return 0;
    id<MTLRenderPipelineState> ps;
    char kind = sample_kind(t.pixelFormat);
    @synchronized ([UE5MPipeline class]) {
        if (!made) made = [NSMutableDictionary new];
        ps = made[@(t.pixelFormat)];
        if (!ps) {
            MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
            d.vertexFunction = [lib newFunctionWithName:@"fill_vs"];
            d.fragmentFunction = [lib newFunctionWithName:[NSString stringWithFormat:@"fill_%c", kind]];
            d.colorAttachments[0].pixelFormat = t.pixelFormat;
            NSError *e = nil;
            ps = [ue5m_device newRenderPipelineStateWithDescriptor:d error:&e];
            if (!ps) { ue5m_mlog("clear draw for format %lu: %s", (unsigned long)t.pixelFormat, e.localizedDescription.UTF8String); return 0; }
            made[@(t.pixelFormat)] = ps;
        }
    }
    struct { uint32_t u[4]; float f[4]; uint32_t size[4]; } prm = {{0}};
    for (int i = 0; i < 4; i++) {
        prm.f[i] = color[i];
        prm.u[i] = kind == 'i' ? (uint32_t)(int32_t)color[i] : color[i] <= 0 ? 0 : (uint32_t)color[i];
    }
    uint32_t slices = view->slices ? view->slices : 1;
    if (t.textureType == MTLTextureType3D) slices = 1;
    for (uint32_t s = 0; s < slices; s++) {
        MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
        struct rt_view one = *view;
        one.first_slice = view->first_slice + s;
        attach(p.colorAttachments[0], t, &one);
        p.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        id<MTLRenderCommandEncoder> e = render_pass(r, p);
        [e setRenderPipelineState:ps];
        [e setFragmentBytes:&prm length:sizeof prm atIndex:1];
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        end_encoders(r);
    }
    return 1;
}

static int ready_dispatch(struct replay *r) {
    UE5MPipeline *pl = r->cmp.pipeline;
    if (!pl || !pl.compute) {
        static int said; if (!said) { said = 1; ue5m_mlog("replay: dispatches without a made pipeline are skipped"); }
        ue5m_skipped++;
        return 0;
    }
    id<MTLComputeCommandEncoder> e = compute_encoder(r);
    [e setComputePipelineState:pl.compute];
    if (r->heaps_dirty) {
        if (r->views) [e setBuffer:r->views offset:0 atIndex:BIND_VIEWS];
        if (r->samplers) [e setBuffer:r->samplers offset:0 atIndex:BIND_SAMPLERS];
        r->heaps_dirty = 0;
    }
    if (r->cmp.root_dirty && r->cmp.rootsig && r->cmp.rootsig->size) {
        [e setBytes:r->cmp.root length:MIN(r->cmp.rootsig->size, (uint32_t)sizeof r->cmp.root) atIndex:BIND_ROOT];
        r->cmp.root_dirty = 0;
    }
    ue5m_played++; ue5m_prof.dispatches++;
    return 1;
}

static void cut_dispatch(struct replay *r, const char *how, uint32_t x, uint32_t y, uint32_t z) {
    if (!split_on()) return;
    UE5MPipeline *pl = r->cmp.pipeline;
    note(r, "cs %016llx %s %ux%ux%u groups of %ux%ux%u", (unsigned long long)pl->hash[0], how, x, y, z, pl->tg[0], pl->tg[1], pl->tg[2]);
    cut(r);
}
static void dispatch(struct replay *r, uint32_t x, uint32_t y, uint32_t z) {
    if (!x || !y || !z || !ready_dispatch(r)) return;
    UE5MPipeline *pl = r->cmp.pipeline;
    [r->compute dispatchThreadgroups:MTLSizeMake(x, y, z) threadsPerThreadgroup:MTLSizeMake(pl->tg[0], pl->tg[1], pl->tg[2])];
    cut_dispatch(r, "direct", x, y, z);
}

// ExecuteIndirect: a signature of one draw, indexed draw or dispatch, without a count buffer, as Metal's indirect calls
// (D3D12's argument layouts are Metal's). Others are said once and skipped.
static void execute_indirect(struct replay *r, const struct op_indirect *o) {
    uint32_t type = o->nargs ? o->arg[o->nargs - 1].type : ~0u;
    if (o->nargs != 1 || o->count_buffer || type > 2) {
        static int said; if (!said) { said = 1; ue5m_mlog("replay: ExecuteIndirect with %u arguments (last %u)%s is not played yet",
                                                         o->nargs, type, o->count_buffer ? " and a count buffer" : ""); }
        return;
    }
    id<MTLBuffer> args = OBJ(id<MTLBuffer>, o->args);
    for (uint32_t i = 0; i < o->max_count; i++) {
        uint64_t at = o->args_offset + (uint64_t)i * o->stride;
        if (type == 2) {
            if (!ready_dispatch(r)) return;
            UE5MPipeline *pl = r->cmp.pipeline;
            [r->compute dispatchThreadgroupsWithIndirectBuffer:args indirectBufferOffset:at
                                         threadsPerThreadgroup:MTLSizeMake(pl->tg[0], pl->tg[1], pl->tg[2])];
            if (split_on()) {   // what the GPU will read, as the CPU sees it now (shared memory)
                const uint32_t *g = args.storageMode == MTLStorageModeShared ? (const uint32_t *)((const uint8_t *)args.contents + at) : NULL;
                cut_dispatch(r, "indirect (now)", g ? g[0] : 0, g ? g[1] : 0, g ? g[2] : 0);
            }
            continue;
        }
        if (!ready_draw(r)) return;
        int ok; MTLPrimitiveType pt = primitive(r->topology, &ok);
        if (!ok) return;
        note_draw(r, 0);
        id<MTLRenderCommandEncoder> e = r->render;
        [e setVertexBuffer:args offset:at atIndex:BIND_DRAW_ARGS];
        if (type == 0) {
            uint16_t none = 0;
            [e setVertexBytes:&none length:2 atIndex:BIND_UNIFORMS];
            [e drawPrimitives:pt indirectBuffer:args indirectBufferOffset:at];
        } else {
            uint64_t off = 0;
            id<MTLBuffer> ib = r->ib.address ? ue5m_buffer_at(r->ib.address, &off) : nil;
            if (!ib) return;
            MTLIndexType it = r->ib.format == 57 ? MTLIndexTypeUInt16 : MTLIndexTypeUInt32;
            uint16_t t16 = (uint16_t)(it + 1);
            [e setVertexBytes:&t16 length:2 atIndex:BIND_UNIFORMS];
            [e drawIndexedPrimitives:pt indexType:it indexBuffer:ib indexBufferOffset:off indirectBuffer:args indirectBufferOffset:at];
        }
    }
}

id<MTLCommandBuffer> ue5m_replay(UE5MQueue *q, id<MTLCommandBuffer> cb, const uint8_t *data, size_t size, uint32_t count) {
    // a replay that never came back (a crash Wine hands to the program as an exception): say where it stopped
    static __thread int in_replay; static __thread uint32_t last_op; static __thread const void *last_body;
    if (in_replay) {
        static long n;
        if (++n <= 10 || !(n % 100)) {
            ue5m_mlog("replay %ld did not come back: it stopped at record %u", n, last_op);
            if (last_op == OP_CLEAR_RTV) ue5m_mlog("  %s", clear_what);
            if (last_op == OP_CLEAR_UAV) {
                const struct op_clear_uav *c = last_body;
                ue5m_mlog("  clear: resource %llx, entry %llx %llx %llx, float %u", (unsigned long long)c->resource,
                          (unsigned long long)c->gpu_entry[0], (unsigned long long)c->gpu_entry[1], (unsigned long long)c->gpu_entry[2], c->is_float);
            }
        }
    }
    in_replay = 1;
    struct replay r = {.q = q, .cb = cb};
    size_t at = 0;
    const struct record *rec = NULL;
    // an exception (a Metal call refused) must not leave the command buffer uncommitted: the queue would fill up
    @try {
    while ((rec = stream_next(data, size, &at))) {
        const void *body = rec + 1;
        ue5m_prof.records++;
        last_op = rec->op; last_body = body;
        switch (rec->op) {
        case OP_BEGIN: case OP_END: {
            // each command list starts with D3D12's initial state
            end_encoders(&r);
            r.gfx.pipeline = r.cmp.pipeline = nil; r.gfx.rootsig = r.cmp.rootsig = nil;
            r.views = r.samplers = nil;
            memset(&r.rts, 0, sizeof r.rts);
            r.nviewports = r.nscissors = 0; r.topology = 0;
            r.blend[0] = r.blend[1] = r.blend[2] = r.blend[3] = 1; r.stencil_ref = 0;
            memset(r.vb, 0, sizeof r.vb); memset(&r.ib, 0, sizeof r.ib);
            r.pass_dirty = 1;
            break;
        }
        case OP_CLEAR_RTV: clear_rtv(&r, body); r.pass_dirty = 1; break;
        case OP_CLEAR_DSV: clear_dsv(&r, body); r.pass_dirty = 1; break;
        case OP_COPY_BUFFER: {
            const struct op_copy_buffer *c = body;
            [blit(&r) copyFromBuffer:OBJ(id<MTLBuffer>, c->src) sourceOffset:c->src_offset
                toBuffer:OBJ(id<MTLBuffer>, c->dst) destinationOffset:c->dst_offset size:c->size];
            r.pass_dirty = 1;
            break;
        }
        case OP_COPY_TEXTURE: copy_texture(&r, body); r.pass_dirty = 1; break;
        case OP_END_QUERY: end_query(body); break;
        case OP_RESOLVE_QUERY: {
            const struct op_query *qq = body;
            [blit(&r) copyFromBuffer:OBJ(id<MTLBuffer>, qq->heap) sourceOffset:qq->index
                toBuffer:OBJ(id<MTLBuffer>, qq->dst) destinationOffset:qq->dst_offset size:qq->count];
            r.pass_dirty = 1;
            break;
        }
        case OP_SET_PIPELINE: {
            const struct op_handle *h = body;
            UE5MPipeline *pl = h->handle ? OBJ(UE5MPipeline *, h->handle) : nil;
            if (h->a) r.cmp.pipeline = pl; else { r.gfx.pipeline = pl; r.state_dirty = 1; r.vb_dirty = ~0u; }
            break;
        }
        case OP_SET_ROOTSIG: {
            const struct op_handle *h = body;
            UE5MRootSig *rs = h->handle ? OBJ(UE5MRootSig *, h->handle) : nil;
            set_rootsig(h->a ? &r.cmp : &r.gfx, rs);
            break;
        }
        case OP_SET_HEAPS: {
            const struct op_heaps *h = body;
            r.views = h->views ? OBJ(id<MTLBuffer>, h->views) : nil;
            r.samplers = h->samplers ? OBJ(id<MTLBuffer>, h->samplers) : nil;
            r.heaps_dirty = 1;
            break;
        }
        case OP_ROOT_TABLE: case OP_ROOT_CONSTANTS: case OP_ROOT_VIEW: root_arg(&r, rec, body); break;
        case OP_VERTEX_BUFFERS: {
            const struct op_vertex_buffers *b = body;
            const struct vbv *v = (const struct vbv *)(b + 1);
            for (uint32_t i = 0; i < b->count && b->first + i < 16; i++) { r.vb[b->first + i] = v[i]; r.vb_dirty |= 1u << (b->first + i); }
            break;
        }
        case OP_INDEX_BUFFER: r.ib = *(const struct op_index_buffer *)body; break;
        case OP_TOPOLOGY: r.topology = (uint32_t)((const struct op_handle *)body)->a; break;
        case OP_VIEWPORTS: {
            const struct op_rects *o = body;
            r.nviewports = o->count < 16 ? o->count : 16;
            memcpy(r.viewport, o + 1, r.nviewports * sizeof r.viewport[0]);
            r.state_dirty = 1;
            break;
        }
        case OP_SCISSORS: {
            const struct op_rects *o = body;
            r.nscissors = o->count < 16 ? o->count : 16;
            memcpy(r.scissor, o + 1, r.nscissors * sizeof r.scissor[0]);
            r.state_dirty = 1;
            break;
        }
        case OP_RENDER_TARGETS: r.rts = *(const struct op_render_targets *)body; r.pass_dirty = 1; break;
        case OP_BLEND_FACTOR: memcpy(r.blend, body, 16); r.state_dirty = 1; break;
        case OP_STENCIL_REF: r.stencil_ref = (uint32_t)((const struct op_handle *)body)->a; r.state_dirty = 1; break;
        case OP_DRAW: draw(&r, body, 0); break;
        case OP_DRAW_INDEXED: draw(&r, body, 1); break;
        case OP_DISPATCH: { const struct op_draw *d = body; dispatch(&r, d->count, d->instances, d->first); break; }
        case OP_EXECUTE_INDIRECT: execute_indirect(&r, body); break;
        case OP_CLEAR_UAV: clear_uav(&r, body); r.pass_dirty = 1; break;
        case OP_BARRIER:
            // compute encoders run their dispatches one after another; draws in a pass are ordered by a barrier
            if (r.render) [r.render memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures
                                               afterStages:MTLRenderStageFragment beforeStages:MTLRenderStageVertex];
            break;
        default:
            if (rec->op < OP_COUNT) {
                static uint8_t said[OP_COUNT];
                if (!said[rec->op]) { said[rec->op] = 1; ue5m_mlog("replay: record %u is not played yet", rec->op); }
                break;
            }
            ue5m_mlog("replay: unknown record %u", rec->op);
            end_encoders(&r);
            in_replay = 0; return r.cb;
        }
    }
    cut(&r);
    end_encoders(&r);
    } @catch (NSException *x) {
        static long n;
        if (++n <= 20 || !(n % 1000))
            ue5m_mlog("replay: exception %ld at record %u: %s: %s", n, rec ? rec->op : ~0u, x.name.UTF8String, x.reason.UTF8String);
        @try { end_encoders(&r); } @catch (NSException *y) {
            // an encoder that cannot end: this command buffer cannot be committed; a new one carries the rest
            r.blit = nil; r.compute = nil; r.render = nil;
            r.cb = ue5m_command_buffer(q);
        }
    }
    in_replay = 0;
    return r.cb;
}
