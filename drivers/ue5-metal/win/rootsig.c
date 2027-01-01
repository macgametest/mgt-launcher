/* Root signatures: D3D12SerializeRootSignature and D3D12SerializeVersionedRootSignature write Microsoft's format (a
   DXBC container with one RTS0 part, as Microsoft documents it in the DirectX-Specs root signature chapter); the
   device's CreateRootSignature (resource.c) hands the RTS0 part to the Mac half, which reads it (../shared/rts0.h). */
#include "ue5m.h"

/* ---- ID3DBlob ---- */

struct blob { ID3D10Blob iface; LONG refs; SIZE_T size; BYTE data[]; };
static ID3D10BlobVtbl blob_vtbl;

static HRESULT STDMETHODCALLTYPE blob_QueryInterface(ID3D10Blob *self, REFIID riid, void **out) {
    if (IsEqualGUID(riid, &IID_IUnknown) || IsEqualGUID(riid, &IID_ID3D10Blob)) {
        InterlockedIncrement(&((struct blob *)self)->refs); *out = self; return S_OK;
    }
    *out = NULL; return E_NOINTERFACE;
}
static ULONG STDMETHODCALLTYPE blob_AddRef(ID3D10Blob *self) { return InterlockedIncrement(&((struct blob *)self)->refs); }
static ULONG STDMETHODCALLTYPE blob_Release(ID3D10Blob *self) {
    ULONG n = InterlockedDecrement(&((struct blob *)self)->refs);
    if (!n) free(self);
    return n;
}
static void *STDMETHODCALLTYPE blob_GetBufferPointer(ID3D10Blob *self) { return ((struct blob *)self)->data; }
static SIZE_T STDMETHODCALLTYPE blob_GetBufferSize(ID3D10Blob *self) { return ((struct blob *)self)->size; }

ID3D10Blob *blob_create(const void *data, SIZE_T size) {
    blob_vtbl.QueryInterface = blob_QueryInterface; blob_vtbl.AddRef = blob_AddRef; blob_vtbl.Release = blob_Release;
    blob_vtbl.GetBufferPointer = blob_GetBufferPointer; blob_vtbl.GetBufferSize = blob_GetBufferSize;
    struct blob *b = malloc(sizeof *b + size);
    b->iface.lpVtbl = &blob_vtbl; b->refs = 1; b->size = size;
    if (data) memcpy(b->data, data, size);
    return &b->iface;
}

/* ---- writing RTS0 ---- */

struct out { BYTE *p; size_t used, cap; };
static size_t put(struct out *o, const void *data, size_t n) {
    if (o->used + n > o->cap) { o->cap = (o->used + n) * 2 + 256; o->p = realloc(o->p, o->cap); }
    size_t at = o->used;
    if (data) memcpy(o->p + at, data, n); else memset(o->p + at, 0, n);
    o->used += n;
    return at;
}
#define PUT32(o, v) do { UINT32 _v = (UINT32)(v); put(o, &_v, 4); } while (0)
static void set32(struct out *o, size_t at, UINT32 v) { memcpy(o->p + at, &v, 4); }

/* version: 1 (1.0) or 2 (1.1); a 1.0 description is written from its 1.1 form with 1.0's layout */
static void write_rts0(struct out *o, const D3D12_ROOT_SIGNATURE_DESC1 *d, UINT version) {
    size_t base = o->used;
    PUT32(o, version); PUT32(o, d->NumParameters);
    size_t params_at = put(o, NULL, 4);
    PUT32(o, d->NumStaticSamplers);
    size_t samplers_at = put(o, NULL, 4);
    PUT32(o, d->Flags);
    set32(o, params_at, (UINT32)(o->used - base));
    size_t headers = put(o, NULL, 12 * d->NumParameters);
    for (UINT i = 0; i < d->NumParameters; i++) {
        const D3D12_ROOT_PARAMETER1 *p = &d->pParameters[i];
        set32(o, headers + 12 * i, p->ParameterType);
        set32(o, headers + 12 * i + 4, p->ShaderVisibility);
        set32(o, headers + 12 * i + 8, (UINT32)(o->used - base));
        switch (p->ParameterType) {
        case D3D12_ROOT_PARAMETER_TYPE_DESCRIPTOR_TABLE: {
            PUT32(o, p->DescriptorTable.NumDescriptorRanges);
            PUT32(o, o->used - base + 4);
            for (UINT r = 0; r < p->DescriptorTable.NumDescriptorRanges; r++) {
                const D3D12_DESCRIPTOR_RANGE1 *x = &p->DescriptorTable.pDescriptorRanges[r];
                PUT32(o, x->RangeType); PUT32(o, x->NumDescriptors); PUT32(o, x->BaseShaderRegister);
                PUT32(o, x->RegisterSpace);
                if (version >= 2) PUT32(o, x->Flags);
                PUT32(o, x->OffsetInDescriptorsFromTableStart);
            }
            break;
        }
        case D3D12_ROOT_PARAMETER_TYPE_32BIT_CONSTANTS:
            PUT32(o, p->Constants.ShaderRegister); PUT32(o, p->Constants.RegisterSpace); PUT32(o, p->Constants.Num32BitValues);
            break;
        default:
            PUT32(o, p->Descriptor.ShaderRegister); PUT32(o, p->Descriptor.RegisterSpace);
            if (version >= 2) PUT32(o, p->Descriptor.Flags);
        }
    }
    set32(o, samplers_at, (UINT32)(o->used - base));
    for (UINT i = 0; i < d->NumStaticSamplers; i++) {
        const D3D12_STATIC_SAMPLER_DESC *s = &d->pStaticSamplers[i];
        PUT32(o, s->Filter); PUT32(o, s->AddressU); PUT32(o, s->AddressV); PUT32(o, s->AddressW);
        put(o, &s->MipLODBias, 4); PUT32(o, s->MaxAnisotropy); PUT32(o, s->ComparisonFunc); PUT32(o, s->BorderColor);
        put(o, &s->MinLOD, 4); put(o, &s->MaxLOD, 4); PUT32(o, s->ShaderRegister); PUT32(o, s->RegisterSpace);
        PUT32(o, s->ShaderVisibility);
    }
}

/* the DXBC container around it (its checksum is left zero: only ue5-metal reads these) */
static HRESULT container(const D3D12_ROOT_SIGNATURE_DESC1 *d, UINT version, ID3DBlob **out) {
    struct out o = {0};
    put(&o, "DXBC", 4); put(&o, NULL, 16);
    PUT32(&o, 1);                 /* version 1.0 */
    size_t total = put(&o, NULL, 4);
    PUT32(&o, 1);                 /* one part */
    PUT32(&o, 32 + 4);            /* its offset */
    put(&o, "RTS0", 4);
    size_t size = put(&o, NULL, 4);
    size_t start = o.used;
    write_rts0(&o, d, version);
    set32(&o, size, (UINT32)(o.used - start));
    set32(&o, total, (UINT32)o.used);
    *out = (ID3DBlob *)blob_create(o.p, o.used);
    free(o.p);
    return S_OK;
}

static HRESULT serialize_10(const D3D12_ROOT_SIGNATURE_DESC *d, ID3DBlob **out) {
    /* 1.0 → 1.1's structures, flags left out (1.0 has none) */
    D3D12_ROOT_PARAMETER1 *p = calloc(d->NumParameters + 1, sizeof *p);
    D3D12_DESCRIPTOR_RANGE1 **ranges = calloc(d->NumParameters + 1, sizeof *ranges);
    for (UINT i = 0; i < d->NumParameters; i++) {
        const D3D12_ROOT_PARAMETER *s = &d->pParameters[i];
        p[i].ParameterType = s->ParameterType; p[i].ShaderVisibility = s->ShaderVisibility;
        if (s->ParameterType == D3D12_ROOT_PARAMETER_TYPE_DESCRIPTOR_TABLE) {
            UINT n = s->DescriptorTable.NumDescriptorRanges;
            ranges[i] = calloc(n + 1, sizeof **ranges);
            for (UINT r = 0; r < n; r++) {
                const D3D12_DESCRIPTOR_RANGE *x = &s->DescriptorTable.pDescriptorRanges[r];
                ranges[i][r] = (D3D12_DESCRIPTOR_RANGE1){x->RangeType, x->NumDescriptors, x->BaseShaderRegister,
                                                         x->RegisterSpace, 0, x->OffsetInDescriptorsFromTableStart};
            }
            p[i].DescriptorTable.NumDescriptorRanges = n; p[i].DescriptorTable.pDescriptorRanges = ranges[i];
        } else if (s->ParameterType == D3D12_ROOT_PARAMETER_TYPE_32BIT_CONSTANTS) {
            p[i].Constants = s->Constants;
        } else {
            p[i].Descriptor.ShaderRegister = s->Descriptor.ShaderRegister;
            p[i].Descriptor.RegisterSpace = s->Descriptor.RegisterSpace;
        }
    }
    D3D12_ROOT_SIGNATURE_DESC1 d1 = {d->NumParameters, p, d->NumStaticSamplers, d->pStaticSamplers, d->Flags};
    HRESULT hr = container(&d1, 1, out);
    for (UINT i = 0; i < d->NumParameters; i++) free(ranges[i]);
    free(ranges); free(p);
    return hr;
}

UE5M_EXPORT HRESULT WINAPI D3D12SerializeRootSignature(const D3D12_ROOT_SIGNATURE_DESC *d, D3D_ROOT_SIGNATURE_VERSION v,
                                                       ID3DBlob **out, ID3DBlob **error) {
    if (error) *error = NULL;
    if (!d || !out) return E_INVALIDARG;
    if (v != D3D_ROOT_SIGNATURE_VERSION_1_0) return E_INVALIDARG;
    return serialize_10(d, out);
}

UE5M_EXPORT HRESULT WINAPI D3D12SerializeVersionedRootSignature(const D3D12_VERSIONED_ROOT_SIGNATURE_DESC *d,
                                                                ID3DBlob **out, ID3DBlob **error) {
    if (error) *error = NULL;
    if (!d || !out) return E_INVALIDARG;
    if (d->Version == D3D_ROOT_SIGNATURE_VERSION_1_0) return serialize_10(&d->Desc_1_0, out);
    if (d->Version == D3D_ROOT_SIGNATURE_VERSION_1_1) return container(&d->Desc_1_1, 2, out);
    ue5m_log("root signature version %x not supported", d->Version);
    return E_INVALIDARG;
}

UE5M_EXPORT HRESULT WINAPI D3D12CreateRootSignatureDeserializer(const void *data, SIZE_T size, REFIID riid, void **out) {
    ue5m_unimplemented("D3D12CreateRootSignatureDeserializer");
    if (out) *out = NULL;
    return E_NOTIMPL;
}

UE5M_EXPORT HRESULT WINAPI D3D12CreateVersionedRootSignatureDeserializer(const void *data, SIZE_T size, REFIID riid, void **out) {
    ue5m_unimplemented("D3D12CreateVersionedRootSignatureDeserializer");
    if (out) *out = NULL;
    return E_NOTIMPL;
}

/* the RTS0 part of a container (a serialized root signature, or a shader with one inside), or NULL */
const void *rts0_find(const void *data, SIZE_T size, SIZE_T *part_size) {
    const BYTE *b = data;
    if (size < 32 || memcmp(b, "DXBC", 4)) return NULL;
    UINT32 count; memcpy(&count, b + 28, 4);
    for (UINT32 i = 0; i < count && 32 + 4 * (i + 1) <= size; i++) {
        UINT32 at; memcpy(&at, b + 32 + 4 * i, 4);
        if (at + 8 > size) return NULL;
        if (!memcmp(b + at, "RTS0", 4)) {
            UINT32 n; memcpy(&n, b + at + 4, 4);
            if (at + 8 + n > size) return NULL;
            *part_size = n;
            return b + at + 8;
        }
    }
    return NULL;
}
