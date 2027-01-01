/* nvapi64.dll of ours, in front of D3DMetal's (launch.py, DLL_LAYERS): the core count of the NVIDIA card the game is shown.
 *
 * With an NVIDIA card shown, D3DMetal's NVAPI gives the card's name, number and clock, but the Mac's own GPU core count (16 on an
 * M5 Pro) where NVIDIA's gives the card's CUDA cores (9728 on an RTX 4080). A game that rates the PC by cores and clock takes it
 * for a card far below its minimum: Age of Empires IV scores -185, chooses Low at 1280x720 with half the resolution scale, and
 * warns that the PC does not meet the minimum for anything higher.
 *
 * NvAPI_GPU_GetGpuCoreCount answers with the number NVIDIA publishes for the card whose PCI number D3DMetal reports; a card that
 * is not in the list keeps D3DMetal's answer. Every other function is the driver's, handed through. No C runtime, kernel32 only. */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>

enum { GET_CORE_COUNT = 0xc7026a87, GET_PCI_IDENTIFIERS = 0x2ddfb66e };
typedef void *(__cdecl *query_t)( unsigned int );
typedef int (__cdecl *count_t)( void *gpu, unsigned int *count );
typedef int (__cdecl *pci_t)( void *gpu, unsigned int *device, unsigned int *subsystem, unsigned int *revision, unsigned int *ext );

/* The NVIDIA cards of app/resources/WindowsPCs/cards.json; the numbers are from NVIDIA's comparison page (GTX 10: Wikipedia). */
static const struct { unsigned short device; unsigned int cores; } cards[] =
{
    { 0x2684, 16384 }, /* GeForce RTX 4090 */
    { 0x2704,  9728 }, /* GeForce RTX 4080 */
    { 0x2786,  5888 }, /* GeForce RTX 4070 */
    { 0x2882,  3072 }, /* GeForce RTX 4060 */
    { 0x2204, 10496 }, /* GeForce RTX 3090 */
    { 0x2206,  8704 }, /* GeForce RTX 3080 */
    { 0x2484,  5888 }, /* GeForce RTX 3070 */
    { 0x2544,  3584 }, /* GeForce RTX 3060 */
    { 0x1e87,  2944 }, /* GeForce RTX 2080 */
    { 0x1f07,  2304 }, /* GeForce RTX 2070 */
    { 0x1f08,  1920 }, /* GeForce RTX 2060 */
    { 0x2182,  1536 }, /* GeForce GTX 1660 Ti */
    { 0x1b80,  2560 }, /* GeForce GTX 1080 */
    { 0x1b81,  1920 }, /* GeForce GTX 1070 */
    { 0x1c03,  1280 }, /* GeForce GTX 1060 6GB */
};

/* this DLL's own file by its full path is answered with the DLL it stands in front of (Wine patch mgt/0117) */
static HMODULE real_module( void )
{
    static const WCHAR prefix[] = L"\\\\?\\unix", tail[] = L"\\aarch64-windows\\nvapi64.dll";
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
        if (lstrcmpiW( entry, L"nvapi64.dll" )) continue;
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

static void *real_query( unsigned int id )
{
    HMODULE module = real_module();
    query_t query = module ? (query_t)GetProcAddress( module, "nvapi_QueryInterface" ) : NULL;
    return query ? query( id ) : NULL;
}

static int __cdecl core_count( void *gpu, unsigned int *count )
{
    count_t real = (count_t)real_query( GET_CORE_COUNT );
    pci_t pci = (pci_t)real_query( GET_PCI_IDENTIFIERS );
    unsigned int device = 0, subsystem, revision, ext, i;
    int status = real ? real( gpu, count ) : -3 /* NVAPI_NO_IMPLEMENTATION */;

    if (status || !count || !pci || pci( gpu, &device, &subsystem, &revision, &ext )) return status;
    if ((device & 0xffff) != 0x10de) return status;
    for (i = 0; i < ARRAYSIZE(cards); i++) if (cards[i].device == device >> 16) *count = cards[i].cores;
    return status;
}

void *__cdecl query_interface( unsigned int id )
{
    void *function = real_query( id );
    return function && id == GET_CORE_COUNT ? (void *)core_count : function;
}

int __cdecl direct_method( void *a, void *b, void *c, void *d )
{
    HMODULE module = real_module();
    int (__cdecl *call)( void *, void *, void *, void * ) = module ? (void *)GetProcAddress( module, "nvapi_Direct_GetMethod" ) : NULL;
    return call ? call( a, b, c, d ) : -3;
}

BOOL WINAPI DllMainCRTStartup( HINSTANCE instance, DWORD reason, void *reserved )
{
    if (reason == DLL_PROCESS_ATTACH) DisableThreadLibraryCalls( instance );
    return TRUE;
}
