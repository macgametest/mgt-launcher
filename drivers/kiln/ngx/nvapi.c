// Kiln's NVAPI: what a Vulkan game asks NVIDIA's driver library about the card before it offers DLSS, answered
// as a Windows PC with an NVIDIA GeForce RTX 4080 would (the card Kiln shows with IDM_VENDOR=10de). Only a
// game with DLSS on Kiln gets it (the launcher adds its folder for that game's launch). Any function not here
// is not offered (NULL), as an older driver would do, and logged with its name, so a game's needs can be seen.
//
// Windows (ARM64X; a Wine builtin), no Wine code of its own. The ids, structures and names are NVIDIA's NVAPI headers
// (MIT, R570: nvapi.h, nvapi_interface.h). Lines go to standard error ("mgt-nvapi: ..."), which the launcher's log keeps.
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>
#include <stdarg.h>
#include <stdbool.h>
#include <string.h>
#define __NVAPI_EMPTY_SAL   // NVIDIA's SAL annotations: none (as Mullion builds it)
#include "nvapi.h"
#include "nvapi_interface.h"

#define CARD_NAME "NVIDIA GeForce RTX 4080"
#define CARD_DEVICE 0x2704u
#define DRIVER_VERSION 99999u          // 999.99, as Kiln's Vulkan driver version shows it
#define DRIVER_BRANCH "r999_00"
#define CARD_MEMORY_KB (16u * 1024 * 1024)
static const NvPhysicalGpuHandle the_gpu = (NvPhysicalGpuHandle)(ULONG_PTR)0x4080;
static const NvLogicalGpuHandle the_logical_gpu = (NvLogicalGpuHandle)(ULONG_PTR)0x4081;

static void say(const char *fmt, ...) {
    char line[256]; int n = snprintf(line, sizeof line, "mgt-nvapi: ");
    va_list a; va_start(a, fmt); n += vsnprintf(line + n, sizeof line - n, fmt, a); va_end(a);
    if (n > (int)sizeof line - 1) n = sizeof line - 1;
    DWORD w; WriteFile(GetStdHandle(STD_ERROR_HANDLE), line, (DWORD)n, &w, NULL);
}
static void copy_string(NvAPI_ShortString out, const char *s) { lstrcpynA(out, s, NVAPI_SHORT_STRING_MAX); }
#define GPU_CHECK(h) do { if ((h) != the_gpu) return NVAPI_INVALID_HANDLE; } while (0)

static NvAPI_Status __cdecl initialize(void) { say("Initialize: %s, driver %u.%02u\n", CARD_NAME, DRIVER_VERSION / 100, DRIVER_VERSION % 100); return NVAPI_OK; }
static NvAPI_Status __cdecl unload(void) { return NVAPI_OK; }
static NvAPI_Status __cdecl get_error_message(NvAPI_Status status, NvAPI_ShortString text) {
    if (!text) return NVAPI_INVALID_ARGUMENT;
    snprintf(text, NVAPI_SHORT_STRING_MAX, "NVAPI error %d", (int)status);
    return NVAPI_OK;
}
static NvAPI_Status __cdecl get_interface_version_string(NvAPI_ShortString text) {
    if (!text) return NVAPI_INVALID_ARGUMENT;
    copy_string(text, "NVidia Complete Version 1.10");
    return NVAPI_OK;
}
static NvAPI_Status __cdecl sys_get_driver_and_branch_version(NvU32 *version, NvAPI_ShortString branch) {
    if (!version || !branch) return NVAPI_INVALID_ARGUMENT;
    *version = DRIVER_VERSION; copy_string(branch, DRIVER_BRANCH);
    return NVAPI_OK;
}
static NvAPI_Status __cdecl get_display_driver_version(NvDisplayHandle display, NV_DISPLAY_DRIVER_VERSION *v) {
    (void)display;
    if (!v) return NVAPI_INVALID_ARGUMENT;
    if (v->version != NV_DISPLAY_DRIVER_VERSION_VER) return NVAPI_INCOMPATIBLE_STRUCT_VERSION;
    v->drvVersion = DRIVER_VERSION; v->bldChangeListNum = 0;
    copy_string(v->szBuildBranchString, DRIVER_BRANCH); copy_string(v->szAdapterString, CARD_NAME);
    return NVAPI_OK;
}
static NvAPI_Status __cdecl enum_physical_gpus(NvPhysicalGpuHandle gpus[NVAPI_MAX_PHYSICAL_GPUS], NvU32 *count) {
    if (!gpus || !count) return NVAPI_INVALID_ARGUMENT;
    gpus[0] = the_gpu; *count = 1;
    return NVAPI_OK;
}
static NvAPI_Status __cdecl enum_logical_gpus(NvLogicalGpuHandle gpus[NVAPI_MAX_LOGICAL_GPUS], NvU32 *count) {
    if (!gpus || !count) return NVAPI_INVALID_ARGUMENT;
    gpus[0] = the_logical_gpu; *count = 1;
    return NVAPI_OK;
}
static NvAPI_Status __cdecl logical_gpu_from_physical(NvPhysicalGpuHandle gpu, NvLogicalGpuHandle *logical) {
    GPU_CHECK(gpu); if (!logical) return NVAPI_INVALID_ARGUMENT;
    *logical = the_logical_gpu;
    return NVAPI_OK;
}
static NvAPI_Status __cdecl physical_gpus_from_logical(NvLogicalGpuHandle logical, NvPhysicalGpuHandle gpus[NVAPI_MAX_PHYSICAL_GPUS], NvU32 *count) {
    if (logical != the_logical_gpu) return NVAPI_INVALID_HANDLE;
    if (!gpus || !count) return NVAPI_INVALID_ARGUMENT;
    gpus[0] = the_gpu; *count = 1;
    return NVAPI_OK;
}
static NvAPI_Status __cdecl gpu_get_full_name(NvPhysicalGpuHandle gpu, NvAPI_ShortString name) {
    GPU_CHECK(gpu);
    if (!name) return NVAPI_INVALID_ARGUMENT;
    copy_string(name, CARD_NAME);
    return NVAPI_OK;
}
static NvAPI_Status __cdecl gpu_get_arch_info(NvPhysicalGpuHandle gpu, NV_GPU_ARCH_INFO *info) {   // Ada (AD103)
    GPU_CHECK(gpu);
    if (!info) return NVAPI_INVALID_ARGUMENT;
    if (info->version != NV_GPU_ARCH_INFO_VER_1 && info->version != NV_GPU_ARCH_INFO_VER_2) return NVAPI_INCOMPATIBLE_STRUCT_VERSION;
    info->architecture = NV_GPU_ARCHITECTURE_AD100; info->implementation = NV_GPU_ARCH_IMPLEMENTATION_AD103;
    info->revision = NV_GPU_CHIP_REV_A01;
    return NVAPI_OK;
}
static NvAPI_Status __cdecl gpu_get_pci_identifiers(NvPhysicalGpuHandle gpu, NvU32 *device, NvU32 *subsystem, NvU32 *revision, NvU32 *ext_device) {
    GPU_CHECK(gpu);
    if (!device || !subsystem || !revision || !ext_device) return NVAPI_INVALID_ARGUMENT;
    *device = (CARD_DEVICE << 16) | 0x10de; *subsystem = 0; *revision = 0xa1; *ext_device = CARD_DEVICE;
    return NVAPI_OK;
}
static NvAPI_Status __cdecl gpu_get_gpu_type(NvPhysicalGpuHandle gpu, NV_GPU_TYPE *type) {
    GPU_CHECK(gpu);
    if (!type) return NVAPI_INVALID_ARGUMENT;
    *type = NV_SYSTEM_TYPE_DGPU;
    return NVAPI_OK;
}
static NvAPI_Status __cdecl gpu_get_bus_id(NvPhysicalGpuHandle gpu, NvU32 *bus) {
    GPU_CHECK(gpu);
    if (!bus) return NVAPI_INVALID_ARGUMENT;
    *bus = 1;
    return NVAPI_OK;
}
static NvAPI_Status __cdecl gpu_get_memory_info(NvPhysicalGpuHandle gpu, NV_DISPLAY_DRIVER_MEMORY_INFO *m) {
    GPU_CHECK(gpu);
    if (!m) return NVAPI_INVALID_ARGUMENT;
    NvU32 v = m->version;
    if (v != NV_DISPLAY_DRIVER_MEMORY_INFO_VER_1 && v != NV_DISPLAY_DRIVER_MEMORY_INFO_VER_2 && v != NV_DISPLAY_DRIVER_MEMORY_INFO_VER_3)
        return NVAPI_INCOMPATIBLE_STRUCT_VERSION;
    memset(m, 0, v & 0xffff); m->version = v;
    m->dedicatedVideoMemory = m->availableDedicatedVideoMemory = CARD_MEMORY_KB;
    m->sharedSystemMemory = CARD_MEMORY_KB;
    if (v != NV_DISPLAY_DRIVER_MEMORY_INFO_VER_1) m->curAvailableDedicatedVideoMemory = CARD_MEMORY_KB;
    return NVAPI_OK;
}
static NvAPI_Status __cdecl gpu_get_memory_info_ex(NvPhysicalGpuHandle gpu, NV_GPU_MEMORY_INFO_EX *m) {
    GPU_CHECK(gpu);
    if (!m) return NVAPI_INVALID_ARGUMENT;
    if (m->version != NV_GPU_MEMORY_INFO_EX_VER_1) return NVAPI_INCOMPATIBLE_STRUCT_VERSION;
    memset(m, 0, sizeof *m); m->version = NV_GPU_MEMORY_INFO_EX_VER_1;
    m->dedicatedVideoMemory = m->availableDedicatedVideoMemory = m->curAvailableDedicatedVideoMemory = 1024ull * CARD_MEMORY_KB;
    m->sharedSystemMemory = 1024ull * CARD_MEMORY_KB;
    return NVAPI_OK;
}

static const struct { const char *name; void *fn; } ours[] = {
    {"NvAPI_Initialize", (void *)initialize},
    {"NvAPI_Unload", (void *)unload},
    {"NvAPI_GetErrorMessage", (void *)get_error_message},
    {"NvAPI_GetInterfaceVersionString", (void *)get_interface_version_string},
    {"NvAPI_SYS_GetDriverAndBranchVersion", (void *)sys_get_driver_and_branch_version},
    {"NvAPI_GetDisplayDriverVersion", (void *)get_display_driver_version},
    {"NvAPI_EnumPhysicalGPUs", (void *)enum_physical_gpus},
    {"NvAPI_EnumLogicalGPUs", (void *)enum_logical_gpus},
    {"NvAPI_GetLogicalGPUFromPhysicalGPU", (void *)logical_gpu_from_physical},
    {"NvAPI_GetPhysicalGPUsFromLogicalGPU", (void *)physical_gpus_from_logical},
    {"NvAPI_GPU_GetFullName", (void *)gpu_get_full_name},
    {"NvAPI_GPU_GetArchInfo", (void *)gpu_get_arch_info},
    {"NvAPI_GPU_GetPCIIdentifiers", (void *)gpu_get_pci_identifiers},
    {"NvAPI_GPU_GetGPUType", (void *)gpu_get_gpu_type},
    {"NvAPI_GPU_GetBusId", (void *)gpu_get_bus_id},
    {"NvAPI_GPU_GetMemoryInfo", (void *)gpu_get_memory_info},
    {"NvAPI_GPU_GetMemoryInfoEx", (void *)gpu_get_memory_info_ex},
};

static const char *name_of(NvU32 id) {
    for (size_t i = 0; i < sizeof nvapi_interface_table / sizeof nvapi_interface_table[0]; i++)
        if (nvapi_interface_table[i].id == id) return nvapi_interface_table[i].func;
    return NULL;
}

// The one export: a function by NVIDIA's id. Each id is logged once (with its name and whether it is offered).
__declspec(dllexport) void *__cdecl nvapi_QueryInterface(NvU32 id) {
    static NvU32 seen[256]; static LONG nseen;
    const char *name = name_of(id);
    void *fn = NULL;
    for (size_t i = 0; name && i < sizeof ours / sizeof ours[0]; i++)
        if (!strcmp(ours[i].name, name)) { fn = ours[i].fn; break; }
    bool logged = false;
    for (LONG i = 0; i < nseen && i < 256; i++) if (seen[i] == id) { logged = true; break; }
    if (!logged) {
        LONG at = InterlockedIncrement(&nseen) - 1;
        if (at < 256) seen[at] = id;
        say("asked for 0x%08x %s: %s\n", (unsigned)id, name ? name : "(unknown)", fn ? "offered" : "not offered");
    }
    return fn;
}

BOOL WINAPI DllMain(HINSTANCE dll, DWORD reason, void *reserved) {
    (void)reserved;
    if (reason == DLL_PROCESS_ATTACH) DisableThreadLibraryCalls(dll);
    return TRUE;
}
