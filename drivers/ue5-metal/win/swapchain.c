/* Swap chains: back buffers are textures the Mac half made; Present draws the current one into the window's
   CAMetalLayer (winemac.drv's Metal view) on the queue, after everything submitted before it. At most `latency`
   presents are in flight: Present waits for the older ones. */
#include "ue5m.h"

static IDXGISwapChain4Vtbl chain_vtbl;
static const IID *const chain_iids[] = {&IID_IDXGIObject, &IID_IDXGIDeviceSubObject, &IID_IDXGISwapChain,
                                        &IID_IDXGISwapChain1, &IID_IDXGISwapChain2, &IID_IDXGISwapChain3,
                                        &IID_IDXGISwapChain4, NULL};

struct chain {
    struct object o;
    struct queue *queue;
    IUnknown *factory;
    HWND hwnd;
    DXGI_SWAP_CHAIN_DESC1 desc;
    uint64_t handle, fence;
    UINT index, latency;
    UINT64 presents;
    struct resource *buffers[16];
    HANDLE waitable;
};

static HRESULT make_buffers(struct chain *c) {
    struct uc_swapchain s = {.hwnd = (uint64_t)(ULONG_PTR)c->hwnd, .width = c->desc.Width, .height = c->desc.Height,
                             .format = c->desc.Format, .count = c->desc.BufferCount, .handle = c->handle};
    if (ue5m_call(c->handle ? UC_SWAPCHAIN_RESIZE : UC_SWAPCHAIN_CREATE, &s) || !s.handle) return ue5m_fail(DXGI_ERROR_DEVICE_REMOVED);
    c->handle = s.handle;
    D3D12_RESOURCE_DESC d = {D3D12_RESOURCE_DIMENSION_TEXTURE2D, 0, c->desc.Width, c->desc.Height, 1, 1, c->desc.Format,
                             {1, 0}, D3D12_TEXTURE_LAYOUT_UNKNOWN, D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET};
    if (c->desc.BufferUsage & DXGI_USAGE_UNORDERED_ACCESS) d.Flags |= D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS;
    for (UINT i = 0; i < c->desc.BufferCount; i++)
        c->buffers[i] = resource_wrap(c->o.device, &d, s.buffers[i], s.resource_ids[i]);
    c->index = 0;
    return S_OK;
}
static void drop_buffers(struct chain *c) {
    for (UINT i = 0; i < 16; i++) if (c->buffers[i]) { object_Release(c->buffers[i]); c->buffers[i] = NULL; }
}

static void chain_destroy(struct object *o) {
    struct chain *c = (struct chain *)o;
    struct uc_object w = {.handle = c->fence, .a = c->presents, .b = 5000};
    ue5m_call(UC_FENCE_WAIT, &w);
    drop_buffers(c);
    struct uc_object a = {.handle = c->handle}; ue5m_call(UC_RELEASE, &a);
    a.handle = c->fence; ue5m_call(UC_RELEASE, &a);
    if (c->waitable) CloseHandle(c->waitable);
    object_Release(c->queue);
    if (c->factory) IUnknown_Release(c->factory);
}

static HRESULT STDMETHODCALLTYPE chain_GetPrivateData(void *self, REFGUID g, UINT *size, void *data) { return DXGI_ERROR_NOT_FOUND; }
static HRESULT STDMETHODCALLTYPE chain_SetPrivateData(void *self, REFGUID g, UINT size, const void *data) { return S_OK; }
static HRESULT STDMETHODCALLTYPE chain_SetPrivateDataInterface(void *self, REFGUID g, const IUnknown *u) { return S_OK; }
static HRESULT STDMETHODCALLTYPE chain_GetParent(IDXGISwapChain4 *self, REFIID riid, void **out) {
    struct chain *c = (struct chain *)self;
    if (!c->factory) { *out = NULL; return E_NOINTERFACE; }
    return IUnknown_QueryInterface(c->factory, riid, out);
}
static HRESULT STDMETHODCALLTYPE chain_GetDevice(IDXGISwapChain4 *self, REFIID riid, void **out) {
    return object_QueryInterface(((struct chain *)self)->queue, riid, out);
}

static HRESULT STDMETHODCALLTYPE chain_Present(IDXGISwapChain4 *self, UINT sync, UINT flags) {
    struct chain *c = (struct chain *)self;
    if (flags & DXGI_PRESENT_TEST) return S_OK;
    struct uc_object p = {.handle = c->handle, .a = c->queue->handle, .b = c->index, .c = sync};
    ue5m_call(UC_PRESENT, &p);
    struct uc_object s = {.handle = c->queue->handle, .a = c->fence, .b = ++c->presents};
    ue5m_call(UC_QUEUE_SIGNAL, &s);
    c->index = (c->index + 1) % c->desc.BufferCount;
    if (c->presents > c->latency) {
        struct uc_object w = {.handle = c->fence, .a = c->presents - c->latency, .b = 2000};
        ue5m_call(UC_FENCE_WAIT, &w);
    }
    if (c->waitable) ReleaseSemaphore(c->waitable, 1, NULL);
    return S_OK;
}
static HRESULT STDMETHODCALLTYPE chain_Present1(IDXGISwapChain4 *self, UINT sync, UINT flags, const DXGI_PRESENT_PARAMETERS *p) {
    return chain_Present(self, sync, flags);
}
static UINT STDMETHODCALLTYPE chain_GetCurrentBackBufferIndex(IDXGISwapChain4 *self) { return ((struct chain *)self)->index; }
static HRESULT STDMETHODCALLTYPE chain_GetBuffer(IDXGISwapChain4 *self, UINT i, REFIID riid, void **out) {
    struct chain *c = (struct chain *)self;
    if (i >= c->desc.BufferCount || !c->buffers[i]) { *out = NULL; return ue5m_fail(DXGI_ERROR_INVALID_CALL); }
    return object_QueryInterface(c->buffers[i], riid, out);
}
static void fill_size(struct chain *c, UINT *w, UINT *h) {
    RECT r;
    if ((!*w || !*h) && GetClientRect(c->hwnd, &r)) {
        if (!*w) *w = r.right - r.left;
        if (!*h) *h = r.bottom - r.top;
    }
    if (!*w) *w = 8;
    if (!*h) *h = 8;
}
static HRESULT STDMETHODCALLTYPE chain_ResizeBuffers(IDXGISwapChain4 *self, UINT count, UINT w, UINT h, DXGI_FORMAT f, UINT flags) {
    struct chain *c = (struct chain *)self;
    for (UINT i = 0; i < c->desc.BufferCount; i++)
        if (c->buffers[i] && c->buffers[i]->o.refs > 1) { ue5m_log("ResizeBuffers while buffer %u is still held", i); return ue5m_fail(DXGI_ERROR_INVALID_CALL); }
    struct uc_object wt = {.handle = c->fence, .a = c->presents, .b = 5000};
    ue5m_call(UC_FENCE_WAIT, &wt);
    drop_buffers(c);
    if (count) c->desc.BufferCount = count > 16 ? 16 : count;
    if (f) c->desc.Format = f;
    fill_size(c, &w, &h);
    c->desc.Width = w; c->desc.Height = h;
    if (flags) c->desc.Flags = flags;
    TRACE("ResizeBuffers %ux%u format %u, %u buffers", w, h, c->desc.Format, c->desc.BufferCount);
    return make_buffers(c);
}
static HRESULT STDMETHODCALLTYPE chain_ResizeBuffers1(IDXGISwapChain4 *self, UINT count, UINT w, UINT h, DXGI_FORMAT f,
                                                      UINT flags, const UINT *mask, IUnknown *const *queues) {
    return chain_ResizeBuffers(self, count, w, h, f, flags);
}
static HRESULT STDMETHODCALLTYPE chain_GetDesc(IDXGISwapChain4 *self, DXGI_SWAP_CHAIN_DESC *d) {
    struct chain *c = (struct chain *)self;
    memset(d, 0, sizeof *d);
    d->BufferDesc.Width = c->desc.Width; d->BufferDesc.Height = c->desc.Height; d->BufferDesc.Format = c->desc.Format;
    d->BufferDesc.RefreshRate.Numerator = 60; d->BufferDesc.RefreshRate.Denominator = 1;
    d->SampleDesc = c->desc.SampleDesc; d->BufferUsage = c->desc.BufferUsage; d->BufferCount = c->desc.BufferCount;
    d->OutputWindow = c->hwnd; d->Windowed = TRUE; d->SwapEffect = c->desc.SwapEffect; d->Flags = c->desc.Flags;
    return S_OK;
}
static HRESULT STDMETHODCALLTYPE chain_GetDesc1(IDXGISwapChain4 *self, DXGI_SWAP_CHAIN_DESC1 *d) { *d = ((struct chain *)self)->desc; return S_OK; }
static HRESULT STDMETHODCALLTYPE chain_GetFullscreenDesc(IDXGISwapChain4 *self, DXGI_SWAP_CHAIN_FULLSCREEN_DESC *d) {
    memset(d, 0, sizeof *d); d->RefreshRate.Numerator = 60; d->RefreshRate.Denominator = 1; d->Windowed = TRUE; return S_OK;
}
static HRESULT STDMETHODCALLTYPE chain_GetHwnd(IDXGISwapChain4 *self, HWND *h) { *h = ((struct chain *)self)->hwnd; return S_OK; }
static HRESULT STDMETHODCALLTYPE chain_GetFullscreenState(IDXGISwapChain4 *self, BOOL *fs, IDXGIOutput **out) {
    if (fs) *fs = FALSE; if (out) *out = NULL; return S_OK;
}
static HRESULT STDMETHODCALLTYPE chain_SetFullscreenState(IDXGISwapChain4 *self, BOOL fs, IDXGIOutput *out) { return S_OK; }
static HRESULT STDMETHODCALLTYPE chain_GetContainingOutput(IDXGISwapChain4 *self, IDXGIOutput **out) { *out = NULL; return DXGI_ERROR_NOT_FOUND; }
static HRESULT STDMETHODCALLTYPE chain_ResizeTarget(IDXGISwapChain4 *self, const DXGI_MODE_DESC *d) { return S_OK; }
static HRESULT STDMETHODCALLTYPE chain_GetLastPresentCount(IDXGISwapChain4 *self, UINT *n) { *n = (UINT)((struct chain *)self)->presents; return S_OK; }
static HRESULT STDMETHODCALLTYPE chain_GetFrameStatistics(IDXGISwapChain4 *self, DXGI_FRAME_STATISTICS *s) { memset(s, 0, sizeof *s); return DXGI_ERROR_FRAME_STATISTICS_DISJOINT; }
static BOOL STDMETHODCALLTYPE chain_IsTemporaryMonoSupported(IDXGISwapChain4 *self) { return FALSE; }
static HRESULT STDMETHODCALLTYPE chain_SetBackgroundColor(IDXGISwapChain4 *self, const DXGI_RGBA *c) { return S_OK; }
static HRESULT STDMETHODCALLTYPE chain_SetRotation(IDXGISwapChain4 *self, DXGI_MODE_ROTATION r) { return S_OK; }
static HRESULT STDMETHODCALLTYPE chain_SetSourceSize(IDXGISwapChain4 *self, UINT w, UINT h) { return S_OK; }
static HRESULT STDMETHODCALLTYPE chain_GetSourceSize(IDXGISwapChain4 *self, UINT *w, UINT *h) {
    struct chain *c = (struct chain *)self; *w = c->desc.Width; *h = c->desc.Height; return S_OK;
}
static HRESULT STDMETHODCALLTYPE chain_SetMaximumFrameLatency(IDXGISwapChain4 *self, UINT n) {
    struct chain *c = (struct chain *)self; c->latency = n ? (n > 16 ? 16 : n) : 3; return S_OK;
}
static HRESULT STDMETHODCALLTYPE chain_GetMaximumFrameLatency(IDXGISwapChain4 *self, UINT *n) { *n = ((struct chain *)self)->latency; return S_OK; }
static HANDLE STDMETHODCALLTYPE chain_GetFrameLatencyWaitableObject(IDXGISwapChain4 *self) {
    struct chain *c = (struct chain *)self;
    HANDLE h = NULL;
    if (c->waitable) DuplicateHandle(GetCurrentProcess(), c->waitable, GetCurrentProcess(), &h, 0, FALSE, DUPLICATE_SAME_ACCESS);
    return h;
}
static HRESULT STDMETHODCALLTYPE chain_SetMatrixTransform(IDXGISwapChain4 *self, const DXGI_MATRIX_3X2_F *m) { return S_OK; }
static HRESULT STDMETHODCALLTYPE chain_CheckColorSpaceSupport(IDXGISwapChain4 *self, DXGI_COLOR_SPACE_TYPE cs, UINT *support) {
    *support = cs == DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709 ? DXGI_SWAP_CHAIN_COLOR_SPACE_SUPPORT_FLAG_PRESENT : 0;
    return S_OK;
}
static HRESULT STDMETHODCALLTYPE chain_SetColorSpace1(IDXGISwapChain4 *self, DXGI_COLOR_SPACE_TYPE cs) {
    return cs == DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709 ? S_OK : E_INVALIDARG;
}
static HRESULT STDMETHODCALLTYPE chain_SetHDRMetaData(IDXGISwapChain4 *self, DXGI_HDR_METADATA_TYPE t, UINT size, void *data) { return S_OK; }

HRESULT swapchain_create(IUnknown *factory, IUnknown *device, HWND hwnd, const DXGI_SWAP_CHAIN_DESC1 *desc, IDXGISwapChain1 **out) {
    static LONG once;
    struct queue *q = queue_from(device);
    if (!out) return ue5m_fail(DXGI_ERROR_INVALID_CALL);
    *out = NULL;
    if (!q) { ue5m_log("a swap chain for something that is not our command queue"); return ue5m_fail(DXGI_ERROR_INVALID_CALL); }
    if (!InterlockedExchange(&once, 1)) {
        ue5m_fill_IDXGISwapChain4Vtbl(&chain_vtbl);
        OBJECT_METHODS(&chain_vtbl);
        chain_vtbl.GetPrivateData = (void *)chain_GetPrivateData;
        chain_vtbl.SetPrivateData = (void *)chain_SetPrivateData;
        chain_vtbl.SetPrivateDataInterface = (void *)chain_SetPrivateDataInterface;
        chain_vtbl.GetParent = chain_GetParent;
        chain_vtbl.GetDevice = chain_GetDevice;
        chain_vtbl.Present = chain_Present;
        chain_vtbl.Present1 = chain_Present1;
        chain_vtbl.GetBuffer = chain_GetBuffer;
        chain_vtbl.GetCurrentBackBufferIndex = chain_GetCurrentBackBufferIndex;
        chain_vtbl.ResizeBuffers = chain_ResizeBuffers;
        chain_vtbl.ResizeBuffers1 = chain_ResizeBuffers1;
        chain_vtbl.GetDesc = chain_GetDesc;
        chain_vtbl.GetDesc1 = chain_GetDesc1;
        chain_vtbl.GetFullscreenDesc = chain_GetFullscreenDesc;
        chain_vtbl.GetHwnd = chain_GetHwnd;
        chain_vtbl.GetFullscreenState = chain_GetFullscreenState;
        chain_vtbl.SetFullscreenState = chain_SetFullscreenState;
        chain_vtbl.GetContainingOutput = chain_GetContainingOutput;
        chain_vtbl.ResizeTarget = chain_ResizeTarget;
        chain_vtbl.GetLastPresentCount = chain_GetLastPresentCount;
        chain_vtbl.GetFrameStatistics = chain_GetFrameStatistics;
        chain_vtbl.IsTemporaryMonoSupported = chain_IsTemporaryMonoSupported;
        chain_vtbl.SetBackgroundColor = chain_SetBackgroundColor;
        chain_vtbl.SetRotation = chain_SetRotation;
        chain_vtbl.SetSourceSize = chain_SetSourceSize;
        chain_vtbl.GetSourceSize = chain_GetSourceSize;
        chain_vtbl.SetMaximumFrameLatency = chain_SetMaximumFrameLatency;
        chain_vtbl.GetMaximumFrameLatency = chain_GetMaximumFrameLatency;
        chain_vtbl.GetFrameLatencyWaitableObject = chain_GetFrameLatencyWaitableObject;
        chain_vtbl.SetMatrixTransform = chain_SetMatrixTransform;
        chain_vtbl.CheckColorSpaceSupport = chain_CheckColorSpaceSupport;
        chain_vtbl.SetColorSpace1 = chain_SetColorSpace1;
        chain_vtbl.SetHDRMetaData = chain_SetHDRMetaData;
    }
    struct chain *c = calloc(1, sizeof *c);
    object_init(&c->o, &chain_vtbl, q->o.device, chain_iids, chain_destroy);
    c->queue = q; object_AddRef(q);
    c->factory = factory; if (factory) IUnknown_AddRef(factory);
    c->hwnd = hwnd;
    c->desc = *desc;
    if (!c->desc.BufferCount) c->desc.BufferCount = 2;
    if (c->desc.BufferCount > 16) c->desc.BufferCount = 16;
    if (!c->desc.Format) c->desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    fill_size(c, &c->desc.Width, &c->desc.Height);
    c->latency = 3;
    struct uc_object f = {0};
    ue5m_call(UC_FENCE_CREATE, &f);
    c->fence = f.handle;
    if (desc->Flags & DXGI_SWAP_CHAIN_FLAG_FRAME_LATENCY_WAITABLE_OBJECT) {
        c->latency = 1;
        c->waitable = CreateSemaphoreW(NULL, 1, 16, NULL);
    }
    ue5m_log("swap chain %ux%u format %u, %u buffers, window %p", c->desc.Width, c->desc.Height, c->desc.Format,
             c->desc.BufferCount, hwnd);
    HRESULT hr = make_buffers(c);
    if (SUCCEEDED(hr)) hr = object_QueryInterface(c, &IID_IDXGISwapChain1, (void **)out);
    object_Release(c);
    return hr;
}
