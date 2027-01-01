// Kiln: the Vulkan loader's driver interface, the instance and device objects, and the functions the
// renderer of DOOM Eternal Recomp implements (called through idm_call_).
#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#include <stdarg.h>
#include <pthread.h>
#include <crt_externs.h>
#include <stdatomic.h>
#include <sys/stat.h>
#include <time.h>
#include <dlfcn.h>
#include <objc/runtime.h>
#include <mach/mach.h>
#include <sys/sysctl.h>
#include "idm.h"
#include "probe_gen.h"   // made at build from the Vulkan registry (tools/probe_gen.py): IDM_PROBE=1's lists
#define PROBE_N(a) (sizeof (a) / sizeof *(a))
_Static_assert(sizeof(VkPhysicalDeviceFeatures) == PROBE_N(probe_core) * sizeof(VkBool32), "probe_core matches VkPhysicalDeviceFeatures");
// IDM_PROBE=1 (debug, a game's whole wish list in one start): every device extension of the registry is listed, every
// feature structure the game asks for comes back all yes, the API version is 1.3, and vkCreateDevice logs every
// extension and feature the game turns on. Functions Kiln lacks get a stub that logs its first call.
// Without the variable it turns itself on when the game's own instance asks for Vulkan 1.3 or newer (id Tech 8 and Great
// Circle's engine need it and stop without; the older id Tech games ask for 1.0 or 1.1 and see no change), from that
// instance on and for the rest of the process. IDM_PROBE=0: never.
static _Atomic bool probe_auto;
static int probe_env(void) {   // -1: not set
    static int v = -2;
    if (v == -2) {
        const char *e = getenv("IDM_PROBE"); v = !e || !*e ? -1 : *e == '1';
        if (v == 1) IDM_LOG("probe: on (IDM_PROBE=1): every extension listed, every feature yes, Vulkan 1.3\n");
    }
    return v;
}
static bool probe_on(void) { int e = probe_env(); return e < 0 ? atomic_load(&probe_auto) : e; }
// Not the game's own instance: upscalers' checks run inside a game before it makes its own (NGX: no names, XeSS asks for
// 1.4), and layers that translate another interface to Vulkan, which must hear what Kiln really has.
static bool probe_helper(const VkApplicationInfo *a) {
    static const char *const other[] = {"xess", "DXVK", "vkd3d", "ANGLE", "mesa zink"};
    const char *names[2] = {a->pApplicationName, a->pEngineName};
    bool named = false;
    for (int k = 0; k < 2; k++) {
        if (!names[k] || !*names[k]) continue;
        named = true;
        for (size_t i = 0; i < sizeof other / sizeof *other; i++) if (!strncasecmp(names[k], other[i], strlen(other[i]))) return true;
    }
    return !named;
}
static void probe_game(const VkApplicationInfo *a) {
    if (!a || a->apiVersion < VK_API_VERSION_1_3 || probe_env() >= 0 || probe_helper(a)) return;
    if (!atomic_exchange(&probe_auto, true))
        IDM_LOG("probe: on by itself: '%s' asks for Vulkan %u.%u (IDM_PROBE=0: off): every extension listed, every feature yes, Vulkan 1.3\n",
                a->pApplicationName && *a->pApplicationName ? a->pApplicationName : a->pEngineName, VK_API_VERSION_MAJOR(a->apiVersion), VK_API_VERSION_MINOR(a->apiVersion));
}
bool idm_probe_on(void) { return probe_on(); }
static const ProbeFeat *probe_feat(VkStructureType s) {
    for (size_t i = 0; i < PROBE_N(probe_feats); i++) if (probe_feats[i].s == s) return &probe_feats[i];
    return NULL;
}

#define EXPORT __attribute__((visibility("default")))
#define N(a) (sizeof(a) / sizeof *(a))

// ---------------- the log ----------------
// Every line goes to standard error (Wine's output: the game's session log) and, when the app started the game, to
// one file per process (opened on its first line) in the app's Logs folder: MGT_LOGS/kiln/<date time> <program>.log. Detail lines
// (IDM_LOG=1) go only to the file. Runs outside the app (tests, scratch setups) have no MGT_LOGS: standard error only.
int idm_detail;
static FILE *log_file;
static _Atomic long log_bytes;
static const char *program_name(void) {
    static char name[128];
    char **argv = *_NSGetArgv(); int argc = *_NSGetArgc();
    for (int i = 0; i < argc && argv[i]; i++) {
        size_t n = strlen(argv[i]);
        if (n > 4 && !strcasecmp(argv[i] + n - 4, ".exe")) {
            const char *b = argv[i];
            for (const char *q = argv[i]; *q; q++) if (*q == '/' || *q == '\\') b = q + 1;
            snprintf(name, sizeof name, "%s", b);
            return name;
        }
    }
    snprintf(name, sizeof name, "%s", getprogname());
    return name;
}
const char *idm_program_name(void) { return program_name(); }
#ifndef KILN_VERSION
#define KILN_VERSION "MGT Kiln (no version: not built by build.sh)"
#endif
__attribute__((constructor)) static void log_init(void) {
    const char *d = getenv("IDM_LOG");
    idm_detail = d && *d && strcmp(d, "0");
}
static void log_open(void) {   // on the first line: a process that only lists the GPU leaves no file
    const char *logs = getenv("MGT_LOGS");
    struct stat sb;
    if (!logs || !*logs || stat(logs, &sb) || !S_ISDIR(sb.st_mode)) return;
    char dir[1024], path[1300], when[32];
    snprintf(dir, sizeof dir, "%s/kiln", logs);
    mkdir(dir, 0755);
    time_t now = time(NULL); struct tm tm; localtime_r(&now, &tm);
    strftime(when, sizeof when, "%Y-%m-%d %H-%M-%S", &tm);
    const char *prog = program_name();
    // Wine's own programs load the driver only to list the GPU: no file of theirs (their lines stay in the session log)
    static const char *const wine_own[] = {"explorer.exe", "services.exe", "winedevice.exe", "wineboot.exe", "plugplay.exe",
                                           "svchost.exe", "rpcss.exe", "conhost.exe", "start.exe"};
    for (size_t i = 0; i < N(wine_own); i++) if (!strcasecmp(prog, wine_own[i])) return;
    char safe[128]; size_t k = 0;
    for (const char *q = prog; *q && k + 1 < sizeof safe; q++) safe[k++] = (*q == '/' || *q == ':') ? '_' : *q;
    safe[k] = 0;
    snprintf(path, sizeof path, "%s/%s %s (%d).log", dir, when, safe, (int)getpid());
    log_file = fopen(path, "a");
    if (log_file) fprintf(log_file, "[kiln] %s, %s, process %d, detail lines %s (IDM_LOG)\n", KILN_VERSION, prog, (int)getpid(), idm_detail ? "on" : "off");
}
static void log_write(const char *line, bool to_stderr) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, log_open);
    if (to_stderr || !log_file) fputs(line, stderr);
    if (!log_file) return;
    long n = (long)strlen(line), limit = 64l << 20;   // a runaway log stops at 64 MB
    long before = atomic_fetch_add(&log_bytes, n);
    if (before >= limit) return;
    fputs(line, log_file);
    if (before + n >= limit) fputs("[kiln] log full (64 MB): no more lines\n", log_file);
    fflush(log_file);
}
void rt_log(const char *fmt, ...) {
    char line[2048];
    va_list ap; va_start(ap, fmt); vsnprintf(line, sizeof line, fmt, ap); va_end(ap);
    log_write(line, true);
}
void idm_log_detail(const char *fmt, ...) {
    char line[2048];
    va_list ap; va_start(ap, fmt); vsnprintf(line, sizeof line, fmt, ap); va_end(ap);
    log_write(line, false);
}
uint64_t guest_call(CPU *c, uint64_t addr, int nargs, const uint64_t *args) {
    (void)c; (void)nargs; (void)args;
    IDM_ONCE(4, "guest_call(0x%llx): an engine-side path ran in the driver\n", (unsigned long long)addr);
    return 0;
}

// the renderer's functions take a CPU: the first four arguments in rcx, rdx, r8, r9, the rest on its stack
uint64_t idm_call_(void (*fn)(CPU *), const uint64_t *a, int n) {
    CPU c;
    memset(&c, 0, offsetof(CPU, stack));
    c.rsp = (uint64_t)(uintptr_t)c.stack;
    if (n > 0) c.rcx = a[0];
    if (n > 1) c.rdx = a[1];
    if (n > 2) c.r8 = a[2];
    if (n > 3) c.r9 = a[3];
    for (int i = 4; i < n && i < 15; i++) c.stack[1 + i] = a[i];
    @autoreleasepool { fn(&c); }
    return c.rax;
}

// ---------------- what the renderer's files name but the driver does not build ----------------
// (the engine's window and HDR state, the trap table)
void *rt_window_metal_layer(uint64_t hwnd) { (void)hwnd; return NULL; }
uint64_t rt_last_surface_hwnd;
float rn_hdr_max_nits = 1000, rn_hdr_min_nits = 0.001f;   // vkSetHdrMetadataEXT (the renderer) changes them
uint64_t rn_entry(const char *command) { (void)command; return 0; }

// ---------------- instance ----------------
static VkResult VKAPI_CALL idm_EnumerateInstanceVersion(uint32_t *v) { *v = VK_API_VERSION_1_2; return VK_SUCCESS; }
static VkResult VKAPI_CALL idm_EnumerateInstanceExtensionProperties(const char *layer, uint32_t *count, VkExtensionProperties *p) {
    return (VkResult)IDM_CALL(vkEnumerateInstanceExtensionProperties, U(layer), U(count), U(p));
}
static VkResult VKAPI_CALL idm_EnumerateInstanceLayerProperties(uint32_t *count, VkLayerProperties *p) { (void)p; *count = 0; return VK_SUCCESS; }

static int dlss_on(void);
static void chain_seen(const char *what, const void *next);
static IdmPhys the_phys;
static VkResult VKAPI_CALL idm_CreateInstance(const VkInstanceCreateInfo *ci, const VkAllocationCallbacks *a, VkInstance *out) {
    (void)a;
    uint64_t token = 0;
    for (uint32_t i = 0; dlss_on() && i < ci->enabledExtensionCount; i++)
        IDM_LOG("dlss check: instance '%s' enables %s\n",
                ci->pApplicationInfo && ci->pApplicationInfo->pApplicationName ? ci->pApplicationInfo->pApplicationName : "",
                ci->ppEnabledExtensionNames[i]);
    VkResult r = (VkResult)IDM_CALL(vkCreateInstance, U(ci), 0, U(&token));
    if (r) return r;
    IdmInstance *in = calloc(1, sizeof *in);
    in->magic = IDM_MAGIC;
    in->api = ci->pApplicationInfo ? ci->pApplicationInfo->apiVersion : VK_API_VERSION_1_0;
    the_phys.magic = IDM_MAGIC; the_phys.inst = in;
    IDM_LOG("instance: '%s', Vulkan %u.%u asked; Metal device %s\n",
            ci->pApplicationInfo && ci->pApplicationInfo->pApplicationName ? ci->pApplicationInfo->pApplicationName : "",
            VK_API_VERSION_MAJOR(in->api), VK_API_VERSION_MINOR(in->api), rn_gpu.name);
    probe_game(ci->pApplicationInfo);
    *out = (VkInstance)in;
    return VK_SUCCESS;
}
static void VKAPI_CALL idm_DestroyInstance(VkInstance in, const VkAllocationCallbacks *a) { (void)a; free(in); }
static VkResult VKAPI_CALL idm_EnumeratePhysicalDevices(VkInstance in, uint32_t *count, VkPhysicalDevice *out) {
    (void)in;
    if (!rn_m4) {   // Metal 4 only (rn_device.m decides it from the GPU); no other device is offered
        IDM_ONCE(1, "this GPU has no Metal 4 (MTLGPUFamilyMetal4): this driver offers no device\n");
        *count = 0; return VK_SUCCESS;
    }
    if (!out) { *count = 1; return VK_SUCCESS; }
    if (!*count) return VK_INCOMPLETE;
    the_phys.magic = IDM_MAGIC;
    out[0] = (VkPhysicalDevice)&the_phys; *count = 1;
    return VK_SUCCESS;
}

// ---------------- physical device ----------------
// ---- DLSS, step 1 (a check): what a game needs before it starts NVIDIA's NGX. IDM_DLSS=1 offers the two NVIDIA
// extensions NGX's Vulkan side uses (VK_NVX_binary_import, VK_NVX_image_view_handle) and the rest of NGX's list
// (VK_EXT_buffer_device_address); with Kiln's own NGX
// core they run DLSS on MetalFX (metalfx.m), any other module is refused. IDM_VENDOR=10de shows NVIDIA's vendor id (and an RTX 4080's device id, as the app shows on Mullion)
// to find out whether a game also checks that. Without either, nothing changes.
static int dlss_on(void) { static int on = -1; if (on < 0) { const char *e = getenv("IDM_DLSS"); on = e && !strcmp(e, "1"); } return on; }
static uint32_t shown_vendor(void) {
    static int64_t v = -1;
    if (v < 0) { const char *e = getenv("IDM_VENDOR"); v = e && *e ? (int64_t)strtoul(e, NULL, 16) : 0; }
    return (uint32_t)v;
}
// NVIDIA's: the whole description says so, as on Mullion (an RTX 4080; driver 999.99, what Mullion's NVAPI and
// dxvk-nvapi report for a driver that is not NVIDIA's: above any minimum a game asks for). NVIDIA's Vulkan driver
// version is major << 22 | minor << 14.
#define NV_DRIVER_VERSION ((999u << 22) | (99u << 14))
static void show_vendor(VkPhysicalDeviceProperties *p) {
    uint32_t v = shown_vendor();
    if (!v) return;
    p->vendorID = v;
    if (v == 0x10de) {
        p->deviceID = 0x2704;
        p->driverVersion = NV_DRIVER_VERSION;
        snprintf(p->deviceName, sizeof p->deviceName, "NVIDIA GeForce RTX 4080");
    } else if (v == 0x1002) {   // AMD's: the RX 6800 XT the app's "High-end AMD" PC shows to Windows (2026-12-10, DOOM:
        p->deviceID = 0x73bf;   // The Dark Ages, the AMD route MageVK documents); AMD's Vulkan version 2.0.342
        p->driverVersion = (2u << 22) | (0u << 12) | 342u;
        p->deviceType = VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU;
        snprintf(p->deviceName, sizeof p->deviceName, "AMD Radeon RX 6800 XT");
    }
    IDM_ONCE(1, "dlss check: device shown as '%s', vendor %04x, device %04x, driver version %08x (IDM_VENDOR)\n",
             p->deviceName, p->vendorID, p->deviceID, p->driverVersion);
}
static void show_driver(VkDriverId *id, char *name, char *info) {
    if (shown_vendor() == 0x1002) {   // AMD's own Windows driver, as a Radeon on Windows reports it
        *id = VK_DRIVER_ID_AMD_PROPRIETARY;
        snprintf(name, VK_MAX_DRIVER_NAME_SIZE, "AMD proprietary driver");
        snprintf(info, VK_MAX_DRIVER_INFO_SIZE, "25.10.2");
        return;
    }
    if (shown_vendor() != 0x10de) return;
    *id = VK_DRIVER_ID_NVIDIA_PROPRIETARY;
    snprintf(name, VK_MAX_DRIVER_NAME_SIZE, "NVIDIA");
    snprintf(info, VK_MAX_DRIVER_INFO_SIZE, "999.99");
}
static void VKAPI_CALL idm_GetPhysicalDeviceProperties(VkPhysicalDevice pd, VkPhysicalDeviceProperties *p) {
    IDM_CALL(vkGetPhysicalDeviceProperties, U(pd), U(p)); show_vendor(p);
    if (probe_on()) p->apiVersion = VK_API_VERSION_1_3;
    IDM_ONCE(4, "dlss check: the game reads the device's properties (vendor %04x)\n", p->vendorID);
}
// Mesh shaders (VK_EXT_mesh_shader; VK_NV_mesh_shader with the NVIDIA identity, its shaders rewritten as EXT's:
// nvmesh.cpp): Metal's mesh pipelines, from the M3 on (Apple family 9: indirect mesh draws). IDM_NO_MESH=1: not offered.
bool idm_mesh_on(void) {
    static int on = -1;
    if (on < 0) { const char *e = getenv("IDM_NO_MESH"); on = rn_family(9) && !(e && !strcmp(e, "1")); }
    return on;
}
// the limits (as MoltenVK's mesh shader work, Apache-2.0, works them out): Metal's mesh grid per GPU family, 16 bits a
// dimension; 16 KB of payload; 256 vertices and 512 primitives; SPIRV-Cross stages the outputs, their counts and each
// primitive's indices in threadgroup memory beside the shader's own, so shared and output memory split the rest
static void mesh_props(void *s, const VkPhysicalDeviceLimits *lim) {
    VkPhysicalDeviceMeshShaderPropertiesEXT *m = s;
    uint32_t grid = rn_family(10) ? (1u << 22) - 1 : (1u << 20) - 1, payload = 16384, verts = 256, prims = 512;
    uint32_t mesh_shared = (lim->maxComputeSharedMemorySize - 8 - prims * 16) / 2, task_shared = lim->maxComputeSharedMemorySize - 16;
    for (int i = 0; i < 3; i++) {
        m->maxTaskWorkGroupCount[i] = lim->maxComputeWorkGroupCount[i];
        m->maxTaskWorkGroupSize[i] = m->maxMeshWorkGroupSize[i] = lim->maxComputeWorkGroupSize[i];
        m->maxMeshWorkGroupCount[i] = MIN(grid, 65535u);
    }
    m->maxTaskWorkGroupTotalCount = 0xffffffffu;
    m->maxTaskWorkGroupInvocations = m->maxMeshWorkGroupInvocations = lim->maxComputeWorkGroupInvocations;
    m->maxTaskPayloadSize = payload;
    m->maxTaskSharedMemorySize = task_shared;
    m->maxTaskPayloadAndSharedMemorySize = payload + task_shared;
    m->maxMeshSharedMemorySize = m->maxMeshOutputMemorySize = mesh_shared;
    m->maxMeshPayloadAndSharedMemorySize = m->maxMeshPayloadAndOutputMemorySize = payload + mesh_shared;
    m->maxMeshWorkGroupTotalCount = grid;
    m->maxMeshOutputComponents = lim->maxVertexOutputComponents;
    m->maxMeshOutputVertices = verts;
    m->maxMeshOutputPrimitives = prims;
    m->maxMeshOutputLayers = lim->maxFramebufferLayers;
    m->maxMeshMultiviewViewCount = 1;
    m->meshOutputPerVertexGranularity = m->meshOutputPerPrimitiveGranularity = 1;
    m->maxPreferredTaskWorkGroupInvocations = m->maxPreferredMeshWorkGroupInvocations = 32;
    m->prefersLocalInvocationVertexOutput = m->prefersLocalInvocationPrimitiveOutput = VK_FALSE;
    m->prefersCompactVertexOutput = m->prefersCompactPrimitiveOutput = VK_FALSE;
}
// NV's: one dimension of workgroups (vkCmdDrawMeshTasksNV's count, at most 65535: an indirect draw with a task shader
// starts that many, cmd.m); 256 primitives (NV's own index array is 3 per primitive: the most shaders ask for)
static void mesh_props_nv(void *s) {
    VkPhysicalDeviceMeshShaderPropertiesNV *m = s;
    m->maxDrawMeshTasksCount = 65535;
    m->maxTaskWorkGroupInvocations = m->maxMeshWorkGroupInvocations = 1024;
    m->maxTaskWorkGroupSize[0] = m->maxMeshWorkGroupSize[0] = 1024;
    m->maxTaskWorkGroupSize[1] = m->maxTaskWorkGroupSize[2] = m->maxMeshWorkGroupSize[1] = m->maxMeshWorkGroupSize[2] = 1;
    m->maxTaskTotalMemorySize = m->maxMeshTotalMemorySize = 16384;
    m->maxTaskOutputCount = 65535;
    m->maxMeshOutputVertices = 256;
    m->maxMeshOutputPrimitives = 256;
    m->maxMeshMultiviewViewCount = 1;
    m->meshOutputPerVertexGranularity = m->meshOutputPerPrimitiveGranularity = 1;
}
// VK_NV_ray_tracing's (rtnv.m): the renderer's KHR values (rn_device.m)
static void rt_props_nv(void *s) {
    VkPhysicalDeviceRayTracingPropertiesNV *p = s;
    p->shaderGroupHandleSize = 32; p->maxRecursionDepth = 1; p->maxShaderGroupStride = 4096; p->shaderGroupBaseAlignment = 64;
    p->maxGeometryCount = 1u << 24; p->maxInstanceCount = 1u << 24; p->maxTriangleCount = 1u << 29;
    p->maxDescriptorSetAccelerationStructures = 16;
    IDM_ONCE(2, "rt: the game reads VK_NV_ray_tracing's properties\n");
}
// The subgroup size: Apple GPUs run 32-wide SIMD groups. Vulkan 1.3 (what Kiln says with IDM_PROBE=1) and
// VK_EXT_subgroup_size_control ask for the smallest and largest subgroup size in their own structures; the renderer
// left them as the game gave them (DOOM: The Dark Ages asks for 1000225000), so a game that picks its wave size from
// them read nothing (or AMD's 64 it may assume with the AMD identity). Answered: 32 and 32, 32 subgroups in a
// workgroup of 1024, compute may name the size. IDM_SUBGROUP_PROPS=0: left as before; what the game gave is logged.
static bool subgroup_props_on(void) {
    static int on = -1;
    if (on < 0) { const char *e = getenv("IDM_SUBGROUP_PROPS"); on = !(e && *e == '0'); IDM_LOG("subgroup size: %s (IDM_SUBGROUP_PROPS)\n", on ? "answered 32" : "left as the game gives it"); }
    return on;
}
// The stages with subgroup operations: Kiln's own three, the ray tracing stages when ray tracing is on (Kiln runs a
// ray tracing pipeline as one compute kernel: the operations are the compute kernel's SIMD-group functions), task and
// mesh when mesh shaders are on. Indiana Jones and the Great Circle refuses to start without the ray tracing stages
// ("Could not find support for required subgroup RT stages", 2026-12-10).
static VkShaderStageFlags subgroup_stages(void) {
    VkShaderStageFlags f = VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT | VK_SHADER_STAGE_COMPUTE_BIT;
    if (rn_rt_enabled()) f |= VK_SHADER_STAGE_RAYGEN_BIT_KHR | VK_SHADER_STAGE_ANY_HIT_BIT_KHR | VK_SHADER_STAGE_CLOSEST_HIT_BIT_KHR |
                              VK_SHADER_STAGE_MISS_BIT_KHR | VK_SHADER_STAGE_INTERSECTION_BIT_KHR | VK_SHADER_STAGE_CALLABLE_BIT_KHR;
    if (idm_mesh_on()) f |= VK_SHADER_STAGE_TASK_BIT_EXT | VK_SHADER_STAGE_MESH_BIT_EXT;
    return f;
}
static VkPhysicalDevice props_pd;   // (the device the properties are asked for: the 1.1 structure is filled from the renderer's own)
static void subgroup_props(VkBaseOutStructure *s) {
    if (s->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SUBGROUP_SIZE_CONTROL_PROPERTIES) {
        VkPhysicalDeviceSubgroupSizeControlProperties *p = (VkPhysicalDeviceSubgroupSizeControlProperties *)s;
        IDM_ONCE(4, "subgroup size control properties as the game gave them: min %u, max %u, %u in a workgroup, stages 0x%x\n",
                 p->minSubgroupSize, p->maxSubgroupSize, p->maxComputeWorkgroupSubgroups, p->requiredSubgroupSizeStages);
        if (!subgroup_props_on()) return;
        p->minSubgroupSize = p->maxSubgroupSize = 32; p->maxComputeWorkgroupSubgroups = 1024 / 32;
        p->requiredSubgroupSizeStages = VK_SHADER_STAGE_COMPUTE_BIT;
    } else if (s->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_PROPERTIES) {
        VkPhysicalDeviceVulkan13Properties *p = (VkPhysicalDeviceVulkan13Properties *)s;
        IDM_ONCE(4, "Vulkan 1.3 properties as the game gave them: subgroup size min %u, max %u\n", p->minSubgroupSize, p->maxSubgroupSize);
        if (!subgroup_props_on()) return;
        p->minSubgroupSize = p->maxSubgroupSize = 32; p->maxComputeWorkgroupSubgroups = 1024 / 32;
        p->requiredSubgroupSizeStages = VK_SHADER_STAGE_COMPUTE_BIT;
    } else if (s->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_PROPERTIES) {
        VkPhysicalDeviceVulkan11Properties *p = (VkPhysicalDeviceVulkan11Properties *)s;
        IDM_ONCE(4, "Vulkan 1.1 properties as the game gave them: subgroup size %u, stages 0x%x, operations 0x%x\n", p->subgroupSize,
                 p->subgroupSupportedStages, p->subgroupSupportedOperations);
        if (!subgroup_props_on()) return;
        // the whole structure, from the separate structures it stands for (as the renderer answers them)
        VkPhysicalDeviceSubgroupProperties sg = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SUBGROUP_PROPERTIES};
        VkPhysicalDeviceMaintenance3Properties m3 = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MAINTENANCE_3_PROPERTIES, .pNext = &sg};
        VkPhysicalDeviceIDProperties id = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ID_PROPERTIES, .pNext = &m3};
        VkPhysicalDeviceProperties2 p2 = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2, .pNext = &id};
        if (props_pd) IDM_CALL(vkGetPhysicalDeviceProperties2, U(props_pd), U(&p2));
        memcpy(p->deviceUUID, id.deviceUUID, VK_UUID_SIZE); memcpy(p->driverUUID, id.driverUUID, VK_UUID_SIZE);
        memset(p->deviceLUID, 0, VK_LUID_SIZE); p->deviceNodeMask = 0; p->deviceLUIDValid = VK_FALSE;
        p->subgroupSize = 32;
        p->subgroupSupportedStages = subgroup_stages();
        p->subgroupSupportedOperations = VK_SUBGROUP_FEATURE_BASIC_BIT | VK_SUBGROUP_FEATURE_VOTE_BIT | VK_SUBGROUP_FEATURE_BALLOT_BIT |
                                         VK_SUBGROUP_FEATURE_ARITHMETIC_BIT | VK_SUBGROUP_FEATURE_SHUFFLE_BIT |
                                         VK_SUBGROUP_FEATURE_SHUFFLE_RELATIVE_BIT | VK_SUBGROUP_FEATURE_QUAD_BIT;
        p->subgroupQuadOperationsInAllStages = VK_FALSE;
        p->pointClippingBehavior = VK_POINT_CLIPPING_BEHAVIOR_ALL_CLIP_PLANES;
        p->maxMultiviewViewCount = 6; p->maxMultiviewInstanceIndex = (1u << 27) - 1;   // (Vulkan 1.1's least)
        p->protectedNoFault = VK_FALSE;
        p->maxPerSetDescriptors = m3.maxPerSetDescriptors ? m3.maxPerSetDescriptors : 1u << 20;
        p->maxMemoryAllocationSize = m3.maxMemoryAllocationSize ? m3.maxMemoryAllocationSize : 1ull << 32;
    } else if (s->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SUBGROUP_PROPERTIES) {
        if (subgroup_props_on()) ((VkPhysicalDeviceSubgroupProperties *)s)->supportedStages = subgroup_stages();
    }
}
static void VKAPI_CALL idm_GetPhysicalDeviceProperties2(VkPhysicalDevice pd, VkPhysicalDeviceProperties2 *p) {
    chain_seen("properties", p->pNext);
    IDM_CALL(vkGetPhysicalDeviceProperties2, U(pd), U(p)); show_vendor(&p->properties);
    if (probe_on()) p->properties.apiVersion = VK_API_VERSION_1_3;
    props_pd = pd;
    for (VkBaseOutStructure *s = (VkBaseOutStructure *)p->pNext; s; s = s->pNext) {
        if (s->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRIVER_PROPERTIES) {
            VkPhysicalDeviceDriverProperties *d = (VkPhysicalDeviceDriverProperties *)s; show_driver(&d->driverID, d->driverName, d->driverInfo);
        } else if (s->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_PROPERTIES) {
            VkPhysicalDeviceVulkan12Properties *d = (VkPhysicalDeviceVulkan12Properties *)s; show_driver(&d->driverID, d->driverName, d->driverInfo);
            // min/max samplers (the renderer's patch 0020): on the one-channel formats, each channel by itself
            d->filterMinmaxSingleComponentFormats = VK_TRUE; d->filterMinmaxImageComponentMapping = VK_FALSE;
        } else if (s->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SAMPLER_FILTER_MINMAX_PROPERTIES) {
            VkPhysicalDeviceSamplerFilterMinmaxProperties *d = (VkPhysicalDeviceSamplerFilterMinmaxProperties *)s;
            d->filterMinmaxSingleComponentFormats = VK_TRUE; d->filterMinmaxImageComponentMapping = VK_FALSE;
        } else if (s->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MESH_SHADER_PROPERTIES_EXT && idm_mesh_on()) mesh_props(s, &p->properties.limits);
        else if (s->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MESH_SHADER_PROPERTIES_NV && idm_mesh_on()) mesh_props_nv(s);
        else if (s->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_RAY_TRACING_PROPERTIES_NV && rn_rt_enabled()) rt_props_nv(s);
        else subgroup_props(s);
    }
    IDM_ONCE(4, "dlss check: the game reads the device's properties 2 (vendor %04x)\n", p->properties.vendorID);
}
// the DLSS check: each kind of structure the game asks for, once (logged for the diagnosis, nothing changed)
static void chain_seen(const char *what, const void *next) {
    static _Atomic uint64_t seen[64]; static _Atomic int n;
    if (!dlss_on()) return;
    for (const VkBaseOutStructure *s = next; s; s = s->pNext) {
        uint64_t k = (uint64_t)s->sType << 1 | (what[0] == 'f');
        bool known = false;
        for (int i = 0; i < MIN(n, 64); i++) if (seen[i] == k) { known = true; break; }
        if (known) continue;
        int i = n++; if (i < 64) seen[i] = k;
        IDM_LOG("dlss check: the game asks for %s structure %d\n", what, (int)s->sType);
    }
}
// Vulkan 1.2's features structure, answered with what Kiln says through the separate structures it stands for
// (descriptor indexing, float16/int8, 8-bit storage, buffer addresses) and min/max samplers; the rest (timeline semaphores, draw indirect
// count, host query reset ...) no. Asked for by Streamline and XeSS (DOOM: The Dark Ages, 2026-12-09).
static void features12(VkPhysicalDevice pd, VkPhysicalDeviceVulkan12Features *v) {
    VkPhysicalDeviceBufferDeviceAddressFeatures bda = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_BUFFER_DEVICE_ADDRESS_FEATURES};
    VkPhysicalDevice8BitStorageFeatures s8 = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_8BIT_STORAGE_FEATURES, .pNext = &bda};
    VkPhysicalDeviceShaderFloat16Int8Features fi = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SHADER_FLOAT16_INT8_FEATURES, .pNext = &s8};
    VkPhysicalDeviceDescriptorIndexingFeatures di = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DESCRIPTOR_INDEXING_FEATURES, .pNext = &fi};
    VkPhysicalDeviceFeatures2 f2 = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2, .pNext = &di};
    IDM_CALL(vkGetPhysicalDeviceFeatures2, U(pd), U(&f2));
    void *next = v->pNext;
    memset((char *)v + offsetof(VkPhysicalDeviceVulkan12Features, samplerMirrorClampToEdge), 0,
           sizeof *v - offsetof(VkPhysicalDeviceVulkan12Features, samplerMirrorClampToEdge));
    v->pNext = next;
    v->storageBuffer8BitAccess = s8.storageBuffer8BitAccess; v->uniformAndStorageBuffer8BitAccess = s8.uniformAndStorageBuffer8BitAccess;
    v->storagePushConstant8 = s8.storagePushConstant8;
    v->shaderFloat16 = fi.shaderFloat16; v->shaderInt8 = fi.shaderInt8;
    v->descriptorIndexing = di.runtimeDescriptorArray;
#define DI(x) v->x = di.x
    DI(shaderInputAttachmentArrayDynamicIndexing); DI(shaderUniformTexelBufferArrayDynamicIndexing); DI(shaderStorageTexelBufferArrayDynamicIndexing);
    DI(shaderUniformBufferArrayNonUniformIndexing); DI(shaderSampledImageArrayNonUniformIndexing); DI(shaderStorageBufferArrayNonUniformIndexing);
    DI(shaderStorageImageArrayNonUniformIndexing); DI(shaderInputAttachmentArrayNonUniformIndexing); DI(shaderUniformTexelBufferArrayNonUniformIndexing);
    DI(shaderStorageTexelBufferArrayNonUniformIndexing); DI(descriptorBindingUniformBufferUpdateAfterBind); DI(descriptorBindingSampledImageUpdateAfterBind);
    DI(descriptorBindingStorageImageUpdateAfterBind); DI(descriptorBindingStorageBufferUpdateAfterBind); DI(descriptorBindingUniformTexelBufferUpdateAfterBind);
    DI(descriptorBindingStorageTexelBufferUpdateAfterBind); DI(descriptorBindingUpdateUnusedWhilePending); DI(descriptorBindingPartiallyBound);
    DI(descriptorBindingVariableDescriptorCount); DI(runtimeDescriptorArray);
#undef DI
    v->bufferDeviceAddress = VK_TRUE;   // (buffer addresses are Metal's own, with or without ray tracing: idm_GetBufferDeviceAddress)
    v->samplerFilterMinmax = VK_TRUE;   // min/max samplers: read by the renderer's vkCreateSampler (patch 0020)
    IDM_ONCE(2, "features: Vulkan 1.2's structure answered (descriptor indexing %d, float16 %d, int8 %d, buffer addresses %d; timeline semaphores 0)\n",
             v->descriptorIndexing, v->shaderFloat16, v->shaderInt8, v->bufferDeviceAddress);
}
static bool alias_on(void);   // (below: IDM_ALIAS=0)
static bool corners_on(void); // (below, with the GPU probes: a triangle's corner values)
// IDM_RT=0 (or before an M3) holds in probe mode too: no ray tracing extension is listed and their features say no.
// Listed from the registry with every feature yes, while Kiln gave none of the functions, they left a game half in
// its ray tracing path (DOOM: The Dark Ages made its device without them, then called a function it did not have)
static bool rt_name(const char *name) {
    return name && (strcasestr(name, "ray_tracing") || strcasestr(name, "raytracing") || strcasestr(name, "ray_query") || strcasestr(name, "rayquery") ||
                    strcasestr(name, "acceleration_structure") || strcasestr(name, "accelerationstructure") || strcasestr(name, "deferred_host_operations"));
}
static void probe_features(VkPhysicalDeviceFeatures2 *f) {
    VkBool32 *core = (VkBool32 *)&f->features;
    for (size_t i = 0; i < N(probe_core); i++) core[i] = VK_TRUE;
    for (VkBaseOutStructure *s = (VkBaseOutStructure *)f->pNext; s; s = s->pNext) {
        const ProbeFeat *pf = probe_feat(s->sType);
        if (!pf) { IDM_LOG("probe: the game asks for features structure %d (not in the registry's list): left as it is\n", (int)s->sType); continue; }
        VkBool32 *b = (VkBool32 *)((char *)s + sizeof(VkBaseOutStructure));
        bool no_rt = !rn_rt_enabled() && rt_name(pf->name);
        bool no_cv = strcasestr(pf->name, "barycentric") && !corners_on();
        bool yes = (s->sType != VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DEDICATED_ALLOCATION_IMAGE_ALIASING_FEATURES_NV || alias_on()) && !no_rt && !no_cv;
        for (uint32_t i = 0; i < pf->nfield; i++) b[i] = yes ? VK_TRUE : VK_FALSE;
        static const ProbeFeat *said[512]; static int nsaid; bool known = false;
        for (int i = 0; i < nsaid; i++) if (said[i] == pf) known = true;
        if (!known && nsaid < 512) { said[nsaid++] = pf; IDM_LOG("probe: the game asks for %s: all %s\n", pf->name, yes ? "yes" : no_rt ? "no (ray tracing is off)" : no_cv ? "no (this GPU does not give a triangle's corner values)" : "no (IDM_ALIAS=0)"); }
    }
}
static bool fg_on(void);
static void VKAPI_CALL idm_GetPhysicalDeviceFeatures2(VkPhysicalDevice pd, VkPhysicalDeviceFeatures2 *f) {
    chain_seen("features", f->pNext);
    IDM_CALL(vkGetPhysicalDeviceFeatures2, U(pd), U(f));
    for (VkBaseOutStructure *s = (VkBaseOutStructure *)f->pNext; s; s = s->pNext)
        if (s->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES) features12(pd, (VkPhysicalDeviceVulkan12Features *)s);
        else if (s->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES) ((VkPhysicalDeviceVulkan13Features *)s)->dynamicRendering = VK_TRUE;
        else if (s->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_BUFFER_DEVICE_ADDRESS_FEATURES)   // (the renderer says yes only with ray tracing)
            ((VkPhysicalDeviceBufferDeviceAddressFeatures *)s)->bufferDeviceAddress = VK_TRUE;
        else if (s->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DYNAMIC_RENDERING_FEATURES) ((VkPhysicalDeviceDynamicRenderingFeatures *)s)->dynamicRendering = VK_TRUE;
        else if (s->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SUBGROUP_SIZE_CONTROL_FEATURES)
            IDM_ONCE(4, "subgroup size control features told: control %u, full subgroups %u\n", ((VkPhysicalDeviceSubgroupSizeControlFeatures *)s)->subgroupSizeControl,
                     ((VkPhysicalDeviceSubgroupSizeControlFeatures *)s)->computeFullSubgroups);
    for (VkBaseOutStructure *s = (VkBaseOutStructure *)f->pNext; s; s = s->pNext)
        if (s->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MESH_SHADER_FEATURES_EXT) {
            VkPhysicalDeviceMeshShaderFeaturesEXT *m = (VkPhysicalDeviceMeshShaderFeaturesEXT *)s;
            m->taskShader = m->meshShader = idm_mesh_on();
            m->multiviewMeshShader = m->primitiveFragmentShadingRateMeshShader = m->meshShaderQueries = VK_FALSE;
        } else if (s->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MESH_SHADER_FEATURES_NV) {
            VkPhysicalDeviceMeshShaderFeaturesNV *m = (VkPhysicalDeviceMeshShaderFeaturesNV *)s;
            m->taskShader = m->meshShader = idm_mesh_on() && shown_vendor() == 0x10de;
            IDM_ONCE(2, "mesh shaders: the game asks for NV's features: %s\n", m->meshShader ? "yes" : "no");
        }
    for (VkBaseOutStructure *s = (VkBaseOutStructure *)f->pNext; dlss_on() && s; s = s->pNext)
        if (s->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_BUFFER_DEVICE_ADDRESS_FEATURES_EXT) {
            VkPhysicalDeviceBufferDeviceAddressFeaturesEXT *b = (VkPhysicalDeviceBufferDeviceAddressFeaturesEXT *)s;
            b->bufferDeviceAddress = VK_TRUE; b->bufferDeviceAddressCaptureReplay = b->bufferDeviceAddressMultiDevice = VK_FALSE;
            IDM_ONCE(1, "dlss check: the game asks whether buffer addresses (VK_EXT_buffer_device_address) are there: yes\n");
        }
    if (probe_on()) probe_features(f);
    for (VkBaseOutStructure *s = (VkBaseOutStructure *)f->pNext; fg_on() && s; s = s->pNext)   // what NVIDIA's plugin asks before a game's own instance exists
        if (s->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_OPTICAL_FLOW_FEATURES_NV) { ((VkPhysicalDeviceOpticalFlowFeaturesNV *)s)->opticalFlow = VK_TRUE; IDM_ONCE(1, "optical flow: told as there (frame generation)\n"); }
        else if (s->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SYNCHRONIZATION_2_FEATURES) ((VkPhysicalDeviceSynchronization2Features *)s)->synchronization2 = VK_TRUE;
}
// buffer device addresses (VK_KHR_buffer_device_address with ray tracing, VK_EXT_buffer_device_address on NGX's list):
// the buffer's Metal address (rn_rt.m, which keeps each address it gives so builds find the buffer again)
static VkDeviceAddress VKAPI_CALL idm_GetBufferDeviceAddress(VkDevice d, const VkBufferDeviceAddressInfo *i) {
    VkDeviceAddress a = IDM_CALL(vkGetBufferDeviceAddress, U(d), U(i));
    IDM_ONCE(2, "buffer device address asked for: 0x%llx\n", (unsigned long long)a);
    return a;
}
static void VKAPI_CALL idm_GetPhysicalDeviceFeatures(VkPhysicalDevice pd, VkPhysicalDeviceFeatures *f) {
    VkPhysicalDeviceFeatures2 f2 = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2};
    idm_GetPhysicalDeviceFeatures2(pd, &f2);
    *f = f2.features;
}
static void VKAPI_CALL idm_GetPhysicalDeviceFormatProperties(VkPhysicalDevice pd, VkFormat f, VkFormatProperties *p) {
    IDM_CALL(vkGetPhysicalDeviceFormatProperties, U(pd), (uint64_t)f, U(p));
    idm_rt_gate_format("vkGetPhysicalDeviceFormatProperties", f, p->bufferFeatures);
}
static void VKAPI_CALL idm_GetPhysicalDeviceFormatProperties2(VkPhysicalDevice pd, VkFormat f, VkFormatProperties2 *p) {
    IDM_CALL(vkGetPhysicalDeviceFormatProperties2KHR, U(pd), (uint64_t)f, U(p));
    for (VkBaseOutStructure *s = (VkBaseOutStructure *)p->pNext; s; s = s->pNext)
        if (s->sType == VK_STRUCTURE_TYPE_FORMAT_PROPERTIES_3) {
            VkFormatProperties3 *p3 = (VkFormatProperties3 *)s;
            p3->linearTilingFeatures = p->formatProperties.linearTilingFeatures;
            p3->optimalTilingFeatures = p->formatProperties.optimalTilingFeatures;
            p3->bufferFeatures = p->formatProperties.bufferFeatures;
        }
    idm_rt_gate_format("vkGetPhysicalDeviceFormatProperties2", f, p->formatProperties.bufferFeatures);
}
static VkResult image_format(VkFormat format, VkImageType type, VkImageTiling tiling, VkImageUsageFlags usage,
                             VkImageCreateFlags flags, VkImageFormatProperties *p) {
    memset(p, 0, sizeof *p);
    if (!rn_mtl_format(format)) return VK_ERROR_FORMAT_NOT_SUPPORTED;
    VkFormatFeatureFlags have = rn_format_features(format, tiling == VK_IMAGE_TILING_OPTIMAL);
    if ((usage & VK_IMAGE_USAGE_SAMPLED_BIT) && !(have & VK_FORMAT_FEATURE_SAMPLED_IMAGE_BIT)) return VK_ERROR_FORMAT_NOT_SUPPORTED;
    if ((usage & VK_IMAGE_USAGE_STORAGE_BIT) && !(have & VK_FORMAT_FEATURE_STORAGE_IMAGE_BIT)) return VK_ERROR_FORMAT_NOT_SUPPORTED;
    if ((usage & VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT) && !(have & VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BIT)) return VK_ERROR_FORMAT_NOT_SUPPORTED;
    if ((usage & VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT) && !(have & VK_FORMAT_FEATURE_DEPTH_STENCIL_ATTACHMENT_BIT)) return VK_ERROR_FORMAT_NOT_SUPPORTED;
    if (flags & (VK_IMAGE_CREATE_SPARSE_BINDING_BIT | VK_IMAGE_CREATE_SPARSE_RESIDENCY_BIT)) return VK_ERROR_FORMAT_NOT_SUPPORTED;
    bool is3d = type == VK_IMAGE_TYPE_3D;
    uint32_t max = is3d ? 2048 : 16384;
    p->maxExtent = (VkExtent3D){max, type == VK_IMAGE_TYPE_1D ? 1 : max, is3d ? 2048 : 1};
    p->maxMipLevels = is3d ? 12 : 15;
    p->maxArrayLayers = is3d ? 1 : 2048;
    p->sampleCounts = VK_SAMPLE_COUNT_1_BIT;
    if (tiling == VK_IMAGE_TILING_OPTIMAL && type == VK_IMAGE_TYPE_2D && !(flags & VK_IMAGE_CREATE_CUBE_COMPATIBLE_BIT) &&
        (have & (VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BIT | VK_FORMAT_FEATURE_DEPTH_STENCIL_ATTACHMENT_BIT)))
        p->sampleCounts |= VK_SAMPLE_COUNT_2_BIT | VK_SAMPLE_COUNT_4_BIT;
    p->maxResourceSize = 1ull << 34;
    return VK_SUCCESS;
}
static VkResult VKAPI_CALL idm_GetPhysicalDeviceImageFormatProperties(VkPhysicalDevice pd, VkFormat f, VkImageType t, VkImageTiling tl,
                                                                      VkImageUsageFlags u, VkImageCreateFlags fl, VkImageFormatProperties *p) {
    (void)pd; return image_format(f, t, tl, u, fl, p);
}
static VkResult VKAPI_CALL idm_GetPhysicalDeviceImageFormatProperties2(VkPhysicalDevice pd, const VkPhysicalDeviceImageFormatInfo2 *i,
                                                                       VkImageFormatProperties2 *p) {
    (void)pd;
    for (VkBaseOutStructure *s = (VkBaseOutStructure *)p->pNext; s; s = s->pNext)
        if (s->sType == VK_STRUCTURE_TYPE_EXTERNAL_IMAGE_FORMAT_PROPERTIES)
            memset(&((VkExternalImageFormatProperties *)s)->externalMemoryProperties, 0, sizeof(VkExternalMemoryProperties));
    for (const VkBaseInStructure *s = i->pNext; s; s = s->pNext)
        if (s->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_IMAGE_FORMAT_INFO &&
            ((const VkPhysicalDeviceExternalImageFormatInfo *)s)->handleType) return VK_ERROR_FORMAT_NOT_SUPPORTED;
    return image_format(i->format, i->type, i->tiling, i->usage, i->flags, &p->imageFormatProperties);
}
static void VKAPI_CALL idm_GetPhysicalDeviceSparseImageFormatProperties(VkPhysicalDevice pd, VkFormat f, VkImageType t, VkSampleCountFlagBits s,
                                                                         VkImageUsageFlags u, VkImageTiling tl, uint32_t *count, VkSparseImageFormatProperties *p) {
    (void)pd; (void)f; (void)t; (void)s; (void)u; (void)tl; (void)p; *count = 0;
}
static void VKAPI_CALL idm_GetPhysicalDeviceSparseImageFormatProperties2(VkPhysicalDevice pd, const VkPhysicalDeviceSparseImageFormatInfo2 *i,
                                                                          uint32_t *count, VkSparseImageFormatProperties2 *p) {
    (void)pd; (void)i; (void)p; *count = 0;
}
// The one queue family also takes sparse binds (vkQueueBindSparse: Kiln maps the game's binds, sparse buffers in 64 KB
// pages); Indiana Jones and the Great Circle refuses to make its device without a family that says so ("No queue
// family supporting sparse binding was found", 2026-12-10).
// A second family, compute and transfer only (and sparse binds), as NVIDIA's and AMD's drivers list for async compute:
// NVIDIA's Streamline places its extra compute queues in such a family, and DOOM: The Dark Ages turns no Streamline
// feature on, DLSS included, without one ("Could not satisfy Vulkan queue requirements"; AMD's FSR frame generation
// the same). With IDM_DLSS=1 or IDM_COMPUTE_FAMILY=1, never with IDM_COMPUTE_FAMILY=0. Each family has 4 queues: each
// its own MTLCommandQueue (patch 0019).
#define IDM_FAMILY_QUEUES 4
static bool compute_family_on(void) {
    static int on = -1;
    if (on < 0) {
        const char *e = getenv("IDM_COMPUTE_FAMILY");
        on = e && *e ? *e != '0' : dlss_on();
        if (on) IDM_LOG("queue families: a second one, compute and transfer only, 4 queues (%s)\n", e && *e ? "IDM_COMPUTE_FAMILY" : "IDM_DLSS");
    }
    return on;
}
// With DLSS's frame generation offered (IDM_FG=0: as before, 4 and 4) the families are an RTX card's: 16 graphics queues,
// 8 compute queues, and a third family with one queue for optical flow only. NVIDIA's plugin asks for 2 compute queues
// and 1 graphics queue of its own on every card, and id's engine (read in Great Circle's program) can reserve queues by
// the card's layout, the optical flow one included. Only the plugin uses the third
// family, and Kiln's frame generation needs no optical flow. Not marked for transfer: the game would take it for copies.
// The renderer's queues: 0-15 the first family's, 16-23 the second's, 24 the third's, 25 the fourth's.
// The fourth family, one queue: id's engine checks the queues of AMD's FSR frame generation after NVIDIA's, and that one wants
// a family the game uses for nothing else. Without one the engine also forgets the graphics and compute queues it had just
// set aside for NVIDIA's plugin, which then finds none and makes no swap chain: a black window (DOOM: The Dark Ages,
// 2026-12-18; read in Great Circle's program). Every RTX card has such a family. Not marked for transfer, as the third.
static bool fg_on(void) { static int on = -1; if (on < 0) { const char *e = getenv("IDM_FG"); on = dlss_on() && shown_vendor() == 0x10de && !(e && *e == '0'); } return on; }
static uint32_t family_queues(uint32_t family) { return !fg_on() ? IDM_FAMILY_QUEUES : family == 0 ? 16 : family == 1 ? 8 : 1; }   // (the third and fourth: 1)
static uint32_t families(void) { return compute_family_on() ? fg_on() ? 4 : 2 : 1; }
static void VKAPI_CALL idm_GetPhysicalDeviceQueueFamilyProperties(VkPhysicalDevice pd, uint32_t *count, VkQueueFamilyProperties *p) {
    uint32_t want = families();
    if (!p) { *count = want; return; }
    uint32_t one = 1; VkQueueFamilyProperties f;
    IDM_CALL(vkGetPhysicalDeviceQueueFamilyProperties, U(pd), U(&one), U(&f));
    f.queueFlags |= VK_QUEUE_SPARSE_BINDING_BIT;
    uint32_t n = MIN(*count, want);
    for (uint32_t i = 0; i < n; i++) {
        p[i] = f; p[i].queueCount = family_queues(i);
        if (i == 1) p[i].queueFlags &= ~VK_QUEUE_GRAPHICS_BIT;
        if (i == 2) p[i].queueFlags = VK_QUEUE_OPTICAL_FLOW_BIT_NV;
        if (i == 3) p[i].queueFlags = VK_QUEUE_SPARSE_BINDING_BIT;
    }
    *count = n;
}
static void VKAPI_CALL idm_GetPhysicalDeviceQueueFamilyProperties2(VkPhysicalDevice pd, uint32_t *count, VkQueueFamilyProperties2 *p) {
    if (!p) { idm_GetPhysicalDeviceQueueFamilyProperties(pd, count, NULL); return; }
    VkQueueFamilyProperties f[4]; uint32_t n = MIN(*count, 4u);
    idm_GetPhysicalDeviceQueueFamilyProperties(pd, &n, f);
    for (uint32_t i = 0; i < n; i++) p[i].queueFamilyProperties = f[i];
    *count = n;
}
// The graphics memory the game is told (its "VRAM"). The renderer tells it Metal's working set, about three
// quarters of the Mac's memory: 11.8 GiB on a 16 GB Mac, where the game then held 10 GiB of GPU memory and 14-16 GiB in
// all, and the Mac swapped (the Great Circle on the M4, 2026-12-21, its texture pool at the lowest). On a Mac of 16 GB
// or less: 8 GiB, as an 8 GB card; the budget (below) is never more than this. IDM_VRAM_GB=<n>: n GiB (on any Mac),
// IDM_VRAM_GB=0: the working set, as before.
static uint64_t vram_cap(void) {
    static uint64_t cap = 1; if (cap != 1) return cap;
    const char *e = getenv("IDM_VRAM_GB"); uint64_t ram = 0; size_t l = sizeof ram;
    sysctlbyname("hw.memsize", &ram, &l, NULL, 0);
    if (e && *e) cap = (uint64_t)(strtod(e, NULL) * 1073741824.0);
    else cap = ram && ram <= (16ull << 30) + (1ull << 29) ? 8ull << 30 : 0;
    return cap;
}
static void VKAPI_CALL idm_GetPhysicalDeviceMemoryProperties(VkPhysicalDevice pd, VkPhysicalDeviceMemoryProperties *p) {
    IDM_CALL(vkGetPhysicalDeviceMemoryProperties, U(pd), U(p));
    uint64_t cap = vram_cap();
    for (uint32_t h = 0; cap && h < p->memoryHeapCount && h < VK_MAX_MEMORY_HEAPS; h++)
        if ((p->memoryHeaps[h].flags & VK_MEMORY_HEAP_DEVICE_LOCAL_BIT) && p->memoryHeaps[h].size > cap) {
            IDM_ONCE(1, "graphics memory told: %.1f GiB, not the working set's %.1f GiB (a Mac of 16 GB or less; IDM_VRAM_GB=<n>: n GiB, 0: the working set)\n",
                     cap / 1073741824.0, p->memoryHeaps[h].size / 1073741824.0);
            p->memoryHeaps[h].size = cap;
        }
}
// VK_EXT_memory_budget: usage = what the Metal device has allocated now; budget = the heap (the working set), but at
// most usage plus the larger of 1 GiB and half the Mac's free memory (MageVK's rule: engines read it every frame and
// hold back as usage nears it). DOOM: The Dark Ages refuses to start without it.
static uint64_t free_memory(void) {
    vm_statistics64_data_t vs; mach_msg_type_number_t n = HOST_VM_INFO64_COUNT; vm_size_t page = 0;
    if (host_page_size(mach_host_self(), &page) != KERN_SUCCESS ||
        host_statistics64(mach_host_self(), HOST_VM_INFO64, (host_info64_t)&vs, &n) != KERN_SUCCESS) return 0;
    return ((uint64_t)vs.free_count + vs.inactive_count + vs.purgeable_count) * page;
}
static void VKAPI_CALL idm_GetPhysicalDeviceMemoryProperties2(VkPhysicalDevice pd, VkPhysicalDeviceMemoryProperties2 *p) {
    idm_GetPhysicalDeviceMemoryProperties(pd, &p->memoryProperties);
    for (VkBaseOutStructure *s = (VkBaseOutStructure *)p->pNext; s; s = s->pNext) {
        if (s->sType != VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MEMORY_BUDGET_PROPERTIES_EXT) continue;
        VkPhysicalDeviceMemoryBudgetPropertiesEXT *b = (VkPhysicalDeviceMemoryBudgetPropertiesEXT *)s;
        memset(b->heapBudget, 0, sizeof b->heapBudget); memset(b->heapUsage, 0, sizeof b->heapUsage);
        uint64_t used = (uint64_t)RN_OBJ(id<MTLDevice>, rn_gpu.mtl).currentAllocatedSize, half = free_memory() / 2;
        for (uint32_t h = 0; h < p->memoryProperties.memoryHeapCount && h < VK_MAX_MEMORY_HEAPS; h++) {
            uint64_t heap = p->memoryProperties.memoryHeaps[h].size, budget = used + MAX(1ull << 30, half);
            b->heapUsage[h] = h == 0 ? used : 0;
            b->heapBudget[h] = MIN(heap, budget);
        }
        IDM_ONCE(2, "memory budget: the game reads it (used %.1f GiB, budget %.1f GiB)\n", b->heapUsage[0] / 1073741824.0, b->heapBudget[0] / 1073741824.0);
    }
}
// nothing external: no memory, semaphore or fence of this driver is shared with another API or process
static void VKAPI_CALL idm_GetPhysicalDeviceExternalBufferProperties(VkPhysicalDevice pd, const VkPhysicalDeviceExternalBufferInfo *i, VkExternalBufferProperties *p) {
    (void)pd; (void)i; memset(&p->externalMemoryProperties, 0, sizeof p->externalMemoryProperties);
}
static void VKAPI_CALL idm_GetPhysicalDeviceExternalSemaphoreProperties(VkPhysicalDevice pd, const VkPhysicalDeviceExternalSemaphoreInfo *i, VkExternalSemaphoreProperties *p) {
    (void)pd; (void)i; p->exportFromImportedHandleTypes = p->compatibleHandleTypes = 0; p->externalSemaphoreFeatures = 0;
}
static void VKAPI_CALL idm_GetPhysicalDeviceExternalFenceProperties(VkPhysicalDevice pd, const VkPhysicalDeviceExternalFenceInfo *i, VkExternalFenceProperties *p) {
    (void)pd; (void)i; p->exportFromImportedHandleTypes = p->compatibleHandleTypes = 0; p->externalFenceFeatures = 0;
}
static const VkExtensionProperties nvx_ext[] = {
    {VK_NVX_BINARY_IMPORT_EXTENSION_NAME, VK_NVX_BINARY_IMPORT_SPEC_VERSION},
    {VK_NVX_IMAGE_VIEW_HANDLE_EXTENSION_NAME, VK_NVX_IMAGE_VIEW_HANDLE_SPEC_VERSION},
    // on NVIDIA's NGX list too (DOOM Eternal holds it: the two NVX ones, this one, VK_KHR_push_descriptor and
    // VK_KHR_get_physical_device_properties2); a game turns on none of them when one is missing. NGX's own code uses
    // buffer addresses; Kiln's core does not (the driver gives real ones: idm_GetBufferDeviceAddress).
    {VK_EXT_BUFFER_DEVICE_ADDRESS_EXTENSION_NAME, VK_EXT_BUFFER_DEVICE_ADDRESS_SPEC_VERSION},
};
// the mesh shader extensions (idm_mesh_on): EXT's always, NV's with the NVIDIA identity (DOOM Eternal takes it as the
// sign of an RTX-class card: ray tracing is offered only then)
static const VkExtensionProperties mesh_ext = {VK_EXT_MESH_SHADER_EXTENSION_NAME, VK_EXT_MESH_SHADER_SPEC_VERSION};
static const VkExtensionProperties mesh_nv = {VK_NV_MESH_SHADER_EXTENSION_NAME, VK_NV_MESH_SHADER_SPEC_VERSION};
// VK_NV_ray_tracing with KHR's ray tracing (an M3 or later, IDM_RT=0: off; rtnv.m): Wolfenstein: Youngblood's. It needs
// VK_KHR_get_memory_requirements2 (Vulkan 1.1's; a game that asks for Vulkan 1.0 looks for the name)
static const VkExtensionProperties rt_nv = {VK_NV_RAY_TRACING_EXTENSION_NAME, VK_NV_RAY_TRACING_SPEC_VERSION};
static const VkExtensionProperties mem_req2 = {VK_KHR_GET_MEMORY_REQUIREMENTS_2_EXTENSION_NAME, VK_KHR_GET_MEMORY_REQUIREMENTS_2_SPEC_VERSION};
static const VkExtensionProperties mem_budget = {VK_EXT_MEMORY_BUDGET_EXTENSION_NAME, VK_EXT_MEMORY_BUDGET_SPEC_VERSION};   // (idm_GetPhysicalDeviceMemoryProperties2)
static const VkExtensionProperties dyn_render = {VK_KHR_DYNAMIC_RENDERING_EXTENSION_NAME, VK_KHR_DYNAMIC_RENDERING_SPEC_VERSION};   // (cmd.m)
static VkResult device_extensions(VkPhysicalDevice pd, const char *layer, uint32_t *count, VkExtensionProperties *p) {
    VkExtensionProperties extra[N(nvx_ext) + 6]; uint32_t nextra = 0;
    extra[nextra++] = mem_budget; extra[nextra++] = dyn_render;
    if (dlss_on()) for (size_t i = 0; i < N(nvx_ext); i++) extra[nextra++] = nvx_ext[i];
    if (idm_mesh_on()) { extra[nextra++] = mesh_ext; if (shown_vendor() == 0x10de) extra[nextra++] = mesh_nv; }
    if (rn_rt_enabled()) { extra[nextra++] = rt_nv; extra[nextra++] = mem_req2; }
    if (!nextra || layer) return (VkResult)IDM_CALL(vkEnumerateDeviceExtensionProperties, U(pd), U(layer), U(count), U(p));
    uint32_t n = 0;
    VkResult r = (VkResult)IDM_CALL(vkEnumerateDeviceExtensionProperties, U(pd), 0, U(&n), 0);
    if (r) return r;
    uint32_t all = n + nextra;
    if (!p) { *count = all; return VK_SUCCESS; }
    VkExtensionProperties *own = calloc(all, sizeof *own);
    r = (VkResult)IDM_CALL(vkEnumerateDeviceExtensionProperties, U(pd), 0, U(&n), U(own));
    memcpy(own + n, extra, nextra * sizeof *extra);
    uint32_t k = MIN(*count, all);
    memcpy(p, own, k * sizeof *p); free(own);
    IDM_ONCE(2, "device extensions listed with VK_EXT_memory_budget, VK_KHR_dynamic_rendering%s%s%s%s (%u in all, %u asked)\n", dlss_on() ? " with NGX's three (NVX, buffer addresses)" : "",
             idm_mesh_on() ? ", VK_EXT_mesh_shader" : "", idm_mesh_on() && shown_vendor() == 0x10de ? ", VK_NV_mesh_shader" : "",
             rn_rt_enabled() ? ", VK_NV_ray_tracing, VK_KHR_get_memory_requirements2" : "", all, *count);
    *count = k;
    return r ? r : k < all ? VK_INCOMPLETE : VK_SUCCESS;
}
// IDM_PROBE=1: Kiln's own list, then every other device extension of the registry, but for those a game checks before
// it changes its shaders or its geometry to them and that Kiln cannot carry out: offered, they made the game use them
// instead of its own path (DOOM: The Dark Ages: five ray tracing stages in NVIDIA's reordering instructions, which
// SPIRV-Cross cannot convert, so the ray tracing kernel was never built; opacity micromaps, a stub)
static const char *const probe_withheld[] = {
    "VK_NV_ray_tracing_invocation_reorder", "VK_EXT_ray_tracing_invocation_reorder", "VK_EXT_opacity_micromap",
    "VK_NV_displacement_micromap", "VK_NV_cluster_acceleration_structure", "VK_NV_partitioned_acceleration_structure",
    "VK_NV_ray_tracing_linear_swept_spheres",
};
// IDM_ALIAS=0 (debugging): VK_NV_dedicated_allocation_image_aliasing and its feature are withheld too. With it a game
// binds a second image over a live one; Kiln makes that a second Metal texture and clears it when it is a render
// target or written by shaders (ledger.m logs each such bind). Without it the game takes its path for other GPUs.
static bool alias_on(void) {
    static int on = -1;
    if (on < 0) {
        const char *e = getenv("IDM_ALIAS"); on = !(e && *e == '0');
        if (!on) IDM_LOG("IDM_ALIAS=0: VK_NV_dedicated_allocation_image_aliasing and its feature are not offered\n");
    }
    return on;
}
// Windows' own extensions: on a Mac Wine offers one only when the driver names it to win32u.so (as the instance is made), but
// winevulkan.so then hands the driver's entry on to the game AND adds its own, so a game saw each twice. id's engine counts
// the extensions it needs for NVIDIA's Streamline in the list and turns Streamline off, DLSS included and without a word,
// when the count is not exact (DOOM: The Dark Ages once frame generation was offered, 2026-12-18). So Kiln names them to the
// first and not to the second. The proper fix is in Wine (winevulkan/loader.c: no second entry).
// True when the nearest caller on the stack that is one of the two libraries is the first. By frame pointers: Wine calls
// on a stack of its own, where backtrace() stops.
static bool asked_by(const char *yes, const char *no) {
    uintptr_t *fp = __builtin_frame_address(0);
    for (int i = 0; i < 16 && fp && !((uintptr_t)fp & 7); i++) {
        Dl_info di;
        if (fp[1] && dladdr((void *)fp[1], &di) && di.dli_fname) {
            const char *f = strrchr(di.dli_fname, '/'); f = f ? f + 1 : di.dli_fname;
            if (!strcmp(f, yes)) return true;
            if (!strcmp(f, no)) return false;
        }
        uintptr_t *up = (uintptr_t *)fp[0];
        if (up <= fp) break;
        fp = up;
    }
    return false;
}
static bool probe_withholds(const char *name) {
    // pacing by the driver: offered, NVIDIA's frame generation plugin hands it both frames at once instead of pacing them itself
    if (!strcmp(name, "VK_NV_present_metering")) { const char *e = getenv("IDM_METERING"); return !(e && *e == '1'); }
    static const char *const windows[] = {"VK_KHR_external_memory_win32", "VK_KHR_external_semaphore_win32", "VK_KHR_external_fence_win32", "VK_KHR_win32_keyed_mutex"};
    for (size_t i = 0; i < N(windows); i++) if (!strcmp(name, windows[i])) return !asked_by("win32u.so", "winevulkan.so");
    for (size_t i = 0; i < N(probe_withheld); i++) if (!strcmp(name, probe_withheld[i])) return true;
    if (!strcmp(name, "VK_NV_dedicated_allocation_image_aliasing")) return !alias_on();
    if (!strcmp(name, "VK_NV_fragment_shader_barycentric") || !strcmp(name, "VK_KHR_fragment_shader_barycentric")) return !corners_on();
    if (!rn_rt_enabled() && rt_name(name)) { IDM_ONCE(1, "probe: ray tracing is off (IDM_RT=0 or before an M3): no ray tracing extension listed, their features say no\n"); return true; }
    return false;
}
static VkResult probe_extensions(VkPhysicalDevice pd, uint32_t *count, VkExtensionProperties *p) {
    uint32_t n = 0; VkResult r = device_extensions(pd, NULL, &n, NULL);
    if (r) return r;
    VkExtensionProperties *all = calloc(n + N(probe_exts), sizeof *all);
    r = device_extensions(pd, NULL, &n, all);
    if (r < 0) { free(all); return r; }
    uint32_t k = n;
    for (size_t i = 0; i < N(probe_exts); i++) {
        bool have = false;
        for (uint32_t j = 0; j < n && !have; j++) have = !strcmp(all[j].extensionName, probe_exts[i].extensionName);
        if (!have && !probe_withholds(probe_exts[i].extensionName)) all[k++] = probe_exts[i];
    }
    if (!p) { *count = k; free(all); return VK_SUCCESS; }
    uint32_t c = MIN(*count, k);
    memcpy(p, all, c * sizeof *p); free(all);
    IDM_ONCE(2, "probe: %u device extensions listed (%u of Kiln's, %u more from the registry; %zu withheld: invocation reorder, micromaps, NV cluster, partitioned and swept-sphere structures)\n",
             k, n, k - n, N(probe_withheld));
    *count = c;
    return c < k ? VK_INCOMPLETE : VK_SUCCESS;
}
static VkResult VKAPI_CALL idm_EnumerateDeviceExtensionProperties(VkPhysicalDevice pd, const char *layer, uint32_t *count, VkExtensionProperties *p) {
    VkResult r = !layer && probe_on() ? probe_extensions(pd, count, p) : device_extensions(pd, layer, count, p);
    if (p && !layer && r >= 0) idm_rt_gate_exts(p, *count);
    return r;
}
// the NVX functions: metalfx.m (DLSS on MetalFX)
static VkResult VKAPI_CALL idm_EnumerateDeviceLayerProperties(VkPhysicalDevice pd, uint32_t *count, VkLayerProperties *p) {
    (void)pd; (void)p; *count = 0; return VK_SUCCESS;
}

// ---------------- surfaces (the CAMetalLayer winemac.drv gives: VK_EXT_metal_surface) ----------------
static VkResult VKAPI_CALL idm_CreateMetalSurfaceEXT(VkInstance in, const VkMetalSurfaceCreateInfoEXT *ci, const VkAllocationCallbacks *a, VkSurfaceKHR *out) {
    (void)in; (void)a;
    if (!ci->pLayer) return VK_ERROR_INITIALIZATION_FAILED;
    RnSurface *s = calloc(1, sizeof *s);
    s->layer = (__bridge void *)ci->pLayer;   // Wine keeps the layer for the surface's life
    *out = (VkSurfaceKHR)s;
    return VK_SUCCESS;
}
static void VKAPI_CALL idm_DestroySurfaceKHR(VkInstance in, VkSurfaceKHR s, const VkAllocationCallbacks *a) { (void)in; (void)a; free((void *)s); }
static VkResult VKAPI_CALL idm_GetPhysicalDeviceSurfaceSupportKHR(VkPhysicalDevice pd, uint32_t family, VkSurfaceKHR s, VkBool32 *ok) {
    return (VkResult)IDM_CALL(vkGetPhysicalDeviceSurfaceSupportKHR, U(pd), family, U(s), U(ok));
}
static VkResult VKAPI_CALL idm_GetPhysicalDeviceSurfaceCapabilitiesKHR(VkPhysicalDevice pd, VkSurfaceKHR s, VkSurfaceCapabilitiesKHR *p) {
    VkResult r = (VkResult)IDM_CALL(vkGetPhysicalDeviceSurfaceCapabilitiesKHR, U(pd), U(s), U(p));
    if (!p->currentExtent.width || !p->currentExtent.height) p->currentExtent = (VkExtent2D){0xffffffffu, 0xffffffffu};   // not known yet: the swap chain says
    return r;
}
static VkResult VKAPI_CALL idm_GetPhysicalDeviceSurfaceCapabilities2KHR(VkPhysicalDevice pd, const VkPhysicalDeviceSurfaceInfo2KHR *i, VkSurfaceCapabilities2KHR *p) {
    return idm_GetPhysicalDeviceSurfaceCapabilitiesKHR(pd, i->surface, &p->surfaceCapabilities);
}
// Has the game's display HDR? The display our Wine is told to use for the game (MGT_GAME_DISPLAY, a CGDirectDisplayID), by
// winemac's own rule (online, with a picture of its own), or the Mac's main one. A display AppKit doesn't list: yes, as before.
static bool display_has_hdr(void) {
    const char *name = getenv("MGT_GAME_DISPLAY");
    CGDirectDisplayID display = name ? (CGDirectDisplayID)strtoul(name, NULL, 10) : kCGNullDirectDisplay;
    if (!display || !CGDisplayIsOnline(display) || CGDisplayMirrorsDisplay(display) != kCGNullDirectDisplay) display = CGMainDisplayID();
    @autoreleasepool {
        for (NSScreen *screen in NSScreen.screens)
            if ([screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue] == display)
                return screen.maximumPotentialExtendedDynamicRangeColorComponentValue > 1;
    }
    return true;
}
// The renderer's formats, HDR10 among them only on a display with HDR (as a Windows driver does).
static VkResult VKAPI_CALL idm_GetPhysicalDeviceSurfaceFormatsKHR(VkPhysicalDevice pd, VkSurfaceKHR s, uint32_t *count, VkSurfaceFormatKHR *p) {
    VkSurfaceFormatKHR f[16]; uint32_t n = 16, kept = 0;
    VkResult r = (VkResult)IDM_CALL(vkGetPhysicalDeviceSurfaceFormatsKHR, U(pd), U(s), U(&n), U(f));
    if (r != VK_SUCCESS) return r;
    bool hdr = display_has_hdr();
    static _Atomic int said = -1;
    if (atomic_exchange(&said, hdr) != hdr) IDM_LOG("the game's display has %s: HDR10 is %s\n", hdr ? "HDR" : "no HDR", hdr ? "offered" : "not offered");
    for (uint32_t k = 0; k < n; k++) if (hdr || f[k].colorSpace != VK_COLOR_SPACE_HDR10_ST2084_EXT) f[kept++] = f[k];
    if (!p) { *count = kept; return VK_SUCCESS; }
    uint32_t given = MIN(*count, kept);
    memcpy(p, f, given * sizeof *f); *count = given;
    return given < kept ? VK_INCOMPLETE : VK_SUCCESS;
}
static VkResult VKAPI_CALL idm_GetPhysicalDeviceSurfaceFormats2KHR(VkPhysicalDevice pd, const VkPhysicalDeviceSurfaceInfo2KHR *i, uint32_t *count, VkSurfaceFormat2KHR *p) {
    if (!p) return idm_GetPhysicalDeviceSurfaceFormatsKHR(pd, i->surface, count, NULL);
    VkSurfaceFormatKHR f[16]; uint32_t n = MIN(*count, 16u);
    VkResult r = idm_GetPhysicalDeviceSurfaceFormatsKHR(pd, i->surface, &n, f);
    for (uint32_t k = 0; k < n; k++) p[k].surfaceFormat = f[k];
    *count = n;
    return r;
}
static VkResult VKAPI_CALL idm_GetPhysicalDeviceSurfacePresentModesKHR(VkPhysicalDevice pd, VkSurfaceKHR s, uint32_t *count, VkPresentModeKHR *p) {
    return (VkResult)IDM_CALL(vkGetPhysicalDeviceSurfacePresentModesKHR, U(pd), U(s), U(count), U(p));
}
static VkResult VKAPI_CALL idm_GetPhysicalDevicePresentRectanglesKHR(VkPhysicalDevice pd, VkSurfaceKHR s, uint32_t *count, VkRect2D *p) {
    if (!p) { *count = 1; return VK_SUCCESS; }
    if (!*count) return VK_INCOMPLETE;
    VkSurfaceCapabilitiesKHR c; idm_GetPhysicalDeviceSurfaceCapabilitiesKHR(pd, s, &c);
    p[0] = (VkRect2D){{0, 0}, c.currentExtent}; *count = 1;
    return VK_SUCCESS;
}

// ---------------- the deferred-release queue's check (IDM_LOG=1) ----------------
// Every object waiting in the renderer's deferred-release queue (rn_mtl.m, patch 0003) is counted here: queued more
// times than it is retained, one of those releases is a release too many, which crashes later, when the queue lets
// it go (the quit crashes in vkDestroySampler and vkDestroySwapchainKHR). Logged with the object's class and where
// each was queued (offsets in the driver; build/arm64/kiln's objects give their names).
typedef struct { void *obj; void *first; uint32_t n; } Waiting;
static Waiting *wt; static uint32_t wt_cap, wt_n;
static _Atomic uint64_t n_checked, n_over;
static uint32_t wt_slot(void *obj) {   // (wt_cap a power of two; called under the queue's lock)
    uint32_t i = (uint32_t)(((uintptr_t)obj >> 4) * 2654435761u) & (wt_cap - 1);
    while (wt[i].obj && wt[i].obj != obj) i = (i + 1) & (wt_cap - 1);
    return i;
}
static void wt_grow(void) {
    Waiting *old = wt; uint32_t cap = wt_cap;
    wt_cap = cap ? cap * 2 : 8192; wt = calloc(wt_cap, sizeof *wt);
    for (uint32_t i = 0; i < cap; i++) if (old[i].obj) wt[wt_slot(old[i].obj)] = old[i];
    free(old);
}
static void where(char *o, size_t n, void *at) {
    Dl_info di;
    if (at && dladdr(at, &di) && di.dli_fname) {
        const char *b = strrchr(di.dli_fname, '/');
        snprintf(o, n, "%s+0x%lx", b ? b + 1 : di.dli_fname, (unsigned long)((uintptr_t)at - (uintptr_t)di.dli_fbase));
    } else snprintf(o, n, "%p", at);
}
static void defer_check(void *obj, bool queued, void *caller) {
    if (!queued) {   // let go: one fewer waiting
        if (!wt_cap) return;
        uint32_t i = wt_slot(obj);
        if (!wt[i].obj || --wt[i].n) return;
        wt[i].obj = NULL; wt_n--;
        for (uint32_t j = (i + 1) & (wt_cap - 1); wt[j].obj; j = (j + 1) & (wt_cap - 1)) {   // close the gap
            Waiting e = wt[j]; wt[j].obj = NULL; wt[wt_slot(e.obj)] = e;
        }
        return;
    }
    n_checked++;
    if ((wt_n + 1) * 2 > wt_cap) wt_grow();
    uint32_t i = wt_slot(obj);
    if (!wt[i].obj) { wt[i] = (Waiting){obj, caller, 0}; wt_n++; }
    wt[i].n++;
    CFIndex rc = CFGetRetainCount(obj);
    if ((CFIndex)wt[i].n > rc) {
        n_over++;
        char a[96], b[96]; where(a, sizeof a, caller); where(b, sizeof b, wt[i].first);
        IDM_ONCE(30, "release queue: %s %p queued %u times, retained %ld times (a release too many): now from %s, first from %s\n",
                 object_getClassName((__bridge id)obj), obj, wt[i].n, (long)rc, a, b);
    }
}
extern void (*rn_defer_hook)(void *obj, bool queued, void *caller);

// ---------------- device and queues ----------------
static void minmax_setup(void);   // (below, with the samplers)
static VkResult VKAPI_CALL idm_CreateDevice(VkPhysicalDevice pd, const VkDeviceCreateInfo *ci, const VkAllocationCallbacks *a, VkDevice *out) {
    (void)a;
    uint64_t token = 0;
    minmax_setup();   // (before any shader is converted)
    for (uint32_t i = 0; dlss_on() && i < ci->enabledExtensionCount; i++)
        IDM_LOG("dlss check: the game enables device extension %s\n", ci->ppEnabledExtensionNames[i]);
    if (dlss_on() && ci->enabledExtensionCount) {   // the whole check in one line: a game that turned DLSS off here may still draw at the smaller size
        bool nvx = false; for (uint32_t i = 0; i < ci->enabledExtensionCount; i++) nvx |= !strcmp(ci->ppEnabledExtensionNames[i], "VK_NVX_binary_import");
        uint32_t nq = 0; for (uint32_t i = 0; i < ci->queueCreateInfoCount; i++) nq += ci->pQueueCreateInfos[i].queueCount;
        for (uint32_t i = 0; i < ci->queueCreateInfoCount; i++) IDM_LOG("dlss check: %u queue(s) of family %u\n", ci->pQueueCreateInfos[i].queueCount, ci->pQueueCreateInfos[i].queueFamilyIndex);
        IDM_LOG("dlss check: device made with %u queues, %s\n", nq, nvx ? "with what DLSS needs" : "WITHOUT what DLSS needs: the game left it off");
    }
    if (probe_on()) {   // the game's whole list: each extension, each feature it turns on (structure and field)
        for (uint32_t i = 0; i < ci->enabledExtensionCount; i++) IDM_LOG("probe: device extension %s\n", ci->ppEnabledExtensionNames[i]);
        const VkPhysicalDeviceFeatures *core = ci->pEnabledFeatures;
        for (const VkBaseInStructure *s = ci->pNext; s && !core; s = s->pNext)
            if (s->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2) core = &((const VkPhysicalDeviceFeatures2 *)s)->features;
        char line[4096]; size_t at;
        if (core) {
            at = (size_t)snprintf(line, sizeof line, "probe: VkPhysicalDeviceFeatures:");
            for (size_t i = 0; i < N(probe_core); i++)
                if (((const VkBool32 *)core)[i] && at < sizeof line) at += (size_t)snprintf(line + at, sizeof line - at, " %s", probe_core[i]);
            IDM_LOG("%s\n", line);
        }
        for (const VkBaseInStructure *s = ci->pNext; s; s = s->pNext) {
            const ProbeFeat *pf = probe_feat(s->sType);
            if (!pf) { if (s->sType != VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2) IDM_LOG("probe: device create structure %d\n", (int)s->sType); continue; }
            const VkBool32 *b = (const VkBool32 *)((const char *)s + sizeof(VkBaseInStructure));
            at = (size_t)snprintf(line, sizeof line, "probe: %s:", pf->name);
            for (uint32_t i = 0; i < pf->nfield; i++)
                if (b[i] && at < sizeof line) at += (size_t)snprintf(line + at, sizeof line - at, " %s", pf->field[i]);
            IDM_LOG("%s\n", line);
        }
    }
    if (dlss_on()) chain_seen("device features", ci->pNext);
    idm_memory_search(dlss_on());   // only with IDM_DLSS_SCAN=1 or IDM_SCAN=<names>: reads all the game's memory (seconds)
    idm_rt_gate("at device creation");
    idm_big_init();   // Large allocations in the log (IDM_BIG_LOG=0: off)
    VkResult r = (VkResult)IDM_CALL(vkCreateDevice, U(pd), U(ci), 0, U(&token));
    if (r) return r;
    IdmDevice *d = calloc(1, sizeof *d);
    d->magic = IDM_MAGIC; d->phys = (IdmPhys *)pd;
    if (idm_detail) rn_defer_hook = defer_check;
    idm_hw_init();   // The GPU hang watch (RT_RN_HANGWATCH)
    *out = (VkDevice)d;
    return VK_SUCCESS;
}
static void VKAPI_CALL idm_DestroyDevice(VkDevice d, const VkAllocationCallbacks *a) {
    (void)a;
    if (!d) return;
    rn_wait_idle();
    { extern void rn_rt_time_report(unsigned); rn_rt_time_report(0); }   // ray tracing's GPU time since the last fps line (RT_RN_RT_TIME=1)
    idm_drop_report(1);   // stores past a buffer's bound range dropped (convert.cpp's guard_writes)
    idm_diag_end();       // (ledger.m: the probe buffer's last records, the ledger, the memory log's totals)
    { extern void idm_m4_mem_line(const char *), idm_m4_mem_peaks(void); idm_m4_mem_line(" (device destroyed)"); idm_m4_mem_peaks(); }
    { extern void idm_speed_stats(uint64_t[8]); uint64_t v[8]; idm_speed_stats(v);   // The run's totals
      IDM_LOG("passes in all: %llu overlap the one before, %llu wait; %llu count lists ahead of their pass\n",
              (unsigned long long)v[0], (unsigned long long)v[1], (unsigned long long)v[2]); }
    {   // where the shader work went (for a shader cache: first and later starts compared)
        uint64_t s[4], q[4], cc[3]; idm_shader_stats(s); idm_pipeline_stats(q);
        extern void idm_convert_cache_stats(uint64_t out[3]); idm_convert_cache_stats(cc);
        IDM_LOG("at device destroy: %llu shaders converted (SPIRV-Cross %.1f s, Metal library %.1f s), %llu failed; pipelines: "
                "%llu graphics (Metal %.1f s), %llu compute (Metal %.1f s); cache of converted shaders: %llu read, %llu saved, "
                "%llu damaged\n", (unsigned long long)s[0], s[2] / 1e9, s[3] / 1e9,
                (unsigned long long)s[1], (unsigned long long)q[0], q[1] / 1e9, (unsigned long long)q[2], q[3] / 1e9,
                (unsigned long long)cc[0], (unsigned long long)cc[1], (unsigned long long)cc[2]);
        {   // What the count draws asked for, in all (cmd.m, idm_draw_tally; the fps log has it per frame)
            extern void idm_draw_tally(uint64_t[2]); uint64_t t[2]; idm_draw_tally(t);
            if (t[0] || t[1]) IDM_LOG("count draws at device destroy: %llu draws, %llu triangles asked for\n", (unsigned long long)t[0], (unsigned long long)t[1]);
        }
        {   // Kiln's guards, in all (the fps log has them per frame)
            extern uint64_t idm_nil_slots(uint64_t *, uint64_t *); extern uint32_t idm_clamp_zeroed(uint32_t *, uint64_t[4]);
            extern uint32_t idm_draw_guard_dropped(void); extern void idm_guard_shaders(uint64_t[4]);
            uint64_t nb = 0, ns = 0, nt = idm_nil_slots(&nb, &ns), c[4], g[4]; uint32_t differed = 0, zeroed = idm_clamp_zeroed(&differed, c);
            idm_guard_shaders(g);
            { extern void idm_clamp_report(void); idm_clamp_report(); extern void idm_minmax_report(void); idm_minmax_report(); }
            IDM_LOG("guards at device destroy: %llu empty slots given a placeholder (%llu textures, %llu buffers, %llu samplers); indirect dispatches: "
                    "%llu groups, %llu checked alone, %llu served by a group, %u counts zeroed, %u compared and different; %u draw records left out; "
                    "shaders: %llu loops capped in %llu, %llu indices guarded in %llu\n", (unsigned long long)(nt + nb + ns), (unsigned long long)nt,
                    (unsigned long long)nb, (unsigned long long)ns, (unsigned long long)c[0], (unsigned long long)c[1], (unsigned long long)c[2], zeroed, differed,
                    idm_draw_guard_dropped(), (unsigned long long)g[0], (unsigned long long)g[1], (unsigned long long)g[2], (unsigned long long)g[3]);
        }
        if (idm_detail) IDM_LOG("release queue: %llu objects checked, %llu queued more times than retained\n",
                                (unsigned long long)n_checked, (unsigned long long)n_over);
    }
    if (idm_detail) {
        uint64_t k[4]; idm_record_stats(k);
        idm_log_detail("[kiln] records at device destroy: views made %llu, reused %llu; samplers made %llu, reused %llu\n",
                       (unsigned long long)k[0], (unsigned long long)k[1], (unsigned long long)k[2], (unsigned long long)k[3]);
    }
    free(d);
}
_Static_assert(RN_QUEUES >= 26, "the renderer has too few queues for the families told to games");   // (Wine hides a queue that is not there)
static uint32_t first_queue(uint32_t family) { return family == 0 ? 0 : family == 1 ? 16 : 22 + family; }
static void VKAPI_CALL idm_GetDeviceQueue(VkDevice d, uint32_t family, uint32_t index, VkQueue *out) {
    uint64_t q = 0;
    if (family >= families() || index >= family_queues(family)) { *out = VK_NULL_HANDLE; return; }
    IDM_CALL(vkGetDeviceQueue, U(d), family, first_queue(family) + index, U(&q));
    if (q) ((RnQueue *)(uintptr_t)q)->magic = IDM_MAGIC;
    *out = (VkQueue)(uintptr_t)q;
}
static void VKAPI_CALL idm_GetDeviceQueue2(VkDevice d, const VkDeviceQueueInfo2 *i, VkQueue *out) { idm_GetDeviceQueue(d, i->queueFamilyIndex, i->queueIndex, out); }
static VkResult VKAPI_CALL idm_DeviceWaitIdle(VkDevice d) { (void)d; idm_pend_drain(NULL); rn_wait_idle(); return VK_SUCCESS; }

// ---------------- memory, buffers, images, samplers ----------------
static VkResult VKAPI_CALL idm_AllocateMemory(VkDevice d, const VkMemoryAllocateInfo *i, const VkAllocationCallbacks *a, VkDeviceMemory *m) {
    VkResult r = (VkResult)IDM_CALL(vkAllocateMemory, U(d), U(i), U(a), U(m));
    if (r == VK_SUCCESS && idm_zero_mem_on()) idm_zero_memory((void *)*m);
    return r;
}
static void VKAPI_CALL idm_FreeMemory(VkDevice d, VkDeviceMemory m, const VkAllocationCallbacks *a) {
    idm_place_mem_gone((void *)m);   // (ledger.m: the memory log)
    IDM_CALL(vkFreeMemory, U(d), U(m), U(a));
}
static VkResult VKAPI_CALL idm_MapMemory(VkDevice d, VkDeviceMemory m, VkDeviceSize off, VkDeviceSize size, VkMemoryMapFlags f, void **out) {
    return (VkResult)IDM_CALL(vkMapMemory, U(d), U(m), off, size, f, U(out));
}
static void VKAPI_CALL idm_UnmapMemory(VkDevice d, VkDeviceMemory m) { (void)d; (void)m; }
static VkResult VKAPI_CALL idm_FlushMappedMemoryRanges(VkDevice d, uint32_t n, const VkMappedMemoryRange *r) { (void)d; (void)n; (void)r; return VK_SUCCESS; }
// What a game passes that Kiln does not read: each structure in a pNext chain that no code here or in the renderer
// reads is logged once per place ("skipped: ..."), so a game's missing pieces show from its first start (always on:
// one line per kind). known: the structure types read at that place.
const char *idm_stype_name(int st) {
    for (size_t i = 0; i < N(probe_stypes); i++) if ((int)probe_stypes[i].s == st) return probe_stypes[i].name;
    return NULL;
}
void idm_chain_note(const char *where, const void *chain, const int *known, int nknown) {
    static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
    static struct { const char *where; int st; } seen[1024]; static int nseen;
    for (const VkBaseInStructure *c = chain; c; c = c->pNext) {
        bool read = false;
        for (int k = 0; k < nknown; k++) if (known[k] == (int)c->sType) read = true;
        if (read) continue;
        bool said = false;
        pthread_mutex_lock(&mu);
        for (int k = 0; k < nseen; k++) if (seen[k].where == where && seen[k].st == (int)c->sType) said = true;
        if (!said && nseen < 1024) { seen[nseen].where = where; seen[nseen].st = (int)c->sType; nseen++; }
        pthread_mutex_unlock(&mu);
        if (said) continue;
        const char *n = idm_stype_name((int)c->sType);
        IDM_LOG("skipped: %s carries %s (structure %d), not read by Kiln\n", where, n ? n : "an unknown structure", (int)c->sType);
    }
}
static VkResult VKAPI_CALL idm_CreateBuffer(VkDevice d, const VkBufferCreateInfo *i, const VkAllocationCallbacks *a, VkBuffer *b) {
    idm_chain_note("vkCreateBuffer", i->pNext, NULL, 0);
    return (VkResult)IDM_CALL(vkCreateBuffer, U(d), U(i), U(a), U(b));
}
static void VKAPI_CALL idm_DestroyBuffer(VkDevice d, VkBuffer b, const VkAllocationCallbacks *a) {
    if (b) idm_place_gone((void *)b, ((RnBuffer *)b)->mem);
    IDM_CALL(vkDestroyBuffer, U(d), U(b), U(a));
}
static void VKAPI_CALL idm_GetBufferMemoryRequirements(VkDevice d, VkBuffer b, VkMemoryRequirements *r) { IDM_CALL(vkGetBufferMemoryRequirements, U(d), U(b), U(r)); }
static void dedicated(void *next) {
    for (VkBaseOutStructure *s = next; s; s = s->pNext)
        if (s->sType == VK_STRUCTURE_TYPE_MEMORY_DEDICATED_REQUIREMENTS) {
            ((VkMemoryDedicatedRequirements *)s)->prefersDedicatedAllocation = VK_FALSE;
            ((VkMemoryDedicatedRequirements *)s)->requiresDedicatedAllocation = VK_FALSE;
        }
}
static void VKAPI_CALL idm_GetBufferMemoryRequirements2(VkDevice d, const VkBufferMemoryRequirementsInfo2 *i, VkMemoryRequirements2 *r) {
    idm_GetBufferMemoryRequirements(d, i->buffer, &r->memoryRequirements); dedicated(r->pNext);
}
static VkResult VKAPI_CALL idm_BindBufferMemory(VkDevice d, VkBuffer b, VkDeviceMemory m, VkDeviceSize off) {
    VkResult r = (VkResult)IDM_CALL(vkBindBufferMemory, U(d), U(b), U(m), off);
    if (r == VK_SUCCESS && b) idm_place_note(0, (void *)b, (void *)m, off, ((RnBuffer *)b)->size);
    return r;
}
static VkResult VKAPI_CALL idm_BindBufferMemory2(VkDevice d, uint32_t n, const VkBindBufferMemoryInfo *i) {
    for (uint32_t k = 0; k < n; k++) { VkResult r = idm_BindBufferMemory(d, i[k].buffer, i[k].memory, i[k].memoryOffset); if (r) return r; }
    return VK_SUCCESS;
}
// IDM_LOG=1: each kind of image, view and sampler the game makes, once (to see what Metal is asked for: formats, view
// format changes, swizzles, part mip or layer ranges, sampler LOD settings); at most 300 lines of each
static uint64_t mix(uint64_t h, uint64_t v) { return (h ^ v) * 0x100000001b3ull; }
static bool first_kind(uint64_t key) {
    static uint64_t seen[4096]; static uint32_t n; static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
    key |= 1;
    bool fresh = false;
    pthread_mutex_lock(&mu);
    uint32_t h = (uint32_t)((key * 0x9E3779B97F4A7C15ull) >> 52);
    for (uint32_t k = 0; k < 4096; k++, h = (h + 1) & 4095) {
        if (seen[h] == key) break;
        if (!seen[h]) { if (n < 3000) { seen[h] = key; n++; fresh = true; } break; }
    }
    pthread_mutex_unlock(&mu);
    return fresh;
}
static VkResult VKAPI_CALL idm_CreateImage(VkDevice d, const VkImageCreateInfo *i, const VkAllocationCallbacks *a, VkImage *im) {
    idm_chain_note("vkCreateImage", i->pNext, NULL, 0);
    VkResult r = (VkResult)IDM_CALL(vkCreateImage, U(d), U(i), U(a), U(im));
    if (idm_detail && r == VK_SUCCESS) {
        uint64_t k = mix(mix(mix(mix(mix(mix(11, i->format), i->imageType), i->flags), i->usage), i->samples),
                         (i->mipLevels > 1) | (i->arrayLayers > 1) << 1 | (uint64_t)i->tiling << 2);
        if (first_kind(k)) IDM_DETAIL(300, "image kind: format %d type %d flags 0x%x usage 0x%x samples %d tiling %d (first: %ux%ux%u, %u mips, %u layers; Metal format %u)\n",
                                      i->format, i->imageType, i->flags, i->usage, i->samples, i->tiling, i->extent.width, i->extent.height,
                                      i->extent.depth, i->mipLevels, i->arrayLayers, ((RnImage *)*im)->format);
    }
    return r;
}
static void VKAPI_CALL idm_DestroyImage(VkDevice d, VkImage im, const VkAllocationCallbacks *a) {
    if (im) idm_place_gone((void *)im, ((RnImage *)im)->mem);
    IDM_CALL(vkDestroyImage, U(d), U(im), U(a));
}
static void VKAPI_CALL idm_GetImageMemoryRequirements(VkDevice d, VkImage im, VkMemoryRequirements *r) { IDM_CALL(vkGetImageMemoryRequirements, U(d), U(im), U(r)); }
static void VKAPI_CALL idm_GetImageMemoryRequirements2(VkDevice d, const VkImageMemoryRequirementsInfo2 *i, VkMemoryRequirements2 *r) {
    idm_GetImageMemoryRequirements(d, i->image, &r->memoryRequirements); dedicated(r->pNext);
}
static void VKAPI_CALL idm_GetImageSparseMemoryRequirements(VkDevice d, VkImage im, uint32_t *count, VkSparseImageMemoryRequirements *r) {
    (void)d; (void)im; (void)r; *count = 0;
}
static void VKAPI_CALL idm_GetImageSparseMemoryRequirements2(VkDevice d, const VkImageSparseMemoryRequirementsInfo2 *i, uint32_t *count,
                                                             VkSparseImageMemoryRequirements2 *r) {
    (void)d; (void)i; (void)r; *count = 0;
}
// maintenance4 (Vulkan 1.3): the requirements of a buffer or image not made yet: one is made, asked and destroyed
static void VKAPI_CALL idm_GetDeviceBufferMemoryRequirements(VkDevice d, const VkDeviceBufferMemoryRequirements *i, VkMemoryRequirements2 *r) {
    VkBuffer b = VK_NULL_HANDLE;
    memset(&r->memoryRequirements, 0, sizeof r->memoryRequirements);
    if (idm_CreateBuffer(d, i->pCreateInfo, NULL, &b) || !b) return;
    VkBufferMemoryRequirementsInfo2 bi = {.sType = VK_STRUCTURE_TYPE_BUFFER_MEMORY_REQUIREMENTS_INFO_2, .buffer = b};
    idm_GetBufferMemoryRequirements2(d, &bi, r);
    idm_DestroyBuffer(d, b, NULL);
}
static void VKAPI_CALL idm_GetDeviceImageMemoryRequirements(VkDevice d, const VkDeviceImageMemoryRequirements *i, VkMemoryRequirements2 *r) {
    VkImage im = VK_NULL_HANDLE;
    memset(&r->memoryRequirements, 0, sizeof r->memoryRequirements);
    if (idm_CreateImage(d, i->pCreateInfo, NULL, &im) || !im) return;
    VkImageMemoryRequirementsInfo2 ii = {.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_REQUIREMENTS_INFO_2, .image = im};
    idm_GetImageMemoryRequirements2(d, &ii, r);
    idm_DestroyImage(d, im, NULL);
}
static void VKAPI_CALL idm_GetDeviceImageSparseMemoryRequirements(VkDevice d, const VkDeviceImageMemoryRequirements *i, uint32_t *count,
                                                                  VkSparseImageMemoryRequirements2 *r) {
    (void)d; (void)i; (void)r; *count = 0;
}
static VkResult VKAPI_CALL idm_BindImageMemory(VkDevice d, VkImage im, VkDeviceMemory m, VkDeviceSize off) {
    if (im) idm_place_gone((void *)im, ((RnImage *)im)->mem);   // (bound before: that place is given up)
    VkResult r = (VkResult)IDM_CALL(vkBindImageMemory, U(d), U(im), U(m), off);
    if (r == VK_SUCCESS && im) idm_place_note(1, (void *)im, (void *)m, off, ((RnImage *)im)->size);
    return r;
}
static VkResult VKAPI_CALL idm_BindImageMemory2(VkDevice d, uint32_t n, const VkBindImageMemoryInfo *i) {
    for (uint32_t k = 0; k < n; k++) { VkResult r = idm_BindImageMemory(d, i[k].image, i[k].memory, i[k].memoryOffset); if (r) return r; }
    return VK_SUCCESS;
}
static void VKAPI_CALL idm_GetImageSubresourceLayout(VkDevice d, VkImage im, const VkImageSubresource *s, VkSubresourceLayout *l) {
    (void)d; (void)im; (void)s; memset(l, 0, sizeof *l);   // optimal images only: no linear layout to report
}
static RnImageView *view_take(RnImageView *fresh);   // (below: records reused)
int idm_block_kind(uint32_t image_format, uint32_t view_format);   // upload.m: block views
void idm_block_view_make(void *view, uint32_t view_format, int kind);
void idm_block_view_gone(void *view);
static VkResult VKAPI_CALL idm_CreateImageView(VkDevice d, const VkImageViewCreateInfo *i, const VkAllocationCallbacks *a, VkImageView *v) {
    idm_chain_note("vkCreateImageView", i->pNext, NULL, 0);
    // a compressed image viewed uncompressed or the other way: Metal makes no such view (upload.m); the renderer makes
    // one in the image's own format, then the view gets a texture of its own
    const RnImage *im0 = (const RnImage *)i->image;
    int bk = im0 && im0->tex ? idm_block_kind(im0->ci.format, i->format) : 0;
    VkImageViewCreateInfo same;
    if (bk) { same = *i; same.format = im0->ci.format; same.components = (VkComponentMapping){0}; }
    VkResult r = (VkResult)IDM_CALL(vkCreateImageView, U(d), U(bk ? &same : i), U(a), U(v));
    if (r == VK_SUCCESS) *v = (VkImageView)view_take((RnImageView *)*v);
    if (r == VK_SUCCESS && bk) { RnImageView *rv = (RnImageView *)*v; rv->ci.format = i->format; idm_block_view_make(rv, i->format, bk); }
    const RnImage *im = (const RnImage *)i->image;
    if (idm_detail && r == VK_SUCCESS && im) {
        const VkImageSubresourceRange *s = &i->subresourceRange;
        bool all_mips = s->baseMipLevel == 0 && (s->levelCount == VK_REMAINING_MIP_LEVELS || s->levelCount == im->ci.mipLevels);
        bool all_layers = s->baseArrayLayer == 0 && (s->layerCount == VK_REMAINING_ARRAY_LAYERS || s->layerCount == im->ci.arrayLayers);
        uint64_t k = mix(mix(mix(mix(mix(mix(mix(13, im->ci.format), i->format), i->viewType), im->ci.imageType),
                         (uint64_t)i->components.r | (uint64_t)i->components.g << 8 | (uint64_t)i->components.b << 16 | (uint64_t)i->components.a << 24),
                         s->aspectMask), (uint64_t)all_mips | (uint64_t)all_layers << 1 | (uint64_t)(im->ci.flags & VK_IMAGE_CREATE_CUBE_COMPATIBLE_BIT) << 2);
        if (first_kind(k)) IDM_DETAIL(300, "view kind: image format %d (type %d, flags 0x%x) as format %d, view type %d, swizzle %d %d %d %d, "
                                      "aspect 0x%x, mips %u+%u of %u, layers %u+%u of %u\n", im->ci.format, im->ci.imageType, im->ci.flags, i->format,
                                      i->viewType, i->components.r, i->components.g, i->components.b, i->components.a, s->aspectMask,
                                      s->baseMipLevel, s->levelCount, im->ci.mipLevels, s->baseArrayLayer, s->layerCount, im->ci.arrayLayers);
    }
    return r;
}
// Destroyed image views, buffer views and samplers: their Metal object is released (deferred, as before) and the small
// record is kept, empty, never freed. In Vulkan a descriptor is a value copied when written: a set may still hold a
// destroyed view in slots no shader reads (Wolfenstein: Youngblood's material tables after a level ends). Encoding a
// set reads every slot (cmd.m: texture_id, sampler_id); a freed record read there crashed, under the large-table lock
// (the next draw then waited forever). An empty record encodes as 0, which Metal reads as no texture or sampler.
// The emptied records are reused (games destroy and make views all the time while streaming textures: Youngblood
// over 1,000 a second): a new view or sampler takes one from the free list, the renderer's new record copied in, its
// Metal pointer set last. A stale slot then reads an empty record (0) or a live object (a valid texture in a slot no
// shader reads), never freed memory; the records number at most the peak of live objects. IDM_LOG=1: records made and
// reused, every 600 frames.
static pthread_mutex_t free_mu = PTHREAD_MUTEX_INITIALIZER;
static void **free_views, **free_samplers;
static uint32_t n_free_views, cap_free_views, n_free_samplers, cap_free_samplers;
static _Atomic uint64_t n_made_views, n_reused_views, n_made_samplers, n_reused_samplers;
static void free_push(void ***list, uint32_t *n, uint32_t *cap, void *r) {
    pthread_mutex_lock(&free_mu);
    if (*n == *cap) { uint32_t c = *cap ? *cap * 2 : 1024; void **l = realloc(*list, c * sizeof *l); if (l) { *list = l; *cap = c; } }
    if (*n < *cap) (*list)[(*n)++] = r;   // (no room: the record stays empty, never freed)
    pthread_mutex_unlock(&free_mu);
}
static void *free_pop(void **list, uint32_t *n) {
    pthread_mutex_lock(&free_mu);
    void *r = *n ? list[--*n] : NULL;
    pthread_mutex_unlock(&free_mu);
    return r;
}
static void view_retire(RnImageView *v) {
    if (!v) return;
    void *t = __atomic_exchange_n(&v->tex, NULL, __ATOMIC_ACQ_REL);
    rn_defer_release(t);
    v->image = NULL; v->rid = 0; v->rid_of = NULL;
    idm_ledger_view(v, 0);
    free_push(&free_views, &n_free_views, &cap_free_views, v);
}
// IDM_VIEW_REUSE=0 (debugging, default on): destroyed views' records are never reused. A table slot the game left
// pointing at a destroyed view then reads as no texture, not as the next view made (another texture: on Windows such
// a slot shows the old texture's memory, still unchanged).
static bool view_reuse(void) {
    static int on = -1;
    if (on < 0) { const char *e = getenv("IDM_VIEW_REUSE"); on = !(e && *e == '0'); if (!on) IDM_LOG("IDM_VIEW_REUSE=0: records of destroyed views are not reused\n"); }
    return on;
}
// a new view: into a reused record when there is one (fresh is freed), else fresh itself
static RnImageView *view_take(RnImageView *fresh) {
    RnImageView *r = fresh && view_reuse() ? free_pop(free_views, &n_free_views) : NULL;
    if (!r) { if (fresh) n_made_views++; idm_ledger_view(fresh, 1); return fresh; }
    r->image = fresh->image; r->ci = fresh->ci; r->ci.pNext = NULL; r->rid = 0; r->rid_of = NULL;
    __atomic_store_n(&r->tex, fresh->tex, __ATOMIC_RELEASE);
    free(fresh);
    n_reused_views++;
    idm_ledger_view(r, 1);
    return r;
}
static RnSampler *sampler_take(RnSampler *fresh) {
    RnSampler *r = fresh ? free_pop(free_samplers, &n_free_samplers) : NULL;
    if (!r) { if (fresh) n_made_samplers++; return fresh; }
    r->ci = fresh->ci; r->ci.pNext = NULL; r->rid = 0; r->rid_of = NULL;
    __atomic_store_n(&r->mtl, fresh->mtl, __ATOMIC_RELEASE);
    free(fresh);
    n_reused_samplers++;
    return r;
}
void idm_record_stats(uint64_t out[4]) { out[0] = n_made_views; out[1] = n_reused_views; out[2] = n_made_samplers; out[3] = n_reused_samplers; }
static void VKAPI_CALL idm_DestroyImageView(VkDevice d, VkImageView v, const VkAllocationCallbacks *a) {
    (void)d; (void)a;
    if (v) idm_block_view_gone((RnImageView *)v);
    view_retire((RnImageView *)v);
}
// (After DOOM The Dark Ages Recomp's rn_minmax_emulated, rn_pipeline.m, MIT): does this GPU honour a sampler's
// reduction mode? The recomp measured an M4 ignoring it (the sampler averages, and the games' hidden-object tests then
// hide what is in view) and an M5 honouring it; so did our own test (M4: 2.50, M5 Pro: 4.00). Asked once, when the
// device is made: a maximum sampler between four texels 1, 2, 3, 4 must give 4. Where it does not, the shaders follow
// the mode themselves (convert.cpp's minmax_pass). IDM_MINMAX_SHADER=1: they do so on any GPU; =0: never.
// IDM_MINMAX_HW=0 (for the test): min/max samplers are made as plain ones, as an M4 treats them.
static float minmax_probe(void) {
    float got = -1;
    @autoreleasepool {
        id<MTLDevice> dv = RN_OBJ(id<MTLDevice>, rn_gpu.mtl);
        NSString *src = @"#include <metal_stdlib>\nusing namespace metal;\n"
            "kernel void idm_minmax_probe(texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], device float *o [[buffer(0)]]) {\n"
            "  o[0] = t.sample(s, float2(0.5), level(0.0)).r;\n}\n";
        NSError *e = nil;
        id<MTLLibrary> lib = [dv newLibraryWithSource:src options:nil error:&e];
        id<MTLFunction> f = [lib newFunctionWithName:@"idm_minmax_probe"];
        id<MTLComputePipelineState> pso = f ? [dv newComputePipelineStateWithFunction:f error:&e] : nil;
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:2 height:2 mipmapped:NO];
        td.storageMode = MTLStorageModeShared;
        id<MTLTexture> t = [dv newTextureWithDescriptor:td];
        float texels[4] = {1, 2, 3, 4};
        [t replaceRegion:MTLRegionMake2D(0, 0, 2, 2) mipmapLevel:0 withBytes:texels bytesPerRow:8];
        MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];   // as the games': linear, mip nearest, clamped
        sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterLinear; sd.mipFilter = MTLSamplerMipFilterNearest;
        sd.sAddressMode = sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
        sd.reductionMode = MTLSamplerReductionModeMaximum;
        id<MTLSamplerState> sm = [dv newSamplerStateWithDescriptor:sd];
        id<MTLBuffer> o = [dv newBufferWithLength:16 options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> cb = [[dv newCommandQueue] commandBuffer];
        id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
        if (pso && t && sm && o && enc) {
            [enc setComputePipelineState:pso]; [enc setTexture:t atIndex:0]; [enc setSamplerState:sm atIndex:0];
            [enc setBuffer:o offset:0 atIndex:0];
            [enc dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
            [enc endEncoding]; [cb commit]; [cb waitUntilCompleted];
            if (cb.status == MTLCommandBufferStatusCompleted) got = *(float *)o.contents;
        } else [enc endEncoding];
    }
    return got;
}
// A triangle's corner values in a fragment shader (VK_NV_ / VK_KHR_fragment_shader_barycentric, pervtx.cpp) are Metal
// 4.0's vertex_value<T>. An M4's GPU (family Apple9, macOS 27.3) compiles it without a word and hands out garbage (bits
// 1, 1, 0 for corners 10, 11, 12; an M5 Pro, Apple10: 10, 11, 12; the test program gcorner.mm). Indiana Jones and the
// Great Circle takes its NVIDIA shaders, which read every corner that way, when the GPU is NVIDIA's and the extension
// is listed: on an M4 leaves and grass came out half dark. So the GPU is asked once, with one
// triangle, and where the answer is wrong the two extensions are not listed and their feature says no: the game takes
// its general shaders. IDM_CORNERS=1 lists them anyway, =0 never (an M5 then runs as an M4 does).
// 1: right, 0: wrong, -1: the probe did not run.
static int corners_probe(void) {
    int got = -1;
    @autoreleasepool {
        id<MTLDevice> dv = RN_OBJ(id<MTLDevice>, rn_gpu.mtl) ?: MTLCreateSystemDefaultDevice();
        NSString *src = @"#include <metal_stdlib>\nusing namespace metal;\n"
            "struct V { float4 pos [[position]]; float v [[user(locn0)]]; };\n"
            "vertex V idm_cv_vs(uint vid [[vertex_id]]) {\n"
            "  const float2 p[3] = {float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0)};\n"
            "  V o; o.pos = float4(p[vid], 0.5, 1.0); o.v = 10.0 + float(vid); return o;\n}\n"
            "struct I { vertex_value<float> v [[user(locn0)]]; };\n"
            "fragment float4 idm_cv_fs(I in [[stage_in]]) {\n"
            "  return float4(in.v.get(vertex_index::first), in.v.get(vertex_index::second), in.v.get(vertex_index::third), 1.0);\n}\n";
        MTLCompileOptions *o = [MTLCompileOptions new];
        o.languageVersion = MTLLanguageVersion4_0;
        NSError *e = nil;
        id<MTLLibrary> lib = [dv newLibraryWithSource:src options:o error:&e];
        if (!lib) return 0;   // (no Metal 4.0 language: no corner values either)
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [lib newFunctionWithName:@"idm_cv_vs"]; pd.fragmentFunction = [lib newFunctionWithName:@"idm_cv_fs"];
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Float;
        id<MTLRenderPipelineState> pso = [dv newRenderPipelineStateWithDescriptor:pd error:&e];
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:4 height:4 mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead; td.storageMode = MTLStorageModeShared;
        id<MTLTexture> t = [dv newTextureWithDescriptor:td];
        if (!pso || !t) return pso ? -1 : 0;
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor new];
        rp.colorAttachments[0].texture = t; rp.colorAttachments[0].loadAction = MTLLoadActionClear; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLCommandBuffer> cb = [[dv newCommandQueue] commandBuffer];
        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
        [enc setRenderPipelineState:pso];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [enc endEncoding]; [cb commit]; [cb waitUntilCompleted];
        if (cb.status == MTLCommandBufferStatusCompleted) {
            float px[4] = {0};
            [t getBytes:px bytesPerRow:64 fromRegion:MTLRegionMake2D(1, 1, 1, 1) mipmapLevel:0];
            got = px[0] == 10.0f && px[1] == 11.0f && px[2] == 12.0f;
        }
    }
    return got;
}
static bool corners_on(void) {
    static int on; static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *e = getenv("IDM_CORNERS");
        bool set = e && (*e == '0' || *e == '1') && !e[1];
        int got = corners_probe();
        on = set ? *e == '1' : got != 0;
        IDM_LOG("corner values: a triangle's three corner values in a fragment shader (Metal 4.0's vertex_value) are %s on this GPU: "
                "VK_NV_ and VK_KHR_fragment_shader_barycentric are %s%s\n", got > 0 ? "right" : got < 0 ? "not known (the probe did not run)" : "wrong",
                on ? "listed" : "not listed, their feature says no", set ? " (IDM_CORNERS)" : on ? " (IDM_CORNERS=0: not listed)" : " (IDM_CORNERS=1: listed)");
    });
    return on;
}
static int minmax_shader, minmax_hw = 1;   // the shaders follow a sampler's mode; min/max samplers are made as such
static void minmax_setup(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        extern void idm_convert_minmax(int on);
        float got = minmax_probe();
        const char *e = getenv("IDM_MINMAX_SHADER"), *hw = getenv("IDM_MINMAX_HW");
        bool set = e && (*e == '0' || *e == '1') && !e[1];
        // By the probe (for a while only when asked for, while the Great Circle's 2 to 3 frames a
        // second on an M4 were unexplained: that was the game's medium preset, measured with this off).
        minmax_shader = set ? *e == '1' : got >= 0 && got != 4.0f;
        minmax_hw = !(hw && !strcmp(hw, "0"));
        idm_convert_minmax(minmax_shader);
        IDM_LOG("min/max samplers: a maximum sampler between texels 1, 2, 3, 4 gave %.2f: %s\n", got,
                got == 4.0f ? "this GPU honours the reduction mode" : got < 0 ? "the probe did not run" : "this GPU ignores the reduction mode (it averages)");
        IDM_LOG("min/max samplers: %s%s%s\n", minmax_shader ? "the shaders follow a sampler's mode themselves" : "left to the GPU",
                set ? " (IDM_MINMAX_SHADER)" : minmax_shader ? " (IDM_MINMAX_SHADER=0: left to the GPU)" : " (IDM_MINMAX_SHADER=1: in the shaders)",
                minmax_hw ? "" : "; IDM_MINMAX_HW=0: min/max samplers are made as plain ones");
    });
}
static VkResult VKAPI_CALL idm_CreateSampler(VkDevice d, const VkSamplerCreateInfo *i, const VkAllocationCallbacks *a, VkSampler *s) {
    static const int known[] = {VK_STRUCTURE_TYPE_SAMPLER_REDUCTION_MODE_CREATE_INFO};   // read by the renderer (patch 0020)
    idm_chain_note("vkCreateSampler", i->pNext, known, 1);
    int red = 0;   // VkSamplerReductionMode: 0 weighted average, 1 min, 2 max
    for (const VkBaseInStructure *n = i->pNext; n; n = n->pNext)
        if (n->sType == VK_STRUCTURE_TYPE_SAMPLER_REDUCTION_MODE_CREATE_INFO) red = (int)((const VkSamplerReductionModeCreateInfo *)n)->reductionMode;
    minmax_setup();
    VkSamplerCreateInfo plain = *i; plain.pNext = NULL;   // (IDM_MINMAX_HW=0: without the reduction mode, the chain's one structure the renderer reads)
    VkResult r = (VkResult)IDM_CALL(vkCreateSampler, U(d), U(red && !minmax_hw ? &plain : i), U(a), U(s));
    if (r == VK_SUCCESS) *s = (VkSampler)sampler_take((RnSampler *)*s);
    if (r == VK_SUCCESS && minmax_shader) {   // the mode as the shaders read it: only a sampler that filters has more than one texel to choose from
        extern void idm_minmax_note(void *sampler, uint32_t mode);
        bool lin = i->magFilter == VK_FILTER_LINEAR || i->minFilter == VK_FILTER_LINEAR;
        idm_minmax_note((void *)*s, (red == 1 || red == 2) && lin ? (uint32_t)red | (i->mipmapMode == VK_SAMPLER_MIPMAP_MODE_LINEAR ? 4u : 0u) : 0);
    }
    if (red && r == VK_SUCCESS) IDM_ONCE(2, "sampler: the game makes a %s sampler (filter mag %d min %d mip %d, LOD %g..%g)\n", red == 1 ? "min" : red == 2 ? "max" : "min/max",
                                         i->magFilter, i->minFilter, i->mipmapMode, i->minLod, i->maxLod);
    if (idm_detail && r == VK_SUCCESS) {
        uint32_t bias, lo, hi, an; memcpy(&bias, &i->mipLodBias, 4); memcpy(&lo, &i->minLod, 4); memcpy(&hi, &i->maxLod, 4); memcpy(&an, &i->maxAnisotropy, 4);
        uint64_t k = mix(mix(mix(mix(mix(mix(17, (uint64_t)i->magFilter | (uint64_t)i->minFilter << 4 | (uint64_t)i->mipmapMode << 8 |
                         (uint64_t)i->addressModeU << 12 | (uint64_t)i->addressModeV << 16 | (uint64_t)i->addressModeW << 20 |
                         (uint64_t)i->anisotropyEnable << 24 | (uint64_t)i->compareEnable << 25 | (uint64_t)i->unnormalizedCoordinates << 26 |
                         (uint64_t)i->compareOp << 28 | (uint64_t)i->borderColor << 32), bias), lo), hi), an), (uint64_t)(i->pNext != NULL) | (uint64_t)red << 1);
        if (first_kind(k)) IDM_DETAIL(300, "sampler kind: filter mag %d min %d mip %d, address %d %d %d, LOD bias %g, LOD %g..%g, anisotropy %s%g, "
                                      "compare %s%d, border %d, unnormalized %d%s%s\n", i->magFilter, i->minFilter, i->mipmapMode, i->addressModeU,
                                      i->addressModeV, i->addressModeW, i->mipLodBias, i->minLod, i->maxLod, i->anisotropyEnable ? "" : "off ",
                                      i->maxAnisotropy, i->compareEnable ? "" : "off ", i->compareOp, i->borderColor, i->unnormalizedCoordinates,
                                      red == 1 ? ", reduction min" : red == 2 ? ", reduction max" : "", i->pNext ? ", with a pNext chain" : "");
    }
    return r;
}
static void VKAPI_CALL idm_DestroySampler(VkDevice d, VkSampler s, const VkAllocationCallbacks *a) {
    (void)d; (void)a;
    RnSampler *sm = (RnSampler *)s;   // kept, empty (see view_retire)
    if (!sm) return;
    if (minmax_shader) { extern void idm_minmax_note(void *sampler, uint32_t mode); idm_minmax_note(sm, 0); }
    rn_defer_release(__atomic_exchange_n(&sm->mtl, NULL, __ATOMIC_ACQ_REL));
    sm->rid = 0; sm->rid_of = NULL;
    free_push(&free_samplers, &n_free_samplers, &cap_free_samplers, sm);
}

// a texel buffer view: a texture over the buffer's memory, held as an image view (the descriptor code reads its tex)
static VkResult VKAPI_CALL idm_CreateBufferView(VkDevice d, const VkBufferViewCreateInfo *i, const VkAllocationCallbacks *a, VkBufferView *out) {
    (void)d; (void)a;
    RnBuffer *b = (RnBuffer *)i->buffer;
    MTLPixelFormat pf = (MTLPixelFormat)rn_mtl_format(i->format);
    if (!b || !b->mtl || !pf) { IDM_ONCE(8, "buffer view: no buffer memory or format %d\n", i->format); return VK_ERROR_FORMAT_NOT_SUPPORTED; }
    uint32_t bw, bh, bytes; rn_block_of(pf, &bw, &bh, &bytes);
    VkDeviceSize range = i->range == VK_WHOLE_SIZE ? b->size - i->offset : i->range;
    NSUInteger texels = (NSUInteger)(range / bytes);
    @autoreleasepool {
        id<MTLBuffer> mb = RN_OBJ(id<MTLBuffer>, b->mtl);
        MTLTextureDescriptor *td = [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:pf width:texels
                                    resourceOptions:mb.resourceOptions usage:MTLTextureUsageShaderRead |
                                    ((b->usage & VK_BUFFER_USAGE_STORAGE_TEXEL_BUFFER_BIT) ? MTLTextureUsageShaderWrite : 0)];
        id<MTLTexture> t = [mb newTextureWithDescriptor:td offset:b->offset + i->offset bytesPerRow:texels * bytes];
        if (!t) { IDM_ONCE(8, "buffer view: no texture (format %d, %lu texels)\n", i->format, (unsigned long)texels); return VK_ERROR_FORMAT_NOT_SUPPORTED; }
        RnImageView *v = calloc(1, sizeof *v);
        v->tex = RN_RETAIN(t);
        *out = (VkBufferView)view_take(v);
    }
    return VK_SUCCESS;
}
static void VKAPI_CALL idm_DestroyBufferView(VkDevice d, VkBufferView bv, const VkAllocationCallbacks *a) {
    (void)d; (void)a; view_retire((RnImageView *)bv);   // kept, empty (see view_retire)
}

// ---------------- descriptors ----------------
static VkResult VKAPI_CALL idm_CreateDescriptorSetLayout(VkDevice d, const VkDescriptorSetLayoutCreateInfo *i, const VkAllocationCallbacks *a, VkDescriptorSetLayout *l) {
    { static const int known[] = {VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_BINDING_FLAGS_CREATE_INFO};
      idm_chain_note("vkCreateDescriptorSetLayout", i->pNext, known, 1); }
    for (uint32_t k = 0; k < i->bindingCount; k++)
        if (i->pBindings[k].pImmutableSamplers) IDM_ONCE(4, "descriptor set layout: immutable samplers (binding %u) are not taken yet\n", i->pBindings[k].binding);
    bool nv = false;   // VK_NV_ray_tracing's structures: KHR's type (rtnv.m)
    for (uint32_t k = 0; k < i->bindingCount; k++) nv |= (uint32_t)i->pBindings[k].descriptorType == VK_DESCRIPTOR_TYPE_ACCELERATION_STRUCTURE_NV;
    if (!nv) return (VkResult)IDM_CALL(vkCreateDescriptorSetLayout, U(d), U(i), U(a), U(l));
    VkDescriptorSetLayoutBinding *b = malloc(i->bindingCount * sizeof *b);
    memcpy(b, i->pBindings, i->bindingCount * sizeof *b);
    for (uint32_t k = 0; k < i->bindingCount; k++)
        if ((uint32_t)b[k].descriptorType == VK_DESCRIPTOR_TYPE_ACCELERATION_STRUCTURE_NV) b[k].descriptorType = VK_DESCRIPTOR_TYPE_ACCELERATION_STRUCTURE_KHR;
    VkDescriptorSetLayoutCreateInfo c = *i; c.pBindings = b;
    VkResult r = (VkResult)IDM_CALL(vkCreateDescriptorSetLayout, U(d), U(&c), U(a), U(l));
    free(b);
    return r;
}
static void VKAPI_CALL idm_DestroyDescriptorSetLayout(VkDevice d, VkDescriptorSetLayout l, const VkAllocationCallbacks *a) { IDM_CALL(vkDestroyDescriptorSetLayout, U(d), U(l), U(a)); }
static VkResult VKAPI_CALL idm_CreateDescriptorPool(VkDevice d, const VkDescriptorPoolCreateInfo *i, const VkAllocationCallbacks *a, VkDescriptorPool *p) {
    VkDescriptorPoolSize *s = malloc((i->poolSizeCount ? i->poolSizeCount : 1) * sizeof *s);   // (NV's structure type: KHR's)
    for (uint32_t k = 0; k < i->poolSizeCount; k++) {
        s[k] = i->pPoolSizes[k];
        if ((uint32_t)s[k].type == VK_DESCRIPTOR_TYPE_ACCELERATION_STRUCTURE_NV) s[k].type = VK_DESCRIPTOR_TYPE_ACCELERATION_STRUCTURE_KHR;
    }
    VkDescriptorPoolCreateInfo c = *i; c.pPoolSizes = s;
    VkResult r = (VkResult)IDM_CALL(vkCreateDescriptorPool, U(d), U(&c), U(a), U(p));
    free(s);
    return r;
}
static void VKAPI_CALL idm_DestroyDescriptorPool(VkDevice d, VkDescriptorPool p, const VkAllocationCallbacks *a) { IDM_CALL(vkDestroyDescriptorPool, U(d), U(p), U(a)); }
static VkResult VKAPI_CALL idm_ResetDescriptorPool(VkDevice d, VkDescriptorPool p, VkDescriptorPoolResetFlags f) { return (VkResult)IDM_CALL(vkResetDescriptorPool, U(d), U(p), f); }
static VkResult VKAPI_CALL idm_AllocateDescriptorSets(VkDevice d, const VkDescriptorSetAllocateInfo *i, VkDescriptorSet *s) {
    return (VkResult)IDM_CALL(vkAllocateDescriptorSets, U(d), U(i), U(s));
}
static VkResult VKAPI_CALL idm_FreeDescriptorSets(VkDevice d, VkDescriptorPool p, uint32_t n, const VkDescriptorSet *s) {
    idm_ledger_sets_gone(n, s);
    return (VkResult)IDM_CALL(vkFreeDescriptorSets, U(d), U(p), n, U(s));
}
static void VKAPI_CALL idm_UpdateDescriptorSets(VkDevice d, uint32_t nw, const VkWriteDescriptorSet *w, uint32_t nc, const VkCopyDescriptorSet *c) {
    VkWriteDescriptorSet *nv = idm_nv_writes(nw, w);   // (NV's structures: as KHR's, rtnv.m)
    IDM_CALL(vkUpdateDescriptorSets, U(d), nw, U(nv ? nv : w), nc, U(c));
    idm_ledger_writes(nw, nv ? nv : w, nc, c);   // (IDM_TABLE_LOG=1: the large tables' slot ledger)
    idm_nv_writes_free(nw, nv, w);
}

// ---------------- queries ----------------
static VkResult VKAPI_CALL idm_CreateQueryPool(VkDevice d, const VkQueryPoolCreateInfo *i, const VkAllocationCallbacks *a, VkQueryPool *p) {
    VkQueryPoolCreateInfo c = *i;   // (VK_NV_ray_tracing's compacted size query: KHR's)
    if ((uint32_t)c.queryType == VK_QUERY_TYPE_ACCELERATION_STRUCTURE_COMPACTED_SIZE_NV) c.queryType = VK_QUERY_TYPE_ACCELERATION_STRUCTURE_COMPACTED_SIZE_KHR;
    return (VkResult)IDM_CALL(vkCreateQueryPool, U(d), U(&c), U(a), U(p));
}
static void VKAPI_CALL idm_DestroyQueryPool(VkDevice d, VkQueryPool p, const VkAllocationCallbacks *a) { IDM_CALL(vkDestroyQueryPool, U(d), U(p), U(a)); }
static VkResult VKAPI_CALL idm_GetQueryPoolResults(VkDevice d, VkQueryPool p, uint32_t first, uint32_t n, size_t size, void *data,
                                                   VkDeviceSize stride, VkQueryResultFlags f) {
    return (VkResult)IDM_CALL(vkGetQueryPoolResults, U(d), U(p), first, n, size, U(data), stride, f);
}

// ---------------- fences and semaphores ----------------
static VkResult VKAPI_CALL idm_CreateFence(VkDevice d, const VkFenceCreateInfo *i, const VkAllocationCallbacks *a, VkFence *f) { return (VkResult)IDM_CALL(vkCreateFence, U(d), U(i), U(a), U(f)); }
static void VKAPI_CALL idm_DestroyFence(VkDevice d, VkFence f, const VkAllocationCallbacks *a) { idm_fw_forget((void *)f); IDM_CALL(vkDestroyFence, U(d), U(f), U(a)); }
static VkResult VKAPI_CALL idm_ResetFences(VkDevice d, uint32_t n, const VkFence *f) {
    for (uint32_t i = 0; i < n; i++) idm_fw_note(IDM_FW_RESET, (void *)f[i], 0, 0);
    return (VkResult)IDM_CALL(vkResetFences, U(d), n, U(f));
}
static VkResult VKAPI_CALL idm_GetFenceStatus(VkDevice d, VkFence f) { return idm_fw_status(d, f); }
static VkResult VKAPI_CALL idm_WaitForFences(VkDevice d, uint32_t n, const VkFence *f, VkBool32 all, uint64_t timeout) {
    return idm_fw_wait(d, n, f, all, timeout);   // (the fence watch, IDM_LOG=1; otherwise the renderer's wait as it is)
}
// a timeline semaphore is the same object; vk12.m keeps its value in the shared event
static VkResult VKAPI_CALL idm_CreateSemaphore(VkDevice d, const VkSemaphoreCreateInfo *i, const VkAllocationCallbacks *a, VkSemaphore *s) {
    const VkSemaphoreTypeCreateInfo *t = NULL;
    for (const VkBaseInStructure *n = i->pNext; n; n = n->pNext)
        if (n->sType == VK_STRUCTURE_TYPE_SEMAPHORE_TYPE_CREATE_INFO && ((const VkSemaphoreTypeCreateInfo *)n)->semaphoreType == VK_SEMAPHORE_TYPE_TIMELINE)
            t = (const VkSemaphoreTypeCreateInfo *)n;
    VkResult r = (VkResult)IDM_CALL(vkCreateSemaphore, U(d), U(i), U(a), U(s));
    if (r == VK_SUCCESS && t && *s) idm_tl_add((void *)*s, t->initialValue);
    return r;
}
static void VKAPI_CALL idm_DestroySemaphore(VkDevice d, VkSemaphore s, const VkAllocationCallbacks *a) {
    idm_tl_remove((void *)s);
    IDM_CALL(vkDestroySemaphore, U(d), U(s), U(a));
}
// calibrated timestamps (vk12.m): the device's domain and the host's two monotonic clocks
static VkResult VKAPI_CALL idm_GetPhysicalDeviceCalibrateableTimeDomainsKHR(VkPhysicalDevice pd, uint32_t *count, VkTimeDomainKHR *d) {
    (void)pd;
    static const VkTimeDomainKHR all[] = {VK_TIME_DOMAIN_DEVICE_KHR, VK_TIME_DOMAIN_CLOCK_MONOTONIC_KHR, VK_TIME_DOMAIN_CLOCK_MONOTONIC_RAW_KHR};
    if (!d) { *count = N(all); return VK_SUCCESS; }
    uint32_t k = MIN(*count, (uint32_t)N(all));
    memcpy(d, all, k * sizeof *d); *count = k;
    return k < N(all) ? VK_INCOMPLETE : VK_SUCCESS;
}
static VkResult VKAPI_CALL idm_QueueBindSparse(VkQueue q, uint32_t n, const VkBindSparseInfo *i, VkFence f) {
    idm_cur_cmd = __func__;
    idm_sparse_note(n, i);
    idm_pend_drain(q);
    VkResult r = (VkResult)IDM_CALL(vkQueueBindSparse, U(q), n, U(i), U(f));
    if (f) idm_fw_note(IDM_FW_SPARSE, (void *)f, ((RnSync *)f)->target, 0);
    return r;
}
static void VKAPI_CALL idm_SetHdrMetadataEXT(VkDevice d, uint32_t n, const VkSwapchainKHR *s, const VkHdrMetadataEXT *m) {
    IDM_CALL(vkSetHdrMetadataEXT, U(d), n, U(s), U(m));   // the renderer keeps the mastering luminances
    for (uint32_t i = 0; i < n && s; i++) idm_swap_hdr_metadata((IdmSwapchain *)s[i]);
}

// ---------------- the rest: cmd.m, pipeline.m, swap.m ----------------
#define IDM_EXTERN(ret, name, params) ret VKAPI_CALL idm_##name params;
#include "idm_funcs.h"
#undef IDM_EXTERN

// ---------------- names ----------------
typedef struct { const char *name; PFN_vkVoidFunction fn; int level; } Entry;   // level 0 global, 1 instance / physical device, 2 device
#define E(level, name) {"vk" #name, (PFN_vkVoidFunction)idm_##name, level}
#define EA(level, alias, name) {"vk" #alias, (PFN_vkVoidFunction)idm_##name, level}
static const Entry entries[] = {
    E(0, CreateInstance), E(0, EnumerateInstanceExtensionProperties), E(0, EnumerateInstanceLayerProperties), E(0, EnumerateInstanceVersion),
    E(1, DestroyInstance), E(1, EnumeratePhysicalDevices),
    E(1, GetPhysicalDeviceProperties), E(1, GetPhysicalDeviceProperties2), EA(1, GetPhysicalDeviceProperties2KHR, GetPhysicalDeviceProperties2),
    E(1, GetPhysicalDeviceFeatures), E(1, GetPhysicalDeviceFeatures2), EA(1, GetPhysicalDeviceFeatures2KHR, GetPhysicalDeviceFeatures2),
    E(1, GetPhysicalDeviceFormatProperties), E(1, GetPhysicalDeviceFormatProperties2), EA(1, GetPhysicalDeviceFormatProperties2KHR, GetPhysicalDeviceFormatProperties2),
    E(1, GetPhysicalDeviceImageFormatProperties), E(1, GetPhysicalDeviceImageFormatProperties2), EA(1, GetPhysicalDeviceImageFormatProperties2KHR, GetPhysicalDeviceImageFormatProperties2),
    E(1, GetPhysicalDeviceSparseImageFormatProperties), E(1, GetPhysicalDeviceSparseImageFormatProperties2), EA(1, GetPhysicalDeviceSparseImageFormatProperties2KHR, GetPhysicalDeviceSparseImageFormatProperties2),
    E(1, GetPhysicalDeviceQueueFamilyProperties), E(1, GetPhysicalDeviceQueueFamilyProperties2), EA(1, GetPhysicalDeviceQueueFamilyProperties2KHR, GetPhysicalDeviceQueueFamilyProperties2),
    E(1, GetPhysicalDeviceMemoryProperties), E(1, GetPhysicalDeviceMemoryProperties2), EA(1, GetPhysicalDeviceMemoryProperties2KHR, GetPhysicalDeviceMemoryProperties2),
    E(1, GetPhysicalDeviceExternalBufferProperties), EA(1, GetPhysicalDeviceExternalBufferPropertiesKHR, GetPhysicalDeviceExternalBufferProperties),
    E(1, GetPhysicalDeviceExternalSemaphoreProperties), EA(1, GetPhysicalDeviceExternalSemaphorePropertiesKHR, GetPhysicalDeviceExternalSemaphoreProperties),
    E(1, GetPhysicalDeviceExternalFenceProperties), EA(1, GetPhysicalDeviceExternalFencePropertiesKHR, GetPhysicalDeviceExternalFenceProperties),
    E(1, EnumerateDeviceExtensionProperties), E(1, EnumerateDeviceLayerProperties), E(1, CreateDevice),
    E(1, CreateMetalSurfaceEXT), E(1, DestroySurfaceKHR), E(1, GetPhysicalDeviceSurfaceSupportKHR),
    E(1, GetPhysicalDeviceSurfaceCapabilitiesKHR), E(1, GetPhysicalDeviceSurfaceCapabilities2KHR),
    E(1, GetPhysicalDeviceSurfaceFormatsKHR), E(1, GetPhysicalDeviceSurfaceFormats2KHR),
    E(1, GetPhysicalDeviceSurfacePresentModesKHR), E(1, GetPhysicalDevicePresentRectanglesKHR),
    E(2, DestroyDevice), E(2, GetDeviceQueue), E(2, GetDeviceQueue2), E(2, DeviceWaitIdle),
    E(2, AllocateMemory), E(2, FreeMemory), E(2, MapMemory), E(2, UnmapMemory), E(2, FlushMappedMemoryRanges),
    EA(2, InvalidateMappedMemoryRanges, FlushMappedMemoryRanges),
    E(2, CreateBuffer), E(2, DestroyBuffer), E(2, GetBufferMemoryRequirements), E(2, GetBufferMemoryRequirements2),
    EA(2, GetBufferMemoryRequirements2KHR, GetBufferMemoryRequirements2), E(2, BindBufferMemory), E(2, BindBufferMemory2),
    EA(2, BindBufferMemory2KHR, BindBufferMemory2),
    E(2, CreateImage), E(2, DestroyImage), E(2, GetImageMemoryRequirements), E(2, GetImageMemoryRequirements2),
    EA(2, GetImageMemoryRequirements2KHR, GetImageMemoryRequirements2), E(2, GetImageSparseMemoryRequirements),
    E(2, GetImageSparseMemoryRequirements2), EA(2, GetImageSparseMemoryRequirements2KHR, GetImageSparseMemoryRequirements2),
    E(2, BindImageMemory), E(2, BindImageMemory2), EA(2, BindImageMemory2KHR, BindImageMemory2), E(2, GetImageSubresourceLayout),
    E(2, CreateImageView), E(2, DestroyImageView), E(2, CreateSampler), E(2, DestroySampler), E(2, CreateBufferView), E(2, DestroyBufferView),
    E(2, CreateDescriptorSetLayout), E(2, DestroyDescriptorSetLayout), E(2, CreateDescriptorPool), E(2, DestroyDescriptorPool),
    E(2, ResetDescriptorPool), E(2, AllocateDescriptorSets), E(2, FreeDescriptorSets), E(2, UpdateDescriptorSets),
    E(2, CreateQueryPool), E(2, DestroyQueryPool), E(2, GetQueryPoolResults),
    E(2, CreateFence), E(2, DestroyFence), E(2, ResetFences), E(2, GetFenceStatus), E(2, WaitForFences),
    E(2, CreateSemaphore), E(2, DestroySemaphore), E(2, QueueBindSparse), E(2, SetHdrMetadataEXT),
    E(2, CreateCuModuleNVX), E(2, CreateCuFunctionNVX), E(2, DestroyCuModuleNVX), E(2, DestroyCuFunctionNVX),
    E(2, GetBufferDeviceAddress), EA(2, GetBufferDeviceAddressKHR, GetBufferDeviceAddress), EA(2, GetBufferDeviceAddressEXT, GetBufferDeviceAddress),
    E(2, CmdCuLaunchKernelNVX), E(2, GetImageViewHandleNVX), E(2, GetImageViewHandle64NVX), E(2, GetImageViewAddressNVX),
    // Vulkan 1.2 and 1.3 (vk12.m and above): the extensions' names too
    E(2, GetDeviceBufferMemoryRequirements), EA(2, GetDeviceBufferMemoryRequirementsKHR, GetDeviceBufferMemoryRequirements),
    E(2, GetDeviceImageMemoryRequirements), EA(2, GetDeviceImageMemoryRequirementsKHR, GetDeviceImageMemoryRequirements),
    E(2, GetDeviceImageSparseMemoryRequirements), EA(2, GetDeviceImageSparseMemoryRequirementsKHR, GetDeviceImageSparseMemoryRequirements),
    E(1, GetPhysicalDeviceCalibrateableTimeDomainsKHR), EA(1, GetPhysicalDeviceCalibrateableTimeDomainsEXT, GetPhysicalDeviceCalibrateableTimeDomainsKHR),
    EA(2, GetCalibratedTimestampsEXT, GetCalibratedTimestampsKHR),
    EA(2, QueueSubmit2KHR, QueueSubmit2), EA(2, CmdPipelineBarrier2KHR, CmdPipelineBarrier2), EA(2, CmdWriteTimestamp2KHR, CmdWriteTimestamp2),
    EA(2, GetSemaphoreCounterValueKHR, GetSemaphoreCounterValue), EA(2, SignalSemaphoreKHR, SignalSemaphore), EA(2, WaitSemaphoresKHR, WaitSemaphores),
    EA(2, ResetQueryPoolEXT, ResetQueryPool),
    EA(2, MapMemory2KHR, MapMemory2), EA(2, UnmapMemory2KHR, UnmapMemory2),
    EA(2, CmdCopyBuffer2KHR, CmdCopyBuffer2), EA(2, CmdCopyImage2KHR, CmdCopyImage2), EA(2, CmdCopyBufferToImage2KHR, CmdCopyBufferToImage2),
    EA(2, CmdCopyImageToBuffer2KHR, CmdCopyImageToBuffer2), EA(2, CmdBlitImage2KHR, CmdBlitImage2), EA(2, CmdResolveImage2KHR, CmdResolveImage2),
    EA(2, CreateRenderPass2KHR, CreateRenderPass2), EA(2, CmdBeginRenderPass2KHR, CmdBeginRenderPass2),
    EA(2, CmdNextSubpass2KHR, CmdNextSubpass2), EA(2, CmdEndRenderPass2KHR, CmdEndRenderPass2),
    EA(2, CmdBeginRenderingKHR, CmdBeginRendering), EA(2, CmdEndRenderingKHR, CmdEndRendering),
    EA(2, CmdSetCullModeEXT, CmdSetCullMode), EA(2, CmdSetFrontFaceEXT, CmdSetFrontFace),
    EA(2, CmdDrawIndirectCountKHR, CmdDrawIndirectCount), EA(2, CmdDrawIndirectCountAMD, CmdDrawIndirectCount),
    EA(2, CmdDrawIndexedIndirectCountKHR, CmdDrawIndexedIndirectCount), EA(2, CmdDrawIndexedIndirectCountAMD, CmdDrawIndexedIndirectCount),
#define IDM_EXTERN(ret, name, params) E(2, name),
#include "idm_funcs.h"
#undef IDM_EXTERN
};
static PFN_vkVoidFunction lookup(const char *name, int max_level) {
    if (!name || strncmp(name, "vk", 2)) return NULL;
    for (size_t i = 0; i < N(entries); i++)
        if (!strcmp(entries[i].name, name)) return entries[i].level <= max_level ? entries[i].fn : NULL;
    return NULL;
}
// functions of extensions that are offered only with a switch: hidden without it
static bool hidden(const char *name) {
    if (!name) return false;
    if (!strcmp(name, "vkGetBufferDeviceAddressEXT")) return !dlss_on() && !rn_rt_enabled();
    if (strstr(name, "NVX")) return !dlss_on();
    if (strstr(name, "vkCmdDrawIndirectCount") || strstr(name, "vkCmdDrawIndexedIndirectCount")) return !probe_on();   // count draws (cmd.m)
    if (strstr(name, "DrawMeshTasks")) return !idm_mesh_on() || (strstr(name, "NV") && shown_vendor() != 0x10de);
    // buffer addresses (Vulkan 1.2's, and KHR's name) also without ray tracing: DOOM: The Dark Ages with IDM_RT=0 stops
    // with "Could not get vkGetBufferDeviceAddress device entry point" (2026-12-11)
    if (!strcmp(name, "vkGetBufferDeviceAddress") || !strcmp(name, "vkGetBufferDeviceAddressKHR")) return false;
    if (strstr(name, "BufferDeviceAddress") || strstr(name, "AccelerationStructure") || strstr(name, "RayTracing") ||
        strstr(name, "TraceRays") || strstr(name, "DeferredOperation") || !strcmp(name, "vkCompileDeferredNV")) return !rn_rt_enabled();
    return false;
}
// IDM_PROBE=1: every device function Kiln lacks gets a stub of its own that logs its name on its first call and
// returns 0 (VK_SUCCESS; outputs are left as they are), so the log shows which ones the game really calls, in order.
// Wine's Vulkan layer asks for every function when the device is made, so "asked for" says nothing; "called" does.
#define PROBE_STUBS 1000
static const char *stub_name[PROBE_STUBS];
static _Atomic uint8_t stub_called[PROBE_STUBS];
static _Atomic uint32_t stub_calls;
static uint64_t probe_hit(int i) {
    if (!atomic_exchange(&stub_called[i], 1)) IDM_LOG("probe: the game calls %s (not in Kiln: a stub, does nothing)\n", stub_name[i] ? stub_name[i] : "?");
    if (++stub_calls == 100000) IDM_LOG("probe: 100000 calls to stubs so far\n");
    return 0;
}
#define STUB_DEF(a, b, c) static uint64_t stub_##a##b##c(void) { return probe_hit(1##a##b##c - 1000); }
#define STUB_REF(a, b, c) (PFN_vkVoidFunction)stub_##a##b##c,
#define STUB10(X, a, b) X(a,b,0) X(a,b,1) X(a,b,2) X(a,b,3) X(a,b,4) X(a,b,5) X(a,b,6) X(a,b,7) X(a,b,8) X(a,b,9)
#define STUB100(X, a) STUB10(X,a,0) STUB10(X,a,1) STUB10(X,a,2) STUB10(X,a,3) STUB10(X,a,4) STUB10(X,a,5) STUB10(X,a,6) STUB10(X,a,7) STUB10(X,a,8) STUB10(X,a,9)
#define STUB1000(X) STUB100(X,0) STUB100(X,1) STUB100(X,2) STUB100(X,3) STUB100(X,4) STUB100(X,5) STUB100(X,6) STUB100(X,7) STUB100(X,8) STUB100(X,9)
STUB1000(STUB_DEF)
static const PFN_vkVoidFunction stub_fn[PROBE_STUBS] = { STUB1000(STUB_REF) };
static PFN_vkVoidFunction probe_stub(const char *name) {
    static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER; static uint32_t n;
    PFN_vkVoidFunction f = NULL;
    pthread_mutex_lock(&mu);
    for (uint32_t i = 0; i < n && !f; i++) if (!strcmp(stub_name[i], name)) f = stub_fn[i];
    if (!f && n < PROBE_STUBS) { stub_name[n] = strdup(name); f = stub_fn[n++]; }
    pthread_mutex_unlock(&mu);
    if (!f) IDM_ONCE(8, "probe: no stub left for %s\n", name);
    return f;
}
static PFN_vkVoidFunction VKAPI_CALL idm_GetDeviceProcAddr(VkDevice d, const char *name) {
    (void)d;
    if (name && !strcmp(name, "vkGetDeviceProcAddr")) return (PFN_vkVoidFunction)idm_GetDeviceProcAddr;
    if (hidden(name)) return NULL;
    if (name && strstr(name, "NVX")) {   // (only with IDM_DLSS=1: the extensions are not offered otherwise)
        if (!dlss_on()) return NULL;
        IDM_ONCE(16, "dlss check: the game asks for %s\n", name);
    }
    PFN_vkVoidFunction f = lookup(name, 2);
    if (!f && name && probe_on()) f = probe_stub(name);
    if (!f && name) IDM_ONCE(64, "not provided: %s\n", name);
    return idm_trace_on() ? idm_trace_wrap(name, f) : f;   // IDM_TRACE=1 (trace.m)
}
static PFN_vkVoidFunction VKAPI_CALL idm_GetInstanceProcAddr(VkInstance in, const char *name) {
    if (name && !strcmp(name, "vkGetInstanceProcAddr")) return (PFN_vkVoidFunction)idm_GetInstanceProcAddr;
    if (name && !strcmp(name, "vkGetDeviceProcAddr")) return (PFN_vkVoidFunction)idm_GetDeviceProcAddr;
    if (hidden(name)) return NULL;
    return lookup(name, in ? 2 : 0);
}

// ---------------- the loader's driver interface (LoaderDriverInterface.md) ----------------
// Version 5: the driver makes its own surfaces and takes any VkApplicationInfo::apiVersion.
EXPORT VKAPI_ATTR VkResult VKAPI_CALL vk_icdNegotiateLoaderICDInterfaceVersion(uint32_t *version) {
    if (!version) return VK_ERROR_INITIALIZATION_FAILED;
    if (*version > 5) *version = 5;
    rn_gpu_init();
    return rn_gpu.mtl ? VK_SUCCESS : VK_ERROR_INCOMPATIBLE_DRIVER;
}
EXPORT VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL vk_icdGetInstanceProcAddr(VkInstance in, const char *name) {
    return idm_GetInstanceProcAddr(in, name);
}
EXPORT VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL vk_icdGetPhysicalDeviceProcAddr(VkInstance in, const char *name) {
    (void)in;
    for (size_t i = 0; i < N(entries); i++)
        if (entries[i].level == 1 && !strcmp(entries[i].name, name)) return entries[i].fn;
    return NULL;
}
