/* ksabridge, the Windows half (see ksabridge.h). Each export has the driver's own C signature, packs its arguments
 * and makes one Wine unix call. Built as an ARM64X builtin DLL, so x64 programs (KSA under FEX) load it. */
#include <windef.h>
#include <winbase.h>
#include <winternl.h>
#include "ksabridge.h"

typedef UINT64 unixlib_handle_t;
extern unixlib_handle_t __wine_unixlib_handle;
extern NTSTATUS (WINAPI *__wine_unix_call_dispatcher)(unixlib_handle_t, unsigned int, void *);
extern NTSTATUS WINAPI __wine_init_unix_call(void);

static BOOL ready;

BOOL WINAPI DllMain(HINSTANCE instance, DWORD reason, LPVOID reserved)
{
    if (reason == DLL_PROCESS_ATTACH)
    {
        DisableThreadLibraryCalls(instance);
        ready = !__wine_init_unix_call();
    }
    return TRUE;
}

static void call(enum kb_code code, struct kb_args *args)
{
    if (ready) __wine_unix_call_dispatcher(__wine_unixlib_handle, code, args);
}

#define P(i, v) args.a[i] = (UINT64)(ULONG_PTR)(v)

void WINAPI vkCmdUpscaleKSA(void *cb, const void *info)
{ struct kb_args args = {0}; P(0, cb); P(1, info); call(KB_vkCmdUpscaleKSA, &args); }

void WINAPI vkCmdUpscaleSnapshotKSA(void *cb, UINT64 image, UINT32 stage)
{ struct kb_args args = {0}; P(0, cb); args.a[1] = image; args.a[2] = stage; call(KB_vkCmdUpscaleSnapshotKSA, &args); }

void WINAPI vkCmdMarkUiKSA(void *cb)
{ struct kb_args args = {0}; P(0, cb); call(KB_vkCmdMarkUiKSA, &args); }

void WINAPI vkCmdRayHistoryKSA(void *cb, const void *info)
{ struct kb_args args = {0}; P(0, cb); P(1, info); call(KB_vkCmdRayHistoryKSA, &args); }

float WINAPI ksaMtlUpscaleMaxScale(void)
{ struct kb_args args = {0}; call(KB_ksaMtlUpscaleMaxScale, &args); return args.fret; }

void WINAPI ksaMtlFrameRateView(UINT64 swapchain, UINT32 w, UINT32 h, UINT32 ow, UINT32 oh, UINT32 lw, UINT32 lh)
{
    struct kb_args args = {0};
    args.a[0] = swapchain; args.a[1] = w; args.a[2] = h; args.a[3] = ow; args.a[4] = oh; args.a[5] = lw; args.a[6] = lh;
    call(KB_ksaMtlFrameRateView, &args);
}

void WINAPI ksaMtlFrameRateSize(UINT32 *w, UINT32 *h, UINT32 *level)
{ struct kb_args args = {0}; P(0, w); P(1, h); P(2, level); call(KB_ksaMtlFrameRateSize, &args); }

void WINAPI ksaMtlFrameRateBeginFrame(UINT32 *w, UINT32 *h, UINT32 *level)
{ struct kb_args args = {0}; P(0, w); P(1, h); P(2, level); call(KB_ksaMtlFrameRateBeginFrame, &args); }

void WINAPI ksaMtlDynamicImageSize(UINT64 image, UINT32 *w, UINT32 *h)
{ struct kb_args args = {0}; args.a[0] = image; P(1, w); P(2, h); call(KB_ksaMtlDynamicImageSize, &args); }

void WINAPI ksaMtlDynamicSizeAt(UINT32 *w, UINT32 *h)
{ struct kb_args args = {0}; P(0, w); P(1, h); call(KB_ksaMtlDynamicSizeAt, &args); }

void WINAPI ksaMtlEarlyFragmentTests(BOOLEAN on)
{ struct kb_args args = {0}; args.a[0] = on; call(KB_ksaMtlEarlyFragmentTests, &args); }

void WINAPI ksaMtlHdrNits(float ui, float peak)
{ struct kb_args args = {0}; args.f[0] = ui; args.f[1] = peak; call(KB_ksaMtlHdrNits, &args); }

UINT32 WINAPI ksaMtlFrameStats(void *out, UINT32 size)
{ struct kb_args args = {0}; P(0, out); args.a[1] = size; call(KB_ksaMtlFrameStats, &args); return (UINT32)args.ret; }

void WINAPI ksaMtlScreenshot(const char *path)
{ struct kb_args args = {0}; P(0, path); call(KB_ksaMtlScreenshot, &args); }

void WINAPI ksaMtlMarker(const char *name, BOOLEAN begin)
{ struct kb_args args = {0}; P(0, name); args.a[1] = begin; call(KB_ksaMtlMarker, &args); }

BOOLEAN WINAPI ksaMtlCapture(const char *path, UINT32 frames)
{ struct kb_args args = {0}; P(0, path); args.a[1] = frames; call(KB_ksaMtlCapture, &args); return (BOOLEAN)args.ret; }

BOOLEAN WINAPI ksaMtlCaptureRunning(void)
{ struct kb_args args = {0}; call(KB_ksaMtlCaptureRunning, &args); return (BOOLEAN)args.ret; }

UINT32 WINAPI ksaMtlMemory(INT64 *out, UINT32 n)
{ struct kb_args args = {0}; P(0, out); args.a[1] = n; call(KB_ksaMtlMemory, &args); return (UINT32)args.ret; }

UINT32 WINAPI ksaMtlGpuErrors(void)
{ struct kb_args args = {0}; call(KB_ksaMtlGpuErrors, &args); return (UINT32)args.ret; }

BOOLEAN WINAPI ksaMtlPassDump(const char *dir)
{ struct kb_args args = {0}; P(0, dir); call(KB_ksaMtlPassDump, &args); return (BOOLEAN)args.ret; }

BOOLEAN WINAPI ksaMtlPassDumpRunning(void)
{ struct kb_args args = {0}; call(KB_ksaMtlPassDumpRunning, &args); return (BOOLEAN)args.ret; }

BOOLEAN WINAPI ksaMtlZoneMode(UINT32 mode)
{ struct kb_args args = {0}; args.a[0] = mode; call(KB_ksaMtlZoneMode, &args); return (BOOLEAN)args.ret; }

void WINAPI ksaMtlZoneBegin(void *cb, const char *name)
{ struct kb_args args = {0}; P(0, cb); P(1, name); call(KB_ksaMtlZoneBegin, &args); }

void WINAPI ksaMtlZoneEnd(void *cb)
{ struct kb_args args = {0}; P(0, cb); call(KB_ksaMtlZoneEnd, &args); }

/* The Mac's sysctlbyname (the presets read the chip's name and the memory) */
int WINAPI sysctlbyname(const char *name, void *value, SIZE_T *size, void *newValue, SIZE_T newSize)
{
    struct kb_args args = {0};
    P(0, name); P(1, value); P(2, size); P(3, newValue); args.a[4] = newSize;
    args.ret = (UINT64)-1;
    call(KB_sysctlbyname, &args);
    return (int)args.ret;
}

/* The port settings into the Mac environment, where the driver reads them when the game first uses it */
int WINAPI ksaBridgeSetenv(const char *name, const char *value)
{
    struct kb_args args = {0};
    P(0, name); P(1, value);
    args.ret = (UINT64)-1;
    call(KB_ksaBridgeSetenv, &args);
    return (int)args.ret;
}

/* 1 when MGT Orbit is the driver this game runs on (its functions found), 0 before Vulkan starts or on another */
int WINAPI ksaBridgeDriverLoaded(void)
{ struct kb_args args = {0}; call(KB_ksaBridgeDriverLoaded, &args); return (int)args.ret; }
