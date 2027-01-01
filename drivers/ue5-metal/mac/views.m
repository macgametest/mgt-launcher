// What every buffer and texture is known by, and the views shaders read.
// - Residency: shaders reach resources through descriptor heaps (argument buffers), which Metal does not see; one
//   residency set holds every buffer and texture, and every queue uses it.
// - GPU addresses: D3D12 names vertex and index buffers by address; a sorted map finds the buffer holding one.
// - Views: a texture viewed in another format, type, mip or slice range gets a Metal texture view, and a typed buffer
//   view a texture over the buffer; both are kept with their resource (asked again, the same one is given), and the
//   descriptor gets the converter's IRDescriptorTableEntry (metal_irconverter_runtime.h's encoding).
// - Samplers: made once for each description, kept for the process, usable from argument buffers.
#include "ue5m_mac.h"
#include <objc/runtime.h>
#include <pthread.h>
#define FMT_MTL(name) MTLPixelFormat##name
#include "../shared/formats.h"

static char views_key;      // a resource's views, kept with it (views.m, below)
_Atomic int64_t ue5m_live_bytes;

// ---- residency ----
static id<MTLResidencySet> residency;
static int residency_dirty;
static pthread_mutex_t residency_lock = PTHREAD_MUTEX_INITIALIZER;
static id<MTLResidencySet> residency_set(void) {
    if (!residency) {
        MTLResidencySetDescriptor *d = [MTLResidencySetDescriptor new];
        d.label = @"ue5-metal";
        d.initialCapacity = 4096;
        NSError *e = nil;
        residency = [ue5m_device newResidencySetWithDescriptor:d error:&e];
        if (!residency) ue5m_mlog("no residency set: %s", e.localizedDescription.UTF8String);
    }
    return residency;
}
void ue5m_residency_for(id<MTLCommandQueue> q) {
    pthread_mutex_lock(&residency_lock);
    id<MTLResidencySet> s = residency_set();
    pthread_mutex_unlock(&residency_lock);
    if (s) [q addResidencySet:s];
}
void ue5m_residency_commit(void) {
    pthread_mutex_lock(&residency_lock);
    if (residency_dirty && residency) { [residency commit]; residency_dirty = 0; }
    pthread_mutex_unlock(&residency_lock);
}

// ---- GPU address -> buffer ----
struct range { uint64_t start, end; void *buffer; };
static struct range *ranges;
static size_t nranges, cap_ranges;
static pthread_rwlock_t ranges_lock = PTHREAD_RWLOCK_INITIALIZER;
static size_t range_find(uint64_t va) {     // the first range whose end is past va
    size_t lo = 0, hi = nranges;
    while (lo < hi) { size_t m = (lo + hi) / 2; if (ranges[m].end <= va) lo = m + 1; else hi = m; }
    return lo;
}
id<MTLBuffer> ue5m_buffer_at(uint64_t va, uint64_t *offset) {
    id<MTLBuffer> b = nil;
    pthread_rwlock_rdlock(&ranges_lock);
    size_t i = range_find(va);
    if (i < nranges && ranges[i].start <= va) { b = (__bridge id<MTLBuffer>)ranges[i].buffer; if (offset) *offset = va - ranges[i].start; }
    pthread_rwlock_unlock(&ranges_lock);
    return b;
}

static void resident(id<MTLAllocation> a, int add) {
    ue5m_live_bytes += (add ? 1 : -1) * (int64_t)a.allocatedSize;
    pthread_mutex_lock(&residency_lock);
    id<MTLResidencySet> s = residency_set();
    if (s) { if (add) [s addAllocation:a]; else [s removeAllocation:a]; residency_dirty = 1; }
    pthread_mutex_unlock(&residency_lock);
}
void ue5m_track_heap(id<MTLHeap> h) { resident(h, 1); }

// the handles of buffers and textures alive, to refuse one the program released (UE5M_LOG: and say which)
static CFMutableSetRef live;
static pthread_mutex_t live_lock = PTHREAD_MUTEX_INITIALIZER;
int ue5m_live(uint64_t handle) {
    pthread_mutex_lock(&live_lock);
    int yes = live && CFSetContainsValue(live, (const void *)(uintptr_t)handle);
    pthread_mutex_unlock(&live_lock);
    return yes;
}
static void live_set(const void *h, int add) {
    pthread_mutex_lock(&live_lock);
    if (!live) live = CFSetCreateMutable(NULL, 0, NULL);
    if (add) CFSetAddValue(live, h); else CFSetRemoveValue(live, h);
    pthread_mutex_unlock(&live_lock);
}

void ue5m_track(id<MTLResource> r) {
    live_set((__bridge const void *)r, 1);
    if (!r.heap) resident((id<MTLAllocation>)r, 1);     // placed ones are resident with their heap
    if ([r conformsToProtocol:@protocol(MTLBuffer)]) {
        id<MTLBuffer> b = (id<MTLBuffer>)r;
        pthread_rwlock_wrlock(&ranges_lock);
        if (nranges == cap_ranges) { cap_ranges = cap_ranges ? cap_ranges * 2 : 1024; ranges = realloc(ranges, cap_ranges * sizeof *ranges); }
        size_t i = range_find(b.gpuAddress);
        memmove(&ranges[i + 1], &ranges[i], (nranges - i) * sizeof *ranges);
        ranges[i] = (struct range){b.gpuAddress, b.gpuAddress + b.length, (__bridge void *)b};
        nranges++;
        pthread_rwlock_unlock(&ranges_lock);
    }
}
void ue5m_untrack(id obj) {
    if ([obj conformsToProtocol:@protocol(MTLHeap)]) { resident(obj, 0); return; }
    if (![obj conformsToProtocol:@protocol(MTLBuffer)] && ![obj conformsToProtocol:@protocol(MTLTexture)]) return;
    live_set((__bridge const void *)obj, 0);
    // its views hold it (a view keeps its parent): let them go, or neither is ever freed
    objc_setAssociatedObject(obj, &views_key, nil, OBJC_ASSOCIATION_RETAIN);
    if (!((id<MTLResource>)obj).heap) resident((id<MTLAllocation>)obj, 0);
    if ([obj conformsToProtocol:@protocol(MTLBuffer)]) {
        id<MTLBuffer> b = obj;
        pthread_rwlock_wrlock(&ranges_lock);
        size_t i = range_find(b.gpuAddress);
        if (i < nranges && ranges[i].buffer == (__bridge void *)b) {
            memmove(&ranges[i], &ranges[i + 1], (nranges - i - 1) * sizeof *ranges);
            nranges--;
        }
        pthread_rwlock_unlock(&ranges_lock);
    }
}

// ---- views ----
static NSMutableDictionary *views_of(id obj) {
    NSMutableDictionary *d = objc_getAssociatedObject(obj, &views_key);
    if (!d) { d = [NSMutableDictionary new]; objc_setAssociatedObject(obj, &views_key, d, OBJC_ASSOCIATION_RETAIN); }
    return d;
}

static MTLTextureType view_type(uint32_t dim) {
    switch (dim) {
    case 2: case 4: return MTLTextureType2D;            // the converter reads HLSL 1D textures as 2D ones
    case 3: case 5: return MTLTextureType2DArray;
    case 6: return MTLTextureType2DMultisample;
    case 7: return MTLTextureType2DMultisampleArray;
    case 8: return MTLTextureType3D;
    case 9: return MTLTextureTypeCube;
    case 10: return MTLTextureTypeCubeArray;
    default: return MTLTextureType2D;
    }
}

static int is_depth(MTLPixelFormat f) {
    return f == MTLPixelFormatDepth32Float || f == MTLPixelFormatDepth16Unorm || f == MTLPixelFormatDepth32Float_Stencil8;
}

// the texture a view entry names (its gpuResourceID): the resource itself or one of its views
id<MTLTexture> ue5m_view_with_id(id resource, uint64_t rid) {
    if ([resource conformsToProtocol:@protocol(MTLTexture)] && ((id<MTLTexture>)resource).gpuResourceID._impl == rid) return resource;
    @synchronized (resource) {
        for (id<MTLTexture> t in views_of(resource).allValues)
            if (t.gpuResourceID._impl == rid) return t;
    }
    return nil;
}

int ue5m_view_create(void *p) {
    struct uc_view *v = p;
    @autoreleasepool {
        if (v->dimension == 1) {   // a typed buffer view
            id<MTLBuffer> b = OBJ(id<MTLBuffer>, v->resource);
            MTLPixelFormat pf = ue5m_format(v->format);
            uint64_t es = v->stride ? v->stride : 4, offset = v->first_element * es, size = v->elements * es;
            if (pf == MTLPixelFormatInvalid || offset >= b.length) { memset(v->entry, 0, sizeof v->entry); return 0; }
            if (offset + size > b.length) size = b.length - offset;
            // The texture starts at the 16-byte boundary at or before the view (Metal's alignment; its GPUs read from
            // there even when made at a finer offset). The converter (4.0b3) does not add the metadata's texel offset
            // to typed accesses, so a view starting off a boundary reads and writes from the boundary: said, counted.
            uint64_t align = [ue5m_device minimumTextureBufferAlignmentForPixelFormat:pf];
            if (!align) align = 16;
            uint64_t base = offset / align * align, pad = (offset - base) / es;
            if (pad) {
                static long n;
                if (++n <= 5 || !(n % 1000))
                    ue5m_mlog("typed buffer view %ld starts off a %llu-byte boundary (by %llu elements): not exact", n, align, pad);
            }
            id<MTLTexture> t;
            NSString *key = [NSString stringWithFormat:@"b%u:%llu:%llu:%u", v->format, base, size + (offset - base), v->kind];
            @synchronized (b) {
                NSMutableDictionary *views = views_of(b);
                t = views[key];
                if (!t) {
                    MTLTextureDescriptor *d = [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:pf
                        width:(size + (offset - base)) / es resourceOptions:b.resourceOptions
                        usage:MTLTextureUsageShaderRead | (v->kind == 1 ? MTLTextureUsageShaderWrite | (pf == MTLPixelFormatR32Uint || pf == MTLPixelFormatR32Sint ? MTLTextureUsageShaderAtomic : 0) : 0)];
                    uint64_t row = ((size + (offset - base)) + align - 1) / align * align;
                    if (base + row > b.length) row = b.length - base;
                    t = [b newTextureWithDescriptor:d offset:base bytesPerRow:row];
                    if (t) views[key] = t;
                }
            }
            if (!t) { ue5m_mlog("typed buffer view (format %u) not made", v->format); memset(v->entry, 0, sizeof v->entry); return 0; }
            v->entry[0] = b.gpuAddress + offset;
            v->entry[1] = t.gpuResourceID._impl;
            v->entry[2] = (size & 0xffffffffull) | ((pad & 0xff) << 32) | (1ull << 63);
            MTRACE("typed buffer view: format %u (alignment %llu), offset %llu (base %llu, pad %llu), %llu bytes; texture %lu wide at %lu, id %llx",
                   v->format, align, offset, base, pad, size, (unsigned long)t.width, (unsigned long)t.bufferOffset, v->entry[1]);
            return 0;
        }
        id<MTLTexture> tex = OBJ(id<MTLTexture>, v->resource);
        MTLPixelFormat pf = ue5m_format(v->format);
        if (is_depth(tex.pixelFormat)) {
            // a depth texture is read as itself; its stencil plane through a stencil view
            int stencil = v->plane == 1 || v->format == 47 || v->format == 22;   // X24_TYPELESS_G8_UINT, X32_TYPELESS_G8X24_UINT
            pf = stencil && tex.pixelFormat == MTLPixelFormatDepth32Float_Stencil8 ? MTLPixelFormatX32_Stencil8 : tex.pixelFormat;
        }
        if (pf == MTLPixelFormatInvalid) pf = tex.pixelFormat;
        MTLTextureType type = view_type(v->dimension);
        if (tex.textureType == MTLTextureType3D) type = MTLTextureType3D;
        uint32_t levels = (uint32_t)tex.mipmapLevelCount, mip = v->first_mip < levels ? v->first_mip : levels - 1;
        uint32_t nmips = v->mips == ~0u || mip + v->mips > levels ? levels - mip : v->mips ? v->mips : 1;
        uint32_t layers = tex.textureType == MTLTextureTypeCube ? 6 : tex.textureType == MTLTextureTypeCubeArray ? (uint32_t)tex.arrayLength * 6 :
                          tex.textureType == MTLTextureType3D ? 1 : (uint32_t)tex.arrayLength;
        uint32_t first = type == MTLTextureType3D ? 0 : v->first_slice < layers ? v->first_slice : 0;
        uint32_t nslices = type == MTLTextureType3D ? 1 : v->slices == ~0u || first + v->slices > layers ? layers - first : v->slices ? v->slices : 1;
        if (type == MTLTextureType2D && nslices > 1) nslices = 1;
        if (type == MTLTextureTypeCube) nslices = 6;
        id<MTLTexture> t = tex;
        MTLTextureType base_type = tex.textureType;
        int same = pf == tex.pixelFormat && type == base_type && mip == 0 && nmips == levels && first == 0 && nslices == layers;
        if (!same) {
            NSString *key = [NSString stringWithFormat:@"t%lu:%lu:%u:%u:%u:%u", (unsigned long)pf, (unsigned long)type, mip, nmips, first, nslices];
            @synchronized (tex) {
                NSMutableDictionary *views = views_of(tex);
                t = views[key];
                if (!t) {
                    t = [tex newTextureViewWithPixelFormat:pf textureType:type levels:NSMakeRange(mip, nmips) slices:NSMakeRange(first, nslices)];
                    if (t) views[key] = t;
                }
            }
            if (!t) {
                ue5m_mlog("texture view not made: format %lu -> %lu, type %lu -> %lu, mips %u+%u, slices %u+%u",
                          (unsigned long)tex.pixelFormat, (unsigned long)pf, (unsigned long)base_type, (unsigned long)type, mip, nmips, first, nslices);
                t = tex;
            }
        }
        uint32_t lod; memcpy(&lod, &v->min_lod, 4);
        v->entry[0] = 0;
        v->entry[1] = t.gpuResourceID._impl;
        v->entry[2] = lod;
    }
    return 0;
}

// ---- samplers ----
static MTLSamplerAddressMode address_mode(uint32_t m) {
    switch (m) {
    case 2: return MTLSamplerAddressModeMirrorRepeat;
    case 3: return MTLSamplerAddressModeClampToEdge;
    case 4: return MTLSamplerAddressModeClampToBorderColor;
    case 5: return MTLSamplerAddressModeMirrorClampToEdge;
    default: return MTLSamplerAddressModeRepeat;
    }
}
int ue5m_sampler_create(void *p) {
    struct uc_sampler *s = p;
    static NSMutableDictionary *made;
    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    @autoreleasepool {
        NSData *key = [NSData dataWithBytes:s length:offsetof(struct uc_sampler, id)];
        pthread_mutex_lock(&lock);
        if (!made) made = [NSMutableDictionary new];
        id<MTLSamplerState> st = made[key];
        if (!st) {
            MTLSamplerDescriptor *d = [MTLSamplerDescriptor new];
            uint32_t f = s->filter;
            int aniso = (f & 0x40) != 0;
            d.minFilter = (f & 0x10) || aniso ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
            d.magFilter = (f & 0x04) || aniso ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
            d.mipFilter = (f & 0x01) || aniso ? MTLSamplerMipFilterLinear : MTLSamplerMipFilterNearest;
            d.maxAnisotropy = aniso ? (s->max_anisotropy ? (s->max_anisotropy > 16 ? 16 : s->max_anisotropy) : 1) : 1;
            if (((f >> 7) & 3) == 1) d.compareFunction = ue5m_compare(s->compare);
            d.sAddressMode = address_mode(s->address[0]);
            d.tAddressMode = address_mode(s->address[1]);
            d.rAddressMode = address_mode(s->address[2]);
            d.borderColor = s->border[3] == 0 ? MTLSamplerBorderColorTransparentBlack :
                            s->border[0] >= 0.5f ? MTLSamplerBorderColorOpaqueWhite : MTLSamplerBorderColorOpaqueBlack;
            d.lodMinClamp = s->min_lod < 0 ? 0 : s->min_lod;
            d.lodMaxClamp = s->max_lod;
            d.supportArgumentBuffers = YES;
            st = [ue5m_device newSamplerStateWithDescriptor:d];
            if (st) made[key] = st;
        }
        pthread_mutex_unlock(&lock);
        if (!st) return 1;
        s->id = st.gpuResourceID._impl;
    }
    return 0;
}
