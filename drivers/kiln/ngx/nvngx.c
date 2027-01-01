// Kiln's NGX core: DLSS for Vulkan games on Kiln, run by MetalFX. A game's NGX library (linked into
// the game by NVIDIA's SDK) loads this file as NVIDIA's driver would provide it (nvngx.dll / _nvngx.dll in the folder
// the registry names; signed, as NGX checks) and calls its NVSDK_NGX_VULKAN_* functions. A DLSS feature here is a
// function of Kiln's MetalFX module, made and launched through NVIDIA's VK_NVX_binary_import, which
// Kiln offers with IDM_DLSS=1 (drivers/kiln/src/metalfx.m, the request: src/mfx.h). On another
// driver the module is refused and NGX reports DLSS as not available.
//
// Windows (ARM64X, so the x64 game under FEX calls it directly), no Wine code of its own. The parameter object is
// NGX's C++ NVSDK_NGX_Parameter as NVIDIA's compiler lays it out: 17 methods, all (this, name, value); the order is
// the one DOOM Eternal's own NGX shows (DOOM Eternal Recomp's src/render/rn_metalfx.m, MIT). The quality modes'
// scales are the same file's. Lines go to standard error ("mgt-ngx: ..."), which the launcher's log keeps.
#define WIN32_LEAN_AND_MEAN
#define VK_NO_PROTOTYPES
#include <windows.h>
#include <stdint.h>
#include <stdio.h>
#include <stdarg.h>
#include <stdbool.h>
#include <string.h>
#include <stdlib.h>
#include <math.h>
#include <vulkan/vulkan.h>
#include "../src/mfx.h"

#define API __declspec(dllexport)
typedef uint32_t Result;
#define OK 1u
#define FAIL 0xBAD00000u
#define NOT_SUPPORTED 0xBAD00001u
#define INVALID_PARAMETER 0xBAD00005u
#define SUPERSAMPLING 1u
#define FRAMEGENERATION 11u   // DLSS frame generation, for NVIDIA's Streamline plugin (sl.dlss_g); IDM_FG=0: not offered
static bool fg_on(void) { char v[8]; DWORD n = GetEnvironmentVariableA("IDM_FG", v, sizeof v); return !(n == 1 && v[0] == '0'); }

// ---------------- the log ----------------
static void say(const char *fmt, ...) {
    char line[512]; int n = snprintf(line, sizeof line, "mgt-ngx: ");
    va_list a; va_start(a, fmt); n += vsnprintf(line + n, sizeof line - n, fmt, a); va_end(a);
    if (n > (int)sizeof line - 1) n = sizeof line - 1;
    DWORD w; WriteFile(GetStdHandle(STD_ERROR_HANDLE), line, (DWORD)n, &w, NULL);
}
#define ONCE(...) do { static LONG said_; if (!InterlockedExchange(&said_, 1)) say(__VA_ARGS__); } while (0)

// ---------------- the parameter object ----------------
enum { T_PTR, T_I, T_UI, T_D, T_F, T_ULL };
typedef struct Kv { char *name; int type; union { void *p; int32_t i; uint32_t ui; double d; float f; uint64_t ull; } v; } Kv;
typedef struct Params { void *const *vtbl; Kv *kv; uint32_t n, cap; SRWLOCK lock; } Params;

static Kv *find(Params *p, const char *name, bool add) {
    if (!name) return NULL;
    for (uint32_t i = 0; i < p->n; i++) if (!strcmp(p->kv[i].name, name)) return &p->kv[i];
    if (!add) return NULL;
    if (p->n == p->cap) {
        uint32_t cap = p->cap ? p->cap * 2 : 32; Kv *kv = realloc(p->kv, cap * sizeof *kv);
        if (!kv) return NULL;
        p->kv = kv; p->cap = cap;
    }
    Kv *k = &p->kv[p->n]; k->name = _strdup(name);
    if (!k->name) return NULL;
    p->n++;
    return k;
}
#define SETTER(fn, T, tag, field) \
    static void fn(Params *p, const char *name, T value) { \
        AcquireSRWLockExclusive(&p->lock); Kv *k = find(p, name, true); if (k) { k->type = tag; k->v.ull = 0; k->v.field = value; } \
        ReleaseSRWLockExclusive(&p->lock); }
SETTER(set_ptr, void *, T_PTR, p)
SETTER(set_i, int, T_I, i)
SETTER(set_ui, unsigned int, T_UI, ui)
SETTER(set_d, double, T_D, d)
SETTER(set_f, float, T_F, f)
SETTER(set_ull, unsigned long long, T_ULL, ull)
// a value read as another type, as NVIDIA's object allows: integers among themselves and to floats, floats among
// themselves and to integers, pointers to and from 64-bit integers
static bool as_u64(const Kv *k, uint64_t *o) {
    switch (k->type) {
    case T_PTR: *o = (uintptr_t)k->v.p; return true;   case T_ULL: *o = k->v.ull; return true;
    case T_I: *o = (uint64_t)(int64_t)k->v.i; return true; case T_UI: *o = k->v.ui; return true;
    case T_F: *o = (uint64_t)(int64_t)k->v.f; return true; case T_D: *o = (uint64_t)(int64_t)k->v.d; return true;
    }
    return false;
}
static bool as_double(const Kv *k, double *o) {
    switch (k->type) {
    case T_F: *o = k->v.f; return true; case T_D: *o = k->v.d; return true;
    case T_I: *o = k->v.i; return true; case T_UI: *o = k->v.ui; return true;
    case T_ULL: *o = (double)k->v.ull; return true;
    }
    return false;
}
#define GETTER(fn, T, conv, ctype) \
    static Result fn(Params *p, const char *name, T *out) { \
        AcquireSRWLockShared(&p->lock); Kv *k = find(p, name, false); ctype v; bool ok = k && out && conv(k, &v); \
        if (ok) *out = (T)v; ReleaseSRWLockShared(&p->lock); return ok ? OK : FAIL; }
static bool as_ptr(const Kv *k, uint64_t *o) { return (k->type == T_PTR || k->type == T_ULL) && as_u64(k, o); }
static Result get_ptr(Params *p, const char *name, void **out) {
    AcquireSRWLockShared(&p->lock); Kv *k = find(p, name, false); uint64_t v; bool ok = k && out && as_ptr(k, &v);
    if (ok) *out = (void *)(uintptr_t)v;
    ReleaseSRWLockShared(&p->lock); return ok ? OK : FAIL;
}
GETTER(get_i, int, as_u64, uint64_t)
GETTER(get_ui, unsigned int, as_u64, uint64_t)
GETTER(get_d, double, as_double, double)
GETTER(get_f, float, as_double, double)
GETTER(get_ull, unsigned long long, as_u64, uint64_t)
static void reset(Params *p) {
    AcquireSRWLockExclusive(&p->lock);
    for (uint32_t i = 0; i < p->n; i++) free(p->kv[i].name);
    p->n = 0; ReleaseSRWLockExclusive(&p->lock);
}
// the vtable: Set (void *, ID3D12Resource *, ID3D11Resource *, int, unsigned, double, float, unsigned long long),
// Get (the same types, as pointers), Reset
static void *const vtable[17] = {
    (void *)set_ptr, (void *)set_ptr, (void *)set_ptr, (void *)set_i, (void *)set_ui, (void *)set_d, (void *)set_f, (void *)set_ull,
    (void *)get_ptr, (void *)get_ptr, (void *)get_ptr, (void *)get_i, (void *)get_ui, (void *)get_d, (void *)get_f, (void *)get_ull,
    (void *)reset,
};
static Params *new_params(void) {
    Params *p = calloc(1, sizeof *p);
    if (p) { p->vtbl = vtable; InitializeSRWLock(&p->lock); }
    return p;
}
static void free_params(Params *p) { reset(p); free(p->kv); free(p); }

// Any parameter object, ours or the game's NGX's own, is used through its vtable
#define VT(o) (*(void *const *const *)(o))
static Result pget_ptr(void *o, const char *n, void **v) { return ((Result (*)(void *, const char *, void **))VT(o)[8])(o, n, v); }
static Result pget_i(void *o, const char *n, int *v) { return ((Result (*)(void *, const char *, int *))VT(o)[11])(o, n, v); }
static Result pget_ui(void *o, const char *n, unsigned *v) { return ((Result (*)(void *, const char *, unsigned *))VT(o)[12])(o, n, v); }
static Result pget_f(void *o, const char *n, float *v) { return ((Result (*)(void *, const char *, float *))VT(o)[14])(o, n, v); }
static void pset_ui(void *o, const char *n, unsigned v) { ((void (*)(void *, const char *, unsigned))VT(o)[4])(o, n, v); }
static void pset_f(void *o, const char *n, float v) { ((void (*)(void *, const char *, float))VT(o)[6])(o, n, v); }
static void pset_ull(void *o, const char *n, unsigned long long v) { ((void (*)(void *, const char *, unsigned long long))VT(o)[7])(o, n, v); }
static unsigned ui_or(void *o, const char *n, unsigned d) { unsigned v; return pget_ui(o, n, &v) == OK ? v : d; }
static float f_or(void *o, const char *n, float d) { float v; return pget_f(o, n, &v) == OK ? v : d; }

// ---------------- the quality modes ----------------
// PerfQualityValue: 0 MaxPerf, 1 Balanced, 2 MaxQuality, 3 UltraPerformance, 4 UltraQuality, 5 DLAA. Render size =
// output / scale; MetalFX takes scales 1 to 3.
static float mode_scale(unsigned q) {
    switch (q) { case 0: return 2.0f; case 1: return 1.0f / 0.58f; case 2: return 1.5f; case 3: return 3.0f; case 4: return 1.3f; default: return 1.0f; }
}
// DLSSOptimalSettingsCallback(params): Width and Height (the output) and PerfQualityValue in; OutWidth and OutHeight (the
// render size), the sharpness and the sizes a dynamic resolution may take out
static Result optimal_settings(void *p) {
    unsigned w = ui_or(p, "Width", 0), h = ui_or(p, "Height", 0); int q = 2;
    if (!w || !h) return INVALID_PARAMETER;
    pget_i(p, "PerfQualityValue", &q);
    float s = mode_scale((unsigned)q);
    unsigned rw = (unsigned)(w / s + 0.5f), rh = (unsigned)(h / s + 0.5f);
    pset_ui(p, "OutWidth", rw); pset_ui(p, "OutHeight", rh);
    pset_f(p, "Sharpness", 0.0f);
    pset_f(p, "Scale", 1.0f / s); pset_f(p, "SuperSampling.ScaleFactor", 1.0f / s);
    pset_ui(p, "DLSS.Get.Dynamic.Max.Render.Width", rw); pset_ui(p, "DLSS.Get.Dynamic.Max.Render.Height", rh);
    unsigned mw = (unsigned)ceilf(w / 3.0f), mh = (unsigned)ceilf(h / 3.0f);
    pset_ui(p, "DLSS.Get.Dynamic.Min.Render.Width", mw < rw ? mw : rw); pset_ui(p, "DLSS.Get.Dynamic.Min.Render.Height", mh < rh ? mh : rh);
    say("optimal settings: %ux%u, mode %d -> render %ux%u\n", w, h, q, rw, rh);
    return OK;
}
// DLSSGetStatsCallback(params): the memory DLSS takes (MetalFX's is its own, not the game's)
static Result get_stats(void *p) { pset_ull(p, "SizeInBytes", 0); return OK; }

// what Streamline asks of frame generation at each frame: that it evaluates every frame (the real frame is copied out then too)
static Result fg_settings(void *handle, void *p) {
    (void)handle; if (!p) return INVALID_PARAMETER;
    pset_ui(p, "DLSSG.MustCallEval", 1); pset_ui(p, "DLSSG.BurstCaptureRunning", 0);
    return OK;
}
// the memory it takes at a size: about eight frames of it (MetalFX's own)
static Result fg_vram(unsigned w, unsigned h, unsigned a, unsigned b, unsigned c, unsigned d, unsigned e, unsigned f, unsigned g, size_t *out) {
    (void)a; (void)b; (void)c; (void)d; (void)e; (void)f; (void)g;
    if (out) *out = (size_t)(w ? w : 1) * (h ? h : 1) * 32 + (64u << 20);
    return OK;
}
static Params *capability_params(void) {
    Params *p = new_params();
    if (!p) return NULL;
    set_ui(p, "SuperSampling.Available", 1); set_ui(p, "#\x01", 1);   // and NGX's short name for it
    set_ui(p, "SuperSampling.NeedsUpdatedDriver", 0);
    set_ui(p, "SuperSampling.MinDriverVersionMajor", 0); set_ui(p, "SuperSampling.MinDriverVersionMinor", 0);
    set_ui(p, "SuperSampling.FeatureInitResult", OK);
    set_ptr(p, "DLSSOptimalSettingsCallback", (void *)optimal_settings);
    set_ptr(p, "DLSSGetStatsCallback", (void *)get_stats);
    set_f(p, "Sharpness", 0.0f); set_f(p, "MV.Scale.X", 1.0f); set_f(p, "MV.Scale.Y", 1.0f);
    set_i(p, "PerfQualityValue", 2);
    set_ui(p, "CreationNodeMask", 1); set_ui(p, "VisibilityNodeMask", 1);
    // the features we don't have
    set_ui(p, "RayReconstruction.Available", 0); set_ui(p, "DeepDVC.Available", 0);
    unsigned fg = fg_on();
    set_ui(p, "FrameGeneration.Available", fg); set_ui(p, "FrameInterpolation.Available", fg);
    if (fg) {
        set_ui(p, "FrameGeneration.NeedsUpdatedDriver", 0); set_ui(p, "FrameGeneration.FeatureInitResult", OK);
        set_ui(p, "FrameGeneration.MinDriverVersionMajor", 0); set_ui(p, "FrameGeneration.MinDriverVersionMinor", 0);
        set_ptr(p, "DLSSG.GetCurrentSettingsCallback", (void *)fg_settings); set_ptr(p, "DLSSG.EstimateVRAMCallback", (void *)fg_vram);
        set_ui(p, "DLSSG.MultiFrameCountMax", 1);   // one frame between two
        set_ui(p, "DLSSG.ReflexWarp.Available", 0);
    }
    return p;
}

// ---------------- Vulkan ----------------
static VkDevice the_device;
static PFN_vkGetDeviceProcAddr gdpa;
static struct {
    PFN_vkCreateCuModuleNVX create_module; PFN_vkDestroyCuModuleNVX destroy_module;
    PFN_vkCreateCuFunctionNVX create_function; PFN_vkDestroyCuFunctionNVX destroy_function;
    PFN_vkCmdCuLaunchKernelNVX launch;
} nvx;

static bool start(VkDevice device, const char *how) {
    if (!device) { say("%s: no device\n", how); return false; }
    if (!gdpa) {
        HMODULE vk = GetModuleHandleA("vulkan-1.dll");
        if (!vk) vk = LoadLibraryA("vulkan-1.dll");
        gdpa = vk ? (PFN_vkGetDeviceProcAddr)(void *)GetProcAddress(vk, "vkGetDeviceProcAddr") : NULL;
    }
    if (!gdpa) { say("%s: vkGetDeviceProcAddr not found\n", how); return false; }
    the_device = device;
    nvx.create_module = (PFN_vkCreateCuModuleNVX)gdpa(device, "vkCreateCuModuleNVX");
    nvx.destroy_module = (PFN_vkDestroyCuModuleNVX)gdpa(device, "vkDestroyCuModuleNVX");
    nvx.create_function = (PFN_vkCreateCuFunctionNVX)gdpa(device, "vkCreateCuFunctionNVX");
    nvx.destroy_function = (PFN_vkDestroyCuFunctionNVX)gdpa(device, "vkDestroyCuFunctionNVX");
    nvx.launch = (PFN_vkCmdCuLaunchKernelNVX)gdpa(device, "vkCmdCuLaunchKernelNVX");
    bool ok = nvx.create_module && nvx.destroy_module && nvx.create_function && nvx.destroy_function && nvx.launch;
    say("%s: device %p, NVIDIA's binary import %s\n", how, (void *)device, ok ? "found" : "missing (the game did not enable it, or this is not Kiln)");
    return ok;
}

// ---------------- the entry points ----------------
API Result NVSDK_NGX_VULKAN_Init(unsigned long long app, const wchar_t *path, VkInstance in, VkPhysicalDevice pd, VkDevice d) {
    (void)app; (void)path; (void)in; (void)pd; return start(d, "Init") ? OK : NOT_SUPPORTED;
}
API Result NVSDK_NGX_VULKAN_Init_Ext(unsigned long long app, const wchar_t *path, VkInstance in, VkPhysicalDevice pd, VkDevice d) {
    (void)app; (void)path; (void)in; (void)pd; return start(d, "Init_Ext") ? OK : NOT_SUPPORTED;
}
API Result NVSDK_NGX_VULKAN_Init_Ext2(unsigned long long app, const wchar_t *path, VkInstance in, VkPhysicalDevice pd, VkDevice d) {
    (void)app; (void)path; (void)in; (void)pd; return start(d, "Init_Ext2") ? OK : NOT_SUPPORTED;
}
API Result NVSDK_NGX_VULKAN_Init_ProjectID(const char *project, int engine, const char *version, const wchar_t *path,
                                           VkInstance in, VkPhysicalDevice pd, VkDevice d) {
    (void)project; (void)engine; (void)version; (void)path; (void)in; (void)pd; return start(d, "Init_ProjectID") ? OK : NOT_SUPPORTED;
}
API Result NVSDK_NGX_VULKAN_Init_with_ProjectID(const char *project, int engine, const char *version, const wchar_t *path,
                                                VkInstance in, VkPhysicalDevice pd, VkDevice d) {
    (void)project; (void)engine; (void)version; (void)path; (void)in; (void)pd; return start(d, "Init_with_ProjectID") ? OK : NOT_SUPPORTED;
}
API Result NVSDK_NGX_VULKAN_Init_ProjectID_Ext(const char *project, int engine, const char *version, const wchar_t *path,
                                               VkInstance in, VkPhysicalDevice pd, VkDevice d) {
    (void)project; (void)engine; (void)version; (void)path; (void)in; (void)pd; return start(d, "Init_ProjectID_Ext") ? OK : NOT_SUPPORTED;
}
API Result NVSDK_NGX_VULKAN_Shutdown(void) { say("Shutdown\n"); the_device = NULL; return OK; }
API Result NVSDK_NGX_VULKAN_Shutdown1(VkDevice d) { (void)d; return NVSDK_NGX_VULKAN_Shutdown(); }

API Result NVSDK_NGX_VULKAN_GetCapabilityParameters(void **out) {
    if (!out) return INVALID_PARAMETER;
    *out = capability_params();
    ONCE("capabilities given: DLSS (super sampling) on MetalFX\n");
    return *out ? OK : FAIL;
}
API Result NVSDK_NGX_VULKAN_GetParameters(void **out) { return NVSDK_NGX_VULKAN_GetCapabilityParameters(out); }
API Result NVSDK_NGX_VULKAN_AllocateParameters(void **out) {
    if (!out) return INVALID_PARAMETER;
    *out = new_params();
    return *out ? OK : FAIL;
}
API Result NVSDK_NGX_VULKAN_DestroyParameters(void *p) {
    if (p && VT(p) == vtable) free_params(p);   // never another's object
    return OK;
}
API Result NVSDK_NGX_VULKAN_GetScratchBufferSize(unsigned feature, const void *p, size_t *size) {
    (void)feature; (void)p; if (size) *size = 0; return OK;
}

// A feature: its handle (NVSDK_NGX_Handle, an id at the start), the sizes and flags it was made with, and its MetalFX
// function in Kiln
typedef struct Feature {
    uint32_t id, feature;
    uint32_t w, h, ow, oh, flags;
    VkDevice device; VkCuModuleNVX module; VkCuFunctionNVX function;
    uint64_t evaluations, made; LONGLONG last;   // (frame generation: frames made, the last one's time)
} Feature;

static Result create(VkDevice device, unsigned feature, void *p, void **out, const char *how) {
    static LONG ids;
    if (!out || !p) return INVALID_PARAMETER;
    *out = NULL;
    bool fg = feature == FRAMEGENERATION && fg_on();
    if (feature != SUPERSAMPLING && !fg) { say("%s: feature %u is not available (only DLSS super sampling)\n", how, feature); return NOT_SUPPORTED; }
    if (device && device != the_device && !start(device, how)) return NOT_SUPPORTED;
    if (!the_device || !nvx.create_module) { say("%s: NGX was not started on a device with NVIDIA's binary import\n", how); return NOT_SUPPORTED; }
    Feature *f = calloc(1, sizeof *f);
    if (!f) return FAIL;
    f->id = (uint32_t)InterlockedIncrement(&ids); f->feature = feature; f->device = the_device;
    f->w = ui_or(p, "Width", 0); f->h = ui_or(p, "Height", 0); f->ow = ui_or(p, "OutWidth", 0); f->oh = ui_or(p, "OutHeight", 0);
    f->flags = ui_or(p, "DLSS.Feature.Create.Flags", 0);
    VkCuModuleCreateInfoNVX mi = {VK_STRUCTURE_TYPE_CU_MODULE_CREATE_INFO_NVX, .dataSize = sizeof IDM_MFX_MODULE, .pData = IDM_MFX_MODULE};
    VkResult r = nvx.create_module(f->device, &mi, NULL, &f->module);
    if (r == VK_SUCCESS) {
        VkCuFunctionCreateInfoNVX fi = {VK_STRUCTURE_TYPE_CU_FUNCTION_CREATE_INFO_NVX, .module = f->module, .pName = fg ? IDM_MFG_FUNCTION : IDM_MFX_FUNCTION};
        r = nvx.create_function(f->device, &fi, NULL, &f->function);
        if (r != VK_SUCCESS) nvx.destroy_module(f->device, f->module, NULL);
    }
    if (r != VK_SUCCESS) {
        say("%s: Kiln's MetalFX refused the feature (%d): another driver, or MetalFX not on this Mac\n", how, (int)r);
        free(f); return NOT_SUPPORTED;
    }
    if (fg) { pset_ui(p, "DLSSG.MustCallEval", 1); say("%s: feature %u: frame generation at %ux%u on MetalFX\n", how, f->id, f->w, f->h); *out = f; return OK; }
    say("%s: feature %u: render %ux%u -> output %ux%u, flags 0x%x\n", how, f->id, f->w, f->h, f->ow, f->oh, f->flags);
    *out = f;
    return OK;
}
API Result NVSDK_NGX_VULKAN_CreateFeature(VkCommandBuffer cb, unsigned feature, void *p, void **out) {
    (void)cb; return create(NULL, feature, p, out, "CreateFeature");
}
API Result NVSDK_NGX_VULKAN_CreateFeature1(VkDevice d, VkCommandBuffer cb, unsigned feature, void *p, void **out) {
    (void)cb; return create(d, feature, p, out, "CreateFeature1");
}
API Result NVSDK_NGX_VULKAN_ReleaseFeature(void *handle) {
    Feature *f = handle;
    if (!f) return INVALID_PARAMETER;
    say("feature %u released after %llu evaluations\n", f->id, (unsigned long long)f->evaluations);
    nvx.destroy_function(f->device, f->function, NULL);
    nvx.destroy_module(f->device, f->module, NULL);
    free(f);
    return OK;
}

// NVSDK_NGX_Resource_VK: an image view's info first, whose first member is the VkImageView
static uint64_t view(void *p, const char *name) {
    void *res = NULL;
    if (pget_ptr(p, name, &res) != OK || !res) return 0;
    return (uint64_t)*(VkImageView *)res;
}
static void launch(VkCommandBuffer cb, Feature *f, const void *request) {
    const void *params[1] = {request};
    VkCuLaunchInfoNVX li = {VK_STRUCTURE_TYPE_CU_LAUNCH_INFO_NVX, .function = f->function, .gridDimX = 1, .gridDimY = 1, .gridDimZ = 1,
                            .blockDimX = 1, .blockDimY = 1, .blockDimZ = 1, .paramCount = 1, .pParams = params};
    nvx.launch(cb, &li);
}
// Frame generation: the frame about to be shown (and it without its UI, when the game tags one), depth and motion in; a
// frame half way to it from the one before, and a copy of it, out. The camera is Streamline's: its position, right, up
// and forward in the world, and the projection.
static void fg_camera(void *p, IdmMfgRequest *q) {
    static const char *names[4] = {"Pos", "Right", "Up", "Fwd"};
    float v[4][3]; float *clip = NULL; bool all = true;
    for (int i = 0; i < 4; i++) for (int k = 0; k < 3; k++) {
        char n[32]; snprintf(n, sizeof n, "DLSSG.Camera%s%c", names[i], 'X' + k);
        all &= pget_f(p, n, &v[i][k]) == OK && isfinite(v[i][k]);
    }
    if (pget_ptr(p, "DLSSG.CameraViewToClip", (void **)&clip) != OK) clip = NULL;
    q->near_plane = f_or(p, "DLSSG.CameraNear", 0); q->far_plane = f_or(p, "DLSSG.CameraFar", 0);
    float fov = f_or(p, "DLSSG.CameraFOV", 0);
    if (!(fov > 0) && clip && fabsf(clip[5]) > 0) fov = 2 * atanf(1 / fabsf(clip[5]));
    if (!(fov > 0)) fov = 1;
    q->fov = fov > 10 ? fov : fov * 180 / 3.14159265f;   // (radians, degrees from some games)
    if (q->near_plane > q->far_plane && q->far_plane > 0) { float t = q->near_plane; q->near_plane = q->far_plane; q->far_plane = t; }
    if (!(q->near_plane > 0)) q->near_plane = 0.1f;
    if (!(q->far_plane > q->near_plane) || !isfinite(q->far_plane)) q->far_plane = q->near_plane * 1e5f;   // (none: at infinity)
    float len = 0; for (int k = 0; k < 3; k++) len += v[3][k] * v[3][k];
    if (!all || !clip || !(len > 0.5f) || !(fabsf(clip[11]) > 0.5f)) return;   // (no camera, or one without perspective)
    float s = clip[11] < 0 ? -1.0f : 1.0f;   // a right-handed projection looks along -z
    for (int r = 0; r < 3; r++) { q->world_to_view[r * 4] = v[1][r]; q->world_to_view[r * 4 + 1] = v[2][r]; q->world_to_view[r * 4 + 2] = s * v[3][r]; }
    for (int c = 0; c < 3; c++) for (int k = 0; k < 3; k++) q->world_to_view[12 + c] -= v[0][k] * (c == 2 ? s * v[3][k] : v[c + 1][k]);
    q->world_to_view[15] = 1;
    memcpy(q->view_to_clip, clip, sizeof q->view_to_clip);
    // MetalFX wants the projection's depth to run as the depth flag says: the near plane at 1 when reversed, else at 0
    float z = s * q->near_plane, w = z * clip[11] + clip[15], d = w != 0 ? (z * clip[10] + clip[14]) / w : 0;
    if ((d > 0.5f) != (q->depth_reversed != 0)) for (int r = 0; r < 4; r++) q->view_to_clip[r * 4 + 2] = clip[r * 4 + 3] - clip[r * 4 + 2];
    q->has_camera = 1;
}
static Result fg_evaluate(VkCommandBuffer cb, Feature *f, void *p) {
    IdmMfgRequest q = {.magic = IDM_MFG_MAGIC, .size = sizeof q};
    pset_ui(p, "DLSSG.FlushRequired", 0);
    q.backbuffer = view(p, "DLSSG.Backbuffer"); q.hudless = view(p, "DLSSG.HUDLess");
    q.depth = view(p, "DLSSG.Depth"); q.motion = view(p, "DLSSG.MVecs");
    q.interpolated = view(p, "DLSSG.OutputInterpolated"); q.real = view(p, "DLSSG.OutputReal");
    q.interpolate = ui_or(p, "DLSSG.EnableInterp", 0) != 0;
    if (q.interpolate && (!q.backbuffer || !q.depth || !q.motion || !q.interpolated)) {
        ONCE("frame generation: an input is missing (frame %llx depth %llx motion %llx output %llx)\n", (unsigned long long)q.backbuffer,
             (unsigned long long)q.depth, (unsigned long long)q.motion, (unsigned long long)q.interpolated);
        q.interpolate = 0;
    }
    q.reset = ui_or(p, "DLSSG.Reset", 0) != 0 || !f->last; q.depth_reversed = ui_or(p, "DLSSG.DepthInverted", 0) != 0;
    q.mv_scale_x = f_or(p, "DLSSG.MvecScaleX", 1); q.mv_scale_y = f_or(p, "DLSSG.MvecScaleY", 1);
    q.jitter_x = f_or(p, "DLSSG.JitterOffsetX", 0); q.jitter_y = f_or(p, "DLSSG.JitterOffsetY", 0);
    q.content_w = ui_or(p, "DLSSG.MVecsSubrectWidth", 0); q.content_h = ui_or(p, "DLSSG.MVecsSubrectHeight", 0);
    q.motion_x = ui_or(p, "DLSSG.MVecsSubrectBaseX", 0); q.motion_y = ui_or(p, "DLSSG.MVecsSubrectBaseY", 0);
    q.depth_x = ui_or(p, "DLSSG.DepthSubrectBaseX", 0); q.depth_y = ui_or(p, "DLSSG.DepthSubrectBaseY", 0);
    fg_camera(p, &q);
    q.aspect = f_or(p, "DLSSG.CameraAspectRatio", 0); if (!(q.aspect > 0)) q.aspect = f->h ? (float)f->w / f->h : 16.0f / 9;
    LARGE_INTEGER now, hz; QueryPerformanceCounter(&now); QueryPerformanceFrequency(&hz);
    q.delta = f->last ? (float)(now.QuadPart - f->last) / hz.QuadPart : 1.0f / 60;
    if (!(q.delta > 0) || q.delta > 0.25f) q.delta = 1.0f / 60;
    if (q.interpolate) { f->last = now.QuadPart; f->made++; }
    launch(cb, f, &q);
    if (!f->evaluations++ || (q.interpolate && f->made == 1))
        say("frame generation: evaluation %llu: interpolate %u, recording %u, without UI %s, real copy %s, depth and motion %ux%u, motion scale %.4f %.4f, "
            "depth reversed %u, near %.3f far %.1f fov %.1f, camera %s\n", (unsigned long long)f->evaluations, q.interpolate, ui_or(p, "DLSSG.IsRecording", 99),
            q.hudless ? "given" : "none", q.real ? "asked" : "none", q.content_w, q.content_h, q.mv_scale_x, q.mv_scale_y, q.depth_reversed, q.near_plane, q.far_plane,
            q.fov, q.has_camera ? "given" : "none");
    return OK;
}
static Result evaluate(VkCommandBuffer cb, void *handle, void *p) {
    Feature *f = handle;
    if (!cb || !f || !p) return INVALID_PARAMETER;
    if (f->feature == FRAMEGENERATION) return fg_evaluate(cb, f, p);
    IdmMfxRequest q = {.magic = IDM_MFX_MAGIC, .size = sizeof q};
    q.color = view(p, "Color"); q.depth = view(p, "Depth"); q.motion = view(p, "MotionVectors");
    q.output = view(p, "Output"); q.exposure = view(p, "ExposureTexture");
    if (!q.color || !q.depth || !q.motion || !q.output) {
        ONCE("evaluate: an input is missing (color %llx depth %llx motion %llx output %llx)\n", (unsigned long long)q.color,
             (unsigned long long)q.depth, (unsigned long long)q.motion, (unsigned long long)q.output);
        return INVALID_PARAMETER;
    }
    q.in_w = f->w; q.in_h = f->h; q.out_w = f->ow; q.out_h = f->oh;
    q.content_w = ui_or(p, "DLSS.Render.Subrect.Dimensions.Width", 0); q.content_h = ui_or(p, "DLSS.Render.Subrect.Dimensions.Height", 0);
    q.jitter_x = f_or(p, "Jitter.Offset.X", 0); q.jitter_y = f_or(p, "Jitter.Offset.Y", 0);
    q.mv_scale_x = f_or(p, "MV.Scale.X", 1); q.mv_scale_y = f_or(p, "MV.Scale.Y", 1);
    q.sharpness = f_or(p, "Sharpness", 0);
    q.pre_exposure = f_or(p, "DLSS.Pre.Exposure", 1);
    q.create_flags = f->flags;
    int r = 0; pget_i(p, "Reset", &r); q.reset = r != 0;
    launch(cb, f, &q);
    if (!f->evaluations++)
        say("feature %u: first evaluation, content %ux%u, jitter %.3f %.3f, motion scale %.3f %.3f, sharpness %.2f, pre-exposure %.2f\n",
            f->id, q.content_w, q.content_h, q.jitter_x, q.jitter_y, q.mv_scale_x, q.mv_scale_y, q.sharpness, q.pre_exposure);
    return OK;
}
API Result NVSDK_NGX_VULKAN_EvaluateFeature(VkCommandBuffer cb, void *handle, void *p, void *progress) {
    (void)progress; return evaluate(cb, handle, p);
}
API Result NVSDK_NGX_VULKAN_EvaluateFeature_C(VkCommandBuffer cb, void *handle, void *p, void *progress) {
    (void)progress; return evaluate(cb, handle, p);
}

// The Vulkan extensions NGX needs: Kiln's two NVIDIA ones, on the device
static const char *device_ext_names[] = {"VK_NVX_binary_import", "VK_NVX_image_view_handle"};
static VkExtensionProperties device_ext_props[2] = {{"VK_NVX_binary_import", 1}, {"VK_NVX_image_view_handle", 2}};
API Result NVSDK_NGX_VULKAN_RequiredExtensions(unsigned *icount, const char ***inames, unsigned *dcount, const char ***dnames) {
    if (icount) *icount = 0;
    if (inames) *inames = NULL;
    if (dcount) *dcount = 2;
    if (dnames) *dnames = device_ext_names;
    ONCE("required extensions asked: VK_NVX_binary_import, VK_NVX_image_view_handle\n");
    return OK;
}
typedef struct DiscoveryInfo { unsigned sdk; unsigned feature; } DiscoveryInfo;   // the start of NVSDK_NGX_FeatureDiscoveryInfo
typedef struct Requirement { unsigned supported; unsigned min_arch; char min_os[255]; } Requirement;
API Result NVSDK_NGX_VULKAN_GetFeatureRequirements(VkInstance in, VkPhysicalDevice pd, const DiscoveryInfo *info, Requirement *req) {
    (void)in; (void)pd;
    if (!info || !req) return INVALID_PARAMETER;
    memset(req, 0, sizeof *req);
    bool ours = info->feature == SUPERSAMPLING || (info->feature == FRAMEGENERATION && fg_on());
    req->supported = ours ? 0 : 1;   // 0 supported, 1 not
    strcpy(req->min_os, "10.0.16299.0");
    say("feature requirements asked for feature %u: %s\n", info->feature, ours ? "supported" : "not supported");
    return ours ? OK : NOT_SUPPORTED;
}
API Result NVSDK_NGX_VULKAN_GetFeatureInstanceExtensionRequirements(const DiscoveryInfo *info, uint32_t *count, VkExtensionProperties **props) {
    (void)info; if (count) *count = 0; if (props) *props = NULL; return OK;
}
API Result NVSDK_NGX_VULKAN_GetFeatureDeviceExtensionRequirements(VkInstance in, VkPhysicalDevice pd, const DiscoveryInfo *info,
                                                                  uint32_t *count, VkExtensionProperties **props) {
    (void)in; (void)pd; (void)info;
    if (count) *count = 2;
    if (props) *props = device_ext_props;
    return OK;
}
API Result NVSDK_NGX_UpdateFeature(const void *app, unsigned feature) { (void)app; (void)feature; return OK; }

BOOL WINAPI DllMain(HINSTANCE dll, DWORD reason, void *reserved) {
    (void)reserved;
    if (reason == DLL_PROCESS_ATTACH) { DisableThreadLibraryCalls(dll); say("loaded (Kiln's NGX core, DLSS on MetalFX)\n"); }
    return TRUE;
}
