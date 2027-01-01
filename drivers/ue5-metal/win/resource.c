/* Resources, heaps, descriptor heaps, render target and depth views, query heaps, and the device's answers about
   their sizes. A buffer is an MTLBuffer whose GPU address is the D3D12 GPU virtual address; a texture an MTLTexture.
   A heap is a Metal placement heap: placed resources share its memory as D3D12's do (aliasing); sizes and alignments
   of textures come from Metal, so what a program places back to back does not overlap. */
#include "ue5m.h"

static ID3D12Resource2Vtbl resource_vtbl;
static ID3D12Heap1Vtbl heap_vtbl;
static ID3D12DescriptorHeapVtbl dheap_vtbl;
static ID3D12QueryHeapVtbl qheap_vtbl;
static const IID *const resource_iids[] = {&IID_ID3D12Object, &IID_ID3D12DeviceChild, &IID_ID3D12Pageable,
                                           &IID_ID3D12Resource, &IID_ID3D12Resource1, &IID_ID3D12Resource2, NULL};
static const IID *const heap_iids[] = {&IID_ID3D12Object, &IID_ID3D12DeviceChild, &IID_ID3D12Pageable,
                                       &IID_ID3D12Heap, &IID_ID3D12Heap1, NULL};
static const IID *const dheap_iids[] = {&IID_ID3D12Object, &IID_ID3D12DeviceChild, &IID_ID3D12Pageable,
                                        &IID_ID3D12DescriptorHeap, NULL};
static const IID *const qheap_iids[] = {&IID_ID3D12Object, &IID_ID3D12DeviceChild, &IID_ID3D12Pageable,
                                        &IID_ID3D12QueryHeap, NULL};

struct resource *resource_from(ID3D12Resource *r) { return (struct resource *)r; }
struct query_heap *query_heap_from(ID3D12QueryHeap *q) { return (struct query_heap *)q; }

static UINT mips_of(const D3D12_RESOURCE_DESC *d) {
    if (d->MipLevels) return d->MipLevels;
    UINT64 m = d->Width > d->Height ? d->Width : d->Height;
    if (d->Dimension == D3D12_RESOURCE_DIMENSION_TEXTURE3D && d->DepthOrArraySize > m) m = d->DepthOrArraySize;
    UINT n = 1; while (m > 1) { m >>= 1; n++; }
    return n;
}
static UINT layers_of(const D3D12_RESOURCE_DESC *d) {
    return d->Dimension == D3D12_RESOURCE_DIMENSION_TEXTURE3D ? 1 : d->DepthOrArraySize;
}
static UINT planes_of(DXGI_FORMAT f) {
    const struct format *fm = format_of(f);
    return fm && (fm->kind & FK_DEPTH) && (fm->kind & FK_STENCIL) ? 2 : 1;
}

/* GetCopyableFootprints for one subresource: rows padded to 256 bytes, each subresource at a 512-byte boundary */
void footprint(const D3D12_RESOURCE_DESC *desc, UINT sub, UINT64 base, D3D12_PLACED_SUBRESOURCE_FOOTPRINT *fp,
               UINT *rows, UINT64 *row_size, UINT64 *total) {
    UINT mips = mips_of(desc), layers = layers_of(desc);
    UINT mip = sub % mips, plane = sub / (mips * layers);
    const struct format *f = format_of(desc->Format);
    UINT bytes = f ? f->bytes : 4, block = f ? f->block : 1;
    if (f && (f->kind & FK_STENCIL) && plane == 1) bytes = 1;          /* the stencil plane */
    else if (f && (f->kind & FK_STENCIL) && (f->kind & FK_DEPTH)) bytes = 4;
    UINT w = (UINT)(desc->Width >> mip), h = desc->Height >> mip;
    UINT d = desc->Dimension == D3D12_RESOURCE_DIMENSION_TEXTURE3D ? desc->DepthOrArraySize >> mip : 1;
    if (!w) w = 1; if (!h) h = 1; if (!d) d = 1;
    UINT bw = (w + block - 1) / block, bh = (h + block - 1) / block;
    UINT64 rs = (UINT64)bw * bytes;
    UINT pitch = (UINT)((rs + 255) & ~255ull);
    if (fp) {
        fp->Offset = (base + 511) & ~511ull;
        fp->Footprint.Format = desc->Format;
        fp->Footprint.Width = w; fp->Footprint.Height = h; fp->Footprint.Depth = d;
        fp->Footprint.RowPitch = pitch;
    }
    if (rows) *rows = bh;
    if (row_size) *row_size = rs;
    if (total) *total = (UINT64)pitch * bh * d;
}

static void texture_call(const D3D12_RESOURCE_DESC *desc, struct uc_texture *t) {
    *t = (struct uc_texture){.dimension = desc->Dimension, .format = desc->Format, .width = (uint32_t)desc->Width,
                             .height = desc->Height, .depth_or_array = desc->DepthOrArraySize, .mips = mips_of(desc),
                             .samples = desc->SampleDesc.Count ? desc->SampleDesc.Count : 1, .flags = desc->Flags};
}
/* a texture's size and alignment in a heap: Metal's, never less than its footprints */
static UINT64 texture_size(const D3D12_RESOURCE_DESC *desc, UINT64 *align) {
    UINT n = mips_of(desc) * layers_of(desc) * planes_of(desc->Format);
    UINT64 at = 0, size;
    for (UINT s = 0; s < n; s++) { footprint(desc, s, at, NULL, NULL, NULL, &size); at = ((at + 511) & ~511ull) + size; }
    struct uc_texture t;
    texture_call(desc, &t);
    t.size_only = 1;
    if (!ue5m_call(UC_TEXTURE_CREATE, &t)) {
        if (t.size > at) at = t.size;
        if (align && t.align > *align) *align = t.align;
    }
    return at;
}

/* ---- the device's answers ---- */

static D3D12_RESOURCE_ALLOCATION_INFO *STDMETHODCALLTYPE dev_GetResourceAllocationInfo(
        ID3D12Device10 *self, D3D12_RESOURCE_ALLOCATION_INFO *ret, UINT mask, UINT n, const D3D12_RESOURCE_DESC *descs) {
    UINT64 size = 0, align = 65536;
    for (UINT i = 0; i < n; i++) {
        const D3D12_RESOURCE_DESC *d = &descs[i];
        UINT64 s = d->Dimension == D3D12_RESOURCE_DIMENSION_BUFFER ? d->Width : texture_size(d, &align);
        if (d->SampleDesc.Count > 1) { s *= d->SampleDesc.Count; if (align < 4 << 20) align = 4 << 20; }
        size = ((size + align - 1) & ~(align - 1)) + s;
    }
    ret->SizeInBytes = (size + align - 1) & ~(align - 1);
    ret->Alignment = align;
    return ret;
}
static D3D12_RESOURCE_ALLOCATION_INFO *STDMETHODCALLTYPE dev_GetResourceAllocationInfo1(
        ID3D12Device10 *self, D3D12_RESOURCE_ALLOCATION_INFO *ret, UINT mask, UINT n, const D3D12_RESOURCE_DESC *descs,
        D3D12_RESOURCE_ALLOCATION_INFO1 *each) {
    UINT64 at = 0;
    for (UINT i = 0; i < n && each; i++) {
        D3D12_RESOURCE_ALLOCATION_INFO one;
        dev_GetResourceAllocationInfo(self, &one, mask, 1, &descs[i]);
        at = (at + one.Alignment - 1) & ~(one.Alignment - 1);
        each[i].Offset = at; each[i].Alignment = one.Alignment; each[i].SizeInBytes = one.SizeInBytes;
        at += one.SizeInBytes;
    }
    return dev_GetResourceAllocationInfo(self, ret, mask, n, descs);
}
static D3D12_RESOURCE_ALLOCATION_INFO *STDMETHODCALLTYPE dev_GetResourceAllocationInfo2(
        ID3D12Device10 *self, D3D12_RESOURCE_ALLOCATION_INFO *ret, UINT mask, UINT n, const D3D12_RESOURCE_DESC1 *descs,
        D3D12_RESOURCE_ALLOCATION_INFO1 *each) {
    D3D12_RESOURCE_DESC *d = calloc(n ? n : 1, sizeof *d);
    for (UINT i = 0; i < n; i++) memcpy(&d[i], &descs[i], sizeof d[i]);   /* DESC1 starts as DESC */
    dev_GetResourceAllocationInfo1(self, ret, mask, n, d, each);
    free(d);
    return ret;
}

static void STDMETHODCALLTYPE dev_GetCopyableFootprints(ID3D12Device10 *self, const D3D12_RESOURCE_DESC *desc, UINT first,
        UINT n, UINT64 base, D3D12_PLACED_SUBRESOURCE_FOOTPRINT *layouts, UINT *rows, UINT64 *row_sizes, UINT64 *total) {
    UINT64 at = base, size = 0;
    if (desc->Dimension == D3D12_RESOURCE_DIMENSION_BUFFER) {
        if (layouts) { layouts[0].Offset = base; layouts[0].Footprint = (D3D12_SUBRESOURCE_FOOTPRINT){DXGI_FORMAT_UNKNOWN, (UINT)desc->Width, 1, 1, (UINT)((desc->Width + 255) & ~255ull)}; }
        if (rows) rows[0] = 1;
        if (row_sizes) row_sizes[0] = desc->Width;
        if (total) *total = desc->Width;
        return;
    }
    for (UINT i = 0; i < n; i++) {
        D3D12_PLACED_SUBRESOURCE_FOOTPRINT fp;
        footprint(desc, first + i, at, &fp, rows ? &rows[i] : NULL, row_sizes ? &row_sizes[i] : NULL, &size);
        if (layouts) layouts[i] = fp;
        at = fp.Offset + size;
    }
    if (total) *total = at - base;
}
static void STDMETHODCALLTYPE dev_GetCopyableFootprints1(ID3D12Device10 *self, const D3D12_RESOURCE_DESC1 *desc, UINT first,
        UINT n, UINT64 base, D3D12_PLACED_SUBRESOURCE_FOOTPRINT *layouts, UINT *rows, UINT64 *row_sizes, UINT64 *total) {
    D3D12_RESOURCE_DESC d; memcpy(&d, desc, sizeof d);
    dev_GetCopyableFootprints(self, &d, first, n, base, layouts, rows, row_sizes, total);
}

static D3D12_HEAP_PROPERTIES *STDMETHODCALLTYPE dev_GetCustomHeapProperties(ID3D12Device10 *self, D3D12_HEAP_PROPERTIES *ret,
                                                                          UINT mask, D3D12_HEAP_TYPE type) {
    memset(ret, 0, sizeof *ret);
    ret->Type = D3D12_HEAP_TYPE_CUSTOM;
    ret->CPUPageProperty = type == D3D12_HEAP_TYPE_DEFAULT ? D3D12_CPU_PAGE_PROPERTY_NOT_AVAILABLE :
                           type == D3D12_HEAP_TYPE_UPLOAD ? D3D12_CPU_PAGE_PROPERTY_WRITE_COMBINE : D3D12_CPU_PAGE_PROPERTY_WRITE_BACK;
    ret->MemoryPoolPreference = D3D12_MEMORY_POOL_L0;
    return ret;
}

static HRESULT STDMETHODCALLTYPE dev_MakeResident(ID3D12Device10 *self, UINT n, ID3D12Pageable *const *o) { return S_OK; }
static HRESULT STDMETHODCALLTYPE dev_Evict(ID3D12Device10 *self, UINT n, ID3D12Pageable *const *o) { return S_OK; }

/* ---- resources ---- */

static HRESULT STDMETHODCALLTYPE res_Map(ID3D12Resource2 *self, UINT sub, const D3D12_RANGE *range, void **data) {
    struct resource *r = (struct resource *)self;
    if (!r->cpu) { ue5m_log("Map of a resource the CPU cannot see"); return ue5m_fail(E_INVALIDARG); }
    if (data) *data = r->cpu;
    return S_OK;
}
static void STDMETHODCALLTYPE res_Unmap(ID3D12Resource2 *self, UINT sub, const D3D12_RANGE *range) { }
static D3D12_RESOURCE_DESC *STDMETHODCALLTYPE res_GetDesc(ID3D12Resource2 *self, D3D12_RESOURCE_DESC *ret) {
    *ret = ((struct resource *)self)->desc; return ret;
}
static D3D12_RESOURCE_DESC1 *STDMETHODCALLTYPE res_GetDesc1(ID3D12Resource2 *self, D3D12_RESOURCE_DESC1 *ret) {
    memset(ret, 0, sizeof *ret); memcpy(ret, &((struct resource *)self)->desc, sizeof(D3D12_RESOURCE_DESC)); return ret;
}
static D3D12_GPU_VIRTUAL_ADDRESS STDMETHODCALLTYPE res_GetGPUVirtualAddress(ID3D12Resource2 *self) {
    return ((struct resource *)self)->gpu_address;
}
static HRESULT STDMETHODCALLTYPE res_GetHeapProperties(ID3D12Resource2 *self, D3D12_HEAP_PROPERTIES *p, D3D12_HEAP_FLAGS *f) {
    if (p) *p = ((struct resource *)self)->heap;
    if (f) *f = D3D12_HEAP_FLAG_NONE;
    return S_OK;
}
static void resource_destroy(struct object *o) {
    struct uc_object a = {.handle = ((struct resource *)o)->handle};
    ue5m_call(UC_RELEASE, &a);
}

static HRESULT resource_create_at(struct device *dev, const D3D12_HEAP_PROPERTIES *heap, const D3D12_RESOURCE_DESC *desc,
                                  uint64_t place, UINT64 offset, REFIID riid, void **out);
HRESULT resource_create(struct device *dev, const D3D12_HEAP_PROPERTIES *heap, const D3D12_RESOURCE_DESC *desc,
                        REFIID riid, void **out) {
    return resource_create_at(dev, heap, desc, 0, 0, riid, out);
}
/* place: a heap's handle (0: memory of its own), offset: where in it */
static HRESULT resource_create_at(struct device *dev, const D3D12_HEAP_PROPERTIES *heap, const D3D12_RESOURCE_DESC *desc,
                                  uint64_t place, UINT64 offset, REFIID riid, void **out) {
    struct resource *r = calloc(1, sizeof *r);
    r->desc = *desc;
    r->desc.MipLevels = desc->Dimension == D3D12_RESOURCE_DIMENSION_BUFFER ? 1 : mips_of(desc);
    r->heap = *heap;
    if (desc->Dimension == D3D12_RESOURCE_DIMENSION_BUFFER) {
        D3D12_HEAP_TYPE t = heap->Type;
        int cpu = t == D3D12_HEAP_TYPE_UPLOAD ? 1 : t == D3D12_HEAP_TYPE_READBACK ? 2 :
                  t == D3D12_HEAP_TYPE_CUSTOM && heap->CPUPageProperty != D3D12_CPU_PAGE_PROPERTY_NOT_AVAILABLE ? 2 :
                  t == 5 /* GPU_UPLOAD */ ? 1 : 0;
        /* on shared memory every buffer is visible to the CPU; one the program never maps costs nothing more */
        struct uc_buffer b = {.size = desc->Width ? desc->Width : 1, .cpu = cpu ? cpu : 1,
                              .uav = !!(desc->Flags & D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS), .heap = place, .offset = offset};
        if (ue5m_call(UC_BUFFER_CREATE, &b) || !b.handle) { free(r); return ue5m_fail(E_OUTOFMEMORY); }
        r->handle = b.handle; r->gpu_address = b.gpu_address;
        r->cpu = cpu ? b.cpu_address : NULL;
    } else {
        struct uc_texture t;
        texture_call(desc, &t);
        t.heap = place; t.offset = offset;
        if (ue5m_call(UC_TEXTURE_CREATE, &t) || !t.handle) {
            ue5m_log("texture %ux%u format %u not made", (UINT)desc->Width, desc->Height, desc->Format);
            free(r); return ue5m_fail(E_INVALIDARG);
        }
        r->handle = t.handle; r->resource_id = t.resource_id;
    }
    object_init(&r->o, &resource_vtbl, dev, resource_iids, resource_destroy);
    HRESULT hr = object_QueryInterface(r, riid, out);
    object_Release(r);
    return hr;
}

/* a texture the Mac half already made (a swap chain's buffer); one reference, the caller's */
struct resource *resource_wrap(struct device *dev, const D3D12_RESOURCE_DESC *desc, uint64_t handle, uint64_t resource_id) {
    struct resource *r = calloc(1, sizeof *r);
    r->desc = *desc;
    r->heap.Type = D3D12_HEAP_TYPE_DEFAULT;
    r->handle = handle; r->resource_id = resource_id;
    object_init(&r->o, &resource_vtbl, dev, resource_iids, resource_destroy);
    return r;
}

static HRESULT STDMETHODCALLTYPE dev_CreateCommittedResource(ID3D12Device10 *self, const D3D12_HEAP_PROPERTIES *heap,
        D3D12_HEAP_FLAGS flags, const D3D12_RESOURCE_DESC *desc, D3D12_RESOURCE_STATES state,
        const D3D12_CLEAR_VALUE *clear, REFIID riid, void **out) {
    if (!out) return S_FALSE;
    return resource_create((struct device *)self, heap, desc, riid, out);
}
static HRESULT STDMETHODCALLTYPE dev_CreateCommittedResource1(ID3D12Device10 *self, const D3D12_HEAP_PROPERTIES *heap,
        D3D12_HEAP_FLAGS flags, const D3D12_RESOURCE_DESC *desc, D3D12_RESOURCE_STATES state,
        const D3D12_CLEAR_VALUE *clear, ID3D12ProtectedResourceSession *session, REFIID riid, void **out) {
    return dev_CreateCommittedResource(self, heap, flags, desc, state, clear, riid, out);
}
static HRESULT STDMETHODCALLTYPE dev_CreateCommittedResource2(ID3D12Device10 *self, const D3D12_HEAP_PROPERTIES *heap,
        D3D12_HEAP_FLAGS flags, const D3D12_RESOURCE_DESC1 *desc, D3D12_RESOURCE_STATES state,
        const D3D12_CLEAR_VALUE *clear, ID3D12ProtectedResourceSession *session, REFIID riid, void **out) {
    D3D12_RESOURCE_DESC d; memcpy(&d, desc, sizeof d);
    return dev_CreateCommittedResource(self, heap, flags, &d, state, clear, riid, out);
}
static HRESULT STDMETHODCALLTYPE dev_CreateCommittedResource3(ID3D12Device10 *self, const D3D12_HEAP_PROPERTIES *heap,
        D3D12_HEAP_FLAGS flags, const D3D12_RESOURCE_DESC1 *desc, D3D12_BARRIER_LAYOUT layout,
        const D3D12_CLEAR_VALUE *clear, ID3D12ProtectedResourceSession *session, UINT32 ncast, DXGI_FORMAT *casts,
        REFIID riid, void **out) {
    D3D12_RESOURCE_DESC d; memcpy(&d, desc, sizeof d);
    return dev_CreateCommittedResource(self, heap, flags, &d, 0, clear, riid, out);
}

/* ---- heaps ---- */

struct heap { struct object o; D3D12_HEAP_DESC desc; uint64_t handle; };
static void heap_destroy(struct object *o) {
    struct heap *h = (struct heap *)o;
    if (h->handle) { struct uc_object a = {.handle = h->handle}; ue5m_call(UC_RELEASE, &a); }
}
static int heap_cpu(const D3D12_HEAP_PROPERTIES *p) {
    D3D12_HEAP_TYPE t = p->Type;
    return t == D3D12_HEAP_TYPE_UPLOAD || t == 5 /* GPU_UPLOAD */ ? 1 : t == D3D12_HEAP_TYPE_READBACK ? 2 :
           t == D3D12_HEAP_TYPE_CUSTOM && p->CPUPageProperty != D3D12_CPU_PAGE_PROPERTY_NOT_AVAILABLE ? 2 : 0;
}
static D3D12_HEAP_DESC *STDMETHODCALLTYPE heap_GetDesc(ID3D12Heap1 *self, D3D12_HEAP_DESC *ret) {
    *ret = ((struct heap *)self)->desc; return ret;
}
static HRESULT STDMETHODCALLTYPE dev_CreateHeap(ID3D12Device10 *self, const D3D12_HEAP_DESC *desc, REFIID riid, void **out) {
    if (!out) return S_FALSE;
    struct heap *h = calloc(1, sizeof *h);
    struct uc_heap u = {.size = desc->SizeInBytes, .cpu = heap_cpu(&desc->Properties)};
    if (ue5m_call(UC_HEAP_CREATE, &u) || !u.handle) { free(h); return ue5m_fail(E_OUTOFMEMORY); }
    object_init(&h->o, &heap_vtbl, (struct device *)self, heap_iids, heap_destroy);
    h->handle = u.handle;
    h->desc = *desc;
    HRESULT hr = object_QueryInterface(h, riid, out);
    object_Release(h);
    return hr;
}
static HRESULT STDMETHODCALLTYPE dev_CreateHeap1(ID3D12Device10 *self, const D3D12_HEAP_DESC *desc,
                                                 ID3D12ProtectedResourceSession *s, REFIID riid, void **out) {
    return dev_CreateHeap(self, desc, riid, out);
}
static HRESULT STDMETHODCALLTYPE dev_CreatePlacedResource(ID3D12Device10 *self, ID3D12Heap *heap, UINT64 offset,
        const D3D12_RESOURCE_DESC *desc, D3D12_RESOURCE_STATES state, const D3D12_CLEAR_VALUE *clear, REFIID riid, void **out) {
    if (!out) return S_FALSE;
    struct heap *h = (struct heap *)heap;
    return resource_create_at((struct device *)self, &h->desc.Properties, desc, h->handle, offset, riid, out);
}
static HRESULT STDMETHODCALLTYPE dev_CreatePlacedResource1(ID3D12Device10 *self, ID3D12Heap *heap, UINT64 offset,
        const D3D12_RESOURCE_DESC1 *desc, D3D12_RESOURCE_STATES state, const D3D12_CLEAR_VALUE *clear, REFIID riid, void **out) {
    D3D12_RESOURCE_DESC d; memcpy(&d, desc, sizeof d);
    return dev_CreatePlacedResource(self, heap, offset, &d, state, clear, riid, out);
}
static HRESULT STDMETHODCALLTYPE dev_CreatePlacedResource2(ID3D12Device10 *self, ID3D12Heap *heap, UINT64 offset,
        const D3D12_RESOURCE_DESC1 *desc, D3D12_BARRIER_LAYOUT layout, const D3D12_CLEAR_VALUE *clear, UINT32 ncast,
        DXGI_FORMAT *casts, REFIID riid, void **out) {
    D3D12_RESOURCE_DESC d; memcpy(&d, desc, sizeof d);
    return dev_CreatePlacedResource(self, heap, offset, &d, 0, clear, riid, out);
}

/* ---- descriptor heaps: shader-visible ones are GPU memory of the converter's 24-byte entries ---- */

static D3D12_DESCRIPTOR_HEAP_DESC *STDMETHODCALLTYPE dheap_GetDesc(ID3D12DescriptorHeap *self, D3D12_DESCRIPTOR_HEAP_DESC *ret) {
    *ret = ((struct dheap *)self)->desc; return ret;
}
static D3D12_CPU_DESCRIPTOR_HANDLE *STDMETHODCALLTYPE dheap_GetCPU(ID3D12DescriptorHeap *self, D3D12_CPU_DESCRIPTOR_HANDLE *ret) {
    ret->ptr = (SIZE_T)((struct dheap *)self)->cpu; return ret;
}
static D3D12_GPU_DESCRIPTOR_HANDLE *STDMETHODCALLTYPE dheap_GetGPU(ID3D12DescriptorHeap *self, D3D12_GPU_DESCRIPTOR_HANDLE *ret) {
    ret->ptr = ((struct dheap *)self)->gpu; return ret;
}
static void dheap_destroy(struct object *o) {
    struct dheap *h = (struct dheap *)o;
    if (h->buffer) { struct uc_object a = {.handle = h->buffer}; ue5m_call(UC_RELEASE, &a); }
    else free(h->cpu);
}
static HRESULT STDMETHODCALLTYPE dev_CreateDescriptorHeap(ID3D12Device10 *self, const D3D12_DESCRIPTOR_HEAP_DESC *desc,
                                                          REFIID riid, void **out) {
    UINT inc = ID3D12Device10_GetDescriptorHandleIncrementSize(self, desc->Type);
    size_t size = (size_t)inc * (desc->NumDescriptors ? desc->NumDescriptors : 1);
    struct dheap *h = calloc(1, sizeof *h);
    h->desc = *desc;
    if (desc->Flags & D3D12_DESCRIPTOR_HEAP_FLAG_SHADER_VISIBLE) {
        struct uc_buffer b = {.size = size, .cpu = 1};
        if (ue5m_call(UC_BUFFER_CREATE, &b) || !b.handle) { free(h); return ue5m_fail(E_OUTOFMEMORY); }
        h->buffer = b.handle; h->cpu = b.cpu_address; h->gpu = b.gpu_address;
        memset(h->cpu, 0, size);
    } else h->cpu = calloc(1, size);
    object_init(&h->o, &dheap_vtbl, (struct device *)self, dheap_iids, dheap_destroy);
    HRESULT hr = object_QueryInterface(h, riid, out);
    object_Release(h);
    return hr;
}

static void STDMETHODCALLTYPE dev_CopyDescriptorsSimple(ID3D12Device10 *self, UINT n, D3D12_CPU_DESCRIPTOR_HANDLE dst,
                                                        D3D12_CPU_DESCRIPTOR_HANDLE src, D3D12_DESCRIPTOR_HEAP_TYPE type) {
    UINT inc = ID3D12Device10_GetDescriptorHandleIncrementSize(self, type);
    memmove((void *)dst.ptr, (const void *)src.ptr, (size_t)n * inc);
}
static void STDMETHODCALLTYPE dev_CopyDescriptors(ID3D12Device10 *self, UINT ndst, const D3D12_CPU_DESCRIPTOR_HANDLE *dst,
        const UINT *dst_sizes, UINT nsrc, const D3D12_CPU_DESCRIPTOR_HANDLE *src, const UINT *src_sizes,
        D3D12_DESCRIPTOR_HEAP_TYPE type) {
    UINT inc = ID3D12Device10_GetDescriptorHandleIncrementSize(self, type);
    UINT di = 0, dn = 0, si = 0, sn = 0;
    while (di < ndst && si < nsrc) {
        UINT dsize = dst_sizes ? dst_sizes[di] : 1, ssize = src_sizes ? src_sizes[si] : 1;
        UINT n = dsize - dn < ssize - sn ? dsize - dn : ssize - sn;
        memmove((BYTE *)dst[di].ptr + (size_t)dn * inc, (const BYTE *)src[si].ptr + (size_t)sn * inc, (size_t)n * inc);
        dn += n; sn += n;
        if (dn == dsize) { di++; dn = 0; }
        if (sn == ssize) { si++; sn = 0; }
    }
}

/* render target and depth-stencil views: an rt_view in the heap's 64-byte entry */
static void rt_view(struct resource *r, UINT kind, DXGI_FORMAT format, UINT dim, UINT mip, UINT first, UINT count,
                    UINT flags, D3D12_CPU_DESCRIPTOR_HANDLE at) {
    struct rt_view v = {0};
    v.texture = r ? r->handle : 0;
    v.kind = kind;
    v.format = format ? format : r ? r->desc.Format : 0;
    v.mip = mip; v.first_slice = first; v.slices = count ? count : 1;
    v.dsv_flags = flags;
    if (r) {
        v.width = (UINT)(r->desc.Width >> mip); v.height = r->desc.Height >> mip;
        if (!v.width) v.width = 1; if (!v.height) v.height = 1;
        if (r->desc.Dimension == D3D12_RESOURCE_DIMENSION_TEXTURE3D) { v.depth_plane = first; v.first_slice = 0; }
    }
    if (kind == 3) v.format = depth_dxgi(v.format);
    memcpy((void *)at.ptr, &v, sizeof v);
}
static void STDMETHODCALLTYPE dev_CreateRenderTargetView(ID3D12Device10 *self, ID3D12Resource *res,
        const D3D12_RENDER_TARGET_VIEW_DESC *d, D3D12_CPU_DESCRIPTOR_HANDLE at) {
    struct resource *r = resource_from(res);
    if (!d) { rt_view(r, 2, 0, 0, 0, 0, 1, 0, at); return; }
    switch (d->ViewDimension) {
    case D3D12_RTV_DIMENSION_TEXTURE2D: rt_view(r, 2, d->Format, 2, d->Texture2D.MipSlice, 0, 1, 0, at); break;
    case D3D12_RTV_DIMENSION_TEXTURE2DARRAY:
        rt_view(r, 2, d->Format, 3, d->Texture2DArray.MipSlice, d->Texture2DArray.FirstArraySlice, d->Texture2DArray.ArraySize, 0, at); break;
    case D3D12_RTV_DIMENSION_TEXTURE3D:
        rt_view(r, 2, d->Format, 4, d->Texture3D.MipSlice, d->Texture3D.FirstWSlice, d->Texture3D.WSize, 0, at); break;
    case D3D12_RTV_DIMENSION_TEXTURE2DMS: rt_view(r, 2, d->Format, 5, 0, 0, 1, 0, at); break;
    case D3D12_RTV_DIMENSION_TEXTURE2DMSARRAY:
        rt_view(r, 2, d->Format, 6, 0, d->Texture2DMSArray.FirstArraySlice, d->Texture2DMSArray.ArraySize, 0, at); break;
    default: rt_view(r, 2, d->Format, 2, d->Texture1D.MipSlice, 0, 1, 0, at);
    }
}
static void STDMETHODCALLTYPE dev_CreateDepthStencilView(ID3D12Device10 *self, ID3D12Resource *res,
        const D3D12_DEPTH_STENCIL_VIEW_DESC *d, D3D12_CPU_DESCRIPTOR_HANDLE at) {
    struct resource *r = resource_from(res);
    if (!d) { rt_view(r, 3, 0, 0, 0, 0, 1, 0, at); return; }
    switch (d->ViewDimension) {
    case D3D12_DSV_DIMENSION_TEXTURE2DARRAY:
        rt_view(r, 3, d->Format, 3, d->Texture2DArray.MipSlice, d->Texture2DArray.FirstArraySlice, d->Texture2DArray.ArraySize, d->Flags, at); break;
    case D3D12_DSV_DIMENSION_TEXTURE2DMS: rt_view(r, 3, d->Format, 5, 0, 0, 1, d->Flags, at); break;
    default: rt_view(r, 3, d->Format, 2, d->Texture2D.MipSlice, 0, 1, d->Flags, at);
    }
}

/* ---- query heaps: 8 bytes a query in a buffer ---- */

static void qheap_destroy(struct object *o) {
    struct uc_object a = {.handle = ((struct query_heap *)o)->buffer};
    ue5m_call(UC_RELEASE, &a);
}
static HRESULT STDMETHODCALLTYPE dev_CreateQueryHeap(ID3D12Device10 *self, const D3D12_QUERY_HEAP_DESC *desc,
                                                     REFIID riid, void **out) {
    UINT per = desc->Type == D3D12_QUERY_HEAP_TYPE_PIPELINE_STATISTICS ? sizeof(D3D12_QUERY_DATA_PIPELINE_STATISTICS) :
               desc->Type == D3D12_QUERY_HEAP_TYPE_SO_STATISTICS ? sizeof(D3D12_QUERY_DATA_SO_STATISTICS) : 8;
    struct uc_buffer b = {.size = (uint64_t)per * (desc->Count ? desc->Count : 1), .cpu = 1};
    if (ue5m_call(UC_BUFFER_CREATE, &b) || !b.handle) return ue5m_fail(E_OUTOFMEMORY);
    memset(b.cpu_address, 0, b.size);
    struct query_heap *q = calloc(1, sizeof *q);
    object_init(&q->o, &qheap_vtbl, (struct device *)self, qheap_iids, qheap_destroy);
    q->desc = *desc; q->buffer = b.handle;
    HRESULT hr = object_QueryInterface(q, riid, out);
    object_Release(q);
    return hr;
}

void resource_methods(ID3D12Device10Vtbl *v) {
    v->GetResourceAllocationInfo = dev_GetResourceAllocationInfo;
    v->GetResourceAllocationInfo1 = dev_GetResourceAllocationInfo1;
    v->GetResourceAllocationInfo2 = dev_GetResourceAllocationInfo2;
    v->GetCopyableFootprints = dev_GetCopyableFootprints;
    v->GetCopyableFootprints1 = dev_GetCopyableFootprints1;
    v->GetCustomHeapProperties = dev_GetCustomHeapProperties;
    v->MakeResident = dev_MakeResident;
    v->Evict = dev_Evict;
    v->CreateCommittedResource = dev_CreateCommittedResource;
    v->CreateCommittedResource1 = dev_CreateCommittedResource1;
    v->CreateCommittedResource2 = dev_CreateCommittedResource2;
    v->CreateCommittedResource3 = dev_CreateCommittedResource3;
    v->CreateHeap = dev_CreateHeap;
    v->CreateHeap1 = dev_CreateHeap1;
    v->CreatePlacedResource = dev_CreatePlacedResource;
    v->CreatePlacedResource1 = dev_CreatePlacedResource1;
    v->CreatePlacedResource2 = dev_CreatePlacedResource2;
    v->CreateDescriptorHeap = dev_CreateDescriptorHeap;
    v->CopyDescriptorsSimple = dev_CopyDescriptorsSimple;
    v->CopyDescriptors = dev_CopyDescriptors;
    v->CreateRenderTargetView = dev_CreateRenderTargetView;
    v->CreateDepthStencilView = dev_CreateDepthStencilView;
    v->CreateQueryHeap = dev_CreateQueryHeap;

    ue5m_fill_ID3D12Resource2Vtbl(&resource_vtbl);
    D3D12_CHILD_METHODS(&resource_vtbl);
    resource_vtbl.Map = res_Map;
    resource_vtbl.Unmap = res_Unmap;
    resource_vtbl.GetDesc = res_GetDesc;
    resource_vtbl.GetDesc1 = res_GetDesc1;
    resource_vtbl.GetGPUVirtualAddress = res_GetGPUVirtualAddress;
    resource_vtbl.GetHeapProperties = res_GetHeapProperties;
    ue5m_fill_ID3D12Heap1Vtbl(&heap_vtbl);
    D3D12_CHILD_METHODS(&heap_vtbl);
    heap_vtbl.GetDesc = heap_GetDesc;
    ue5m_fill_ID3D12DescriptorHeapVtbl(&dheap_vtbl);
    D3D12_CHILD_METHODS(&dheap_vtbl);
    dheap_vtbl.GetDesc = dheap_GetDesc;
    dheap_vtbl.GetCPUDescriptorHandleForHeapStart = dheap_GetCPU;
    dheap_vtbl.GetGPUDescriptorHandleForHeapStart = dheap_GetGPU;
    ue5m_fill_ID3D12QueryHeapVtbl(&qheap_vtbl);
    D3D12_CHILD_METHODS(&qheap_vtbl);
}
