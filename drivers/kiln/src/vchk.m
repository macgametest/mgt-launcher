// Checked vertex reads: a vertex read past its bound buffer reads zeros, as Windows GPUs do.
//
// Metal's vertex fetch has no bounds check: a vertex index past the bound buffer reads whatever memory follows, and the
// GPU faults or hangs when that memory is not mapped. NVIDIA's and AMD's vertex fetch checks every read against the
// buffer's size and returns zeros past it, and games rely on that. DOOM Eternal's menu draws a GPU-built quad list whose
// 32-bit indices are quad << 16 | corner over a 4-corner vertex buffer: every quad after the first reads vertex 65536
// and up (the skip-intro freeze, 2026-12-09).
//
// Where the GPU decides the range (indirect draws), a pipeline gets a second form, made on its first such draw: its
// vertex shader's Metal source (kept, compressed, by shader.m) with the stage_in inputs read in the shader from the
// bound buffers by vertex_id / instance_id, each read checked against the bound length (idm_len, set per draw by
// cmd.m), and no vertex descriptor. A read past the end reads zero bytes, so a missing w is 1 as Metal fills it.
// IDM_VTX_CHECK=0: off (every draw as before); =all: every draw (diagnosis).
#import <Metal/Metal.h>
#include <pthread.h>
#include <ctype.h>
#include <stdarg.h>
#include "idm.h"

static id<MTLDevice> dev(void) { return RN_OBJ(id<MTLDevice>, rn_gpu.mtl); }

int idm_vtx_check(void) {
    static int v = -1;
    if (v < 0) {
        const char *e = getenv("IDM_VTX_CHECK");
        v = !e || !*e ? 1 : !strcmp(e, "all") ? 2 : *e == '0' ? 0 : 1;
        IDM_LOG("checked vertex reads: %s\n", v == 0 ? "off (IDM_VTX_CHECK=0)" : v == 2 ? "every draw (IDM_VTX_CHECK=all)" : "indirect draws");
    }
    return v;
}

// ---------------- the vertex formats (the ones pipeline.m's vertex_format maps) ----------------
// kind: u unorm, s snorm, U uint, S sint, f float, X uscaled, Y sscaled; p A2B10G10R10 unorm, q its snorm, r B10G11R11 ufloat
typedef struct { VkFormat f; uint8_t n, bits; char kind; bool bgra; } Vf;
static const Vf vfs[] = {
    {VK_FORMAT_R32_SFLOAT, 1, 32, 'f'}, {VK_FORMAT_R32G32_SFLOAT, 2, 32, 'f'}, {VK_FORMAT_R32G32B32_SFLOAT, 3, 32, 'f'}, {VK_FORMAT_R32G32B32A32_SFLOAT, 4, 32, 'f'},
    {VK_FORMAT_R32_UINT, 1, 32, 'U'}, {VK_FORMAT_R32G32_UINT, 2, 32, 'U'}, {VK_FORMAT_R32G32B32_UINT, 3, 32, 'U'}, {VK_FORMAT_R32G32B32A32_UINT, 4, 32, 'U'},
    {VK_FORMAT_R32_SINT, 1, 32, 'S'}, {VK_FORMAT_R32G32_SINT, 2, 32, 'S'}, {VK_FORMAT_R32G32B32_SINT, 3, 32, 'S'}, {VK_FORMAT_R32G32B32A32_SINT, 4, 32, 'S'},
    {VK_FORMAT_R16_SFLOAT, 1, 16, 'f'}, {VK_FORMAT_R16G16_SFLOAT, 2, 16, 'f'}, {VK_FORMAT_R16G16B16_SFLOAT, 3, 16, 'f'}, {VK_FORMAT_R16G16B16A16_SFLOAT, 4, 16, 'f'},
    {VK_FORMAT_R16_UNORM, 1, 16, 'u'}, {VK_FORMAT_R16G16_UNORM, 2, 16, 'u'}, {VK_FORMAT_R16G16B16_UNORM, 3, 16, 'u'}, {VK_FORMAT_R16G16B16A16_UNORM, 4, 16, 'u'},
    {VK_FORMAT_R16_SNORM, 1, 16, 's'}, {VK_FORMAT_R16G16_SNORM, 2, 16, 's'}, {VK_FORMAT_R16G16B16_SNORM, 3, 16, 's'}, {VK_FORMAT_R16G16B16A16_SNORM, 4, 16, 's'},
    {VK_FORMAT_R16_UINT, 1, 16, 'U'}, {VK_FORMAT_R16G16_UINT, 2, 16, 'U'}, {VK_FORMAT_R16G16B16_UINT, 3, 16, 'U'}, {VK_FORMAT_R16G16B16A16_UINT, 4, 16, 'U'},
    {VK_FORMAT_R16_SINT, 1, 16, 'S'}, {VK_FORMAT_R16G16_SINT, 2, 16, 'S'}, {VK_FORMAT_R16G16B16_SINT, 3, 16, 'S'}, {VK_FORMAT_R16G16B16A16_SINT, 4, 16, 'S'},
    {VK_FORMAT_R16_USCALED, 1, 16, 'X'}, {VK_FORMAT_R16G16_USCALED, 2, 16, 'X'}, {VK_FORMAT_R16G16B16_USCALED, 3, 16, 'X'}, {VK_FORMAT_R16G16B16A16_USCALED, 4, 16, 'X'},
    {VK_FORMAT_R16_SSCALED, 1, 16, 'Y'}, {VK_FORMAT_R16G16_SSCALED, 2, 16, 'Y'}, {VK_FORMAT_R16G16B16_SSCALED, 3, 16, 'Y'}, {VK_FORMAT_R16G16B16A16_SSCALED, 4, 16, 'Y'},
    {VK_FORMAT_R8_UNORM, 1, 8, 'u'}, {VK_FORMAT_R8G8_UNORM, 2, 8, 'u'}, {VK_FORMAT_R8G8B8_UNORM, 3, 8, 'u'}, {VK_FORMAT_R8G8B8A8_UNORM, 4, 8, 'u'},
    {VK_FORMAT_R8_SNORM, 1, 8, 's'}, {VK_FORMAT_R8G8_SNORM, 2, 8, 's'}, {VK_FORMAT_R8G8B8_SNORM, 3, 8, 's'}, {VK_FORMAT_R8G8B8A8_SNORM, 4, 8, 's'},
    {VK_FORMAT_R8_UINT, 1, 8, 'U'}, {VK_FORMAT_R8G8_UINT, 2, 8, 'U'}, {VK_FORMAT_R8G8B8_UINT, 3, 8, 'U'}, {VK_FORMAT_R8G8B8A8_UINT, 4, 8, 'U'},
    {VK_FORMAT_R8_SINT, 1, 8, 'S'}, {VK_FORMAT_R8G8_SINT, 2, 8, 'S'}, {VK_FORMAT_R8G8B8_SINT, 3, 8, 'S'}, {VK_FORMAT_R8G8B8A8_SINT, 4, 8, 'S'},
    {VK_FORMAT_R8_USCALED, 1, 8, 'X'}, {VK_FORMAT_R8G8_USCALED, 2, 8, 'X'}, {VK_FORMAT_R8G8B8_USCALED, 3, 8, 'X'}, {VK_FORMAT_R8G8B8A8_USCALED, 4, 8, 'X'},
    {VK_FORMAT_R8_SSCALED, 1, 8, 'Y'}, {VK_FORMAT_R8G8_SSCALED, 2, 8, 'Y'}, {VK_FORMAT_R8G8B8_SSCALED, 3, 8, 'Y'}, {VK_FORMAT_R8G8B8A8_SSCALED, 4, 8, 'Y'},
    {VK_FORMAT_B8G8R8A8_UNORM, 4, 8, 'u', true},
    {VK_FORMAT_A2B10G10R10_UNORM_PACK32, 4, 32, 'p'}, {VK_FORMAT_A2B10G10R10_SNORM_PACK32, 4, 32, 'q'},
    {VK_FORMAT_B10G11R11_UFLOAT_PACK32, 3, 32, 'r'},
};
static const Vf *vf_of(uint32_t f) {
    for (size_t i = 0; i < sizeof vfs / sizeof *vfs; i++) if ((uint32_t)vfs[i].f == f) return &vfs[i];
    return NULL;
}
static uint32_t vf_size(const Vf *v) { return v->kind == 'p' || v->kind == 'q' || v->kind == 'r' ? 4 : v->n * v->bits / 8; }

static const char *preamble =
    "static inline uint idm_b(const device uchar *p, uint a) { return uint(p[a]); }\n"
    "static inline uint idm_h(const device uchar *p, uint a) { return uint(p[a]) | (uint(p[a + 1]) << 8); }\n"
    "static inline uint idm_w(const device uchar *p, uint a) { return uint(p[a]) | (uint(p[a + 1]) << 8) | (uint(p[a + 2]) << 16) | (uint(p[a + 3]) << 24); }\n"
    "static inline int idm_sx(uint x, uint bits) { return int(x << (32u - bits)) >> (32u - bits); }\n"
    "static inline float idm_un(uint x, uint bits) { return float(x) / float((1u << bits) - 1u); }\n"
    "static inline float idm_sn(uint x, uint bits) { return max(float(idm_sx(x, bits)) / float((1 << (bits - 1u)) - 1), -1.0f); }\n"
    "static inline float idm_f16(uint x) { return float(as_type<half>(ushort(x))); }\n"
    "static inline float idm_uf(uint x, uint mb) {   // an unsigned small float: 5 exponent bits, mb mantissa bits\n"
    "    uint e = x >> mb, m = x & ((1u << mb) - 1u);\n"
    "    if (e == 0u) return float(m) / float(1u << mb) * exp2(-14.0f);\n"
    "    if (e == 31u) return m ? NAN : INFINITY;\n"
    "    return exp2(float(e) - 15.0f) * (1.0f + float(m) / float(1u << mb));\n"
    "}\n";

// one component c of format v at byte address "ia" of buffer "p", as the vector kind's scalar
static void comp(char *o, size_t n, const Vf *v, int c) {
    int src = v->bgra && c < 3 ? 2 - c : c;
    uint32_t at = (uint32_t)src * v->bits / 8;
    char rd[64];
    snprintf(rd, sizeof rd, v->bits == 8 ? "idm_b(p, ia + %uu)" : v->bits == 16 ? "idm_h(p, ia + %uu)" : "idm_w(p, ia + %uu)", at);
    switch (v->kind) {
    case 'u': snprintf(o, n, "idm_un(%s, %uu)", rd, v->bits); break;
    case 's': snprintf(o, n, "idm_sn(%s, %uu)", rd, v->bits); break;
    case 'U': snprintf(o, n, "%s", rd); break;
    case 'S': snprintf(o, n, v->bits == 32 ? "int(%s)" : "idm_sx(%s, %uu)", rd, v->bits); break;
    case 'X': snprintf(o, n, "float(%s)", rd); break;
    case 'Y': snprintf(o, n, v->bits == 32 ? "float(int(%s))" : "float(idm_sx(%s, %uu))", rd, v->bits); break;
    case 'f': snprintf(o, n, v->bits == 32 ? "as_type<float>(%s)" : "idm_f16(%s)", rd); break;
    case 'p': { static const char *u[4] = {"idm_un(w & 1023u, 10u)", "idm_un((w >> 10) & 1023u, 10u)", "idm_un((w >> 20) & 1023u, 10u)", "idm_un(w >> 30, 2u)"};
                snprintf(o, n, "%s", u[c]); break; }
    case 'q': { static const char *s[4] = {"idm_sn(w & 1023u, 10u)", "idm_sn((w >> 10) & 1023u, 10u)", "idm_sn((w >> 20) & 1023u, 10u)", "idm_sn(w >> 30, 2u)"};
                snprintf(o, n, "%s", s[c]); break; }
    case 'r': { static const char *r[3] = {"idm_uf(w & 2047u, 6u)", "idm_uf((w >> 11) & 2047u, 6u)", "idm_uf(w >> 22, 5u)"};
                snprintf(o, n, "%s", r[c]); break; }
    }
}
static const char *vec_of(const Vf *v) { return v->kind == 'U' ? "uint4" : v->kind == 'S' ? "int4" : "float4"; }
static const char *one_of(const Vf *v) { return v->kind == 'U' ? "1u" : v->kind == 'S' ? "1" : "1.0f"; }
static const char *zero_of(const Vf *v) { return v->kind == 'U' ? "0u" : v->kind == 'S' ? "0" : "0.0f"; }

// the component count of a Metal scalar or vector type ("float3" 3, "uint" 1); 0: not one we read into
static int type_n(const char *t, size_t len) {
    static const char *base[] = {"float", "half", "int", "uint", "short", "ushort", "char", "uchar"};
    for (size_t i = 0; i < sizeof base / sizeof *base; i++) {
        size_t b = strlen(base[i]);
        if (len == b && !strncmp(t, base[i], b)) return 1;
        if (len == b + 1 && !strncmp(t, base[i], b) && t[b] >= '2' && t[b] <= '4') return t[b] - '0';
    }
    return 0;
}

// a growable string
typedef struct { char *s; size_t n, cap; } Str;
static void put(Str *s, const char *p, size_t n) {
    if (s->n + n + 1 > s->cap) { s->cap = (s->n + n + 1) * 2; s->s = realloc(s->s, s->cap); }
    memcpy(s->s + s->n, p, n); s->n += n; s->s[s->n] = 0;
}
static void puts_(Str *s, const char *p) { put(s, p, strlen(p)); }
static void putf(Str *s, const char *fmt, ...) __attribute__((format(printf, 2, 3)));
static void putf(Str *s, const char *fmt, ...) {
    char b[2048]; va_list ap; va_start(ap, fmt); int n = vsnprintf(b, sizeof b, fmt, ap); va_end(ap);
    if (n > 0) put(s, b, MIN((size_t)n, sizeof b - 1));
}

// the vertex shader's Metal source (fn: s_<hash>) rewritten with checked reads; NULL and *why when it cannot be
char *idm_vchk_source(const char *msl, const char *fn, const IdmPipeline *ip, int *len_index, const char **why) {
    char k[96];
    // the input struct: "struct <fn>_in\n{\n    <type> <name> [[attribute(<loc>)]];\n...};"
    snprintf(k, sizeof k, "struct %s_in\n{\n", fn);
    const char *st = strstr(msl, k);
    if (!st) { *why = "no stage_in struct"; return NULL; }
    const char *st_end = strstr(st, "\n};");
    if (!st_end) { *why = "stage_in struct not closed"; return NULL; }
    // the entry point and its stage_in parameter
    snprintf(k, sizeof k, " %s(", fn);
    const char *sig = strstr(st_end, k);
    if (!sig) { *why = "no entry point"; return NULL; }
    const char *sig_end = strstr(sig, ")\n{\n");
    if (!sig_end) { *why = "entry point not as expected"; return NULL; }
    snprintf(k, sizeof k, "%s_in ", fn);
    const char *si = strstr(sig, k);
    if (!si || si > sig_end) { *why = "no stage_in parameter"; return NULL; }
    const char *si_name = si + strlen(k);
    const char *si_end = strstr(si_name, " [[stage_in]]");
    if (!si_end || si_end > sig_end) { *why = "stage_in parameter not as expected"; return NULL; }
    char in_name[64]; snprintf(in_name, sizeof in_name, "%.*s", (int)MIN((size_t)(si_end - si_name), sizeof in_name - 1), si_name);
    si_end += strlen(" [[stage_in]]");
    // the vertex and instance ids the entry point already takes (one of each is allowed)
    char vid[64] = "idm_vid", iid[64] = "idm_iid"; bool has_vid = false, has_iid = false;
    for (int w = 0; w < 2; w++) {
        const char *tag = w ? " [[instance_id]]" : " [[vertex_id]]";
        const char *t = strstr(sig, tag);
        if (!t || t > sig_end) continue;
        const char *b = t; while (b > sig && (isalnum((unsigned char)b[-1]) || b[-1] == '_')) b--;
        snprintf(w ? iid : vid, 64, "%.*s", (int)MIN((size_t)(t - b), (size_t)63), b);
        if (w) has_iid = true; else has_vid = true;
    }
    // buffer indices taken: the shader's own, and the vertex buffers' (RN_VB_INDEX of each binding read)
    bool taken[31] = {0};
    for (const char *t = msl; (t = strstr(t, "[[buffer(")); t += 9) { int i = atoi(t + 9); if (i >= 0 && i < 31) taken[i] = true; }
    for (const char *t = msl; (t = strstr(t, ", buffer(")); t += 9) { int i = atoi(t + 9); if (i >= 0 && i < 31) taken[i] = true; }
    uint16_t bindings = 0;
    for (uint32_t i = 0; i < ip->nva; i++) bindings |= 1u << ip->va[i].binding;
    for (uint32_t b = 0; b < 16; b++) if (bindings >> b & 1) { if (taken[RN_VB_INDEX(b)]) { *why = "a vertex buffer index the shader uses"; return NULL; } }
    int li = -1;
    for (int i = 0; i < 31 && li < 0; i++) {
        bool vb = false;
        for (uint32_t b = 0; b < 16; b++) if ((bindings >> b & 1) && RN_VB_INDEX(b) == i) vb = true;
        if (!taken[i] && !vb && i != ip->zero_slot) li = i;
    }
    if (li < 0) { *why = "no free buffer index for the lengths"; return NULL; }

    Str o = {0};
    // the source up to the struct, the helpers after "using namespace metal;"
    const char *ns = strstr(msl, "using namespace metal;\n");
    if (!ns || ns > st) { *why = "no namespace line"; return NULL; }
    ns += strlen("using namespace metal;\n");
    put(&o, msl, (size_t)(ns - msl)); puts_(&o, "\n"); puts_(&o, preamble); put(&o, ns, (size_t)(st - ns));
    // the struct without its attributes; its members noted
    struct { char type[24], name[96]; int loc, n; } m[32]; int nm = 0;
    const char *body = strstr(st, "{\n") + 2;
    put(&o, st, (size_t)(body - st));
    for (const char *l = body; l < st_end;) {
        const char *e = strchr(l, '\n'); if (!e || e > st_end) e = st_end;
        const char *at = strstr(l, " [[attribute(");
        if (at && at < e && nm < 32) {
            const char *t = l; while (*t == ' ') t++;
            const char *sp = strchr(t, ' ');
            snprintf(m[nm].type, sizeof m[nm].type, "%.*s", (int)MIN((size_t)(sp - t), sizeof m[nm].type - 1), t);
            snprintf(m[nm].name, sizeof m[nm].name, "%.*s", (int)MIN((size_t)(at - sp - 1), sizeof m[nm].name - 1), sp + 1);
            m[nm].loc = atoi(at + strlen(" [[attribute("));
            m[nm].n = type_n(m[nm].type, strlen(m[nm].type));
            if (!m[nm].n || strchr(m[nm].name, '[')) { free(o.s); *why = "an input of a type not read"; return NULL; }
            put(&o, l, (size_t)(at - l)); puts_(&o, ";\n");
            nm++;
        } else put(&o, l, (size_t)(e - l) + (e < st_end ? 1 : 0));
        l = e < st_end ? e + 1 : st_end;
    }
    // up to the stage_in parameter, the buffers and ids in its place, the rest of the signature
    put(&o, st_end, (size_t)(si - st_end));
    bool first = true;
    for (uint32_t b = 0; b < 16; b++)
        if (bindings >> b & 1) { putf(&o, "%sconst device uchar *idm_vb%u [[buffer(%d)]]", first ? "" : ", ", b, RN_VB_INDEX(b)); first = false; }
    putf(&o, "%sconstant uint *idm_len [[buffer(%d)]]", first ? "" : ", ", li);
    if (!has_vid) puts_(&o, ", uint idm_vid [[vertex_id]]");
    if (!has_iid) puts_(&o, ", uint idm_iid [[instance_id]]");
    put(&o, si_end, (size_t)(sig_end - si_end) + strlen(")\n{\n"));
    // the inputs, read
    putf(&o, "    %s_in %s = {};\n", fn, in_name);
    for (int i = 0; i < nm; i++) {
        const IdmVa *a = NULL;
        for (uint32_t j = 0; j < ip->nva; j++) if (ip->va[j].loc == m[i].loc) a = &ip->va[j];
        if (!a) continue;   // no attribute: zeros (as the descriptor's zero slot gave)
        const Vf *v = vf_of(a->fmt);
        if (!v) { free(o.s); *why = "a vertex format not read"; return NULL; }
        uint32_t stride = ip->vb_stride[a->binding];
        const char *idx = !stride ? "0u" : ip->vb_inst[a->binding] ? iid : vid;
        static const char *swz[5] = {"", ".x", ".xy", ".xyz", ""};
        char c[4][160];
        for (int q = 0; q < 4; q++) {
            if (q < v->n) comp(c[q], sizeof c[q], v, q);
            else snprintf(c[q], sizeof c[q], "%s", q == 3 ? one_of(v) : zero_of(v));
        }
        putf(&o, "    { ulong a = ulong(%s) * %uul + %uul;\n", idx, stride, a->offset);
        putf(&o, "      if (a + %uul <= ulong(idm_len[%u])) { const device uchar *p = idm_vb%u; uint ia = uint(a);%s\n",
             vf_size(v), a->binding, a->binding, v->kind == 'p' || v->kind == 'q' || v->kind == 'r' ? " uint w = idm_w(p, ia);" : "");
        putf(&o, "        %s.%s = %s(%s(%s, %s, %s, %s)%s); }\n", in_name, m[i].name, m[i].type, vec_of(v), c[0], c[1], c[2], c[3], swz[m[i].n]);
        putf(&o, "      else %s.%s = %s(%s(%s, %s, %s, %s)%s); }\n", in_name, m[i].name, m[i].type, vec_of(v), zero_of(v), zero_of(v), zero_of(v),
             v->n == 4 ? zero_of(v) : one_of(v), swz[m[i].n]);
    }
    puts_(&o, sig_end + strlen(")\n{\n"));
    *len_index = li;
    return o.s;
}

// the pipeline's checked form, made on first use (NULL: not made; the draw goes as before)
void *idm_vchk_pipeline(IdmPipeline *ip) {
    if (ip->vchk_state) return ip->vchk_state > 0 ? ip->vchk : NULL;
    pthread_mutex_lock(&ip->mu);
    if (!ip->vchk_state) {
        const char *why = NULL; uint64_t t0 = rn_now();
        @autoreleasepool {
            MTLRenderPipelineDescriptor *d = ip->desc ? [(__bridge MTLRenderPipelineDescriptor *)ip->desc copy] : nil;
            id<MTLFunction> vf = d.vertexFunction;
            IdmKonst *k = NULL; uint32_t nk = 0;
            char *src = vf ? idm_shader_vertex_source((__bridge void *)vf, &k, &nk) : NULL;
            int li = -1;
            char *chk = src ? idm_vchk_source(src, vf.name.UTF8String, ip, &li, &why) : NULL;
            if (!d) why = "no descriptor kept";
            else if (!src) why = "its vertex source was not kept";
            id<MTLFunction> fn = nil;
            if (chk) {
                MTLCompileOptions *o = [MTLCompileOptions new];
                o.languageVersion = MTLLanguageVersion3_0;
                idm_math_mode((__bridge void *)o);
                NSError *err = nil;
                id<MTLLibrary> lib = [dev() newLibraryWithSource:@(chk) options:o error:&err];
                if (lib && (nk || strstr(chk, "[[function_constant("))) {   // specialized even with no value (shader.m)
                    MTLFunctionConstantValues *cv = [MTLFunctionConstantValues new];
                    for (uint32_t i = 0; i < nk; i++) {
                        uint32_t v = k[i].value; bool bv = v != 0;
                        if (k[i].type == 'b') [cv setConstantValue:&bv type:MTLDataTypeBool atIndex:k[i].id];
                        else [cv setConstantValue:&v type:k[i].type == 'f' ? MTLDataTypeFloat : k[i].type == 'i' ? MTLDataTypeInt : MTLDataTypeUInt atIndex:k[i].id];
                    }
                    fn = [lib newFunctionWithName:vf.name constantValues:cv error:&err];
                } else if (lib) fn = [lib newFunctionWithName:vf.name];
                const char *dump = getenv("IDM_MSL_DUMP");   // the checked source beside the shaders' (debugging)
                if (dump && *dump) {
                    char p[1024]; snprintf(p, sizeof p, "%s/%s-checked.metal", dump, vf.name.UTF8String);
                    FILE *f = fopen(p, "w"); if (f) { fputs(chk, f); fclose(f); }
                }
                if (!fn) { why = "not compiled"; IDM_ONCE(10, "checked vertex reads: pipeline %s: %.600s\n", ip->rn.name, err.localizedDescription.UTF8String ?: "?"); }
            }
            id<MTLRenderPipelineState> ps = nil;
            if (fn) {
                d.vertexFunction = fn; d.vertexDescriptor = nil;
                NSError *err = nil;
                ps = [dev() newRenderPipelineStateWithDescriptor:d error:&err];
                if (!ps) { why = "no pipeline state"; IDM_ONCE(10, "checked vertex reads: pipeline %s: %.600s\n", ip->rn.name, err.localizedDescription.UTF8String ?: "?"); }
            }
            free(src); free(chk); free(k);
            if (ps) { ip->vchk = RN_RETAIN(ps); ip->vchk_len_index = li; }
            ip->vchk_state = ps ? 1 : -1;
        }
        if (ip->vchk_state > 0)
            IDM_DETAIL(256, "checked vertex reads: pipeline %s (vertex shader %016llx) made on its first indirect draw, %.1f ms\n",
                       ip->rn.name, ip->rn.stage[RN_VERT] ? (unsigned long long)ip->rn.stage[RN_VERT]->hash : 0ull, (rn_now() - t0) / 1e6);
        else IDM_ONCE(20, "checked vertex reads: pipeline %s left as it is: %s\n", ip->rn.name, why ? why : "?");
    }
    pthread_mutex_unlock(&ip->mu);
    return ip->vchk_state > 0 ? ip->vchk : NULL;
}
