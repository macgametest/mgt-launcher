// Large allocations in the log (Metal 4; off unless IDM_BIG_LOG=1). In the Great Circle 4.5 GB of graphics
// memory is mapped into the process outside what the Metal device counts as allocated, 2.8 GB of it one block that
// comes with the level, and nothing told who makes it. This says who, and changes nothing else:
// - every buffer, heap, texture and acceleration structure the Metal device is asked for, by anyone in the process
//   (the driver, MetalFX, the system), of IDM_BIG_LOG_MB (64) MB or more: one line with its size, its kind, a shared
//   buffer's address, the time of day, and who asked (the callers: a library and an offset in it, or a function's
//   name where the library has names). The device's methods are wrapped; each wrapper calls the method it replaced
//   with the same arguments and returns what it returned;
// - a thread reads the process's memory map every 5 s (IDM_BIG_SCAN=0: off) and logs each mapped graphics region of
//   that size once, when it first sees it: its address, its size and the time. A region whose address is a logged
//   buffer's is that buffer; one with no line near its time was made by no call wrapped here.
#import <Metal/Metal.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <execinfo.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <pthread.h>
#include <stdatomic.h>
#include <time.h>
#include <unistd.h>
#include "idm.h"

static uint64_t big_min = 64ull << 20;
static _Thread_local int big_depth;   // a wrapped method that calls another wrapped one: only the outer one is logged
static void *big_self_base;           // this library's load address: its own callers are given as offsets

static void big_clock(char out[16]) {
    time_t t = time(NULL); struct tm tm; localtime_r(&t, &tm);
    snprintf(out, 16, "%02d:%02d:%02d", tm.tm_hour, tm.tm_min, tm.tm_sec);
}
// the callers, nearest first: "library+0xoffset" or "library function"
static void big_callers(char *out, size_t cap) {
    void *bt[16]; int n = backtrace(bt, 16); size_t len = 0; out[0] = 0;
    for (int i = 2; i < n && len + 96 < cap; i++) {   // (0 is this function, 1 the wrapper)
        Dl_info di = {0};
        if (!dladdr(bt[i], &di) || !di.dli_fname) { len += (size_t)snprintf(out + len, cap - len, "%s%p", len ? " < " : "", bt[i]); continue; }
        const char *lib = strrchr(di.dli_fname, '/'); lib = lib ? lib + 1 : di.dli_fname;
        if (di.dli_fbase == big_self_base || !di.dli_sname)
            len += (size_t)snprintf(out + len, cap - len, "%s%s+0x%lx", len ? " < " : "", di.dli_fbase == big_self_base ? "kiln" : lib,
                                    (unsigned long)((uintptr_t)bt[i] - (uintptr_t)di.dli_fbase));
        else len += (size_t)snprintf(out + len, cap - len, "%s%s %.48s", len ? " < " : "", lib, di.dli_sname);
    }
}
static const char *big_storage(NSUInteger mode) {
    return mode == MTLStorageModeShared ? "shared" : mode == MTLStorageModePrivate ? "private" : mode == MTLStorageModeManaged ? "managed" : "memoryless";
}
static void big_line(const char *what) {
    char who[1024], at[16]; big_callers(who, sizeof who); big_clock(at);
    IDM_LOG("large allocation at %s: %s; asked by %s\n", at, what, who);
}

#define BIG_IN  big_depth++
#define BIG_OUT(cond, ...) do { if (--big_depth == 0 && (cond)) { char w_[256]; snprintf(w_, sizeof w_, __VA_ARGS__); big_line(w_); } } while (0)

// (the wrappers take and return plain pointers: the same registers as the methods', and nothing retained or released here)
typedef void *(*BufFn)(void *, SEL, NSUInteger, MTLResourceOptions);
static BufFn o_buf;
static void *w_buf(void *self, SEL cmd, NSUInteger len, MTLResourceOptions opt) {
    BIG_IN; void *r = o_buf(self, cmd, len, opt);
    BIG_OUT(len >= big_min, "buffer of %.0f MB (%s%s), contents %p", len / 1048576.0, big_storage((opt >> 4) & 15),
            r ? "" : ", not made", r && ((opt >> 4) & 15) == MTLStorageModeShared ? [(__bridge id<MTLBuffer>)r contents] : NULL);
    return r;
}
typedef void *(*BufSparseFn)(void *, SEL, NSUInteger, MTLResourceOptions, MTLSparsePageSize);
static BufSparseFn o_bufsparse;
static void *w_bufsparse(void *self, SEL cmd, NSUInteger len, MTLResourceOptions opt, MTLSparsePageSize page) {
    BIG_IN; void *r = o_bufsparse(self, cmd, len, opt, page);
    BIG_OUT(len >= big_min, "sparse buffer of %.0f MB (%s%s; pages are mapped later)", len / 1048576.0, big_storage((opt >> 4) & 15), r ? "" : ", not made");
    return r;
}
typedef void *(*BufBytesFn)(void *, SEL, const void *, NSUInteger, MTLResourceOptions);
static BufBytesFn o_bufbytes;
static void *w_bufbytes(void *self, SEL cmd, const void *bytes, NSUInteger len, MTLResourceOptions opt) {
    BIG_IN; void *r = o_bufbytes(self, cmd, bytes, len, opt);
    BIG_OUT(len >= big_min, "buffer of %.0f MB filled from memory (%s%s)", len / 1048576.0, big_storage((opt >> 4) & 15), r ? "" : ", not made");
    return r;
}
typedef void *(*BufNoCopyFn)(void *, SEL, void *, NSUInteger, MTLResourceOptions, void *);
static BufNoCopyFn o_bufnocopy;
static void *w_bufnocopy(void *self, SEL cmd, void *bytes, NSUInteger len, MTLResourceOptions opt, void *dealloc) {
    BIG_IN; void *r = o_bufnocopy(self, cmd, bytes, len, opt, dealloc);
    BIG_OUT(len >= big_min, "buffer of %.0f MB on the caller's memory %p (%s%s)", len / 1048576.0, bytes, big_storage((opt >> 4) & 15), r ? "" : ", not made");
    return r;
}
typedef void *(*DescFn)(void *, SEL, void *);
static DescFn o_heap, o_tex, o_asdesc;
static void *w_heap(void *self, SEL cmd, void *desc) {
    MTLHeapDescriptor *d = (__bridge MTLHeapDescriptor *)desc;
    uint64_t size = d ? d.size : 0; MTLHeapType type = d ? d.type : 0; MTLStorageMode sm = d ? d.storageMode : 0;
    BIG_IN; void *r = o_heap(self, cmd, desc);
    BIG_OUT(size >= big_min, "heap of %.0f MB (%s, %s%s)", size / 1048576.0,
            type == MTLHeapTypePlacement ? "placement" : type == MTLHeapTypeSparse ? "sparse" : "automatic", big_storage(sm), r ? "" : ", not made");
    return r;
}
static void *w_tex(void *self, SEL cmd, void *desc) {
    MTLTextureDescriptor *d = (__bridge MTLTextureDescriptor *)desc;
    uint64_t w = d ? d.width : 0, h = d ? d.height : 0, dp = d ? d.depth : 0, n = d ? d.arrayLength : 0, mips = d ? d.mipmapLevelCount : 0;
    unsigned long fmt = d ? (unsigned long)d.pixelFormat : 0; MTLStorageMode sm = d ? d.storageMode : 0;
    BIG_IN; void *r = o_tex(self, cmd, desc);
    uint64_t size = r ? [(__bridge id<MTLTexture>)r allocatedSize] : 0, least = w * h * MAX(dp, 1) * MAX(n, 1);   // (at least a byte a texel)
    BIG_OUT(size >= big_min || least >= big_min, "texture of %.0f MB (%llu x %llu x %llu, %llu layers, %llu levels, format %lu, %s%s)", size / 1048576.0,
            (unsigned long long)w, (unsigned long long)h, (unsigned long long)dp, (unsigned long long)n, (unsigned long long)mips, fmt, big_storage(sm), r ? "" : ", not made");
    return r;
}
static void *w_asdesc(void *self, SEL cmd, void *desc) {
    BIG_IN; void *r = o_asdesc(self, cmd, desc);
    uint64_t size = r ? [(__bridge id<MTLAccelerationStructure>)r size] : 0;
    BIG_OUT(size >= big_min, "acceleration structure of %.0f MB (made from a description)", size / 1048576.0);
    return r;
}
typedef void *(*SizeFn)(void *, SEL, NSUInteger);
static SizeFn o_assize;
static void *w_assize(void *self, SEL cmd, NSUInteger size) {
    BIG_IN; void *r = o_assize(self, cmd, size);
    BIG_OUT(size >= big_min, "acceleration structure of %.0f MB%s", size / 1048576.0, r ? "" : ", not made");
    return r;
}

static int big_wrap(Class c, const char *name, void *wrapper, void **old) {
    Method m = class_getInstanceMethod(c, sel_registerName(name));
    if (!m) return 0;
    *old = (void *)method_getImplementation(m);   // (known before the wrapper can be called)
    method_setImplementation(m, (IMP)wrapper);
    return 1;
}

// the memory map: mapped graphics regions of big_min or more, each logged when first seen
#define BIG_SEEN 256
static void *big_scan(void *arg) {
    (void)arg;
    pthread_setname_np("kiln large allocations");
    static mach_vm_address_t seen[BIG_SEEN]; static uint32_t nseen; static mach_vm_size_t seen_size[BIG_SEEN];
    for (;;) {
        sleep(5);
        mach_vm_address_t a = 0, fresh[8]; mach_vm_size_t fresh_size[8]; uint32_t nfresh = 0; uint64_t total = 0, count = 0;
        for (;;) {
            mach_vm_size_t size = 0; natural_t depth = 0; vm_region_submap_info_data_64_t info; mach_msg_type_number_t n = VM_REGION_SUBMAP_INFO_COUNT_64;
            if (mach_vm_region_recurse(mach_task_self(), &a, &size, &depth, (vm_region_recurse_info_t)&info, &n) != KERN_SUCCESS) break;
            if (info.user_tag == VM_MEMORY_IOACCELERATOR) {
                total += size; count++;
                if (size >= big_min) {
                    uint32_t i = 0; while (i < nseen && !(seen[i] == a && seen_size[i] == size)) i++;
                    if (i == nseen && nseen < BIG_SEEN) {
                        seen[nseen] = a; seen_size[nseen++] = size;
                        if (nfresh < 8) { fresh[nfresh] = a; fresh_size[nfresh++] = size; }
                    }
                }
            }
            a += size;
        }
        char at[16]; big_clock(at);
        for (uint32_t i = 0; i < nfresh; i++)
            IDM_LOG("large allocation: a mapped graphics region of %.0f MB at 0x%llx, first seen at %s (new in the 5 s before); mapped graphics memory in all %.0f MB in %llu regions\n",
                    fresh_size[i] / 1048576.0, (unsigned long long)fresh[i], at, total / 1048576.0, (unsigned long long)count);
    }
    return NULL;
}

void idm_big_init(void) {
    static _Atomic int done; if (done++) return;
    const char *e = getenv("IDM_BIG_LOG"); if (!e || strcmp(e, "1")) return;
    const char *mb = getenv("IDM_BIG_LOG_MB"); if (mb && atoll(mb) > 0) big_min = (uint64_t)atoll(mb) << 20;
    id<MTLDevice> dev = RN_OBJ(id<MTLDevice>, rn_gpu.mtl);
    if (!dev) return;
    Dl_info di = {0}; if (dladdr((void *)idm_big_init, &di)) big_self_base = di.dli_fbase;
    Class c = object_getClass(dev); int n = 0;
    n += big_wrap(c, "newBufferWithLength:options:", w_buf, (void **)&o_buf);
    n += big_wrap(c, "newBufferWithLength:options:placementSparsePageSize:", w_bufsparse, (void **)&o_bufsparse);
    n += big_wrap(c, "newBufferWithBytes:length:options:", w_bufbytes, (void **)&o_bufbytes);
    n += big_wrap(c, "newBufferWithBytesNoCopy:length:options:deallocator:", w_bufnocopy, (void **)&o_bufnocopy);
    n += big_wrap(c, "newHeapWithDescriptor:", w_heap, (void **)&o_heap);
    n += big_wrap(c, "newTextureWithDescriptor:", w_tex, (void **)&o_tex);
    n += big_wrap(c, "newAccelerationStructureWithDescriptor:", w_asdesc, (void **)&o_asdesc);
    n += big_wrap(c, "newAccelerationStructureWithSize:", w_assize, (void **)&o_assize);
    const char *sc = getenv("IDM_BIG_SCAN"); int scan = !(sc && !strcmp(sc, "0"));
    if (scan) { pthread_t t; pthread_attr_t at; pthread_attr_init(&at); pthread_attr_setdetachstate(&at, PTHREAD_CREATE_DETACHED);
                pthread_attr_set_qos_class_np(&at, QOS_CLASS_UTILITY, 0); if (pthread_create(&t, &at, big_scan, NULL)) scan = 0; pthread_attr_destroy(&at); }
    IDM_LOG("large allocations are logged: %.0f MB and more, %d of 8 calls of the Metal device (%s) wrapped, the memory map %s (IDM_BIG_LOG=1; IDM_BIG_LOG_MB=<n>; IDM_BIG_SCAN=0)\n",
            big_min / 1048576.0, n, class_getName(c), scan ? "read every 5 s" : "not read");
}
