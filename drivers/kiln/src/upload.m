// Pieces of the renderer's files that are not compiled (rn_upload.m, rn_frame.m), as they are: texel blocks of a
// pixel format, the zeroing of a new texture, the hitch log's counters.
#import <Metal/Metal.h>
#include <pthread.h>
#include "idm.h"

_Atomic uint64_t rn_cost_ns[RN_COST_N], rn_cost_cnt[RN_COST_N];   // (rn_frame.m: read by its hitch log, not here)

// texel block of an MTLPixelFormat: width, height, bytes (rn_upload.m)
void rn_block_of(unsigned long f, uint32_t *bw, uint32_t *bh, uint32_t *bytes) {
    *bw = *bh = 1;
    switch (f) {
    case MTLPixelFormatBC1_RGBA: case MTLPixelFormatBC1_RGBA_sRGB: case MTLPixelFormatBC4_RUnorm: case MTLPixelFormatBC4_RSnorm:
        *bw = *bh = 4; *bytes = 8; return;
    case MTLPixelFormatBC2_RGBA: case MTLPixelFormatBC2_RGBA_sRGB: case MTLPixelFormatBC3_RGBA: case MTLPixelFormatBC3_RGBA_sRGB:
    case MTLPixelFormatBC5_RGUnorm: case MTLPixelFormatBC5_RGSnorm: case MTLPixelFormatBC6H_RGBFloat:
    case MTLPixelFormatBC6H_RGBUfloat: case MTLPixelFormatBC7_RGBAUnorm: case MTLPixelFormatBC7_RGBAUnorm_sRGB:
        *bw = *bh = 4; *bytes = 16; return;
    case MTLPixelFormatR8Unorm: case MTLPixelFormatR8Uint: case MTLPixelFormatA8Unorm: case MTLPixelFormatR8Snorm: *bytes = 1; return;
    case MTLPixelFormatRG8Unorm: case MTLPixelFormatR16Float: case MTLPixelFormatR16Unorm: case MTLPixelFormatR16Uint:
    case MTLPixelFormatB5G6R5Unorm: case MTLPixelFormatDepth16Unorm: *bytes = 2; return;
    case MTLPixelFormatRG8Uint: case MTLPixelFormatRG8Sint: case MTLPixelFormatRG8Snorm: case MTLPixelFormatR16Sint:
    case MTLPixelFormatR16Snorm: case MTLPixelFormatA1BGR5Unorm: case MTLPixelFormatABGR4Unorm: case MTLPixelFormatBGR5A1Unorm:
    case MTLPixelFormatR8Sint: *bytes = (f == MTLPixelFormatR8Sint) ? 1 : 2; return;
    // the 64- and 128-bit formats (the integer ones were missing: RGBA32Uint read as 4 bytes, so uploads into it and
    // copies between it and a compressed image went wrong; Indiana Jones and the Great Circle's terrain caches)
    case MTLPixelFormatRGBA16Float: case MTLPixelFormatRG32Float: case MTLPixelFormatRGBA16Unorm: case MTLPixelFormatRGBA16Snorm:
    case MTLPixelFormatRGBA16Uint: case MTLPixelFormatRGBA16Sint: case MTLPixelFormatRG32Uint: case MTLPixelFormatRG32Sint: *bytes = 8; return;
    case MTLPixelFormatRGBA32Float: case MTLPixelFormatRGBA32Uint: case MTLPixelFormatRGBA32Sint: *bytes = 16; return;
    case MTLPixelFormatDepth32Float_Stencil8: *bytes = 4; return;   // depth plane
    default: *bytes = 4; return;   // RGBA8 family, RG16, R32, RG11B10, Depth32Float
    }
}

// a new texture starts zeroed, as the engine expects of fresh memory (rn_upload.m)
void rn_zero_texture(void *tex) {
    static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
    static id<MTLBuffer> zero; static NSUInteger zero_len;
    id<MTLTexture> t = RN_OBJ(id<MTLTexture>, tex);
    if (!t || t.sampleCount > 1 || !(t.usage & (MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget))) return;
    MTLPixelFormat f = t.pixelFormat;
    if (f == MTLPixelFormatDepth32Float_Stencil8 || f == MTLPixelFormatStencil8 || f == MTLPixelFormatX32_Stencil8 ||
        f == MTLPixelFormatDepth32Float || f == MTLPixelFormatDepth16Unorm) return;
    uint32_t bw, bh, bytes; rn_block_of(f, &bw, &bh, &bytes);
    if (!bytes) return;
    bool is3d = t.textureType == MTLTextureType3D;
    NSUInteger slices = is3d ? 1 : t.textureType == MTLTextureTypeCube || t.textureType == MTLTextureTypeCubeArray ? t.arrayLength * 6 : t.arrayLength;
    @autoreleasepool {
        pthread_mutex_lock(&mu);
        uint32_t w = (uint32_t)t.width, h = (uint32_t)t.height, d = is3d ? (uint32_t)t.depth : 1;
        NSUInteger bpr = (NSUInteger)((w + bw - 1) / bw) * bytes, bpi = (NSUInteger)((h + bh - 1) / bh) * bpr, need = bpi * d;
        if (need > zero_len) {
            zero_len = MAX(need, (NSUInteger)(4u << 20));
            if (zero) rn_defer_retire((void *)CFBridgingRetain(zero));
            zero = [RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newBufferWithLength:zero_len options:MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeUntracked];
            rn_resident((__bridge void *)zero, true); rn_resident_commit();
        }
        void *cb = rn_cb_new();
        id<MTL4ComputeCommandEncoder> b = (__bridge_transfer id<MTL4ComputeCommandEncoder>)rn_cb_encoder(cb, RN_ENC_BLIT, nil, NULL);
        rn_order_begin((__bridge void *)b, RN_ENC_BLIT);
        static __unsafe_unretained id<MTLBuffer> filled;   // a new zero buffer is filled first (a barrier before the copies)
        if (filled != zero) {
            [b fillBuffer:zero range:NSMakeRange(0, zero_len) value:0];
            if (rn_m4) rn_enc_barrier((__bridge void *)b, RN_ENC_BLIT);
            else { rn_order_end((__bridge void *)b, RN_ENC_BLIT); [b endEncoding];
                   b = (__bridge_transfer id<MTL4ComputeCommandEncoder>)rn_cb_encoder(cb, RN_ENC_BLIT, nil, NULL); rn_order_begin((__bridge void *)b, RN_ENC_BLIT); }
            filled = zero;
        }
        for (NSUInteger mip = 0; mip < t.mipmapLevelCount; mip++) {
            uint32_t mw = MAX(w >> mip, 1u), mh = MAX(h >> mip, 1u), md = is3d ? MAX(d >> mip, 1u) : 1;
            NSUInteger mbpr = (NSUInteger)((mw + bw - 1) / bw) * bytes, mbpi = (NSUInteger)((mh + bh - 1) / bh) * mbpr;
            for (NSUInteger s = 0; s < slices; s++)
                [b copyFromBuffer:zero sourceOffset:0 sourceBytesPerRow:mbpr sourceBytesPerImage:is3d ? mbpi : 0
                       sourceSize:MTLSizeMake(mw, mh, md) toTexture:t destinationSlice:s destinationLevel:mip destinationOrigin:MTLOriginMake(0, 0, 0)];
        }
        rn_order_end((__bridge void *)b, RN_ENC_BLIT);
        [b endEncoding]; rn_cb_commit(cb);
        pthread_mutex_unlock(&mu);
    }
}

// ---------------- block views ----------------
// Vulkan lets a block-compressed image be viewed as an uncompressed format of the block's size (one texel per 4x4
// block: VK_IMAGE_CREATE_BLOCK_TEXEL_VIEW_COMPATIBLE_BIT), so a compute shader can write compressed blocks; id Tech
// compresses streamed textures that way. Metal makes no such view, and aborts the process when asked (Indiana Jones
// and the Great Circle, 2026-12-10). The view gets a texture of its own, one texel per block; when the view is
// destroyed (Vulkan: no work in flight uses it then) its blocks are copied into the image through a buffer, in queue
// order. The other way (an uncompressed image viewed compressed) gets a texture of its own too, zeroed, not copied.
typedef struct { void *view, *standin; uint32_t level, nlev, slice, nslice; } BlockView;
static BlockView *bviews; static uint32_t n_bviews, cap_bviews;
static pthread_mutex_t bv_mu = PTHREAD_MUTEX_INITIALIZER;
static _Atomic uint64_t n_bv_made, n_bv_copied, n_bv_other, n_bv_alias;
// First choice: the view is an alias in the image's own heap memory (one texel per block, the image's levels and
// layers), made without GPU-optimized contents: Metal then lays it out as the BC texture's blocks, so what the game
// writes is in the image at once (tested without a game: BC1/3/4/5/7, every level of full
// mip chains). Games keep such a view for the whole session (Great Circle: its 7168x7168 BC5 texture cache), where
// a copy when the view is destroyed never came.
static id<MTLTexture> block_alias(RnImage *im, MTLPixelFormat pf, bool array, uint32_t level, uint32_t nlev, uint32_t slice, uint32_t nslice) {
    RnMemory *m = im->mem;
    if (!m || !m->heap || im->ci.imageType != VK_IMAGE_TYPE_2D || (im->ci.flags & VK_IMAGE_CREATE_CUBE_COMPATIBLE_BIT)) return nil;
    id<MTLHeap> heap = RN_OBJ(id<MTLHeap>, m->heap);
    if (heap.type != MTLHeapTypePlacement) return nil;
    uint32_t bw = (im->ci.extent.width + 3) / 4, bh = (im->ci.extent.height + 3) / 4;
    uint32_t most = (uint32_t)floor(log2(MAX(MAX(bw, bh), 1u))) + 1;
    MTLTextureDescriptor *ud = [MTLTextureDescriptor new];
    ud.pixelFormat = pf;
    ud.textureType = im->ci.arrayLayers > 1 ? MTLTextureType2DArray : MTLTextureType2D;
    ud.width = bw; ud.height = bh; ud.arrayLength = im->ci.arrayLayers > 1 ? im->ci.arrayLayers : 1;
    ud.mipmapLevelCount = MIN(im->ci.mipLevels, most);
    if (level + nlev > ud.mipmapLevelCount) return nil;   // a level the block grid has no texel for
    ud.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;
    ud.storageMode = MTLStorageModePrivate;
    ud.allowGPUOptimizedContents = NO;
    MTLSizeAndAlign sa = [RN_OBJ(id<MTLDevice>, rn_gpu.mtl) heapTextureSizeAndAlignWithDescriptor:ud];
    if (im->offset % sa.align || im->offset + sa.size > heap.size) return nil;
    id<MTLTexture> a = [heap newTextureWithDescriptor:ud offset:im->offset];
    if (!a) return nil;
    MTLTextureType vt = array || nslice > 1 ? MTLTextureType2DArray : MTLTextureType2D;   // the game's view type
    return [a newTextureViewWithPixelFormat:pf textureType:vt levels:NSMakeRange(level, nlev) slices:NSMakeRange(slice, nslice)];
}
static bool bc_format(uint32_t vk) { return vk >= 131 && vk <= 146; }   // VK_FORMAT_BC1_RGB_UNORM_BLOCK .. BC7_SRGB
int idm_block_kind(uint32_t image_format, uint32_t view_format) {
    if (bc_format(image_format) == bc_format(view_format)) return 0;
    return bc_format(image_format) ? 1 : 2;
}
void idm_block_view_make(void *view_, uint32_t view_format, int kind) {
    RnImageView *v = view_;
    RnImage *im = v->image;
    id<MTLTexture> img = im ? RN_OBJ(id<MTLTexture>, im->tex) : nil;
    if (!img) return;
    const VkImageSubresourceRange *r = &v->ci.subresourceRange;
    uint32_t level = r->baseMipLevel, slice = r->baseArrayLayer;
    uint32_t nlev = r->levelCount == VK_REMAINING_MIP_LEVELS ? im->ci.mipLevels - level : r->levelCount;
    uint32_t nslice = r->layerCount == VK_REMAINING_ARRAY_LAYERS ? im->ci.arrayLayers - slice : r->layerCount;
    if (im->ci.imageType == VK_IMAGE_TYPE_3D) { slice = 0; nslice = 1; }
    uint32_t w = MAX(im->ci.extent.width >> level, 1u), h = MAX(im->ci.extent.height >> level, 1u), d = MAX(im->ci.extent.depth >> level, 1u);
    if (kind == 1) {
        id<MTLTexture> al = block_alias(im, (MTLPixelFormat)rn_mtl_format(view_format), v->ci.viewType == VK_IMAGE_VIEW_TYPE_2D_ARRAY, level, nlev, slice, nslice);
        if (al) {
            void *old = __atomic_exchange_n(&v->tex, RN_RETAIN(al), __ATOMIC_ACQ_REL);
            v->rid = 0; v->rid_of = NULL;
            rn_defer_release(old);
            if (n_bv_alias++ == 0) IDM_LOG("block view: image format %u viewed as format %u (%ux%u, mip %u, %u layer(s)): an alias in the image's memory\n",
                                           im->ci.format, view_format, w, h, level, nslice);
            return;
        }
    }
    MTLTextureDescriptor *td = [MTLTextureDescriptor new];
    td.pixelFormat = (MTLPixelFormat)rn_mtl_format(view_format);
    td.textureType = im->ci.imageType == VK_IMAGE_TYPE_3D ? MTLTextureType3D : nslice > 1 ? MTLTextureType2DArray : MTLTextureType2D;
    td.width = kind == 1 ? (w + 3) / 4 : w * 4; td.height = kind == 1 ? (h + 3) / 4 : h * 4; td.depth = td.textureType == MTLTextureType3D ? d : 1;
    td.arrayLength = td.textureType == MTLTextureType2DArray ? nslice : 1;
    td.mipmapLevelCount = MIN(nlev, (uint32_t)floor(log2(MAX(MAX(td.width, td.height), 1))) + 1);
    td.usage = MTLTextureUsageShaderRead | (kind == 1 ? MTLTextureUsageShaderWrite : 0);
    td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> s = [RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newTextureWithDescriptor:td];
    if (!s) { IDM_ONCE(4, "block view: no texture of its own (format %u, %lux%lu): left as made\n", view_format, (unsigned long)td.width, (unsigned long)td.height); return; }
    void *sp = RN_RETAIN(s);
    rn_resident(sp, true); rn_resident_commit();
    rn_zero_texture(sp);
    void *old = __atomic_exchange_n(&v->tex, sp, __ATOMIC_ACQ_REL);
    v->rid = 0; v->rid_of = NULL;
    rn_defer_release(old);
    if (kind != 1) { n_bv_other++; IDM_ONCE(4, "block view: an uncompressed image (format %u) viewed as compressed format %u: a zeroed texture of its own\n", im->ci.format, view_format); }
    pthread_mutex_lock(&bv_mu);
    if (n_bviews == cap_bviews) { uint32_t c = cap_bviews ? cap_bviews * 2 : 64; BlockView *n = realloc(bviews, c * sizeof *n); if (n) { bviews = n; cap_bviews = c; } }
    if (n_bviews < cap_bviews) bviews[n_bviews++] = (BlockView){ v, kind == 1 ? sp : NULL, level, (uint32_t)td.mipmapLevelCount, slice, nslice };
    pthread_mutex_unlock(&bv_mu);
    if (n_bv_made++ == 0) IDM_LOG("block view: image format %u viewed as format %u (%ux%u, mip %u, %u layer(s)): a texture of its own, its blocks copied into the image when the view is destroyed\n",
                                  im->ci.format, view_format, w, h, level, nslice);
}
// before the view is retired: its blocks into the image (kind 1); the texture of its own leaves the residency set later
void idm_block_view_gone(void *view_) {
    RnImageView *v = view_;
    BlockView bv = {0}; bool found = false;
    pthread_mutex_lock(&bv_mu);
    for (uint32_t i = 0; i < n_bviews; i++) if (bviews[i].view == v) { bv = bviews[i]; bviews[i] = bviews[--n_bviews]; found = true; break; }
    pthread_mutex_unlock(&bv_mu);
    if (!found) return;
    void *sp = __atomic_exchange_n(&v->tex, NULL, __ATOMIC_ACQ_REL);   // (view_retire: nothing left to release)
    v->rid = 0; v->rid_of = NULL;
    RnImage *im = v->image;
    id<MTLTexture> img = im ? RN_OBJ(id<MTLTexture>, im->tex) : nil;
    if (bv.standin && img && sp) @autoreleasepool {
        id<MTLTexture> s = RN_OBJ(id<MTLTexture>, sp);
        uint32_t bw, bh, bytes; rn_block_of(img.pixelFormat, &bw, &bh, &bytes);
        bool is3d = img.textureType == MTLTextureType3D;
        NSUInteger total = 0;
        for (uint32_t l = 0; l < bv.nlev; l++)
            total += (NSUInteger)MAX(s.width >> l, 1u) * MAX(s.height >> l, 1u) * (is3d ? MAX(s.depth >> l, 1u) : 1) * bytes * (is3d ? 1 : bv.nslice);
        id<MTLBuffer> buf = [RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newBufferWithLength:MAX(total, (NSUInteger)256) options:MTLResourceStorageModePrivate];
        void *bp = RN_RETAIN(buf);
        rn_resident(bp, true); rn_resident_commit();
        void *cb = rn_cb_new();
        id<MTL4ComputeCommandEncoder> b = (__bridge_transfer id<MTL4ComputeCommandEncoder>)rn_cb_encoder(cb, RN_ENC_BLIT, nil, NULL);
        rn_order_begin((__bridge void *)b, RN_ENC_BLIT);
        NSUInteger off = 0;
        for (uint32_t l = 0; l < bv.nlev; l++) {
            NSUInteger sw = MAX(s.width >> l, 1u), sh = MAX(s.height >> l, 1u), sd = is3d ? MAX(s.depth >> l, 1u) : 1;
            for (uint32_t k = 0; k < (is3d ? 1 : bv.nslice); k++) {
                [b copyFromTexture:s sourceSlice:k sourceLevel:l sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(sw, sh, sd)
                          toBuffer:buf destinationOffset:off destinationBytesPerRow:sw * bytes destinationBytesPerImage:is3d ? sw * sh * bytes : 0];
                off += sw * sh * sd * bytes;
            }
        }
        if (rn_m4) rn_enc_barrier((__bridge void *)b, RN_ENC_BLIT);
        else { rn_order_end((__bridge void *)b, RN_ENC_BLIT); [b endEncoding];
               b = (__bridge_transfer id<MTL4ComputeCommandEncoder>)rn_cb_encoder(cb, RN_ENC_BLIT, nil, NULL); rn_order_begin((__bridge void *)b, RN_ENC_BLIT); }
        off = 0;
        for (uint32_t l = 0; l < bv.nlev; l++) {
            NSUInteger sw = MAX(s.width >> l, 1u), sh = MAX(s.height >> l, 1u), sd = is3d ? MAX(s.depth >> l, 1u) : 1;
            uint32_t L = bv.level + l;
            NSUInteger iw = MAX(img.width >> L, 1u), ih = MAX(img.height >> L, 1u), id_ = is3d ? MAX(img.depth >> L, 1u) : 1;
            NSUInteger cw = MIN(iw, sw * bw), ch = MIN(ih, sh * bh), cd = MIN(id_, sd);
            for (uint32_t k = 0; k < (is3d ? 1 : bv.nslice); k++) {
                [b copyFromBuffer:buf sourceOffset:off sourceBytesPerRow:sw * bytes sourceBytesPerImage:is3d ? sw * sh * bytes : 0
                       sourceSize:MTLSizeMake(cw, ch, cd) toTexture:img destinationSlice:bv.slice + k destinationLevel:L destinationOrigin:MTLOriginMake(0, 0, 0)];
                off += sw * sh * sd * bytes;
            }
        }
        rn_order_end((__bridge void *)b, RN_ENC_BLIT);
        [b endEncoding]; rn_cb_commit(cb);
        rn_defer_retire(bp);
        uint64_t n = ++n_bv_copied;
        if (n == 1 || n % 500 == 0) IDM_LOG("block view: %llu copied into their images (%llu made)\n", (unsigned long long)n, (unsigned long long)n_bv_made);
    }
    if (sp) rn_defer_retire(sp);
}
void idm_block_view_stats(uint64_t out[3]) { out[0] = n_bv_made; out[1] = n_bv_copied; out[2] = n_bv_other; }
