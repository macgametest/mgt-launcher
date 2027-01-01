/* The Windows half of ue5-metal: Direct3D 12 and DXGI objects, and command lists that record into a stream. No Metal
   here: everything the GPU does is one call to the Mac half (../shared/calls.h). */
#pragma once
#define COBJMACROS
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <winternl.h>
#include <d3d12.h>
#include <dxgi1_6.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "../shared/calls.h"
#include "../shared/stream.h"
#define FMT_MTL(name) 0
#include "../shared/formats.h"

#define UE5M_EXPORT __declspec(dllexport)

/* the crossing */
NTSTATUS ue5m_call(enum ue5m_call code, void *args);
extern struct uc_init ue5m_gpu;

/* logging: always the first time of a kind; everything with UE5M_LOG=1 */
extern int ue5m_verbose;
void ue5m_log(const char *fmt, ...);
#define TRACE(...) do { if (ue5m_verbose) ue5m_log(__VA_ARGS__); } while (0)
void ue5m_unimplemented(const char *what);

/* every COM table (stubs.c, made by tools/gen_stubs.py) */
#define UE5M_INTERFACES(X) \
    X(ID3D12Device10) X(ID3D12CommandQueue) X(ID3D12CommandAllocator) X(ID3D12GraphicsCommandList7) \
    X(ID3D12Fence1) X(ID3D12Heap1) X(ID3D12Resource2) X(ID3D12DescriptorHeap) X(ID3D12RootSignature) \
    X(ID3D12PipelineState) X(ID3D12QueryHeap) X(ID3D12CommandSignature) X(ID3D12PipelineLibrary1) \
    X(IDXGIFactory7) X(IDXGIAdapter4) X(IDXGIOutput6) X(IDXGISwapChain4)
#define UE5M_FILL_DECL(n) void ue5m_fill_##n##Vtbl(n##Vtbl *v);
UE5M_INTERFACES(UE5M_FILL_DECL)

/* the parts every Direct3D 12 object has (ID3D12Object, ID3D12DeviceChild): a name, no private data */
struct object {
    void *vtbl;
    LONG refs;
    struct device *device;
    const IID *const *iids;     /* the interfaces it answers, NULL-terminated */
    void (*destroy)(struct object *);
};
HRESULT STDMETHODCALLTYPE object_QueryInterface(void *self, REFIID riid, void **out);
ULONG STDMETHODCALLTYPE object_AddRef(void *self);
ULONG STDMETHODCALLTYPE object_Release(void *self);
HRESULT STDMETHODCALLTYPE object_GetPrivateData(void *self, REFGUID guid, UINT *size, void *data);
HRESULT STDMETHODCALLTYPE object_SetPrivateData(void *self, REFGUID guid, UINT size, const void *data);
HRESULT STDMETHODCALLTYPE object_SetPrivateDataInterface(void *self, REFGUID guid, const IUnknown *data);
HRESULT STDMETHODCALLTYPE object_SetName(void *self, const WCHAR *name);
HRESULT STDMETHODCALLTYPE object_GetDevice(void *self, REFIID riid, void **out);
#define OBJECT_METHODS(v) do { \
    (v)->QueryInterface = (void *)object_QueryInterface; (v)->AddRef = (void *)object_AddRef; \
    (v)->Release = (void *)object_Release; } while (0)
#define D3D12_OBJECT_METHODS(v) do { OBJECT_METHODS(v); \
    (v)->GetPrivateData = (void *)object_GetPrivateData; (v)->SetPrivateData = (void *)object_SetPrivateData; \
    (v)->SetPrivateDataInterface = (void *)object_SetPrivateDataInterface; (v)->SetName = (void *)object_SetName; } while (0)
#define D3D12_CHILD_METHODS(v) do { D3D12_OBJECT_METHODS(v); (v)->GetDevice = (void *)object_GetDevice; } while (0)
void object_init(struct object *o, void *vtbl, struct device *device, const IID *const *iids, void (*destroy)(struct object *));

/* a failure the program sees, said once per place (UE5 turns many into a fatal error without saying which call) */
#define ue5m_fail(hr) ({ static LONG said_; HRESULT hr_ = (hr); \
    if (!InterlockedExchange(&said_, 1)) ue5m_log("%s returns %08lx", __func__, (unsigned long)hr_); hr_; })

/* the device */
struct device {
    struct object o;
    LUID luid;
};
HRESULT device_create(REFIID riid, void **out);

/* a fence */
struct fence {
    struct object o;
    uint64_t handle;
};
struct fence *fence_from(ID3D12Fence *f);
HRESULT fence_create(struct device *d, UINT64 initial, REFIID riid, void **out);

/* a command queue */
struct queue {
    struct object o;
    D3D12_COMMAND_QUEUE_DESC desc;
    uint64_t handle;
};
HRESULT queue_create(struct device *d, const D3D12_COMMAND_QUEUE_DESC *desc, REFIID riid, void **out);
struct queue *queue_from(IUnknown *u);

/* resources (resource.c) */
struct resource {
    struct object o;
    D3D12_RESOURCE_DESC desc;
    D3D12_HEAP_PROPERTIES heap;
    uint64_t handle;            /* MTLBuffer or MTLTexture */
    uint64_t gpu_address, resource_id;
    void *cpu;                  /* buffers the CPU can see */
};
struct resource *resource_from(ID3D12Resource *r);
HRESULT resource_create(struct device *d, const D3D12_HEAP_PROPERTIES *heap, const D3D12_RESOURCE_DESC *desc,
                        REFIID riid, void **out);
struct resource *resource_wrap(struct device *d, const D3D12_RESOURCE_DESC *desc, uint64_t handle, uint64_t resource_id);
HRESULT swapchain_create(IUnknown *factory, IUnknown *device, HWND hwnd, const DXGI_SWAP_CHAIN_DESC1 *desc, IDXGISwapChain1 **out);
struct dheap {
    struct object o;
    D3D12_DESCRIPTOR_HEAP_DESC desc;
    BYTE *cpu;
    uint64_t gpu, buffer;       /* shader-visible ones: GPU memory (the buffer's handle) */
};
struct query_heap { struct object o; D3D12_QUERY_HEAP_DESC desc; uint64_t buffer; };
struct query_heap *query_heap_from(ID3D12QueryHeap *q);
void footprint(const D3D12_RESOURCE_DESC *desc, UINT sub, UINT64 base, D3D12_PLACED_SUBRESOURCE_FOOTPRINT *fp,
               UINT *rows, UINT64 *row_size, UINT64 *total);
void resource_methods(ID3D12Device10Vtbl *v);
void pipeline_methods(ID3D12Device10Vtbl *v);      /* pipeline.c */
const void *rts0_find(const void *data, SIZE_T size, SIZE_T *part_size);   /* rootsig.c */     /* the device's creation methods for resources and views */

/* command allocators and lists */
struct list {
    struct object o;
    D3D12_COMMAND_LIST_TYPE type;
    BOOL open;
    struct stream s;
};
void cmd_methods(ID3D12GraphicsCommandList7Vtbl *v);   /* cmd.c */

/* pipeline.c */
struct rootsig { struct object o; void *blob; SIZE_T size; uint64_t handle; };
struct cmdsig { struct object o; UINT stride, count; D3D12_INDIRECT_ARGUMENT_DESC *args; struct rootsig *rootsig; };
enum { ST_VS, ST_PS, ST_DS, ST_HS, ST_GS, ST_CS, ST_AS, ST_MS, ST_COUNT };
struct pipeline {
    struct object o;
    BOOL compute;
    struct rootsig *rootsig;
    uint64_t hash[ST_COUNT];
    uint64_t handle;
};
HRESULT allocator_create(struct device *d, D3D12_COMMAND_LIST_TYPE type, REFIID riid, void **out);
HRESULT list_create(struct device *d, D3D12_COMMAND_LIST_TYPE type, ID3D12CommandAllocator *alloc,
                    ID3D12PipelineState *pso, BOOL closed, REFIID riid, void **out);
/* a closed list's recording, for ExecuteCommandLists */
void list_recording(ID3D12CommandList *l, const void **data, size_t *size);

/* DXGI (dxgi.c) */
UE5M_EXPORT HRESULT WINAPI ue5m_CreateDXGIFactory2(UINT flags, REFIID riid, void **out);
