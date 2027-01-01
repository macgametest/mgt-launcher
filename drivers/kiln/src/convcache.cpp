// Kiln: the cache of converted shaders (IDM_SHADER_CACHE=<folder>; MGT Launcher gives the game's shared cache folder).
// A new Kiln goes on with what older ones converted: only a shader that comes out different is converted again.
//
// A conversion is saved under the SHA-256 of what decides it: the converter's id, Kiln's switches, the whole input (SPIR-V,
// entry, stage, the layout's bindings, specialization values, ray tracing, first stage), and the number of each feature
// below that was raised and that the shader has. Nothing from the Mac, so a macOS update keeps it.
//
// The converter's id (KILN_CONVERTER_ID: drivers/kiln/CONVERTER_ID, given by build.sh) is not the driver's version. It
// changes only when any shader may come out different. A change that concerns shaders with one of the features raises that
// feature's number instead. build.sh stops when the converter's files changed and nobody decided which; the way to
// decide is tools/compare-converter.sh, which converts the same shaders with the old and the new converter.
//
// A file is written whole under a temporary name and then renamed, and read back only when its header, sizes and check sum
// agree: a damaged or foreign file is converted again (and written over). Failed conversions are not saved. IDM_MSL_DUMP
// (debugging) leaves the cache out, so every shader is converted and dumped.
#include "conv.h"
#include <CommonCrypto/CommonDigest.h>
#include <atomic>
#include <cerrno>
#include <cstddef>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <pthread.h>
#include <sys/stat.h>
#include <unistd.h>
#include <vector>
#ifndef KILN_CONVERTER_ID
#define KILN_CONVERTER_ID "dev"
#endif
uint32_t idm_convert_switches();                             // convert.cpp
int idm_convert_run(const IdmConvIn *in, IdmConvOut *o);

// ---- the features ----
// What a shader's SPIR-V says about it: read in one pass over its instructions
struct Has { bool ray_query, atomic64, float64, per_vertex, frag_size, image_write, sampler, buffer; };
static Has has(const IdmConvIn *in) {
    Has h = {};
    for (size_t i = 5; i < in->words;) {
        const uint32_t *w = in->spirv + i;
        uint32_t n = w[0] >> 16, op = w[0] & 0xffff;
        if (!n || i + n > in->words) break;
        switch (op) {
        case 17:   // OpCapability: Float64, Int64Atomics, RayQueryKHR
            if (n >= 2) { h.float64 |= w[1] == 10; h.atomic64 |= w[1] == 12; h.ray_query |= w[1] == 4472; }
            break;
        case 26: case 27: h.sampler = true; break;                                  // OpTypeSampler, OpTypeSampledImage
        case 59: if (n >= 4) h.buffer |= w[3] == 12; break;                         // OpVariable: StorageBuffer
        case 71:   // OpDecorate: BufferBlock, PerVertexKHR, the built-ins FragSizeEXT and FragInvocationCountEXT
            if (n >= 3) { h.buffer |= w[2] == 3; h.per_vertex |= w[2] == 5285; }
            if (n >= 4) h.frag_size |= w[2] == 11 && (w[3] == 5292 || w[3] == 5293);
            break;
        case 99: h.image_write = true; break;                                       // OpImageWrite
        }
        i += n;
    }
    return h;
}
enum { VERT, FRAG, COMP, TASK, MESH };   // IdmConvIn.stage (convert.cpp)
struct Feature { const char *name; uint32_t number; bool (*in)(const IdmConvIn *, const Has &, uint32_t switches); };
// number: 0 as MGT Kiln 1.83 converts it, which adds nothing to a key. Raise it (never lower it) with a change that makes
// shaders with the feature, and no others, come out different. A new feature starts at 0 only when shaders with it come
// out as they did; else at 1.
static const Feature features[] = {
    {"vertex shaders", 0, [](const IdmConvIn *in, const Has &, uint32_t) { return in->stage == VERT; }},
    {"mesh shaders", 0, [](const IdmConvIn *in, const Has &, uint32_t) { return in->stage == TASK || in->stage == MESH; }},
    {"ray tracing stages", 0, [](const IdmConvIn *in, const Has &, uint32_t) { return in->rt != 0; }},
    {"ray queries", 0, [](const IdmConvIn *, const Has &h, uint32_t) { return h.ray_query; }},
    {"corner values", 0, [](const IdmConvIn *in, const Has &h, uint32_t) { return in->stage == FRAG && h.per_vertex; }},
    {"fragment size", 0, [](const IdmConvIn *in, const Has &h, uint32_t) { return in->stage == FRAG && h.frag_size; }},
    {"write guards", 0, [](const IdmConvIn *in, const Has &h, uint32_t s) { return (s & 1) && !in->rt && h.buffer; }},
    {"picture write fences", 0, [](const IdmConvIn *, const Has &h, uint32_t s) { return !(s & 2) && h.image_write; }},
    {"min/max samplers", 0, [](const IdmConvIn *in, const Has &h, uint32_t s) { return (s & 4) && !in->rt && h.sampler; }},
    {"64-bit atomics", 0, [](const IdmConvIn *, const Has &h, uint32_t) { return h.atomic64; }},
    {"doubles", 0, [](const IdmConvIn *, const Has &h, uint32_t) { return h.float64; }},
};
// IDM_CONV_RAISE=<a feature's name> (the test's): its number one higher in this run
static uint32_t number_of(const Feature &f) {
    static const char *raise = getenv("IDM_CONV_RAISE");
    return f.number + (raise && !strcmp(raise, f.name));
}

// ---- the files ----
static std::atomic<uint64_t> cc_hits{0}, cc_saved{0}, cc_bad{0};
extern "C" void idm_convert_cache_stats(uint64_t out[3]) { out[0] = cc_hits; out[1] = cc_saved; out[2] = cc_bad; }

static const char *cc_dir() {
    static const char *dir; static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, [] {
        const char *d = getenv("IDM_SHADER_CACHE"), *dump = getenv("IDM_MSL_DUMP");
        if (dump && *dump) return;
        if (!d || !*d) return;
        if (mkdir(d, 0755) && errno != EEXIST) return;   // (its parent is the launcher's: there already)
        dir = strdup(d);
    });
    return dir;
}
// the cache folder (nullptr: none), for shader.m's log line
extern "C" const char *idm_convert_cache_dir(void) { return cc_dir(); }
// A file holds IdmConvOut as it is in memory. It may grow, at its end only: a field that an older file does not have reads
// 0, one that a newer file has more is passed over. 1.83's size is the least a file has.
#define CC_OUT_LEAST 936
static_assert(sizeof(IdmConvOut) >= CC_OUT_LEAST && offsetof(IdmConvOut, guard_left) == 928 && offsetof(IdmConvOut, nkonst) == 900 && sizeof(IdmConvField) == 12,
              "IdmConvOut grows at its end only, or no older file can be read (convcache.cpp)");
struct CcHead { char magic[8]; uint8_t key[32]; uint32_t out_size, nfield; uint64_t msl_len, check; };
static uint64_t cc_sum(const void *p, size_t n, uint64_t h = 1469598103934665603ull) {
    for (size_t i = 0; i < n; i++) h = (h ^ ((const uint8_t *)p)[i]) * 1099511628211ull;
    return h;
}
static void cc_key(const IdmConvIn *in, uint8_t key[32]) {
    CC_SHA256_CTX c; CC_SHA256_Init(&c);
    auto add = [&](const void *p, size_t n) { CC_SHA256_Update(&c, p, (CC_LONG)n); };
    add(KILN_CONVERTER_ID, sizeof KILN_CONVERTER_ID);
    uint32_t g = idm_convert_switches(), n32;
    add(&g, sizeof g);
    uint64_t words = in->words; add(&words, sizeof words); add(in->spirv, in->words * 4);
    add(&in->hash, sizeof in->hash);
    add(in->entry, strlen(in->entry) + 1);
    int32_t ints[3] = {in->stage, in->rt, in->first}; add(ints, sizeof ints);
    n32 = in->nbind; add(&n32, 4); if (in->nbind) add(in->bind, sizeof *in->bind * in->nbind);
    n32 = in->nspec; add(&n32, 4); if (in->nspec) add(in->spec, sizeof *in->spec * in->nspec);
    Has h = has(in);
    for (const Feature &f : features)   // (by name: their order may change)
        if (uint32_t no = number_of(f); no && f.in(in, h, g)) { add(f.name, strlen(f.name) + 1); add(&no, sizeof no); }
    CC_SHA256_Final(key, &c);
}
static void cc_path(const char *dir, const uint8_t key[32], char *p, size_t n) {
    int at = snprintf(p, n, "%s/", dir);
    for (int i = 0; i < 32 && at + 3 < (int)n; i++) at += snprintf(p + at, n - at, "%02x", key[i]);
    snprintf(p + at, n - at, ".kc");
}
static bool cc_load(const char *dir, const uint8_t key[32], IdmConvOut *o) {
    char path[1200]; cc_path(dir, key, path, sizeof path);
    int fd = open(path, O_RDONLY);
    if (fd < 0) return false;
    struct stat st; std::vector<uint8_t> b;
    bool ok = !fstat(fd, &st) && st.st_size >= (off_t)sizeof(CcHead) && st.st_size < (64 << 20);
    if (ok) { b.resize(st.st_size); ok = read(fd, b.data(), b.size()) == (ssize_t)b.size(); }
    close(fd);
    CcHead h;
    if (ok) { memcpy(&h, b.data(), sizeof h); ok = !memcmp(h.magic, "KILNCV01", 8) && !memcmp(h.key, key, 32) && h.out_size >= CC_OUT_LEAST && h.out_size <= 65536; }
    size_t body = ok ? (size_t)h.out_size + (size_t)h.nfield * sizeof(IdmConvField) + h.msl_len : 0;
    ok = ok && h.nfield < (1u << 20) && h.msl_len < (64u << 20) && sizeof h + body == b.size() && cc_sum(b.data() + sizeof h, body) == h.check;
    if (!ok) { cc_bad++; return false; }
    const uint8_t *q = b.data() + sizeof h;
    memset(o, 0, sizeof *o);
    memcpy(o, q, h.out_size < sizeof *o ? h.out_size : sizeof *o); q += h.out_size;
    o->error = nullptr;
    o->nfield = h.nfield;
    o->field = (IdmConvField *)malloc(sizeof(IdmConvField) * (h.nfield ? h.nfield : 1));
    if (h.nfield) memcpy(o->field, q, sizeof(IdmConvField) * h.nfield);
    q += sizeof(IdmConvField) * h.nfield;
    o->msl = (char *)malloc(h.msl_len + 1);
    memcpy(o->msl, q, h.msl_len); o->msl[h.msl_len] = 0;
    cc_hits++;
    return true;
}
static void cc_save(const char *dir, const uint8_t key[32], const IdmConvOut *o) {
    CcHead h = {};
    memcpy(h.magic, "KILNCV01", 8); memcpy(h.key, key, 32);
    h.out_size = sizeof *o; h.nfield = o->nfield; h.msl_len = strlen(o->msl);
    IdmConvOut plain = *o; plain.msl = nullptr; plain.error = nullptr; plain.field = nullptr;   // (no pointers on disk)
    std::vector<uint8_t> b(sizeof h);
    auto put = [&](const void *p, size_t n) { b.insert(b.end(), (const uint8_t *)p, (const uint8_t *)p + n); };
    put(&plain, sizeof plain);
    if (o->nfield) put(o->field, sizeof(IdmConvField) * o->nfield);
    put(o->msl, h.msl_len);
    h.check = cc_sum(b.data() + sizeof h, b.size() - sizeof h);
    memcpy(b.data(), &h, sizeof h);
    char path[1200], tmp[1300]; cc_path(dir, key, path, sizeof path);
    snprintf(tmp, sizeof tmp, "%s.%d.%llx.tmp", path, (int)getpid(), (unsigned long long)(uintptr_t)pthread_self());
    int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) return;
    bool ok = write(fd, b.data(), b.size()) == (ssize_t)b.size();
    ok = !close(fd) && ok;
    if (ok && !rename(tmp, path)) cc_saved++;
    else unlink(tmp);
}

extern "C" int idm_convert(const IdmConvIn *in, IdmConvOut *o) {
    const char *dir = cc_dir();
    uint8_t key[32];
    if (dir) { cc_key(in, key); if (cc_load(dir, key, o)) return 0; }
    int r = idm_convert_run(in, o);
    if (!r && dir && o->msl) cc_save(dir, key, o);
    return r;
}
