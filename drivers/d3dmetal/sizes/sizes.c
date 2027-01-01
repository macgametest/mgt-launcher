/* d3d12.dll of ours: one memory size for images of one kind on Apple's D3DMetal.
 *
 * Direct3D 12 lets each driver choose how much memory an image needs. Some games ask for one image and put another of the
 * same dimensions and pixel size into that memory. D3DMetal wants up to 256 KB more for a format it can compress
 * than for another one of the same pixel size, so the second image does not fit and is refused (Ninja Gaiden 4
 * then stops with "R6025" before its menu). With this DLL D3DMetal's answer for such an image is the larger one.
 *
 * It takes d3d12.dll's place for one game only, through Wine's DLL layers: launch.py sets
 * MGT_DLL_LAYERS=d3d12.dll=<this DLL's folder> for that game (on D3DMetal; d3d12.dll=sizes in its profile), and Wine loads
 * this file where the game asks for d3d12.dll. Every export is D3DMetal's, handed through; D3D12CreateDevice also gets
 * four entries of the first device's function table replaced, in the running game's memory. No file of Apple's is
 * changed. (Until 2026-12-16 a Wine patch, 0103, put it in front of d3d12.dll's exports inside Windows' side of Wine;
 * that patch stopped Diablo II: Resurrected and Overwatch.)
 * No C runtime; it imports kernel32 only. */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <unknwn.h>


typedef struct { UINT64 size, alignment; } answer_t;                  /* D3D12_RESOURCE_ALLOCATION_INFO */
typedef struct                                                        /* D3D12_RESOURCE_DESC, and how DESC1 begins */
{
    UINT dimension; UINT64 alignment, width; UINT height; UINT16 depth, mips;
    UINT format, samples, quality, layout, flags;
} image_t;
C_ASSERT( sizeof(image_t) == 56 );

typedef answer_t *(WINAPI *ask_func)( void *device, answer_t *answer, UINT mask, UINT count, const void *images );
typedef answer_t *(WINAPI *ask1_func)( void *device, answer_t *answer, UINT mask, UINT count, const void *images, void *each );
typedef answer_t *(WINAPI *ask3_func)( void *device, answer_t *answer, UINT mask, UINT count, const void *images,
                                       const UINT *format_counts, const void *formats, void *each );
typedef HRESULT (WINAPI *create_func)( IUnknown *adapter, UINT level, REFIID iid, void **device );

static ask_func real_ask;
static ask1_func real_ask1, real_ask2;
static ask3_func real_ask3;
static create_func real_create;

/* The format D3DMetal gives the most memory among those of the same pixel size; 0: this image is left as it is. */
static UINT largest_of_kind( const image_t *image )
{
    UINT f = image->format, kind = 0;

    if (image->dimension < 2 || (image->flags & 2)) return 0;         /* a buffer; a depth image */
    if (f >= 9 && f <= 18) kind = 10;                                 /* 8 bytes: R16G16B16A16 and R32G32: _FLOAT */
    if ((f >= 23 && f <= 43 && f != 40) || f == 67 || (f >= 87 && f <= 93 && f != 89)) kind = 28;  /* 4 bytes: R8G8B8A8_UNORM */
    return kind == f ? 0 : kind;
}

static void copy( void *to, const void *from, SIZE_T size )
{
    volatile BYTE *d = to;
    const BYTE *s = from;
    while (size--) *d++ = *s++;
}

/* The images with the larger format where that one needs more; NULL: nothing to change. */
static BYTE *larger_images( void *device, UINT mask, UINT count, const void *images, SIZE_T stride )
{
    BYTE *list = NULL;
    UINT i;

    if (!images || !count || count > 4096) return NULL;
    for (i = 0; i < count; i++)
    {
        image_t image;
        answer_t own = {0}, other = {0};
        UINT kind;

        copy( &image, (const BYTE *)images + i * stride, sizeof(image) );
        if (!(kind = largest_of_kind( &image ))) continue;
        real_ask( device, &own, mask, 1, &image );
        image.format = kind;
        real_ask( device, &other, mask, 1, &image );
        if (own.size == ~(UINT64)0 || other.size == ~(UINT64)0 || other.size <= own.size) continue;
        if (!list)
        {
            if (!(list = HeapAlloc( GetProcessHeap(), 0, count * stride ))) return NULL;
            copy( list, images, count * stride );
        }
        copy( list + i * stride, &image, sizeof(image) );
    }
    return list;
}

static answer_t * WINAPI my_ask( void *device, answer_t *answer, UINT mask, UINT count, const void *images )
{
    BYTE *list = larger_images( device, mask, count, images, 56 );
    answer_t *ret = real_ask( device, answer, mask, count, list ? list : images );
    if (list) HeapFree( GetProcessHeap(), 0, list );
    return ret;
}

static answer_t * WINAPI my_ask1( void *device, answer_t *answer, UINT mask, UINT count, const void *images, void *each )
{
    BYTE *list = larger_images( device, mask, count, images, 56 );
    answer_t *ret = real_ask1( device, answer, mask, count, list ? list : images, each );
    if (list) HeapFree( GetProcessHeap(), 0, list );
    return ret;
}

/* Versions 2 and 3 take D3D12_RESOURCE_DESC1: the same, then the mip region of a sampler feedback image; 64 bytes. */
static answer_t * WINAPI my_ask2( void *device, answer_t *answer, UINT mask, UINT count, const void *images, void *each )
{
    BYTE *list = larger_images( device, mask, count, images, 64 );
    answer_t *ret = real_ask2( device, answer, mask, count, list ? list : images, each );
    if (list) HeapFree( GetProcessHeap(), 0, list );
    return ret;
}

static answer_t * WINAPI my_ask3( void *device, answer_t *answer, UINT mask, UINT count, const void *images,
                                  const UINT *format_counts, const void *formats, void *each )
{
    BYTE *list = larger_images( device, mask, count, images, 64 );
    answer_t *ret = real_ask3( device, answer, mask, count, list ? list : images, format_counts, formats, each );
    if (list)
    {
        /* the list of formats an image may be viewed in belongs to its own format */
        if (answer->size == ~(UINT64)0) ret = real_ask3( device, answer, mask, count, images, format_counts, formats, each );
        HeapFree( GetProcessHeap(), 0, list );
    }
    return ret;
}

static void replace( IUnknown *device, const GUID *iid, UINT slot, void *ours, void **real )
{
    IUnknown *newer;
    void **table, *old;
    DWORD protect;

    if (FAILED(device->lpVtbl->QueryInterface( device, iid, (void **)&newer ))) return;
    table = *(void ***)newer;
    old = table[slot];
    if (old != ours && (!*real || *real == old) && VirtualProtect( &table[slot], sizeof(void *), PAGE_READWRITE, &protect ))
    {
        InterlockedExchangePointer( real, old );
        InterlockedCompareExchangePointer( &table[slot], ours, old );
        VirtualProtect( &table[slot], sizeof(void *), protect, &protect );
    }
    newer->lpVtbl->Release( newer );
}

static HRESULT WINAPI my_create( IUnknown *adapter, UINT level, REFIID iid, void **device )
{
    static const GUID device0  = {0x189819f1,0x1db6,0x4b57,{0xbe,0x54,0x18,0x21,0x33,0x9b,0x85,0xf7}};
    static const GUID device4  = {0xe865df17,0xa9ee,0x46f9,{0xa4,0x63,0x30,0x98,0x31,0x5a,0xa2,0xe5}};
    static const GUID device8  = {0x9218e6bb,0xf944,0x4f7e,{0xa7,0x5c,0xb1,0xb2,0xc7,0xb7,0x01,0xf3}};
    static const GUID device12 = {0x5af5c532,0x4c91,0x4cd0,{0xb5,0x41,0x15,0xa4,0x05,0x39,0x5f,0xc5}};
    HRESULT hr = real_create( adapter, level, iid, device );

    if (hr == S_OK && device && *device)
    {
        replace( *device, &device0, 25, my_ask, (void **)&real_ask );
        if (real_ask)
        {
            replace( *device, &device4, 56, my_ask1, (void **)&real_ask1 );
            replace( *device, &device8, 68, my_ask2, (void **)&real_ask2 );
            replace( *device, &device12, 80, my_ask3, (void **)&real_ask3 );
        }
    }
    return hr;
}

/* D3DMetal's own d3d12.dll: this DLL's own file, loaded by its full path, is the one request Wine's DLL layers answer
 * with the builtin d3d12.dll it stands in front of. The path is <folder>/aarch64-windows/d3d12.dll, <folder> from
 * MGT_DLL_LAYERS (this DLL is 64-bit only). */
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
        if (lstrlenW( eq + 1 ) + ARRAYSIZE(prefix) + ARRAYSIZE(tail) > ARRAYSIZE(path)) return NULL;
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

/* The exports are listed in d3d12.def with D3DMetal's numbers (100-111), not marked here: a program may ask for one by
 * number (Ninja Gaiden 4 asks for 101, D3D12CreateDevice), and a marked function would get a number of the compiler's
 * in the x64 view of this ARM64X file. */
#define FORWARD( ret, fail, name, params, args ) \
    ret WINAPI name params \
    { \
        static void *real; \
        ret (WINAPI *call) params = real_export( &real, #name ); \
        return call ? call args : fail; \
    }

#define E_NOTFOUND ((HRESULT)0x80070002)

FORWARD( HRESULT, E_NOTFOUND, D3D12GetDebugInterface, (REFIID iid, void **out), (iid, out) )
FORWARD( HRESULT, E_NOTFOUND, D3D12GetInterface, (REFCLSID clsid, REFIID iid, void **out), (clsid, iid, out) )
FORWARD( HRESULT, E_NOTFOUND, D3D12EnableExperimentalFeatures, (UINT count, const IID *iids, void *data, UINT *sizes),
         (count, iids, data, sizes) )
FORWARD( HRESULT, E_NOTFOUND, D3D12CreateRootSignatureDeserializer, (const void *data, SIZE_T size, REFIID iid, void **out),
         (data, size, iid, out) )
FORWARD( HRESULT, E_NOTFOUND, D3D12CreateVersionedRootSignatureDeserializer,
         (const void *data, SIZE_T size, REFIID iid, void **out), (data, size, iid, out) )
FORWARD( HRESULT, E_NOTFOUND, D3D12SerializeRootSignature, (const void *desc, UINT version, void **blob, void **errors),
         (desc, version, blob, errors) )
FORWARD( HRESULT, E_NOTFOUND, D3D12SerializeVersionedRootSignature, (const void *desc, void **blob, void **errors),
         (desc, blob, errors) )
FORWARD( HRESULT, E_NOTFOUND, D3D12CoreCreateLayeredDevice,
         (const void *base, DWORD version, const void *args, REFIID iid, void **out), (base, version, args, iid, out) )
FORWARD( SIZE_T, 0, D3D12CoreGetLayeredDeviceSize, (const void *base, DWORD version), (base, version) )
FORWARD( HRESULT, E_NOTFOUND, D3D12CoreRegisterLayers, (const void *base, DWORD version), (base, version) )
/* Not documented: whole-number arguments only, as far as is known, which these four carry through unchanged. */
FORWARD( UINT64, 0, GetBehaviorValue, (UINT64 a, UINT64 b, UINT64 c, UINT64 d), (a, b, c, d) )

HRESULT WINAPI D3D12CreateDevice( IUnknown *adapter, UINT level, REFIID iid, void **device )
{
    static void *real;

    if (!real_create && !(real_create = real_export( &real, "D3D12CreateDevice" ))) return E_NOTFOUND;
    return my_create( adapter, level, iid, device );
}

BOOL WINAPI DllMainCRTStartup( HINSTANCE module, DWORD reason, void *reserved )
{
    return TRUE;
}
