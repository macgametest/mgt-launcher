/* Root signatures, command signatures, pipelines, and the shader-visible views (CBV, SRV, UAV, samplers).
   Pipelines are made on the Mac side through Apple's shader converter (mac/converter.m); with
   UE5M_DXIL_DIR=<Windows path> each shader's DXIL is saved there once (<hash>.<stage>.dxil), the corpus for converting
   offline (NOTE.md, rung 3). Views are the converter's 24-byte IRDescriptorTableEntry. */
#include "ue5m.h"
#include "../shared/pipeline.h"

static ID3D12RootSignatureVtbl rootsig_vtbl;
static ID3D12CommandSignatureVtbl cmdsig_vtbl;
static ID3D12PipelineStateVtbl pipeline_vtbl;
static const IID *const rootsig_iids[] = {&IID_ID3D12Object, &IID_ID3D12DeviceChild, &IID_ID3D12RootSignature, NULL};
static const IID *const cmdsig_iids[] = {&IID_ID3D12Object, &IID_ID3D12DeviceChild, &IID_ID3D12Pageable,
                                         &IID_ID3D12CommandSignature, NULL};
static const IID *const pipeline_iids[] = {&IID_ID3D12Object, &IID_ID3D12DeviceChild, &IID_ID3D12Pageable,
                                           &IID_ID3D12PipelineState, NULL};

static const char *const stage_names[ST_COUNT] = {"vs", "ps", "ds", "hs", "gs", "cs", "as", "ms"};

static uint64_t fnv1a(const void *data, SIZE_T n) {
    const BYTE *p = data; uint64_t h = 0xcbf29ce484222325ull;
    while (n--) { h ^= *p++; h *= 0x100000001b3ull; }
    return h;
}

static void save_dxil(int stage, const D3D12_SHADER_BYTECODE *code, uint64_t *hash) {
    static char dir[MAX_PATH]; static LONG once;
    if (!code || !code->pShaderBytecode || !code->BytecodeLength) return;
    *hash = fnv1a(code->pShaderBytecode, code->BytecodeLength);
    if (!InterlockedExchange(&once, 1)) {
        DWORD n = GetEnvironmentVariableA("UE5M_DXIL_DIR", dir, sizeof dir);
        if (!n || n >= sizeof dir) dir[0] = 0; else CreateDirectoryA(dir, NULL);
    }
    if (!dir[0]) return;
    char path[MAX_PATH + 40];
    snprintf(path, sizeof path, "%s\\%016llx.%s.dxil", dir, (unsigned long long)*hash, stage_names[stage]);
    HANDLE f = CreateFileA(path, GENERIC_WRITE, 0, NULL, CREATE_NEW, 0, NULL);
    if (f == INVALID_HANDLE_VALUE) return;
    DWORD w; WriteFile(f, code->pShaderBytecode, (DWORD)code->BytecodeLength, &w, NULL);
    CloseHandle(f);
}

/* ---- root signatures ---- */

static void rootsig_destroy(struct object *o) {
    struct rootsig *r = (struct rootsig *)o;
    if (r->handle) { struct uc_object a = {.handle = r->handle}; ue5m_call(UC_RELEASE, &a); }
    free(r->blob);
}
static HRESULT STDMETHODCALLTYPE dev_CreateRootSignature(ID3D12Device10 *self, UINT mask, const void *blob, SIZE_T size,
                                                         REFIID riid, void **out) {
    SIZE_T part;
    if (!rts0_find(blob, size, &part)) { TRACE("CreateRootSignature: no RTS0 part"); return ue5m_fail(E_INVALIDARG); }
    struct rootsig *r = calloc(1, sizeof *r);
    r->blob = malloc(size); memcpy(r->blob, blob, size); r->size = size;
    if (ue5m_gpu.converter) {
        struct uc_rootsig a = {.blob = blob, .size = size};
        if (ue5m_call(UC_ROOTSIG_CREATE, &a) || !a.handle) { ue5m_log("root signature: %s", a.error); free(r->blob); free(r); return ue5m_fail(E_INVALIDARG); }
        r->handle = a.handle;
    }
    object_init(&r->o, &rootsig_vtbl, (struct device *)self, rootsig_iids, rootsig_destroy);
    HRESULT hr = object_QueryInterface(r, riid, out);
    object_Release(r);
    return hr;
}

/* ---- command signatures (ExecuteIndirect's argument layout) ---- */

static void cmdsig_destroy(struct object *o) {
    struct cmdsig *c = (struct cmdsig *)o;
    free(c->args);
    if (c->rootsig) object_Release(c->rootsig);
}
static HRESULT STDMETHODCALLTYPE dev_CreateCommandSignature(ID3D12Device10 *self, const D3D12_COMMAND_SIGNATURE_DESC *d,
                                                            ID3D12RootSignature *rs, REFIID riid, void **out) {
    if (!out) return S_FALSE;
    struct cmdsig *c = calloc(1, sizeof *c);
    c->stride = d->ByteStride; c->count = d->NumArgumentDescs;
    c->args = calloc(c->count ? c->count : 1, sizeof *c->args);
    memcpy(c->args, d->pArgumentDescs, c->count * sizeof *c->args);
    if (rs) { c->rootsig = (struct rootsig *)rs; object_AddRef(c->rootsig); }
    TRACE("command signature: stride %u, %u arguments, last type %u", c->stride, c->count,
          c->count ? c->args[c->count - 1].Type : 0);
    object_init(&c->o, &cmdsig_vtbl, (struct device *)self, cmdsig_iids, cmdsig_destroy);
    HRESULT hr = object_QueryInterface(c, riid, out);
    object_Release(c);
    return hr;
}

/* ---- pipelines ---- */

static void pipeline_destroy(struct object *o) {
    struct pipeline *p = (struct pipeline *)o;
    if (p->handle) { struct uc_object a = {.handle = p->handle}; ue5m_call(UC_RELEASE, &a); }
    if (p->rootsig) object_Release(p->rootsig);
}

/* the parts of a pipeline, from either form of description */
struct parts {
    D3D12_SHADER_BYTECODE code[ST_COUNT];
    ID3D12RootSignature *rootsig;
    D3D12_BLEND_DESC blend;
    UINT sample_mask;
    D3D12_RASTERIZER_DESC raster;
    D3D12_DEPTH_STENCIL_DESC1 depth;
    D3D12_INPUT_LAYOUT_DESC input;
    D3D12_PRIMITIVE_TOPOLOGY_TYPE topology;
    UINT rt_count; DXGI_FORMAT rt_format[8], ds_format;
    DXGI_SAMPLE_DESC samples;
    BOOL compute;
};
static void parts_defaults(struct parts *p) {
    memset(p, 0, sizeof *p);
    for (int i = 0; i < 8; i++) p->blend.RenderTarget[i].RenderTargetWriteMask = D3D12_COLOR_WRITE_ENABLE_ALL,
        p->blend.RenderTarget[i].SrcBlend = p->blend.RenderTarget[i].SrcBlendAlpha = D3D12_BLEND_ONE,
        p->blend.RenderTarget[i].DestBlend = p->blend.RenderTarget[i].DestBlendAlpha = D3D12_BLEND_ZERO,
        p->blend.RenderTarget[i].BlendOp = p->blend.RenderTarget[i].BlendOpAlpha = D3D12_BLEND_OP_ADD;
    p->sample_mask = 0xffffffff;
    p->raster.FillMode = D3D12_FILL_MODE_SOLID; p->raster.CullMode = D3D12_CULL_MODE_BACK; p->raster.DepthClipEnable = TRUE;
    p->depth.DepthEnable = TRUE; p->depth.DepthWriteMask = D3D12_DEPTH_WRITE_MASK_ALL; p->depth.DepthFunc = D3D12_COMPARISON_FUNC_LESS;
    p->depth.StencilReadMask = p->depth.StencilWriteMask = 0xff;
    p->depth.FrontFace = p->depth.BackFace = (D3D12_DEPTH_STENCILOP_DESC){D3D12_STENCIL_OP_KEEP, D3D12_STENCIL_OP_KEEP,
                                                                          D3D12_STENCIL_OP_KEEP, D3D12_COMPARISON_FUNC_ALWAYS};
    p->topology = D3D12_PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE;
    p->samples.Count = 1;
}

static HRESULT pipeline_make(ID3D12Device10 *self, struct parts *pt, REFIID riid, void **out) {
    static LONG count, failed;
    struct pipeline *p = calloc(1, sizeof *p);
    p->compute = pt->compute;
    for (int s = 0; s < ST_COUNT; s++) save_dxil(s, &pt->code[s], &p->hash[s]);
    struct rootsig *rs = (struct rootsig *)pt->rootsig;
    if (ue5m_gpu.converter) {
        if (rs) { p->rootsig = rs; object_AddRef(rs); }
        else for (int s = 0; s < ST_COUNT && !rs; s++) if (pt->code[s].BytecodeLength) {
            /* no root signature given: the one inside the shader's DXBC container; the pipeline keeps that reference */
            ID3D12RootSignature *made = NULL;
            if (SUCCEEDED(ID3D12Device10_CreateRootSignature(self, 0, pt->code[s].pShaderBytecode, pt->code[s].BytecodeLength,
                                                             &IID_ID3D12RootSignature, (void **)&made)))
                p->rootsig = rs = (struct rootsig *)made;
        }
        size_t total = sizeof(struct pipe_desc);
        for (int s = 0; s < ST_COUNT; s++) total += (pt->code[s].BytecodeLength + 7) & ~7;
        BYTE *blob = calloc(1, total);
        struct pipe_desc *d = (struct pipe_desc *)blob;
        size_t at = sizeof *d;
        for (int s = 0; s < ST_COUNT; s++) if (pt->code[s].BytecodeLength) {
            d->shader_offset[s] = (uint32_t)at; d->shader_size[s] = (uint32_t)pt->code[s].BytecodeLength;
            memcpy(blob + at, pt->code[s].pShaderBytecode, pt->code[s].BytecodeLength);
            at += (pt->code[s].BytecodeLength + 7) & ~7;
        }
        d->compute = pt->compute;
        d->rt_count = pt->rt_count; for (int i = 0; i < 8; i++) d->rt_format[i] = pt->rt_format[i];
        d->ds_format = depth_dxgi(pt->ds_format);
        d->samples = pt->samples.Count ? pt->samples.Count : 1; d->sample_mask = pt->sample_mask;
        d->topology_type = pt->topology;
        d->alpha_to_coverage = pt->blend.AlphaToCoverageEnable; d->independent_blend = pt->blend.IndependentBlendEnable;
        for (int i = 0; i < 8; i++) {
            const D3D12_RENDER_TARGET_BLEND_DESC *b = &pt->blend.RenderTarget[pt->blend.IndependentBlendEnable ? i : 0];
            d->blend[i] = (struct pipe_blend){b->BlendEnable, b->SrcBlend, b->DestBlend, b->BlendOp, b->SrcBlendAlpha,
                                              b->DestBlendAlpha, b->BlendOpAlpha, b->RenderTargetWriteMask};
            if (b->LogicOpEnable) d->logic_op_enable = 1;
        }
        d->fill = pt->raster.FillMode; d->cull = pt->raster.CullMode; d->front_ccw = pt->raster.FrontCounterClockwise;
        d->depth_clip = pt->raster.DepthClipEnable; d->depth_bias = pt->raster.DepthBias;
        d->depth_bias_clamp = pt->raster.DepthBiasClamp; d->slope_scaled_depth_bias = pt->raster.SlopeScaledDepthBias;
        d->depth_enable = pt->depth.DepthEnable; d->depth_write = pt->depth.DepthWriteMask == D3D12_DEPTH_WRITE_MASK_ALL;
        d->depth_func = pt->depth.DepthFunc; d->stencil_enable = pt->depth.StencilEnable;
        d->stencil_read_mask = pt->depth.StencilReadMask; d->stencil_write_mask = pt->depth.StencilWriteMask;
        d->front = (struct pipe_stencil_face){pt->depth.FrontFace.StencilFailOp, pt->depth.FrontFace.StencilDepthFailOp,
                                              pt->depth.FrontFace.StencilPassOp, pt->depth.FrontFace.StencilFunc};
        d->back = (struct pipe_stencil_face){pt->depth.BackFace.StencilFailOp, pt->depth.BackFace.StencilDepthFailOp,
                                             pt->depth.BackFace.StencilPassOp, pt->depth.BackFace.StencilFunc};
        UINT next[16] = {0};
        for (UINT i = 0; i < pt->input.NumElements && i < 32; i++) {
            const D3D12_INPUT_ELEMENT_DESC *e = &pt->input.pInputElementDescs[i];
            struct pipe_element *x = &d->element[d->element_count++];
            snprintf(x->semantic, sizeof x->semantic, "%s", e->SemanticName);
            x->index = e->SemanticIndex; x->format = e->Format; x->slot = e->InputSlot < 16 ? e->InputSlot : 15;
            const struct format *f = format_of(e->Format);
            x->offset = e->AlignedByteOffset == D3D12_APPEND_ALIGNED_ELEMENT ? next[x->slot] : e->AlignedByteOffset;
            next[x->slot] = x->offset + (f ? f->bytes : 4);
            x->per_instance = e->InputSlotClass == D3D12_INPUT_CLASSIFICATION_PER_INSTANCE_DATA;
            x->step_rate = e->InstanceDataStepRate;
        }
        struct uc_pipeline a = {.rootsig = rs ? rs->handle : 0, .desc = blob, .size = total};
        int bad = ue5m_call(UC_PIPELINE_CREATE, &a) || !a.handle;
        free(blob);
        if (bad) {
            LONG n = InterlockedIncrement(&failed);
            if (n <= 20 || !(n % 100)) ue5m_log("pipeline not made (%ld so far): %s", n, a.error);
        } else p->handle = a.handle;
    } else if (rs) { p->rootsig = rs; object_AddRef(rs); }
    LONG n = InterlockedIncrement(&count);
    if (n == 1 || !(n % 500)) ue5m_log("%ld pipelines so far, %ld not made", n, failed);
    object_init(&p->o, &pipeline_vtbl, (struct device *)self, pipeline_iids, pipeline_destroy);
    HRESULT hr = object_QueryInterface(p, riid, out);
    object_Release(p);
    return hr;
}

static HRESULT STDMETHODCALLTYPE dev_CreateGraphicsPipelineState(ID3D12Device10 *self, const D3D12_GRAPHICS_PIPELINE_STATE_DESC *d,
                                                                 REFIID riid, void **out) {
    struct parts p; parts_defaults(&p);
    p.code[ST_VS] = d->VS; p.code[ST_PS] = d->PS; p.code[ST_DS] = d->DS; p.code[ST_HS] = d->HS; p.code[ST_GS] = d->GS;
    p.rootsig = d->pRootSignature; p.blend = d->BlendState; p.sample_mask = d->SampleMask; p.raster = d->RasterizerState;
    memcpy(&p.depth, &d->DepthStencilState, sizeof d->DepthStencilState);   /* DESC1 adds DepthBoundsTestEnable at the end */
    p.depth.DepthBoundsTestEnable = FALSE;
    p.input = d->InputLayout; p.topology = d->PrimitiveTopologyType;
    p.rt_count = d->NumRenderTargets; memcpy(p.rt_format, d->RTVFormats, sizeof p.rt_format);
    p.ds_format = d->DSVFormat; p.samples = d->SampleDesc;
    return pipeline_make(self, &p, riid, out);
}
static HRESULT STDMETHODCALLTYPE dev_CreateComputePipelineState(ID3D12Device10 *self, const D3D12_COMPUTE_PIPELINE_STATE_DESC *d,
                                                                REFIID riid, void **out) {
    struct parts p; parts_defaults(&p);
    p.compute = TRUE; p.code[ST_CS] = d->CS; p.rootsig = d->pRootSignature;
    return pipeline_make(self, &p, riid, out);
}
/* a pipeline state stream: subobjects, each a type then its data, at pointer alignment */
static HRESULT STDMETHODCALLTYPE dev_CreatePipelineState(ID3D12Device10 *self, const D3D12_PIPELINE_STATE_STREAM_DESC *d,
                                                         REFIID riid, void **out) {
    struct parts p; parts_defaults(&p);
    const BYTE *at = d->pPipelineStateSubobjectStream, *end = at + d->SizeInBytes;
    while (at + sizeof(UINT) <= end) {
        UINT t = *(const UINT *)at;
        /* each subobject is { type; data } aligned to a pointer: the data sits at its own alignment, 8 for data that
           holds a pointer (root signature, shaders, stream output, input layout, cached blob, view instancing), else 4 */
        int ptr = t == D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_ROOT_SIGNATURE || (t >= D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_VS &&
                  t <= D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_STREAM_OUTPUT) || t == D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_INPUT_LAYOUT ||
                  t == D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_CACHED_PSO || t == D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_VIEW_INSTANCING ||
                  t == D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_AS || t == D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_MS;
        const BYTE *data = at + (ptr ? sizeof(void *) : sizeof(UINT));
        SIZE_T size;
        int stage = -1;
        switch (t) {
        case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_ROOT_SIGNATURE: p.rootsig = *(ID3D12RootSignature *const *)data; size = sizeof(void *); break;
        case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_VS: stage = ST_VS; break;
        case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_PS: stage = ST_PS; break;
        case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_DS: stage = ST_DS; break;
        case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_HS: stage = ST_HS; break;
        case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_GS: stage = ST_GS; break;
        case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_CS: stage = ST_CS; p.compute = TRUE; break;
        case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_AS: stage = ST_AS; break;
        case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_MS: stage = ST_MS; break;
        case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_STREAM_OUTPUT: size = sizeof(D3D12_STREAM_OUTPUT_DESC); break;
        case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_BLEND: p.blend = *(const D3D12_BLEND_DESC *)data; size = sizeof(D3D12_BLEND_DESC); break;
        case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_SAMPLE_MASK: p.sample_mask = *(const UINT *)data; size = sizeof(UINT); break;
        case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_RASTERIZER: p.raster = *(const D3D12_RASTERIZER_DESC *)data; size = sizeof(D3D12_RASTERIZER_DESC); break;
        case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_DEPTH_STENCIL:
            memcpy(&p.depth, data, sizeof(D3D12_DEPTH_STENCIL_DESC)); p.depth.DepthBoundsTestEnable = FALSE;
            size = sizeof(D3D12_DEPTH_STENCIL_DESC); break;
        case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_INPUT_LAYOUT: p.input = *(const D3D12_INPUT_LAYOUT_DESC *)data; size = sizeof(D3D12_INPUT_LAYOUT_DESC); break;
        case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_IB_STRIP_CUT_VALUE: size = sizeof(UINT); break;
        case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_PRIMITIVE_TOPOLOGY: p.topology = *(const UINT *)data; size = sizeof(UINT); break;
        case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_RENDER_TARGET_FORMATS: {
            const UINT *f = (const UINT *)data;
            for (int i = 0; i < 8; i++) p.rt_format[i] = f[i];
            p.rt_count = f[8];
            size = 9 * sizeof(UINT); break;
        }
        case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_DEPTH_STENCIL_FORMAT: p.ds_format = *(const UINT *)data; size = sizeof(UINT); break;
        case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_SAMPLE_DESC: p.samples = *(const DXGI_SAMPLE_DESC *)data; size = sizeof(DXGI_SAMPLE_DESC); break;
        case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_NODE_MASK: size = sizeof(UINT); break;
        case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_CACHED_PSO: size = sizeof(D3D12_CACHED_PIPELINE_STATE); break;
        case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_FLAGS: size = sizeof(UINT); break;
        case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_DEPTH_STENCIL1: p.depth = *(const D3D12_DEPTH_STENCIL_DESC1 *)data; size = sizeof(D3D12_DEPTH_STENCIL_DESC1); break;
        case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_VIEW_INSTANCING: size = sizeof(D3D12_VIEW_INSTANCING_DESC); break;
        /* newer than these headers: DEPTH_STENCIL2 (two 20-byte stencil faces), RASTERIZER1 (float depth bias),
           RASTERIZER2 (line rasterization mode) */
        case 26: size = 60; break;
        case 27: size = 44; break;
        case 28: size = 40; break;
        default:
            ue5m_log("pipeline stream: subobject type %u not known, the rest is skipped", t);
            at = end; continue;
        }
        if (stage >= 0) { p.code[stage] = *(const D3D12_SHADER_BYTECODE *)data; size = sizeof(D3D12_SHADER_BYTECODE); }
        SIZE_T end = (SIZE_T)(data - at) + size;
        at += (end + sizeof(void *) - 1) & ~(sizeof(void *) - 1);
    }
    return pipeline_make(self, &p, riid, out);
}
static HRESULT STDMETHODCALLTYPE dev_CreatePipelineLibrary(ID3D12Device10 *self, const void *blob, SIZE_T size, REFIID riid, void **out) {
    if (out) *out = NULL;
    return DXGI_ERROR_UNSUPPORTED;
}
static HRESULT STDMETHODCALLTYPE pipeline_GetCachedBlob(ID3D12PipelineState *self, ID3DBlob **out) {
    *out = NULL; return DXGI_ERROR_UNSUPPORTED;
}

/* ---- the views a shader reads: IRDescriptorTableEntry (gpuVA, texture id, metadata) ---- */

struct entry { uint64_t gpu_va, texture, metadata; };
static void put_entry(D3D12_CPU_DESCRIPTOR_HANDLE at, uint64_t va, uint64_t tex, uint64_t meta) {
    struct entry e = {va, tex, meta};
    memcpy((void *)at.ptr, &e, sizeof e);
}
static void STDMETHODCALLTYPE dev_CreateConstantBufferView(ID3D12Device10 *self, const D3D12_CONSTANT_BUFFER_VIEW_DESC *d,
                                                           D3D12_CPU_DESCRIPTOR_HANDLE at) {
    put_entry(at, d ? d->BufferLocation : 0, 0, d ? d->SizeInBytes & 0xffffffff : 0);
}
/* a buffer view: raw and structured ones are an address and a size; typed ones need a texture over the buffer */
static void buffer_view(struct resource *r, int uav, UINT64 first, UINT n, UINT stride, BOOL raw, DXGI_FORMAT f,
                        D3D12_CPU_DESCRIPTOR_HANDLE at) {
    const struct format *fm = format_of(f);
    if (raw || stride || !fm) {
        UINT es = raw ? 4 : stride ? stride : 4;
        UINT64 size = (UINT64)n * es;
        put_entry(at, r->gpu_address + first * es, 0, size & 0xffffffff);
        return;
    }
    struct uc_view v = {.resource = r->handle, .kind = uav, .format = f, .dimension = 1, .first_element = first,
                        .elements = n, .stride = fm->bytes};
    if (ue5m_call(UC_VIEW_CREATE, &v)) { put_entry(at, 0, 0, 0); return; }
    memcpy((void *)at.ptr, v.entry, sizeof v.entry);
}
/* our view dimensions (uc_view.dimension): 1 buffer, 2 1D, 3 1D array, 4 2D, 5 2D array, 6 2DMS, 7 2DMS array,
   8 3D, 9 cube, 10 cube array */
static void texture_view(struct resource *r, int uav, DXGI_FORMAT f, UINT dim, UINT mip, UINT mips, UINT first, UINT count,
                         UINT plane, float min_lod, D3D12_CPU_DESCRIPTOR_HANDLE at) {
    struct uc_view v = {.resource = r->handle, .kind = uav, .format = f ? f : r->desc.Format, .dimension = dim,
                        .first_mip = mip, .mips = mips, .first_slice = first, .slices = count, .plane = plane, .min_lod = min_lod};
    if (ue5m_call(UC_VIEW_CREATE, &v)) { put_entry(at, 0, 0, 0); return; }
    memcpy((void *)at.ptr, v.entry, sizeof v.entry);
}
static UINT default_dim(const D3D12_RESOURCE_DESC *d) {
    switch (d->Dimension) {
    case D3D12_RESOURCE_DIMENSION_TEXTURE1D: return d->DepthOrArraySize > 1 ? 3 : 2;
    case D3D12_RESOURCE_DIMENSION_TEXTURE3D: return 8;
    default: return d->SampleDesc.Count > 1 ? (d->DepthOrArraySize > 1 ? 7 : 6) : (d->DepthOrArraySize > 1 ? 5 : 4);
    }
}
static void STDMETHODCALLTYPE dev_CreateShaderResourceView(ID3D12Device10 *self, ID3D12Resource *res,
        const D3D12_SHADER_RESOURCE_VIEW_DESC *d, D3D12_CPU_DESCRIPTOR_HANDLE at) {
    struct resource *r = res ? resource_from(res) : NULL;
    if (d && d->ViewDimension == D3D12_SRV_DIMENSION_RAYTRACING_ACCELERATION_STRUCTURE) {
        put_entry(at, d->RaytracingAccelerationStructure.Location, 0, 0); return;
    }
    if (!r) { put_entry(at, 0, 0, 0); return; }
    if (r->desc.Dimension == D3D12_RESOURCE_DIMENSION_BUFFER) {
        if (d && d->ViewDimension == D3D12_SRV_DIMENSION_BUFFER)
            buffer_view(r, 0, d->Buffer.FirstElement, d->Buffer.NumElements, d->Buffer.StructureByteStride,
                        !!(d->Buffer.Flags & D3D12_BUFFER_SRV_FLAG_RAW), d->Format, at);
        else put_entry(at, r->gpu_address, 0, r->desc.Width & 0xffffffff);
        return;
    }
    if (!d) { texture_view(r, 0, 0, default_dim(&r->desc), 0, ~0u, 0, ~0u, 0, 0, at); return; }
    switch (d->ViewDimension) {
    case D3D12_SRV_DIMENSION_TEXTURE1D: texture_view(r, 0, d->Format, 2, d->Texture1D.MostDetailedMip, d->Texture1D.MipLevels, 0, 1, 0, d->Texture1D.ResourceMinLODClamp, at); break;
    case D3D12_SRV_DIMENSION_TEXTURE1DARRAY: texture_view(r, 0, d->Format, 3, d->Texture1DArray.MostDetailedMip, d->Texture1DArray.MipLevels, d->Texture1DArray.FirstArraySlice, d->Texture1DArray.ArraySize, 0, d->Texture1DArray.ResourceMinLODClamp, at); break;
    case D3D12_SRV_DIMENSION_TEXTURE2D: texture_view(r, 0, d->Format, 4, d->Texture2D.MostDetailedMip, d->Texture2D.MipLevels, 0, 1, d->Texture2D.PlaneSlice, d->Texture2D.ResourceMinLODClamp, at); break;
    case D3D12_SRV_DIMENSION_TEXTURE2DARRAY: texture_view(r, 0, d->Format, 5, d->Texture2DArray.MostDetailedMip, d->Texture2DArray.MipLevels, d->Texture2DArray.FirstArraySlice, d->Texture2DArray.ArraySize, d->Texture2DArray.PlaneSlice, d->Texture2DArray.ResourceMinLODClamp, at); break;
    case D3D12_SRV_DIMENSION_TEXTURE2DMS: texture_view(r, 0, d->Format, 6, 0, 1, 0, 1, 0, 0, at); break;
    case D3D12_SRV_DIMENSION_TEXTURE2DMSARRAY: texture_view(r, 0, d->Format, 7, 0, 1, d->Texture2DMSArray.FirstArraySlice, d->Texture2DMSArray.ArraySize, 0, 0, at); break;
    case D3D12_SRV_DIMENSION_TEXTURE3D: texture_view(r, 0, d->Format, 8, d->Texture3D.MostDetailedMip, d->Texture3D.MipLevels, 0, 1, 0, d->Texture3D.ResourceMinLODClamp, at); break;
    case D3D12_SRV_DIMENSION_TEXTURECUBE: texture_view(r, 0, d->Format, 9, d->TextureCube.MostDetailedMip, d->TextureCube.MipLevels, 0, 6, 0, d->TextureCube.ResourceMinLODClamp, at); break;
    case D3D12_SRV_DIMENSION_TEXTURECUBEARRAY: texture_view(r, 0, d->Format, 10, d->TextureCubeArray.MostDetailedMip, d->TextureCubeArray.MipLevels, d->TextureCubeArray.First2DArrayFace, d->TextureCubeArray.NumCubes * 6, 0, d->TextureCubeArray.ResourceMinLODClamp, at); break;
    default: texture_view(r, 0, d->Format, default_dim(&r->desc), 0, ~0u, 0, ~0u, 0, 0, at);
    }
}
static void STDMETHODCALLTYPE dev_CreateUnorderedAccessView(ID3D12Device10 *self, ID3D12Resource *res, ID3D12Resource *counter,
        const D3D12_UNORDERED_ACCESS_VIEW_DESC *d, D3D12_CPU_DESCRIPTOR_HANDLE at) {
    struct resource *r = res ? resource_from(res) : NULL;
    if (!r) { put_entry(at, 0, 0, 0); return; }
    if (counter) { static LONG once; if (!InterlockedExchange(&once, 1)) ue5m_log("UAV counters are not kept yet"); }
    if (r->desc.Dimension == D3D12_RESOURCE_DIMENSION_BUFFER) {
        if (d && d->ViewDimension == D3D12_UAV_DIMENSION_BUFFER)
            buffer_view(r, 1, d->Buffer.FirstElement, d->Buffer.NumElements, d->Buffer.StructureByteStride,
                        !!(d->Buffer.Flags & D3D12_BUFFER_UAV_FLAG_RAW), d->Format, at);
        else put_entry(at, r->gpu_address, 0, r->desc.Width & 0xffffffff);
        return;
    }
    if (!d) { texture_view(r, 1, 0, default_dim(&r->desc), 0, 1, 0, ~0u, 0, 0, at); return; }
    switch (d->ViewDimension) {
    case D3D12_UAV_DIMENSION_TEXTURE1D: texture_view(r, 1, d->Format, 2, d->Texture1D.MipSlice, 1, 0, 1, 0, 0, at); break;
    case D3D12_UAV_DIMENSION_TEXTURE1DARRAY: texture_view(r, 1, d->Format, 3, d->Texture1DArray.MipSlice, 1, d->Texture1DArray.FirstArraySlice, d->Texture1DArray.ArraySize, 0, 0, at); break;
    case D3D12_UAV_DIMENSION_TEXTURE2D: texture_view(r, 1, d->Format, 4, d->Texture2D.MipSlice, 1, 0, 1, d->Texture2D.PlaneSlice, 0, at); break;
    case D3D12_UAV_DIMENSION_TEXTURE2DARRAY: texture_view(r, 1, d->Format, 5, d->Texture2DArray.MipSlice, 1, d->Texture2DArray.FirstArraySlice, d->Texture2DArray.ArraySize, d->Texture2DArray.PlaneSlice, 0, at); break;
    case D3D12_UAV_DIMENSION_TEXTURE3D: texture_view(r, 1, d->Format, 8, d->Texture3D.MipSlice, 1, d->Texture3D.FirstWSlice, d->Texture3D.WSize, 0, 0, at); break;
    default: texture_view(r, 1, d->Format, default_dim(&r->desc), 0, 1, 0, ~0u, 0, 0, at);
    }
}
static void STDMETHODCALLTYPE dev_CreateSampler(ID3D12Device10 *self, const D3D12_SAMPLER_DESC *d, D3D12_CPU_DESCRIPTOR_HANDLE at) {
    struct uc_sampler s = {.filter = d->Filter, .address = {d->AddressU, d->AddressV, d->AddressW}, .lod_bias = d->MipLODBias,
                           .max_anisotropy = d->MaxAnisotropy, .compare = d->ComparisonFunc,
                           .border = {d->BorderColor[0], d->BorderColor[1], d->BorderColor[2], d->BorderColor[3]},
                           .min_lod = d->MinLOD, .max_lod = d->MaxLOD};
    if (!ue5m_gpu.converter || ue5m_call(UC_SAMPLER_CREATE, &s)) { put_entry(at, 0, 0, 0); return; }
    uint32_t bias; memcpy(&bias, &d->MipLODBias, 4);
    put_entry(at, s.id, 0, bias);
}

void pipeline_methods(ID3D12Device10Vtbl *v) {
    v->CreateRootSignature = dev_CreateRootSignature;
    v->CreateCommandSignature = dev_CreateCommandSignature;
    v->CreateGraphicsPipelineState = dev_CreateGraphicsPipelineState;
    v->CreateComputePipelineState = dev_CreateComputePipelineState;
    v->CreatePipelineState = dev_CreatePipelineState;
    v->CreatePipelineLibrary = dev_CreatePipelineLibrary;
    v->CreateConstantBufferView = dev_CreateConstantBufferView;
    v->CreateShaderResourceView = dev_CreateShaderResourceView;
    v->CreateUnorderedAccessView = dev_CreateUnorderedAccessView;
    v->CreateSampler = dev_CreateSampler;
    ue5m_fill_ID3D12RootSignatureVtbl(&rootsig_vtbl);
    D3D12_CHILD_METHODS(&rootsig_vtbl);
    ue5m_fill_ID3D12CommandSignatureVtbl(&cmdsig_vtbl);
    D3D12_CHILD_METHODS(&cmdsig_vtbl);
    ue5m_fill_ID3D12PipelineStateVtbl(&pipeline_vtbl);
    D3D12_CHILD_METHODS(&pipeline_vtbl);
    pipeline_vtbl.GetCachedBlob = pipeline_GetCachedBlob;
}
