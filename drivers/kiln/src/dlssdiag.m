// Kiln: what a game compares against, read from its memory. A game keeps the lists of Vulkan extensions its
// checks need (NVIDIA's NGX list for DLSS, its ray tracing list) in its own memory; when the game makes its device,
// every readable copy of a name outside the Mac's own libraries is found and the extension names stored around it are
// logged, with the address. IDM_DLSS_SCAN=1 (with IDM_DLSS=1) searches for VK_NVX_binary_import; IDM_SCAN=<name>,...
// for the names given. Logging only: nothing is changed. It reads all the game's memory: seconds.
#include "idm.h"
#include <dlfcn.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>

// each distinct set of names is logged once (heap copies of the same list repeat); returns whether it was new
static bool names_near(const uint8_t *buf, size_t len, size_t at, uint64_t base) {
    static uint64_t seen[64]; static int nseen;
    size_t from = at > 4096 ? at - 4096 : 0, to = MIN(len, at + 4096);
    char line[1800]; size_t used = 0; int n = 0;
    used += (size_t)snprintf(line, sizeof line, "memory search: names near 0x%llx:", (unsigned long long)(base + at));
    for (size_t i = from; i + 3 < to; i++) {
        if (buf[i] != 'V' || buf[i + 1] != 'K' || buf[i + 2] != '_' || (i > 0 && buf[i - 1] >= 0x20 && buf[i - 1] < 0x7f)) continue;
        size_t e = i;
        while (e < to && buf[e] >= 0x20 && buf[e] < 0x7f && e - i < 80) e++;
        if (e - i < 6 || (e < to && buf[e] != 0)) { i = e; continue; }
        if (used + (e - i) + 2 < sizeof line) used += (size_t)snprintf(line + used, sizeof line - used, " %.*s", (int)(e - i), (const char *)buf + i);
        n++; i = e;
    }
    const char *names = strchr(line, ':'); names = names ? strchr(names + 1, ':') : line;
    uint64_t h = 1469598103934665603ull;
    for (const char *c = names; *c; c++) h = (h ^ (uint8_t)*c) * 1099511628211ull;
    for (int i = 0; i < nseen; i++) if (seen[i] == h) return false;
    if (nseen < 64) seen[nseen++] = h;
    IDM_LOG("%s (%d)\n", line, n);
    return true;
}

static void search(const char *key, size_t klen) {
    const size_t chunk = 4u << 20, keep = 8192;
    mach_vm_address_t mine = 0;   // the copy buffer, left out of the search
    if (mach_vm_allocate(mach_task_self(), &mine, chunk + keep, VM_FLAGS_ANYWHERE)) return;
    uint8_t *buf = (uint8_t *)(uintptr_t)mine;
    mach_vm_address_t addr = 0x10000; int hits = 0, sets = 0; uint64_t scanned = 0;
    double t0 = CFAbsoluteTimeGetCurrent();
    for (;;) {
        mach_vm_size_t size = 0; vm_region_basic_info_data_64_t info; mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64; mach_port_t obj;
        if (mach_vm_region(mach_task_self(), &addr, &size, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &cnt, &obj)) break;
        Dl_info dl;
        bool skip = !(info.protection & VM_PROT_READ) || size > (1ull << 30) || (mine >= addr && mine < addr + size) || dladdr((void *)(uintptr_t)addr, &dl);
        for (mach_vm_size_t off = 0; !skip && off < size && hits < 4096; off += chunk) {
            mach_vm_size_t want = MIN((mach_vm_size_t)(chunk + keep), size - off), got = 0;
            if (mach_vm_read_overwrite(mach_task_self(), addr + off, want, (mach_vm_address_t)(uintptr_t)buf, &got) || !got) break;
            scanned += got;
            size_t limit = (size_t)MIN(got, (mach_vm_size_t)chunk);   // the overlap is read again by the next chunk
            for (uint8_t *p = buf; (p = memmem(p, (size_t)got - (size_t)(p - buf), key, klen)) && (size_t)(p - buf) < limit; p++) {
                if ((size_t)(p - buf) + klen >= got) break;
                if (sets < 64 && names_near(buf, (size_t)got, (size_t)(p - buf), addr + off)) sets++;
                if (++hits >= 4096) break;
            }
        }
        addr += size;
    }
    mach_vm_deallocate(mach_task_self(), mine, chunk + keep);
    IDM_LOG("memory search for %.*s: %d places, %d new sets of names, %.0f MB read in %.1f s (the Mac's own libraries left out)\n",
            (int)klen, key, hits, sets, scanned / 1048576.0, CFAbsoluteTimeGetCurrent() - t0);
}

// at the game's first vkCreateDevice: the names asked for, one search each
void idm_memory_search(bool dlss) {
    static _Atomic int done; if (done++) return;
    const char *scan = getenv("IDM_DLSS_SCAN");
    if (dlss && scan && !strcmp(scan, "1")) search("VK_NVX_binary_import", strlen("VK_NVX_binary_import"));
    const char *names = getenv("IDM_SCAN");
    for (const char *p = names; p && *p;) {
        const char *e = strchr(p, ','); size_t n = e ? (size_t)(e - p) : strlen(p);
        if (n >= 6 && n < 128) search(p, n);
        p = e ? e + 1 : NULL;
    }
}
