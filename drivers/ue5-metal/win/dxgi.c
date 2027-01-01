/* DXGI: the factory and the one adapter (the Mac's GPU). The swap chain is in swapchain.c. */
#include "ue5m.h"

static IDXGIFactory7Vtbl factory_vtbl;
static IDXGIAdapter4Vtbl adapter_vtbl;
static const IID *const factory_iids[] = {&IID_IDXGIObject, &IID_IDXGIFactory, &IID_IDXGIFactory1, &IID_IDXGIFactory2,
                                          &IID_IDXGIFactory3, &IID_IDXGIFactory4, &IID_IDXGIFactory5, &IID_IDXGIFactory6,
                                          &IID_IDXGIFactory7, NULL};
static const IID *const adapter_iids[] = {&IID_IDXGIObject, &IID_IDXGIAdapter, &IID_IDXGIAdapter1, &IID_IDXGIAdapter2,
                                          &IID_IDXGIAdapter3, &IID_IDXGIAdapter4, NULL};

struct factory { struct object o; };
struct adapter { struct object o; struct factory *factory; };

static HRESULT STDMETHODCALLTYPE dxgi_GetPrivateData(void *self, REFGUID g, UINT *size, void *data) { return DXGI_ERROR_NOT_FOUND; }
static HRESULT STDMETHODCALLTYPE dxgi_SetPrivateData(void *self, REFGUID g, UINT size, const void *data) { return S_OK; }
static HRESULT STDMETHODCALLTYPE dxgi_SetPrivateDataInterface(void *self, REFGUID g, const IUnknown *u) { return S_OK; }
#define DXGI_OBJECT_METHODS(v) do { OBJECT_METHODS(v); (v)->GetPrivateData = (void *)dxgi_GetPrivateData; \
    (v)->SetPrivateData = (void *)dxgi_SetPrivateData; (v)->SetPrivateDataInterface = (void *)dxgi_SetPrivateDataInterface; } while (0)

/* ---- the adapter ---- */

static void adapter_desc(DXGI_ADAPTER_DESC3 *d) {
    memset(d, 0, sizeof *d);
    MultiByteToWideChar(CP_UTF8, 0, ue5m_gpu.name, -1, d->Description, ARRAYSIZE(d->Description));
    d->VendorId = 0x106b;   /* Apple */
    d->DeviceId = 0;
    d->DedicatedVideoMemory = ue5m_gpu.working_set;
    d->SharedSystemMemory = ue5m_gpu.working_set;
    d->AdapterLuid.LowPart = (DWORD)ue5m_gpu.registry_id;
    d->AdapterLuid.HighPart = (LONG)(ue5m_gpu.registry_id >> 32);
    d->Flags = DXGI_ADAPTER_FLAG3_NONE;
    d->GraphicsPreemptionGranularity = DXGI_GRAPHICS_PREEMPTION_DMA_BUFFER_BOUNDARY;
    d->ComputePreemptionGranularity = DXGI_COMPUTE_PREEMPTION_DMA_BUFFER_BOUNDARY;
}

static HRESULT STDMETHODCALLTYPE adapter_GetDesc(IDXGIAdapter4 *self, DXGI_ADAPTER_DESC *out) {
    DXGI_ADAPTER_DESC3 d; adapter_desc(&d);
    memcpy(out->Description, d.Description, sizeof out->Description);
    out->VendorId = d.VendorId; out->DeviceId = d.DeviceId; out->SubSysId = 0; out->Revision = 0;
    out->DedicatedVideoMemory = d.DedicatedVideoMemory; out->DedicatedSystemMemory = 0;
    out->SharedSystemMemory = d.SharedSystemMemory; out->AdapterLuid = d.AdapterLuid;
    return S_OK;
}
static HRESULT STDMETHODCALLTYPE adapter_GetDesc1(IDXGIAdapter4 *self, DXGI_ADAPTER_DESC1 *out) {
    adapter_GetDesc(self, (DXGI_ADAPTER_DESC *)out);
    out->Flags = 0;
    return S_OK;
}
static HRESULT STDMETHODCALLTYPE adapter_GetDesc2(IDXGIAdapter4 *self, DXGI_ADAPTER_DESC2 *out) {
    DXGI_ADAPTER_DESC3 d; adapter_desc(&d);
    memcpy(out, &d, sizeof *out);   /* DESC2 is DESC3 with the flags' type differing only */
    return S_OK;
}
static HRESULT STDMETHODCALLTYPE adapter_GetDesc3(IDXGIAdapter4 *self, DXGI_ADAPTER_DESC3 *out) {
    adapter_desc(out);
    return S_OK;
}
static HRESULT STDMETHODCALLTYPE adapter_EnumOutputs(IDXGIAdapter4 *self, UINT i, IDXGIOutput **out) {
    /* TODO(swap chain step): one output, the Mac's main display */
    if (out) *out = NULL;
    return DXGI_ERROR_NOT_FOUND;
}
static HRESULT STDMETHODCALLTYPE adapter_CheckInterfaceSupport(IDXGIAdapter4 *self, REFGUID g, LARGE_INTEGER *version) {
    return DXGI_ERROR_UNSUPPORTED;
}
static HRESULT STDMETHODCALLTYPE adapter_QueryVideoMemoryInfo(IDXGIAdapter4 *self, UINT node,
                                                              DXGI_MEMORY_SEGMENT_GROUP group, DXGI_QUERY_VIDEO_MEMORY_INFO *info) {
    memset(info, 0, sizeof *info);
    info->Budget = group == DXGI_MEMORY_SEGMENT_GROUP_LOCAL ? ue5m_gpu.working_set : 0;
    return S_OK;
}
static HRESULT STDMETHODCALLTYPE adapter_SetVideoMemoryReservation(IDXGIAdapter4 *self, UINT node,
                                                                   DXGI_MEMORY_SEGMENT_GROUP g, UINT64 r) { return S_OK; }
static HRESULT STDMETHODCALLTYPE adapter_GetParent(IDXGIAdapter4 *self, REFIID riid, void **out) {
    return object_QueryInterface(((struct adapter *)self)->factory, riid, out);
}
static void adapter_destroy(struct object *o) { object_Release(((struct adapter *)o)->factory); }

static HRESULT adapter_create(struct factory *f, REFIID riid, void **out) {
    struct adapter *a = calloc(1, sizeof *a);
    object_init(&a->o, &adapter_vtbl, NULL, adapter_iids, adapter_destroy);
    a->factory = f; object_AddRef(f);
    HRESULT hr = object_QueryInterface(a, riid, out);
    object_Release(a);
    return hr;
}

/* ---- the factory ---- */

static HRESULT STDMETHODCALLTYPE factory_EnumAdapters(IDXGIFactory7 *self, UINT i, IDXGIAdapter **out) {
    TRACE("EnumAdapters %u", i);
    if (!out) return ue5m_fail(E_INVALIDARG);
    if (i) { *out = NULL; return DXGI_ERROR_NOT_FOUND; }
    return adapter_create((struct factory *)self, &IID_IDXGIAdapter, (void **)out);
}
static HRESULT STDMETHODCALLTYPE factory_EnumAdapters1(IDXGIFactory7 *self, UINT i, IDXGIAdapter1 **out) {
    return factory_EnumAdapters(self, i, (IDXGIAdapter **)out);
}
static HRESULT STDMETHODCALLTYPE factory_EnumAdapterByLuid(IDXGIFactory7 *self, LUID luid, REFIID riid, void **out) {
    return adapter_create((struct factory *)self, riid, out);
}
static HRESULT STDMETHODCALLTYPE factory_EnumAdapterByGpuPreference(IDXGIFactory7 *self, UINT i, DXGI_GPU_PREFERENCE p,
                                                                    REFIID riid, void **out) {
    TRACE("EnumAdapterByGpuPreference %u %u %08lx", i, p, riid->Data1);
    if (i) { if (out) *out = NULL; return DXGI_ERROR_NOT_FOUND; }
    return adapter_create((struct factory *)self, riid, out);
}
static HRESULT STDMETHODCALLTYPE factory_EnumWarpAdapter(IDXGIFactory7 *self, REFIID riid, void **out) {
    if (out) *out = NULL;
    return DXGI_ERROR_NOT_FOUND;
}
static BOOL STDMETHODCALLTYPE factory_IsCurrent(IDXGIFactory7 *self) { return TRUE; }
static BOOL STDMETHODCALLTYPE factory_IsWindowedStereoEnabled(IDXGIFactory7 *self) { return FALSE; }
static HRESULT STDMETHODCALLTYPE factory_MakeWindowAssociation(IDXGIFactory7 *self, HWND w, UINT flags) { return S_OK; }
static HRESULT STDMETHODCALLTYPE factory_GetWindowAssociation(IDXGIFactory7 *self, HWND *w) { *w = NULL; return S_OK; }
static UINT STDMETHODCALLTYPE factory_GetCreationFlags(IDXGIFactory7 *self) { return 0; }
static HRESULT STDMETHODCALLTYPE factory_CheckFeatureSupport(IDXGIFactory7 *self, DXGI_FEATURE f, void *data, UINT size) {
    if (f == DXGI_FEATURE_PRESENT_ALLOW_TEARING && size == sizeof(BOOL)) { *(BOOL *)data = TRUE; return S_OK; }
    return DXGI_ERROR_UNSUPPORTED;
}
static HRESULT STDMETHODCALLTYPE factory_RegisterAdaptersChangedEvent(IDXGIFactory7 *self, HANDLE e, DWORD *cookie) {
    *cookie = 1; return S_OK;
}
static HRESULT STDMETHODCALLTYPE factory_UnregisterAdaptersChangedEvent(IDXGIFactory7 *self, DWORD cookie) { return S_OK; }

static HRESULT STDMETHODCALLTYPE factory_CreateSwapChainForHwnd(IDXGIFactory7 *self, IUnknown *device, HWND hwnd,
        const DXGI_SWAP_CHAIN_DESC1 *desc, const DXGI_SWAP_CHAIN_FULLSCREEN_DESC *fs, IDXGIOutput *output, IDXGISwapChain1 **out) {
    return swapchain_create((IUnknown *)self, device, hwnd, desc, out);
}
static HRESULT STDMETHODCALLTYPE factory_CreateSwapChain(IDXGIFactory7 *self, IUnknown *device, DXGI_SWAP_CHAIN_DESC *d,
                                                         IDXGISwapChain **out) {
    DXGI_SWAP_CHAIN_DESC1 d1 = {d->BufferDesc.Width, d->BufferDesc.Height, d->BufferDesc.Format, FALSE, d->SampleDesc,
                                d->BufferUsage, d->BufferCount, DXGI_SCALING_STRETCH, d->SwapEffect,
                                DXGI_ALPHA_MODE_UNSPECIFIED, d->Flags};
    return swapchain_create((IUnknown *)self, device, d->OutputWindow, &d1, (IDXGISwapChain1 **)out);
}

UE5M_EXPORT HRESULT WINAPI ue5m_CreateDXGIFactory2(UINT flags, REFIID riid, void **out) {
    TRACE("CreateDXGIFactory %x %08lx", flags, riid->Data1);
    static LONG once;
    if (!InterlockedExchange(&once, 1)) {
        ue5m_fill_IDXGIFactory7Vtbl(&factory_vtbl);
        DXGI_OBJECT_METHODS(&factory_vtbl);
        factory_vtbl.EnumAdapters = factory_EnumAdapters;
        factory_vtbl.EnumAdapters1 = factory_EnumAdapters1;
        factory_vtbl.EnumAdapterByLuid = factory_EnumAdapterByLuid;
        factory_vtbl.EnumAdapterByGpuPreference = factory_EnumAdapterByGpuPreference;
        factory_vtbl.EnumWarpAdapter = factory_EnumWarpAdapter;
        factory_vtbl.IsCurrent = factory_IsCurrent;
        factory_vtbl.IsWindowedStereoEnabled = factory_IsWindowedStereoEnabled;
        factory_vtbl.MakeWindowAssociation = factory_MakeWindowAssociation;
        factory_vtbl.GetWindowAssociation = factory_GetWindowAssociation;
        factory_vtbl.GetCreationFlags = factory_GetCreationFlags;
        factory_vtbl.CheckFeatureSupport = factory_CheckFeatureSupport;
        factory_vtbl.RegisterAdaptersChangedEvent = factory_RegisterAdaptersChangedEvent;
        factory_vtbl.UnregisterAdaptersChangedEvent = factory_UnregisterAdaptersChangedEvent;
        factory_vtbl.CreateSwapChain = factory_CreateSwapChain;
        factory_vtbl.CreateSwapChainForHwnd = factory_CreateSwapChainForHwnd;
        ue5m_fill_IDXGIAdapter4Vtbl(&adapter_vtbl);
        DXGI_OBJECT_METHODS(&adapter_vtbl);
        adapter_vtbl.GetParent = adapter_GetParent;
        adapter_vtbl.GetDesc = adapter_GetDesc;
        adapter_vtbl.GetDesc1 = adapter_GetDesc1;
        adapter_vtbl.GetDesc2 = adapter_GetDesc2;
        adapter_vtbl.GetDesc3 = adapter_GetDesc3;
        adapter_vtbl.EnumOutputs = adapter_EnumOutputs;
        adapter_vtbl.CheckInterfaceSupport = adapter_CheckInterfaceSupport;
        adapter_vtbl.QueryVideoMemoryInfo = adapter_QueryVideoMemoryInfo;
        adapter_vtbl.SetVideoMemoryReservation = adapter_SetVideoMemoryReservation;
    }
    struct factory *f = calloc(1, sizeof *f);
    object_init(&f->o, &factory_vtbl, NULL, factory_iids, NULL);
    HRESULT hr = object_QueryInterface(f, riid, out);
    object_Release(f);
    return hr;
}
