// Guards written into a converted shader's Metal source.
//
// After tools/shaders.py of DOOM The Dark Ages Recomp (NightSightProductions, MIT): its guard_loops, guard_index and
// its handling of SPIRV-Cross's exact-arithmetic helpers, here in C on the source SPIRV-Cross gave at run time.
//
//   idm_guard_loops   A loop whose end depends on data (a count, a float march, an end marker) spins forever when
//                     that data is wrong, and on Apple's GPUs a hang can take WindowServer down. Every such loop
//                     gets an iteration cap: past it the loop breaks, which costs a wrong pixel instead of the
//                     machine. Loops with a fixed count are left alone.
//   idm_guard_index   The games' records mark "no data" with offset -1 and their shaders skip those reads with a
//                     branch. Apple's GPU compiler may still evaluate a skipped read, and a read gigabytes past (or
//                     just before) a buffer is a GPU page fault. Every non-constant subscript of a struct member or
//                     descriptor array (_mN[..], m_N[..]) goes through _idm_ix, which turns a negative or >= 2^31
//                     index into 0: no real index is that large.
//   idm_inline_exact  SPIRV-Cross keeps NoContraction arithmetic exact with helpers marked optnone: unoptimised and
//                     never inlined. Without fast math the compiler may not contract or reorder anything, so the
//                     same helpers inlined give the same bits. Only for a source compiled with safe math.
//
// Each returns a new source (malloc) or NULL when it changed nothing; *n: how many places it changed.
#include <ctype.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct { char *p; size_t n, cap; } Out;
static void put(Out *o, const char *s, size_t n) {
    if (o->n + n + 1 > o->cap) { o->cap = (o->n + n + 1) * 2; o->p = realloc(o->p, o->cap); }
    memcpy(o->p + o->n, s, n); o->n += n; o->p[o->n] = 0;
}
static void puts_(Out *o, const char *s) { put(o, s, strlen(s)); }
static bool word(int c) { return isalnum(c) || c == '_'; }
static const char *ws(const char *p, const char *e) { while (p < e && (*p == ' ' || *p == '\t')) p++; return p; }

// ---------------- loops ----------------
// a condition that compares one variable with a literal: `i < 8`, `uint(i) != 4u`, `x >= -1.5`
static bool const_cond(const char *p, const char *e) {
    p = ws(p, e);
    if (e - p >= 5 && !memcmp(p, "uint(", 5)) p += 5;
    else if (e - p >= 4 && !memcmp(p, "int(", 4)) p += 4;
    const char *w = p;
    while (p < e && word((unsigned char)*p)) p++;
    if (p == w) return false;
    if (p < e && *p == ')') p++;
    p = ws(p, e);
    if (e - p >= 2 && (!memcmp(p, "<=", 2) || !memcmp(p, ">=", 2) || !memcmp(p, "!=", 2))) p += 2;
    else if (p < e && (*p == '<' || *p == '>')) p++;
    else return false;
    p = ws(p, e);
    if (p < e && *p == '-') p++;
    const char *d = p;
    while (p < e && isdigit((unsigned char)*p)) p++;
    if (p == d) return false;
    if (p < e && *p == '.') { p++; d = p; while (p < e && isdigit((unsigned char)*p)) p++; if (p == d) return false; }
    if (p < e && *p == 'e') {
        const char *x = p + 1;
        if (x < e && (*x == '-' || *x == '+')) x++;
        d = x; while (x < e && isdigit((unsigned char)*x)) x++;
        if (x > d) p = x;
    }
    if (p < e && (*p == 'u' || *p == 'U' || *p == 'f' || *p == 'F')) p++;
    return ws(p, e) == e;
}
static bool has_word(const char *l, const char *e, const char *w) {
    size_t n = strlen(w);
    for (const char *p = l; p + n <= e; p++)
        if (!memcmp(p, w, n) && (p == l || !word((unsigned char)p[-1])) && (p + n == e || !word((unsigned char)p[n]))) return true;
    return false;
}
// is the line [l, e) the head of a loop whose end depends on data?
static bool loop_head(const char *l, const char *e) {
    while (e > l && (e[-1] == ' ' || e[-1] == '\t' || e[-1] == '\r')) e--;
    const char *p = ws(l, e);
    if (e - p == 2 && !memcmp(p, "do", 2)) return true;
    if (e - p > 7 && !memcmp(p, "while (", 7) && e[-1] == ')') return true;
    if (e - p > 5 && !memcmp(p, "for (", 5) && e[-1] == ')') {
        const char *a = memchr(p + 5, ';', (size_t)(e - (p + 5)));
        const char *b = a ? memchr(a + 1, ';', (size_t)(e - (a + 1))) : NULL;
        if (!b) return false;
        if (const_cond(a + 1, b)) return false;
        if (has_word(l, e, "Rows") || has_word(l, e, "Cols") || has_word(l, e, "RCols") || has_word(l, e, "LCols")) return false;   // (SPIRV-Cross's matrix helpers)
        return true;
    }
    return false;
}
char *idm_guard_loops(const char *msl, uint32_t cap, uint32_t *n) {
    *n = 0;
    if (!msl || !cap) return NULL;
    Out o = {0};
    const char *p = msl, *end = msl + strlen(msl);
    while (p < end) {
        const char *e = memchr(p, '\n', (size_t)(end - p)); if (!e) e = end;
        const char *q = e < end ? e + 1 : end, *qe = memchr(q, '\n', (size_t)(end - q)); if (!qe) qe = end;
        const char *b = ws(q, qe), *be = qe;
        while (be > b && (be[-1] == ' ' || be[-1] == '\t' || be[-1] == '\r')) be--;
        if (e < end && be - b == 1 && *b == '{' && loop_head(p, e)) {
            const char *in = ws(p, e); char line[96];
            put(&o, p, (size_t)(in - p)); snprintf(line, sizeof line, "uint _idm_loop%u = 0u;\n", *n); puts_(&o, line);
            put(&o, p, (size_t)(e - p)); puts_(&o, "\n");
            put(&o, q, (size_t)(qe - q)); puts_(&o, "\n");
            put(&o, p, (size_t)(in - p)); snprintf(line, sizeof line, "    if (++_idm_loop%u > %uu) break;\n", *n, cap); puts_(&o, line);
            (*n)++;
            p = qe < end ? qe + 1 : end;
            continue;
        }
        put(&o, p, (size_t)(e - p)); if (e < end) puts_(&o, "\n");
        p = e < end ? e + 1 : end;
    }
    if (!*n) { free(o.p); return NULL; }
    return o.p;
}

// ---------------- subscripts ----------------
// at p: `_m<digits>[` or `m_<digits>[`, not in the middle of a name. Returns the place after the '[' or NULL
static const char *sub_at(const char *start, const char *p, const char *e) {
    if (p > start && word((unsigned char)p[-1])) return NULL;
    if (e - p < 4 || !((p[0] == '_' && p[1] == 'm') || (p[0] == 'm' && p[1] == '_'))) return NULL;
    const char *d = p + 2;
    while (d < e && isdigit((unsigned char)*d)) d++;
    return d > p + 2 && d < e && *d == '[' ? d + 1 : NULL;
}
static bool literal(const char *p, const char *e) {   // digits with an optional u, or nothing
    p = ws(p, e);
    while (p < e && isdigit((unsigned char)*p)) p++;
    if (p < e && (*p == 'u' || *p == 'U')) p++;
    return ws(p, e) == e;
}
// [p, e) with its subscripts guarded; top: a subscript that does not close before the statement ends is left alone
static void guard_range(Out *o, const char *p, const char *e, bool top, uint32_t *n) {
    const char *from = p, *start = p;
    while (p < e) {
        const char *j = (*p == '_' || *p == 'm') ? sub_at(start, p, e) : NULL;
        if (!j) { p++; continue; }
        int depth = 1; const char *k = j;
        while (k < e && depth) {
            char c = *k;
            if (c == '[') depth++;
            else if (c == ']') depth--;
            else if (top && (c == ';' || c == '{' || c == '}' || c == '\n')) break;
            k++;
        }
        put(o, from, (size_t)(j - from)); from = j;
        if (depth) { p = j; continue; }
        const char *xe = k - 1;   // the ']'
        if (literal(j, xe)) put(o, j, (size_t)(xe - j));
        else { puts_(o, "_idm_ix("); guard_range(o, j, xe, false, n); puts_(o, ")"); (*n)++; }
        from = xe; p = xe;
    }
    put(o, from, (size_t)(e - from));
}
char *idm_guard_index(const char *msl, uint32_t *n) {
    *n = 0;
    if (!msl) return NULL;
    static const char mark[] = "using namespace metal;\n";
    const char *at = strstr(msl, mark);
    if (!at) return NULL;
    Out body = {0};
    guard_range(&body, msl, msl + strlen(msl), true, n);
    if (!*n) { free(body.p); return NULL; }
    Out o = {0};
    size_t head = (size_t)(at - msl) + sizeof mark - 1;   // (nothing before the mark holds a subscript: includes only)
    put(&o, body.p, head);
    puts_(&o, "\ntemplate<typename T> static inline __attribute__((always_inline)) T _idm_ix(T i) "
              "{ return (i < T(0) || uint(i) >= 0x80000000u) ? T(0) : i; }\n");
    puts_(&o, body.p + head);
    free(body.p);
    return o.p;
}

// ---------------- SPIRV-Cross's exact-arithmetic helpers ----------------
char *idm_inline_exact(const char *msl, uint32_t *n) {
    *n = 0;
    static const char from[] = "[[clang::optnone]] ", to[] = "static inline __attribute__((always_inline)) ";
    if (!msl || !strstr(msl, from)) return NULL;
    Out o = {0};
    const char *p = msl, *q;
    while ((q = strstr(p, from))) { put(&o, p, (size_t)(q - p)); puts_(&o, to); p = q + sizeof from - 1; (*n)++; }
    puts_(&o, p);
    return o.p;
}
