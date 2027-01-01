// Kiln: the frame dump, for finding which render pass first draws something wrong (debugging only; nothing
// happens unless one of the variables below is set). From DOOM Eternal Recomp's rn_debug.m (MIT): the PNG writer, the
// formats it can save and the depth picture are theirs; the triggers, the folder, the pipeline list and the limits ours.
//
//   IDM_DUMP_FRAME=<n>   the frame recorded after the n-th present is dumped
//   IDM_DUMP=1           the frame after a file named "dump-now" appears in the dump's base folder is dumped (checked
//                        every 30 frames; the file is removed): touch it while the game shows the place to look at
//   IDM_DUMP_DIR=<dir>   the base folder (default: the app's Logs folder, Kiln/)
//   IDM_DUMP_FROM=<k>    pictures only from encoder k on (a frame with more than the limit below: a second run)
//
// For that frame every render pass and compute encoder that ends is listed in the log, in order: draws or dispatches,
// the targets (size and Metal pixel format) and the pipelines it ran (the shader hash: with IDM_MSL_DUMP, the file
// <hash>-<entry>-<stage>.metal). Each render pass's colour targets and its depth are saved as they are at its end:
// <folder>/p<seq>_c<i>_<w>x<h>_fmt<format>_d<draws>.png and p<seq>_depth_....png (depth normalised to its range).
// Float targets are clamped to 0..1. Pictures wider than 1280 are halved. At most 400 pictures and 3 GB of copies.
// The first draw of each pipeline also logs what its descriptor sets hold ("sets:" lines; idm_dump_sets below).
#import <Metal/Metal.h>
#import <CoreImage/CoreImage.h>
#import <ImageIO/ImageIO.h>
#include <pthread.h>
#include <stdatomic.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include "idm.h"

static int dump_at = -1;              // the frame to dump; -1: not read yet, 0: off
static bool by_file;                  // IDM_DUMP=1
static int from_seq;                  // IDM_DUMP_FROM
static _Atomic int frames;            // presents so far
static _Atomic uint32_t seq, pictures;
static _Atomic int64_t copy_bytes;
static char base[1024], trig[1100];
static NSString *dir;

static void dump_read(void) {
    const char *f = getenv("IDM_DUMP_FRAME"), *t = getenv("IDM_DUMP"), *d = getenv("IDM_DUMP_DIR"), *from = getenv("IDM_DUMP_FROM");
    dump_at = f && *f ? atoi(f) : 0;
    by_file = t && *t && strcmp(t, "0");
    from_seq = from && *from ? atoi(from) : 0;
    if (!dump_at && !by_file) return;
    if (d && *d) snprintf(base, sizeof base, "%s", d);
    else if (getenv("MGT_LOGS") && *getenv("MGT_LOGS")) snprintf(base, sizeof base, "%s/kiln", getenv("MGT_LOGS"));
    else { IDM_LOG("dump: no folder (IDM_DUMP_DIR or the app's Logs folder): off\n"); dump_at = 0; by_file = false; return; }
    mkdir(base, 0755);
    snprintf(trig, sizeof trig, "%s/dump-now", base);
    if (by_file) { unlink(trig); IDM_LOG("dump: waiting for %s\n", trig); }
    if (dump_at > 0) IDM_LOG("dump: frame %d\n", dump_at);
}
static void dump_folder(int frame) {
    char when[32]; time_t now = time(NULL); struct tm tm; localtime_r(&now, &tm);
    strftime(when, sizeof when, "%Y-%m-%d %H-%M-%S", &tm);
    char path[1400];
    snprintf(path, sizeof path, "%s/frame %s %s (%d) f%d", base, when, idm_program_name(), (int)getpid(), frame);
    dir = [NSString stringWithUTF8String:path];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    seq = 0; pictures = 0; copy_bytes = 0;
    IDM_LOG("dump: frame %d into %s\n", frame, path);
}
// swap.m, at every present
void idm_dump_presented(void) {
    if (dump_at < 0) dump_read();
    if (!dump_at && !by_file) return;
    int f = ++frames;
    if (by_file && f % 30 == 0 && access(trig, F_OK) == 0) { unlink(trig); dump_at = f + 1; }
    if (dump_at > 0 && f == dump_at) dump_folder(f);
    if (dump_at > 0 && f == dump_at + 1) IDM_LOG("dump: frame %d done: %u encoders, %u pictures\n", dump_at, (unsigned)seq, (unsigned)pictures);
}
bool idm_dump_capturing(void) { return dump_at > 0 && frames == dump_at && dir && !rn_m4; }   // (its copies are Metal 3's: not on Metal 4)

static void write_png(id<MTLTexture> t, NSString *path, bool full) {   // full: never halved
    static CIContext *ci; static dispatch_once_t once;
    dispatch_once(&once, ^{ ci = [CIContext contextWithMTLDevice:t.device]; });
    CIImage *im = [CIImage imageWithMTLTexture:t options:@{kCIImageColorSpace: (__bridge_transfer id)CGColorSpaceCreateWithName(kCGColorSpaceSRGB)}];
    if (!im) { IDM_LOG("dump: %s: format %lu not readable\n", path.lastPathComponent.UTF8String, (unsigned long)t.pixelFormat); return; }
    im = [im imageByApplyingOrientation:kCGImagePropertyOrientationDownMirrored];
    if (t.width > 1280 && !full) im = [im imageByApplyingTransform:CGAffineTransformMakeScale(0.5, 0.5)];
    CGImageRef cg = [ci createCGImage:im fromRect:im.extent];
    if (!cg) return;
    CGImageDestinationRef d = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], CFSTR("public.png"), 1, NULL);
    if (d) { CGImageDestinationAddImage(d, cg, NULL); CGImageDestinationFinalize(d); CFRelease(d); }
    CGImageRelease(cg);
}
// IDM_SHOT=<n>: the picture shown at every n-th present saved as "shot <program> (<pid>) f<frame>.png" in the Logs
// folder's kiln/ (or IDM_DUMP_DIR): what the game shows, for checking without a screen capture. Nothing else is copied.
static int bytes_per_pixel(MTLPixelFormat f);
static int shot_every;
static bool shot_folder;
static char shot_base[1024];
// A picture asked for by name (idm_shot_ask; the DLSS step's IDM_DLSS_TRY, metalfx.m): the next present's, saved at its
// full size with the name in the file's: "shot <program> (<pid>) f<frame> <name>.png". The name is a string that stays.
static _Atomic(const char *) shot_asked;
static struct { _Atomic uint64_t frame; const char *name; } shot_named[8];
static void shot_init(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *s = getenv("IDM_SHOT"), *d = getenv("IDM_DUMP_DIR"), *l = getenv("MGT_LOGS");
        int every = s && *s ? atoi(s) : 0;
        if (every < 0) every = 0;
        if (d && *d) snprintf(shot_base, sizeof shot_base, "%s", d);
        else if (l && *l) snprintf(shot_base, sizeof shot_base, "%s/kiln", l);
        shot_folder = shot_base[0] != 0;
        if (!shot_folder && every) { IDM_LOG("shot: no folder (IDM_DUMP_DIR or the app's Logs folder): off\n"); every = 0; }
        if (every) { mkdir(shot_base, 0755); IDM_LOG("shot: every %d presents into %s\n", every, shot_base); }
        shot_every = every;
    });
}
void idm_shot_ask(const char *name) {
    shot_init();
    if (!shot_folder) { IDM_ONCE(1, "shot: no folder (IDM_DUMP_DIR or the app's Logs folder): no picture of \"%s\"\n", name); return; }
    mkdir(shot_base, 0755);
    atomic_store(&shot_asked, name);
}
bool idm_shot_due(uint64_t frame) {
    shot_init();
    const char *name = atomic_exchange(&shot_asked, NULL);
    if (name) { shot_named[frame % 8].name = name; atomic_store(&shot_named[frame % 8].frame, frame); return true; }
    return shot_every > 0 && frame % (uint64_t)shot_every == 0;
}
void idm_shot_save(id<MTLTexture> t, uint64_t frame) {   // (a Shared copy, after the GPU wrote it)
    const char *name = atomic_load(&shot_named[frame % 8].frame) == frame ? shot_named[frame % 8].name : NULL;
    NSString *path = [NSString stringWithFormat:@"%s/shot %s (%d) f%llu%s%s.png", shot_base, idm_program_name(), (int)getpid(),
                      (unsigned long long)frame, name ? " " : "", name ? name : ""];
    uint8_t px[16] = {0};
    if (bytes_per_pixel(t.pixelFormat) && bytes_per_pixel(t.pixelFormat) <= 16)
        [t getBytes:px bytesPerRow:16 fromRegion:MTLRegionMake2D(t.width / 2, t.height / 2, 1, 1) mipmapLevel:0];
    if (name) IDM_LOG("shot: f%llu is \"%s\"\n", (unsigned long long)frame, name);
    IDM_LOG("shot: f%llu %lux%lu format %lu, centre %02x %02x %02x %02x %02x %02x %02x %02x\n", (unsigned long long)frame,
            (unsigned long)t.width, (unsigned long)t.height, (unsigned long)t.pixelFormat, px[0], px[1], px[2], px[3], px[4], px[5], px[6], px[7]);
    write_png(t, path, name != NULL);
}
static int bytes_per_pixel(MTLPixelFormat f) {   // the formats saved (theirs), 0: not saved
    switch (f) {
    case MTLPixelFormatR8Unorm: return 1;
    case MTLPixelFormatRG8Unorm: case MTLPixelFormatR16Float: case MTLPixelFormatR16Unorm: return 2;
    case MTLPixelFormatRGBA8Unorm: case MTLPixelFormatRGBA8Unorm_sRGB: case MTLPixelFormatBGRA8Unorm:
    case MTLPixelFormatBGRA8Unorm_sRGB: case MTLPixelFormatRG11B10Float: case MTLPixelFormatRGB10A2Unorm:
    case MTLPixelFormatBGR10A2Unorm: case MTLPixelFormatRG16Float: case MTLPixelFormatR32Float: case MTLPixelFormatRG16Unorm:
    case MTLPixelFormatRGB9E5Float: return 4;
    case MTLPixelFormatRGBA16Float: case MTLPixelFormatRG32Float: case MTLPixelFormatRGBA16Unorm: return 8;
    case MTLPixelFormatRGBA32Float: return 16;
    default: return 0;
    }
}
static bool take_picture(int64_t bytes) {
    if (pictures >= 400 || copy_bytes + bytes > (3ll << 30)) {
        static _Atomic int said; if (!said++) IDM_LOG("dump: picture limit reached (400 or 3 GB): IDM_DUMP_FROM=<encoder> for the rest\n");
        return false;
    }
    pictures++; copy_bytes += bytes;
    return true;
}
static void depth_png(id<MTLBuffer> db, NSUInteger w, NSUInteger h, NSUInteger bpp, NSString *dp) {
    float lo = INFINITY, hi = -INFINITY; float *v = malloc(w * h * sizeof(float));
    for (NSUInteger i = 0; i < w * h; i++) {
        v[i] = bpp == 4 ? ((float *)db.contents)[i] : ((uint16_t *)db.contents)[i] / 65535.0f;
        if (v[i] < lo) lo = v[i];
        if (v[i] > hi) hi = v[i];
    }
    uint8_t *g = malloc(w * h);
    for (NSUInteger i = 0; i < w * h; i++) g[i] = hi > lo ? (uint8_t)(255.0f * (v[i] - lo) / (hi - lo)) : 0;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceGray();
    CGContextRef ctx = CGBitmapContextCreate(g, w, h, 8, w, cs, (CGBitmapInfo)kCGImageAlphaNone);
    CGImageRef img = CGBitmapContextCreateImage(ctx);
    CGImageDestinationRef out = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:dp], CFSTR("public.png"), 1, NULL);
    if (out) { CGImageDestinationAddImage(out, img, NULL); CGImageDestinationFinalize(out); CFRelease(out); }
    IDM_LOG("dump: %s depth %g..%g\n", dp.lastPathComponent.UTF8String, lo, hi);
    CGImageRelease(img); CGContextRelease(ctx); CGColorSpaceRelease(cs); free(g); free(v);
}

// cmd.m: a draw or dispatch with this pipeline (while capturing)
void idm_dump_note(IdmCmd *ic, const char *pipe) {
    ic->rn.dbg_draws++;
    for (uint32_t i = 0; i < ic->dbg_npipe; i++) if (!strcmp(ic->dbg_pipe[i], pipe)) return;
    if (ic->dbg_npipe < 6) snprintf(ic->dbg_pipe[ic->dbg_npipe++], sizeof ic->dbg_pipe[0], "%s", pipe);
    else ic->dbg_more++;
}
// cmd.m: an encoder of the frame ended (after endEncoding): its line, and a render pass's targets saved
void idm_dump_enc_end(IdmCmd *ic, int kind) {
    RnCmd *cmd = &ic->rn;
    if (kind != RN_ENC_RENDER && kind != RN_ENC_COMPUTE) return;
    uint32_t n = ++seq;
    char tg[400] = "", pp[160] = ""; int at = 0, ap = 0;
    for (int i = 0; i < 8 && kind == RN_ENC_RENDER; i++) if (cmd->dbg_tex[i]) {
        id<MTLTexture> t = (__bridge id<MTLTexture>)cmd->dbg_tex[i];
        at += snprintf(tg + at, sizeof tg - at, " c%d=%lux%lu/%lu%s", i, (unsigned long)t.width, (unsigned long)t.height,
                       (unsigned long)t.pixelFormat, cmd->dbg_clear >> i & 1 ? "(clear)" : "");
    }
    if (kind == RN_ENC_RENDER && cmd->dbg_depth) {
        id<MTLTexture> t = (__bridge id<MTLTexture>)cmd->dbg_depth;
        at += snprintf(tg + at, sizeof tg - at, " depth=%lux%lu/%lu", (unsigned long)t.width, (unsigned long)t.height, (unsigned long)t.pixelFormat);
    }
    for (uint32_t i = 0; i < ic->dbg_npipe; i++) ap += snprintf(pp + ap, sizeof pp - ap, " %s", ic->dbg_pipe[i]);
    if (ic->dbg_more) snprintf(pp + ap, sizeof pp - ap, " (+%u more)", ic->dbg_more);
    IDM_LOG("dump: #%04u %s: %u %s;%s; pipelines%s\n", n, kind == RN_ENC_RENDER ? "pass" : "compute", cmd->dbg_draws,
            kind == RN_ENC_RENDER ? "draws" : "dispatches", at ? tg : " no targets", ap ? pp : " none");
    if (kind != RN_ENC_RENDER || (int)n < from_seq || !cmd->mtl) return;
    @autoreleasepool {
        id<MTLCommandBuffer> cb = RN_OBJ(id<MTLCommandBuffer>, cmd->mtl);
        id<MTLBlitCommandEncoder> b = nil;
        NSMutableArray *copies = [NSMutableArray array], *paths = [NSMutableArray array];
        for (int i = 0; i < 8; i++) {
            id<MTLTexture> t = (__bridge id<MTLTexture>)cmd->dbg_tex[i];
            int bpp = t ? bytes_per_pixel(t.pixelFormat) : 0;
            if (!t || t.sampleCount > 1 || !bpp || t.textureType == MTLTextureType3D) continue;
            if (!take_picture((int64_t)t.width * t.height * bpp)) break;
            MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:t.pixelFormat width:t.width height:t.height mipmapped:NO];
            d.storageMode = MTLStorageModeShared; d.usage = MTLTextureUsageShaderRead;
            id<MTLTexture> c = [t.device newTextureWithDescriptor:d];
            if (!c) continue;
            if (!b) { b = [cb blitCommandEncoder]; rn_order_begin((__bridge void *)b, RN_ENC_BLIT); }
            [b copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(t.width, t.height, 1)
                     toTexture:c destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
            [copies addObject:c];
            [paths addObject:[dir stringByAppendingPathComponent:[NSString stringWithFormat:@"p%04u_c%d_%lux%lu_fmt%lu_d%u.png",
                n, i, (unsigned long)t.width, (unsigned long)t.height, (unsigned long)t.pixelFormat, cmd->dbg_draws]]];
        }
        id<MTLTexture> dt = (__bridge id<MTLTexture>)cmd->dbg_depth;
        if (dt && dt.sampleCount == 1 && dt.textureType == MTLTextureType2D &&
            (dt.pixelFormat == MTLPixelFormatDepth32Float || dt.pixelFormat == MTLPixelFormatDepth16Unorm) &&
            take_picture((int64_t)dt.width * dt.height * 4)) {
            NSUInteger bpp = dt.pixelFormat == MTLPixelFormatDepth32Float ? 4 : 2, w = dt.width, h = dt.height;
            id<MTLBuffer> db = [dt.device newBufferWithLength:w * h * bpp options:MTLResourceStorageModeShared];
            if (db) {
                if (!b) { b = [cb blitCommandEncoder]; rn_order_begin((__bridge void *)b, RN_ENC_BLIT); }
                [b copyFromTexture:dt sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1)
                          toBuffer:db destinationOffset:0 destinationBytesPerRow:w * bpp destinationBytesPerImage:w * h * bpp];
                NSString *dp = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"p%04u_depth_%lux%lu_fmt%lu_d%u.png",
                    n, (unsigned long)w, (unsigned long)h, (unsigned long)dt.pixelFormat, cmd->dbg_draws]];
                [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
                    (void)done;
                    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ depth_png(db, w, h, bpp, dp); });
                }];
            }
        }
        if (!b) return;
        rn_order_end((__bridge void *)b, RN_ENC_BLIT);
        [b endEncoding];
        [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
            (void)done;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                for (NSUInteger i = 0; i < copies.count; i++) @autoreleasepool { write_png(copies[i], paths[i], false); }
            });
        }];
    }
}

// ---- what a pipeline's sets hold (while capturing): the first draw of each pipeline of the frame (at most 120) logs,
// per stage and set, the set's layout and, per argument buffer field, what its slots hold: textures (Vulkan format,
// size, the view's mips and swizzle), samplers (filters, LOD range and bias), buffers (offset and range)
static void elem(char *o, size_t n, const RnSlot *sl, char kind) {
    if (kind == 's') {
        const RnSampler *sm = sl->sampler;
        if (!sm) { snprintf(o, n, "-"); return; }
        if (!sm->mtl) { snprintf(o, n, "destroyed smp"); return; }
        const VkSamplerCreateInfo *c = &sm->ci;
        snprintf(o, n, "smp(f%d%d%d a%d%d%d lod %g..%g bias %g%s)", c->magFilter, c->minFilter, c->mipmapMode, c->addressModeU,
                 c->addressModeV, c->addressModeW, c->minLod, c->maxLod, c->mipLodBias, c->compareEnable ? " cmp" : "");
        return;
    }
    if (kind == 'b' || kind == 'B') {
        if (!sl->obj) { snprintf(o, n, "-"); return; }
        snprintf(o, n, "buf(+%llu %llu)", (unsigned long long)sl->offset, (unsigned long long)sl->range);
        return;
    }
    const RnImageView *v = sl->obj;
    if (!v) { snprintf(o, n, "-"); return; }
    if (!v->tex) { snprintf(o, n, "destroyed"); return; }
    if (!v->image) { snprintf(o, n, "texel buffer(f%d)", v->ci.format); return; }
    const VkImageCreateInfo *ic = &v->image->ci;
    const VkImageSubresourceRange *r = &v->ci.subresourceRange;
    char sw[16] = "";
    const VkComponentMapping *m = &v->ci.components;
    if (m->r || m->g || m->b || m->a) snprintf(sw, sizeof sw, " sw%d%d%d%d", m->r, m->g, m->b, m->a);
    snprintf(o, n, "f%d%s%s %ux%u m%u+%u/%u v%d%s%s", v->ci.format, v->ci.format != ic->format ? "(img " : "",
             v->ci.format != ic->format ? "other)" : "", ic->extent.width, ic->extent.height, r->baseMipLevel,
             r->levelCount == VK_REMAINING_MIP_LEVELS ? ic->mipLevels - r->baseMipLevel : r->levelCount, ic->mipLevels,
             v->ci.viewType, sw, sl->sampler ? "+smp" : "");
}
void idm_dump_sets(const char *pipe, const RnShaderInfo *const stages[2], RnSet *const *sets) {
    static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
    static char seen[120][17]; static uint32_t nseen; static int at_frame;
    pthread_mutex_lock(&mu);
    if (at_frame != dump_at) { nseen = 0; at_frame = dump_at; }
    bool fresh = nseen < 120;
    for (uint32_t i = 0; i < nseen && fresh; i++) if (!strcmp(seen[i], pipe)) fresh = false;
    if (fresh) snprintf(seen[nseen++], sizeof seen[0], "%s", pipe);
    if (!fresh) { pthread_mutex_unlock(&mu); return; }
    static const char *const sname[2] = {"vertex", "fragment"};
    for (int st = 0; st < 2; st++) {
        const RnShaderInfo *si = stages[st];
        if (!si) continue;
        for (uint32_t s = 0; s < RN_SETS; s++) {
            if (si->set_index[s] < 0 || !si->set_size[s]) continue;
            RnSet *set = sets[s];
            if (!set) { IDM_LOG("sets: %s %s set %u: none bound\n", pipe, sname[st], s); continue; }
            const RnSetLayout *l = set->layout;
            char lay[1200]; int at = 0;
            for (uint32_t b = 0; l && b < l->nbind && at < (int)sizeof lay - 40; b++)
                at += snprintf(lay + at, sizeof lay - at, " %u:t%d*%u", l->bind[b].binding, l->bind[b].descriptorType, l->bind[b].descriptorCount);
            IDM_LOG("sets: %s %s set %u (%p v%llu, %u slots, layout flags 0x%x%s):%s\n", pipe, sname[st], s, (void *)set,
                    (unsigned long long)set->version, set->nslot, l ? l->flags : 0, l && l->variable_last ? ", variable last" : "", lay);
            for (uint32_t f = 0; f < si->nfield; f++) {
                const RnField *fl = &si->field[f];
                if (fl->set != s) continue;
                uint32_t base = l ? rn_slot_of(l, fl->binding, 0, set->nslot) : UINT32_MAX;
                char line[1700]; int p = snprintf(line, sizeof line, "sets: %s   binding %u kind %c x%u at %u:", pipe, fl->binding, fl->kind, fl->count, fl->offset);
                if (fl->kind == 'z' || fl->kind == 'd') { IDM_LOG("%s %s\n", line, fl->kind == 'z' ? "buffer sizes" : "dropped write counter"); continue; }
                if (base == UINT32_MAX) { IDM_LOG("%s no slot\n", line); continue; }
                uint32_t n = MIN(fl->count, set->nslot - base), shown = 0, filled = 0;
                for (uint32_t k = 0; k < n; k++) {
                    const RnSlot *sl = &set->slot[base + k];
                    bool any = fl->kind == 's' ? sl->sampler != NULL : sl->obj != NULL;
                    filled += any;
                    if (shown < 8 && (any || n <= 8) && p < (int)sizeof line - 120) {
                        char e[160]; elem(e, sizeof e, sl, (char)fl->kind);
                        p += snprintf(line + p, sizeof line - p, " [%u]%s", k, e); shown++;
                    }
                }
                if (n > 8) snprintf(line + p, sizeof line - p, " (%u of %u filled)", filled, n);
                IDM_LOG("%s\n", line);
            }
        }
    }
    pthread_mutex_unlock(&mu);
}
