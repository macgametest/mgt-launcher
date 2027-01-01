/* ksabridge: lets Kitten Space Agency's Windows game, under Wine, reach what MGT Orbit's add-on calls on the Mac:
 * the driver's own functions (MetalFX, frame rate, statistics; names and arguments are the native Mac port's), sysctlbyname
 * and setenv (settings the driver reads from the Mac environment).
 * The Windows half (ksabridge.c) exports the same names; the Mac half (ksabridge_unix.c) translates Wine's Vulkan
 * handles to the driver's and calls the driver. Shared by both halves. MGT Launcher, 2026-11-22. */
#ifndef KSABRIDGE_H
#define KSABRIDGE_H

#include <stdint.h>

/* One call's arguments: integers and pointers in a[], floats in f[]; the result in ret or fret. */
struct kb_args
{
    uint64_t a[8];
    float f[2];
    uint64_t ret;
    float fret;
};

#define KB_FUNCS \
    X(vkCmdUpscaleKSA) \
    X(vkCmdUpscaleSnapshotKSA) \
    X(vkCmdMarkUiKSA) \
    X(vkCmdRayHistoryKSA) \
    X(ksaMtlUpscaleMaxScale) \
    X(ksaMtlFrameRateView) \
    X(ksaMtlFrameRateSize) \
    X(ksaMtlFrameRateBeginFrame) \
    X(ksaMtlDynamicImageSize) \
    X(ksaMtlDynamicSizeAt) \
    X(ksaMtlEarlyFragmentTests) \
    X(ksaMtlHdrNits) \
    X(ksaMtlFrameStats) \
    X(ksaMtlScreenshot) \
    X(ksaMtlMarker) \
    X(ksaMtlCapture) \
    X(ksaMtlCaptureRunning) \
    X(ksaMtlMemory) \
    X(ksaMtlGpuErrors) \
    X(ksaMtlPassDump) \
    X(ksaMtlPassDumpRunning) \
    X(ksaMtlZoneMode) \
    X(ksaMtlZoneBegin) \
    X(ksaMtlZoneEnd) \
    X(sysctlbyname) \
    X(ksaBridgeSetenv) \
    X(ksaBridgeDriverLoaded)

enum kb_code
{
#define X(name) KB_##name,
    KB_FUNCS
#undef X
    KB_COUNT
};

#endif
