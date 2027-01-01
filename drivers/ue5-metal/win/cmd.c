/* What a command list records (../shared/stream.h). Descriptors that D3D12 reads at record time are copied into the
   record. */
#include "ue5m.h"

#define LIST(self) ((struct list *)(self))
#define PUT(self, op, type) ((type *)stream_put(&LIST(self)->s, op, sizeof(type)))

static void STDMETHODCALLTYPE cmd_ClearRenderTargetView(ID3D12GraphicsCommandList7 *self, D3D12_CPU_DESCRIPTOR_HANDLE rtv,
                                                        const FLOAT color[4], UINT nrects, const D3D12_RECT *rects) {
    struct op_clear *c = PUT(self, OP_CLEAR_RTV, struct op_clear);
    memset(c, 0, sizeof *c);
    memcpy(&c->view, (const void *)rtv.ptr, sizeof c->view);
    memcpy(c->color, color, sizeof c->color);
    if (nrects) { static LONG once; if (!InterlockedExchange(&once, 1)) ue5m_log("clears of parts of a target clear all of it"); }
}

static void STDMETHODCALLTYPE cmd_ClearDepthStencilView(ID3D12GraphicsCommandList7 *self, D3D12_CPU_DESCRIPTOR_HANDLE dsv,
                                                        D3D12_CLEAR_FLAGS flags, FLOAT depth, UINT8 stencil, UINT nrects,
                                                        const D3D12_RECT *rects) {
    struct op_clear *c = PUT(self, OP_CLEAR_DSV, struct op_clear);
    memset(c, 0, sizeof *c);
    memcpy(&c->view, (const void *)dsv.ptr, sizeof c->view);
    c->flags = flags; c->depth = depth; c->stencil = stencil;
}

static void STDMETHODCALLTYPE cmd_CopyBufferRegion(ID3D12GraphicsCommandList7 *self, ID3D12Resource *dst, UINT64 dst_offset,
                                                   ID3D12Resource *src, UINT64 src_offset, UINT64 size) {
    struct op_copy_buffer *c = PUT(self, OP_COPY_BUFFER, struct op_copy_buffer);
    c->dst = resource_from(dst)->handle; c->dst_offset = dst_offset;
    c->src = resource_from(src)->handle; c->src_offset = src_offset; c->size = size;
}

static void place(struct copy_place *p, const D3D12_TEXTURE_COPY_LOCATION *l) {
    struct resource *r = resource_from(l->pResource);
    memset(p, 0, sizeof *p);
    p->resource = r->handle;
    if (l->Type == D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT) {
        p->is_buffer = 1;
        p->offset = l->PlacedFootprint.Offset;
        p->format = l->PlacedFootprint.Footprint.Format;
        p->width = l->PlacedFootprint.Footprint.Width; p->height = l->PlacedFootprint.Footprint.Height;
        p->depth = l->PlacedFootprint.Footprint.Depth; p->row_pitch = l->PlacedFootprint.Footprint.RowPitch;
    } else {
        UINT mips = r->desc.MipLevels;
        UINT layers = r->desc.Dimension == D3D12_RESOURCE_DIMENSION_TEXTURE3D ? 1 : r->desc.DepthOrArraySize;
        UINT s = l->SubresourceIndex;
        p->mip = s % mips; p->slice = (s / mips) % layers;
        p->format = r->desc.Format;
        p->width = (UINT)(r->desc.Width >> p->mip); p->height = r->desc.Height >> p->mip;
        p->depth = r->desc.Dimension == D3D12_RESOURCE_DIMENSION_TEXTURE3D ? r->desc.DepthOrArraySize >> p->mip : 1;
        if (!p->width) p->width = 1; if (!p->height) p->height = 1; if (!p->depth) p->depth = 1;
        p->row_pitch = s / (mips * layers);   /* the plane, for a texture */
    }
}

static void STDMETHODCALLTYPE cmd_CopyTextureRegion(ID3D12GraphicsCommandList7 *self, const D3D12_TEXTURE_COPY_LOCATION *dst,
                                                    UINT x, UINT y, UINT z, const D3D12_TEXTURE_COPY_LOCATION *src,
                                                    const D3D12_BOX *box) {
    struct op_copy_texture *c = PUT(self, OP_COPY_TEXTURE, struct op_copy_texture);
    memset(c, 0, sizeof *c);
    place(&c->dst, dst); place(&c->src, src);
    c->x = x; c->y = y; c->z = z;
    if (box) { c->has_box = 1; memcpy(c->box, box, sizeof c->box); }
}

static void STDMETHODCALLTYPE cmd_CopyResource(ID3D12GraphicsCommandList7 *self, ID3D12Resource *dst, ID3D12Resource *src) {
    struct resource *d = resource_from(dst), *s = resource_from(src);
    if (d->desc.Dimension == D3D12_RESOURCE_DIMENSION_BUFFER) {
        cmd_CopyBufferRegion(self, dst, 0, src, 0, d->desc.Width < s->desc.Width ? d->desc.Width : s->desc.Width);
        return;
    }
    UINT n = d->desc.MipLevels * (d->desc.Dimension == D3D12_RESOURCE_DIMENSION_TEXTURE3D ? 1 : d->desc.DepthOrArraySize);
    for (UINT i = 0; i < n; i++) {
        D3D12_TEXTURE_COPY_LOCATION a = {.pResource = dst, .Type = D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, .SubresourceIndex = i};
        D3D12_TEXTURE_COPY_LOCATION b = {.pResource = src, .Type = D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, .SubresourceIndex = i};
        cmd_CopyTextureRegion(self, &a, 0, 0, 0, &b, NULL);
    }
}

/* Any barrier: the work after it sees the writes before it. Encoders already wait for each other (replay.m); inside
   a compute encoder this becomes a memory barrier between dispatches */
static void STDMETHODCALLTYPE cmd_ResourceBarrier(ID3D12GraphicsCommandList7 *self, UINT n, const D3D12_RESOURCE_BARRIER *b) {
    if (n) stream_put(&LIST(self)->s, OP_BARRIER, 0);
}

static void STDMETHODCALLTYPE cmd_BeginQuery(ID3D12GraphicsCommandList7 *self, ID3D12QueryHeap *heap, D3D12_QUERY_TYPE type, UINT i) { }

static void STDMETHODCALLTYPE cmd_EndQuery(ID3D12GraphicsCommandList7 *self, ID3D12QueryHeap *heap, D3D12_QUERY_TYPE type, UINT i) {
    struct op_query *q = PUT(self, OP_END_QUERY, struct op_query);
    memset(q, 0, sizeof *q);
    q->heap = query_heap_from(heap)->buffer; q->type = type; q->index = i;
}

static void STDMETHODCALLTYPE cmd_ResolveQueryData(ID3D12GraphicsCommandList7 *self, ID3D12QueryHeap *heap, D3D12_QUERY_TYPE type,
                                                   UINT first, UINT n, ID3D12Resource *dst, UINT64 offset) {
    struct op_query *q = PUT(self, OP_RESOLVE_QUERY, struct op_query);
    memset(q, 0, sizeof *q);
    struct query_heap *h = query_heap_from(heap);
    UINT per = h->desc.Type == D3D12_QUERY_HEAP_TYPE_PIPELINE_STATISTICS ? sizeof(D3D12_QUERY_DATA_PIPELINE_STATISTICS) :
               h->desc.Type == D3D12_QUERY_HEAP_TYPE_SO_STATISTICS ? sizeof(D3D12_QUERY_DATA_SO_STATISTICS) : 8;
    q->heap = h->buffer; q->type = type; q->index = first * per; q->count = n * per;
    q->dst = resource_from(dst)->handle; q->dst_offset = offset;
}

static void STDMETHODCALLTYPE cmd_DiscardResource(ID3D12GraphicsCommandList7 *self, ID3D12Resource *r, const D3D12_DISCARD_REGION *d) { }
static void STDMETHODCALLTYPE cmd_SetMarker(ID3D12GraphicsCommandList7 *self, UINT m, const void *d, UINT s) { }
static void STDMETHODCALLTYPE cmd_BeginEvent(ID3D12GraphicsCommandList7 *self, UINT m, const void *d, UINT s) { }
static void STDMETHODCALLTYPE cmd_EndEvent(ID3D12GraphicsCommandList7 *self) { }

void cmd_methods(ID3D12GraphicsCommandList7Vtbl *v) {
    v->ClearRenderTargetView = cmd_ClearRenderTargetView;
    v->ClearDepthStencilView = cmd_ClearDepthStencilView;
    v->CopyBufferRegion = cmd_CopyBufferRegion;
    v->CopyTextureRegion = cmd_CopyTextureRegion;
    v->CopyResource = cmd_CopyResource;
    v->ResourceBarrier = cmd_ResourceBarrier;
    v->BeginQuery = cmd_BeginQuery;
    v->EndQuery = cmd_EndQuery;
    v->ResolveQueryData = cmd_ResolveQueryData;
    v->DiscardResource = cmd_DiscardResource;
    v->SetMarker = cmd_SetMarker;
    v->BeginEvent = cmd_BeginEvent;
    v->EndEvent = cmd_EndEvent;
    void cmd_draw_methods(ID3D12GraphicsCommandList7Vtbl *v);
    cmd_draw_methods(v);
}

/* ---- state, root arguments, draws and dispatches ---- */

static void STDMETHODCALLTYPE cmd_SetPipelineState(ID3D12GraphicsCommandList7 *self, ID3D12PipelineState *ps) {
    struct pipeline *p = (struct pipeline *)ps;
    struct op_handle *h = PUT(self, OP_SET_PIPELINE, struct op_handle);
    h->handle = p ? p->handle : 0; h->a = p ? p->compute : 0;
}
static void set_rootsig(ID3D12GraphicsCommandList7 *self, ID3D12RootSignature *rs, int compute) {
    struct op_handle *h = PUT(self, OP_SET_ROOTSIG, struct op_handle);
    h->handle = rs ? ((struct rootsig *)rs)->handle : 0; h->a = compute;
}
static void STDMETHODCALLTYPE cmd_SetGraphicsRootSignature(ID3D12GraphicsCommandList7 *self, ID3D12RootSignature *rs) { set_rootsig(self, rs, 0); }
static void STDMETHODCALLTYPE cmd_SetComputeRootSignature(ID3D12GraphicsCommandList7 *self, ID3D12RootSignature *rs) { set_rootsig(self, rs, 1); }

static void STDMETHODCALLTYPE cmd_SetDescriptorHeaps(ID3D12GraphicsCommandList7 *self, UINT n, ID3D12DescriptorHeap *const *heaps) {
    struct op_heaps *h = PUT(self, OP_SET_HEAPS, struct op_heaps);
    memset(h, 0, sizeof *h);
    for (UINT i = 0; i < n; i++) {
        struct dheap *d = (struct dheap *)heaps[i];
        if (d->desc.Type == D3D12_DESCRIPTOR_HEAP_TYPE_SAMPLER) h->samplers = d->buffer; else h->views = d->buffer;
    }
}

static void root(ID3D12GraphicsCommandList7 *self, uint32_t op, int compute, UINT index, uint64_t value) {
    struct op_root *r = PUT(self, op, struct op_root);
    r->compute = compute; r->index = index; r->count = 0; r->offset = 0; r->value = value;
}
static void STDMETHODCALLTYPE cmd_SetComputeRootDescriptorTable(ID3D12GraphicsCommandList7 *self, UINT i, D3D12_GPU_DESCRIPTOR_HANDLE h) { root(self, OP_ROOT_TABLE, 1, i, h.ptr); }
static void STDMETHODCALLTYPE cmd_SetGraphicsRootDescriptorTable(ID3D12GraphicsCommandList7 *self, UINT i, D3D12_GPU_DESCRIPTOR_HANDLE h) { root(self, OP_ROOT_TABLE, 0, i, h.ptr); }
static void STDMETHODCALLTYPE cmd_SetComputeRootConstantBufferView(ID3D12GraphicsCommandList7 *self, UINT i, D3D12_GPU_VIRTUAL_ADDRESS a) { root(self, OP_ROOT_VIEW, 1, i, a); }
static void STDMETHODCALLTYPE cmd_SetGraphicsRootConstantBufferView(ID3D12GraphicsCommandList7 *self, UINT i, D3D12_GPU_VIRTUAL_ADDRESS a) { root(self, OP_ROOT_VIEW, 0, i, a); }
static void STDMETHODCALLTYPE cmd_SetComputeRootShaderResourceView(ID3D12GraphicsCommandList7 *self, UINT i, D3D12_GPU_VIRTUAL_ADDRESS a) { root(self, OP_ROOT_VIEW, 1, i, a); }
static void STDMETHODCALLTYPE cmd_SetGraphicsRootShaderResourceView(ID3D12GraphicsCommandList7 *self, UINT i, D3D12_GPU_VIRTUAL_ADDRESS a) { root(self, OP_ROOT_VIEW, 0, i, a); }
static void STDMETHODCALLTYPE cmd_SetComputeRootUnorderedAccessView(ID3D12GraphicsCommandList7 *self, UINT i, D3D12_GPU_VIRTUAL_ADDRESS a) { root(self, OP_ROOT_VIEW, 1, i, a); }
static void STDMETHODCALLTYPE cmd_SetGraphicsRootUnorderedAccessView(ID3D12GraphicsCommandList7 *self, UINT i, D3D12_GPU_VIRTUAL_ADDRESS a) { root(self, OP_ROOT_VIEW, 0, i, a); }

static void constants(ID3D12GraphicsCommandList7 *self, int compute, UINT index, UINT n, const void *data, UINT offset) {
    struct op_root *r = stream_put(&LIST(self)->s, OP_ROOT_CONSTANTS, sizeof *r + n * 4);
    r->compute = compute; r->index = index; r->count = n; r->offset = offset; r->value = 0;
    memcpy(r + 1, data, n * 4);
}
static void STDMETHODCALLTYPE cmd_SetComputeRoot32BitConstant(ID3D12GraphicsCommandList7 *self, UINT i, UINT v, UINT off) { constants(self, 1, i, 1, &v, off); }
static void STDMETHODCALLTYPE cmd_SetGraphicsRoot32BitConstant(ID3D12GraphicsCommandList7 *self, UINT i, UINT v, UINT off) { constants(self, 0, i, 1, &v, off); }
static void STDMETHODCALLTYPE cmd_SetComputeRoot32BitConstants(ID3D12GraphicsCommandList7 *self, UINT i, UINT n, const void *d, UINT off) { constants(self, 1, i, n, d, off); }
static void STDMETHODCALLTYPE cmd_SetGraphicsRoot32BitConstants(ID3D12GraphicsCommandList7 *self, UINT i, UINT n, const void *d, UINT off) { constants(self, 0, i, n, d, off); }

static void STDMETHODCALLTYPE cmd_IASetPrimitiveTopology(ID3D12GraphicsCommandList7 *self, D3D12_PRIMITIVE_TOPOLOGY t) {
    struct op_handle *h = PUT(self, OP_TOPOLOGY, struct op_handle); h->handle = 0; h->a = t;
}
static void STDMETHODCALLTYPE cmd_IASetVertexBuffers(ID3D12GraphicsCommandList7 *self, UINT first, UINT n, const D3D12_VERTEX_BUFFER_VIEW *v) {
    struct op_vertex_buffers *b = stream_put(&LIST(self)->s, OP_VERTEX_BUFFERS, sizeof *b + n * sizeof *v);
    b->first = first; b->count = n;
    if (v) memcpy(b + 1, v, n * sizeof *v); else memset(b + 1, 0, n * sizeof *v);
}
static void STDMETHODCALLTYPE cmd_IASetIndexBuffer(ID3D12GraphicsCommandList7 *self, const D3D12_INDEX_BUFFER_VIEW *v) {
    struct op_index_buffer *b = PUT(self, OP_INDEX_BUFFER, struct op_index_buffer);
    b->address = v ? v->BufferLocation : 0; b->size = v ? v->SizeInBytes : 0; b->format = v ? v->Format : 0;
}
static void STDMETHODCALLTYPE cmd_RSSetViewports(ID3D12GraphicsCommandList7 *self, UINT n, const D3D12_VIEWPORT *v) {
    struct op_rects *r = stream_put(&LIST(self)->s, OP_VIEWPORTS, sizeof *r + n * sizeof *v);
    r->count = n; memcpy(r + 1, v, n * sizeof *v);
}
static void STDMETHODCALLTYPE cmd_RSSetScissorRects(ID3D12GraphicsCommandList7 *self, UINT n, const D3D12_RECT *v) {
    struct op_rects *r = stream_put(&LIST(self)->s, OP_SCISSORS, sizeof *r + n * sizeof *v);
    r->count = n; memcpy(r + 1, v, n * sizeof *v);
}
static void STDMETHODCALLTYPE cmd_OMSetRenderTargets(ID3D12GraphicsCommandList7 *self, UINT n, const D3D12_CPU_DESCRIPTOR_HANDLE *rtvs,
                                                     BOOL range, const D3D12_CPU_DESCRIPTOR_HANDLE *dsv) {
    struct op_render_targets *t = PUT(self, OP_RENDER_TARGETS, struct op_render_targets);
    memset(t, 0, sizeof *t);
    t->count = n > 8 ? 8 : n;
    for (UINT i = 0; i < t->count; i++) {
        const void *src = range ? (const void *)(rtvs[0].ptr + (SIZE_T)i * 64) : (const void *)rtvs[i].ptr;
        memcpy(&t->color[i], src, sizeof t->color[i]);
    }
    if (dsv) { t->has_depth = 1; memcpy(&t->depth, (const void *)dsv->ptr, sizeof t->depth); }
}
static void STDMETHODCALLTYPE cmd_OMSetBlendFactor(ID3D12GraphicsCommandList7 *self, const FLOAT f[4]) {
    float *b = stream_put(&LIST(self)->s, OP_BLEND_FACTOR, 16);
    if (f) memcpy(b, f, 16); else { b[0] = b[1] = b[2] = b[3] = 1; }
}
static void STDMETHODCALLTYPE cmd_OMSetStencilRef(ID3D12GraphicsCommandList7 *self, UINT ref) {
    struct op_handle *h = PUT(self, OP_STENCIL_REF, struct op_handle); h->handle = 0; h->a = ref;
}
static void STDMETHODCALLTYPE cmd_OMSetDepthBounds(ID3D12GraphicsCommandList7 *self, FLOAT lo, FLOAT hi) {
    float *b = stream_put(&LIST(self)->s, OP_DEPTH_BOUNDS, 8); b[0] = lo; b[1] = hi;
}

static void STDMETHODCALLTYPE cmd_DrawInstanced(ID3D12GraphicsCommandList7 *self, UINT n, UINT inst, UINT first, UINT first_inst) {
    struct op_draw *d = PUT(self, OP_DRAW, struct op_draw);
    *d = (struct op_draw){n, inst, first, first_inst, 0, 0};
}
static void STDMETHODCALLTYPE cmd_DrawIndexedInstanced(ID3D12GraphicsCommandList7 *self, UINT n, UINT inst, UINT first, INT base, UINT first_inst) {
    struct op_draw *d = PUT(self, OP_DRAW_INDEXED, struct op_draw);
    *d = (struct op_draw){n, inst, first, first_inst, base, 0};
}
static void STDMETHODCALLTYPE cmd_Dispatch(ID3D12GraphicsCommandList7 *self, UINT x, UINT y, UINT z) {
    struct op_draw *d = PUT(self, OP_DISPATCH, struct op_draw);
    *d = (struct op_draw){x, y, z, 0, 0, 0};
}
static void STDMETHODCALLTYPE cmd_ExecuteIndirect(ID3D12GraphicsCommandList7 *self, ID3D12CommandSignature *sig, UINT max,
                                                  ID3D12Resource *args, UINT64 args_offset, ID3D12Resource *count, UINT64 count_offset) {
    struct cmdsig *c = (struct cmdsig *)sig;
    struct op_indirect *i = PUT(self, OP_EXECUTE_INDIRECT, struct op_indirect);
    memset(i, 0, sizeof *i);
    i->stride = c->stride; i->nargs = c->count > 8 ? 8 : c->count; i->max_count = max;
    i->args = resource_from(args)->handle; i->args_offset = args_offset;
    if (count) { i->count_buffer = resource_from(count)->handle; i->count_offset = count_offset; }
    memcpy(i->arg, c->args, i->nargs * sizeof i->arg[0]);
}
static void clear_uav(ID3D12GraphicsCommandList7 *self, D3D12_GPU_DESCRIPTOR_HANDLE gpu, D3D12_CPU_DESCRIPTOR_HANDLE cpu,
                      ID3D12Resource *res, const void *values, int is_float) {
    struct op_clear_uav *c = PUT(self, OP_CLEAR_UAV, struct op_clear_uav);
    memset(c, 0, sizeof *c);
    memcpy(c->gpu_entry, (const void *)cpu.ptr, sizeof c->gpu_entry);   /* the CPU copy holds the same entry */
    c->resource = resource_from(res)->handle;
    memcpy(c->values, values, 16); c->is_float = is_float;
}
static void STDMETHODCALLTYPE cmd_ClearUnorderedAccessViewUint(ID3D12GraphicsCommandList7 *self, D3D12_GPU_DESCRIPTOR_HANDLE g,
        D3D12_CPU_DESCRIPTOR_HANDLE c, ID3D12Resource *r, const UINT v[4], UINT n, const D3D12_RECT *rects) { clear_uav(self, g, c, r, v, 0); }
static void STDMETHODCALLTYPE cmd_ClearUnorderedAccessViewFloat(ID3D12GraphicsCommandList7 *self, D3D12_GPU_DESCRIPTOR_HANDLE g,
        D3D12_CPU_DESCRIPTOR_HANDLE c, ID3D12Resource *r, const FLOAT v[4], UINT n, const D3D12_RECT *rects) { clear_uav(self, g, c, r, v, 1); }

void cmd_draw_methods(ID3D12GraphicsCommandList7Vtbl *v) {
    v->SetPipelineState = cmd_SetPipelineState;
    v->SetGraphicsRootSignature = cmd_SetGraphicsRootSignature;
    v->SetComputeRootSignature = cmd_SetComputeRootSignature;
    v->SetDescriptorHeaps = cmd_SetDescriptorHeaps;
    v->SetComputeRootDescriptorTable = cmd_SetComputeRootDescriptorTable;
    v->SetGraphicsRootDescriptorTable = cmd_SetGraphicsRootDescriptorTable;
    v->SetComputeRootConstantBufferView = cmd_SetComputeRootConstantBufferView;
    v->SetGraphicsRootConstantBufferView = cmd_SetGraphicsRootConstantBufferView;
    v->SetComputeRootShaderResourceView = cmd_SetComputeRootShaderResourceView;
    v->SetGraphicsRootShaderResourceView = cmd_SetGraphicsRootShaderResourceView;
    v->SetComputeRootUnorderedAccessView = cmd_SetComputeRootUnorderedAccessView;
    v->SetGraphicsRootUnorderedAccessView = cmd_SetGraphicsRootUnorderedAccessView;
    v->SetComputeRoot32BitConstant = cmd_SetComputeRoot32BitConstant;
    v->SetGraphicsRoot32BitConstant = cmd_SetGraphicsRoot32BitConstant;
    v->SetComputeRoot32BitConstants = cmd_SetComputeRoot32BitConstants;
    v->SetGraphicsRoot32BitConstants = cmd_SetGraphicsRoot32BitConstants;
    v->IASetPrimitiveTopology = cmd_IASetPrimitiveTopology;
    v->IASetVertexBuffers = cmd_IASetVertexBuffers;
    v->IASetIndexBuffer = cmd_IASetIndexBuffer;
    v->RSSetViewports = cmd_RSSetViewports;
    v->RSSetScissorRects = cmd_RSSetScissorRects;
    v->OMSetRenderTargets = cmd_OMSetRenderTargets;
    v->OMSetBlendFactor = cmd_OMSetBlendFactor;
    v->OMSetStencilRef = cmd_OMSetStencilRef;
    v->OMSetDepthBounds = cmd_OMSetDepthBounds;
    v->DrawInstanced = cmd_DrawInstanced;
    v->DrawIndexedInstanced = cmd_DrawIndexedInstanced;
    v->Dispatch = cmd_Dispatch;
    v->ExecuteIndirect = cmd_ExecuteIndirect;
    v->ClearUnorderedAccessViewUint = cmd_ClearUnorderedAccessViewUint;
    v->ClearUnorderedAccessViewFloat = cmd_ClearUnorderedAccessViewFloat;
}
