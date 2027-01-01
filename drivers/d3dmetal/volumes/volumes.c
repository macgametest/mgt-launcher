/* d3d12.dll of ours, in front of Apple's D3DMetal, for one game (launch.py, MGT_DLL_LAYERS=d3d12.dll=volumes): two faults with 3D textures.
 *
 * 1. Pixel shaders of Shader Model 5 that ask for a 3D texture's size and discard pixels end Apple's Metal compiler, and
 *    D3DMetal leaves their draws out (Flight Simulator 2020: 8 of its shaders). Such a shader is handed over with one more
 *    instruction at its start, a memory barrier (sync_uglobal), which changes no value.
 * 2. For D3DMetal a writable view of some of a 3D texture's slices is one of the whole texture: what is meant for the view's
 *    first slice goes to the texture's. Such a view is made of a 3D texture of our own that is just those slices (the
 *    "side"), kept with the game's texture as its private data, so both end together. The bindings of each command list are
 *    followed, so it is known which sides a compute shader writes: they are filled from the game's texture before their
 *    first use in a list, and what was written goes to it where it leaves the writing state, before a shader writes it
 *    through another view, and at the end of the list. Not followed: pixel shaders that write such views, and bundles.
 * MGT_D3DMETAL_VOLUMES=shaders: only 1. Only calls of Direct3D 12 are used.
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
typedef ID3D12DeviceVtbl dev_t;
typedef ID3D12GraphicsCommandListVtbl list_t;
static create_func real_create;
static SRWLOCK lock = SRWLOCK_INIT;
static LONG known[2048];                      /* a bit for each texture that got a side (by its address), so others cost nothing */
static volatile LONG any_known;
static BOOL slices;                           /* both faults, not only the first */

/* the compiler's own calls of these must not bring in a C library */
__attribute__((no_builtin)) void *memcpy( void *to, const void *from, size_t n )
{
    BYTE *a = to;
    const BYTE *b = from;
    while (n--) *a++ = *b++;
    return to;
}
__attribute__((no_builtin)) void *memset( void *to, int value, size_t n )
{
    BYTE *a = to;
    while (n--) *a++ = value;
    return to;
}
__attribute__((no_builtin)) int memcmp( const void *one, const void *two, size_t n )
{
    const BYTE *a = one, *b = two;
    for (; n--; a++, b++) if (*a != *b) return *a < *b ? -1 : 1;
    return 0;
}
static void get_desc( ID3D12Resource *r, D3D12_RESOURCE_DESC *d ) { r->lpVtbl->GetDesc( r, d ); }

/* ==== 1. pixel shaders ==== */
static UINT rol( UINT v, UINT n ) { return v << n | v >> (32 - n); }
static void md5_block( UINT h[4], const UINT m[16] )
{
    static const UINT K[64] = {
        0xd76aa478,0xe8c7b756,0x242070db,0xc1bdceee,0xf57c0faf,0x4787c62a,0xa8304613,0xfd469501,0x698098d8,0x8b44f7af,0xffff5bb1,0x895cd7be,0x6b901122,0xfd987193,0xa679438e,0x49b40821,
        0xf61e2562,0xc040b340,0x265e5a51,0xe9b6c7aa,0xd62f105d,0x02441453,0xd8a1e681,0xe7d3fbc8,0x21e1cde6,0xc33707d6,0xf4d50d87,0x455a14ed,0xa9e3e905,0xfcefa3f8,0x676f02d9,0x8d2a4c8a,
        0xfffa3942,0x8771f681,0x6d9d6122,0xfde5380c,0xa4beea44,0x4bdecfa9,0xf6bb4b60,0xbebfbc70,0x289b7ec6,0xeaa127fa,0xd4ef3085,0x04881d05,0xd9d4d039,0xe6db99e5,0x1fa27cf8,0xc4ac5665,
        0xf4292244,0x432aff97,0xab9423a7,0xfc93a039,0x655b59c3,0x8f0ccc92,0xffeff47d,0x85845dd1,0x6fa87e4f,0xfe2ce6e0,0xa3014314,0x4e0811a1,0xf7537e82,0xbd3af235,0x2ad7d2bb,0xeb86d391 };
    static const BYTE R[4][4] = { {7,12,17,22}, {5,9,14,20}, {4,11,16,23}, {6,10,15,21} };
    UINT a = h[0], b = h[1], c = h[2], d = h[3], f, g, i, t;

    for (i = 0; i < 64; i++)
    {
        if (i < 16) { f = (b & c) | (~b & d); g = i; }
        else if (i < 32) { f = (d & b) | (~d & c); g = (5 * i + 1) & 15; }
        else if (i < 48) { f = b ^ c ^ d; g = (3 * i + 5) & 15; }
        else { f = c ^ (b | ~d); g = (7 * i) & 15; }
        t = d; d = c; c = b;
        b += rol( a + f + K[i] + m[g], R[i / 16][i & 3] );
        a = t;
    }
    h[0] += a; h[1] += b; h[2] += c; h[3] += d;
}
static void container_sum( BYTE *shader, SIZE_T size )            /* MD5 with DXBC's own last block; over all after the sum itself */
{
    const BYTE *p = shader + 20;
    UINT n = size - 20, tail = n % 64, bits = n * 8, h[4] = { 0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476 }, m[16], i;
    BYTE *last = (BYTE *)m;

    for (i = 0; i + 64 <= n; i += 64) { memcpy( m, p + i, 64 ); md5_block( h, m ); }
    memset( m, 0, 64 );
    if (tail >= 56)
    {
        memcpy( last, p + i, tail );
        last[tail] = 0x80;
        md5_block( h, m );
        memset( m, 0, 64 );
        m[0] = bits;
    }
    else
    {
        m[0] = bits;
        memcpy( last + 4, p + i, tail );
        last[4 + tail] = 0x80;
    }
    m[15] = bits >> 2 | 1;
    md5_block( h, m );
    memcpy( shader + 4, h, 16 );
}

static BOOL declares( UINT op ) { return (op >= 88 && op <= 106) || (op >= 143 && op <= 162) || op == 53 || op == 206; }

/* The changed copy of a pixel shader that needs it (HeapFree), else NULL. */
static void *changed_shader( const D3D12_SHADER_BYTECODE *in, SIZE_T *new_size )
{
    const BYTE *b = in->pShaderBytecode;
    const UINT *w;
    UINT total, chunks, i, at = 0, words = 0, p, n, op, first = 0, e;
    BOOL asks = FALSE, discards = FALSE, writes = FALSE;
    BYTE *out;

    if (!b || in->BytecodeLength < 32 || memcmp( b, "DXBC", 4 )) return NULL;
    w = (const UINT *)b;
    total = w[6]; chunks = w[7];
    if (total > in->BytecodeLength || (total & 3) || chunks > 64 || 32 + chunks * 4 > total) return NULL;
    for (i = 0; i < chunks; i++)
    {
        UINT o = w[8 + i];
        if ((o & 3) || o > total - 8 || w[o / 4 + 1] > total - 8 - o) return NULL;
        if (!memcmp( b + o, "DXIL", 4 )) return NULL;
        if (!memcmp( b + o, "SHEX", 4 ) || !memcmp( b + o, "SHDR", 4 )) { at = o; words = w[o / 4 + 1] / 4; }
    }
    if (!at || words < 3) return NULL;
    w = (const UINT *)(b + at + 8);
    if (w[0] >> 16 || (w[0] >> 4 & 15) != 5) return NULL;         /* a pixel shader of Shader Model 5 */
    words = min( words, w[1] );
    for (p = 2; p < words; p += n)
    {
        op = w[p] & 0x7ff;
        n = op == 53 ? (p + 1 < words ? w[p + 1] : 0) : w[p] >> 24 & 127;
        if (!n || n > words - p) return NULL;
        if (op == 13) discards = TRUE;
        if (op >= 156 && op <= 158) writes = TRUE;
        if (op == 61)
            for (e = p; w[e] >> 31 && e + 1 < p + n; )
            {
                e++;
                if ((w[e] & 63) == 2 && (w[e] >> 6 & 31) == 5) asks = TRUE;
            }
        if (!first && !declares( op )) first = p;
    }
    if (!asks || !discards || writes || !first) return NULL;
    if (!(out = HeapAlloc( GetProcessHeap(), 0, total + 4 ))) return NULL;
    e = at + 8 + first * 4;
    memcpy( out, b, e );
    *(UINT *)(out + e) = 190 | 1 << 14 | 1 << 24;                 /* sync_uglobal */
    memcpy( out + e + 4, b + e, total - e );
    ((UINT *)out)[6] = total + 4;
    for (i = 0; i < chunks; i++) if (((UINT *)out)[8 + i] > at) ((UINT *)out)[8 + i] += 4;
    *(UINT *)(out + at + 4) += 4;
    ((UINT *)(out + at + 8))[1]++;
    container_sum( out, total + 4 );
    *new_size = total + 4;
    return out;
}

/* Where a part of a pipeline stream starts, else ~0. */
static SIZE_T stream_part( const D3D12_PIPELINE_STATE_STREAM_DESC *in, UINT wanted )
{
    static const struct { BYTE size, align; } part[] = {
#define PART( type ) { sizeof(type), __alignof__(type) }
        [0] = PART( ID3D12RootSignature * ), [1] = PART( D3D12_SHADER_BYTECODE ), [2] = PART( D3D12_SHADER_BYTECODE ), [3] = PART( D3D12_SHADER_BYTECODE ),
        [4] = PART( D3D12_SHADER_BYTECODE ), [5] = PART( D3D12_SHADER_BYTECODE ), [6] = PART( D3D12_SHADER_BYTECODE ), [7] = PART( D3D12_STREAM_OUTPUT_DESC ),
        [9] = PART( UINT ), [10] = PART( D3D12_RASTERIZER_DESC ), [11] = PART( D3D12_DEPTH_STENCIL_DESC ), [12] = PART( D3D12_INPUT_LAYOUT_DESC ),
        [13] = PART( UINT ), [14] = PART( UINT ), [15] = PART( struct D3D12_RT_FORMAT_ARRAY ), [16] = PART( UINT ), [17] = PART( DXGI_SAMPLE_DESC ), [18] = PART( UINT ),
        [19] = PART( D3D12_CACHED_PIPELINE_STATE ), [20] = PART( UINT ), [21] = PART( D3D12_DEPTH_STENCIL_DESC1 ), [22] = PART( D3D12_VIEW_INSTANCING_DESC ),
        [24] = PART( D3D12_SHADER_BYTECODE ), [25] = PART( D3D12_SHADER_BYTECODE ) };
    const BYTE *b = in->pPipelineStateSubobjectStream;
    SIZE_T at = 0, body, size, align;

    while (b && at + 4 <= in->SizeInBytes)
    {
        UINT type = *(const UINT *)(b + at);
        if (type == 8) { size = sizeof(D3D12_BLEND_DESC); align = __alignof__(D3D12_BLEND_DESC); }
        else if (type < ARRAYSIZE(part) && part[type].size) { size = part[type].size; align = part[type].align; }
        else break;
        body = at + max( align, 4 );
        if (body + size > in->SizeInBytes) break;
        if (type == wanted) return body;
        at = (body + size + 7) & ~(SIZE_T)7;
    }
    return ~(SIZE_T)0;
}
/* A pipeline stream's copy with the changed pixel shader (HeapFree both), else NULL. */
static void *changed_stream( const D3D12_PIPELINE_STATE_STREAM_DESC *in, void **shader )
{
    SIZE_T body = stream_part( in, 2 ), bytes;
    const BYTE *b = in->pPipelineStateSubobjectStream;
    BYTE *copy;

    if (!~body || !(*shader = changed_shader( (const D3D12_SHADER_BYTECODE *)(b + body), &bytes ))) return NULL;
    if (!(copy = HeapAlloc( GetProcessHeap(), 0, in->SizeInBytes ))) { HeapFree( GetProcessHeap(), 0, *shader ); return NULL; }
    memcpy( copy, b, in->SizeInBytes );
    ((D3D12_SHADER_BYTECODE *)(copy + body))->pShaderBytecode = *shader;
    ((D3D12_SHADER_BYTECODE *)(copy + body))->BytecodeLength = bytes;
    return copy;
}
static void note_compute( void *pso, const D3D12_SHADER_BYTECODE *in );
static void note_stream( HRESULT hr, void **pso, const D3D12_PIPELINE_STATE_STREAM_DESC *in )
{
    SIZE_T body;
    if (FAILED(hr) || !pso || !*pso || !in) return;
    body = stream_part( in, 6 );
    note_compute( *pso, ~body ? (const D3D12_SHADER_BYTECODE *)((const BYTE *)in->pPipelineStateSubobjectStream + body) : NULL );
}

static void *real_pso, *real_stream, *real_library, *real_load, *real_load1;

static HRESULT WINAPI my_pso( ID3D12Device *device, const D3D12_GRAPHICS_PIPELINE_STATE_DESC *desc, REFIID iid, void **out )
{
    typeof( ((dev_t *)0)->CreateGraphicsPipelineState ) call = real_pso;
    D3D12_GRAPHICS_PIPELINE_STATE_DESC d;
    void *shader;
    HRESULT hr;

    if (!desc || !(shader = changed_shader( &desc->PS, &d.PS.BytecodeLength )))
    {
        hr = call( device, desc, iid, out );
        if (SUCCEEDED(hr) && out && *out) note_compute( *out, NULL );
        return hr;
    }
    { SIZE_T size = d.PS.BytecodeLength; d = *desc; d.PS.BytecodeLength = size; }
    d.PS.pShaderBytecode = shader;
    hr = call( device, &d, iid, out );
    if (SUCCEEDED(hr) && out && *out) note_compute( *out, NULL );
    HeapFree( GetProcessHeap(), 0, shader );
    return hr;
}
static HRESULT WINAPI my_stream( ID3D12Device2 *device, const D3D12_PIPELINE_STATE_STREAM_DESC *desc, REFIID iid, void **out )
{
    typeof( ((ID3D12Device2Vtbl *)0)->CreatePipelineState ) call = real_stream;
    D3D12_PIPELINE_STATE_STREAM_DESC d;
    void *shader, *copy;
    HRESULT hr;

    if (!desc || !(copy = changed_stream( desc, &shader ))) { hr = call( device, desc, iid, out ); note_stream( hr, out, desc ); return hr; }
    d.SizeInBytes = desc->SizeInBytes;
    d.pPipelineStateSubobjectStream = copy;
    hr = call( device, &d, iid, out );
    HeapFree( GetProcessHeap(), 0, copy );
    HeapFree( GetProcessHeap(), 0, shader );
    return hr;
}
/* a game's store of pipelines: asked with the shader the pipeline was made of */
static HRESULT WINAPI my_load( ID3D12PipelineLibrary *library, const WCHAR *name, const D3D12_GRAPHICS_PIPELINE_STATE_DESC *desc, REFIID iid, void **out )
{
    typeof( ((ID3D12PipelineLibraryVtbl *)0)->LoadGraphicsPipeline ) call = real_load;
    D3D12_GRAPHICS_PIPELINE_STATE_DESC d;
    SIZE_T size;
    void *shader;
    HRESULT hr;

    if (!desc || !(shader = changed_shader( &desc->PS, &size ))) return call( library, name, desc, iid, out );
    d = *desc;
    d.PS.pShaderBytecode = shader;
    d.PS.BytecodeLength = size;
    hr = call( library, name, &d, iid, out );
    HeapFree( GetProcessHeap(), 0, shader );
    return hr;
}
static HRESULT WINAPI my_load1( ID3D12PipelineLibrary1 *library, const WCHAR *name, const D3D12_PIPELINE_STATE_STREAM_DESC *desc, REFIID iid, void **out )
{
    typeof( ((ID3D12PipelineLibrary1Vtbl *)0)->LoadPipeline ) call = real_load1;
    D3D12_PIPELINE_STATE_STREAM_DESC d;
    void *shader, *copy;
    HRESULT hr;

    if (!desc || !(copy = changed_stream( desc, &shader ))) { hr = call( library, name, desc, iid, out ); note_stream( hr, out, desc ); return hr; }
    d.SizeInBytes = desc->SizeInBytes;
    d.pPipelineStateSubobjectStream = copy;
    hr = call( library, name, &d, iid, out );
    HeapFree( GetProcessHeap(), 0, copy );
    HeapFree( GetProcessHeap(), 0, shader );
    return hr;
}

static void *real_load_cs;
static HRESULT WINAPI my_load_cs( ID3D12PipelineLibrary *library, const WCHAR *name, const D3D12_COMPUTE_PIPELINE_STATE_DESC *desc, REFIID iid, void **out )
{
    HRESULT hr = ((typeof( ((ID3D12PipelineLibraryVtbl *)0)->LoadComputePipeline ))real_load_cs)( library, name, desc, iid, out );
    if (SUCCEEDED(hr) && out && *out && desc) note_compute( *out, &desc->CS );
    return hr;
}

/* ==== 2. a writable view of some slices of a 3D texture ==== */
#define SIDES 256
typedef struct { UINT mip, first, count; } slices_t;
typedef struct { UINT n, whole; slices_t key[SIDES]; } info_t;       /* a texture's sides; whole: a bit for each mip that also has a view of all */
DEFINE_GUID( info_tag, 0x2f0f6d11, 0x4c1b, 0x4b7e, 0x9a, 0x55, 0x1e, 0x83, 0xd0, 0x4a, 0x62, 0x71 );
static GUID side_tag( UINT i ) { GUID g = info_tag; g.Data1 += 1 + i; return g; }

static UINT place( const void *p ) { UINT64 v = (UINT64)p >> 4; return (UINT)((v ^ (v >> 16) ^ (v >> 32)) & 0xffff); }
static BOOL maybe_known( const void *p ) { UINT i = place( p ); return any_known && (known[i >> 5] & (1u << (i & 31))); }

static BOOL get_info( ID3D12Resource *texture, info_t *info )
{
    UINT size = sizeof(*info);
    if (!texture || !maybe_known( texture )) return FALSE;
    return SUCCEEDED(ID3D12Resource_GetPrivateData( texture, &info_tag, &size, info )) && size == sizeof(*info);
}
static ID3D12Resource *get_side( ID3D12Resource *texture, UINT i )  /* with a reference */
{
    GUID tag = side_tag( i );
    ID3D12Resource *side = NULL;
    UINT size = sizeof(side);
    if (FAILED(ID3D12Resource_GetPrivateData( texture, &tag, &size, &side )) || size != sizeof(side)) return NULL;
    return side;
}

/* The side for these slices, made if there is none (with a reference). */
static ID3D12Resource *make_side( ID3D12Device *device, ID3D12Resource *texture, const D3D12_RESOURCE_DESC *desc, slices_t key )
{
    D3D12_HEAP_PROPERTIES heap = { D3D12_HEAP_TYPE_DEFAULT };
    D3D12_RESOURCE_DESC d = *desc;
    ID3D12Resource *side = NULL;
    HRESULT hr;
    info_t info;
    GUID tag;
    UINT i;

    AcquireSRWLockExclusive( &lock );
    if (!get_info( texture, &info )) memset( &info, 0, sizeof(info) );
    for (i = 0; i < info.n; i++) if (!memcmp( &info.key[i], &key, sizeof(key) )) { side = get_side( texture, i ); goto done; }
    if (info.n == SIDES) goto done;
    d.Alignment = 0;
    d.Width = max( desc->Width >> key.mip, 1 );
    d.Height = max( desc->Height >> key.mip, 1 );
    d.DepthOrArraySize = key.count;
    d.MipLevels = 1;
    d.Layout = D3D12_TEXTURE_LAYOUT_UNKNOWN;
    d.Flags = D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS;
    hr = ID3D12Device_CreateCommittedResource( device, &heap, D3D12_HEAP_FLAG_NONE, &d, D3D12_RESOURCE_STATE_UNORDERED_ACCESS, NULL,
                                               &IID_ID3D12Resource, (void **)&side );
    if (SUCCEEDED(hr))
    {
        tag = side_tag( info.n );
        if (SUCCEEDED(hr = ID3D12Resource_SetPrivateDataInterface( texture, &tag, (IUnknown *)side )))
        {
            info.key[info.n++] = key;
            hr = ID3D12Resource_SetPrivateData( texture, &info_tag, sizeof(info), &info );
        }
        if (FAILED(hr)) { ID3D12Resource_Release( side ); side = NULL; }
        else
        {
            i = place( texture );
            InterlockedOr( &known[i >> 5], 1u << (i & 31) );
            InterlockedExchange( &any_known, 1 );
        }
    }
    else side = NULL;
done:
    ReleaseSRWLockExclusive( &lock );
    return side;
}

/* ---- tables by address: at most half full, else made anew, larger where needed, without what has ended ---- */
typedef struct { void *key, *value; } pair_t;
typedef struct { SRWLOCK lock; UINT size, used; pair_t *pair; } map_t;
static map_t lists, lives, psos, sigs;

static UINT mix( SIZE_T v ) { v >>= 3; return (UINT)((v ^ (v >> 15) ^ (v >> 29)) * 0x9e3779b1u) >> 8; }
static pair_t *map_place( pair_t *pair, UINT size, void *key )      /* the key's, or the free one where it goes */
{
    UINT i = mix( (SIZE_T)key ) & (size - 1);
    while (pair[i].key && pair[i].key != key) i = (i + 1) & (size - 1);
    return &pair[i];
}
static void *map_get( map_t *map, void *key )
{
    void *value;
    AcquireSRWLockShared( &map->lock );
    value = map->size ? map_place( map->pair, map->size, key )->value : NULL;
    ReleaseSRWLockShared( &map->lock );
    return value;
}
static BOOL map_room( map_t *map )
{
    UINT i, live = 0, size = 1024;
    pair_t *pair;

    if (map->used < map->size / 2) return TRUE;
    for (i = 0; i < map->size; i++) if (map->pair[i].value) live++;
    while (size < live * 4) size *= 2;
    if (!(pair = HeapAlloc( GetProcessHeap(), HEAP_ZERO_MEMORY, size * sizeof(*pair) ))) return map->used + 1 < map->size;
    for (i = 0; i < map->size; i++) if (map->pair[i].value) *map_place( pair, size, map->pair[i].key ) = map->pair[i];
    if (map->pair) HeapFree( GetProcessHeap(), 0, map->pair );
    map->pair = pair;
    map->size = size;
    map->used = live;
    return TRUE;
}
static void map_put( map_t *map, void *key, void *value )         /* no value: what was at this address has ended */
{
    pair_t *p;
    if (!value && !map_get( map, key )) return;
    AcquireSRWLockExclusive( &map->lock );
    if (map_room( map ))
    {
        p = map_place( map->pair, map->size, key );
        if (!p->key) { p->key = key; map->used++; }
        p->value = value;
    }
    ReleaseSRWLockExclusive( &map->lock );
}

/* ---- which 3D textures a compute pipeline writes, by its shader's registers, and where a root signature finds them ---- */
typedef struct { UINT n; struct { UINT space, first, count; } reg[16]; } uavs_t;
typedef struct { UINT n; struct { UINT param, space, first, count, offset; } range[1]; } sig_t;

static void note_compute( void *pso, const D3D12_SHADER_BYTECODE *in )
{
    const BYTE *b = in ? in->pShaderBytecode : NULL;
    const UINT *w = (const UINT *)b;
    uavs_t u = { 0 }, *keep;
    UINT i, p, n, op, words;

    if (!slices) return;
    map_put( &psos, pso, NULL );
    if (!b || in->BytecodeLength < 32 || memcmp( b, "DXBC", 4 ) || w[6] > in->BytecodeLength || w[7] > 64) return;
    for (i = 0; i < w[7]; i++)
    {
        UINT o = w[8 + i];
        const UINT *c = (const UINT *)(b + o);
        if ((o & 3) || o > w[6] - 8 || c[1] > w[6] - 8 - o) return;
        if (!memcmp( c, "PSV0", 4 ))                              /* Shader Model 6: the list of what it binds: kind, space, first, last, (shape, flags) */
        {
            UINT info = c[2], count, size, k;
            if ((c[1] & 3) || info > c[1] || (info & 3) || c[1] - info < 8) continue;
            count = c[3 + info / 4];
            if (!count || c[1] - info < 12) continue;
            size = c[4 + info / 4];
            if (size < 16 || (size & 3) || count > 4096 || (UINT64)count * size > c[1] - info - 12) continue;
            for (k = 0; k < count && u.n < ARRAYSIZE(u.reg); k++)
            {
                const UINT *r = &c[5 + (info + k * size) / 4];
                if (r[0] != 6 || (size >= 24 && r[4] != 4)) continue;     /* a writable typed one; 4: a 3D texture */
                u.reg[u.n].space = r[1];
                u.reg[u.n].first = r[2];
                u.reg[u.n++].count = min( r[3] - r[2], 63 ) + 1;
            }
            continue;
        }
        if (memcmp( c, "SHEX", 4 ) && memcmp( c, "SHDR", 4 )) continue;
        words = c[1] / 4;
        c += 2;
        if (words < 3) return;
        words = min( words, c[1] );
        for (p = 2; p < words; p += n)
        {
            op = c[p] & 0x7ff;
            n = op == 53 ? (p + 1 < words ? c[p + 1] : 0) : c[p] >> 24 & 127;
            if (!n || n > words - p) return;
            if (op != 156 || (c[p] >> 11 & 31) != 5 || u.n == ARRAYSIZE(u.reg)) continue;
            if ((c[0] & 15) && n >= 7)                            /* 5.1: id, first, last; the space at the end */
            {
                u.reg[u.n].first = c[p + 3];
                u.reg[u.n].count = min( c[p + 4] - c[p + 3], 63 ) + 1;
                u.reg[u.n].space = c[p + 6];
            }
            else { u.reg[u.n].first = c[p + 2]; u.reg[u.n].count = 1; }
            u.n++;
        }
    }
    if (!u.n || !(keep = HeapAlloc( GetProcessHeap(), 0, sizeof(u) ))) return;
    *keep = u;
    map_put( &psos, pso, keep );
}

static void note_signature( void *signature, const BYTE *b, SIZE_T size )
{
    const UINT *w = (const UINT *)b, *c = NULL, *p, *r;
    UINT i, k, bytes = 0, count, offset, step, total = 0;
    sig_t *s;

    map_put( &sigs, signature, NULL );
    if (size < 32 || memcmp( b, "DXBC", 4 ) || w[7] > 64) return;
    for (i = 0; i < w[7]; i++)
        if (w[8 + i] <= size - 8 && !memcmp( b + w[8 + i], "RTS0", 4 )) { c = (const UINT *)(b + w[8 + i] + 8); bytes = c[-1]; }
    if (!c || bytes < 24 || c[1] > 64 || c[2] + c[1] * 12 > bytes) return;
    step = c[0] == 1 ? 5 : 6;
    p = (const UINT *)((const BYTE *)c + c[2]);
    for (i = 0; i < c[1]; i++) if (!p[i * 3] && p[i * 3 + 2] <= bytes - 8) total += ((const UINT *)((const BYTE *)c + p[i * 3 + 2]))[0];
    if (total > 4096 || !(s = HeapAlloc( GetProcessHeap(), HEAP_ZERO_MEMORY, sizeof(*s) + total * sizeof(s->range[0]) ))) return;
    for (i = 0; i < c[1]; i++)
    {
        if (p[i * 3] || p[i * 3 + 2] > bytes - 8) continue;       /* a table */
        r = (const UINT *)((const BYTE *)c + p[i * 3 + 2]);
        count = r[0];
        if (r[1] + count * step * 4 > bytes) continue;
        r = (const UINT *)((const BYTE *)c + r[1]);
        for (k = 0, offset = 0; k < count; k++, r += step)
        {
            UINT at = r[step - 1] == 0xffffffff ? offset : r[step - 1];
            offset = at + r[1];
            if (r[0] != D3D12_DESCRIPTOR_RANGE_TYPE_UAV) continue;
            s->range[s->n].param = i;
            s->range[s->n].space = r[3];
            s->range[s->n].first = r[2];
            s->range[s->n].count = r[1];
            s->range[s->n++].offset = at;
        }
    }
    map_put( &sigs, signature, s );
}

/* ---- the writable 3D views by their descriptor's address, copies of descriptors included ---- */
typedef struct { SIZE_T at; ID3D12Resource *texture; slices_t key; BOOL part; UINT life; } seen_t;
static seen_t *seen;
static UINT seen_size, seen_used;
static LONG seen_bits[1 << 17];                                    /* 2^22 bits: what was never there costs one look */
static SRWLOCK seen_lock = SRWLOCK_INIT;
static volatile LONG any_seen;
static UINT step_;                                                /* bytes from one descriptor to the next */

/* A game destroys its textures and makes new ones, at the same addresses too, while views of the old ones are still where they were.
 * So each 3D texture with writable views has a number of its own for its life, and the last Release ends it. */
static void *real_release;
static BYTE life_bits[1 << 13];
static volatile LONG lives_given;
static UINT life_bit( const void *p ) { return mix( (SIZE_T)p ) & 0xffff; }
static UINT life_of( ID3D12Resource *texture ) { return (UINT)(SIZE_T)map_get( &lives, texture ); }
static ULONG WINAPI my_release( ID3D12Resource *texture )
{
    ULONG left = ((typeof( ((ID3D12ResourceVtbl *)0)->Release ))real_release)( texture );
    UINT b = life_bit( texture );
    if (!left && (life_bits[b >> 3] >> (b & 7) & 1)) map_put( &lives, texture, NULL );
    return left;
}
static BOOL replace( void **table, SIZE_T offset, void *ours, void **real );
static UINT follow( ID3D12Resource *texture )
{
    UINT b = life_bit( texture ), life = life_of( texture );
    if (life) return life;
    AcquireSRWLockExclusive( &lock );
    replace( *(void ***)texture, offsetof( ID3D12ResourceVtbl, Release ), my_release, &real_release );
    life_bits[b >> 3] |= 1 << (b & 7);
    if (!(life = life_of( texture ))) map_put( &lives, texture, (void *)(SIZE_T)(life = (UINT)InterlockedIncrement( &lives_given )) );
    ReleaseSRWLockExclusive( &lock );
    return life;
}

static BOOL maybe_seen( SIZE_T at ) { UINT i = mix( at ) & 0x3fffff; return any_seen && (seen_bits[i >> 5] >> (i & 31) & 1); }
static seen_t *seen_place( seen_t *table, UINT size, SIZE_T at )
{
    UINT i = mix( at ) & (size - 1);
    while (table[i].at && table[i].at != at) i = (i + 1) & (size - 1);
    return &table[i];
}
static BOOL seen_room( void )
{
    UINT i, live = 0, size = 1 << 16;
    seen_t *table;

    if (seen_used < seen_size / 2) return TRUE;
    for (i = 0; i < seen_size; i++)
    {
        if (seen[i].texture && seen[i].life != life_of( seen[i].texture )) seen[i].texture = NULL;
        if (seen[i].texture) live++;
    }
    while (size < live * 4) size *= 2;
    if (!(table = HeapAlloc( GetProcessHeap(), HEAP_ZERO_MEMORY, size * sizeof(*table) ))) return seen_used + 1 < seen_size;
    for (i = 0; i < seen_size; i++) if (seen[i].texture) *seen_place( table, size, seen[i].at ) = seen[i];
    if (seen) HeapFree( GetProcessHeap(), 0, seen );
    seen = table;
    seen_size = size;
    seen_used = live;
    return TRUE;
}
static void see( SIZE_T at, ID3D12Resource *texture, slices_t key, BOOL part )
{
    seen_t s = { at, texture, key, part, texture ? follow( texture ) : 0 }, *p;
    UINT b = mix( at ) & 0x3fffff;

    AcquireSRWLockExclusive( &seen_lock );
    if (seen_room())
    {
        p = seen_place( seen, seen_size, at );
        if (!p->at) seen_used++;
        *p = s;
    }
    ReleaseSRWLockExclusive( &seen_lock );
    InterlockedOr( &seen_bits[b >> 5], 1u << (b & 31) );
    InterlockedExchange( &any_seen, 1 );
}
static BOOL find_seen( SIZE_T at, seen_t *s )                      /* only with a texture */
{
    if (!maybe_seen( at )) return FALSE;
    AcquireSRWLockShared( &seen_lock );
    if (seen_size) *s = *seen_place( seen, seen_size, at ); else s->texture = NULL;
    ReleaseSRWLockShared( &seen_lock );
    return s->texture != NULL;
}
static BOOL alive( const seen_t *s ) { return s->life == life_of( s->texture ); }
static void forget( SIZE_T at )                                    /* another view, or an unknown one, is there now */
{
    slices_t none = { 0 };
    seen_t s;
    if (find_seen( at, &s )) see( at, NULL, none, FALSE );
}

static void *real_uav, *real_list, *real_list1, *real_barrier, *real_barrier7, *real_copy, *real_copy1, *real_cs, *real_sig;

static void WINAPI my_uav( ID3D12Device *device, ID3D12Resource *texture, ID3D12Resource *counter,
                           const D3D12_UNORDERED_ACCESS_VIEW_DESC *desc, D3D12_CPU_DESCRIPTOR_HANDLE to )
{
    typeof( ((dev_t *)0)->CreateUnorderedAccessView ) call = real_uav;
    D3D12_UNORDERED_ACCESS_VIEW_DESC v;
    D3D12_RESOURCE_DESC d;
    ID3D12Resource *side;
    slices_t key = { 0 };
    UINT depth;

    if (!desc && texture)                                          /* the view by itself: all of the first mip */
    {
        get_desc( texture, &d );
        if (d.Dimension == D3D12_RESOURCE_DIMENSION_TEXTURE3D)
        {
            key.count = d.DepthOrArraySize;
            see( to.ptr, texture, key, FALSE );
            call( device, texture, counter, desc, to );
            return;
        }
    }
    if (!desc || desc->ViewDimension != D3D12_UAV_DIMENSION_TEXTURE3D) { forget( to.ptr ); call( device, texture, counter, desc, to ); return; }
    if (!texture) { see( to.ptr, NULL, key, FALSE ); call( device, texture, counter, desc, to ); return; }
    get_desc( texture, &d );
    key.mip = desc->Texture3D.MipSlice;
    key.first = desc->Texture3D.FirstWSlice;
    depth = max( d.DepthOrArraySize >> key.mip, 1 );
    key.count = key.first < depth ? min( desc->Texture3D.WSize, depth - key.first ) : 0;
    if (d.Dimension != D3D12_RESOURCE_DIMENSION_TEXTURE3D || key.mip >= d.MipLevels || (!key.first && key.count == depth))
    {
        see( to.ptr, texture, key, FALSE );
        call( device, texture, counter, desc, to );
        return;
    }
    v = *desc;
    v.Texture3D.MipSlice = 0;
    v.Texture3D.FirstWSlice = 0;
    v.Texture3D.WSize = key.count;
    if (!key.count)                                                /* a view of no slice */
    {
        v.Texture3D.WSize = 1;
        see( to.ptr, NULL, key, FALSE );
        call( device, NULL, NULL, &v, to );
        return;
    }
    if (!(side = make_side( device, texture, &d, key ))) { see( to.ptr, texture, key, FALSE ); call( device, texture, counter, desc, to ); return; }
    see( to.ptr, texture, key, TRUE );
    call( device, side, counter, &v, to );
    ID3D12Resource_Release( side );
}

static void copied( SIZE_T from, SIZE_T to )
{
    seen_t s;
    if (find_seen( from, &s ) && alive( &s )) see( to, s.texture, s.key, s.part );
    else forget( to );
}
static void WINAPI my_copy( ID3D12Device *device, UINT dst_count, const D3D12_CPU_DESCRIPTOR_HANDLE *dst, const UINT *dst_size,
                            UINT src_count, const D3D12_CPU_DESCRIPTOR_HANDLE *src, const UINT *src_size, D3D12_DESCRIPTOR_HEAP_TYPE type )
{
    typeof( ((dev_t *)0)->CopyDescriptors ) call = real_copy;
    UINT i = 0, k = 0, x = 0, y = 0;

    call( device, dst_count, dst, dst_size, src_count, src, src_size, type );
    if (type != D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV || !any_seen) return;
    for (;;)
    {
        while (i < dst_count && x >= (dst_size ? dst_size[i] : 1)) { i++; x = 0; }
        while (k < src_count && y >= (src_size ? src_size[k] : 1)) { k++; y = 0; }
        if (i >= dst_count || k >= src_count) return;
        copied( src[k].ptr + (SIZE_T)y++ * step_, dst[i].ptr + (SIZE_T)x++ * step_ );
    }
}
static void WINAPI my_copy1( ID3D12Device *device, UINT count, D3D12_CPU_DESCRIPTOR_HANDLE dst, D3D12_CPU_DESCRIPTOR_HANDLE src, D3D12_DESCRIPTOR_HEAP_TYPE type )
{
    typeof( ((dev_t *)0)->CopyDescriptorsSimple ) call = real_copy1;
    UINT i;
    call( device, count, dst, src, type );
    if (type == D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV && any_seen) for (i = 0; i < count; i++) copied( src.ptr + (SIZE_T)i * step_, dst.ptr + (SIZE_T)i * step_ );
}
static HRESULT WINAPI my_sig( ID3D12Device *device, UINT node, const void *data, SIZE_T size, REFIID iid, void **out )
{
    typeof( ((dev_t *)0)->CreateRootSignature ) call = real_sig;
    HRESULT hr = call( device, node, data, size, iid, out );
    if (SUCCEEDED(hr) && out && *out && data) note_signature( *out, data, size );
    return hr;
}
static HRESULT WINAPI my_cs( ID3D12Device *device, const D3D12_COMPUTE_PIPELINE_STATE_DESC *desc, REFIID iid, void **out )
{
    typeof( ((dev_t *)0)->CreateComputePipelineState ) call = real_cs;
    HRESULT hr = call( device, desc, iid, out );
    if (SUCCEEDED(hr) && out && *out && desc) note_compute( *out, &desc->CS );
    return hr;
}

static void *real_srv, *real_cbv;
static void WINAPI my_srv( ID3D12Device *device, ID3D12Resource *r, const D3D12_SHADER_RESOURCE_VIEW_DESC *desc, D3D12_CPU_DESCRIPTOR_HANDLE to )
{
    forget( to.ptr );
    ((typeof( ((dev_t *)0)->CreateShaderResourceView ))real_srv)( device, r, desc, to );
}
static void WINAPI my_cbv( ID3D12Device *device, const D3D12_CONSTANT_BUFFER_VIEW_DESC *desc, D3D12_CPU_DESCRIPTOR_HANDLE to )
{
    forget( to.ptr );
    ((typeof( ((dev_t *)0)->CreateConstantBufferView ))real_cbv)( device, desc, to );
}

/* ---- a command list: what is bound, and the sides it has written ----
 * A side is valid once it holds what the texture holds, dirty once it was written after that. Both are known within one command list
 * only: at its start no side is valid, at its end none is dirty. The texture is in the writing state wherever slices are copied. */
typedef struct { ID3D12Resource *texture, *side; slices_t key; BOOL valid, dirty; } item_t;
typedef struct
{
    const uavs_t *pso;
    const sig_t *sig;
    UINT64 table[64], gpu;
    SIZE_T cpu;
    BOOL newer;                                                    /* the list uses barriers with layouts */
    UINT n, size, dirty;
    item_t *item;
} state_t;

static state_t *state_of( void *list )
{
    state_t *s = map_get( &lists, list );
    if (!s && (s = HeapAlloc( GetProcessHeap(), HEAP_ZERO_MEMORY, sizeof(*s) ))) map_put( &lists, list, s );
    return s;
}
static void begin( state_t *s, void *pso )
{
    UINT i;
    for (i = 0; i < s->n; i++) ID3D12Resource_Release( s->item[i].side );
    memset( s->table, 0, sizeof(s->table) );
    s->n = s->dirty = 0;
    s->sig = NULL;
    s->cpu = 0;
    s->newer = FALSE;
    s->pso = pso ? map_get( &psos, pso ) : NULL;
}

static void turn( ID3D12GraphicsCommandList *list, BOOL newer, ID3D12Resource *const *r, const UINT *sub, UINT count, UINT from, UINT to )
{
    UINT i;
    if (newer)                                                    /* layouts */
    {
        typeof( ((ID3D12GraphicsCommandList7Vtbl *)0)->Barrier ) call = real_barrier7;
        D3D12_TEXTURE_BARRIER t[64];
        D3D12_BARRIER_GROUP g = { D3D12_BARRIER_TYPE_TEXTURE };
        g.pTextureBarriers = t;
        for (i = 0; i < count; i++)
        {
            D3D12_TEXTURE_BARRIER one = { D3D12_BARRIER_SYNC_ALL, D3D12_BARRIER_SYNC_ALL, D3D12_BARRIER_ACCESS_COMMON, D3D12_BARRIER_ACCESS_COMMON,
                                          from, to, r[i], { sub ? sub[i] : 0 }, D3D12_TEXTURE_BARRIER_FLAG_NONE };
            t[g.NumBarriers++] = one;
            if (g.NumBarriers == ARRAYSIZE(t) || i == count - 1) { call( (ID3D12GraphicsCommandList7 *)list, 1, &g ); g.NumBarriers = 0; }
        }
    }
    else                                                          /* states */
    {
        typeof( ((list_t *)0)->ResourceBarrier ) call = real_barrier;
        D3D12_RESOURCE_BARRIER b[64];
        UINT n = 0;
        memset( b, 0, sizeof(b) );
        for (i = 0; i < count; i++)
        {
            b[n].Type = D3D12_RESOURCE_BARRIER_TYPE_TRANSITION;
            b[n].Transition.pResource = r[i];
            b[n].Transition.Subresource = sub ? sub[i] : 0;
            b[n].Transition.StateBefore = from;
            b[n].Transition.StateAfter = to;
            if (++n == ARRAYSIZE(b) || i == count - 1) { call( list, n, b ); n = 0; }
        }
    }
}

/* All chosen items (of one texture) at once. */
static void copy_items( ID3D12GraphicsCommandList *list, state_t *s, const UINT *chosen, UINT count, BOOL out )
{
    const UINT src = s->newer ? D3D12_BARRIER_LAYOUT_COPY_SOURCE : D3D12_RESOURCE_STATE_COPY_SOURCE;
    const UINT dst = s->newer ? D3D12_BARRIER_LAYOUT_COPY_DEST : D3D12_RESOURCE_STATE_COPY_DEST;
    const UINT writing = s->newer ? D3D12_BARRIER_LAYOUT_UNORDERED_ACCESS : D3D12_RESOURCE_STATE_UNORDERED_ACCESS;
    ID3D12Resource *side[SIDES], *texture[32];
    UINT i, m, mips = 0, sub[32];

    if (!count) return;
    for (i = 0, m = 0; i < count; i++)
    {
        item_t *t = &s->item[chosen[i]];
        side[i] = t->side;
        if (m & 1u << t->key.mip) continue;
        m |= 1u << t->key.mip;
        texture[mips] = t->texture;
        sub[mips++] = t->key.mip;
    }
    turn( list, s->newer, texture, sub, mips, writing, out ? dst : src );
    turn( list, s->newer, side, NULL, count, writing, out ? src : dst );
    for (i = 0; i < count; i++)
    {
        item_t *t = &s->item[chosen[i]];
        D3D12_TEXTURE_COPY_LOCATION a = { t->texture, D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX }, b = { t->side, D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX };
        D3D12_BOX box = { 0, 0, t->key.first, 0, 0, t->key.first + t->key.count };
        D3D12_RESOURCE_DESC d;

        a.SubresourceIndex = t->key.mip;
        if (out) ID3D12GraphicsCommandList_CopyTextureRegion( list, &a, 0, 0, t->key.first, &b, NULL );
        else
        {
            get_desc( t->side, &d );
            box.right = d.Width;
            box.bottom = d.Height;
            ID3D12GraphicsCommandList_CopyTextureRegion( list, &b, 0, 0, 0, &a, &box );
        }
        if (out) { if (t->dirty) s->dirty--; t->dirty = FALSE; }
        else t->valid = TRUE;
    }
    turn( list, s->newer, side, NULL, count, out ? src : dst, writing );
    turn( list, s->newer, texture, sub, mips, out ? dst : src, writing );
}

static BOOL overlap( const slices_t *a, const slices_t *b ) { return a->mip == b->mip && a->first < b->first + b->count && b->first < a->first + a->count; }

/* What was written through the sides goes to the texture: of these mips, or only what these slices touch; every texture: NULL. */
static void flush( ID3D12GraphicsCommandList *list, state_t *s, ID3D12Resource *texture, UINT mip, UINT mips, const item_t *touches )
{
    UINT chosen[SIDES], count, i;
    ID3D12Resource *one;

    while (s->dirty)
    {
        for (i = 0, count = 0, one = NULL; i < s->n && count < SIDES; i++)
        {
            const item_t *t = &s->item[i];
            if (!t->dirty || (texture && t->texture != texture) || (one && t->texture != one) || t->key.mip < mip || t->key.mip - mip >= mips
                || (touches && (t == touches || !overlap( &t->key, &touches->key )))) continue;
            one = t->texture;
            chosen[count++] = i;
        }
        if (!count) return;
        copy_items( list, s, chosen, count, TRUE );
    }
}
static void outdated( state_t *s, ID3D12Resource *texture, UINT mip, UINT mips )     /* the texture itself is written, or may be */
{
    UINT i;
    for (i = 0; i < s->n; i++) if (s->item[i].texture == texture && s->item[i].key.mip >= mip && s->item[i].key.mip - mip < mips) s->item[i].valid = FALSE;
}

/* The side of this view is about to be written (with nothing lost of what it does not write). */
static ID3D12Resource *use_side( ID3D12GraphicsCommandList *list, state_t *s, ID3D12Resource *texture, const slices_t *key )
{
    UINT chosen[SIDES], count = 0, i, k, mine = ~0u;
    info_t info;

    for (i = 0; i < s->n; i++) if (s->item[i].texture == texture && !memcmp( &s->item[i].key, key, sizeof(*key) )) mine = i;
    if (mine == ~0u && get_info( texture, &info ))
        for (i = 0; i < info.n; i++)
        {
            item_t one = { texture, NULL, info.key[i] };
            if (info.key[i].mip != key->mip) continue;
            for (k = 0; k < s->n; k++) if (s->item[k].texture == texture && !memcmp( &s->item[k].key, &info.key[i], sizeof(*key) )) break;
            if (k < s->n) continue;
            if (s->n == s->size)
            {
                item_t *more = s->item ? HeapReAlloc( GetProcessHeap(), 0, s->item, (s->size + 256) * sizeof(one) ) : HeapAlloc( GetProcessHeap(), 0, 256 * sizeof(one) );
                if (!more) break;
                s->item = more;
                s->size += 256;
            }
            if (!(one.side = get_side( texture, i ))) continue;
            if (!memcmp( &info.key[i], key, sizeof(*key) )) mine = s->n;
            s->item[s->n++] = one;
        }
    if (mine == ~0u) return NULL;
    flush( list, s, texture, key->mip, 1, &s->item[mine] );
    if (!s->item[mine].valid)                                      /* with it all the others of this mip that need it, so that it is done once */
    {
        for (i = 0; i < s->n && count < SIDES; i++)
        {
            item_t *t = &s->item[i];
            if (t->texture != texture || t->key.mip != key->mip || t->valid || t->dirty) continue;
            for (k = 0; k < s->n; k++) if (s->item[k].dirty && s->item[k].texture == texture && overlap( &s->item[k].key, &t->key )) break;
            if (k == s->n) chosen[count++] = i;
        }
        copy_items( list, s, chosen, count, FALSE );
    }
    for (i = 0; i < s->n; i++) if (i != mine && s->item[i].texture == texture && overlap( &s->item[i].key, key )) s->item[i].valid = FALSE;
    if (!s->item[mine].dirty) { s->item[mine].dirty = TRUE; s->dirty++; }
    return s->item[mine].side;
}

/* Before a compute shader runs: the 3D views it writes. */
static void before_dispatch( ID3D12GraphicsCommandList *list )
{
    state_t *s;
    seen_t hit[32];
    SIZE_T at;
    UINT hits = 0, i, k, x;

    if (!any_known || !(s = state_of( list )) || !s->pso || !s->sig || !s->cpu) return;
    for (i = 0; i < s->pso->n; i++)
        for (k = 0; k < s->sig->n; k++)
        {
            if (s->sig->range[k].space != s->pso->reg[i].space || s->sig->range[k].param >= 64 || !s->table[s->sig->range[k].param]) continue;
            for (x = s->pso->reg[i].first; x < s->pso->reg[i].first + s->pso->reg[i].count; x++)
            {
                if (x < s->sig->range[k].first || x - s->sig->range[k].first >= s->sig->range[k].count) continue;
                at = s->cpu + (SIZE_T)(s->table[s->sig->range[k].param] - s->gpu) + (SIZE_T)(s->sig->range[k].offset + x - s->sig->range[k].first) * step_;
                if (hits < ARRAYSIZE(hit) && find_seen( at, &hit[hits] ) && alive( &hit[hits] )) hits++;
            }
        }
    for (i = 0; i < hits; i++)
    {
        if (hit[i].part || !maybe_known( hit[i].texture )) continue;
        flush( list, s, hit[i].texture, hit[i].key.mip, 1, NULL );
        outdated( s, hit[i].texture, hit[i].key.mip, 1 );
    }
    for (i = 0; i < hits; i++) if (hit[i].part) use_side( list, s, hit[i].texture, &hit[i].key );
}

static void *real_dispatch, *real_indirect, *real_state, *real_csig, *real_heaps, *real_table, *real_close, *real_reset, *real_clearstate;

static void WINAPI my_dispatch( ID3D12GraphicsCommandList *list, UINT x, UINT y, UINT z )
{
    before_dispatch( list );
    ((typeof( ((list_t *)0)->Dispatch ))real_dispatch)( list, x, y, z );
}
static void WINAPI my_indirect( ID3D12GraphicsCommandList *list, ID3D12CommandSignature *what, UINT count, ID3D12Resource *args, UINT64 at, ID3D12Resource *number, UINT64 number_at )
{
    before_dispatch( list );
    ((typeof( ((list_t *)0)->ExecuteIndirect ))real_indirect)( list, what, count, args, at, number, number_at );
}
static void WINAPI my_state( ID3D12GraphicsCommandList *list, ID3D12PipelineState *pso )
{
    state_t *s = state_of( list );
    if (s) s->pso = map_get( &psos, pso );
    ((typeof( ((list_t *)0)->SetPipelineState ))real_state)( list, pso );
}
static void WINAPI my_csig( ID3D12GraphicsCommandList *list, ID3D12RootSignature *sig )
{
    state_t *s = state_of( list );
    if (s)
    {
        const sig_t *now = sig ? map_get( &sigs, sig ) : NULL;
        if (now != s->sig) memset( s->table, 0, sizeof(s->table) );
        s->sig = now;
    }
    ((typeof( ((list_t *)0)->SetComputeRootSignature ))real_csig)( list, sig );
}
static void WINAPI my_heaps( ID3D12GraphicsCommandList *list, UINT count, ID3D12DescriptorHeap *const *heap )
{
    state_t *s = state_of( list );
    UINT i;
    ((typeof( ((list_t *)0)->SetDescriptorHeaps ))real_heaps)( list, count, heap );
    for (i = 0; s && heap && i < count; i++)
    {
        D3D12_DESCRIPTOR_HEAP_DESC d;
        if (!heap[i]) continue;
        heap[i]->lpVtbl->GetDesc( heap[i], &d );
        if (d.Type != D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV) continue;
        {
            D3D12_CPU_DESCRIPTOR_HANDLE c = { 0 };
            D3D12_GPU_DESCRIPTOR_HANDLE g = { 0 };
            heap[i]->lpVtbl->GetCPUDescriptorHandleForHeapStart( heap[i], &c );
            heap[i]->lpVtbl->GetGPUDescriptorHandleForHeapStart( heap[i], &g );
            s->cpu = c.ptr;
            s->gpu = g.ptr;
        }
    }
}
static void WINAPI my_table( ID3D12GraphicsCommandList *list, UINT param, D3D12_GPU_DESCRIPTOR_HANDLE at )
{
    state_t *s = state_of( list );
    if (s && param < 64) s->table[param] = at.ptr;
    ((typeof( ((list_t *)0)->SetComputeRootDescriptorTable ))real_table)( list, param, at );
}
static HRESULT WINAPI my_close( ID3D12GraphicsCommandList *list )
{
    state_t *s = map_get( &lists, list );
    if (s)
    {
        flush( list, s, NULL, 0, 32, NULL );
        begin( s, NULL );
    }
    return ((typeof( ((list_t *)0)->Close ))real_close)( list );
}
static HRESULT WINAPI my_reset( ID3D12GraphicsCommandList *list, ID3D12CommandAllocator *memory, ID3D12PipelineState *pso )
{
    state_t *s = state_of( list );
    if (s) begin( s, pso );
    return ((typeof( ((list_t *)0)->Reset ))real_reset)( list, memory, pso );
}
static void WINAPI my_clearstate( ID3D12GraphicsCommandList *list, ID3D12PipelineState *pso )
{
    state_t *s = state_of( list );
    if (s) { flush( list, s, NULL, 0, 32, NULL ); begin( s, pso ); }
    ((typeof( ((list_t *)0)->ClearState ))real_clearstate)( list, pso );
}

static void sides_wait( ID3D12GraphicsCommandList *list, state_t *s, ID3D12Resource *texture )
{
    UINT i;
    for (i = 0; i < s->n; i++)
    {
        D3D12_RESOURCE_BARRIER own = { D3D12_RESOURCE_BARRIER_TYPE_UAV };
        if (!s->item[i].dirty || s->item[i].texture != texture) continue;
        own.UAV.pResource = s->item[i].side;
        ((typeof( ((list_t *)0)->ResourceBarrier ))real_barrier)( list, 1, &own );
    }
}

static void WINAPI my_barrier( ID3D12GraphicsCommandList *list, UINT count, const D3D12_RESOURCE_BARRIER *b )
{
    typeof( ((list_t *)0)->ResourceBarrier ) call = real_barrier;
    const UINT W = D3D12_RESOURCE_STATE_UNORDERED_ACCESS;
    state_t *s;
    UINT i;

    if (any_known && (s = map_get( &lists, list )) && s->n)
        for (i = 0; i < count; i++)
        {
            if (b[i].Type == D3D12_RESOURCE_BARRIER_TYPE_TRANSITION && !(b[i].Flags & D3D12_RESOURCE_BARRIER_FLAG_END_ONLY))
            {
                UINT mip = b[i].Transition.Subresource, all = mip == 0xffffffff;
                if ((b[i].Transition.StateBefore & W) && !(b[i].Transition.StateAfter & W)) flush( list, s, b[i].Transition.pResource, all ? 0 : mip, all ? 32 : 1, NULL );
                outdated( s, b[i].Transition.pResource, all ? 0 : mip, all ? 32 : 1 );
            }
            else if (b[i].Type == D3D12_RESOURCE_BARRIER_TYPE_UAV && b[i].UAV.pResource) sides_wait( list, s, b[i].UAV.pResource );
        }
    call( list, count, b );
}

static BOOL writing_layout( UINT l )
{
    return l == D3D12_BARRIER_LAYOUT_UNORDERED_ACCESS || l == D3D12_BARRIER_LAYOUT_DIRECT_QUEUE_UNORDERED_ACCESS
        || l == D3D12_BARRIER_LAYOUT_COMPUTE_QUEUE_UNORDERED_ACCESS;
}
static void WINAPI my_barrier7( ID3D12GraphicsCommandList7 *list, UINT32 count, const D3D12_BARRIER_GROUP *g )
{
    typeof( ((ID3D12GraphicsCommandList7Vtbl *)0)->Barrier ) call = real_barrier7;
    ID3D12GraphicsCommandList *l = (ID3D12GraphicsCommandList *)list;
    state_t *s = state_of( list );
    UINT i, k, mip, mips;

    if (s && s->n)
        for (i = 0; i < count; i++)
        {
            if (g[i].Type != D3D12_BARRIER_TYPE_TEXTURE) continue;
            for (k = 0; k < g[i].NumBarriers; k++)
            {
                const D3D12_TEXTURE_BARRIER *t = &g[i].pTextureBarriers[k];
                if ((UINT)t->SyncBefore == 0x80000000) continue;      /* the second half of a split one */
                if (writing_layout( t->LayoutBefore ) && writing_layout( t->LayoutAfter )) { sides_wait( l, s, t->pResource ); continue; }
                mip = t->Subresources.IndexOrFirstMipLevel; mips = t->Subresources.NumMipLevels;
                if (!mips) { mips = mip == 0xffffffff ? 32 : 1; if (mip == 0xffffffff) mip = 0; }
                s->newer = TRUE;
                flush( l, s, t->pResource, mip, mips, NULL );
                outdated( s, t->pResource, mip, mips );
            }
        }
    if (s) s->newer = TRUE;
    call( list, count, g );
}

/* A clear through a partial view is one of its side. */
#define CLEAR( name, type, member ) \
static void *real_##name; \
static void WINAPI name( ID3D12GraphicsCommandList *list, D3D12_GPU_DESCRIPTOR_HANDLE gpu, D3D12_CPU_DESCRIPTOR_HANDLE cpu, \
                         ID3D12Resource *texture, const type values[4], UINT count, const D3D12_RECT *rects ) \
{ \
    ID3D12Resource *side = NULL; \
    state_t *s; \
    seen_t v; \
    if (texture && maybe_known( texture ) && (s = state_of( list ))) \
    { \
        if (!find_seen( cpu.ptr, &v ) || v.texture != texture || !alive( &v )) \
        { \
            flush( list, s, texture, 0, 32, NULL ); \
            outdated( s, texture, 0, 32 ); \
        } \
        else if (v.part) side = use_side( list, s, texture, &v.key ); \
        else { flush( list, s, texture, v.key.mip, 1, NULL ); outdated( s, texture, v.key.mip, 1 ); } \
    } \
    ((typeof( ((list_t *)0)->member ))real_##name)( list, gpu, cpu, side ? side : texture, values, count, rects ); \
}
CLEAR( my_clear_uint, UINT, ClearUnorderedAccessViewUint )
CLEAR( my_clear_float, FLOAT, ClearUnorderedAccessViewFloat )

/* ==== putting ours in ==== */
static BOOL replace( void **table, SIZE_T offset, void *ours, void **real )
{
    void **slot = (void **)((BYTE *)table + offset), *old = *slot;
    DWORD protect;

    if (old == ours) return TRUE;
    if (*real && *real != old) return FALSE;
    if (!VirtualProtect( slot, sizeof(void *), PAGE_READWRITE, &protect )) return FALSE;
    InterlockedExchangePointer( real, old );
    InterlockedCompareExchangePointer( slot, ours, old );
    VirtualProtect( slot, sizeof(void *), protect, &protect );
    return TRUE;
}
#define PUT( vtbl, member, ours, real ) replace( table, offsetof( vtbl, member ), ours, &real )

static HRESULT WINAPI my_library( ID3D12Device1 *device, const void *data, SIZE_T size, REFIID iid, void **out )
{
    typeof( ((ID3D12Device1Vtbl *)0)->CreatePipelineLibrary ) call = real_library;
    HRESULT hr = call( device, data, size, iid, out );
    IUnknown *one;
    void **table;

    if (FAILED(hr) || !out || !*out) return hr;
    AcquireSRWLockExclusive( &lock );
    if (SUCCEEDED(IUnknown_QueryInterface( (IUnknown *)*out, &IID_ID3D12PipelineLibrary, (void **)&one )))
    {
        table = *(void ***)one;
        PUT( ID3D12PipelineLibraryVtbl, LoadGraphicsPipeline, my_load, real_load );
        PUT( ID3D12PipelineLibraryVtbl, LoadComputePipeline, my_load_cs, real_load_cs );
        IUnknown_Release( one );
    }
    if (SUCCEEDED(IUnknown_QueryInterface( (IUnknown *)*out, &IID_ID3D12PipelineLibrary1, (void **)&one )))
    {
        table = *(void ***)one;
        PUT( ID3D12PipelineLibrary1Vtbl, LoadGraphicsPipeline, my_load, real_load );
        PUT( ID3D12PipelineLibrary1Vtbl, LoadComputePipeline, my_load_cs, real_load_cs );
        PUT( ID3D12PipelineLibrary1Vtbl, LoadPipeline, my_load1, real_load1 );
        IUnknown_Release( one );
    }
    ReleaseSRWLockExclusive( &lock );
    return hr;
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
        PUT( list_t, ResourceBarrier, my_barrier, real_barrier );
        PUT( list_t, Dispatch, my_dispatch, real_dispatch );
        PUT( list_t, ExecuteIndirect, my_indirect, real_indirect );
        PUT( list_t, SetPipelineState, my_state, real_state );
        PUT( list_t, SetComputeRootSignature, my_csig, real_csig );
        PUT( list_t, SetDescriptorHeaps, my_heaps, real_heaps );
        PUT( list_t, SetComputeRootDescriptorTable, my_table, real_table );
        PUT( list_t, Close, my_close, real_close );
        PUT( list_t, Reset, my_reset, real_reset );
        PUT( list_t, ClearState, my_clearstate, real_clearstate );
        PUT( list_t, ClearUnorderedAccessViewUint, my_clear_uint, real_my_clear_uint );
        PUT( list_t, ClearUnorderedAccessViewFloat, my_clear_float, real_my_clear_float );
        if (i >= 7) PUT( ID3D12GraphicsCommandList7Vtbl, Barrier, my_barrier7, real_barrier7 );
        IUnknown_Release( one );
    }
    ReleaseSRWLockExclusive( &lock );
}

static HRESULT WINAPI my_list( ID3D12Device *device, UINT node, D3D12_COMMAND_LIST_TYPE type, ID3D12CommandAllocator *memory,
                               ID3D12PipelineState *state, REFIID iid, void **out )
{
    typeof( ((dev_t *)0)->CreateCommandList ) call = real_list;
    HRESULT hr = call( device, node, type, memory, state, iid, out );
    if (SUCCEEDED(hr) && out && type != D3D12_COMMAND_LIST_TYPE_BUNDLE && type <= D3D12_COMMAND_LIST_TYPE_COPY)
    {
        state_t *s = state_of( *out );
        prepare_list( *out );
        if (s) begin( s, state );
    }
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
    WCHAR which[16];
    UINT i;

    i = GetEnvironmentVariableW( L"MGT_D3DMETAL_VOLUMES", which, ARRAYSIZE(which) );
    slices = !i || i >= ARRAYSIZE(which) || lstrcmpiW( which, L"shaders" );
    step_ = ID3D12Device_GetDescriptorHandleIncrementSize( (ID3D12Device *)device, D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV );
    AcquireSRWLockExclusive( &lock );
    for (i = 0; i < ARRAYSIZE(all); i++)
    {
        if (FAILED(IUnknown_QueryInterface( device, all[i], (void **)&one ))) continue;
        table = *(void ***)one;
        PUT( dev_t, CreateGraphicsPipelineState, my_pso, real_pso );
        if (i >= 2) PUT( ID3D12Device2Vtbl, CreatePipelineState, my_stream, real_stream );
        if (slices)
        {
            PUT( dev_t, CreateUnorderedAccessView, my_uav, real_uav );
            PUT( dev_t, CreateShaderResourceView, my_srv, real_srv );
            PUT( dev_t, CreateConstantBufferView, my_cbv, real_cbv );
            PUT( dev_t, CreateComputePipelineState, my_cs, real_cs );
            PUT( dev_t, CreateRootSignature, my_sig, real_sig );
            PUT( dev_t, CopyDescriptors, my_copy, real_copy );
            PUT( dev_t, CopyDescriptorsSimple, my_copy1, real_copy1 );
            PUT( dev_t, CreateCommandList, my_list, real_list );
            if (i >= 4) PUT( ID3D12Device4Vtbl, CreateCommandList1, my_list1, real_list1 );
        }
        if (i >= 1) PUT( ID3D12Device1Vtbl, CreatePipelineLibrary, my_library, real_library );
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
