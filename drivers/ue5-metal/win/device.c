/* ID3D12Device10: object creation and what the device answers. */
#include "ue5m.h"

static ID3D12Device10Vtbl device_vtbl;
static const IID *const device_iids[] = {
    &IID_ID3D12Object, &IID_ID3D12Device, &IID_ID3D12Device1, &IID_ID3D12Device2, &IID_ID3D12Device3,
    &IID_ID3D12Device4, &IID_ID3D12Device5, &IID_ID3D12Device6, &IID_ID3D12Device7, &IID_ID3D12Device8,
    &IID_ID3D12Device9, &IID_ID3D12Device10, NULL};

static struct device *the_device;   /* one per process, as Windows hands out the same device for the same adapter */

static UINT STDMETHODCALLTYPE device_GetNodeCount(ID3D12Device10 *self) { return 1; }

static LUID *STDMETHODCALLTYPE device_GetAdapterLuid(ID3D12Device10 *self, LUID *ret) {
    *ret = ((struct device *)self)->luid;
    return ret;
}

static HRESULT STDMETHODCALLTYPE device_GetDeviceRemovedReason(ID3D12Device10 *self) { return S_OK; }

static UINT STDMETHODCALLTYPE device_GetDescriptorHandleIncrementSize(ID3D12Device10 *self, D3D12_DESCRIPTOR_HEAP_TYPE t) {
    /* shader-visible kinds: the converter's IRDescriptorTableEntry; render targets and depth: ours (descriptor.c) */
    return t == D3D12_DESCRIPTOR_HEAP_TYPE_RTV || t == D3D12_DESCRIPTOR_HEAP_TYPE_DSV ? 64 : 24;
}

static HRESULT STDMETHODCALLTYPE device_CreateCommandQueue(ID3D12Device10 *self, const D3D12_COMMAND_QUEUE_DESC *desc,
                                                           REFIID riid, void **out) {
    return queue_create((struct device *)self, desc, riid, out);
}

static HRESULT STDMETHODCALLTYPE device_CreateCommandQueue1(ID3D12Device10 *self, const D3D12_COMMAND_QUEUE_DESC *desc,
                                                            REFIID creator, REFIID riid, void **out) {
    return queue_create((struct device *)self, desc, riid, out);
}

static HRESULT STDMETHODCALLTYPE device_CreateCommandAllocator(ID3D12Device10 *self, D3D12_COMMAND_LIST_TYPE type,
                                                               REFIID riid, void **out) {
    return allocator_create((struct device *)self, type, riid, out);
}

static HRESULT STDMETHODCALLTYPE device_CreateCommandList(ID3D12Device10 *self, UINT mask, D3D12_COMMAND_LIST_TYPE type,
                                                          ID3D12CommandAllocator *alloc, ID3D12PipelineState *pso,
                                                          REFIID riid, void **out) {
    return list_create((struct device *)self, type, alloc, pso, FALSE, riid, out);
}

static HRESULT STDMETHODCALLTYPE device_CreateCommandList1(ID3D12Device10 *self, UINT mask, D3D12_COMMAND_LIST_TYPE type,
                                                           D3D12_COMMAND_LIST_FLAGS flags, REFIID riid, void **out) {
    return list_create((struct device *)self, type, NULL, NULL, TRUE, riid, out);
}

static HRESULT STDMETHODCALLTYPE device_CreateFence(ID3D12Device10 *self, UINT64 initial, D3D12_FENCE_FLAGS flags,
                                                    REFIID riid, void **out) {
    return fence_create((struct device *)self, initial, riid, out);
}

/* ---- CheckFeatureSupport: what UE5's D3D12 RHI asks, answered for the converter on an Apple GPU ---- */

static HRESULT feature(D3D12_FEATURE f, void *data, UINT size) {
#define WANT(T) do { if (size != sizeof(T)) return ue5m_fail(E_INVALIDARG); } while (0)
    switch (f) {
    case D3D12_FEATURE_D3D12_OPTIONS: {
        WANT(D3D12_FEATURE_DATA_D3D12_OPTIONS);
        D3D12_FEATURE_DATA_D3D12_OPTIONS *o = data;
        memset(o, 0, size);
        o->DoublePrecisionFloatShaderOps = FALSE;
        o->OutputMergerLogicOp = FALSE;
        o->MinPrecisionSupport = D3D12_SHADER_MIN_PRECISION_SUPPORT_16_BIT;
        o->TiledResourcesTier = D3D12_TILED_RESOURCES_TIER_NOT_SUPPORTED;
        o->ResourceBindingTier = D3D12_RESOURCE_BINDING_TIER_3;
        o->PSSpecifiedStencilRefSupported = TRUE;
        o->TypedUAVLoadAdditionalFormats = TRUE;
        o->ROVsSupported = TRUE;
        o->ConservativeRasterizationTier = D3D12_CONSERVATIVE_RASTERIZATION_TIER_NOT_SUPPORTED;
        o->MaxGPUVirtualAddressBitsPerResource = 40;
        o->StandardSwizzle64KBSupported = FALSE;
        o->CrossNodeSharingTier = D3D12_CROSS_NODE_SHARING_TIER_NOT_SUPPORTED;
        o->CrossAdapterRowMajorTextureSupported = FALSE;
        o->VPAndRTArrayIndexFromAnyShaderFeedingRasterizerSupportedWithoutGSEmulation = TRUE;
        o->ResourceHeapTier = D3D12_RESOURCE_HEAP_TIER_2;
        return S_OK;
    }
    case D3D12_FEATURE_D3D12_OPTIONS1: {
        WANT(D3D12_FEATURE_DATA_D3D12_OPTIONS1);
        D3D12_FEATURE_DATA_D3D12_OPTIONS1 *o = data;
        memset(o, 0, size);
        o->WaveOps = TRUE;
        o->WaveLaneCountMin = o->WaveLaneCountMax = ue5m_gpu.simd_width;
        o->TotalLaneCount = 32 * 1024;
        o->ExpandedComputeResourceStates = TRUE;
        o->Int64ShaderOps = TRUE;
        return S_OK;
    }
    case D3D12_FEATURE_D3D12_OPTIONS3: {
        WANT(D3D12_FEATURE_DATA_D3D12_OPTIONS3);
        D3D12_FEATURE_DATA_D3D12_OPTIONS3 *o = data;
        memset(o, 0, size);
        o->CopyQueueTimestampQueriesSupported = TRUE;
        o->CastingFullyTypedFormatSupported = TRUE;
        o->WriteBufferImmediateSupportFlags = D3D12_COMMAND_LIST_SUPPORT_FLAG_DIRECT | D3D12_COMMAND_LIST_SUPPORT_FLAG_COMPUTE;
        o->BarycentricsSupported = FALSE;
        return S_OK;
    }
    /* 64-bit atomics on typed and heap resources (Nanite's, and part of what UE5 asks before choosing its SM6 shaders):
       Apple 9 and later GPUs have them on 64-bit textures (RG32Uint); none in group shared memory */
    case D3D12_FEATURE_D3D12_OPTIONS9: {
        WANT(D3D12_FEATURE_DATA_D3D12_OPTIONS9);
        D3D12_FEATURE_DATA_D3D12_OPTIONS9 *o = data;
        memset(o, 0, size);
        o->AtomicInt64OnTypedResourceSupported = ue5m_gpu.apple_family >= 9;
        return S_OK;
    }
    case D3D12_FEATURE_D3D12_OPTIONS11: {
        WANT(D3D12_FEATURE_DATA_D3D12_OPTIONS11);
        ((D3D12_FEATURE_DATA_D3D12_OPTIONS11 *)data)->AtomicInt64OnDescriptorHeapResourceSupported = ue5m_gpu.apple_family >= 9;
        return S_OK;
    }
    case D3D12_FEATURE_ARCHITECTURE: {
        WANT(D3D12_FEATURE_DATA_ARCHITECTURE);
        D3D12_FEATURE_DATA_ARCHITECTURE *a = data;
        a->TileBasedRenderer = FALSE; a->UMA = TRUE; a->CacheCoherentUMA = TRUE;
        return S_OK;
    }
    case D3D12_FEATURE_ARCHITECTURE1: {
        WANT(D3D12_FEATURE_DATA_ARCHITECTURE1);
        D3D12_FEATURE_DATA_ARCHITECTURE1 *a = data;
        a->TileBasedRenderer = FALSE; a->UMA = TRUE; a->CacheCoherentUMA = TRUE; a->IsolatedMMU = TRUE;
        return S_OK;
    }
    case D3D12_FEATURE_FEATURE_LEVELS: {
        WANT(D3D12_FEATURE_DATA_FEATURE_LEVELS);
        D3D12_FEATURE_DATA_FEATURE_LEVELS *l = data;
        l->MaxSupportedFeatureLevel = 0;
        for (UINT i = 0; i < l->NumFeatureLevels; i++)
            if (l->pFeatureLevelsRequested[i] <= D3D_FEATURE_LEVEL_12_1 && l->pFeatureLevelsRequested[i] > l->MaxSupportedFeatureLevel)
                l->MaxSupportedFeatureLevel = l->pFeatureLevelsRequested[i];
        return S_OK;
    }
    case D3D12_FEATURE_SHADER_MODEL: {
        WANT(D3D12_FEATURE_DATA_SHADER_MODEL);
        D3D12_FEATURE_DATA_SHADER_MODEL *m = data;
        if (m->HighestShaderModel > D3D_SHADER_MODEL_6_6) m->HighestShaderModel = D3D_SHADER_MODEL_6_6;
        return S_OK;
    }
    case D3D12_FEATURE_ROOT_SIGNATURE: {
        WANT(D3D12_FEATURE_DATA_ROOT_SIGNATURE);
        D3D12_FEATURE_DATA_ROOT_SIGNATURE *r = data;
        if (r->HighestVersion > D3D_ROOT_SIGNATURE_VERSION_1_1) r->HighestVersion = D3D_ROOT_SIGNATURE_VERSION_1_1;
        return S_OK;
    }
    case D3D12_FEATURE_GPU_VIRTUAL_ADDRESS_SUPPORT: {
        WANT(D3D12_FEATURE_DATA_GPU_VIRTUAL_ADDRESS_SUPPORT);
        D3D12_FEATURE_DATA_GPU_VIRTUAL_ADDRESS_SUPPORT *g = data;
        g->MaxGPUVirtualAddressBitsPerResource = 40; g->MaxGPUVirtualAddressBitsPerProcess = 47;
        return S_OK;
    }
    case D3D12_FEATURE_SHADER_CACHE: {
        WANT(D3D12_FEATURE_DATA_SHADER_CACHE);
        ((D3D12_FEATURE_DATA_SHADER_CACHE *)data)->SupportFlags = D3D12_SHADER_CACHE_SUPPORT_SINGLE_PSO;
        return S_OK;
    }
    case D3D12_FEATURE_COMMAND_QUEUE_PRIORITY: {
        WANT(D3D12_FEATURE_DATA_COMMAND_QUEUE_PRIORITY);
        D3D12_FEATURE_DATA_COMMAND_QUEUE_PRIORITY *p = data;
        p->PriorityForTypeIsSupported = p->Priority != D3D12_COMMAND_QUEUE_PRIORITY_GLOBAL_REALTIME;
        return S_OK;
    }
    case D3D12_FEATURE_FORMAT_SUPPORT: {
        WANT(D3D12_FEATURE_DATA_FORMAT_SUPPORT);
        D3D12_FEATURE_DATA_FORMAT_SUPPORT *s = data;
        /* TODO(rung 2): from the format table; for now everything a render target and texture usually is */
        s->Support1 = D3D12_FORMAT_SUPPORT1_BUFFER | D3D12_FORMAT_SUPPORT1_TEXTURE2D | D3D12_FORMAT_SUPPORT1_TEXTURE3D |
                      D3D12_FORMAT_SUPPORT1_TEXTURECUBE | D3D12_FORMAT_SUPPORT1_SHADER_LOAD | D3D12_FORMAT_SUPPORT1_SHADER_SAMPLE |
                      D3D12_FORMAT_SUPPORT1_MIP | D3D12_FORMAT_SUPPORT1_RENDER_TARGET | D3D12_FORMAT_SUPPORT1_BLENDABLE |
                      D3D12_FORMAT_SUPPORT1_TYPED_UNORDERED_ACCESS_VIEW;
        s->Support2 = D3D12_FORMAT_SUPPORT2_UAV_TYPED_LOAD | D3D12_FORMAT_SUPPORT2_UAV_TYPED_STORE;
        return S_OK;
    }
    case D3D12_FEATURE_MULTISAMPLE_QUALITY_LEVELS: {
        WANT(D3D12_FEATURE_DATA_MULTISAMPLE_QUALITY_LEVELS);
        D3D12_FEATURE_DATA_MULTISAMPLE_QUALITY_LEVELS *q = data;
        q->NumQualityLevels = (q->SampleCount == 1 || q->SampleCount == 2 || q->SampleCount == 4) ? 1 : 0;
        return S_OK;
    }
    case D3D12_FEATURE_FORMAT_INFO: {
        WANT(D3D12_FEATURE_DATA_FORMAT_INFO);
        D3D12_FEATURE_DATA_FORMAT_INFO *i = data;
        i->PlaneCount = (i->Format == DXGI_FORMAT_D24_UNORM_S8_UINT || i->Format == DXGI_FORMAT_D32_FLOAT_S8X24_UINT) ? 2 : 1;
        return S_OK;
    }
    case D3D12_FEATURE_D3D12_OPTIONS2: case D3D12_FEATURE_D3D12_OPTIONS4: case D3D12_FEATURE_D3D12_OPTIONS5:
    case D3D12_FEATURE_D3D12_OPTIONS6: case D3D12_FEATURE_D3D12_OPTIONS7: case D3D12_FEATURE_D3D12_OPTIONS8:
    case D3D12_FEATURE_D3D12_OPTIONS10:
    case D3D12_FEATURE_D3D12_OPTIONS12: case D3D12_FEATURE_D3D12_OPTIONS13: case D3D12_FEATURE_D3D12_OPTIONS14:
    case D3D12_FEATURE_D3D12_OPTIONS15: case D3D12_FEATURE_D3D12_OPTIONS16: 
    case D3D12_FEATURE_EXISTING_HEAPS: case D3D12_FEATURE_SERIALIZATION: case D3D12_FEATURE_CROSS_NODE:
    case D3D12_FEATURE_PROTECTED_RESOURCE_SESSION_SUPPORT: case D3D12_FEATURE_DISPLAYABLE:
        /* nothing of these: ray tracing, mesh shaders, VRS, sampler feedback, enhanced barriers are off (NOTE.md) */
        memset(data, 0, size);
        if (f == D3D12_FEATURE_D3D12_OPTIONS5) {
            D3D12_FEATURE_DATA_D3D12_OPTIONS5 *o = data;
            o->RenderPassesTier = D3D12_RENDER_PASS_TIER_0;
            o->RaytracingTier = D3D12_RAYTRACING_TIER_NOT_SUPPORTED;
        }
        if (f == D3D12_FEATURE_D3D12_OPTIONS12) ((D3D12_FEATURE_DATA_D3D12_OPTIONS12 *)data)->MSPrimitivesPipelineStatisticIncludesCulledPrimitives = D3D12_TRI_STATE_FALSE;
        TRACE("CheckFeatureSupport %d: all off", f);
        return S_OK;
    default:
        ue5m_log("CheckFeatureSupport: feature %d not answered", f);
        return ue5m_fail(E_INVALIDARG);
    }
#undef WANT
}

static HRESULT STDMETHODCALLTYPE device_CheckFeatureSupport(ID3D12Device10 *self, D3D12_FEATURE f, void *data, UINT size) {
    return feature(f, data, size);
}

static void device_destroy(struct object *o) { }

HRESULT device_create(REFIID riid, void **out) {
    if (!the_device) {
        static LONG once;
        if (!InterlockedExchange(&once, 1)) {
            ue5m_fill_ID3D12Device10Vtbl(&device_vtbl);
            D3D12_OBJECT_METHODS(&device_vtbl);
            device_vtbl.GetNodeCount = device_GetNodeCount;
            device_vtbl.GetAdapterLuid = device_GetAdapterLuid;
            device_vtbl.GetDeviceRemovedReason = device_GetDeviceRemovedReason;
            device_vtbl.GetDescriptorHandleIncrementSize = device_GetDescriptorHandleIncrementSize;
            device_vtbl.CreateCommandQueue = device_CreateCommandQueue;
            device_vtbl.CreateCommandQueue1 = device_CreateCommandQueue1;
            device_vtbl.CreateCommandAllocator = device_CreateCommandAllocator;
            device_vtbl.CreateCommandList = device_CreateCommandList;
            device_vtbl.CreateCommandList1 = device_CreateCommandList1;
            device_vtbl.CreateFence = device_CreateFence;
            device_vtbl.CheckFeatureSupport = device_CheckFeatureSupport;
            resource_methods(&device_vtbl);
            pipeline_methods(&device_vtbl);
        }
        struct device *d = calloc(1, sizeof *d);
        object_init(&d->o, &device_vtbl, NULL, device_iids, device_destroy);
        /* the process keeps one reference: the device lives as long as the process */
        d->luid.LowPart = (DWORD)ue5m_gpu.registry_id;
        d->luid.HighPart = (LONG)(ue5m_gpu.registry_id >> 32);
        if (InterlockedCompareExchangePointer((void **)&the_device, d, NULL)) free(d);
    }
    HRESULT hr = object_QueryInterface(the_device, riid, out);
    return hr;
}
