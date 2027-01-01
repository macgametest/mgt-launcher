// Debugging aids for a wrong picture whose cause no single switch found (DOOM: The Dark Ages, 2026-12-11). Each is
// off unless its variable is set; with none set, a call here reads one flag and returns.
//
// The memory log (IDM_LOG=1; IDM_MEM_LOG=0: off): what the game binds where.
// - "alias": an image bound over a live image (the same memory, overlapping ranges: what
//   VK_NV_dedicated_allocation_image_aliasing allows, or plain memory aliasing). Kiln makes each image a Metal texture
//   of its own at that place, and clears a new one that is a render target or written by shaders (rn_zero_texture):
//   the image under it loses its contents then.
// - "new targets": a frame after the first 600 in which the game binds a render target or an image shaders write (it
//   makes those at its start; one made in play, as for an effect, is cleared by Kiln at bind).
// - "sparse": the binds into sparse buffers, counted without a limit (the renderer's own count stops at 4,096 live
//   ranges): memory mapped at a second place while its first mapping lives (moved), a range given other memory
//   without an unbind (rebound), and a buffer or image bound to memory that also backs sparse pages. Kiln backs a
//   sparse buffer whole, so such memory does not share its contents with the buffer's pages.
//
// The slot ledger (IDM_TABLE_LOG=1): for each slot of a large table (a set of 4,096 slots and more), the view the game
// last wrote there, its image's format and size, and the frame; a view destroyed since leaves the slot stale. Every
// 600 frames: the slots holding a view, the stale ones, those written since the last report.
//
// The probe buffer (with IDM_MSL_LOAD; IDM_PROBE_BUF=0: off): a buffer at fragment buffer index IDM_PROBE_INDEX on
// every render pass, for a hand-edited shader to report through:
//     struct idm_probe_t { atomic_uint count; uint cap; uint frame; uint pad; uint rec[1]; };
//     ..., device idm_probe_t& idm_probe [[buffer(30)]], ...
//     uint i = atomic_fetch_add_explicit(&idm_probe.count, 1u, memory_order_relaxed);
//     if (i < idm_probe.cap) { idm_probe.rec[i * 8u + 0u] = kind; idm_probe.rec[i * 8u + 1u] = slot_a; ... }
// A record is 8 words: a kind, two table slots (0xffffffff: none), five values of the shader's choice. Each frame
// Kiln logs the new records, equal ones (the first four words) as one line with their number, the two slots joined
// with the ledger.
#import <Metal/Metal.h>
#include <pthread.h>
#include "idm.h"

static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
static _Atomic uint32_t frame_now;
static uint64_t t_start;
static double secs(void) { return (rn_now() - t_start) / 1e9; }

// ---------------- a pointer map (open addressing; a removed key leaves a mark) ----------------
typedef struct { void **k, **v; uint32_t cap, live, used; } PMap;
#define PM_GONE ((void *)1)
static uint32_t pm_slot(const PMap *m, void *key) { return (uint32_t)(((uintptr_t)key * 0x9E3779B97F4A7C15ull) >> 32) & (m->cap - 1); }
static void *pm_get(const PMap *m, void *key) {
    if (!m->cap) return NULL;
    for (uint32_t i = pm_slot(m, key);; i = (i + 1) & (m->cap - 1)) {
        if (m->k[i] == key) return m->v[i];
        if (!m->k[i]) return NULL;
    }
}
static void pm_put(PMap *m, void *key, void *val);
static void pm_grow(PMap *m) {
    PMap n = {0};
    n.cap = m->cap ? (m->live * 4 >= m->cap ? m->cap * 2 : m->cap) : 1024;   // (marks only: the same size, cleaned)
    n.k = calloc(n.cap, sizeof *n.k); n.v = calloc(n.cap, sizeof *n.v);
    for (uint32_t i = 0; i < m->cap; i++) if (m->k[i] && m->k[i] != PM_GONE) pm_put(&n, m->k[i], m->v[i]);
    free(m->k); free(m->v);
    *m = n;
}
static void pm_put(PMap *m, void *key, void *val) {
    if (!m->cap || (uint64_t)(m->used + 1) * 2 > m->cap) pm_grow(m);
    uint32_t free_at = UINT32_MAX;
    for (uint32_t i = pm_slot(m, key);; i = (i + 1) & (m->cap - 1)) {
        if (m->k[i] == key) { m->v[i] = val; return; }
        if (m->k[i] == PM_GONE) { if (free_at == UINT32_MAX) free_at = i; continue; }
        if (!m->k[i]) {
            if (free_at == UINT32_MAX) { free_at = i; m->used++; }
            m->k[free_at] = key; m->v[free_at] = val; m->live++;
            return;
        }
    }
}
static void *pm_del(PMap *m, void *key) {
    if (!m->cap) return NULL;
    for (uint32_t i = pm_slot(m, key);; i = (i + 1) & (m->cap - 1)) {
        if (m->k[i] == key) { void *v = m->v[i]; m->k[i] = PM_GONE; m->v[i] = NULL; m->live--; return v; }
        if (!m->k[i]) return NULL;
    }
}

// ---------------- the memory log ----------------
static int mem_on(void) {
    static int on = -1;
    if (on < 0) {
        const char *e = getenv("IDM_MEM_LOG");
        on = idm_detail && !(e && *e == '0');
        if (!t_start) t_start = rn_now();
        if (on) IDM_LOG("memory log on (IDM_LOG=1): images bound over live images (\"alias\"), sparse binds that move or share memory (\"sparse\")\n");
    }
    return on;
}
typedef struct { void *obj; uint64_t off, size; uint32_t kind, frame; uint32_t fmt, w, h, d, mips, layers, usage; } Place;   // (an image's facts kept: the record may outlive it)
typedef struct { Place *p; uint32_t n, cap, nsparse; } MemRec;
static PMap mems;
typedef struct { void *buf, *mem; uint64_t r, mo, sz; } SpRange;
static SpRange *sp; static uint32_t nsp, capsp;
static uint64_t sp_binds, sp_unbinds, sp_moved, sp_rebound, sp_bytes, sp_shared, sp_image_binds;
static uint64_t n_alias, n_alias_frame;
static struct { uint32_t n, fmt, w, h, usage; } targets_frame;   // render targets and shader-written images bound this frame
typedef struct { uint64_t key; uint32_t n; } AliasKind;
static AliasKind alias_kinds[64]; static uint32_t n_alias_kinds;

static MemRec *mem_rec(void *mem, bool make) {
    MemRec *r = pm_get(&mems, mem);
    if (!r && make) { r = calloc(1, sizeof *r); pm_put(&mems, mem, r); }
    return r;
}
static const char *usage_words(VkImageUsageFlags u, char *out, size_t n) {
    snprintf(out, n, "%s%s%s%s%s", u & VK_IMAGE_USAGE_SAMPLED_BIT ? " sampled" : "", u & VK_IMAGE_USAGE_STORAGE_BIT ? " storage" : "",
             u & VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT ? " colour-target" : "", u & VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT ? " depth-target" : "",
             u & (VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT) ? " copy" : "");
    return out;
}
static void alias_note(const RnImage *im, uint64_t off, const RnMemory *m, const Place *old) {
    n_alias++; n_alias_frame++;
    uint64_t key = ((uint64_t)im->ci.format << 48) ^ ((uint64_t)old->fmt << 32) ^ ((uint64_t)im->ci.extent.width << 20) ^
                   ((uint64_t)im->ci.extent.height << 8) ^ ((uint64_t)old->w << 44) ^ ((uint64_t)old->h << 4) ^ im->ci.usage;
    AliasKind *k = NULL;
    for (uint32_t i = 0; i < n_alias_kinds && !k; i++) if (alias_kinds[i].key == key) k = &alias_kinds[i];
    if (!k && n_alias_kinds < 64) { k = &alias_kinds[n_alias_kinds++]; k->key = key; k->n = 0; }
    if (!k || k->n++ >= 8) return;   // (each kind eight times in full; after that the frame's line counts them)
    char ua[96], ub[96];
    bool cleared = (im->ci.usage & (VK_IMAGE_USAGE_STORAGE_BIT | VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT)) && im->ci.samples == 1;
    IDM_LOG("alias: frame %u (%.1f s): image %p (format %d, %ux%ux%u, %u mips, %u layers, flags 0x%x,%s; %llu bytes) bound at %llu of "
            "memory %p (%llu bytes) over live image %p (format %d, %ux%ux%u, %u mips, %u layers,%s; %llu bytes at %llu, bound at frame %u)%s\n",
            frame_now, secs(), (void *)im, im->ci.format, im->ci.extent.width, im->ci.extent.height, im->ci.extent.depth, im->ci.mipLevels,
            im->ci.arrayLayers, im->ci.flags, usage_words(im->ci.usage, ua, sizeof ua), (unsigned long long)im->size, (unsigned long long)off,
            (void *)m, (unsigned long long)m->size, old->obj, (int)old->fmt, old->w, old->h, old->d,
            old->mips, old->layers, usage_words(old->usage, ub, sizeof ub), (unsigned long long)old->size,
            (unsigned long long)old->off, old->frame, cleared ? "; Kiln cleared the new one at bind" : "");
}
// a buffer (kind 0) or image (kind 1) was bound to memory
void idm_place_note(int kind, void *obj, void *mem, uint64_t off, uint64_t size) {
    if (!mem_on() || !obj || !mem) return;
    pthread_mutex_lock(&mu);
    MemRec *r = mem_rec(mem, true);
    if (kind == 1)
        for (uint32_t i = 0; i < r->n; i++)
            if (r->p[i].kind == 1 && r->p[i].obj != obj && r->p[i].off < off + size && off < r->p[i].off + r->p[i].size) { alias_note(obj, off, mem, &r->p[i]); break; }
    if (r->nsparse)
        for (uint32_t t = 0; t < nsp; t++)
            if (sp[t].mem == mem && sp[t].mo < off + size && off < sp[t].mo + sp[t].sz) {
                sp_shared++;
                IDM_ONCE(40, "sparse: frame %u: %s %p (%llu bytes) bound at %llu of memory %p, which backs pages of sparse buffer %p "
                         "(its 0x%llx + 0x%llx): Kiln's sparse buffer does not share that memory's contents\n", frame_now,
                         kind ? "an image" : "a buffer", obj, (unsigned long long)size, (unsigned long long)off, mem, sp[t].buf,
                         (unsigned long long)sp[t].r, (unsigned long long)sp[t].sz);
                break;
            }
    if (r->n == r->cap) { r->cap = r->cap ? r->cap * 2 : 8; r->p = realloc(r->p, r->cap * sizeof *r->p); }
    Place pl = {obj, off, size, (uint32_t)kind, frame_now};
    if (kind == 1) {
        const RnImage *im = obj;
        pl.fmt = im->ci.format; pl.w = im->ci.extent.width; pl.h = im->ci.extent.height; pl.d = im->ci.extent.depth;
        pl.mips = im->ci.mipLevels; pl.layers = im->ci.arrayLayers; pl.usage = im->ci.usage;
        if (pl.usage & (VK_IMAGE_USAGE_STORAGE_BIT | VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT) && !targets_frame.n++) {
            targets_frame.fmt = pl.fmt; targets_frame.w = pl.w; targets_frame.h = pl.h; targets_frame.usage = pl.usage;
        }
    }
    r->p[r->n++] = pl;
    pthread_mutex_unlock(&mu);
}
void idm_place_gone(void *obj, void *mem) {
    if (!mem_on() || !obj || !mem) return;
    pthread_mutex_lock(&mu);
    MemRec *r = mem_rec(mem, false);
    for (uint32_t i = 0; r && i < r->n; i++) if (r->p[i].obj == obj) { r->p[i] = r->p[--r->n]; break; }
    pthread_mutex_unlock(&mu);
}
void idm_place_mem_gone(void *mem) {
    if (!mem_on() || !mem) return;
    pthread_mutex_lock(&mu);
    MemRec *r = pm_del(&mems, mem);
    if (r) {
        if (r->nsparse) for (uint32_t t = 0; t < nsp;) { if (sp[t].mem == mem) sp[t] = sp[--nsp]; else t++; }
        free(r->p); free(r);
    }
    pthread_mutex_unlock(&mu);
}
void idm_sparse_note(uint32_t n, const VkBindSparseInfo *bi) {
    if (!mem_on()) return;
    pthread_mutex_lock(&mu);
    for (uint32_t i = 0; i < n; i++) {
        sp_image_binds += bi[i].imageOpaqueBindCount + bi[i].imageBindCount;
        for (uint32_t j = 0; j < bi[i].bufferBindCount; j++) {
            void *b = (void *)bi[i].pBufferBinds[j].buffer;
            const VkSparseMemoryBind *mb = bi[i].pBufferBinds[j].pBinds;
            for (uint32_t k = 0; b && k < bi[i].pBufferBinds[j].bindCount; k++) {
                void *m = (void *)mb[k].memory;
                uint64_t r = mb[k].resourceOffset, sz = mb[k].size, mo = mb[k].memoryOffset;
                bool moved = false, rebound = false;
                for (uint32_t t = 0; t < nsp;) {
                    bool same_range = sp[t].buf == b && sp[t].r < r + sz && r < sp[t].r + sp[t].sz;
                    bool same_mem = m && sp[t].mem == m && sp[t].mo < mo + sz && mo < sp[t].mo + sp[t].sz;
                    if (same_mem && !(sp[t].buf == b && sp[t].r - sp[t].mo == r - mo)) moved = true;
                    if (same_range) {
                        if (m && (sp[t].mem != m || sp[t].r - sp[t].mo != r - mo)) rebound = true;
                        MemRec *o = mem_rec(sp[t].mem, false);
                        if (o && o->nsparse) o->nsparse--;
                        sp[t] = sp[--nsp];
                    } else t++;
                }
                if (m) {
                    if (nsp == capsp) { capsp = capsp ? capsp * 2 : 4096; sp = realloc(sp, capsp * sizeof *sp); }
                    sp[nsp++] = (SpRange){b, m, r, mo, sz};
                    MemRec *mr = mem_rec(m, true);
                    mr->nsparse++; sp_binds++; sp_bytes += sz;
                    for (uint32_t q = 0; q < mr->n; q++)
                        if (mr->p[q].off < mo + sz && mo < mr->p[q].off + mr->p[q].size) {
                            sp_shared++;
                            IDM_ONCE(40, "sparse: frame %u: sparse buffer %p's 0x%llx + 0x%llx bound to memory %p at 0x%llx, where %s %p "
                                     "(%llu bytes at %llu) is bound too: Kiln's sparse buffer does not share that memory's contents\n",
                                     frame_now, b, (unsigned long long)r, (unsigned long long)sz, m, (unsigned long long)mo,
                                     mr->p[q].kind ? "image" : "buffer", mr->p[q].obj, (unsigned long long)mr->p[q].size, (unsigned long long)mr->p[q].off);
                            break;
                        }
                } else sp_unbinds++;
                sp_moved += moved; sp_rebound += rebound;
                if (moved || rebound)
                    IDM_ONCE(40, "sparse: frame %u: buffer %p 0x%llx + 0x%llx <- memory %p at 0x%llx:%s%s\n", frame_now, b, (unsigned long long)r,
                             (unsigned long long)sz, m, (unsigned long long)mo, moved ? " MOVED (that memory is mapped at another place too)" : "",
                             rebound ? " REBOUND (the range had other memory, no unbind between)" : "");
            }
        }
    }
    pthread_mutex_unlock(&mu);
}

// ---------------- the slot ledger ----------------
int idm_ledger_on(void) {
    static int on = -1;
    if (on < 0) {
        const char *e = getenv("IDM_TABLE_LOG");
        on = e && *e == '1';
        if (!t_start) t_start = rn_now();
        if (on) IDM_LOG("IDM_TABLE_LOG=1: the slot ledger of the large tables is kept (what the game wrote into each slot; stale slots every 600 frames)\n");
    }
    return on;
}
typedef struct { void *view; uint32_t serial, frame, ifmt, vfmt; uint16_t w, h, swz; uint8_t mips, base, layers, pad; } LSlot;
typedef struct { RnSet *set; uint32_t nslot, big_first, big_count, big_binding, used_frame; uint64_t writes, writes_said; LSlot *s; } Ledger;
#define NLEDGER 64
static Ledger led[NLEDGER];
static PMap views;            // view record -> serial << 1 | live
static uint32_t view_serial;

// the ids Metal gives views' textures (what a table holds for the GPU): whose each is now and whose it was before
typedef struct { void *tex; uint32_t live, made, gone, pmade, pgone; uint16_t w, h, pw, ph; uint8_t mips, pmips, had; } IdRec;   // (frames + 1; live: views
                                                                                                    // sharing the texture, an image's own for a whole view)
static PMap ids;              // texture id -> IdRec *
static PMap view_ids;         // view record -> its texture's id
static uint64_t n_id_again, n_id_twice;
static void id_words(uint64_t tid, char *out, size_t n) {
    const IdRec *r = tid ? pm_get(&ids, (void *)(uintptr_t)tid) : NULL;
    if (!tid) snprintf(out, n, "no texture");
    else if (!r) snprintf(out, n, "of no view the ledger saw made");
    else if (r->gone) snprintf(out, n, "a %ux%u view's of %u mips, made at frame %u, destroyed at frame %u", r->w, r->h, r->mips, r->made - 1, r->gone - 1);
    else snprintf(out, n, "a live %ux%u view's of %u mips, made at frame %u", r->w, r->h, r->mips, r->made - 1);
}
void idm_ledger_view(void *view, int made) {
    if (!idm_ledger_on() || !view) return;
    uint64_t tid = 0; uint32_t w = 0, h = 0, mips = 0; void *tp = NULL;
    if (made) {
        tp = __atomic_load_n(&((RnImageView *)view)->tex, __ATOMIC_ACQUIRE);
        id<MTLTexture> t = RN_OBJ(id<MTLTexture>, tp);
        if (t) { tid = t.gpuResourceID._impl; w = (uint32_t)MIN(t.width, 65535ul); h = (uint32_t)MIN(t.height, 65535ul); mips = (uint32_t)MIN(t.mipmapLevelCount, 255ul); }
    }
    pthread_mutex_lock(&mu);
    pm_put(&views, view, (void *)(uintptr_t)((uint64_t)++view_serial << 1 | (made ? 1 : 0)));
    if (made && tid) {
        IdRec *r = pm_get(&ids, (void *)(uintptr_t)tid);
        if (!r) { r = calloc(1, sizeof *r); if (r) pm_put(&ids, (void *)(uintptr_t)tid, r); }
        else if (r->live && r->tex == tp) { r->live++; r = NULL; }   // (another view sharing the texture)
        else {
            if (r->live) n_id_twice++; else n_id_again++;
            r->pw = r->w; r->ph = r->h; r->pmips = r->mips; r->pmade = r->made; r->pgone = r->gone; r->had = 1;
        }
        if (r) { r->tex = tp; r->live = 1; r->w = (uint16_t)w; r->h = (uint16_t)h; r->mips = (uint8_t)mips; r->made = frame_now + 1; r->gone = 0; }
        pm_put(&view_ids, view, (void *)(uintptr_t)tid);
    } else if (!made) {
        uint64_t was = (uint64_t)(uintptr_t)pm_del(&view_ids, view);
        IdRec *r = was ? pm_get(&ids, (void *)(uintptr_t)was) : NULL;
        if (r && r->live && !--r->live) r->gone = frame_now + 1;
    }
    pthread_mutex_unlock(&mu);
}
static Ledger *ledger_of(RnSet *set, bool make) {
    Ledger *free_l = NULL;
    for (int i = 0; i < NLEDGER; i++) {
        if (led[i].set == set) { if (led[i].nslot == set->nslot) return &led[i]; free(led[i].s); led[i] = (Ledger){0}; }   // (the address given to another set)
        if (!led[i].set && !free_l) free_l = &led[i];
    }
    if (!make || !free_l) { if (make) IDM_ONCE(1, "table ledger: more than %d large tables, the rest not kept\n", NLEDGER); return NULL; }
    const RnSetLayout *l = set->layout;
    uint32_t big = 0;
    for (uint32_t b = 1; b < l->nbind; b++) if (l->bind[b].descriptorCount > l->bind[big].descriptorCount) big = b;
    *free_l = (Ledger){.set = set, .nslot = set->nslot, .big_first = l->first[big], .big_count = l->bind[big].descriptorCount,
                       .big_binding = l->bind[big].binding, .s = calloc(set->nslot, sizeof(LSlot))};
    IDM_LOG("table ledger: set %p: %u slots in %u bindings; the largest is binding %u, %u slots (of type %d)\n", (void *)set, set->nslot,
            l->nbind, free_l->big_binding, free_l->big_count, l->bind[big].descriptorType);
    return free_l;
}
static bool image_type(VkDescriptorType t) {
    return t == VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE || t == VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER || t == VK_DESCRIPTOR_TYPE_STORAGE_IMAGE ||
           t == VK_DESCRIPTOR_TYPE_INPUT_ATTACHMENT;
}
static void ledger_snap(Ledger *L, uint32_t slot) {
    const RnSlot *sl = &L->set->slot[slot];
    LSlot e = {.frame = frame_now};
    const RnImageView *v = image_type(sl->type) ? sl->obj : NULL;
    if (v) {
        e.view = (void *)v;
        e.serial = (uint32_t)((uintptr_t)pm_get(&views, (void *)v) >> 1);
        const RnImage *im = v->image;
        e.vfmt = v->ci.format;
        e.swz = (uint16_t)(v->ci.components.r | v->ci.components.g << 3 | v->ci.components.b << 6 | v->ci.components.a << 9);
        e.base = (uint8_t)v->ci.subresourceRange.baseMipLevel;
        if (im) {
            e.ifmt = im->ci.format; e.w = (uint16_t)MIN(im->ci.extent.width, 65535u); e.h = (uint16_t)MIN(im->ci.extent.height, 65535u);
            uint32_t lc = v->ci.subresourceRange.levelCount;
            e.mips = (uint8_t)(lc == VK_REMAINING_MIP_LEVELS ? im->ci.mipLevels - e.base : lc);
            e.layers = (uint8_t)MIN(im->ci.arrayLayers, 255u);
        }
    }
    L->s[slot] = e; L->writes++;
}
static void ledger_range(RnSet *set, uint32_t binding, uint32_t first, uint32_t count) {
    if (!set || set->nslot < 4096) return;
    pthread_mutex_lock(&mu);
    Ledger *L = ledger_of(set, true);
    const RnSetLayout *l = set->layout;
    for (uint32_t b = 0; L && b < l->nbind; b++)
        if (l->bind[b].binding == binding) {
            if (image_type(l->bind[b].descriptorType))
                for (uint32_t k = 0; k < count && l->first[b] + first + k < set->nslot; k++) ledger_snap(L, l->first[b] + first + k);
            break;
        }
    pthread_mutex_unlock(&mu);
}
// after the renderer has carried the writes out: the slots are read back from the set
void idm_ledger_writes(uint32_t nw, const VkWriteDescriptorSet *w, uint32_t nc, const VkCopyDescriptorSet *c) {
    if (!idm_ledger_on()) return;
    for (uint32_t i = 0; i < nw; i++) if (image_type(w[i].descriptorType)) ledger_range((RnSet *)w[i].dstSet, w[i].dstBinding, w[i].dstArrayElement, w[i].descriptorCount);
    for (uint32_t i = 0; i < nc; i++) ledger_range((RnSet *)c[i].dstSet, c[i].dstBinding, c[i].dstArrayElement, c[i].descriptorCount);
}
void idm_ledger_sets_gone(uint32_t n, const VkDescriptorSet *s) {
    if (!idm_ledger_on() || !s) return;
    pthread_mutex_lock(&mu);
    for (uint32_t i = 0; i < n; i++)
        for (int k = 0; k < NLEDGER; k++) if (led[k].set && (void *)led[k].set == (void *)s[i]) { free(led[k].s); led[k] = (Ledger){0}; }
    pthread_mutex_unlock(&mu);
}
// a draw was recorded with this large table (cmd.m, when it looks the table up)
void idm_ledger_used(void *set) {
    if (!idm_ledger_on()) return;
    pthread_mutex_lock(&mu);
    for (int k = 0; k < NLEDGER; k++) if ((void *)led[k].set == set) led[k].used_frame = frame_now;
    pthread_mutex_unlock(&mu);
}
static bool slot_stale(const LSlot *e) {
    return e->view && (uintptr_t)pm_get(&views, e->view) != ((uintptr_t)e->serial << 1 | 1);
}
// what the ledgers say about element `el` of the large binding (mu held): one line per table that differs
static void ledger_describe(const char *what, uint32_t el) {
    const void *said[4]; uint32_t said_serial[4]; int nsaid = 0;
    for (int pass = 0; pass < 2; pass++)   // (the tables draws used lately first)
        for (int k = 0; k < NLEDGER && nsaid < 4; k++) {
            const Ledger *L = &led[k];
            if (!L->set || (pass == 0) != (frame_now - L->used_frame < 600) || el >= L->big_count) continue;
            const LSlot *e = &L->s[L->big_first + el];
            bool dup = false;
            for (int q = 0; q < nsaid; q++) if (said[q] == e->view && said_serial[q] == e->serial) dup = true;
            if (dup) continue;
            said[nsaid] = e->view; said_serial[nsaid] = e->serial; nsaid++;
            if (!e->view) {
                if (e->frame) IDM_LOG("probe:   %s %u in table %p: the game's last write there (frame %u) gave no view\n", what, el, (void *)L->set, e->frame);
                else IDM_LOG("probe:   %s %u in table %p: never written\n", what, el, (void *)L->set);
                continue;
            }
            char now[160] = "";
            if (!slot_stale(e)) {   // (the Metal texture in the view's record now)
                void *tp = __atomic_load_n(&((RnImageView *)e->view)->tex, __ATOMIC_ACQUIRE);
                id<MTLTexture> t = RN_OBJ(id<MTLTexture>, tp);
                if (t) snprintf(now, sizeof now, "; Metal texture now: format %lu, %lux%lu, %lu mips, type %lu", (unsigned long)t.pixelFormat,
                                (unsigned long)t.width, (unsigned long)t.height, (unsigned long)t.mipmapLevelCount, (unsigned long)t.textureType);
                else snprintf(now, sizeof now, "; NO Metal texture in the view's record now");
            }
            IDM_LOG("probe:   %s %u in table %p: view %p of an image of format %d, %ux%u, as format %d, mips %u+%u, %u layers, swizzle %d %d %d %d, "
                    "written at frame %u%s%s\n", what, el, (void *)L->set, e->view, e->ifmt, e->w, e->h, e->vfmt, e->base, e->mips, e->layers,
                    e->swz & 7, e->swz >> 3 & 7, e->swz >> 6 & 7, e->swz >> 9 & 7, e->frame,
                    slot_stale(e) ? "; STALE: that view was destroyed since" : "", now);
            // the same slot as the GPU is given it: the id of the view's texture, whose that id was before, and what the
            // copies of this table the GPU reads (cmd.m: one per shader layout) hold there
            if (L->set->slot[L->big_first + el].obj != e->view)
                IDM_LOG("probe:     the set holds ANOTHER view there now (%p): a write the ledger did not see\n", L->set->slot[L->big_first + el].obj);
            if (!slot_stale(e)) {
                id<MTLTexture> t = RN_OBJ(id<MTLTexture>, __atomic_load_n(&((RnImageView *)e->view)->tex, __ATOMIC_ACQUIRE));
                uint64_t tid = t ? t.gpuResourceID._impl : 0;
                const IdRec *r = tid ? pm_get(&ids, (void *)(uintptr_t)tid) : NULL;
                char was[160] = "", oth[200] = "", cop[320];
                if (r && r->had) snprintf(was, sizeof was, "; that id was a %ux%u view's of %u mips before (made at frame %u, destroyed at frame %u)",
                                          r->pw, r->ph, r->pmips, r->pmade - 1, r->pgone ? r->pgone - 1 : 0);
                uint32_t differ = 0, behind = 0; uint64_t other = 0;
                int n = idm_big_peek(L->set, L->big_binding, el, tid, &differ, &behind, &other);
                if (n < 0) snprintf(cop, sizeof cop, "the GPU's copies of the table: being written now, not read");
                else if (!differ) snprintf(cop, sizeof cop, "the GPU's %d copies of the table all hold it", n);
                else {
                    id_words(other, oth, sizeof oth);
                    snprintf(cop, sizeof cop, "of the GPU's %d copies of the table %u hold ANOTHER id (%u of them not written since the set last changed, %u WRITTEN SINCE); "
                             "the first: 0x%llx, %s", n, differ, behind, differ - behind, (unsigned long long)other, oth);
                }
                IDM_LOG("probe:     its texture's id 0x%llx (made at frame %u)%s; %s\n", (unsigned long long)tid, r ? r->made - 1 : 0, was, cop);
            }
        }
    if (!nsaid) IDM_LOG("probe:   %s %u: in no large table of the ledger%s\n", what, el, idm_ledger_on() ? "" : " (IDM_TABLE_LOG=1 not set)");
}

// ---------------- the probe buffer ----------------
#define PROBE_CAP 65536u
typedef struct { _Atomic uint32_t count; uint32_t cap, frame, pad; uint32_t rec[PROBE_CAP][8]; } ProbeBuf;
static void *probe_buf;
void *idm_probe_buffer(void) {
    static int on = -1;
    if (on < 0) {
        pthread_mutex_lock(&mu);
        if (on < 0) {
            const char *ld = getenv("IDM_MSL_LOAD"), *e = getenv("IDM_PROBE_BUF");
            int v = ld && *ld && !(e && *e == '0') && !rn_m4;
            if (!t_start) t_start = rn_now();
            if (v) {
                id<MTLBuffer> b = [RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newBufferWithLength:sizeof(ProbeBuf) options:MTLResourceStorageModeShared];
                if (b) {
                    ((ProbeBuf *)b.contents)->cap = PROBE_CAP; b.label = @"kiln probe";
                    probe_buf = RN_RETAIN(b);
                    IDM_LOG("probe buffer on (IDM_MSL_LOAD): %u records of 8 words at fragment buffer index %d of every render pass\n", PROBE_CAP, IDM_PROBE_INDEX);
                } else v = 0;
            }
            on = v;
        }
        pthread_mutex_unlock(&mu);
    }
    return probe_buf;
}
static void probe_drain(uint32_t frame) {
    if (!probe_buf) return;
    ProbeBuf *p = RN_OBJ(id<MTLBuffer>, probe_buf).contents;
    p->frame = frame;
    static uint32_t last; static uint64_t lines, total;
    static struct { uint32_t w[4], frame; } seen[256]; static uint32_t nseen;
    uint32_t c0 = p->count, c = MIN(c0, PROBE_CAP);
    if (c > last) {
        static struct { const uint32_t *r; uint32_t n; } g[256]; uint32_t ng = 0, more = 0;   // (the present thread only)
        for (uint32_t i = last; i < c; i++) {
            const uint32_t *r = p->rec[i];
            uint32_t k = 0;
            while (k < ng && memcmp(g[k].r, r, 16)) k++;
            if (k < ng) g[k].n++; else if (ng < 256) { g[ng].r = r; g[ng].n = 1; ng++; } else more++;
        }
        total += c - last;
        pthread_mutex_lock(&mu);
        for (uint32_t k = 0, said = 0; k < ng && said < 24 && lines < 20000; k++) {
            const uint32_t *r = g[k].r;
            bool recent = false;   // (the same four words within the last 120 frames: not again)
            for (uint32_t q = 0; q < MIN(nseen, 256u); q++) if (!memcmp(seen[q].w, r, 16) && frame - seen[q].frame < 120) recent = true;
            if (recent) continue;
            memcpy(seen[nseen % 256].w, r, 16); seen[nseen % 256].frame = frame; nseen++;
            said++; lines++;
            float f[5]; memcpy(f, r + 3, sizeof f);
            IDM_LOG("probe: frame %u (%.1f s): kind %u, slots %d and %d, values 0x%x 0x%x 0x%x 0x%x 0x%x (as floats %g %g %g %g %g); %u records%s\n",
                    frame, secs(), r[0], (int)r[1], (int)r[2], r[3], r[4], r[5], r[6], r[7], f[0], f[1], f[2], f[3], f[4], g[k].n,
                    more ? " (and more kinds this frame)" : "");
            if (r[1] != UINT32_MAX) ledger_describe("slot", r[1]);
            if (r[2] != UINT32_MAX && r[2] != r[1]) ledger_describe("slot", r[2]);
        }
        pthread_mutex_unlock(&mu);
    }
    last = c;
    if (c >= PROBE_CAP / 2) { p->count = 0; last = 0; }   // (records the GPU is writing now may be lost)
    if (frame % 600 == 0 && total) IDM_LOG("probe: %llu records so far, %llu lines\n", (unsigned long long)total, (unsigned long long)lines);
}

static void ledger_report(uint32_t frame);
// ---------------- each frame (swap.m, at present) ----------------
void idm_diag_frame(uint64_t frame) {
    frame_now = (uint32_t)frame;
    if (idm_probe_buffer()) probe_drain((uint32_t)frame);
    if (mem_on()) {
        pthread_mutex_lock(&mu);
        static uint64_t alias_lines, last_alias, last_sp[5];
        if (n_alias_frame && alias_lines++ < 3000)
            IDM_LOG("alias: frame %u (%.1f s): %llu images bound over live images\n", (uint32_t)frame, secs(), (unsigned long long)n_alias_frame);
        n_alias_frame = 0;
        // a game makes its render targets at its start and when the picture's size changes: one made in play is worth a line
        static uint64_t target_lines;
        if (targets_frame.n && frame > 600 && target_lines++ < 3000) {
            char u[96];
            IDM_LOG("new targets: frame %u (%.1f s): %u render targets or shader-written images bound (the first: format %d, %ux%u,%s)\n",
                    (uint32_t)frame, secs(), targets_frame.n, (int)targets_frame.fmt, targets_frame.w, targets_frame.h,
                    usage_words(targets_frame.usage, u, sizeof u));
        }
        targets_frame.n = 0;
        if (frame % 600 == 0) {
            if (n_alias != last_alias) IDM_LOG("alias: %llu images bound over live images so far (%llu in the last 600 frames), %u kinds\n",
                                               (unsigned long long)n_alias, (unsigned long long)(n_alias - last_alias), n_alias_kinds);
            last_alias = n_alias;
            uint64_t s[5] = {sp_binds, sp_unbinds, sp_moved, sp_rebound, sp_shared};
            if (memcmp(s, last_sp, sizeof s))
                IDM_LOG("sparse: %llu binds (%.1f MB), %llu unbinds, %llu moved, %llu rebound, %u ranges live (no limit); %llu times memory "
                        "shared with a buffer or image; %llu image binds\n", (unsigned long long)sp_binds, sp_bytes / 1048576.0,
                        (unsigned long long)sp_unbinds, (unsigned long long)sp_moved, (unsigned long long)sp_rebound, nsp,
                        (unsigned long long)sp_shared, (unsigned long long)sp_image_binds);
            memcpy(last_sp, s, sizeof s);
        }
        pthread_mutex_unlock(&mu);
    }
    if (idm_ledger_on() && frame % 600 == 0) ledger_report((uint32_t)frame);
}
// at device destroy: what a run without presents (a test program) would never log
void idm_diag_end(void) {
    if (probe_buf) probe_drain(frame_now);
    if (idm_ledger_on()) ledger_report(frame_now);
    if (mem_on() && (n_alias || sp_binds || sp_unbinds))
        IDM_LOG("at device destroy: %llu images bound over live images; sparse: %llu binds, %llu unbinds, %llu moved, %llu rebound, %llu times "
                "memory shared with a buffer or image\n", (unsigned long long)n_alias, (unsigned long long)sp_binds, (unsigned long long)sp_unbinds,
                (unsigned long long)sp_moved, (unsigned long long)sp_rebound, (unsigned long long)sp_shared);
}
static void ledger_report(uint32_t frame) {
    pthread_mutex_lock(&mu);
    for (int k = 0; k < NLEDGER; k++) {
        Ledger *L = &led[k];
        if (!L->set) continue;
        uint32_t held = 0, stale = 0, recent = 0;
        for (uint32_t i = 0; i < L->nslot; i++) {
            const LSlot *e = &L->s[i];
            if (!e->view) continue;
            held++; stale += slot_stale(e); recent += frame - e->frame < 600;
        }
        IDM_LOG("table ledger: set %p: %u of %u slots hold a view, %u of them a view destroyed since (stale), %u written in the last 600 "
                "frames (%llu slot writes); last looked up by a draw %u frames ago\n", (void *)L->set, held, L->nslot, stale, recent,
                (unsigned long long)(L->writes - L->writes_said), frame - L->used_frame);
        L->writes_said = L->writes;
        uint32_t copies, fresh; uint64_t bad;
        if (idm_big_audit(L->set, &copies, &fresh, &bad))
            IDM_LOG("table ledger: set %p: the GPU has %u copies of it (one per shader layout), %u written since the set last changed; in those "
                    "%llu elements differ from the set's%s\n", (void *)L->set, copies, fresh, (unsigned long long)bad, bad ? " (THE GPU'S COPY IS NOT THE SET)" : "");
        else IDM_LOG("table ledger: set %p: its copies are being written now, not compared\n", (void *)L->set);
    }
    if (idm_big_other())
        IDM_LOG("table ledger: %llu times so far a table's copy was written for a shader that has the table at another set number\n", (unsigned long long)idm_big_other());
    if (n_id_again || n_id_twice)
        IDM_LOG("table ledger: Metal gave a destroyed view's id to a new view %llu times so far%s\n", (unsigned long long)n_id_again,
                n_id_twice ? "; AN ID OF A LIVE VIEW WAS GIVEN TO ANOTHER TEXTURE" : "");
    pthread_mutex_unlock(&mu);
}
