/* ksabridge, the Mac half (see ksabridge.h): Wine's unix calls. It finds MGT Orbit among the loaded libraries (the
 * Vulkan loader opened it), translates Wine's Vulkan handles to the driver's and calls it. Wine 11 (vulkan_driver.h):
 * a VkCommandBuffer the game holds points at {loader magic, unix object}, and the unix object starts with the host
 * handle; a VkSwapchainKHR the game holds is the unix object itself. Images and other handles pass unchanged. */
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include "ksabridge.h"

typedef int NTSTATUS;
typedef NTSTATUS (*unixlib_entry_t)(void *args);

static void *driver;
static void *funcs[KB_COUNT];
static const char *const names[KB_COUNT] = {
#define X(name) #name,
    KB_FUNCS
#undef X
};

static void find_driver(void)
{
    const char *wanted = getenv("KSA_BRIDGE_DRIVER");
    for (uint32_t i = 0; i < _dyld_image_count(); i++)
    {
        const char *image = _dyld_get_image_name(i);
        if (!image) continue;
        if (wanted ? !strcmp(image, wanted) : (strstr(image, "libvulkan_orbit") != NULL))
        {
            driver = dlopen(image, RTLD_NOLOAD | RTLD_LAZY);
            if (driver) break;
        }
    }
    if (driver && getenv("KSA_BRIDGE_LOG")) fprintf(stderr, "ksabridge: MGT Orbit found\n");
}

/* The driver's function, or NULL before the driver is loaded (the Vulkan loader opens it when the game starts Vulkan) */
static void *fn(enum kb_code code)
{
    if (funcs[code]) return funcs[code];
    if (!driver)
    {
        /* tried again until it is there: the hooks may ask before Vulkan starts */
        find_driver();
        if (!driver) return NULL;
    }
    funcs[code] = dlsym(driver, names[code]);
    if (!funcs[code] && getenv("KSA_BRIDGE_LOG")) fprintf(stderr, "ksabridge: MGT Orbit has no %s\n", names[code]);
    return funcs[code];
}

static uint64_t command_buffer(uint64_t client)
{
    if (!client) return 0;
    uint64_t unix_object = ((const uint64_t *)(uintptr_t)client)[1];
    return unix_object ? *(const uint64_t *)(uintptr_t)unix_object : 0;
}

static uint64_t swapchain(uint64_t client)
{
    return client ? *(const uint64_t *)(uintptr_t)client : 0;
}

#define A(i) (args->a[i])
#define PTR(i) ((void *)(uintptr_t)args->a[i])
#define CALL(type, code) __typeof__(type) f = (__typeof__(type))fn(code); if (!f) return 0

static int upscale_logged;

static NTSTATUS c_vkCmdUpscaleKSA(void *p)
{
    struct kb_args *args = p;
    CALL(void (*)(uint64_t, void *), KB_vkCmdUpscaleKSA);
    uint64_t host = command_buffer(A(0));
    if (getenv("KSA_BRIDGE_LOG") && upscale_logged < 3)
    {
        const uint64_t *info = PTR(1);
        upscale_logged++;
        fprintf(stderr, "ksabridge: upscale cb %#llx -> unix %#llx -> host %#llx; color %#llx depth %#llx output %#llx in %llux%llu\n",
                (unsigned long long)A(0), (unsigned long long)(A(0) ? ((const uint64_t *)(uintptr_t)A(0))[1] : 0),
                (unsigned long long)host, (unsigned long long)info[0], (unsigned long long)info[1], (unsigned long long)info[2],
                (unsigned long long)(info[3] & 0xffffffff), (unsigned long long)(info[3] >> 32));
    }
    f(host, PTR(1));
    return 0;
}

static NTSTATUS c_vkCmdUpscaleSnapshotKSA(void *p)
{ struct kb_args *args = p; CALL(void (*)(uint64_t, uint64_t, uint32_t), KB_vkCmdUpscaleSnapshotKSA); f(command_buffer(A(0)), A(1), (uint32_t)A(2)); return 0; }

static NTSTATUS c_vkCmdMarkUiKSA(void *p)
{ struct kb_args *args = p; CALL(void (*)(uint64_t), KB_vkCmdMarkUiKSA); f(command_buffer(A(0))); return 0; }

static NTSTATUS c_vkCmdRayHistoryKSA(void *p)
{ struct kb_args *args = p; CALL(void (*)(uint64_t, void *), KB_vkCmdRayHistoryKSA); f(command_buffer(A(0)), PTR(1)); return 0; }

static NTSTATUS c_ksaMtlUpscaleMaxScale(void *p)
{ struct kb_args *args = p; CALL(float (*)(void), KB_ksaMtlUpscaleMaxScale); args->fret = f(); return 0; }

static NTSTATUS c_ksaMtlFrameRateView(void *p)
{
    struct kb_args *args = p;
    CALL(void (*)(uint64_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t), KB_ksaMtlFrameRateView);
    f(swapchain(A(0)), (uint32_t)A(1), (uint32_t)A(2), (uint32_t)A(3), (uint32_t)A(4), (uint32_t)A(5), (uint32_t)A(6));
    return 0;
}

static NTSTATUS c_ksaMtlFrameRateSize(void *p)
{ struct kb_args *args = p; CALL(void (*)(void *, void *, void *), KB_ksaMtlFrameRateSize); f(PTR(0), PTR(1), PTR(2)); return 0; }

static NTSTATUS c_ksaMtlFrameRateBeginFrame(void *p)
{ struct kb_args *args = p; CALL(void (*)(void *, void *, void *), KB_ksaMtlFrameRateBeginFrame); f(PTR(0), PTR(1), PTR(2)); return 0; }

static NTSTATUS c_ksaMtlDynamicImageSize(void *p)
{ struct kb_args *args = p; CALL(void (*)(uint64_t, void *, void *), KB_ksaMtlDynamicImageSize); f(A(0), PTR(1), PTR(2)); return 0; }

static NTSTATUS c_ksaMtlDynamicSizeAt(void *p)
{ struct kb_args *args = p; CALL(void (*)(void *, void *), KB_ksaMtlDynamicSizeAt); f(PTR(0), PTR(1)); return 0; }

static NTSTATUS c_ksaMtlEarlyFragmentTests(void *p)
{ struct kb_args *args = p; CALL(void (*)(bool), KB_ksaMtlEarlyFragmentTests); f(A(0) != 0); return 0; }

static NTSTATUS c_ksaMtlHdrNits(void *p)
{ struct kb_args *args = p; CALL(void (*)(float, float), KB_ksaMtlHdrNits); f(args->f[0], args->f[1]); return 0; }

static NTSTATUS c_ksaMtlFrameStats(void *p)
{ struct kb_args *args = p; CALL(uint32_t (*)(void *, uint32_t), KB_ksaMtlFrameStats); args->ret = f(PTR(0), (uint32_t)A(1)); return 0; }

static NTSTATUS c_ksaMtlScreenshot(void *p)
{ struct kb_args *args = p; CALL(void (*)(const char *), KB_ksaMtlScreenshot); f(PTR(0)); return 0; }

static NTSTATUS c_ksaMtlMarker(void *p)
{ struct kb_args *args = p; CALL(void (*)(const char *, bool), KB_ksaMtlMarker); f(PTR(0), A(1) != 0); return 0; }

static NTSTATUS c_ksaMtlCapture(void *p)
{ struct kb_args *args = p; CALL(bool (*)(const char *, uint32_t), KB_ksaMtlCapture); args->ret = f(PTR(0), (uint32_t)A(1)); return 0; }

static NTSTATUS c_ksaMtlCaptureRunning(void *p)
{ struct kb_args *args = p; CALL(bool (*)(void), KB_ksaMtlCaptureRunning); args->ret = f(); return 0; }

static NTSTATUS c_ksaMtlMemory(void *p)
{ struct kb_args *args = p; CALL(uint32_t (*)(void *, uint32_t), KB_ksaMtlMemory); args->ret = f(PTR(0), (uint32_t)A(1)); return 0; }

static NTSTATUS c_ksaMtlGpuErrors(void *p)
{ struct kb_args *args = p; CALL(uint32_t (*)(void), KB_ksaMtlGpuErrors); args->ret = f(); return 0; }

static NTSTATUS c_ksaMtlPassDump(void *p)
{ struct kb_args *args = p; CALL(bool (*)(const char *), KB_ksaMtlPassDump); args->ret = f(PTR(0)); return 0; }

static NTSTATUS c_ksaMtlPassDumpRunning(void *p)
{ struct kb_args *args = p; CALL(bool (*)(void), KB_ksaMtlPassDumpRunning); args->ret = f(); return 0; }

static NTSTATUS c_ksaMtlZoneMode(void *p)
{ struct kb_args *args = p; CALL(bool (*)(uint32_t), KB_ksaMtlZoneMode); args->ret = f((uint32_t)A(0)); return 0; }

static NTSTATUS c_ksaMtlZoneBegin(void *p)
{ struct kb_args *args = p; CALL(void (*)(uint64_t, const char *), KB_ksaMtlZoneBegin); f(command_buffer(A(0)), PTR(1)); return 0; }

static NTSTATUS c_ksaMtlZoneEnd(void *p)
{ struct kb_args *args = p; CALL(void (*)(uint64_t), KB_ksaMtlZoneEnd); f(command_buffer(A(0))); return 0; }

static NTSTATUS c_sysctlbyname(void *p)
{
    struct kb_args *args = p;
    args->ret = (uint64_t)(int64_t)sysctlbyname(PTR(0), PTR(1), PTR(2), PTR(3), (size_t)A(4));
    return 0;
}

static NTSTATUS c_ksaBridgeSetenv(void *p)
{
    struct kb_args *args = p;
    const char *name = PTR(0), *value = PTR(1);
    args->ret = (uint64_t)(int64_t)(value ? setenv(name, value, 1) : unsetenv(name));
    if (getenv("KSA_BRIDGE_LOG")) fprintf(stderr, "ksabridge: %s=%s\n", name, value ? value : "(unset)");
    return 0;
}

static NTSTATUS c_ksaBridgeDriverLoaded(void *p)
{
    struct kb_args *args = p;
    args->ret = fn(KB_vkCmdUpscaleKSA) != NULL;
    return 0;
}

const unixlib_entry_t __wine_unix_call_funcs[] = {
#define X(name) c_##name,
    KB_FUNCS
#undef X
};

_Static_assert(sizeof(__wine_unix_call_funcs) / sizeof(__wine_unix_call_funcs[0]) == KB_COUNT, "one entry per call");
