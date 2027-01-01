/* d3d11.dll of ours, in front of D3DMetal's, for two games (launch.py, DLL_LAYERS): the 2026 updates of METRO 2033 Redux and
 * METRO Last Light Redux start without DLSS and FSR instead of ending in a fault.
 *
 * Both draw in Direct3D 11 and make shared textures for a Direct3D 12 device at every start, for DLSS and FSR. D3DMetal has
 * no sharing between the two (D3D11_OPTIONS.ExtendedResourceSharing 0). The game sees that and marks its bridge as failed,
 * but its FSR setup only looks at its own "already done" mark, goes on, and uses the Direct3D 12 device that was never made.
 *
 * The two marks lie side by side. This DLL changes one byte of the running program, never the file: the setup's
 * "cmp byte ptr [done], 0" becomes "cmp dword ptr [done], 0", which sees both marks, so the setup is left out. That change was
 * found by amithm3 (metro2033-redux-nextgen-crossover-fix, MIT); this code is our own.
 *
 * It is done once, when the game makes its Direct3D 11 device, and only if the driver has no sharing. The place is looked for
 * by the instructions around it, with their addresses left open, and must be there exactly once, with both uses of the mark
 * naming the same address. After an update of the game that changes this code nothing is touched.
 *
 * Wine loads this file where the game asks for d3d11.dll (MGT_DLL_LAYERS=d3d11.dll=<folder>, Wine patch mgt/0117). Every
 * export is the driver's, handed through. No C runtime; kernel32 only. */
#define WIN32_LEAN_AND_MEAN
#define COBJMACROS
#include <windows.h>
#include <d3d11_4.h>

/* sub rsp,98h; cmp byte ptr [done],0; mov rbx,rcx; jne end; mov rcx,[..]; lea r8,[rbp-9]; xor eax,eax; mov byte ptr [done],1
 * -1: any value (an address) */
static const short code[] = { 0x48,0x81,0xec,0x98,0,0,0, 0x80,0x3d,-1,-1,-1,-1,0, 0x48,0x8b,0xd9, 0x0f,0x85,-1,-1,-1,-1,
                              0x48,0x8b,0x0d,-1,-1,-1,-1, 0x4c,0x8d,0x45,0xf7, 0x33,0xc0, 0xc6,0x05,-1,-1,-1,-1,1 };
enum { COMPARE = 7, STORE = 36 };                                 /* where the two uses of the mark begin; 7 bytes each */

static LONG offset_at( const BYTE *p ) { return (LONG)(p[0] | p[1] << 8 | p[2] << 16 | (DWORD)p[3] << 24); }

static BOOL is_place( const BYTE *p )
{
    UINT i;
    for (i = 0; i < ARRAYSIZE(code); i++) if (code[i] >= 0 && p[i] != code[i]) return FALSE;
    return COMPARE + offset_at( p + COMPARE + 2 ) == STORE + offset_at( p + STORE + 2 );
}

static const char *leave_out_setup(void)
{
    const BYTE *base = (const BYTE *)GetModuleHandleW( NULL );
    const IMAGE_NT_HEADERS64 *nt = (const IMAGE_NT_HEADERS64 *)(base + ((const IMAGE_DOS_HEADER *)base)->e_lfanew);
    const IMAGE_SECTION_HEADER *section;
    BYTE *place = NULL;
    DWORD protect;
    UINT i, found = 0;

    if (nt->Signature != IMAGE_NT_SIGNATURE || nt->FileHeader.Machine != IMAGE_FILE_MACHINE_AMD64) return "not an x64 program";
    section = (const IMAGE_SECTION_HEADER *)((const BYTE *)&nt->OptionalHeader + nt->FileHeader.SizeOfOptionalHeader);
    for (i = 0; i < nt->FileHeader.NumberOfSections; i++, section++)
    {
        const BYTE *p = base + section->VirtualAddress, *end = p + section->Misc.VirtualSize;
        MEMORY_BASIC_INFORMATION info;
        if (!(section->Characteristics & IMAGE_SCN_MEM_EXECUTE) || section->Misc.VirtualSize < ARRAYSIZE(code)) continue;
        if (!VirtualQuery( p, &info, sizeof(info) ) || info.State != MEM_COMMIT || info.RegionSize < section->Misc.VirtualSize
            || info.Protect & (PAGE_NOACCESS | PAGE_GUARD | PAGE_EXECUTE)) continue;
        for (; p + ARRAYSIZE(code) <= end; p++) if (*p == 0x48 && is_place( p )) { place = (BYTE *)p + COMPARE; found++; }
    }
    if (found != 1) return found ? "its place is there more than once" : "its place is not in this program";
    if (!VirtualProtect( place, 1, PAGE_EXECUTE_READWRITE, &protect )) return "the program's memory cannot be changed";
    *place = 0x83;                                                /* cmp dword ptr [done], 0 */
    VirtualProtect( place, 1, protect, &protect );
    FlushInstructionCache( GetCurrentProcess(), place, 7 );
    return NULL;
}

static void say( const char *text )
{
    DWORD done;
    OutputDebugStringA( text );
    WriteFile( GetStdHandle( STD_ERROR_HANDLE ), text, lstrlenA( text ), &done, NULL );
}

static void check_device( ID3D11Device *device )
{
    static LONG once;
    D3D11_FEATURE_DATA_D3D11_OPTIONS options = {0};
    const char *why;

    if (!device || InterlockedExchange( &once, 1 )) return;
    if (SUCCEEDED(ID3D11Device_CheckFeatureSupport( device, D3D11_FEATURE_D3D11_OPTIONS, &options, sizeof(options) ))
        && options.ExtendedResourceSharing) why = "this driver has the sharing";
    else why = leave_out_setup();
    say( why ? "MGT no-bridge: nothing changed: " : "MGT no-bridge: the game's FSR setup is left out, it needs Direct3D 11 to 12 sharing\n" );
    if (why) { say( why ); say( "\n" ); }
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

/* ---- exports (d3d11.def). The device is looked at once, on its way to the game. ---- */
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
    if (SUCCEEDED(hr)) check_device( device ? *device : own );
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
    if (SUCCEEDED(hr)) check_device( device ? *device : own );
    if (own) ID3D11Device_Release( own );
    return hr;
}

HRESULT WINAPI core_create( void *factory, void *adapter, UINT flags, const void *levels, UINT count, ID3D11Device **device )
{
    HRESULT (WINAPI *call)( void *, void *, UINT, const void *, UINT, ID3D11Device ** ) = real_export( "D3D11CoreCreateDevice" );
    HRESULT hr;

    if (!call) return E_NOTIMPL;                                  /* D3DMetal has none */
    hr = call( factory, adapter, flags, levels, count, device );
    if (SUCCEEDED(hr) && device) check_device( *device );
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
    if (SUCCEEDED(hr) && device) check_device( *device );
    return hr;
}

BOOL WINAPI DllMainCRTStartup( HINSTANCE module, DWORD reason, void *reserved )
{
    return TRUE;
}
