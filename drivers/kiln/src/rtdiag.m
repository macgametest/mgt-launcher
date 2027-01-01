// Kiln: DOOM Eternal's ray tracing check, read from the game's memory (diagnosis, IDM_LOG=1; nothing changed).
//
// The GOG release's check (DOOMEternalx64vk.exe, 0x141cccee0) runs before the game makes its device. It sets the
// engine's "ray tracing supported" flag (0x146692a50; the renderer's RT_SUPPORTED) when all of these hold:
//   - the device lists its seven ray tracing extensions (counted only while r_enableRayTracing is on);
//   - format 91 (R16G16B16A16_UNORM) has VK_FORMAT_FEATURE_ACCELERATION_STRUCTURE_VERTEX_BUFFER_BIT_KHR in bufferFeatures,
//     asked through the function pointer at 0x146692ab8 with the physical device at 0x146692050;
//   - vendor class (0x146692d78) is 2 (AMD), or the device listed VK_NV_mesh_shader (0x146692a5d), or
//     r_allowRayTracingOnOlderGPUs is non-zero;
//   - r_streamStaticModels is on.
// A setting's global holds a pointer to its value object; the value is the 32-bit word at +8 (as the renderer reads
// r_useRayTracing). The values are logged at each format 91 query (the check's own moment: it decides right after it),
// at device creation and at swap chain creation. Reads go through mach_vm_read, so a wrong address logs "unreadable"
// instead of faulting. The addresses are the GOG exe's at its preferred base; Wine places the exe at a random address,
// so the image is found once by walking the process's memory (a PE header whose check bytes match) and every address
// is read relative to where it is.
#include "idm.h"
#include <dlfcn.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <stdatomic.h>

#define COUNT(a) (sizeof (a) / sizeof *(a))

#define EXE_BASE 0x140000000ull   // the GOG exe's preferred base; the addresses below are relative to it
static uint64_t slide;              // where the image is minus EXE_BASE, found by gog_exe()
#define AT(a) ((a) + slide)
#define CHECK_FN 0x141cccee0ull
#define RT_RESULT AT(0x146692a50ull)
#define NV_MESH_MARK AT(0x146692a5dull)
#define VENDOR_CLASS AT(0x146692d78ull)
#define PHYS_DEVICE AT(0x146692050ull)
#define FORMAT_FN AT(0x146692ab8ull)
static const struct { const char *name; uint64_t at; } settings[] = {
    {"r_enableRayTracing", 0x1466f7bc0ull},
    {"r_allowRayTracingOnOlderGPUs", 0x1466f7d20ull},
    {"r_streamStaticModels", 0x145c01840ull},
    {"r_useRayTracing", 0x1466f7ca0ull},
};
static const char *const seven[] = {
    "VK_KHR_buffer_device_address", "VK_KHR_deferred_host_operations", "VK_KHR_pipeline_library",
    "VK_KHR_ray_tracing_pipeline", "VK_KHR_acceleration_structure", "VK_KHR_spirv_1_4", "VK_KHR_shader_float_controls",
};

static bool rd(uint64_t a, void *out, size_t n) {
    mach_vm_size_t got = 0;
    return a && !mach_vm_read_overwrite(mach_task_self(), a, n, (mach_vm_address_t)(uintptr_t)out, &got) && got == n;
}
static uint64_t vm64(uint64_t a, bool *ok) { uint64_t v = 0; if (!rd(a, &v, 8)) *ok = false; return v; }

// a printable "r_..." name pointed to from the first words of a setting's objects: shows the address is that setting
static bool name_at(uint64_t obj, char *out, size_t n) {
    for (uint64_t off = 0; off < 0x80; off += 8) {
        uint64_t q = 0; char s[64] = {0};
        if (!rd(obj + off, &q, 8) || !rd(q, s, sizeof s - 1) || s[0] != 'r' || s[1] != '_') continue;
        size_t k = 2;
        while (k < sizeof s - 1 && s[k] > 0x20 && s[k] < 0x7f) k++;
        if (s[k] != 0 || k < 4) continue;
        snprintf(out, n, "%s", s);
        return true;
    }
    return false;
}

static const uint8_t prologue[] = {0x48, 0x89, 0x5c, 0x24, 0x18, 0x55, 0x56, 0x57, 0x41, 0x54, 0x41, 0x55};

// an x86-64 PE image at a, large enough for the check's globals, whose check bytes match the GOG exe
static bool gog_image_at(uint64_t a) {
    uint8_t mz[2], pe[4], code[sizeof prologue]; uint32_t lfanew = 0, size = 0; uint16_t machine = 0;
    return rd(a, mz, 2) && !memcmp(mz, "MZ", 2) && rd(a + 0x3c, &lfanew, 4) && lfanew <= 4096 &&
           rd(a + lfanew, pe, 4) && !memcmp(pe, "PE\0\0", 4) && rd(a + lfanew + 4, &machine, 2) && machine == 0x8664 &&
           rd(a + lfanew + 24 + 56, &size, 4) && size > 0x66f8000 &&
           rd(a + (CHECK_FN - EXE_BASE), code, sizeof code) && !memcmp(code, prologue, sizeof prologue);
}

// where the GOG exe is: its preferred base first, then the start of every readable region outside the Mac's own
// libraries, then every 64 KB inside such regions that are not writable (a Windows image starts on 64 KB, its header
// is read-only); 0 when not found
static uint64_t find_image(int *pass, int *regions) {
    if (gog_image_at(EXE_BASE)) { *pass = 0; return EXE_BASE; }
    for (int p = 1; p <= 2; p++) {
        mach_vm_address_t addr = 0x10000; *regions = 0;
        for (;;) {
            mach_vm_size_t size = 0; vm_region_basic_info_data_64_t info; mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64; mach_port_t obj;
            if (mach_vm_region(mach_task_self(), &addr, &size, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &cnt, &obj)) break;
            Dl_info dl;
            if ((info.protection & VM_PROT_READ) && !dladdr((void *)(uintptr_t)addr, &dl)) {
                (*regions)++;
                if (p == 1 && gog_image_at(addr)) { *pass = 1; return addr; }
                if (p == 2 && !(info.protection & VM_PROT_WRITE) && size <= (1ull << 31))
                    for (uint64_t a = (addr + 0xffff) & ~0xffffull; a < addr + size; a += 0x10000)
                        if (gog_image_at(a)) { *pass = 2; return a; }
            }
            addr += size;
        }
    }
    return 0;
}

// 1 when this process is the GOG exe (found where Wine placed it, the check's first bytes match), else 0; logged once
static int gog_exe(void) {
    static _Atomic int state = -1;
    if (state >= 0) return state;
    static const char *const how[] = {"at its preferred base", "at a region start", "inside a region"};
    if (strncasecmp(idm_program_name(), "DOOMEternal", 11)) return state = 0;   // only DOOM's exe is looked for
    double t0 = CFAbsoluteTimeGetCurrent(); int pass = 0, regions = 0;
    uint64_t at = find_image(&pass, &regions);
    if (!at) {
        IDM_LOG("rt gate: the GOG exe's image was not found (%d readable regions walked, %.0f ms): no values read\n",
                regions, (CFAbsoluteTimeGetCurrent() - t0) * 1000);
        return state = 0;
    }
    slide = at - EXE_BASE;
    uint32_t lfanew = 0, stamp = 0; uint64_t base = 0;
    rd(at + 0x3c, &lfanew, 4); rd(at + lfanew + 8, &stamp, 4); rd(at + lfanew + 24 + 24, &base, 8);
    IDM_LOG("rt gate: the GOG exe is at 0x%llx, %s (%.0f ms; header's image base 0x%llx, time stamp %08x); the check at "
            "0x%llx matches: its values are logged, every address +0x%llx\n", (unsigned long long)at, how[pass],
            (CFAbsoluteTimeGetCurrent() - t0) * 1000, (unsigned long long)base, stamp, (unsigned long long)AT(CHECK_FN),
            (unsigned long long)slide);
    for (size_t i = 0; i < COUNT(settings); i++) {
        bool ok = true; uint64_t obj = vm64(AT(settings[i].at), &ok); char nm[64] = "";
        bool named = name_at(AT(settings[i].at), nm, sizeof nm) || (ok && name_at(obj, nm, sizeof nm));
        IDM_LOG("rt gate: %s at 0x%llx -> 0x%llx, name found there: %s\n", settings[i].name,
                (unsigned long long)AT(settings[i].at), (unsigned long long)obj, named ? nm : "none");
    }
    return state = 1;
}

static int setting(uint64_t at) {   // the 32-bit value at +8 of the setting's value object; -1 unreadable
    bool ok = true; uint64_t obj = vm64(AT(at), &ok); uint32_t v = 0;
    return ok && rd(obj + 8, &v, 4) ? (int)v : -1;
}
static int byte_at(uint64_t at) { uint8_t v = 0; return rd(at, &v, 1) ? v : -1; }
static int word_at(uint64_t at) { uint32_t v = 0; return rd(at, &v, 4) ? (int)v : -1; }

void idm_rt_gate(const char *when) {
    if (!idm_detail || !gog_exe()) return;
    static _Atomic int lines;
    if (lines++ >= 24) return;
    extern bool rn_rt_enabled(void);
    bool ok = true;
    uint64_t pd = vm64(PHYS_DEVICE, &ok), fn = vm64(FORMAT_FN, &ok);
    IDM_LOG("rt gate (%s): supported flag %d; vendor class %d (1 NVIDIA, 2 AMD); NV mesh marker %d; "
            "r_enableRayTracing %d, r_allowRayTracingOnOlderGPUs %d, r_streamStaticModels %d, r_useRayTracing %d; "
            "physical device 0x%llx, format function 0x%llx; driver ray tracing %s (-1: unreadable)\n",
            when, byte_at(RT_RESULT), word_at(VENDOR_CLASS), byte_at(NV_MESH_MARK),
            setting(settings[0].at), setting(settings[1].at), setting(settings[2].at), setting(settings[3].at),
            (unsigned long long)pd, (unsigned long long)fn, rn_rt_enabled() ? "on" : "off");
}

// format 91 asked (the check asks for it right before it decides): what was answered, then the values it decides on
void idm_rt_gate_format(const char *call, VkFormat f, VkFormatFeatureFlags buffer) {
    if (!idm_detail || f != VK_FORMAT_R16G16B16A16_UNORM) return;
    static _Atomic int lines;
    if (lines++ >= 8) return;
    IDM_LOG("rt gate: %s(format 91) answered bufferFeatures 0x%08x, acceleration structure vertex bit %s\n",
            call, (unsigned)buffer, buffer & VK_FORMAT_FEATURE_ACCELERATION_STRUCTURE_VERTEX_BUFFER_BIT_KHR ? "set" : "NOT set");
    idm_rt_gate("at the format 91 query; the flag is set right after it");
}

// which of the check's seven names the driver handed out (each different list once)
void idm_rt_gate_exts(const VkExtensionProperties *p, uint32_t n) {
    if (!idm_detail) return;
    static _Atomic uint32_t last = UINT32_MAX;
    char missing[400] = ""; size_t used = 0; uint32_t have = 0, mask = 0;
    for (size_t k = 0; k < COUNT(seven); k++) {
        bool found = false;
        for (uint32_t i = 0; i < n && !found; i++) found = !strcmp(p[i].extensionName, seven[k]);
        if (found) { have++; mask |= 1u << k; }
        else if (used + strlen(seven[k]) + 2 < sizeof missing) used += (size_t)snprintf(missing + used, sizeof missing - used, " %s", seven[k]);
    }
    mask |= n << 8;
    if (atomic_exchange(&last, mask) == mask) return;
    IDM_LOG("rt gate: device extensions handed out: %u; of the check's seven ray tracing names %u listed%s%s\n",
            n, have, have < COUNT(seven) ? ", missing:" : "", missing);
}
