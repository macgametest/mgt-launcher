/* d3d11.dll of ours, in front of the graphics driver's, for one game (launch.py, DLL_LAYERS): "equal" depth checks
 * become "greater or equal", with a tiny offset.
 *
 * Some games draw a model's depth first and then its colour where the depth is equal. When the two passes round a
 * position differently, pixels are left out: light specks on the characters (God of War, 2018, on MGT DXMT and D3DMetal).
 * The idea, GREATER_EQUAL in place of EQUAL kept beside the game's own state, is from todaymare/gow-crossover-depth-fix
 * (MIT); this code is our own. Only for games whose larger depth is the nearer one.
 *
 * What is drawn with the looser check is also moved OFFSET of the depth buffer's smallest steps nearer, so that a second
 * pass that came out a hair farther is drawn too: while one of our depth states is set, the
 * rasterizer state is a copy of the game's with that offset. What is set is always asked from the context itself, so
 * nothing has to be followed through ClearState, command lists and the like. What is clearly nearer than the first pass
 * is drawn too; that is the price.
 *
 * Wine loads this file where the game asks for d3d11.dll (MGT_DLL_LAYERS=d3d11.dll=<folder>, Wine patch mgt/0117). Every
 * export is the driver's, handed through; in the running game's function tables the device's CreateDepthStencilState and
 * CreateDeferredContext*, and the contexts' setting and getting of the depth and the rasterizer state are replaced. No
 * file of the driver or the game is changed, and no shader. No C runtime; kernel32 only. */
#define WIN32_LEAN_AND_MEAN
#define COBJMACROS
#include <windows.h>
#include <d3d11_4.h>
#include <stddef.h>

typedef ID3D11DeviceVtbl dev_t;
typedef ID3D11DeviceContextVtbl ctx_t;

/* on the game's state: ours in its place (an interface); on ours: the game's (a plain pointer, NULL for the default state;
 * the game's state is kept for good, so it stays valid: a game has some tens of them, and drivers give one object for one description) */
static const GUID variant_key = {0x6d677467,0x6f77,0x4465,{0x70,0x74,0x68,0x20,0x32,0x30,0x31,0x38}};
static const GUID origin_key = {0x6d677467,0x6f77,0x4465,{0x70,0x74,0x68,0x20,0x32,0x30,0x31,0x39}};
static SRWLOCK lock = SRWLOCK_INIT;
#define OFFSET 2

/* ---- the functions behind ours: one record per function table, so tables with different functions are fine ---- */
enum { CREATE_DEPTH, DEFERRED, DEFERRED1, DEFERRED2, DEFERRED3, SET_DEPTH, GET_DEPTH, SET_RASTER, GET_RASTER, KINDS };
struct table { void **entries; void *real[KINDS]; };
static struct table tables[64];
static volatile LONG table_count;

static void *real_of( void *object, int kind )
{
    void **entries = *(void ***)object;
    LONG i, count = table_count;
    for (i = 0; i < count; i++) if (tables[i].entries == entries && tables[i].real[kind]) return tables[i].real[kind];
    /* an object whose table was copied from one of ours: the first function of the kind */
    for (i = 0; i < count; i++) if (tables[i].real[kind]) return tables[i].real[kind];
    return NULL;
}

static BOOL replace( struct table *t, int kind, SIZE_T offset, void *ours )
{
    void **slot = (void **)((BYTE *)t->entries + offset);
    DWORD protect;

    if (*slot == ours) return TRUE;
    if (!VirtualProtect( slot, sizeof(void *), PAGE_READWRITE, &protect )) return FALSE;
    t->real[kind] = *slot;
    MemoryBarrier();
    InterlockedExchangePointer( slot, ours );
    VirtualProtect( slot, sizeof(void *), protect, &protect );
    return TRUE;
}

/* ---- ours ---- */
static HRESULT WINAPI my_create_depth( ID3D11Device *device, const D3D11_DEPTH_STENCIL_DESC *desc, ID3D11DepthStencilState **out )
{
    typeof( ((dev_t *)0)->CreateDepthStencilState ) call = real_of( device, CREATE_DEPTH );
    HRESULT hr = call( device, desc, out );
    ID3D11DepthStencilState *variant = NULL;
    D3D11_DEPTH_STENCIL_DESC changed;
    UINT size = sizeof(variant), i;

    if (hr != S_OK || !out || !*out || !desc || !desc->DepthEnable || desc->DepthFunc != D3D11_COMPARISON_EQUAL) return hr;
    if (SUCCEEDED(ID3D11DepthStencilState_GetPrivateData( *out, &variant_key, &size, &variant )) && variant)
    {
        ID3D11DepthStencilState_Release( variant );               /* the driver gave a state it had made before */
        return hr;
    }
    for (i = 0; i < sizeof(changed); i++) ((volatile BYTE *)&changed)[i] = ((const BYTE *)desc)[i];   /* no memcpy: no C runtime */
    changed.DepthFunc = D3D11_COMPARISON_GREATER_EQUAL;
    variant = NULL;
    if (SUCCEEDED(call( device, &changed, &variant )) && variant)
    {
        HRESULT kept = ID3D11DepthStencilState_SetPrivateData( variant, &origin_key, sizeof(*out), out );
        if (SUCCEEDED(kept)) kept = ID3D11DepthStencilState_SetPrivateDataInterface( *out, &variant_key, (IUnknown *)variant );
        if (SUCCEEDED(kept)) ID3D11DepthStencilState_AddRef( *out );
        ID3D11DepthStencilState_Release( variant );
    }
    return hr;                                                    /* the game's own state is made in any case */
}

/* the game's state behind one of ours; FALSE: it is not ours */
static BOOL origin_of( void *state, void **origin )
{
    UINT size = sizeof(*origin);
    *origin = NULL;
    return state && ID3D11DeviceChild_GetPrivateData( (ID3D11DeviceChild *)state, &origin_key, &size, origin ) == S_OK && size == sizeof(*origin);
}

/* The game's rasterizer state with the offset, a reference for the caller; NULL: none could be made. */
static ID3D11RasterizerState *with_offset( ID3D11DeviceContext *context, ID3D11RasterizerState *state )
{
    static ID3D11RasterizerState *default_variant;                /* for the default state, NULL */
    static ID3D11Device *default_device;
    ID3D11RasterizerState *variant = NULL;
    ID3D11Device *device = NULL;
    D3D11_RASTERIZER_DESC desc = { D3D11_FILL_SOLID, D3D11_CULL_BACK, FALSE, 0, 0.0f, 0.0f, TRUE, FALSE, FALSE, FALSE };
    UINT size = sizeof(variant);

    if (state && SUCCEEDED(ID3D11RasterizerState_GetPrivateData( state, &variant_key, &size, &variant )) && variant) return variant;
    variant = NULL;
    ID3D11DeviceContext_GetDevice( context, &device );
    if (!device) return NULL;
    AcquireSRWLockExclusive( &lock );
    if (!state && default_variant && default_device == device)
    {
        variant = default_variant;
        ID3D11RasterizerState_AddRef( variant );
    }
    else
    {
        if (state) ID3D11RasterizerState_GetDesc( state, &desc );
        desc.DepthBias += OFFSET;
        if (FAILED(ID3D11Device_CreateRasterizerState( device, &desc, &variant ))) variant = NULL;
        else if (FAILED(ID3D11RasterizerState_SetPrivateData( variant, &origin_key, sizeof(state), &state )))
        {
            ID3D11RasterizerState_Release( variant );
            variant = NULL;
        }
        else if (state)
        {
            if (SUCCEEDED(ID3D11RasterizerState_SetPrivateDataInterface( state, &variant_key, (IUnknown *)variant ))) ID3D11RasterizerState_AddRef( state );
        }
        else
        {
            default_variant = variant;                            /* kept for good */
            default_device = device;
            ID3D11RasterizerState_AddRef( variant );
        }
    }
    ReleaseSRWLockExclusive( &lock );
    ID3D11Device_Release( device );
    return variant;
}

static void WINAPI my_set_depth( ID3D11DeviceContext *context, ID3D11DepthStencilState *state, UINT ref )
{
    typeof( ((ctx_t *)0)->OMSetDepthStencilState ) call = real_of( context, SET_DEPTH );
    typeof( ((ctx_t *)0)->RSGetState ) get_raster = real_of( context, GET_RASTER );
    typeof( ((ctx_t *)0)->RSSetState ) set_raster = real_of( context, SET_RASTER );
    ID3D11DepthStencilState *variant = NULL;
    ID3D11RasterizerState *set = NULL, *wanted = NULL;
    void *origin;
    UINT size = sizeof(variant);
    BOOL ours;

    if (state && FAILED(ID3D11DepthStencilState_GetPrivateData( state, &variant_key, &size, &variant ))) variant = NULL;
    call( context, variant ? variant : state, ref );

    /* the rasterizer state that belongs to it: with the offset under ours, the game's under any other */
    get_raster( context, &set );
    ours = origin_of( set, &origin );
    if (variant) { if (!ours && (wanted = with_offset( context, set ))) set_raster( context, wanted ); }
    else if (ours) set_raster( context, origin );
    if (wanted) ID3D11RasterizerState_Release( wanted );
    if (set) ID3D11RasterizerState_Release( set );
    if (variant) ID3D11DepthStencilState_Release( variant );
}

static void WINAPI my_set_raster( ID3D11DeviceContext *context, ID3D11RasterizerState *state )
{
    typeof( ((ctx_t *)0)->RSSetState ) call = real_of( context, SET_RASTER );
    typeof( ((ctx_t *)0)->OMGetDepthStencilState ) get_depth = real_of( context, GET_DEPTH );
    ID3D11DepthStencilState *depth = NULL;
    ID3D11RasterizerState *wanted = NULL;
    void *origin;
    UINT ref;

    get_depth( context, &depth, &ref );
    if (origin_of( depth, &origin )) wanted = with_offset( context, state );
    if (depth) ID3D11DepthStencilState_Release( depth );
    call( context, wanted ? wanted : state );
    if (wanted) ID3D11RasterizerState_Release( wanted );
}

/* A game that asks what is set gets its own state. */
static void WINAPI my_get_depth( ID3D11DeviceContext *context, ID3D11DepthStencilState **state, UINT *ref )
{
    typeof( ((ctx_t *)0)->OMGetDepthStencilState ) call = real_of( context, GET_DEPTH );
    void *origin;

    call( context, state, ref );
    if (!state || !origin_of( *state, &origin )) return;
    ID3D11DepthStencilState_Release( *state );
    *state = origin;
    ID3D11DepthStencilState_AddRef( *state );
}

static void WINAPI my_get_raster( ID3D11DeviceContext *context, ID3D11RasterizerState **state )
{
    typeof( ((ctx_t *)0)->RSGetState ) call = real_of( context, GET_RASTER );
    void *origin;

    call( context, state );
    if (!state || !origin_of( *state, &origin )) return;
    ID3D11RasterizerState_Release( *state );
    *state = origin;
    if (*state) ID3D11RasterizerState_AddRef( *state );
}

static void prepare_context( IUnknown *context )
{
    static const GUID *all[] = { &IID_ID3D11DeviceContext, &IID_ID3D11DeviceContext1, &IID_ID3D11DeviceContext2,
                                 &IID_ID3D11DeviceContext3, &IID_ID3D11DeviceContext4 };
    IUnknown *one;
    UINT i;

    if (!context) return;
    AcquireSRWLockExclusive( &lock );
    for (i = 0; i < ARRAYSIZE(all); i++)
    {
        void **entries;
        LONG n;
        if (FAILED(IUnknown_QueryInterface( context, all[i], (void **)&one ))) continue;
        entries = *(void ***)one;
        for (n = 0; n < table_count && tables[n].entries != entries; n++) ;
        if (n == table_count && n < ARRAYSIZE(tables))
        {
            tables[n].entries = entries;
            tables[n].real[SET_DEPTH] = ((ctx_t *)entries)->OMSetDepthStencilState;   /* all four first: each of ours uses the others */
            tables[n].real[GET_DEPTH] = ((ctx_t *)entries)->OMGetDepthStencilState;
            tables[n].real[SET_RASTER] = ((ctx_t *)entries)->RSSetState;
            tables[n].real[GET_RASTER] = ((ctx_t *)entries)->RSGetState;
            MemoryBarrier();
            InterlockedIncrement( &table_count );
            replace( &tables[n], SET_DEPTH, offsetof( ctx_t, OMSetDepthStencilState ), my_set_depth );
            replace( &tables[n], GET_DEPTH, offsetof( ctx_t, OMGetDepthStencilState ), my_get_depth );
            replace( &tables[n], SET_RASTER, offsetof( ctx_t, RSSetState ), my_set_raster );
            replace( &tables[n], GET_RASTER, offsetof( ctx_t, RSGetState ), my_get_raster );
        }
        IUnknown_Release( one );
    }
    ReleaseSRWLockExclusive( &lock );
}

#define DEFERRED_CONTEXT( name, kind, device_type, context_type, member ) \
static HRESULT WINAPI name( device_type *device, UINT flags, context_type **out ) \
{ \
    typeof( ((device_type##Vtbl *)0)->member ) call = real_of( device, kind ); \
    HRESULT hr = call( device, flags, out ); \
    if (SUCCEEDED(hr) && out) prepare_context( (IUnknown *)*out ); \
    return hr; \
}
DEFERRED_CONTEXT( my_deferred, DEFERRED, ID3D11Device, ID3D11DeviceContext, CreateDeferredContext )
DEFERRED_CONTEXT( my_deferred1, DEFERRED1, ID3D11Device1, ID3D11DeviceContext1, CreateDeferredContext1 )
DEFERRED_CONTEXT( my_deferred2, DEFERRED2, ID3D11Device2, ID3D11DeviceContext2, CreateDeferredContext2 )
DEFERRED_CONTEXT( my_deferred3, DEFERRED3, ID3D11Device3, ID3D11DeviceContext3, CreateDeferredContext3 )

static void prepare_device( IUnknown *device )
{
    static const GUID *all[] = { &IID_ID3D11Device, &IID_ID3D11Device1, &IID_ID3D11Device2, &IID_ID3D11Device3,
                                 &IID_ID3D11Device4, &IID_ID3D11Device5 };
    ID3D11DeviceContext *context = NULL;
    ID3D11Device *first;
    IUnknown *one;
    UINT i;

    if (!device) return;
    AcquireSRWLockExclusive( &lock );
    for (i = 0; i < ARRAYSIZE(all); i++)
    {
        void **entries;
        LONG n;
        if (FAILED(IUnknown_QueryInterface( device, all[i], (void **)&one ))) continue;
        entries = *(void ***)one;
        for (n = 0; n < table_count && tables[n].entries != entries; n++) ;
        if (n < ARRAYSIZE(tables))
        {
            if (n == table_count) { tables[n].entries = entries; MemoryBarrier(); InterlockedIncrement( &table_count ); }
            replace( &tables[n], DEFERRED, offsetof( dev_t, CreateDeferredContext ), my_deferred );
            if (i >= 1) replace( &tables[n], DEFERRED1, offsetof( ID3D11Device1Vtbl, CreateDeferredContext1 ), my_deferred1 );
            if (i >= 2) replace( &tables[n], DEFERRED2, offsetof( ID3D11Device2Vtbl, CreateDeferredContext2 ), my_deferred2 );
            if (i >= 3) replace( &tables[n], DEFERRED3, offsetof( ID3D11Device3Vtbl, CreateDeferredContext3 ), my_deferred3 );
            replace( &tables[n], CREATE_DEPTH, offsetof( dev_t, CreateDepthStencilState ), my_create_depth );
        }
        IUnknown_Release( one );
    }
    ReleaseSRWLockExclusive( &lock );
    if (FAILED(IUnknown_QueryInterface( device, &IID_ID3D11Device, (void **)&first ))) return;
    ID3D11Device_GetImmediateContext( first, &context );
    prepare_context( (IUnknown *)context );
    if (context) ID3D11DeviceContext_Release( context );
    ID3D11Device_Release( first );
}

/* ---- the driver's own d3d11.dll: this DLL's own file by its full path is answered with the DLL it stands in front of ---- */
static HMODULE real_module( void )
{
    static const WCHAR prefix[] = L"\\\\?\\unix", tail[] = L"\\aarch64-windows\\d3d11.dll";
    static HMODULE module;
    WCHAR value[2048], path[2048], *entry, *next, *eq, *p;
    HMODULE loaded;
    DWORD len;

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
        if (lstrcmpiW( entry, L"d3d11.dll" )) continue;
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

static void *real_export( const char *name )
{
    HMODULE module = real_module();
    return module ? (void *)GetProcAddress( module, name ) : NULL;
}

/* ---- exports (d3d11.def). The game may leave out the device and the context; ours are asked for, for the tables. ---- */
HRESULT WINAPI create_and_swapchain( void *adapter, UINT type, HMODULE software, UINT flags, const void *levels, UINT count, UINT sdk,
                                     const void *desc, void **swapchain, ID3D11Device **device, UINT *level, ID3D11DeviceContext **context )
{
    HRESULT (WINAPI *call)( void *, UINT, HMODULE, UINT, const void *, UINT, UINT, const void *, void **, ID3D11Device **, UINT *,
                            ID3D11DeviceContext ** ) = real_export( "D3D11CreateDeviceAndSwapChain" );
    ID3D11Device *own = NULL;
    HRESULT hr;

    if (!call) return E_FAIL;
    if (device) *device = NULL;
    if (!device && !context && !swapchain) return call( adapter, type, software, flags, levels, count, sdk, desc, NULL, NULL, level, NULL );
    hr = call( adapter, type, software, flags, levels, count, sdk, desc, swapchain, device ? device : &own, level, context );
    if (SUCCEEDED(hr)) prepare_device( (IUnknown *)(device ? *device : own) );
    if (own) ID3D11Device_Release( own );
    return hr;
}

HRESULT WINAPI create( void *adapter, UINT type, HMODULE software, UINT flags, const void *levels, UINT count, UINT sdk,
                       ID3D11Device **device, UINT *level, ID3D11DeviceContext **context )
{
    HRESULT (WINAPI *call)( void *, UINT, HMODULE, UINT, const void *, UINT, UINT, ID3D11Device **, UINT *, ID3D11DeviceContext ** )
        = real_export( "D3D11CreateDevice" );
    ID3D11Device *own = NULL;
    HRESULT hr;

    if (!call) return E_FAIL;
    if (device) *device = NULL;
    if (!device && !context) return call( adapter, type, software, flags, levels, count, sdk, NULL, level, NULL );
    hr = call( adapter, type, software, flags, levels, count, sdk, device ? device : &own, level, context );
    if (SUCCEEDED(hr)) prepare_device( (IUnknown *)(device ? *device : own) );
    if (own) ID3D11Device_Release( own );
    return hr;
}

HRESULT WINAPI core_create( void *factory, void *adapter, UINT flags, const void *levels, UINT count, ID3D11Device **device )
{
    HRESULT (WINAPI *call)( void *, void *, UINT, const void *, UINT, ID3D11Device ** ) = real_export( "D3D11CoreCreateDevice" );
    HRESULT hr;

    if (!call) return E_NOTIMPL;                                  /* D3DMetal has none */
    hr = call( factory, adapter, flags, levels, count, device );
    if (SUCCEEDED(hr) && device) prepare_device( (IUnknown *)*device );
    return hr;
}

HRESULT WINAPI on12_create( IUnknown *device12, UINT flags, const void *levels, UINT count, IUnknown *const *queues, UINT queue_count,
                            UINT mask, ID3D11Device **device, ID3D11DeviceContext **context, UINT *level )
{
    HRESULT (WINAPI *call)( IUnknown *, UINT, const void *, UINT, IUnknown *const *, UINT, UINT, ID3D11Device **, ID3D11DeviceContext **, UINT * )
        = real_export( "D3D11On12CreateDevice" );
    HRESULT hr;

    if (!call) return E_NOTIMPL;
    hr = call( device12, flags, levels, count, queues, queue_count, mask, device, context, level );
    if (SUCCEEDED(hr) && device) prepare_device( (IUnknown *)*device );
    return hr;
}

BOOL WINAPI DllMainCRTStartup( HINSTANCE module, DWORD reason, void *reserved )
{
    return TRUE;
}
