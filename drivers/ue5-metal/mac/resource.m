// Buffers and textures. Every buffer is shared memory (the GPU's address is the D3D12 GPU virtual address); textures
// are private, made viewable in other formats when D3D12 made them typeless.
#include "ue5m_mac.h"
#define FMT_MTL(name) MTLPixelFormat##name
#include "../shared/formats.h"

MTLPixelFormat ue5m_format(uint32_t dxgi) {
    const struct format *f = format_of(dxgi);
    return f ? (MTLPixelFormat)f->mtl : MTLPixelFormatInvalid;
}

// D3D12 heaps are placement heaps: placed resources share their memory (aliasing) as D3D12's do
int ue5m_heap_create(void *p) {
    struct uc_heap *h = p;
    MTLHeapDescriptor *d = [MTLHeapDescriptor new];
    d.type = MTLHeapTypePlacement;
    d.size = h->size;
    d.storageMode = h->cpu ? MTLStorageModeShared : MTLStorageModePrivate;
    d.cpuCacheMode = h->cpu == 1 ? MTLCPUCacheModeWriteCombined : MTLCPUCacheModeDefaultCache;
    d.hazardTrackingMode = MTLHazardTrackingModeTracked;
    id<MTLHeap> heap = [ue5m_device newHeapWithDescriptor:d];
    if (!heap) { ue5m_mlog("heap of %llu bytes not made", (unsigned long long)h->size); return 1; }
    ue5m_track_heap(heap);
    h->handle = HANDLE_OF(heap);
    MTRACE("heap %llu bytes, %s", (unsigned long long)h->size, h->cpu ? "shared" : "private");
    return 0;
}

static void placed_failed(const char *what, uint64_t size, uint64_t offset, id<MTLHeap> heap) {
    static long n;
    if (++n <= 5 || !(n % 500))
        ue5m_mlog("placed %s %ld (%llu bytes at %llu) does not fit its heap of %llu: memory of its own", what, n,
                  (unsigned long long)size, (unsigned long long)offset, (unsigned long long)heap.size);
}

int ue5m_buffer_create(void *p) {
    struct uc_buffer *b = p;
    id<MTLBuffer> buf = nil;
    if (b->heap) {
        id<MTLHeap> heap = OBJ(id<MTLHeap>, b->heap);
        if (b->offset + b->size <= heap.size)
            buf = [heap newBufferWithLength:b->size options:heap.resourceOptions offset:b->offset];
        if (!buf) placed_failed("buffer", b->size, b->offset, heap);
    }
    MTLResourceOptions o = MTLResourceStorageModeShared | MTLResourceHazardTrackingModeTracked;
    if (b->cpu == 1) o |= MTLResourceCPUCacheModeWriteCombined;
    if (!buf) buf = [ue5m_device newBufferWithLength:b->size options:o];
    if (!buf) { ue5m_mlog("buffer of %llu bytes not made", (unsigned long long)b->size); return 1; }
    b->gpu_address = buf.gpuAddress;
    b->cpu_address = buf.contents;
    ue5m_track(buf);
    b->handle = HANDLE_OF(buf);
    MTRACE("buffer %llu bytes at %llx", (unsigned long long)b->size, (unsigned long long)b->gpu_address);
    return 0;
}

int ue5m_texture_create(void *p) {
    struct uc_texture *t = p;
    const struct format *f = format_of(t->format);
    uint32_t fmt = t->format;
    if (t->flags & 0x2 /* ALLOW_DEPTH_STENCIL */) fmt = depth_dxgi(fmt);
    MTLPixelFormat pf = ue5m_format(fmt);
    if (pf == MTLPixelFormatInvalid) { ue5m_mlog("texture format %u has no Metal format", t->format); return 1; }
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.pixelFormat = pf;
    d.width = t->width ? t->width : 1;
    d.height = t->height ? t->height : 1;
    d.mipmapLevelCount = t->mips ? t->mips : 1;
    d.sampleCount = t->samples ? t->samples : 1;
    switch (t->dimension) {
    case 2:   // 1D textures are 2D ones of one row: the converter reads HLSL's 1D textures as 2D
        d.textureType = t->depth_or_array > 1 ? MTLTextureType2DArray : MTLTextureType2D; d.arrayLength = t->depth_or_array; d.height = 1; break;
    case 4: d.textureType = MTLTextureType3D; d.depth = t->depth_or_array; break;
    default:
        if (d.sampleCount > 1) d.textureType = t->depth_or_array > 1 ? MTLTextureType2DMultisampleArray : MTLTextureType2DMultisample;
        else d.textureType = t->depth_or_array > 1 ? MTLTextureType2DArray : MTLTextureType2D;
        d.arrayLength = t->depth_or_array ? t->depth_or_array : 1;
    }
    d.storageMode = t->heap ? OBJ(id<MTLHeap>, t->heap).storageMode : MTLStorageModePrivate;
    MTLTextureUsage u = MTLTextureUsageShaderRead;
    if (t->flags & 0x3 /* RENDER_TARGET, DEPTH_STENCIL */) u |= MTLTextureUsageRenderTarget;
    if (t->flags & 0x4 /* UNORDERED_ACCESS */) {
        u |= MTLTextureUsageShaderWrite;
        // atomics: Metal allows them on 32-bit integer textures only (and 64-bit ones as RG32Uint)
        if (pf == MTLPixelFormatR32Uint || pf == MTLPixelFormatR32Sint || pf == MTLPixelFormatRG32Uint) u |= MTLTextureUsageShaderAtomic;
    }
    if (f && (f->kind & FK_TYPELESS)) u |= MTLTextureUsagePixelFormatView;
    if (f && (f->kind & FK_STENCIL)) u |= MTLTextureUsagePixelFormatView;   /* the stencil plane is read through a view */
    d.usage = u;
    if (t->size_only) {
        MTLSizeAndAlign sa = [ue5m_device heapTextureSizeAndAlignWithDescriptor:d];
        t->size = sa.size; t->align = sa.align;
        return 0;
    }
    id<MTLTexture> tex = nil;
    if (t->heap) {
        id<MTLHeap> heap = OBJ(id<MTLHeap>, t->heap);
        MTLSizeAndAlign sa = [ue5m_device heapTextureSizeAndAlignWithDescriptor:d];
        if (t->offset % sa.align == 0 && t->offset + sa.size <= heap.size) tex = [heap newTextureWithDescriptor:d offset:t->offset];
        if (!tex) { placed_failed("texture", sa.size, t->offset, heap); d.storageMode = MTLStorageModePrivate; }
    }
    if (!tex) tex = [ue5m_device newTextureWithDescriptor:d];
    if (!tex) {
        ue5m_mlog("Metal makes no texture %ux%ux%u, format %u (Metal %lu), type %lu, usage %lx, %u mips, %u samples",
                  t->width, t->height, t->depth_or_array, t->format, (unsigned long)pf, (unsigned long)d.textureType,
                  (unsigned long)u, t->mips, t->samples);
        return 1;
    }
    t->mtl_format = (uint32_t)pf;
    t->resource_id = tex.gpuResourceID._impl;
    ue5m_track(tex);
    t->handle = HANDLE_OF(tex);
    MTRACE("texture %ux%ux%u format %u (Metal %lu) mips %u", t->width, t->height, t->depth_or_array, t->format,
           (unsigned long)pf, t->mips);
    return 0;
}
