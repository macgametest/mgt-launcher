/* d3d12.dll of ours, in front of Apple's D3DMetal, for one game (launch.py, MGT_DLL_LAYERS=d3d12.dll=blocks): a compressed (BC)
 * texture that shaders write.
 *
 * Flight Simulator 2024 compresses ground textures on the graphics chip: it makes a BC1 texture, and a shader writes its
 * blocks through an R16G16B16A16_UINT view. Metal has no such view and D3DMetal stops the program there ("source texture
 * pixelFormat (BC1_RGBA) not compatible with texture view pixelFormat (RGBA16Uint)").
 * With this DLL such a view is made of an uncompressed texture of our own (the "side"; a pixel of it is a block), kept with
 * the game's texture as its private data, so both end together. The blocks are copied to the game's texture where the
 * game takes it out of the writing state, and back where it puts it in again. Only calls of Direct3D 12 are used.
 *
 * Loaded through Wine's DLL layers (MGT_DLL_LAYERS=d3d12.dll=<folder>, Wine patch mgt/0117), as ../sizes/sizes.c, of which
 * the loading and the exports are. No file of Apple's is changed: entries of D3DMetal's function tables are replaced in the
 * running game's memory. Behind another driver than D3DMetal it does nothing. */
#define WIN32_LEAN_AND_MEAN
#define COBJMACROS
#define WIDL_EXPLICIT_AGGREGATE_RETURNS
#include <windows.h>
#include <initguid.h>
#include <d3d12.h>
#include <stddef.h>

typedef HRESULT (WINAPI *create_func)( IUnknown *adapter, UINT level, REFIID iid, void **device );
static create_func real_create;
static SRWLOCK lock = SRWLOCK_INIT;
static LONG known[2048];                      /* a bit for each texture that got a side (by its address), so others cost nothing */
static volatile LONG any_known;

DEFINE_GUID( side_tag, 0x6a1c3f52, 0x90b7, 0x4d0e, 0x8a, 0x41, 0x5d, 0x2e, 0x7c, 0x33, 0x19, 0xb8 );

static void get_desc( ID3D12Resource *r, D3D12_RESOURCE_DESC *d ) { r->lpVtbl->GetDesc( r, d ); }

/* ---- formats ---- */
static UINT block_bytes( UINT f )             /* bytes of a block, 0: not compressed */
{
    if ((f >= 70 && f <= 72) || (f >= 79 && f <= 81)) return 8;
    if ((f >= 73 && f <= 78) || (f >= 82 && f <= 84) || (f >= 94 && f <= 99)) return 16;
    return 0;
}
static UINT family( UINT f )                  /* the typeless format of an uncompressed one with pixels of 8 or 16 bytes, else 0 */
{
    if (f >= 1 && f <= 4) return DXGI_FORMAT_R32G32B32A32_TYPELESS;
    if (f >= 9 && f <= 14) return DXGI_FORMAT_R16G16B16A16_TYPELESS;
    if (f >= 15 && f <= 18) return DXGI_FORMAT_R32G32_TYPELESS;
    return 0;
}
static UINT family_bytes( UINT f ) { return f == DXGI_FORMAT_R32G32B32A32_TYPELESS ? 16 : f ? 8 : 0; }

/* ---- the side of a texture ---- */
static UINT place( const void *p ) { UINT64 v = (UINT64)p >> 4; return (UINT)((v ^ (v >> 16) ^ (v >> 32)) & 0xffff); }
static BOOL maybe_known( const void *p ) { UINT i = place( p ); return any_known && (known[i >> 5] & (1u << (i & 31))); }

static ID3D12Resource *find_side( ID3D12Resource *texture )      /* with a reference */
{
    ID3D12Resource *side = NULL;
    UINT size = sizeof(side);
    if (!texture || !maybe_known( texture )) return NULL;
    if (FAILED(ID3D12Resource_GetPrivateData( texture, &side_tag, &size, &side )) || size != sizeof(side)) return NULL;
    return side;
}

static ID3D12Resource *make_side( ID3D12Device *device, ID3D12Resource *texture, const D3D12_RESOURCE_DESC *desc, UINT format )
{
    D3D12_HEAP_PROPERTIES heap = { D3D12_HEAP_TYPE_DEFAULT };
    D3D12_RESOURCE_DESC d = *desc;
    ID3D12Resource *side;
    HRESULT hr;
    UINT m, i;

    AcquireSRWLockExclusive( &lock );
    if (!(side = find_side( texture )))
    {
        d.Alignment = 0;
        d.Width = (desc->Width + 3) / 4;
        d.Height = (desc->Height + 3) / 4;
        d.Format = family( format );
        d.Layout = D3D12_TEXTURE_LAYOUT_UNKNOWN;
        d.Flags = D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS;
        /* the smallest sizes of a full set have a block each, but no pixel here: they stay without */
        for (m = 0; m < desc->MipLevels; m++)
        {
            UINT64 w = max( desc->Width >> m, 1 ), h = max( desc->Height >> m, 1 );
            if (!(d.Width >> m) || !(d.Height >> m) || (d.Width >> m) != (w + 3) / 4 || (d.Height >> m) != (h + 3) / 4) break;
        }
        d.MipLevels = m;
        hr = m ? ID3D12Device_CreateCommittedResource( device, &heap, D3D12_HEAP_FLAG_NONE, &d,
                     D3D12_RESOURCE_STATE_UNORDERED_ACCESS, NULL, &IID_ID3D12Resource, (void **)&side ) : E_INVALIDARG;
        if (SUCCEEDED(hr) && FAILED(hr = ID3D12Resource_SetPrivateDataInterface( texture, &side_tag, (IUnknown *)side )))
            ID3D12Resource_Release( side );
        if (FAILED(hr)) side = NULL;
        else
        {
            i = place( texture );
            InterlockedOr( &known[i >> 5], 1u << (i & 31) );
            InterlockedExchange( &any_known, 1 );
        }
    }
    ReleaseSRWLockExclusive( &lock );
    return side;
}

/* The resource a view of this format is to be made of: the texture itself, or its side (with a reference; *ours is set then). */
static ID3D12Resource *resource_for_view( ID3D12Device *device, ID3D12Resource *texture, UINT format, UINT mip, BOOL *ours )
{
    D3D12_RESOURCE_DESC desc, own;
    ID3D12Resource *side;

    *ours = FALSE;
    if (!texture || !family( format )) return texture;
    get_desc( texture, &desc );
    if (!block_bytes( desc.Format )) return texture;
    *ours = TRUE;                                                 /* D3DMetal would stop the program: from here never the texture itself */
    if (desc.Dimension != D3D12_RESOURCE_DIMENSION_TEXTURE2D || block_bytes( desc.Format ) != family_bytes( family( format ) ))
        return NULL;                                              /* an empty view */
    if (!(side = make_side( device, texture, &desc, format ))) return NULL;
    get_desc( side, &own );
    if (mip >= own.MipLevels)
    {
        ID3D12Resource_Release( side );
        return NULL;
    }
    return side;
}

/* ---- Direct3D's functions we stand in for ---- */
typedef ID3D12DeviceVtbl dev_t;
typedef ID3D12GraphicsCommandListVtbl list_t;
static void *real_uav, *real_srv, *real_list, *real_list1, *real_barrier, *real_barrier7;

static void WINAPI my_uav( ID3D12Device *device, ID3D12Resource *texture, ID3D12Resource *counter,
                           const D3D12_UNORDERED_ACCESS_VIEW_DESC *desc, D3D12_CPU_DESCRIPTOR_HANDLE to )
{
    typeof( ((dev_t *)0)->CreateUnorderedAccessView ) call = real_uav;
    BOOL ours = FALSE;
    UINT mip = 0;

    if (desc && texture && family( desc->Format ))
    {
        if (desc->ViewDimension == D3D12_UAV_DIMENSION_TEXTURE2D) mip = desc->Texture2D.MipSlice;
        else if (desc->ViewDimension == D3D12_UAV_DIMENSION_TEXTURE2DARRAY) mip = desc->Texture2DArray.MipSlice;
        if (desc->ViewDimension != D3D12_UAV_DIMENSION_BUFFER) texture = resource_for_view( device, texture, desc->Format, mip, &ours );
    }
    call( device, texture, counter, desc, to );
    if (ours && texture) ID3D12Resource_Release( texture );
}

static void WINAPI my_srv( ID3D12Device *device, ID3D12Resource *texture, const D3D12_SHADER_RESOURCE_VIEW_DESC *desc,
                           D3D12_CPU_DESCRIPTOR_HANDLE to )
{
    typeof( ((dev_t *)0)->CreateShaderResourceView ) call = real_srv;
    BOOL ours = FALSE;

    if (desc && texture && family( desc->Format ) && (desc->ViewDimension == D3D12_SRV_DIMENSION_TEXTURE2D
        || desc->ViewDimension == D3D12_SRV_DIMENSION_TEXTURE2DARRAY))
    {
        texture = resource_for_view( device, texture, desc->Format, desc->ViewDimension == D3D12_SRV_DIMENSION_TEXTURE2D ?
                                     desc->Texture2D.MostDetailedMip : desc->Texture2DArray.MostDetailedMip, &ours );
        /* right for blocks a shader wrote; not for blocks the game copied in and never wrote after */
    }
    call( device, texture, desc, to );
    if (ours && texture) ID3D12Resource_Release( texture );
}

/* ---- copies between a texture and its side ---- */
typedef struct { UINT mip, mips, slice, slices; } part_t;

static void move_state( ID3D12GraphicsCommandList *list, BOOL newer, ID3D12Resource *r, UINT from, UINT to )
{
    if (from == to) return;
    if (newer)                                                    /* layouts */
    {
        typeof( ((ID3D12GraphicsCommandList7Vtbl *)0)->Barrier ) call = real_barrier7;
        D3D12_TEXTURE_BARRIER t = { D3D12_BARRIER_SYNC_ALL, D3D12_BARRIER_SYNC_ALL, D3D12_BARRIER_ACCESS_COMMON, D3D12_BARRIER_ACCESS_COMMON,
                                    from, to, r, { 0xffffffff }, D3D12_TEXTURE_BARRIER_FLAG_NONE };
        D3D12_BARRIER_GROUP g = { D3D12_BARRIER_TYPE_TEXTURE, 1 };
        g.pTextureBarriers = &t;
        call( (ID3D12GraphicsCommandList7 *)list, 1, &g );
    }
    else                                                          /* states */
    {
        typeof( ((list_t *)0)->ResourceBarrier ) call = real_barrier;
        D3D12_RESOURCE_BARRIER b = { D3D12_RESOURCE_BARRIER_TYPE_TRANSITION };
        b.Transition.pResource = r;
        b.Transition.Subresource = D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES;
        b.Transition.StateBefore = from;
        b.Transition.StateAfter = to;
        call( list, 1, &b );
    }
}

static void move_part( ID3D12GraphicsCommandList *list, BOOL newer, ID3D12Resource *r, const D3D12_RESOURCE_DESC *d, const part_t *p, UINT from, UINT to )
{
    typeof( ((list_t *)0)->ResourceBarrier ) call = real_barrier;
    UINT m, z;

    if (from == to) return;
    if (p->mips == d->MipLevels && p->slices == d->DepthOrArraySize) { move_state( list, newer, r, from, to ); return; }
    for (z = p->slice; z < p->slice + p->slices; z++)
        for (m = p->mip; m < p->mip + p->mips; m++)
        {
            if (newer)
            {
                typeof( ((ID3D12GraphicsCommandList7Vtbl *)0)->Barrier ) call7 = real_barrier7;
                D3D12_TEXTURE_BARRIER t = { D3D12_BARRIER_SYNC_ALL, D3D12_BARRIER_SYNC_ALL, D3D12_BARRIER_ACCESS_COMMON, D3D12_BARRIER_ACCESS_COMMON,
                                            from, to, r, { z * d->MipLevels + m }, D3D12_TEXTURE_BARRIER_FLAG_NONE };
                D3D12_BARRIER_GROUP g = { D3D12_BARRIER_TYPE_TEXTURE, 1 };
                g.pTextureBarriers = &t;
                call7( (ID3D12GraphicsCommandList7 *)list, 1, &g );
            }
            else
            {
                D3D12_RESOURCE_BARRIER b = { D3D12_RESOURCE_BARRIER_TYPE_TRANSITION };
                b.Transition.pResource = r;
                b.Transition.Subresource = z * d->MipLevels + m;
                b.Transition.StateBefore = from;
                b.Transition.StateAfter = to;
                call( list, 1, &b );
            }
        }
}

/* The texture is in state (or layout) `state` here, its side always in the writing one. */
static void copy_blocks( ID3D12GraphicsCommandList *list, BOOL newer, ID3D12Resource *texture, ID3D12Resource *side, part_t p, UINT state, BOOL out )
{
    const UINT src = newer ? D3D12_BARRIER_LAYOUT_COPY_SOURCE : D3D12_RESOURCE_STATE_COPY_SOURCE;
    const UINT dst = newer ? D3D12_BARRIER_LAYOUT_COPY_DEST : D3D12_RESOURCE_STATE_COPY_DEST;
    const UINT writing = newer ? D3D12_BARRIER_LAYOUT_UNORDERED_ACCESS : D3D12_RESOURCE_STATE_UNORDERED_ACCESS;
    D3D12_TEXTURE_COPY_LOCATION a = { texture, D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX }, b = { side, D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX };
    D3D12_RESOURCE_DESC dt, ds;
    UINT m, z;

    get_desc( texture, &dt );
    get_desc( side, &ds );
    if (p.slice >= dt.DepthOrArraySize || p.mip >= ds.MipLevels) return;
    p.mips = min( p.mips, ds.MipLevels - p.mip );
    p.slices = min( p.slices, dt.DepthOrArraySize - p.slice );
    move_part( list, newer, texture, &dt, &p, state, out ? dst : src );
    move_state( list, newer, side, writing, out ? src : dst );
    for (z = p.slice; z < p.slice + p.slices; z++)
        for (m = p.mip; m < p.mip + p.mips; m++)
        {
            a.SubresourceIndex = z * dt.MipLevels + m;
            b.SubresourceIndex = z * ds.MipLevels + m;
            ID3D12GraphicsCommandList_CopyTextureRegion( list, out ? &a : &b, 0, 0, 0, out ? &b : &a, NULL );
        }
    move_state( list, newer, side, out ? src : dst, writing );
    move_part( list, newer, texture, &dt, &p, out ? dst : src, state );
}

static part_t part_of( ID3D12Resource *texture, UINT subresource )
{
    part_t all = { 0, 0xffff, 0, 0xffff }, one = { 0, 1, 0, 1 };
    D3D12_RESOURCE_DESC d;
    if (subresource == 0xffffffff) return all;
    get_desc( texture, &d );
    one.mip = subresource % d.MipLevels;
    one.slice = subresource / d.MipLevels;
    return one;
}

static void WINAPI my_barrier( ID3D12GraphicsCommandList *list, UINT count, const D3D12_RESOURCE_BARRIER *b )
{
    typeof( ((list_t *)0)->ResourceBarrier ) call = real_barrier;
    const UINT W = D3D12_RESOURCE_STATE_UNORDERED_ACCESS;
    ID3D12Resource *side;
    UINT i;

    if (!any_known) { call( list, count, b ); return; }
    for (i = 0; i < count; i++)
        if (b[i].Type == D3D12_RESOURCE_BARRIER_TYPE_TRANSITION && (b[i].Transition.StateAfter & W) && !(b[i].Transition.StateBefore & W)
            && !(b[i].Flags & D3D12_RESOURCE_BARRIER_FLAG_END_ONLY) && (side = find_side( b[i].Transition.pResource )))
        {
            copy_blocks( list, FALSE, b[i].Transition.pResource, side, part_of( b[i].Transition.pResource, b[i].Transition.Subresource ),
                         b[i].Transition.StateBefore, FALSE );
            ID3D12Resource_Release( side );
        }
    call( list, count, b );
    for (i = 0; i < count; i++)
    {
        if (b[i].Type == D3D12_RESOURCE_BARRIER_TYPE_TRANSITION && (b[i].Transition.StateBefore & W) && !(b[i].Transition.StateAfter & W)
            && !(b[i].Flags & D3D12_RESOURCE_BARRIER_FLAG_BEGIN_ONLY) && (side = find_side( b[i].Transition.pResource )))
        {
            copy_blocks( list, FALSE, b[i].Transition.pResource, side, part_of( b[i].Transition.pResource, b[i].Transition.Subresource ),
                         b[i].Transition.StateAfter, TRUE );
            ID3D12Resource_Release( side );
        }
        else if (b[i].Type == D3D12_RESOURCE_BARRIER_TYPE_UAV && (side = find_side( b[i].UAV.pResource )))
        {
            D3D12_RESOURCE_BARRIER own = { D3D12_RESOURCE_BARRIER_TYPE_UAV };
            own.UAV.pResource = side;
            call( list, 1, &own );
            ID3D12Resource_Release( side );
        }
    }
}

static BOOL writing_layout( UINT l )
{
    return l == D3D12_BARRIER_LAYOUT_UNORDERED_ACCESS || l == D3D12_BARRIER_LAYOUT_DIRECT_QUEUE_UNORDERED_ACCESS
        || l == D3D12_BARRIER_LAYOUT_COMPUTE_QUEUE_UNORDERED_ACCESS;
}
static BOOL writes( UINT access, UINT layout ) { return (access & D3D12_BARRIER_ACCESS_UNORDERED_ACCESS) || (!access && writing_layout( layout )); }
static BOOL only_writes( UINT access, UINT layout ) { return writes( access, layout ) && !(access & ~D3D12_BARRIER_ACCESS_UNORDERED_ACCESS); }

static part_t part_of_range( ID3D12Resource *texture, const D3D12_BARRIER_SUBRESOURCE_RANGE *r )
{
    part_t p = { r->IndexOrFirstMipLevel, r->NumMipLevels, r->FirstArraySlice, r->NumArraySlices };
    return r->NumMipLevels ? p : part_of( texture, r->IndexOrFirstMipLevel );
}

static void WINAPI my_barrier7( ID3D12GraphicsCommandList7 *list, UINT32 count, const D3D12_BARRIER_GROUP *g )
{
    typeof( ((ID3D12GraphicsCommandList7Vtbl *)0)->Barrier ) call = real_barrier7;
    const UINT split = 0x80000000, none = D3D12_BARRIER_LAYOUT_UNDEFINED;
    ID3D12Resource *side;
    UINT i, k, pass;

    if (!any_known) { call( list, count, g ); return; }
    for (pass = 0; pass < 2; pass++)
    {
        if (pass) call( list, count, g );
        for (i = 0; i < count; i++)
        {
            if (g[i].Type != D3D12_BARRIER_TYPE_TEXTURE) continue;
            for (k = 0; k < g[i].NumBarriers; k++)
            {
                const D3D12_TEXTURE_BARRIER *t = &g[i].pTextureBarriers[k];
                BOOL before = writes( t->AccessBefore, t->LayoutBefore ), after = writes( t->AccessAfter, t->LayoutAfter );
                if (!pass && !(after && !before && t->LayoutBefore != none && !(t->Flags & D3D12_TEXTURE_BARRIER_FLAG_DISCARD)
                               && (UINT)t->SyncBefore != split)) continue;
                if (pass && !(before && !only_writes( t->AccessAfter, t->LayoutAfter ) && t->LayoutAfter != none
                              && (UINT)t->SyncAfter != split)) continue;
                if (!(side = find_side( t->pResource ))) continue;
                copy_blocks( (ID3D12GraphicsCommandList *)list, TRUE, t->pResource, side, part_of_range( t->pResource, &t->Subresources ),
                             pass ? t->LayoutAfter : t->LayoutBefore, pass );
                ID3D12Resource_Release( side );
            }
        }
    }
}

#define CLEAR( name, type, member ) \
static void WINAPI name( ID3D12GraphicsCommandList *list, D3D12_GPU_DESCRIPTOR_HANDLE gpu, D3D12_CPU_DESCRIPTOR_HANDLE cpu, \
                         ID3D12Resource *texture, const type values[4], UINT count, const D3D12_RECT *rects ) \
{ \
    typeof( ((list_t *)0)->member ) call = real_##name; \
    ID3D12Resource *side = find_side( texture ); \
    call( list, gpu, cpu, side ? side : texture, values, count, rects ); \
    if (side) ID3D12Resource_Release( side ); \
}
static void *real_my_clear_uint, *real_my_clear_float;
CLEAR( my_clear_uint, UINT, ClearUnorderedAccessViewUint )
CLEAR( my_clear_float, FLOAT, ClearUnorderedAccessViewFloat )

/* ---- putting ours in ---- */
static BOOL replace( void **table, SIZE_T offset, void *ours, void **real )
{
    void **slot = (void **)((BYTE *)table + offset), *old = *slot;
    DWORD protect;

    if (old == ours) return TRUE;
    if (*real && *real != old) return FALSE;                      /* another function than in the other tables: left alone */
    if (!VirtualProtect( slot, sizeof(void *), PAGE_READWRITE, &protect )) return FALSE;
    InterlockedExchangePointer( real, old );
    InterlockedCompareExchangePointer( slot, ours, old );
    VirtualProtect( slot, sizeof(void *), protect, &protect );
    return TRUE;
}

static void prepare_list( IUnknown *list )
{
    static const GUID later[] = { {0xee936ef9,0x599d,0x4d28,{0x93,0x8e,0x23,0xc4,0xad,0x05,0xce,0x51}},
        {0x34ed2808,0xffe6,0x4c2b,{0xb1,0x1a,0xca,0xbd,0x2b,0x0c,0x59,0xe1}}, {0x7013c015,0xd161,0x4b63,{0xa0,0x8c,0x23,0x85,0x52,0xdd,0x8a,0xcc}} };
    const GUID *all[] = { &IID_ID3D12GraphicsCommandList, &IID_ID3D12GraphicsCommandList1, &IID_ID3D12GraphicsCommandList2,
        &IID_ID3D12GraphicsCommandList3, &IID_ID3D12GraphicsCommandList4, &IID_ID3D12GraphicsCommandList5, &IID_ID3D12GraphicsCommandList6,
        &IID_ID3D12GraphicsCommandList7, &later[0], &later[1], &later[2] };
    IUnknown *one;
    void **table;
    UINT i;

    if (!list || *(void **)(*(BYTE **)list + offsetof( list_t, ResourceBarrier )) == (void *)my_barrier) return;
    AcquireSRWLockExclusive( &lock );
    for (i = 0; i < ARRAYSIZE(all); i++)
    {
        if (FAILED(IUnknown_QueryInterface( list, all[i], (void **)&one ))) continue;
        table = *(void ***)one;
        replace( table, offsetof( list_t, ResourceBarrier ), my_barrier, &real_barrier );
        replace( table, offsetof( list_t, ClearUnorderedAccessViewUint ), my_clear_uint, &real_my_clear_uint );
        replace( table, offsetof( list_t, ClearUnorderedAccessViewFloat ), my_clear_float, &real_my_clear_float );
        if (i >= 7) replace( table, offsetof( ID3D12GraphicsCommandList7Vtbl, Barrier ), my_barrier7, &real_barrier7 );
        IUnknown_Release( one );
    }
    ReleaseSRWLockExclusive( &lock );
}

static HRESULT WINAPI my_list( ID3D12Device *device, UINT node, D3D12_COMMAND_LIST_TYPE type, ID3D12CommandAllocator *memory,
                               ID3D12PipelineState *state, REFIID iid, void **out )
{
    typeof( ((dev_t *)0)->CreateCommandList ) call = real_list;
    HRESULT hr = call( device, node, type, memory, state, iid, out );
    if (SUCCEEDED(hr) && out && type != D3D12_COMMAND_LIST_TYPE_BUNDLE && type <= D3D12_COMMAND_LIST_TYPE_COPY) prepare_list( *out );
    return hr;
}
static HRESULT WINAPI my_list1( ID3D12Device4 *device, UINT node, D3D12_COMMAND_LIST_TYPE type, D3D12_COMMAND_LIST_FLAGS flags, REFIID iid, void **out )
{
    typeof( ((ID3D12Device4Vtbl *)0)->CreateCommandList1 ) call = real_list1;
    HRESULT hr = call( device, node, type, flags, iid, out );
    if (SUCCEEDED(hr) && out && type != D3D12_COMMAND_LIST_TYPE_BUNDLE && type <= D3D12_COMMAND_LIST_TYPE_COPY) prepare_list( *out );
    return hr;
}

static void prepare_device( IUnknown *device )
{
    static const GUID later[] = { {0x5405c344,0xd457,0x444e,{0xb4,0xdd,0x23,0x66,0xe4,0x5a,0xee,0x39}}, {0x5af5c532,0x4c91,0x4cd0,{0xb5,0x41,0x15,0xa4,0x05,0x39,0x5f,0xc5}},
        {0x14eecffc,0x4df8,0x40f7,{0xa1,0x18,0x5c,0x81,0x6f,0x45,0x69,0x5e}}, {0x5f6e592d,0xd895,0x44c2,{0x8e,0x4a,0x88,0xad,0x49,0x26,0xd3,0x23}} };
    const GUID *all[] = { &IID_ID3D12Device, &IID_ID3D12Device1, &IID_ID3D12Device2, &IID_ID3D12Device3, &IID_ID3D12Device4, &IID_ID3D12Device5,
        &IID_ID3D12Device6, &IID_ID3D12Device7, &IID_ID3D12Device8, &IID_ID3D12Device9, &IID_ID3D12Device10, &later[0], &later[1], &later[2], &later[3] };
    IUnknown *one;
    void **table;
    UINT i;

    AcquireSRWLockExclusive( &lock );
    for (i = 0; i < ARRAYSIZE(all); i++)
    {
        if (FAILED(IUnknown_QueryInterface( device, all[i], (void **)&one ))) continue;
        table = *(void ***)one;
        replace( table, offsetof( dev_t, CreateUnorderedAccessView ), my_uav, &real_uav );
        replace( table, offsetof( dev_t, CreateShaderResourceView ), my_srv, &real_srv );
        replace( table, offsetof( dev_t, CreateCommandList ), my_list, &real_list );
        if (i >= 4) replace( table, offsetof( ID3D12Device4Vtbl, CreateCommandList1 ), my_list1, &real_list1 );
        IUnknown_Release( one );
    }
    ReleaseSRWLockExclusive( &lock );
}

/* ---- D3DMetal's own d3d12.dll, as in sizes.c: this DLL's own file by its full path is answered with the DLL it stands in front of ---- */
static HMODULE real_module( void )
{
    static const WCHAR prefix[] = L"\\\\?\\unix", tail[] = L"\\aarch64-windows\\d3d12.dll";
    static HMODULE module;
    WCHAR value[2048], path[2048], *entry, *next, *eq, *p;
    DWORD len;
    HMODULE loaded;

    if (module) return module;
    len = GetEnvironmentVariableW( L"MGT_DLL_LAYERS", value, ARRAYSIZE(value) );
    if (!len || len >= ARRAYSIZE(value)) return NULL;
    for (entry = value; entry; entry = next)
    {
        for (next = entry; *next && *next != ';'; next++) ;
        if (*next) *next++ = 0; else next = NULL;
        for (eq = entry; *eq && *eq != '='; eq++) ;
        if (!*eq) continue;
        *eq = 0;
        if (lstrcmpiW( entry, L"d3d12.dll" )) continue;
        if (lstrlenW( eq + 1 ) + ARRAYSIZE(prefix) + 64 > ARRAYSIZE(path)) return NULL;
        lstrcpyW( path, prefix );
        lstrcatW( path, eq + 1 );
        lstrcatW( path, tail );
        for (p = path; *p; p++) if (*p == '/') *p = '\\';
        if (!(loaded = LoadLibraryExW( path, NULL, 0 ))) return NULL;
        if (InterlockedCompareExchangePointer( (void **)&module, loaded, NULL )) FreeLibrary( loaded );
        return module;
    }
    return NULL;
}

static void *real_export( void **cache, const char *name )
{
    HMODULE module;
    void *proc;

    if (*cache) return *cache;
    if (!(module = real_module()) || !(proc = (void *)GetProcAddress( module, name ))) return NULL;
    InterlockedExchangePointer( cache, proc );
    return proc;
}

#define FORWARD( ret, fail, name, params, args ) \
    ret WINAPI name##_ours params \
    { \
        static void *real; \
        ret (WINAPI *call) params = real_export( &real, #name ); \
        return call ? call args : fail; \
    }
#define E_NOTFOUND ((HRESULT)0x80070002)

FORWARD( HRESULT, E_NOTFOUND, D3D12GetDebugInterface, (REFIID iid, void **out), (iid, out) )
FORWARD( HRESULT, E_NOTFOUND, D3D12EnableExperimentalFeatures, (UINT count, const IID *iids, void *data, UINT *sizes), (count, iids, data, sizes) )
FORWARD( HRESULT, E_NOTFOUND, D3D12CreateRootSignatureDeserializer, (const void *data, SIZE_T size, REFIID iid, void **out), (data, size, iid, out) )
FORWARD( HRESULT, E_NOTFOUND, D3D12CreateVersionedRootSignatureDeserializer, (const void *data, SIZE_T size, REFIID iid, void **out), (data, size, iid, out) )
FORWARD( HRESULT, E_NOTFOUND, D3D12SerializeRootSignature, (const void *desc, UINT version, void **blob, void **errors), (desc, version, blob, errors) )
FORWARD( HRESULT, E_NOTFOUND, D3D12SerializeVersionedRootSignature, (const void *desc, void **blob, void **errors), (desc, blob, errors) )
FORWARD( HRESULT, E_NOTFOUND, D3D12CoreCreateLayeredDevice, (const void *base, DWORD version, const void *args, REFIID iid, void **out), (base, version, args, iid, out) )
FORWARD( SIZE_T, 0, D3D12CoreGetLayeredDeviceSize, (const void *base, DWORD version), (base, version) )
FORWARD( HRESULT, E_NOTFOUND, D3D12CoreRegisterLayers, (const void *base, DWORD version), (base, version) )
FORWARD( HRESULT, E_NOTFOUND, D3D12GetInterface, (REFCLSID clsid, REFIID iid, void **out), (clsid, iid, out) )
FORWARD( UINT64, 0, GetBehaviorValue, (UINT64 a, UINT64 b, UINT64 c, UINT64 d), (a, b, c, d) )

HRESULT WINAPI D3D12CreateDevice_ours( IUnknown *adapter, UINT level, REFIID iid, void **device )
{
    static void *real;
    HRESULT hr;

    if (!real_create && !(real_create = real_export( &real, "D3D12CreateDevice" ))) return E_NOTFOUND;
    hr = real_create( adapter, level, iid, device );
    /* D3DMetal alone exports GetBehaviorValue */
    if (hr == S_OK && device && *device && GetProcAddress( real_module(), "GetBehaviorValue" )) prepare_device( *device );
    return hr;
}

BOOL WINAPI DllMainCRTStartup( HINSTANCE module, DWORD reason, void *reserved )
{
    return TRUE;
}
