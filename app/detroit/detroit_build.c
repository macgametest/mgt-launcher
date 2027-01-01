/* The offline shader builder for Detroit: Become Human: a native Mac program, no
 * Wine and no game. It reads the game's compiled shaders out of the game's own files (read only), takes the list of
 * pipelines made by detroit_list.py, and asks the Vulkan driver for every pipeline, on all cores. With the Detroit
 * KosmicKrisp and KK_DETROIT_STORE=<folder> KK_DETROIT_BUILD=1 the driver keeps what it compiles in its store, so the
 * game later finds everything ready.
 *
 *   detroit_build <game folder> <pipelines.bin> [--threads N] [--first A] [--count N] [--shaders-only] [--like-game]
 *                 [--list-size]    (prints how many pipelines the list holds, graphics then compute, and ends)
 *                 [--probe]        (loads the driver and makes a device with the game's features, nothing else:
 *                                   the installer's check that the driver works on this Mac, under a second)
 *                 [--game-cache <file>] [--check-game-cache <file>] [--merge-game-caches <out file> <folder>]
 *
 * --like-game: use pipeline caches the way the game's own shader step does (one per thread, merged into a first
 * cache afterwards, then the size asked and the whole cache fetched) and print what the driver answers. For
 * finding out what the game sees, not for building.
 * --game-cache <file>: write the file the game's own second shader step writes (ShaderCache/VkPipelineCache.bin): the
 * game's header ("HCDQ", 5, the driver's version number, the GPU name in 256 bytes, the 16 bytes of the driver's
 * device id (VkPhysicalDeviceIDProperties.deviceUUID; checked against files the game wrote))
 * and then the driver's cache data for all the
 * pipelines created in this run. Run it with the identity the game will see (the cache data holds the vendor number).
 * --merge-game-caches <out file> <folder>: no pipelines; the cache files in <folder> (one per slice of a build that ran
 * in several processes, each written with --game-cache) become one cache file.
 * --check-game-cache <file>: no pipelines; hand the driver's part of such a file to the driver and say what it makes
 * of it (the size it reports back should be the size it was given).
 *
 * The driver is loaded straight from its library, no Vulkan loader is needed: --driver <dylib>, or the library named
 * in the driver file VK_DRIVER_FILES points at (a path without a folder is taken beside that file). Progress goes to stdout as
 * "progress <done> <total> <failed>" lines; the last line is "DONE ..." or "FAILED ...".
 * Build: app/detroit/build_detroit_build.sh -> work/vklog/detroit_build.
 *
 * The game's files (found by reading, 2026-11-20):
 *   BigFile_PC.idx   "QUANTICDREAMTABINDEX", big-endian; u32 at 0x65 = entry count; the entries are the last
 *                    count x 28 bytes: type, 1, id, offset, size, 0, file number (0 = .dat, n = .dNN)
 *   type 29          containers of "segs" blocks (little-endian): "segs", u16 1, u16 chunks, u32 unpacked size,
 *                    u32 packed size; per chunk u16 packed size (0 = 65536), u16 unpacked size (0 = 65536), u32
 *                    offset with bit 0 = zlib; the chunk data starts after the table rounded up to 16
 *   a shader         "QDIF", u32 offset of the SPIR-V from there; the SPIR-V ends with its last OpFunctionEnd
 *   15 shaders       are in DetroitBecomeHuman.exe in the same form */
#define VK_NO_PROTOTYPES
#include <vulkan/vulkan.h>
#include <dlfcn.h>
#include <CommonCrypto/CommonDigest.h>
#include <dirent.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <sys/resource.h>
#include <sys/sysctl.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include <zlib.h>

#define NONE 0xFFFFFFFFu
#define DIE(...) do { printf("FAILED " __VA_ARGS__); printf("\n"); exit(1); } while (0)

/* ---- the driver's functions, taken from its library ---- */
#define VK_FUNCTIONS(X) \
    X(vkDestroyInstance) X(vkEnumeratePhysicalDevices) X(vkGetPhysicalDeviceProperties) X(vkGetPhysicalDeviceProperties2) \
    X(vkGetPhysicalDeviceFeatures2) X(vkEnumerateDeviceExtensionProperties) X(vkCreateDevice) X(vkDestroyDevice) \
    X(vkCreateShaderModule) X(vkDestroyShaderModule) X(vkCreateDescriptorSetLayout) X(vkDestroyDescriptorSetLayout) \
    X(vkCreatePipelineLayout) X(vkDestroyPipelineLayout) X(vkCreateRenderPass) X(vkDestroyRenderPass) \
    X(vkCreatePipelineCache) X(vkDestroyPipelineCache) X(vkMergePipelineCaches) X(vkGetPipelineCacheData) \
    X(vkCreateGraphicsPipelines) X(vkCreateComputePipelines) X(vkDestroyPipeline)
static PFN_vkCreateInstance vkCreateInstance;
static PFN_vkEnumerateInstanceExtensionProperties vkEnumerateInstanceExtensionProperties;
#define X(name) static PFN_##name name;
VK_FUNCTIONS(X)
#undef X
static PFN_vkGetInstanceProcAddr driver_function;

static void bind_driver(const char *library) {
    char path[4096] = "";
    if (library) snprintf(path, sizeof path, "%s", library);
    else if (getenv("VK_DRIVER_FILES")) {
        const char *json = getenv("VK_DRIVER_FILES");
        FILE *file = fopen(json, "rb");
        char text[8192] = "";
        if (file) { size_t got = fread(text, 1, sizeof text - 1, file); text[got] = 0; fclose(file); }
        char *at = strstr(text, "\"library_path\"");
        at = at ? strchr(at + 14, ':') : NULL;
        at = at ? strchr(at, '"') : NULL;
        char *end = at ? strchr(at + 1, '"') : NULL;
        if (!end) DIE("no library_path in %s", json);
        *end = 0;
        if (at[1] == '/') snprintf(path, sizeof path, "%s", at + 1);
        else {
            const char *slash = strrchr(json, '/');
            snprintf(path, sizeof path, "%.*s%s", slash ? (int)(slash - json + 1) : 0, json, at + 1);
        }
    } else DIE("no driver: give --driver <its library> or set VK_DRIVER_FILES to its driver file");
    void *handle = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!handle) DIE("cannot load the driver %s: %s", path, dlerror());
    VkResult (*negotiate)(uint32_t *) = (VkResult (*)(uint32_t *))dlsym(handle, "vk_icdNegotiateLoaderICDInterfaceVersion");
    uint32_t version = 5;
    if (negotiate) negotiate(&version);
    driver_function = (PFN_vkGetInstanceProcAddr)dlsym(handle, "vk_icdGetInstanceProcAddr");
    if (!driver_function) driver_function = (PFN_vkGetInstanceProcAddr)dlsym(handle, "vkGetInstanceProcAddr");
    if (!driver_function) DIE("%s is not a Vulkan driver", path);
    vkCreateInstance = (PFN_vkCreateInstance)driver_function(NULL, "vkCreateInstance");
    vkEnumerateInstanceExtensionProperties = (PFN_vkEnumerateInstanceExtensionProperties)driver_function(NULL, "vkEnumerateInstanceExtensionProperties");
    if (!vkCreateInstance || !vkEnumerateInstanceExtensionProperties) DIE("the driver %s lacks its first functions", path);
}

static void bind_instance(VkInstance instance) {
#define X(name) name = (PFN_##name)driver_function(instance, #name); if (!name) DIE("the driver lacks %s", #name);
    VK_FUNCTIONS(X)
#undef X
}

/* ---- the list ---- */
struct shader { unsigned char sha[16]; uint32_t size, stage; uint32_t *code; };
struct set_layout { uint32_t flags, count; uint32_t (*binding)[5]; VkDescriptorSetLayout handle; };
struct layout { uint32_t count, *sets; VkPipelineLayout handle; };
struct render_pass { uint32_t attachments; int32_t (*attachment)[9]; uint32_t colors; uint32_t (*color)[2]; uint32_t depth[3]; VkRenderPass handle; };
struct template {
    uint32_t pass, bindings, (*binding)[3], attributes, (*attribute)[4], assembly[2], raster[5];
    float raster_f[4];
    uint32_t has_depth, depth[19];
    float depth_f[2];
    uint32_t has_blend, blend[3], (*blend_attachment)[8];
    float blend_f[4];
    uint32_t dynamics, *dynamic;
    uint32_t sample_shading;
    float min_sample_shading;
};
struct pipeline { uint32_t vertex, fragment, layout, template; };
struct compute { uint32_t shader, layout; };

static uint32_t n_extensions, n_shaders, n_sets, n_layouts, n_passes, n_templates, n_pipelines;
static char **extensions;
static unsigned char features[55], indexing[20];
static struct shader *shaders;
static struct set_layout *sets;
static struct layout *layouts;
static struct render_pass *passes;
static struct template *templates;
static struct pipeline *pipelines;
static struct compute *computes;     /* numbered after the graphics pipelines: n_pipelines .. n_pipelines + n_computes - 1 */
static uint32_t n_computes;

static unsigned char *list_at, *list_end;
static void take(void *to, size_t size) {
    if (list_at + size > list_end) DIE("the pipeline list ends too early");
    memcpy(to, list_at, size);
    list_at += size;
}
static uint32_t take_u32(void) { uint32_t v; take(&v, 4); return v; }
static void *take_array(size_t count, size_t size) {
    void *p = calloc(count ? count : 1, size);
    take(p, count * size);
    return p;
}

static void read_list(const char *path) {
    FILE *file = fopen(path, "rb");
    if (!file) DIE("cannot open the pipeline list %s", path);
    fseek(file, 0, SEEK_END);
    long size = ftell(file);
    rewind(file);
    unsigned char *data = malloc((size_t)size);
    if (fread(data, 1, (size_t)size, file) != (size_t)size) DIE("cannot read the pipeline list");
    fclose(file);
    list_at = data;
    list_end = data + size;
    char magic[8];
    take(magic, 8);
    if (memcmp(magic, "MGTDPL2", 8)) DIE("%s is not a pipeline list of this version", path);
    n_extensions = take_u32(); n_shaders = take_u32(); n_sets = take_u32(); n_layouts = take_u32();
    n_passes = take_u32(); n_templates = take_u32(); n_pipelines = take_u32();
    extensions = calloc(n_extensions, sizeof *extensions);
    for (uint32_t i = 0; i < n_extensions; i++) {
        uint32_t length = take_u32();
        extensions[i] = calloc(1, length + 1);
        take(extensions[i], length);
    }
    take(features, sizeof features);
    take(indexing, sizeof indexing);
    shaders = calloc(n_shaders, sizeof *shaders);
    for (uint32_t i = 0; i < n_shaders; i++) { take(shaders[i].sha, 16); shaders[i].size = take_u32(); shaders[i].stage = take_u32(); }
    sets = calloc(n_sets, sizeof *sets);
    for (uint32_t i = 0; i < n_sets; i++) { sets[i].flags = take_u32(); sets[i].count = take_u32(); sets[i].binding = take_array(sets[i].count, 20); }
    layouts = calloc(n_layouts, sizeof *layouts);
    for (uint32_t i = 0; i < n_layouts; i++) { layouts[i].count = take_u32(); layouts[i].sets = take_array(layouts[i].count, 4); }
    passes = calloc(n_passes, sizeof *passes);
    for (uint32_t i = 0; i < n_passes; i++) {
        passes[i].attachments = take_u32(); passes[i].attachment = take_array(passes[i].attachments, 36);
        passes[i].colors = take_u32(); passes[i].color = take_array(passes[i].colors, 8);
        take(passes[i].depth, 12);
    }
    templates = calloc(n_templates, sizeof *templates);
    for (uint32_t i = 0; i < n_templates; i++) {
        struct template *t = &templates[i];
        t->pass = take_u32();
        t->bindings = take_u32(); t->binding = take_array(t->bindings, 12);
        t->attributes = take_u32(); t->attribute = take_array(t->attributes, 16);
        take(t->assembly, 8); take(t->raster, 20); take(t->raster_f, 16);
        t->has_depth = take_u32();
        if (t->has_depth) { take(t->depth, 76); take(t->depth_f, 8); }
        t->has_blend = take_u32();
        if (t->has_blend) { take(t->blend, 12); t->blend_attachment = take_array(t->blend[2], 32); take(t->blend_f, 16); }
        t->dynamics = take_u32(); t->dynamic = take_array(t->dynamics, 4);
        t->sample_shading = take_u32(); take(&t->min_sample_shading, 4);
    }
    pipelines = take_array(n_pipelines, sizeof *pipelines);
    char more[4];
    take(more, 4);
    if (memcmp(more, "CPL1", 4)) DIE("the pipeline list has no compute part");
    n_computes = take_u32();
    computes = take_array(n_computes, sizeof *computes);
    if (list_at != list_end) DIE("the pipeline list has %ld bytes left over", (long)(list_end - list_at));
}

/* ---- the game's shaders ---- */
#define SLOTS (1u << 17)
static int32_t slot[SLOTS];
static pthread_mutex_t shader_lock = PTHREAD_MUTEX_INITIALIZER;
static atomic_uint shaders_found, blobs_seen;

static uint32_t slot_of(const unsigned char *sha) { uint32_t v; memcpy(&v, sha, 4); return v & (SLOTS - 1); }
static int find_shader(const unsigned char *sha) {
    for (uint32_t s = slot_of(sha);; s = (s + 1) & (SLOTS - 1)) {
        if (slot[s] < 0) return -1;
        if (!memcmp(shaders[slot[s]].sha, sha, 16)) return slot[s];
    }
}

/* Bytes of the SPIR-V module at code: through its last OpFunctionEnd; 0 when it is none. */
static size_t spirv_length(const unsigned char *code, size_t available) {
    size_t words = available / 4, at = 5, end = 0;
    while (at < words) {
        uint32_t head;
        memcpy(&head, code + 4 * at, 4);
        uint32_t count = head >> 16, op = head & 0xffff;
        if (!count || at + count > words || op > 7000) break;
        if (end && end == at && op != 54) break; /* after a function only another function may follow */
        at += count;
        if (op == 56) end = at;
    }
    return end * 4;
}

static void scan(const unsigned char *data, size_t size) {
    const unsigned char *at = data, *limit = data + size;
    while (size >= 8 && (at = memmem(at, (size_t)(limit - at), "QDIF", 4))) {
        uint32_t offset = 0;
        if (at + 8 <= limit) memcpy(&offset, at + 4, 4);
        const unsigned char *code = at + offset;
        if (offset && code + 20 <= limit && !memcmp(code, "\x03\x02\x23\x07", 4)) {
            size_t length = spirv_length(code, (size_t)(limit - code));
            if (length) {
                unsigned char digest[CC_SHA256_DIGEST_LENGTH];
                CC_SHA256(code, (CC_LONG)length, digest);
                atomic_fetch_add(&blobs_seen, 1);
                int index = find_shader(digest);
                if (index >= 0 && shaders[index].size == length) {
                    pthread_mutex_lock(&shader_lock);
                    if (!shaders[index].code) {
                        uint32_t *copy = malloc(length);
                        memcpy(copy, code, length);
                        shaders[index].code = copy;
                        atomic_fetch_add(&shaders_found, 1);
                    }
                    pthread_mutex_unlock(&shader_lock);
                }
            }
        }
        at += 4;
    }
}

struct entry { uint32_t type, one, id, offset, size, zero, file; };
static struct entry *containers;
static uint32_t n_containers;
static atomic_uint next_container;
static int data_file[64];
static const unsigned char *data_map[64];     /* the game's data files, mapped: nothing of them is copied */
static size_t data_size[64];

static uint16_t le16(const unsigned char *p) { return (uint16_t)(p[0] | p[1] << 8); }
static uint32_t le32(const unsigned char *p) { uint32_t v; memcpy(&v, p, 4); return v; }
static uint32_t be32(const unsigned char *p) { return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3]; }

static void *unpack_worker(void *unused) {
    (void)unused;
    for (;;) {
        uint32_t i = atomic_fetch_add(&next_container, 1);
        if (i >= n_containers) return NULL;
        struct entry *e = &containers[i];
        if (!data_map[e->file] || (size_t)e->offset + e->size > data_size[e->file]) continue;
        const unsigned char *blob = data_map[e->file] + e->offset;
        const unsigned char *limit = blob + e->size;
        const unsigned char *at = e->size >= 4 && !memcmp(blob, "segs", 4) ? blob : memmem(blob, e->size, "segs", 4);
        while (at && at + 16 <= limit) {
            uint32_t chunks = le16(at + 6), full = le32(at + 8), packed = le32(at + 12);
            size_t header = (16 + 8 * (size_t)chunks + 15) & ~(size_t)15;
            int good = le16(at + 4) == 1 && chunks && at + header + packed <= limit && full <= (1u << 30);
            if (good) {
                unsigned char *out = malloc(full + 16);
                size_t used = 0;
                for (uint32_t c = 0; c < chunks && good; c++) {
                    const unsigned char *row = at + 16 + 8 * c;
                    size_t zs = le16(row) ? le16(row) : 65536, size = le16(row + 2) ? le16(row + 2) : 65536;
                    uint32_t offset = le32(row + 4);
                    const unsigned char *from = at + header + (offset & ~1u);
                    if (from + (offset & 1 ? zs : size) > limit || used + size > full + 16) { good = 0; break; }
                    if (offset & 1) {
                        uLongf got = (uLongf)size;
                        if (uncompress(out + used, &got, from, (uLong)zs) != Z_OK) { good = 0; break; }
                        used += got;
                    } else {
                        memcpy(out + used, from, size);
                        used += size;
                    }
                }
                if (good) scan(out, used);
                free(out);
            }
            const unsigned char *from = good ? at + header + packed : at + 4;
            at = from < limit ? memmem(from, (size_t)(limit - from), "segs", 4) : NULL;
        }
    }
}

static int larger_first(const void *a, const void *b) {
    uint32_t x = ((const struct entry *)a)->size, y = ((const struct entry *)b)->size;
    return x < y ? 1 : x > y ? -1 : 0;
}

static unsigned char *read_whole(const char *path, size_t *size) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) return NULL;
    struct stat st;
    if (fstat(fd, &st) != 0) { close(fd); return NULL; }
    unsigned char *data = malloc((size_t)st.st_size + 16);
    if (!data) { close(fd); return NULL; }
    /* A read may return less than asked (large files, external drives): read until the whole file is in. */
    size_t at = 0;
    while (at < (size_t)st.st_size) {
        ssize_t got = pread(fd, data + at, (size_t)st.st_size - at, (off_t)at);
        if (got < 0 && errno == EINTR) continue;
        if (got <= 0) break;
        at += (size_t)got;
    }
    close(fd);
    if (at != (size_t)st.st_size) { free(data); return NULL; }
    *size = at;
    return data;
}

static void read_shaders(const char *game, unsigned threads) {
    char path[2048];
    for (uint32_t s = 0; s < SLOTS; s++) slot[s] = -1;
    for (uint32_t i = 0; i < n_shaders; i++) {
        uint32_t s = slot_of(shaders[i].sha);
        while (slot[s] >= 0) s = (s + 1) & (SLOTS - 1);
        slot[s] = (int32_t)i;
    }
    size_t size = 0;
    snprintf(path, sizeof path, "%s/BigFile_PC.idx", game);
    unsigned char *index = read_whole(path, &size);
    if (!index || size < 0x69 || memcmp(index, "QUANTICDREAMTABINDEX", 20)) DIE("%s is not the game's data index", path);
    uint32_t count = be32(index + 0x65);
    if ((size_t)count * 28 + 0x69 > size) DIE("the game's data index is shorter than it says");
    const unsigned char *rows = index + size - (size_t)count * 28;
    containers = calloc(count, sizeof *containers);
    for (int f = 0; f < 64; f++) data_file[f] = -1;
    for (uint32_t i = 0; i < count; i++) {
        struct entry e;
        for (int k = 0; k < 7; k++) ((uint32_t *)&e)[k] = be32(rows + 28 * i + 4 * k);
        if (e.type != 29 || e.file >= 64) continue;
        if (data_file[e.file] < 0) {
            if (e.file) snprintf(path, sizeof path, "%s/BigFile_PC.d%02u", game, e.file);
            else snprintf(path, sizeof path, "%s/BigFile_PC.dat", game);
            data_file[e.file] = open(path, O_RDONLY);
            if (data_file[e.file] < 0) DIE("cannot open %s", path);
            struct stat st;
            if (fstat(data_file[e.file], &st) == 0 && st.st_size > 0) {
                void *map = mmap(NULL, (size_t)st.st_size, PROT_READ, MAP_PRIVATE, data_file[e.file], 0);
                if (map != MAP_FAILED) { data_map[e.file] = map; data_size[e.file] = (size_t)st.st_size; }
            }
            if (!data_map[e.file]) DIE("cannot map %s", path);
        }
        containers[n_containers++] = e;
    }
    qsort(containers, n_containers, sizeof *containers, larger_first);
    pthread_t thread[64];
    for (unsigned t = 0; t < threads; t++) pthread_create(&thread[t], NULL, unpack_worker, NULL);
    for (unsigned t = 0; t < threads; t++) pthread_join(thread[t], NULL);
    for (int f = 0; f < 64; f++) {
        if (data_map[f]) munmap((void *)data_map[f], data_size[f]);
        if (data_file[f] >= 0) close(data_file[f]);
        data_map[f] = NULL;
        data_file[f] = -1;
    }
    snprintf(path, sizeof path, "%s/DetroitBecomeHuman.exe", game);
    unsigned char *program = read_whole(path, &size);
    if (!program) DIE("cannot read %s", path);
    scan(program, size);
    free(program);
    free(index);
}

/* ---- the driver ---- */
static VkDevice device;
static atomic_uint next_pipeline, done, failed, left_out;
static int like_game;
static const char *cache_out, *cache_check, *merge_out, *merge_folder;
static VkPipelineCache thread_cache[64], reloaded_cache;
static atomic_uint next_thread;
static uint32_t first_pipeline, last_pipeline;

static VkShaderModule module_of(uint32_t index) {
    VkShaderModuleCreateInfo info = { .sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, .codeSize = shaders[index].size, .pCode = shaders[index].code };
    VkShaderModule module = VK_NULL_HANDLE;
    vkCreateShaderModule(device, &info, NULL, &module);
    return module;
}

static void *pipeline_worker(void *unused) {
    (void)unused;
    VkPipelineCache cache = reloaded_cache ? reloaded_cache : like_game ? thread_cache[atomic_fetch_add(&next_thread, 1) % 64] : VK_NULL_HANDLE;
    for (;;) {
        uint32_t i = atomic_fetch_add(&next_pipeline, 1);
        if (i >= last_pipeline) return NULL;
        if (i >= n_pipelines) {
            const struct compute *c = &computes[i - n_pipelines];
            if (!shaders[c->shader].code) { atomic_fetch_add(&left_out, 1); atomic_fetch_add(&done, 1); continue; }
            VkComputePipelineCreateInfo info = { .sType = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO,
                .stage = { .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_COMPUTE_BIT, .module = module_of(c->shader), .pName = "main" },
                .layout = layouts[c->layout].handle };
            VkPipeline pipeline = VK_NULL_HANDLE;
            if (!info.stage.module || vkCreateComputePipelines(device, cache, 1, &info, NULL, &pipeline) != VK_SUCCESS) atomic_fetch_add(&failed, 1);
            if (pipeline) vkDestroyPipeline(device, pipeline, NULL);
            if (info.stage.module) vkDestroyShaderModule(device, info.stage.module, NULL);
            atomic_fetch_add(&done, 1);
            continue;
        }
        const struct pipeline *p = &pipelines[i];
        if (!shaders[p->vertex].code || (p->fragment != NONE && !shaders[p->fragment].code)) { atomic_fetch_add(&left_out, 1); atomic_fetch_add(&done, 1); continue; }
        const struct template *t = &templates[p->template];
        VkPipelineShaderStageCreateInfo stages[2] = {
            { .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_VERTEX_BIT, .module = module_of(p->vertex), .pName = "main" },
            { .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_FRAGMENT_BIT, .pName = "main" },
        };
        if (p->fragment != NONE) stages[1].module = module_of(p->fragment);
        VkVertexInputBindingDescription bindings[16];
        VkVertexInputAttributeDescription attributes[32];
        for (uint32_t k = 0; k < t->bindings && k < 16; k++)
            bindings[k] = (VkVertexInputBindingDescription){ t->binding[k][0], t->binding[k][1], (VkVertexInputRate)t->binding[k][2] };
        for (uint32_t k = 0; k < t->attributes && k < 32; k++)
            attributes[k] = (VkVertexInputAttributeDescription){ t->attribute[k][0], t->attribute[k][1], (VkFormat)t->attribute[k][2], t->attribute[k][3] };
        VkPipelineVertexInputStateCreateInfo vertex_input = { .sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO,
            .vertexBindingDescriptionCount = t->bindings, .pVertexBindingDescriptions = bindings,
            .vertexAttributeDescriptionCount = t->attributes, .pVertexAttributeDescriptions = attributes };
        VkPipelineInputAssemblyStateCreateInfo assembly = { .sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
            .topology = (VkPrimitiveTopology)t->assembly[0], .primitiveRestartEnable = t->assembly[1] };
        VkPipelineViewportStateCreateInfo viewport = { .sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO, .viewportCount = 1, .scissorCount = 1 };
        VkPipelineRasterizationStateCreateInfo raster = { .sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
            .depthClampEnable = t->raster[0], .polygonMode = (VkPolygonMode)t->raster[1], .cullMode = t->raster[2],
            .frontFace = (VkFrontFace)t->raster[3], .depthBiasEnable = t->raster[4], .depthBiasConstantFactor = t->raster_f[0],
            .depthBiasClamp = t->raster_f[1], .depthBiasSlopeFactor = t->raster_f[2], .lineWidth = t->raster_f[3] };
        VkPipelineMultisampleStateCreateInfo multisample = { .sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
            .rasterizationSamples = VK_SAMPLE_COUNT_1_BIT, .sampleShadingEnable = t->sample_shading, .minSampleShading = t->min_sample_shading };
        const uint32_t *d = t->depth;
        VkPipelineDepthStencilStateCreateInfo depth = { .sType = VK_STRUCTURE_TYPE_PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO,
            .depthTestEnable = d[0], .depthWriteEnable = d[1], .depthCompareOp = (VkCompareOp)d[2], .depthBoundsTestEnable = d[3], .stencilTestEnable = d[4],
            .front = { (VkStencilOp)d[5], (VkStencilOp)d[6], (VkStencilOp)d[7], (VkCompareOp)d[8], d[9], d[10], d[11] },
            .back = { (VkStencilOp)d[12], (VkStencilOp)d[13], (VkStencilOp)d[14], (VkCompareOp)d[15], d[16], d[17], d[18] },
            .minDepthBounds = t->depth_f[0], .maxDepthBounds = t->depth_f[1] };
        VkPipelineColorBlendAttachmentState blend_attachments[8];
        for (uint32_t k = 0; t->has_blend && k < t->blend[2] && k < 8; k++) {
            const uint32_t *a = t->blend_attachment[k];
            blend_attachments[k] = (VkPipelineColorBlendAttachmentState){ a[0], (VkBlendFactor)a[1], (VkBlendFactor)a[2], (VkBlendOp)a[3],
                (VkBlendFactor)a[4], (VkBlendFactor)a[5], (VkBlendOp)a[6], a[7] };
        }
        VkPipelineColorBlendStateCreateInfo blend = { .sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
            .logicOpEnable = t->blend[0], .logicOp = (VkLogicOp)t->blend[1], .attachmentCount = t->has_blend ? t->blend[2] : 0,
            .pAttachments = blend_attachments, .blendConstants = { t->blend_f[0], t->blend_f[1], t->blend_f[2], t->blend_f[3] } };
        VkPipelineDynamicStateCreateInfo dynamic = { .sType = VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO,
            .dynamicStateCount = t->dynamics, .pDynamicStates = (const VkDynamicState *)t->dynamic };
        VkGraphicsPipelineCreateInfo info = { .sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,
            .stageCount = p->fragment != NONE ? 2 : 1, .pStages = stages, .pVertexInputState = &vertex_input, .pInputAssemblyState = &assembly,
            .pViewportState = &viewport, .pRasterizationState = &raster, .pMultisampleState = &multisample,
            .pDepthStencilState = t->has_depth ? &depth : NULL, .pColorBlendState = t->has_blend ? &blend : NULL, .pDynamicState = &dynamic,
            .layout = layouts[p->layout].handle, .renderPass = passes[t->pass].handle };
        VkPipeline pipeline = VK_NULL_HANDLE;
        VkResult r = stages[0].module && (p->fragment == NONE || stages[1].module)
                         ? vkCreateGraphicsPipelines(device, cache, 1, &info, NULL, &pipeline) : VK_ERROR_UNKNOWN;
        if (r != VK_SUCCESS) atomic_fetch_add(&failed, 1);
        if (pipeline) vkDestroyPipeline(device, pipeline, NULL);
        if (stages[0].module) vkDestroyShaderModule(device, stages[0].module, NULL);
        if (stages[1].module) vkDestroyShaderModule(device, stages[1].module, NULL);
        atomic_fetch_add(&done, 1);
    }
}

/* The file the game keeps as ShaderCache/VkPipelineCache.bin: its header, then the driver's cache data. */
static unsigned char device_uuid[16];

/* Returns 0 when written; with `fatal` a failure ends the program, otherwise it is said as a note. */
static int write_game_cache(const char *path, const VkPhysicalDeviceProperties *properties, const void *data, size_t size, int fatal) {
    unsigned char header[284] = { 'H', 'C', 'D', 'Q', 5, 0, 0, 0 };
    memcpy(header + 8, &properties->driverVersion, 4);
    strncpy((char *)header + 12, properties->deviceName, 255);
    memcpy(header + 268, device_uuid, 16);
    char part[4096];
    snprintf(part, sizeof part, "%s.writing", path);
    /* Written in pieces, each piece tried again on a short write; the reason is said when it still fails. */
    const char *problem = NULL;
    int saved_errno = 0;
    for (int attempt = 0; attempt < 3; attempt++) {
        int fd = open(part, O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (fd < 0) { problem = "open"; saved_errno = errno; continue; }
        const unsigned char *pieces[2] = { header, data };
        size_t lengths[2] = { sizeof header, size };
        problem = NULL;
        for (int k = 0; k < 2 && !problem; k++) {
            size_t at = 0;
            while (at < lengths[k]) {
                size_t chunk = lengths[k] - at < (8u << 20) ? lengths[k] - at : (8u << 20);
                ssize_t wrote = write(fd, pieces[k] + at, chunk);
                if (wrote < 0 && errno == EINTR) continue;
                if (wrote <= 0) { problem = "write"; saved_errno = errno; break; }
                at += (size_t)wrote;
            }
        }
        if (!problem && fsync(fd) != 0 && errno != ENOTSUP && errno != EINVAL) { problem = "fsync"; saved_errno = errno; }
        if (close(fd) != 0 && !problem) { problem = "close"; saved_errno = errno; }
        if (!problem && rename(part, path) != 0) { problem = "rename"; saved_errno = errno; }
        if (!problem) break;
        unlink(part);
        usleep(200000);
    }
    if (problem) {
        unlink(part);
        if (fatal) DIE("could not write %s (%s: %s)", path, problem, strerror(saved_errno));
        printf("note: the cache part %s could not be written (%s: %s); the pipelines are built, the game makes their cache entries itself\n",
               path, problem, strerror(saved_errno));
        return 1;
    }
    printf("game cache file: %s, %zu bytes (header 284 + driver data %zu)\n", path, sizeof header + size, size);
    return 0;
}

static double seconds(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (double)now.tv_sec + (double)now.tv_nsec / 1e9;
}

int main(int argc, char **argv) {
    setvbuf(stdout, NULL, _IOLBF, 0);
    /* Apps start their children with 256 open files allowed. The drivers keep compiled libraries open, so a slice of
     * a few thousand pipelines ran out ("Too many open files": cache parts not written, libraries compiled again,
     * 2026-11-21). Take what the system allows. */
    struct rlimit files;
    if (getrlimit(RLIMIT_NOFILE, &files) == 0) {
        int most = 0; size_t length = sizeof most;
        rlim_t want = sysctlbyname("kern.maxfilesperproc", &most, &length, NULL, 0) == 0 && most > 0 ? (rlim_t)most : 10240;
        if (files.rlim_max != RLIM_INFINITY && want > files.rlim_max) want = files.rlim_max;
        if (files.rlim_cur < want) { files.rlim_cur = want; setrlimit(RLIMIT_NOFILE, &files); }
    }
    if (argc < 3) DIE("use: detroit_build <game folder> <pipelines.bin> [--threads N] [--first A] [--count N] [--shaders-only]");
    unsigned threads = (unsigned)sysconf(_SC_NPROCESSORS_ONLN);
    uint32_t first = 0, count = NONE;
    int shaders_only = 0, list_size = 0, probe = 0;
    const char *driver_library = NULL;
    for (int i = 3; i < argc; i++) {
        if (!strcmp(argv[i], "--threads") && i + 1 < argc) threads = (unsigned)atoi(argv[++i]);
        else if (!strcmp(argv[i], "--first") && i + 1 < argc) first = (uint32_t)strtoul(argv[++i], NULL, 0);
        else if (!strcmp(argv[i], "--count") && i + 1 < argc) count = (uint32_t)strtoul(argv[++i], NULL, 0);
        else if (!strcmp(argv[i], "--shaders-only")) shaders_only = 1;
        else if (!strcmp(argv[i], "--list-size")) list_size = 1;
        else if (!strcmp(argv[i], "--probe")) probe = 1;
        else if (!strcmp(argv[i], "--driver") && i + 1 < argc) driver_library = argv[++i];
        else if (!strcmp(argv[i], "--like-game")) like_game = 1;
        else if (!strcmp(argv[i], "--game-cache") && i + 1 < argc) { cache_out = argv[++i]; like_game = 1; }
        else if (!strcmp(argv[i], "--check-game-cache") && i + 1 < argc) cache_check = argv[++i];
        else if (!strcmp(argv[i], "--merge-game-caches") && i + 2 < argc) { merge_out = argv[++i]; merge_folder = argv[++i]; }
        else DIE("unknown option %s", argv[i]);
    }
    if (threads < 1) threads = 1;
    if (threads > 64) threads = 64;
    double start = seconds();
    read_list(argv[2]);
    if (list_size) { printf("%u\n", n_pipelines + n_computes); return 0; }
    printf("list: %u graphics and %u compute pipelines, %u shaders, %u templates, %u pipeline layouts, %u render passes\n", n_pipelines, n_computes, n_shaders,
           n_templates, n_layouts, n_passes);
    if (!cache_check && !merge_out && !probe) read_shaders(argv[1], threads);
    printf("shaders: %u of %u read from the game's files in %.1f s (%u stored shaders looked at)\n", atomic_load(&shaders_found), n_shaders,
           seconds() - start, atomic_load(&blobs_seen));
    uint32_t all = n_pipelines + n_computes;
    if (first > all) first = all;
    first_pipeline = first;
    last_pipeline = count == NONE || first + count > all ? all : first + count;
    uint32_t missing = 0;
    for (uint32_t i = first_pipeline; i < last_pipeline && !cache_check && !merge_out && !probe; i++)
        missing += i < n_pipelines ? !shaders[pipelines[i].vertex].code || (pipelines[i].fragment != NONE && !shaders[pipelines[i].fragment].code)
                                   : !shaders[computes[i - n_pipelines].shader].code;
    if (missing) printf("note: %u pipelines are left out: their shaders are not in the game's files\n", missing);
    if (shaders_only) { printf("DONE shaders only\n"); return 0; }

    VkApplicationInfo app = { .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO, .pApplicationName = "DetroitBecomeHuman", .pEngineName = "Quantic Dream Engine",
        .apiVersion = VK_API_VERSION_1_1 };
    bind_driver(driver_library);
    uint32_t available = 0;
    vkEnumerateInstanceExtensionProperties(NULL, &available, NULL);
    VkExtensionProperties *have = calloc(available + 1, sizeof *have);
    vkEnumerateInstanceExtensionProperties(NULL, &available, have);
    const char *wanted[] = { "VK_KHR_surface", "VK_EXT_metal_surface", "VK_KHR_get_physical_device_properties2", "VK_KHR_portability_enumeration" };
    const char *instance_extensions[4];
    uint32_t enabled = 0, portability = 0;
    for (unsigned w = 0; w < 4; w++)
        for (uint32_t i = 0; i < available; i++)
            if (!strcmp(have[i].extensionName, wanted[w])) { instance_extensions[enabled++] = wanted[w]; portability |= w == 3; }
    VkInstanceCreateInfo instance_info = { .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app,
        .flags = portability ? VK_INSTANCE_CREATE_ENUMERATE_PORTABILITY_BIT_KHR : 0, .enabledExtensionCount = enabled, .ppEnabledExtensionNames = instance_extensions };
    VkInstance instance;
    if (vkCreateInstance(&instance_info, NULL, &instance) != VK_SUCCESS) DIE("no Vulkan instance");
    bind_instance(instance);
    uint32_t device_count = 1;
    VkPhysicalDevice physical;
    vkEnumeratePhysicalDevices(instance, &device_count, &physical);
    if (!device_count) DIE("no Vulkan device");
    VkPhysicalDeviceProperties properties;
    vkGetPhysicalDeviceProperties(physical, &properties);
    VkPhysicalDeviceIDProperties ids = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ID_PROPERTIES };
    VkPhysicalDeviceProperties2 properties2 = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2, .pNext = &ids };
    vkGetPhysicalDeviceProperties2(physical, &properties2);
    memcpy(device_uuid, ids.deviceUUID, 16);
    printf("driver: %s, version 0x%x, device id", properties.deviceName, properties.driverVersion);
    for (int k = 0; k < 16; k++) printf(" %02x", device_uuid[k]);
    printf("\n");

    vkEnumerateDeviceExtensionProperties(physical, NULL, &available, NULL);
    have = calloc(available + 1, sizeof *have);
    vkEnumerateDeviceExtensionProperties(physical, NULL, &available, have);
    const char **device_extensions = calloc(n_extensions + 1, sizeof *device_extensions);
    enabled = 0;
    for (uint32_t w = 0; w < n_extensions; w++) {
        int found = 0;
        for (uint32_t i = 0; i < available; i++) found |= !strcmp(have[i].extensionName, extensions[w]);
        if (found) device_extensions[enabled++] = extensions[w];
        else printf("note: the driver does not offer %s, which the game enables\n", extensions[w]);
    }
    for (uint32_t i = 0; i < available; i++)
        if (!strcmp(have[i].extensionName, "VK_KHR_portability_subset")) device_extensions[enabled++] = "VK_KHR_portability_subset";
    VkPhysicalDeviceDescriptorIndexingFeatures indexing_features = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DESCRIPTOR_INDEXING_FEATURES };
    for (unsigned k = 0; k < 20; k++) (&indexing_features.shaderInputAttachmentArrayDynamicIndexing)[k] = indexing[k];
    VkPhysicalDeviceFeatures2 features2 = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2, .pNext = &indexing_features };
    for (unsigned k = 0; k < 55; k++) ((VkBool32 *)&features2.features)[k] = features[k];
    /* The list was recorded on one driver; another may offer less (the game then asks for less there too). */
    VkPhysicalDeviceDescriptorIndexingFeatures indexing_offered = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DESCRIPTOR_INDEXING_FEATURES };
    VkPhysicalDeviceFeatures2 offered = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2, .pNext = &indexing_offered };
    vkGetPhysicalDeviceFeatures2(physical, &offered);
    unsigned dropped = 0;
    for (unsigned k = 0; k < 55; k++)
        if (((VkBool32 *)&features2.features)[k] && !((VkBool32 *)&offered.features)[k]) { ((VkBool32 *)&features2.features)[k] = VK_FALSE; dropped++; }
    for (unsigned k = 0; k < 20; k++)
        if ((&indexing_features.shaderInputAttachmentArrayDynamicIndexing)[k] && !(&indexing_offered.shaderInputAttachmentArrayDynamicIndexing)[k]) {
            (&indexing_features.shaderInputAttachmentArrayDynamicIndexing)[k] = VK_FALSE;
            dropped++;
        }
    if (dropped) printf("note: %u device features the game enabled on the recording's driver are not offered by this one; left off\n", dropped);
    float priority = 1;
    VkDeviceQueueCreateInfo queue = { .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueCount = 1, .pQueuePriorities = &priority };
    VkDeviceCreateInfo device_info = { .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .pNext = &features2, .queueCreateInfoCount = 1, .pQueueCreateInfos = &queue,
        .enabledExtensionCount = enabled, .ppEnabledExtensionNames = device_extensions };
    VkResult r = vkCreateDevice(physical, &device_info, NULL, &device);
    if (r != VK_SUCCESS) DIE("no Vulkan device with the game's features (%d)", (int)r);
    if (probe) { printf("DONE probe\n"); return 0; }
    if (merge_out) {
        DIR *folder = opendir(merge_folder);
        if (!folder) DIE("no folder %s", merge_folder);
        uint32_t n = 0, skipped_parts = 0;
        VkPipelineCacheCreateInfo empty = { .sType = VK_STRUCTURE_TYPE_PIPELINE_CACHE_CREATE_INFO };
        VkPipelineCache all = VK_NULL_HANDLE;
        vkCreatePipelineCache(device, &empty, NULL, &all);
        for (struct dirent *item; (item = readdir(folder));) {
            size_t length = strlen(item->d_name);
            if (length < 6 || strcmp(item->d_name + length - 5, ".part")) continue;
            char path[4096];
            snprintf(path, sizeof path, "%s/%s", merge_folder, item->d_name);
            size_t size = 0;
            errno = 0;
            unsigned char *file = read_whole(path, &size);
            /* A part that cannot be read, is not the game's or is refused is left out (the game makes those
             * pipelines itself); the join goes on. Joined one at a time, so only one part's data is held at once. */
            const char *why = NULL;
            VkPipelineCache one = VK_NULL_HANDLE;
            if (!file) why = errno ? strerror(errno) : "it cannot be read";
            else if (size < 284 + 32 || memcmp(file, "HCDQ", 4)) why = "not a cache file of the game";
            else {
                VkPipelineCacheCreateInfo info = { .sType = VK_STRUCTURE_TYPE_PIPELINE_CACHE_CREATE_INFO, .initialDataSize = size - 284, .pInitialData = file + 284 };
                if (vkCreatePipelineCache(device, &info, NULL, &one) != VK_SUCCESS) { why = "the driver did not take it"; one = VK_NULL_HANDLE; }
                else {
                    size_t taken = 0;
                    vkGetPipelineCacheData(device, one, &taken, NULL);
                    if (taken < 64 && size - 284 > 64) why = "the driver read nothing from it (made by another driver build?)";
                    else if (vkMergePipelineCaches(device, all, 1, &one) != VK_SUCCESS) why = "the driver refused to join it";
                }
            }
            free(file);
            if (one != VK_NULL_HANDLE) vkDestroyPipelineCache(device, one, NULL);
            if (why) { printf("note: %s left out of the cache file: %s\n", item->d_name, why); skipped_parts++; }
            else n++;
        }
        closedir(folder);
        if (!n) DIE("no usable .part files in %s", merge_folder);
        size_t size = 0;
        vkGetPipelineCacheData(device, all, &size, NULL);
        void *data = malloc(size ? size : 1);
        if (vkGetPipelineCacheData(device, all, &size, data) != VK_SUCCESS) DIE("cache data refused");
        write_game_cache(merge_out, &properties, data, size, 1);
        vkDestroyPipelineCache(device, all, NULL);
        vkDestroyDevice(device, NULL);
        vkDestroyInstance(instance, NULL);
        printf("DONE merge of %u parts%s\n", n, skipped_parts ? " (some left out, see the notes)" : "");
        return 0;
    }
    if (cache_check) {
        size_t size = 0;
        unsigned char *file = read_whole(cache_check, &size);
        if (!file || size < 284 + 32 || memcmp(file, "HCDQ", 4)) DIE("%s is not a cache file of the game", cache_check);
        uint32_t version, driver_version;
        memcpy(&version, file + 4, 4);
        memcpy(&driver_version, file + 8, 4);
        printf("game header: version %u, driver version 0x%x (this driver 0x%x), GPU \"%.255s\" (this driver \"%s\"), 16 bytes:", version, driver_version,
               properties.driverVersion, (const char *)file + 12, properties.deviceName);
        for (int k = 0; k < 16; k++) printf(" %02x", file[268 + k]);
        VkPipelineCacheCreateInfo info = { .sType = VK_STRUCTURE_TYPE_PIPELINE_CACHE_CREATE_INFO, .initialDataSize = size - 284, .pInitialData = file + 284 };
        VkPipelineCache cache = VK_NULL_HANDLE;
        VkResult made = vkCreatePipelineCache(device, &info, NULL, &cache);
        size_t back = 0;
        vkGetPipelineCacheData(device, cache, &back, NULL);
        printf("\ndriver data: %zu bytes given, r=%d, %zu bytes reported back (%s)\n", size - 284, (int)made, back,
               back == size - 284 ? "the same: the file is header + driver data, nothing else" : back ? "different" : "the driver did not take it");
        vkDestroyPipelineCache(device, cache, NULL);
        vkDestroyDevice(device, NULL);
        vkDestroyInstance(instance, NULL);
        printf("DONE check\n");
        return 0;
    }

    for (uint32_t i = 0; i < n_sets; i++) {
        VkDescriptorSetLayoutBinding *bindings = calloc(sets[i].count + 1, sizeof *bindings);
        VkDescriptorBindingFlags *flags = calloc(sets[i].count + 1, sizeof *flags);
        int any = 0;
        for (uint32_t k = 0; k < sets[i].count; k++) {
            const uint32_t *b = sets[i].binding[k];
            bindings[k] = (VkDescriptorSetLayoutBinding){ b[0], (VkDescriptorType)b[1], b[2], b[3], NULL };
            flags[k] = b[4];
            any |= b[4] != 0;
        }
        VkDescriptorSetLayoutBindingFlagsCreateInfo flags_info = { .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_BINDING_FLAGS_CREATE_INFO,
            .bindingCount = sets[i].count, .pBindingFlags = flags };
        VkDescriptorSetLayoutCreateInfo info = { .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, .pNext = any || sets[i].flags ? &flags_info : NULL,
            .flags = sets[i].flags, .bindingCount = sets[i].count, .pBindings = bindings };
        if (vkCreateDescriptorSetLayout(device, &info, NULL, &sets[i].handle) != VK_SUCCESS) DIE("set layout %u refused", i);
        free(bindings);
        free(flags);
    }
    for (uint32_t i = 0; i < n_layouts; i++) {
        VkDescriptorSetLayout handles[16];
        for (uint32_t k = 0; k < layouts[i].count && k < 16; k++) handles[k] = sets[layouts[i].sets[k]].handle;
        VkPipelineLayoutCreateInfo info = { .sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO, .setLayoutCount = layouts[i].count, .pSetLayouts = handles };
        if (vkCreatePipelineLayout(device, &info, NULL, &layouts[i].handle) != VK_SUCCESS) DIE("pipeline layout %u refused", i);
    }
    for (uint32_t i = 0; i < n_passes; i++) {
        VkAttachmentDescription attachments[16];
        VkAttachmentReference colors[8], depth = { passes[i].depth[1], (VkImageLayout)passes[i].depth[2] };
        for (uint32_t k = 0; k < passes[i].attachments && k < 16; k++) {
            const int32_t *a = passes[i].attachment[k];
            attachments[k] = (VkAttachmentDescription){ (VkAttachmentDescriptionFlags)a[0], (VkFormat)a[1], (VkSampleCountFlagBits)a[2], (VkAttachmentLoadOp)a[3],
                (VkAttachmentStoreOp)a[4], (VkAttachmentLoadOp)a[5], (VkAttachmentStoreOp)a[6], (VkImageLayout)a[7], (VkImageLayout)a[8] };
        }
        for (uint32_t k = 0; k < passes[i].colors && k < 8; k++) colors[k] = (VkAttachmentReference){ passes[i].color[k][0], (VkImageLayout)passes[i].color[k][1] };
        VkSubpassDescription subpass = { .pipelineBindPoint = VK_PIPELINE_BIND_POINT_GRAPHICS, .colorAttachmentCount = passes[i].colors, .pColorAttachments = colors,
            .pDepthStencilAttachment = passes[i].depth[0] ? &depth : NULL };
        VkRenderPassCreateInfo info = { .sType = VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO, .attachmentCount = passes[i].attachments, .pAttachments = attachments,
            .subpassCount = 1, .pSubpasses = &subpass };
        if (vkCreateRenderPass(device, &info, NULL, &passes[i].handle) != VK_SUCCESS) DIE("render pass %u refused", i);
    }

    VkPipelineCacheCreateInfo cache_info = { .sType = VK_STRUCTURE_TYPE_PIPELINE_CACHE_CREATE_INFO };
    VkPipelineCache first_cache = VK_NULL_HANDLE;
    if (like_game) {
        vkCreatePipelineCache(device, &cache_info, NULL, &first_cache);
        for (unsigned t = 0; t < threads; t++) vkCreatePipelineCache(device, &cache_info, NULL, &thread_cache[t]);
    }
    uint32_t total = last_pipeline - first_pipeline;
    atomic_store(&next_pipeline, first_pipeline);
    double begin = seconds();
    pthread_t thread[64];
    for (unsigned t = 0; t < threads; t++) pthread_create(&thread[t], NULL, pipeline_worker, NULL);
    for (uint32_t shown = NONE; atomic_load(&done) < total;) {
        usleep(500000);
        uint32_t now = atomic_load(&done);
        if (now != shown) printf("progress %u %u %u\n", shown = now, total, atomic_load(&failed));
    }
    for (unsigned t = 0; t < threads; t++) pthread_join(thread[t], NULL);
    double took = seconds() - begin;
    if (like_game) {
        double at = seconds();
        VkResult merged = vkMergePipelineCaches(device, first_cache, threads, thread_cache);
        printf("merge of %u caches: r=%d, %.3f s\n", threads, (int)merged, seconds() - at);
        size_t size = 0;
        at = seconds();
        VkResult asked = vkGetPipelineCacheData(device, first_cache, &size, NULL);
        printf("size question: r=%d, %zu bytes, %.3f s\n", (int)asked, size, seconds() - at);
        void *data = malloc(size ? size : 1);
        size_t got = size;
        at = seconds();
        VkResult fetched = vkGetPipelineCacheData(device, first_cache, &got, data);
        printf("whole cache: r=%d, %zu bytes, %.3f s\n", (int)fetched, got, seconds() - at);
        at = seconds();
        if (cache_out) write_game_cache(cache_out, &properties, data, got, 0);
        for (int k = 0; k < 1000 && !cache_out; k++) vkGetPipelineCacheData(device, first_cache, &size, NULL);
        if (!cache_out) printf("1000 more size questions: %.3f ms each\n", (seconds() - at));
        /* what the game does next: a cache made from that data, and pipelines created with it */
        VkPipelineCacheCreateInfo again = { .sType = VK_STRUCTURE_TYPE_PIPELINE_CACHE_CREATE_INFO, .initialDataSize = got, .pInitialData = data };
        VkPipelineCache loaded = VK_NULL_HANDLE;
        at = seconds();
        VkResult made = vkCreatePipelineCache(device, &again, NULL, &loaded);
        size_t reloaded = 0;
        vkGetPipelineCacheData(device, loaded, &reloaded, NULL);
        printf("a new cache from that data: r=%d, %.3f s, its size %zu bytes\n", (int)made, seconds() - at, reloaded);
        free(data);
        /* a later start of the game: pipelines created with the cache it saved (the driver has to rebuild each from
         * what the cache holds) */
        uint32_t again_count = cache_out ? 0 : total < 6000 ? total : 6000, failed_before = atomic_load(&failed);
        reloaded_cache = loaded;
        last_pipeline = first_pipeline + again_count;
        atomic_store(&next_pipeline, first_pipeline);
        atomic_store(&done, 0);
        at = seconds();
        for (unsigned t = 0; t < threads; t++) pthread_create(&thread[t], NULL, pipeline_worker, NULL);
        for (unsigned t = 0; t < threads; t++) pthread_join(thread[t], NULL);
        printf("%u pipelines created again with the reloaded cache: %.2f s, %u refused\n", again_count, seconds() - at, atomic_load(&failed) - failed_before);
        reloaded_cache = VK_NULL_HANDLE;
    }
    for (uint32_t i = 0; i < n_passes; i++) vkDestroyRenderPass(device, passes[i].handle, NULL);
    for (uint32_t i = 0; i < n_layouts; i++) vkDestroyPipelineLayout(device, layouts[i].handle, NULL);
    for (uint32_t i = 0; i < n_sets; i++) vkDestroyDescriptorSetLayout(device, sets[i].handle, NULL);
    vkDestroyDevice(device, NULL);
    vkDestroyInstance(instance, NULL);
    printf("DONE %u pipelines in %.1f s on %u threads, %u refused by the driver\n", total, took, threads, atomic_load(&failed));
    return 0;
}
