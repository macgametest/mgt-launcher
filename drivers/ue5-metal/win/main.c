/* d3d12core.dll: the module, the crossing, the exported functions and the parts every object shares. */
#include <stdarg.h>
#include "ue5m.h"

typedef UINT64 unixlib_handle_t;
extern unixlib_handle_t __wine_unixlib_handle;
extern NTSTATUS (WINAPI *__wine_unix_call_dispatcher)(unixlib_handle_t, unsigned int, void *);
extern NTSTATUS WINAPI __wine_init_unix_call(void);

struct uc_init ue5m_gpu;
int ue5m_verbose;

/* The Agility SDK version this runtime answers as (a program built for a newer one refuses an older runtime). */
UE5M_EXPORT const UINT D3D12SDKVersion = 616;
UE5M_EXPORT const char *D3D12SDKPath = ".\\";

NTSTATUS ue5m_call(enum ue5m_call code, void *args) {
    return __wine_unix_call_dispatcher(__wine_unixlib_handle, code, args);
}

void ue5m_log(const char *fmt, ...) {
    char line[1024];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(line, sizeof line - 2, fmt, ap);
    va_end(ap);
    if (n < 0) return;
    if (n > (int)sizeof line - 2) n = sizeof line - 2;
    line[n++] = '\n'; line[n] = 0;
    fprintf(stderr, "[ue5m] %s", line);
}

void ue5m_unimplemented(const char *what) {
    ue5m_log("not implemented: %s", what);
}

BOOL WINAPI DllMain(HINSTANCE instance, DWORD reason, void *reserved) {
    if (reason == DLL_PROCESS_ATTACH) {
        DisableThreadLibraryCalls(instance);
        if (__wine_init_unix_call()) return FALSE;
        const char *v = getenv("UE5M_LOG");
        ue5m_verbose = v && *v == '1';
        if (ue5m_call(UC_INIT, &ue5m_gpu)) return FALSE;
        ue5m_log("%s, Apple family %u, shader converter %s", ue5m_gpu.name, ue5m_gpu.apple_family,
                 ue5m_gpu.converter ? "loaded" : "MISSING");
    }
    return TRUE;
}

/* ---- the parts every object shares ---- */

void object_init(struct object *o, void *vtbl, struct device *device, const IID *const *iids,
                 void (*destroy)(struct object *)) {
    o->vtbl = vtbl; o->refs = 1; o->device = device; o->iids = iids; o->destroy = destroy;
    if (device) ID3D12Device10_AddRef((ID3D12Device10 *)device);
}

HRESULT STDMETHODCALLTYPE object_QueryInterface(void *self, REFIID riid, void **out) {
    struct object *o = self;
    if (!out) return ue5m_fail(E_POINTER);
    if (IsEqualGUID(riid, &IID_IUnknown)) goto yes;
    for (const IID *const *i = o->iids; *i; i++)
        if (IsEqualGUID(riid, *i)) goto yes;
    *out = NULL;
    TRACE("QueryInterface: no %08lx-%04x-%04x", riid->Data1, riid->Data2, riid->Data3);
    return E_NOINTERFACE;
yes:
    object_AddRef(o);
    *out = o;
    return S_OK;
}

ULONG STDMETHODCALLTYPE object_AddRef(void *self) {
    return InterlockedIncrement(&((struct object *)self)->refs);
}

ULONG STDMETHODCALLTYPE object_Release(void *self) {
    struct object *o = self;
    ULONG n = InterlockedDecrement(&o->refs);
    if (!n) {
        struct device *d = o->device;
        if (o->destroy) o->destroy(o);
        free(o);
        if (d) ID3D12Device10_Release((ID3D12Device10 *)d);
    }
    return n;
}

HRESULT STDMETHODCALLTYPE object_GetPrivateData(void *self, REFGUID guid, UINT *size, void *data) {
    return DXGI_ERROR_NOT_FOUND;
}
HRESULT STDMETHODCALLTYPE object_SetPrivateData(void *self, REFGUID guid, UINT size, const void *data) { return S_OK; }
HRESULT STDMETHODCALLTYPE object_SetPrivateDataInterface(void *self, REFGUID guid, const IUnknown *data) { return S_OK; }
HRESULT STDMETHODCALLTYPE object_SetName(void *self, const WCHAR *name) { return S_OK; }
HRESULT STDMETHODCALLTYPE object_GetDevice(void *self, REFIID riid, void **out) {
    struct object *o = self;
    return object_QueryInterface(o->device, riid, out);
}

/* ---- exported functions ---- */

UE5M_EXPORT HRESULT WINAPI D3D12CreateDevice(IUnknown *adapter, D3D_FEATURE_LEVEL level, REFIID riid, void **out) {
    TRACE("D3D12CreateDevice level %x", level);
    if (level > D3D_FEATURE_LEVEL_12_2) return ue5m_fail(E_INVALIDARG);
    if (!out) return S_FALSE;   /* "the device could be made" */
    return device_create(riid, out);
}

UE5M_EXPORT HRESULT WINAPI D3D12GetDebugInterface(REFIID riid, void **out) {
    TRACE("D3D12GetDebugInterface %08lx", riid->Data1);
    if (out) *out = NULL;
    return E_NOINTERFACE;
}

UE5M_EXPORT HRESULT WINAPI D3D12EnableExperimentalFeatures(UINT n, const IID *iids, void *configs, UINT *sizes) {
    TRACE("D3D12EnableExperimentalFeatures %u", n);
    return E_NOINTERFACE;
}

UE5M_EXPORT HRESULT WINAPI D3D12GetInterface(REFCLSID clsid, REFIID riid, void **out) {
    TRACE("D3D12GetInterface %08lx-%04x, %08lx", clsid->Data1, clsid->Data2, riid->Data1);
    if (out) *out = NULL;
    return E_NOINTERFACE;
}
