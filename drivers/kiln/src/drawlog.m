// Kiln: the draw log, for a fault that shows in some frames only (debugging; nothing happens unless IDM_DRAW_LOG is
// set). Ours.
//
//   IDM_DRAW_LOG=<n>   when a file named "drawlog-now" appears in the Logs folder's kiln/ (or IDM_DUMP_DIR; looked for
//                      at every 16th present; removed), the next n frames (1: 64; at most 600) are logged into
//                      "drawlog <program> (<pid>).txt" there, and the picture of each is saved as IDM_SHOT saves it
//                      ("shot ... f<frame> drawlog.png"): to compare a frame that shows the fault with its neighbours.
//
//   IDM_DRAW_LOG_NOW=1 with it: the window opens with the first command instead (a test program that never presents;
//                      it closes after n presents, or never)
//
// The lines, in the order the game's threads made the calls (c: the command buffer):
//   F <frame>              a present: picture f<frame> shows the commands submitted before this line
//   B c                    vkBeginCommandBuffer (or a reset)
//   P c <w>x<h> ...        a render pass begins: its framebuffer's size, each attachment's view, image and format
//   D #<k> c <pipeline>    a draw as recorded: its counts, viewport, scissor, blend constants and stencil reference;
//                          the index buffer (ih: a hash of the indices it reads) and the vertices' range; each vertex
//                          binding (buffer, offset, stride; a hash of the bytes it reads); the push constants; each
//                          set the vertex (v) and the fragment (f) shader use (address, version, slots) and what
//                          the shader names in it, by binding and element (the first four of an array): a buffer
//                          with its offset and a hash of the first 2048 bytes named (b), or the object of another
//                          kind (its letter)
//   N c <text>             another command (copies, clears, indirect draws)
//   S c                    vkQueueSubmit
//   X #<k> <what>          at submit: bytes of draw k that the game has changed since it recorded the draw
// Hashes: FNV-1a, 32 bits, of a copy read through the kernel (memory that cannot be read never faults). Draws of more
// than 60,000 indices, vertex ranges over 1 MB and buffers the CPU cannot read get none ("-").
#import <Metal/Metal.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <pthread.h>
#include <stdarg.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include "idm.h"

volatile bool idm_drawlog_active;
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
static int want = -1;          // frames a window logs; 0: off
static int left;               // frames left in the open window
static char trig[1100], path[1200];
static FILE *out;
static uint32_t draws;

// bytes hashed at recording, looked at again at submit
typedef struct Ent { IdmCmd *ic; uint32_t draw, len, hash; const uint8_t *p; void *keep; char what[12]; } Ent;
#define NENT (1u << 18)
static Ent *ents; static uint32_t nent, ent_over;

static uint32_t fnv(const uint8_t *p, size_t n) { uint32_t h = 2166136261u; for (size_t i = 0; i < n; i++) h = (h ^ p[i]) * 16777619u; return h; }
// A copy of len bytes at p, read through the kernel: memory that cannot be read gives false, not a fault. (A fault
// in the driver under Wine leaves the call with whatever lock it held: a first form of this log read the buffers
// directly under its lock, and The Dark Ages stood still on it.)
#define TMP (1u << 20)
static uint8_t *tmp_buf(void) { static __thread uint8_t *t; if (!t) t = malloc(TMP); return t; }
static bool grab(const uint8_t *p, uint64_t len, uint8_t *to) {
    mach_vm_size_t got = 0;
    return to && len && len <= TMP &&
           mach_vm_read_overwrite(mach_task_self(), (mach_vm_address_t)(uintptr_t)p, len, (mach_vm_address_t)(uintptr_t)to, &got) == KERN_SUCCESS && got == len;
}
static bool hash_at(const uint8_t *p, uint64_t len, uint32_t *h) {
    uint8_t *t = tmp_buf();
    if (!grab(p, len, t)) return false;
    *h = fnv(t, len);
    return true;
}
// where len bytes of a buffer from off on are for the CPU (shortened to what the buffer holds); NULL: nowhere
static const uint8_t *bytes_of(RnBuffer *b, uint64_t off, uint64_t *len, id<MTLBuffer> __unsafe_unretained *mb) {
    if (!b || !b->mtl) return NULL;
    id<MTLBuffer> __unsafe_unretained m = RN_OBJ(id<MTLBuffer>, b->mtl);
    const uint8_t *c = m.contents;
    uint64_t at = b->offset + off, ml = m.length;
    if (!c || at >= ml || off >= b->size) return NULL;
    *len = MIN(*len, MIN(ml - at, b->size - off));
    *mb = m;
    return c + at;
}
static void ent_add(IdmCmd *ic, uint32_t draw, const char *what, const uint8_t *p, uint32_t len, uint32_t hash, void *mtl) {   // (under mu)
    if (!ents) ents = calloc(NENT, sizeof *ents);
    if (!ents || nent == NENT) { ent_over++; return; }
    Ent *e = &ents[nent++];
    e->ic = ic; e->draw = draw; e->len = len; e->hash = hash; e->p = p; e->keep = (void *)CFBridgingRetain(RN_OBJ(id<MTLBuffer>, mtl));
    snprintf(e->what, sizeof e->what, "%s", what);
}
static void ent_drop(IdmCmd *ic, bool check) {   // (under mu) ic NULL: all
    uint32_t n = 0;
    for (uint32_t i = 0; i < nent; i++) {
        Ent *e = &ents[i];
        if (ic && e->ic != ic) { ents[n++] = *e; continue; }
        if (check && out) {
            uint32_t h = 0;
            if (!hash_at(e->p, e->len, &h)) fprintf(out, "X #%u %s %08x unreadable\n", e->draw, e->what, e->hash);
            else if (h != e->hash) fprintf(out, "X #%u %s %08x %08x\n", e->draw, e->what, e->hash, h);
        }
        if (e->keep) CFRelease(e->keep);
    }
    nent = n;
}

static void drawlog_read(void) {
    const char *v = getenv("IDM_DRAW_LOG"), *d = getenv("IDM_DUMP_DIR"), *l = getenv("MGT_LOGS");
    int n = v && *v ? atoi(v) : 0;
    char base[1024] = "";
    if (d && *d) snprintf(base, sizeof base, "%s", d);
    else if (l && *l) snprintf(base, sizeof base, "%s/kiln", l);
    if (n > 0 && !base[0]) { IDM_LOG("IDM_DRAW_LOG: no folder (IDM_DUMP_DIR or the app's Logs folder): off\n"); n = 0; }
    if (n == 1) n = 64;
    if (n > 600) n = 600;
    if (n > 0) {
        mkdir(base, 0755);
        snprintf(trig, sizeof trig, "%s/drawlog-now", base);
        snprintf(path, sizeof path, "%s/drawlog %s (%d).txt", base, idm_program_name(), (int)getpid());
        IDM_LOG("IDM_DRAW_LOG: %d frames are logged once a file named drawlog-now appears in %s (debugging)\n", n, base);
    }
    want = n > 0 ? n : 0;
}
// IDM_DRAW_LOG_NOW=1: open from the library's load on; the file is opened by the first line (under mu)
static bool now_mode;
__attribute__((constructor)) static void drawlog_now(void) {
    const char *v = getenv("IDM_DRAW_LOG"), *n = getenv("IDM_DRAW_LOG_NOW");
    if (v && atoi(v) > 0 && n && !strcmp(n, "1")) { now_mode = true; idm_drawlog_active = true; }
}
static bool ready(void) {   // (under mu)
    if (out || !now_mode) return out != NULL;
    if (want < 0) drawlog_read();
    if (want) { out = fopen(path, "a"); left = want; }
    if (out) fprintf(out, "W from the first command on\n"); else { now_mode = false; idm_drawlog_active = false; }
    return out != NULL;
}
// swap.m, at every present, before the picture to save is chosen
void idm_drawlog_present(uint64_t frame) {
    if (want < 0) drawlog_read();
    if (!want) return;
    if (!idm_drawlog_active) {
        if (frame % 16 || access(trig, F_OK)) return;
        unlink(trig);
        pthread_mutex_lock(&mu);
        if (!out) out = fopen(path, "a");
        if (out) { fprintf(out, "W %d frames after frame %llu\n", want, (unsigned long long)frame); left = want; idm_drawlog_active = true; }
        pthread_mutex_unlock(&mu);
        IDM_LOG("draw log: %d frames from frame %llu on into %s\n", want, (unsigned long long)frame + 1, path);
        return;
    }
    pthread_mutex_lock(&mu);
    if (!ready()) { pthread_mutex_unlock(&mu); return; }
    fprintf(out, "F %llu\n", (unsigned long long)frame);
    idm_shot_ask("drawlog");
    if (--left <= 0) {
        idm_drawlog_active = false; now_mode = false;
        ent_drop(NULL, false);
        fprintf(out, "E %u draws, %u hashes not kept for the look at submit\n", draws, ent_over);
        fflush(out);
        IDM_LOG("draw log: done (%u draws so far)\n", draws);
    }
    pthread_mutex_unlock(&mu);
}
void idm_drawlog_begin(IdmCmd *ic) {
    pthread_mutex_lock(&mu);
    if (ready()) { ent_drop(ic, false); fprintf(out, "B %p\n", (void *)ic); }
    pthread_mutex_unlock(&mu);
}
void idm_drawlog_submit(IdmCmd *ic) {
    pthread_mutex_lock(&mu);
    if (ready()) { ent_drop(ic, true); fprintf(out, "S %p\n", (void *)ic); fflush(out); }
    pthread_mutex_unlock(&mu);
}
void idm_drawlog_note(IdmCmd *ic, const char *fmt, ...) {
    char line[512];
    va_list ap; va_start(ap, fmt); vsnprintf(line, sizeof line, fmt, ap); va_end(ap);
    pthread_mutex_lock(&mu);
    if (ready()) fprintf(out, "N %p %s\n", (void *)ic, line);
    pthread_mutex_unlock(&mu);
}
void idm_drawlog_pass(IdmCmd *ic) {
    const IdmFramebuffer *fb = ic->fb;
    if (!fb) return;
    char line[1024]; int n = 0;
    n += snprintf(line + n, sizeof line - n, "P %p %ux%u", (void *)ic, fb->w, fb->h);
    for (uint32_t i = 0; i < fb->n && i < IDM_ATT * 2 && n < (int)sizeof line - 80; i++) {
        const RnImageView *v = fb->view[i];
        if (v) n += snprintf(line + n, sizeof line - n, " %u:v%p/i%p/f%u", i, (void *)v, (void *)v->image, (unsigned)v->ci.format);
    }
    pthread_mutex_lock(&mu);
    if (ready()) fprintf(out, "%s\n", line);
    pthread_mutex_unlock(&mu);
}
#define LINE 16384
#define A(...) do { if (n < LINE - 1) n += snprintf(line + n, (size_t)(LINE - n), __VA_ARGS__); if (n > LINE - 1) n = LINE - 1; } while (0)
typedef struct Seen { char what[12]; const uint8_t *p; uint32_t len, hash; void *mtl; } Seen;
#define NSEEN 64
#define SEEN(w, p_, len_, h_, m_) do { if (nseen < NSEEN) { Seen *q = &seen[nseen++]; snprintf(q->what, sizeof q->what, "%s", w); q->p = p_; q->len = (uint32_t)(len_); q->hash = h_; q->mtl = (__bridge void *)(m_); } } while (0)
// kind: 'D' vkCmdDraw (count vertices from first), 'I' vkCmdDrawIndexed. The line is made without the lock.
void idm_drawlog_draw(IdmCmd *ic, char kind, uint32_t count, uint32_t inst, uint32_t first, int32_t vo, uint32_t first_inst) {
    const IdmPipeline *ip = ic->gfx;
    static __thread char *line;
    if (!line) line = malloc(LINE);
    uint8_t *tmp = tmp_buf();
    if (!ip || !line || !tmp) return;
    Seen seen[NSEEN]; uint32_t nseen = 0;
    int n = 0;
    uint32_t k = __atomic_add_fetch(&draws, 1, __ATOMIC_RELAXED);
    A("D #%u %p %s %c n=%u inst=%u first=%u vo=%d fi=%u", k, (void *)ic, ip->rn.name, kind, count, inst, first, vo, first_inst);
    A(" vp=%g,%g,%g,%g sc=%d,%d,%u,%u bl=%g,%g,%g,%g sref=%u", ic->vp.x, ic->vp.y, ic->vp.width, ic->vp.height,
      ic->sc.offset.x, ic->sc.offset.y, ic->sc.extent.width, ic->sc.extent.height, ic->blend[0], ic->blend[1], ic->blend[2], ic->blend[3], ic->sref);
    int64_t lo = first, hi = (int64_t)first + count - 1;
    if (kind == 'I') {
        uint32_t isz = ic->ib32 ? 4 : 2;
        uint64_t len = (uint64_t)count * isz; id<MTLBuffer> __unsafe_unretained m = nil;
        const uint8_t *p = count <= 60000 ? bytes_of(ic->ib, ic->ib_off + (uint64_t)first * isz, &len, &m) : NULL;
        A(" ib=%p+%llu/%u", (void *)ic->ib, (unsigned long long)ic->ib_off, isz * 8);
        if (p && len == (uint64_t)count * isz && grab(p, len, tmp)) {
            uint32_t mn = UINT32_MAX, mx = 0;
            for (uint32_t i = 0; i < count; i++) {
                uint32_t x; uint16_t x16;
                if (ic->ib32) memcpy(&x, tmp + 4ull * i, 4); else { memcpy(&x16, tmp + 2ull * i, 2); x = x16; }
                if (x == (ic->ib32 ? UINT32_MAX : 0xffffu)) continue;
                if (x < mn) mn = x;
                if (x > mx) mx = x;
            }
            uint32_t h = fnv(tmp, len);
            A(" ih=%08x", h);
            SEEN("ib", p, len, h, m);
            if (mn <= mx) { lo = (int64_t)mn + vo; hi = (int64_t)mx + vo; } else { lo = 0; hi = -1; }
        } else { A(" ih=-"); lo = 0; hi = -1; }
    }
    A(" v=%lld..%lld", (long long)lo, (long long)hi);
    for (uint32_t i = 0; i < 16; i++) {
        if (!(ip->vb_used >> i & 1)) continue;
        RnBuffer *b = ic->vb[i].b; uint32_t stride = ip->vb_stride[i];
        int64_t a = ip->vb_inst[i] ? first_inst : lo, z = ip->vb_inst[i] ? (int64_t)first_inst + inst - 1 : hi;
        A(" vb%u=%p+%llu/%u%s", i, (void *)b, (unsigned long long)ic->vb[i].off, stride, ip->vb_inst[i] ? "i" : "");
        uint64_t len = a >= 0 && z >= a ? (uint64_t)(z - a + 1) * stride : 0, asked = len; id<MTLBuffer> __unsafe_unretained m = nil;
        const uint8_t *p = len && len <= TMP ? bytes_of(b, ic->vb[i].off + (uint64_t)a * stride, &len, &m) : NULL;
        uint32_t h = 0;
        if (p && hash_at(p, len, &h)) {
            A(":%08x%s", h, len < asked ? "(short)" : "");
            char what[12]; snprintf(what, sizeof what, "vb%u", i);
            SEEN(what, p, len, h, m);
        } else A(":-");
    }
    uint32_t np = 64;
    while (np && !ic->push[np - 1]) np--;
    A(" push=");
    for (uint32_t i = 0; i < np; i++) A("%s%x", i ? "," : "", ic->push[i]);
    // the sets: what the vertex (v) and fragment (f) shaders name in the sets they use, as the draw's argument buffers
    // do (a set or slot no shader uses may be one that is gone: never looked at)
    for (int g = 0; g < 2; g++) {
        const RnShaderInfo *si = ip->rn.stage[g ? RN_FRAG : RN_VERT];
        for (uint32_t s = 0; si && s < RN_SETS; s++) {
            if (si->set_index[s] < 0 || !si->set_size[s]) continue;
            RnSet *set = ic->gfx_sets[s];
            const RnSetLayout *l = set ? set->layout : NULL;
            if (!l) continue;
            A(" %c%u=%p/v%llu/n%u[", g ? 'f' : 'v', s, (void *)set, (unsigned long long)set->version, set->nslot);
            for (uint32_t f = 0; f < si->nfield; f++) {
                const RnField *fl = &si->field[f];
                if (fl->set != s || fl->kind == 'z' || fl->kind == 'd') continue;
                uint32_t base = rn_slot_of(l, fl->binding, 0, set->nslot);
                if (base == UINT32_MAX) continue;
                uint32_t cnt = MIN(MIN(fl->count, set->nslot - base), 4u);
                for (uint32_t e = 0; e < cnt; e++) {
                    const RnSlot *sl = &set->slot[base + e];
                    if (!sl->obj) continue;
                    if (fl->kind != 'b' && fl->kind != 'B') { A(" %u.%u:%c%p", fl->binding, e, fl->kind, sl->obj); continue; }
                    uint32_t dyn = 0;
                    if (sl->type == VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER_DYNAMIC || sl->type == VK_DESCRIPTOR_TYPE_STORAGE_BUFFER_DYNAMIC) {
                        uint32_t di = e;   // Vulkan orders the dynamic offsets by binding number, then element
                        for (uint32_t i = 0; i < l->nbind && l->bind[i].binding < fl->binding; i++)
                            if (l->bind[i].descriptorType == VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER_DYNAMIC || l->bind[i].descriptorType == VK_DESCRIPTOR_TYPE_STORAGE_BUFFER_DYNAMIC)
                                di += l->bind[i].descriptorCount;
                        if (di < 16) dyn = ic->gfx_dyn[s][di];
                    }
                    RnBuffer *b = sl->obj;
                    uint64_t off = sl->offset + dyn, len = MIN(sl->range, 2048ull); id<MTLBuffer> __unsafe_unretained m = nil;
                    const uint8_t *p = bytes_of(b, off, &len, &m);
                    A(" %u.%u:b%p+%llu", fl->binding, e, (void *)b, (unsigned long long)off);
                    uint32_t h = 0;
                    if (p && hash_at(p, len, &h)) {
                        A(":%08x", h);
                        char what[12]; snprintf(what, sizeof what, "%c%u.%u.%u", g ? 'f' : 'v', s, fl->binding, e);
                        SEEN(what, p, len, h, m);
                    } else A(":-");
                }
            }
            A(" ]");
        }
    }
    pthread_mutex_lock(&mu);
    if (ready()) {
        fprintf(out, "%s\n", line);
        for (uint32_t i = 0; i < nseen; i++) ent_add(ic, k, seen[i].what, seen[i].p, seen[i].len, seen[i].hash, seen[i].mtl);
    }
    pthread_mutex_unlock(&mu);
}
