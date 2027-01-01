// Shader stages to Metal functions (convert.cpp makes the Metal source, macOS compiles it).
//
// A stage is converted once per process for each SPIR-V, entry point, specialization and pipeline layout (the layout
// sizes runtime arrays). macOS keeps what it compiled from source, so a second start of the game finds its functions
// compiled; only the SPIRV-Cross step runs again.
#import <Metal/Metal.h>
#include <pthread.h>
#include <stdatomic.h>
#include <sys/stat.h>
#include <compression.h>
#include "idm.h"
#include "conv.h"

typedef struct Variant {
    struct Variant *next; uint64_t key; RnShaderInfo info; void *fn; IdmMeshStage ms;
    // a vertex stage's Metal source (LZFSE) and function constants, for its checked form (vchk.m)
    uint8_t *src_z; uint32_t src_zlen, src_len; IdmKonst *konst; uint32_t nkonst;
} Variant;
#define NBUCKET 4096
static Variant *bucket[NBUCKET];
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
static _Atomic uint64_t n_conv, n_fail, ns_conv, ns_compile;
void idm_shader_stats(uint64_t out[4]) { out[0] = n_conv; out[1] = n_fail; out[2] = ns_conv; out[3] = ns_compile; }
// IDM_MATH (debugging, unset = Metal's default, fast math): how the game's shaders are compiled. Fast math lets Metal
// assume no NaN or infinity, so a shader's own guards against them (isnan, a max or clamp meant to catch a NaN) may be
// dropped; Vulkan drivers keep them. 0 = safe (IEEE arithmetic, precise functions), 1 = relaxed (fast, but NaN and
// infinity kept), 2 = fast. For the game's shaders, their checked vertex forms and ray tracing programs.
static int math_v = -1;   // IDM_MATH as read
void idm_math_mode(void *opts) {
    static int v = -2;
    if (v == -2) {
        // (After DOOM The Dark Ages Recomp's tools/shaders.py, MIT): IDM_MATH=3 is safe arithmetic (NaN and
        // infinity kept, nothing contracted or reordered) with fast functions. Unset stays Metal's fast math: safe
        // arithmetic was the default in an early Metal 4 build, where the shader-side parts together cost frame rate.
        const char *e = getenv("IDM_MATH"); v = e && *e >= '0' && *e <= '3' ? *e - '0' : -1;
        IDM_LOG("math: the game's shaders compiled with %s math%s\n", v == 0 ? "safe" : v == 1 ? "relaxed" : v == 3 ? "safe arithmetic and fast functions" : "fast",
                v >= 0 ? " (IDM_MATH)" : " (Metal's default; IDM_MATH=3: safe arithmetic with fast functions)");
        math_v = v;
    }
    if (v < 0) return;
    MTLCompileOptions *o = (__bridge MTLCompileOptions *)opts;
    o.mathMode = v == 0 || v == 3 ? MTLMathModeSafe : v == 1 ? MTLMathModeRelaxed : MTLMathModeFast;
    if (v == 0) o.mathFloatingPointFunctions = MTLMathFloatingPointFunctionsPrecise;
    if (v == 3) o.mathFloatingPointFunctions = MTLMathFloatingPointFunctionsFast;
}
// ---------------- Kiln's guards in a shader's source (guardmsl.c) ----------------
// Off unless asked for (on by default in an early build: with the math mode they cost frame rate in DOOM: The Dark Ages).
// IDM_LOOP_CAP=<n> (8192 is the recomp's): the cap of loops whose end depends on data. IDM_INDEX_GUARD=1: subscripts
// guarded. With safe math (IDM_MATH=0 or 3) SPIRV-Cross's exact-arithmetic helpers are inlined (IDM_EXACT_INLINE=0:
// left). A source that only fails to compile with the guards is compiled without them, and said.
char *idm_guard_loops(const char *msl, uint32_t cap, uint32_t *n);
char *idm_guard_index(const char *msl, uint32_t *n);
char *idm_inline_exact(const char *msl, uint32_t *n);
static _Atomic uint64_t g_loops, g_loop_shaders, g_idx, g_idx_shaders, g_exact, g_dropped;
static _Atomic uint32_t n_minmax_left;   // shaders compiled without the min/max pass
uint32_t idm_minmax_left(void) { return n_minmax_left; }
void idm_guard_shaders(uint64_t out[4]) { out[0] = g_loops; out[1] = g_loop_shaders; out[2] = g_idx; out[3] = g_idx_shaders; }
// msl with the guards (a new source, or NULL when none applies)
static char *guard_source(const char *msl, uint64_t hash) {
    static int cap = -1, index = -1, exact = -1;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *e = getenv("IDM_LOOP_CAP"); cap = e && *e ? MAX(atoi(e), 0) : 0;
        e = getenv("IDM_INDEX_GUARD"); index = e && !strcmp(e, "1");
        e = getenv("IDM_EXACT_INLINE"); exact = !(e && !strcmp(e, "0"));
        IDM_LOG("shader guards: loops whose end depends on data %s%.0d%s, subscripts %s (IDM_LOOP_CAP=8192, IDM_INDEX_GUARD=1 for them)\n",
                cap ? "capped at " : "not capped", cap, "", index ? "guarded" : "as they are");
    });
    char *cur = NULL; uint32_t n = 0;
    char *c = idm_guard_loops(msl, (uint32_t)cap, &n);
    if (c) { cur = c; g_loops += n; g_loop_shaders++; }
    if (index) {
        c = idm_guard_index(cur ?: msl, &n);
        if (c) { free(cur); cur = c; g_idx += n; g_idx_shaders++; }
    }
    if (exact && (math_v == 0 || math_v == 3)) {
        c = idm_inline_exact(cur ?: msl, &n);
        if (c) { free(cur); cur = c; g_exact += n; IDM_ONCE(1, "shader %016llx: %u exact-arithmetic helpers inlined (safe math; said once)\n", (unsigned long long)hash, n); }
    }
    return cur;
}
// IDM_LOG=1: every shader that fails, whole (the log keeps the first 40 of each kind, cut short):
// <MGT_LOGS>/kiln/failed/<hash>-<entry>-<stage>.txt (the error) and .metal (the source, when it got that far)
static void save_failed(uint64_t hash, const char *entry, int stage, const char *error, const char *msl) {
    const char *logs = getenv("MGT_LOGS");
    if (!idm_detail || !logs || !*logs) return;
    char d[1024], p[1200]; snprintf(d, sizeof d, "%s/kiln/failed", logs); mkdir(d, 0755);
    snprintf(p, sizeof p, "%s/%016llx-%.40s-%d.txt", d, (unsigned long long)hash, entry, stage);
    FILE *f = fopen(p, "w"); if (f) { fputs(error ? error : "?", f); fputc('\n', f); fclose(f); }
    if (!msl) return;
    snprintf(p, sizeof p, "%s/%016llx-%.40s-%d.metal", d, (unsigned long long)hash, entry, stage);
    f = fopen(p, "w"); if (f) { fputs(msl, f); fclose(f); }
}
// a shader that did not convert: its SPIR-V too, as .spv beside the error (for offline tests; stays on this Mac)
void idm_save_failed_spirv(uint64_t hash, const char *entry, int stage, const char *error, const uint32_t *spirv, size_t words) {
    save_failed(hash, entry, stage, error, NULL);
    const char *logs = getenv("MGT_LOGS");
    if (!idm_detail || !logs || !*logs || !spirv) return;
    char p[1200]; snprintf(p, sizeof p, "%s/kiln/failed/%016llx-%.40s-%d.spv", logs, (unsigned long long)hash, entry, stage);
    FILE *f = fopen(p, "wb"); if (f) { fwrite(spirv, 4, words, f); fclose(f); }
}
static _Atomic uint64_t n_guard_shaders, n_guarded, n_guard_left;
void idm_guard_stats(uint64_t out[3]) { out[0] = n_guard_shaders; out[1] = n_guarded; out[2] = n_guard_left; }

// IDM_FRAG_CLAMP=1 (debugging, off by default): every float colour output of a fragment shader is held within
// +-65504 before it is returned. Apple's GPU rounds a value past a 16-bit float target's largest to infinity; an
// infinity in an HDR target spreads through bloom and the upscaler's history. Returns a new source, or NULL.
static char *frag_clamp(const char *msl, uint32_t *nclamped) {
    const char *fr = strstr(msl, "\nfragment ");
    if (!fr) return NULL;
    // the output struct: "fragment <name>_out <name>(": its members with [[color(n)]] of a float or half type
    const char *t = fr + 10; const char *te = strchr(t, ' ');
    if (!te || te - t > 200) return NULL;
    char sname[256]; snprintf(sname, sizeof sname, "struct %.*s\n{\n", (int)(te - t), t);
    const char *st = strstr(msl, sname);
    if (!st) return NULL;
    const char *se = strstr(st, "};");
    char clampc[4096]; size_t cl = 0; *nclamped = 0;
    for (const char *l = st + strlen(sname); l && l < se; ) {
        const char *nl = strchr(l, '\n'); if (!nl) break;
        char line[512]; size_t ll = MIN((size_t)(nl - l), sizeof line - 1); memcpy(line, l, ll); line[ll] = 0;
        char ty[32], nm[128];
        if (strstr(line, "[[color(") && sscanf(line, " %31s %127[A-Za-z0-9_]", ty, nm) == 2 && (!strncmp(ty, "float", 5) || !strncmp(ty, "half", 4))) {
            bool h = ty[0] == 'h';
            int w = snprintf(clampc + cl, sizeof clampc - cl, "out.%s = clamp(out.%s, %s(-65504.0), %s(65504.0)); ", nm, nm, ty, ty);
            if (w > 0 && cl + w < sizeof clampc) { cl += w; (*nclamped)++; }
            (void)h;
        }
        l = nl + 1;
    }
    if (!cl) return NULL;
    // each "return out;" after the entry point's start (the entry point is last in SPIRV-Cross's source)
    size_t n = strlen(msl), cap = n + 1; uint32_t k = 0;
    for (const char *p = fr; (p = strstr(p, "return out;")); p++) k++;
    cap += k * (cl + 8);
    char *o = malloc(cap); size_t ol = (size_t)(fr - msl);
    memcpy(o, msl, ol);
    for (const char *p = fr;;) {
        const char *r = strstr(p, "return out;");
        if (!r) { strcpy(o + ol, p); break; }
        memcpy(o + ol, p, (size_t)(r - p)); ol += (size_t)(r - p);
        ol += (size_t)sprintf(o + ol, "{ %sreturn out; }", clampc);
        p = r + 11;
    }
    return o;
}
// IDM_PRECISE_MINMAX=1 (debugging, off by default): SPIRV-Cross writes Vulkan's FMin/FMax/FClamp as Metal's
// fast::min/max/clamp, whose result with a NaN operand is undefined. Windows GPUs give the other operand (IEEE minNum
// and maxNum, as D3D asks), and games scrub a NaN with max(x, 0); here those become precise::, which do the same.
// Returns a new source, or NULL when there is none.
static char *precise_minmax(const char *msl, uint32_t *n) {
    static const char *from[] = {"fast::min(", "fast::max(", "fast::clamp("}, *to[] = {"precise::min(", "precise::max(", "precise::clamp("};
    *n = 0;
    for (int i = 0; i < 3; i++) for (const char *p = msl; (p = strstr(p, from[i])); p++) (*n)++;
    if (!*n) return NULL;
    size_t len = strlen(msl); char *o = malloc(len + 3 * (size_t)*n + 1), *w = o;
    for (const char *p = msl; *p;) {
        int k = -1;
        if (p[0] == 'f' && p[1] == 'a') for (int i = 0; i < 3 && k < 0; i++) if (!strncmp(p, from[i], strlen(from[i]))) k = i;
        if (k >= 0) { size_t tl = strlen(to[k]); memcpy(w, to[k], tl); w += tl; p += strlen(from[k]); }
        else *w++ = *p++;
    }
    *w = 0;
    return o;
}
// IDM_MSL_LOAD=<folder> (debugging): a Metal source there named as IDM_MSL_DUMP names it (<hash>-<entry>-<stage>.metal)
// is compiled instead of the converted one; for checks written into one shader by hand. NULL: none.
static char *msl_load(uint64_t hash, const char *entry, int stage) {
    static const char *dir; static int init;
    if (!init) { dir = getenv("IDM_MSL_LOAD"); init = 1; if (dir && *dir) IDM_LOG("IDM_MSL_LOAD=%s: Metal sources there replace the converted ones\n", dir); }
    if (!dir || !*dir) return NULL;
    char p[1200]; snprintf(p, sizeof p, "%s/%016llx-%.40s-%d.metal", dir, (unsigned long long)hash, entry, stage);
    FILE *f = fopen(p, "rb"); if (!f) return NULL;
    fseek(f, 0, SEEK_END); long len = ftell(f); fseek(f, 0, SEEK_SET);
    char *s = len > 0 ? malloc((size_t)len + 1) : NULL;
    if (s && fread(s, 1, (size_t)len, f) == (size_t)len) s[len] = 0; else { free(s); s = NULL; }
    fclose(f);
    if (s) IDM_LOG("IDM_MSL_LOAD: shader %016llx (%s, stage %d) from %s\n", (unsigned long long)hash, entry, stage, p);
    return s;
}
static uint64_t fnv(uint64_t h, const void *p, size_t n) {
    const uint8_t *b = p;
    for (size_t i = 0; i < n; i++) { h ^= b[i]; h *= 0x100000001b3ull; }
    return h;
}

static RnShaderInfo *info_copy(const RnShaderInfo *s) {
    RnShaderInfo *c = malloc(sizeof *c);
    *c = *s;
    c->field = malloc(sizeof *c->field * (s->nfield ? s->nfield : 1));
    if (s->nfield) memcpy(c->field, s->field, sizeof *c->field * s->nfield);
    return c;
}
void idm_shader_info_free(RnShaderInfo *si) { if (si) { free(si->field); free(si); } }

// a pipeline layout's bindings and a stage's specialization values, as the conversion takes them (rtprog.m too)
uint32_t idm_layout_binds(const IdmPipelineLayout *layout, IdmConvBind *bind, uint32_t max) {
    uint32_t n = 0;
    for (uint32_t i = 0; layout && i < layout->nset; i++) {
        const RnSetLayout *l = layout->set[i];
        for (uint32_t b = 0; l && b < l->nbind && n < max; b++)
            bind[n++] = (IdmConvBind){i, l->bind[b].binding, l->bind[b].descriptorCount, l->bind[b].descriptorType};
    }
    return n;
}
uint32_t idm_spec_values(const VkSpecializationInfo *spec, IdmConvSpec *sp, uint32_t max) {
    uint32_t n = 0;
    for (uint32_t i = 0; spec && i < spec->mapEntryCount && n < max; i++) {
        const VkSpecializationMapEntry *m = &spec->pMapEntries[i];
        uint64_t v = 0;
        if (m->offset + m->size <= spec->dataSize && m->size <= 8) memcpy(&v, (const uint8_t *)spec->pData + m->offset, m->size);
        sp[n++] = (IdmConvSpec){m->constantID, (uint32_t)m->size, v};
    }
    return n;
}

RnShaderInfo *idm_shader_stage(IdmShader *s, const char *entry, int stage, const VkSpecializationInfo *spec,
                               const IdmPipelineLayout *layout, void **function) {
    return idm_mesh_stage(s, entry, stage, 0, spec, layout, function, NULL);
}
RnShaderInfo *idm_mesh_stage(IdmShader *s, const char *entry, int stage, int first, const VkSpecializationInfo *spec,
                             const IdmPipelineLayout *layout, void **function, IdmMeshStage *ms) {
    *function = NULL;
    if (!s || !s->spirv) return NULL;
    // the layout's bindings and the specialization values
    IdmConvBind bind[512]; uint32_t nbind = idm_layout_binds(layout, bind, 512);
    IdmConvSpec sp[64]; uint32_t nsp = idm_spec_values(spec, sp, 64);
    uint64_t key = fnv(s->hash, entry, strlen(entry));
    key = fnv(key, &stage, sizeof stage);
    if (first) key = fnv(key, &first, sizeof first);
    key = fnv(key, bind, sizeof *bind * nbind);
    key = fnv(key, sp, sizeof *sp * nsp);
    pthread_mutex_lock(&mu);
    Variant *v = bucket[key % NBUCKET];
    while (v && v->key != key) v = v->next;
    pthread_mutex_unlock(&mu);
    if (!v) {
        // convert (two threads may both do it the first time; one entry is kept)
        uint64_t t0 = rn_now();
        IdmConvIn in = {s->spirv, s->words, s->hash, entry, stage, bind, nbind, sp, nsp, 0, first};
        IdmConvOut out;
        if (idm_convert(&in, &out)) {
            n_fail++;
            IDM_ONCE(40, "shader %016llx (%s): not converted: %.400s\n", (unsigned long long)s->hash, entry, out.error ? out.error : "?");
            idm_save_failed_spirv(s->hash, entry, stage, out.error, s->spirv, s->words);
            idm_convert_free(&out);
            return NULL;
        }
        uint64_t t1 = rn_now();
        ns_conv += t1 - t0;
        { char *ld = msl_load(s->hash, entry, stage); if (ld) { free(out.msl); out.msl = ld; } }
        static int pminmax = -1;
        if (pminmax < 0) { const char *e = getenv("IDM_PRECISE_MINMAX"); pminmax = e && *e == '1'; if (pminmax) IDM_LOG("IDM_PRECISE_MINMAX=1: Vulkan's min, max and clamp as Metal's precise:: (a NaN operand gives the other)\n"); }
        if (pminmax && out.msl) {
            uint32_t np = 0; char *c = precise_minmax(out.msl, &np);
            if (c) { free(out.msl); out.msl = c; IDM_ONCE(3, "IDM_PRECISE_MINMAX: shader %016llx: %u call(s) made precise\n", (unsigned long long)s->hash, np); }
        }
        static int fclamp = -1;
        if (fclamp < 0) { const char *e = getenv("IDM_FRAG_CLAMP"); fclamp = e && *e == '1'; if (fclamp) IDM_LOG("IDM_FRAG_CLAMP=1: fragment colour outputs held within +-65504\n"); }
        if (fclamp && stage == RN_FRAG && out.msl) {
            uint32_t nc = 0; char *c = frag_clamp(out.msl, &nc);
            if (c) { free(out.msl); out.msl = c; IDM_ONCE(3, "IDM_FRAG_CLAMP: shader %016llx: %u colour output(s) held\n", (unsigned long long)s->hash, nc); }
        }
        char *plain = NULL;   // the source without the guards, kept until it has compiled with them
        if (out.msl) {
            { MTLCompileOptions *mo = [MTLCompileOptions new]; idm_math_mode((__bridge void *)mo); }   // (IDM_MATH read before the guards ask)
            char *c = guard_source(out.msl, s->hash);
            if (c) { plain = out.msl; out.msl = c; }
        }
        static const char *dump; static int dump_init, dump_compute_only;   // IDM_MSL_DUMP=<folder>: each Metal source there (debugging)
        if (!dump_init) {
            dump = getenv("IDM_MSL_DUMP");
            if ((!dump || !*dump) && idm_detail && getenv("MGT_LOGS")) {   // IDM_LOG=1: compute shaders into Logs/kiln/msl (once each)
                static char d[1024]; snprintf(d, sizeof d, "%s/kiln/msl", getenv("MGT_LOGS")); mkdir(d, 0755);
                dump = d; dump_compute_only = 1;
            }
            dump_init = 1;
        }
        if (dump && *dump && (!dump_compute_only || stage == RN_COMP)) {
            char p[1024]; snprintf(p, sizeof p, "%s/%016llx-%s-%d.metal", dump, (unsigned long long)s->hash, entry, stage);
            struct stat sb;
            if (!dump_compute_only || stat(p, &sb)) { FILE *f = fopen(p, "w"); if (f) { fputs(out.msl, f); fclose(f); } }
        }
        if (out.guarded) { n_guard_shaders++; n_guarded += out.guarded; }
        // IDM_LOG=1: a shader with guarded stores saved whole (SPIR-V and Metal source; the first 200) to
        // <MGT_LOGS>/kiln/guarded, so a shader whose stores are dropped can be read offline (stays on this Mac)
        if ((out.guarded || out.guard_left) && idm_detail && n_guard_shaders + n_guard_left <= 400) {
            const char *logs = getenv("MGT_LOGS");
            static _Atomic uint32_t n_saved;
            if (logs && *logs && atomic_fetch_add(&n_saved, 1) < 200) {
                char d[1024], fp[1200]; snprintf(d, sizeof d, "%s/kiln/guarded", logs); mkdir(d, 0755);
                snprintf(fp, sizeof fp, "%s/%016llx-%.40s-%d.spv", d, (unsigned long long)s->hash, entry, stage);
                FILE *f = fopen(fp, "wb"); if (f) { fwrite(s->spirv, 4, s->words, f); fclose(f); }
                snprintf(fp, sizeof fp, "%s/%016llx-%.40s-%d.metal", d, (unsigned long long)s->hash, entry, stage);
                f = fopen(fp, "w"); if (f) { fputs(out.msl, f); fclose(f); }
            }
        }
        n_guard_left += out.guard_left;
        if (out.guarded || out.guard_left)
            IDM_ONCE(10, "shader %016llx: %u store(s) into storage buffers guarded against their bound range, %u left as they are\n",
                     (unsigned long long)s->hash, out.guarded, out.guard_left);
        if (out.per_vertex) IDM_ONCE(5, "shader %016llx: %u input(s) read per corner of the triangle (Metal 4.0's vertex_value)\n", (unsigned long long)s->hash, out.per_vertex);
        if (out.frag_size) IDM_ONCE(20, "shader %016llx: the fragment size built-in reads 1x1 (no shading rate image)\n", (unsigned long long)s->hash);
        if (out.rq_fields) IDM_ONCE(10, "shader %016llx: %u ray query reading(s) of an instance's custom index or hit group offset taken from its user id\n", (unsigned long long)s->hash, out.rq_fields);
        if (out.widened) IDM_ONCE(20, "shader %016llx: %u array(s) declared smaller than their binding, sized from the layout\n", (unsigned long long)s->hash, out.widened);
        if (out.unparsed) IDM_ONCE(10, "shader %016llx: %u argument buffer members that are no resource (left 0)\n", (unsigned long long)s->hash, out.unparsed);
        id<MTLFunction> fn = nil;
        @autoreleasepool {
            MTLCompileOptions *o = [MTLCompileOptions new];
            // (a triangle's corner values, vertex_value: pervtx.cpp, came with 4.0)
            o.languageVersion = strstr(out.msl, "vertex_value<") ? MTLLanguageVersion4_0 : MTLLanguageVersion3_0;
            idm_math_mode((__bridge void *)o);
            NSError *err = nil;
            id<MTLLibrary> lib = [RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newLibraryWithSource:@(out.msl) options:o error:&err];
            // a struct stored whole into a coherent (volatile) buffer: Metal has no volatile struct assignment; the
            // source again without volatile (Indiana Jones and the Great Circle: one shader)
            if (!lib && err && strstr(err.localizedDescription.UTF8String ?: "", "volatile")) {
                NSString *nv = [@(out.msl) stringByReplacingOccurrencesOfString:@"volatile " withString:@""];
                NSError *e2 = nil;
                lib = [RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newLibraryWithSource:nv options:o error:&e2];
                if (lib) { err = nil; IDM_ONCE(10, "shader %016llx: compiled without volatile (a struct stored into a coherent buffer)\n", (unsigned long long)s->hash); }
            }
            if (!lib && plain) {   // Kiln's guards: a source that only compiles without them is used without them
                NSError *e2 = nil;
                lib = [RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newLibraryWithSource:@(plain) options:o error:&e2];
                if (!lib && e2 && strstr(e2.localizedDescription.UTF8String ?: "", "volatile"))
                    lib = [RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newLibraryWithSource:[@(plain) stringByReplacingOccurrencesOfString:@"volatile " withString:@""] options:o error:&e2];
                if (lib) {
                    g_dropped++;
                    IDM_ONCE(20, "shader %016llx (%s): compiled without the guards; with them: %.300s\n", (unsigned long long)s->hash, entry, err.localizedDescription.UTF8String ?: "?");
                    err = nil; free(out.msl); out.msl = plain; plain = NULL;
                }
            }
            if (!lib && out.minmax) {   // the min/max pass: a source that only compiles without it is converted again without it
                extern void idm_convert_minmax_skip(int skip);
                IdmConvOut o2;
                idm_convert_minmax_skip(1);
                int bad = idm_convert(&in, &o2);
                idm_convert_minmax_skip(0);
                NSError *e2 = nil;
                id<MTLLibrary> l2 = bad ? nil : [RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newLibraryWithSource:@(o2.msl) options:o error:&e2];
                if (l2) {
                    n_minmax_left++;
                    IDM_ONCE(20, "shader %016llx (%s): compiled without the min/max pass; with it: %.300s\n", (unsigned long long)s->hash, entry, err.localizedDescription.UTF8String ?: "?");
                    save_failed(s->hash, entry, stage, err.localizedDescription.UTF8String ?: "?", out.msl);
                    lib = l2; err = nil; idm_convert_free(&out); out = o2;
                } else idm_convert_free(&o2);
            }
            free(plain); plain = NULL;
            char name[32]; snprintf(name, sizeof name, "s_%016llx", (unsigned long long)s->hash);
            // A source with function constants is fetched specialized even with no value given: Metal refuses to build a
            // pipeline from an unspecialized function, and aborts the process there (validateWithDevice). Constants of a
            // type not given as a value (64- or 16-bit, double) take their default, which is already the given value
            // (convert.cpp). Indiana Jones and the Great Circle, 2026-12-10: 16 pipeline threads aborted that way.
            bool fconst = out.msl && strstr(out.msl, "[[function_constant(");
            if (fconst && !out.nkonst)
                IDM_ONCE(10, "shader %016llx: function constants with no value given (their defaults): fetched specialized\n", (unsigned long long)s->hash);
            if (out.nkonst || fconst) {   // specialization constants: Metal's function constants (SPIRV-Cross keeps the constant ids)
                MTLFunctionConstantValues *cv = [MTLFunctionConstantValues new];
                for (uint32_t i = 0; i < out.nkonst; i++) {
                    uint32_t v = out.konst[i].value; bool bv = v != 0;
                    char t = out.konst[i].type;
                    if (t == 'b') [cv setConstantValue:&bv type:MTLDataTypeBool atIndex:out.konst[i].id];
                    else [cv setConstantValue:&v type:t == 'f' ? MTLDataTypeFloat : t == 'i' ? MTLDataTypeInt : MTLDataTypeUInt atIndex:out.konst[i].id];
                }
                fn = lib ? [lib newFunctionWithName:@(name) constantValues:cv error:&err] : nil;
            } else fn = [lib newFunctionWithName:@(name)];
            if (!fn) {
                n_fail++;
                IDM_ONCE(40, "shader %016llx (%s): not compiled: %.600s\n", (unsigned long long)s->hash, entry,
                         err.localizedDescription.UTF8String ?: "no such function");
                save_failed(s->hash, entry, stage, err.localizedDescription.UTF8String ?: "no such function", out.msl);
            }
        }
        ns_compile += rn_now() - t1;
        if (!fn) { idm_convert_free(&out); return NULL; }
        v = calloc(1, sizeof *v);
        v->key = key;
        v->info.hash = s->hash; v->info.stage = stage; v->info.push_index = out.push_index;
        for (int i = 0; i < RN_SETS; i++) { v->info.set_index[i] = out.set_index[i]; v->info.set_size[i] = out.set_size[i]; }
        v->info.nfield = out.nfield;
        v->info.field = malloc(sizeof *v->info.field * (out.nfield ? out.nfield : 1));
        for (uint32_t i = 0; i < out.nfield; i++)
            v->info.field[i] = (RnField){out.field[i].set, out.field[i].kind, out.field[i].binding, out.field[i].offset, out.field[i].count};
        memcpy(v->info.wg, out.wg, sizeof v->info.wg);
        v->ms = (IdmMeshStage){out.nv, out.draw_index, (int)out.draw_id};
        v->fn = (__bridge_retained void *)fn;
        if (stage == RN_VERT && idm_vtx_check()) {   // kept for the checked form (vchk.m)
            size_t len = strlen(out.msl);
            uint8_t *z = malloc(len + 64);
            size_t zl = z ? compression_encode_buffer(z, len + 64, (const uint8_t *)out.msl, len, NULL, COMPRESSION_LZFSE) : 0;
            if (zl) { v->src_z = realloc(z, zl) ?: z; v->src_zlen = (uint32_t)zl; v->src_len = (uint32_t)len; } else free(z);
            if (out.nkonst) {
                v->konst = malloc(sizeof *v->konst * out.nkonst);
                for (uint32_t i = 0; i < out.nkonst; i++) v->konst[i] = (IdmKonst){out.konst[i].id, out.konst[i].type, out.konst[i].value};
                v->nkonst = out.nkonst;
            }
        }
        idm_convert_free(&out);
        pthread_mutex_lock(&mu);
        Variant *w = bucket[key % NBUCKET];
        while (w && w->key != key) w = w->next;
        if (w) { CFRelease(v->fn); free(v->info.field); free(v->src_z); free(v->konst); free(v); v = w; }
        else { v->next = bucket[key % NBUCKET]; bucket[key % NBUCKET] = v; }
        pthread_mutex_unlock(&mu);
        uint64_t n = ++n_conv;
        if (n == 1) {   // where converted shaders are kept
            extern const char *idm_convert_cache_dir(void);
            const char *cd = idm_convert_cache_dir();
            IDM_LOG("cache of converted shaders: %s\n", cd ? cd : "none (IDM_SHADER_CACHE not set)");
        }
        if (n == 1 || n % 500 == 0)
        {
            uint64_t cc[3]; idm_convert_cache_stats(cc);
            IDM_LOG("shaders: %llu converted (SPIRV-Cross %.1f s, Metal %.1f s in all; from the cache of converted shaders %llu, "
                    "saved to it %llu, damaged there %llu), %llu failed\n", (unsigned long long)n, ns_conv / 1e9, ns_compile / 1e9,
                    (unsigned long long)cc[0], (unsigned long long)cc[1], (unsigned long long)cc[2], (unsigned long long)n_fail);
        }
    }
    *function = (void *)CFRetain(v->fn);
    if (ms) *ms = v->ms;
    return info_copy(&v->info);
}

// a vertex function's Metal source and function constants (vchk.m): the variant that made it, found by the function
char *idm_shader_vertex_source(void *fn, IdmKonst **k, uint32_t *nk) {
    *k = NULL; *nk = 0;
    const Variant *f = NULL;
    pthread_mutex_lock(&mu);
    for (uint32_t i = 0; i < NBUCKET && !f; i++)
        for (const Variant *v = bucket[i]; v; v = v->next) if (v->fn == fn) { f = v; break; }
    pthread_mutex_unlock(&mu);
    if (!f || !f->src_z) return NULL;
    char *s = malloc(f->src_len + 1);
    if (!s || compression_decode_buffer((uint8_t *)s, f->src_len, f->src_z, f->src_zlen, NULL, COMPRESSION_LZFSE) != f->src_len) { free(s); return NULL; }
    s[f->src_len] = 0;
    if (f->nkonst) { *k = malloc(sizeof **k * f->nkonst); memcpy(*k, f->konst, sizeof **k * f->nkonst); *nk = f->nkonst; }
    return s;
}
