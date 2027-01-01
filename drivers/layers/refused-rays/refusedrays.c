/* d3d12.dll of ours, in front of D3DMetal's, for The Witcher 3 (launch.py, DLL_LAYERS): with ray tracing on, the game gets
 * past a path tracing shader Metal refuses. What is done and why: refusedrays.m, the Mac half
 * (<folder>/aarch64-unix/refusedrays.so). This half only loads it, before D3DMetal, and hands every export on unchanged.
 * Wine loads this file where the game asks for d3d12.dll (MGT_DLL_LAYERS=d3d12.dll=<folder>, Wine patch mgt/0117).
 * No C runtime; kernel32 only. */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <unknwn.h>

struct text { USHORT length, size; WCHAR *text; };

/* Wine's way to load a Mac library by its path (MemoryWineLoadUnixLibByName, Wine 12): it calls the library's
 * __wine_unix_lib_init. Without it, or without the file, the game runs as it would without this layer. */
static void load_mac_half( const WCHAR *folder )
{
    static const WCHAR prefix[] = L"\\??\\unix", tail[] = L"\\aarch64-unix\\refusedrays.so";
    LONG (WINAPI *query)( HANDLE, const void *, int, void *, SIZE_T, SIZE_T * );
    WCHAR path[2048], *p;
    struct text name;
    UINT64 result[2];

    if (!(query = (void *)GetProcAddress( GetModuleHandleW( L"ntdll.dll" ), "NtQueryVirtualMemory" ))) return;
    if (lstrlenW( folder ) + ARRAYSIZE(prefix) + ARRAYSIZE(tail) > ARRAYSIZE(path)) return;
    lstrcpyW( path, prefix ); lstrcatW( path, folder ); lstrcatW( path, tail );
    for (p = path; *p; p++) if (*p == '/') *p = '\\';
    name.text = path; name.length = lstrlenW( path ) * sizeof(WCHAR); name.size = name.length + sizeof(WCHAR);
    query( GetCurrentProcess(), &name, 1002, result, sizeof(result), NULL );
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
        load_mac_half( eq + 1 );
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

FORWARD( HRESULT, E_NOTFOUND, D3D12CreateDevice, (IUnknown *adapter, UINT level, REFIID iid, void **device),
         (adapter, level, iid, device) )

BOOL WINAPI DllMainCRTStartup( HINSTANCE module, DWORD reason, void *reserved )
{
    return TRUE;
}
