/* d3d11.dll of ours, in front of D3DMetal's, for one game (launch.py, DLL_LAYERS): Begin, End and GetData without a query are
 * ignored.
 *
 * D3DMetal makes no stream output statistics (D3D11_QUERY_SO_STATISTICS, E_NOTIMPL). World War Z does not look at that
 * answer and begins the query it did not get, above Detail Level Low; D3DMetal then reads from address 0x58 and the game
 * ends. MGT DXMT makes none either, but leaves out a Begin or End without a query and answers GetData with E_INVALIDARG, and
 * the game runs with that. This DLL does the same; every other call goes to D3DMetal unchanged.
 *
 * Wine loads this file where the game asks for d3d11.dll (MGT_DLL_LAYERS=d3d11.dll=<folder>, Wine patch mgt/0117). Every
 * export is the driver's, handed through; in the running game's function tables the contexts' Begin, End and GetData are
 * replaced. No file of the driver or the game is changed. No C runtime; kernel32 only. */
#define WIN32_LEAN_AND_MEAN
#define COBJMACROS
#include <windows.h>
#include <d3d11_4.h>
#include <stddef.h>

typedef ID3D11DeviceContextVtbl ctx_t;
typedef typeof( ((ctx_t *)0)->Begin ) begin_t;
typedef typeof( ((ctx_t *)0)->End ) end_t;
typedef typeof( ((ctx_t *)0)->GetData ) data_t;

/* one record per function table, so tables with different functions are fine */
static struct table { void **entries; begin_t begin; end_t end; data_t data; } tables[32];
static volatile LONG table_count;
static SRWLOCK lock = SRWLOCK_INIT;

static struct table *table_of( void *object )
{
    void **entries = *(void ***)object;
    LONG i, count = table_count;
    for (i = 0; i < count; i++) if (tables[i].entries == entries) return &tables[i];
    return &tables[0];                                            /* a table copied from one of ours */
}

static void WINAPI my_begin( ID3D11DeviceContext *context, ID3D11Asynchronous *query )
{
    if (query) table_of( context )->begin( context, query );
}

static void WINAPI my_end( ID3D11DeviceContext *context, ID3D11Asynchronous *query )
{
    if (query) table_of( context )->end( context, query );
}

static HRESULT WINAPI my_data( ID3D11DeviceContext *context, ID3D11Asynchronous *query, void *data, UINT size, UINT flags )
{
    return query ? table_of( context )->data( context, query, data, size, flags ) : E_INVALIDARG;
}

static void replace( void **slot, void *ours )
{
    DWORD protect;
    if (!VirtualProtect( slot, sizeof(void *), PAGE_READWRITE, &protect )) return;
    InterlockedExchangePointer( slot, ours );
    VirtualProtect( slot, sizeof(void *), protect, &protect );
}

static void prepare_context( IUnknown *context )
{
    static const GUID *all[] = { &IID_ID3D11DeviceContext, &IID_ID3D11DeviceContext1, &IID_ID3D11DeviceContext2,
                                 &IID_ID3D11DeviceContext3, &IID_ID3D11DeviceContext4 };
    ID3D11DeviceContext *one;
    UINT i;

    if (!context) return;
    AcquireSRWLockExclusive( &lock );
    for (i = 0; i < ARRAYSIZE(all); i++)
    {
        ctx_t *entries;
        LONG n;
        if (FAILED(IUnknown_QueryInterface( context, all[i], (void **)&one ))) continue;
        entries = *(ctx_t **)one;
        for (n = 0; n < table_count && tables[n].entries != (void **)entries; n++) ;
        if (n == table_count && n < ARRAYSIZE(tables) && entries->Begin != my_begin)
        {
            tables[n].entries = (void **)entries;
            tables[n].begin = entries->Begin;
            tables[n].end = entries->End;
            tables[n].data = entries->GetData;
            InterlockedIncrement( &table_count );
            replace( (void **)&entries->Begin, my_begin );
            replace( (void **)&entries->End, my_end );
            replace( (void **)&entries->GetData, my_data );
        }
        ID3D11DeviceContext_Release( one );
    }
    ReleaseSRWLockExclusive( &lock );
}

/* The immediate context and one deferred context: a driver has one function table for each kind. */
static void prepare_device( IUnknown *device )
{
    ID3D11DeviceContext *context = NULL;
    ID3D11Device *first;

    if (!device || FAILED(IUnknown_QueryInterface( device, &IID_ID3D11Device, (void **)&first ))) return;
    ID3D11Device_GetImmediateContext( first, &context );
    prepare_context( (IUnknown *)context );
    if (context) ID3D11DeviceContext_Release( context );
    context = NULL;
    if (SUCCEEDED(ID3D11Device_CreateDeferredContext( first, 0, &context )) && context)
    {
        prepare_context( (IUnknown *)context );
        ID3D11DeviceContext_Release( context );
    }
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
