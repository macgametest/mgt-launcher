/* dxgi.dll of ours, in front of D3DMetal's, for the games that need it (launch.py, DLL_LAYERS): a game's window stays visible when it
 * leaves exclusive full screen (Assassin's Creed Mirage: it was gone after Cmd-Tab, and only Stop helped).
 *
 * D3DMetal's DXGI keeps a window's style when it goes full screen and puts it back when it leaves. A game that goes full screen
 * before its window was first shown has a style without WS_VISIBLE there. Minimised on Cmd-Tab and then taken out of full screen,
 * its window is minimised and hidden: macOS has no window for it, so neither Cmd-Tab nor the Dock brings it back.
 *
 * D3DMetal sets the style in its Mac half, so this DLL looks at the call that makes it: a window that is visible before
 * SetFullscreenState(FALSE) and not after it gets WS_VISIBLE back. A window the game hid before that call is left as D3DMetal
 * leaves it.
 *
 * Wine loads this file where the game asks for dxgi.dll (MGT_DLL_LAYERS=dxgi.dll=<folder>, Wine patch mgt/0117). Every export is
 * the driver's, handed through; in the running game's function tables the factories' CreateSwapChain and CreateSwapChainForHwnd
 * and the swap chains' SetFullscreenState are replaced (a swap chain made by D3D11CreateDeviceAndSwapChain is covered only once
 * the game made one through a factory too). No file of the driver or the game is changed. No C runtime; kernel32 and user32 only. */
#define WIN32_LEAN_AND_MEAN
#define COBJMACROS
#include <windows.h>
#include <dxgi1_6.h>

typedef typeof( ((IDXGISwapChainVtbl *)0)->SetFullscreenState ) full_t;
typedef typeof( ((IDXGIFactory2Vtbl *)0)->CreateSwapChain ) chain_t;
typedef typeof( ((IDXGIFactory2Vtbl *)0)->CreateSwapChainForHwnd ) window_t;

/* one record per function table, so tables with different functions are fine */
static struct table { void **entries; full_t full; chain_t chain; window_t window; } tables[32];
static volatile LONG table_count;
static SRWLOCK lock = SRWLOCK_INIT;

static struct table *table_of( void *object )
{
    void **entries = *(void ***)object;
    LONG i, count = table_count;
    for (i = 0; i < count; i++) if (tables[i].entries == entries) return &tables[i];
    return NULL;
}

static void say( const char *text )
{
    DWORD done;
    OutputDebugStringA( text );
    WriteFile( GetStdHandle( STD_ERROR_HANDLE ), text, lstrlenA( text ), &done, NULL );
}

static void replace( void **slot, void *ours )
{
    DWORD protect;
    if (!VirtualProtect( slot, sizeof(void *), PAGE_READWRITE, &protect )) return;
    InterlockedExchangePointer( slot, ours );
    VirtualProtect( slot, sizeof(void *), protect, &protect );
}

static HRESULT WINAPI my_full( IDXGISwapChain *chain, BOOL full, IDXGIOutput *output )
{
    struct table *table = table_of( chain );
    DXGI_SWAP_CHAIN_DESC desc;
    HWND window = NULL;
    HRESULT hr;

    if (!table) return E_FAIL;
    if (!full && SUCCEEDED(IDXGISwapChain_GetDesc( chain, &desc )) && (GetWindowLongPtrW( desc.OutputWindow, GWL_STYLE ) & WS_VISIBLE))
        window = desc.OutputWindow;
    hr = table->full( chain, full, output );
    if (window)
    {
        LONG_PTR style = GetWindowLongPtrW( window, GWL_STYLE );
        if (style && !(style & WS_VISIBLE))
        {
            static LONG once;
            SetWindowLongPtrW( window, GWL_STYLE, style | WS_VISIBLE );
            if (!InterlockedExchange( &once, 1 )) say( "MGT keep-visible: the game's window stays visible as it leaves full screen\n" );
        }
    }
    return hr;
}

/* A new record for this function table, or NULL if it has one (or there is no room). Under the lock; the caller counts it. */
static struct table *new_table( void **entries )
{
    LONG n;
    for (n = 0; n < table_count; n++) if (tables[n].entries == entries) return NULL;
    if (n == ARRAYSIZE(tables)) return NULL;
    tables[n].entries = entries;
    return &tables[n];
}

static void prepare_chain( IUnknown *chain )
{
    static const GUID *all[] = { &IID_IDXGISwapChain, &IID_IDXGISwapChain1, &IID_IDXGISwapChain2, &IID_IDXGISwapChain3, &IID_IDXGISwapChain4 };
    IDXGISwapChain *one;
    struct table *table;
    UINT i;

    if (!chain) return;
    AcquireSRWLockExclusive( &lock );
    for (i = 0; i < ARRAYSIZE(all); i++)
    {
        if (FAILED(IUnknown_QueryInterface( chain, all[i], (void **)&one ))) continue;
        if ((table = new_table( *(void ***)one )))
        {
            table->full = one->lpVtbl->SetFullscreenState;
            InterlockedIncrement( &table_count );
            replace( (void **)&one->lpVtbl->SetFullscreenState, my_full );
        }
        IDXGISwapChain_Release( one );
    }
    ReleaseSRWLockExclusive( &lock );
}

static HRESULT WINAPI my_chain( IDXGIFactory2 *factory, IUnknown *device, DXGI_SWAP_CHAIN_DESC *desc, IDXGISwapChain **chain )
{
    struct table *table = table_of( factory );
    HRESULT hr = table ? table->chain( factory, device, desc, chain ) : E_FAIL;
    if (SUCCEEDED(hr) && chain) prepare_chain( (IUnknown *)*chain );
    return hr;
}

static HRESULT WINAPI my_window( IDXGIFactory2 *factory, IUnknown *device, HWND window, const DXGI_SWAP_CHAIN_DESC1 *desc,
                                 const DXGI_SWAP_CHAIN_FULLSCREEN_DESC *full, IDXGIOutput *output, IDXGISwapChain1 **chain )
{
    struct table *table = table_of( factory );
    HRESULT hr = table && table->window ? table->window( factory, device, window, desc, full, output, chain ) : E_FAIL;
    if (SUCCEEDED(hr) && chain) prepare_chain( (IUnknown *)*chain );
    return hr;
}

static HRESULT prepare_factory( HRESULT hr, void **out )
{
    static const GUID *all[] = { &IID_IDXGIFactory2, &IID_IDXGIFactory3, &IID_IDXGIFactory4, &IID_IDXGIFactory5, &IID_IDXGIFactory6,
                                 &IID_IDXGIFactory7, &IID_IDXGIFactory, &IID_IDXGIFactory1 };   /* the last two have no CreateSwapChainForHwnd */
    IDXGIFactory2 *one;
    struct table *table;
    UINT i;

    if (FAILED(hr) || !out || !*out) return hr;
    AcquireSRWLockExclusive( &lock );
    for (i = 0; i < ARRAYSIZE(all); i++)
    {
        if (FAILED(IUnknown_QueryInterface( (IUnknown *)*out, all[i], (void **)&one ))) continue;
        if ((table = new_table( *(void ***)one )))
        {
            table->chain = one->lpVtbl->CreateSwapChain;
            table->window = i < 6 ? one->lpVtbl->CreateSwapChainForHwnd : NULL;
            InterlockedIncrement( &table_count );
            replace( (void **)&one->lpVtbl->CreateSwapChain, my_chain );
            if (i < 6) replace( (void **)&one->lpVtbl->CreateSwapChainForHwnd, my_window );
        }
        IDXGIFactory2_Release( one );
    }
    ReleaseSRWLockExclusive( &lock );
    return hr;
}

/* ---- the driver's own dxgi.dll: this DLL's own file by its full path is answered with the DLL it stands in front of ---- */
static HMODULE real_module( void )
{
    static const WCHAR prefix[] = L"\\\\?\\unix", tail[] = L"\\aarch64-windows\\dxgi.dll";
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
        if (lstrcmpiW( entry, L"dxgi.dll" )) continue;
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

/* ---- exports (dxgi.def), all handed through ---- */
HRESULT WINAPI factory( const IID *iid, void **out )
{
    HRESULT (WINAPI *call)( const IID *, void ** ) = real_export( "CreateDXGIFactory" );
    return call ? prepare_factory( call( iid, out ), out ) : E_FAIL;
}

HRESULT WINAPI factory1( const IID *iid, void **out )
{
    HRESULT (WINAPI *call)( const IID *, void ** ) = real_export( "CreateDXGIFactory1" );
    return call ? prepare_factory( call( iid, out ), out ) : E_FAIL;
}

HRESULT WINAPI factory2( UINT flags, const IID *iid, void **out )
{
    HRESULT (WINAPI *call)( UINT, const IID *, void ** ) = real_export( "CreateDXGIFactory2" );
    return call ? prepare_factory( call( flags, iid, out ), out ) : E_FAIL;
}

HRESULT WINAPI d3d10_device( HMODULE d3d10, void *with, void *adapter, UINT flags, const void *levels, UINT count, void **device )
{
    HRESULT (WINAPI *call)( HMODULE, void *, void *, UINT, const void *, UINT, void ** ) = real_export( "DXGID3D10CreateDevice" );
    return call ? call( d3d10, with, adapter, flags, levels, count, device ) : E_FAIL;
}

HRESULT WINAPI d3d10_layers( const void *layers, UINT count )
{
    HRESULT (WINAPI *call)( const void *, UINT ) = real_export( "DXGID3D10RegisterLayers" );
    return call ? call( layers, count ) : E_FAIL;
}

HRESULT WINAPI debug_interface( UINT flags, const IID *iid, void **out )
{
    HRESULT (WINAPI *call)( UINT, const IID *, void ** ) = real_export( "DXGIGetDebugInterface1" );
    return call ? call( flags, iid, out ) : E_NOINTERFACE;
}

HRESULT WINAPI removal_support( void )
{
    HRESULT (WINAPI *call)( void ) = real_export( "DXGIDeclareAdapterRemovalSupport" );
    return call ? call() : E_FAIL;
}

BOOL WINAPI DllMainCRTStartup( HINSTANCE module, DWORD reason, void *reserved )
{
    return TRUE;
}
