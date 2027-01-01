// Kiln: a ray tracing pipeline's program. Upstream (DOOM Eternal Recomp, rn_rt.m) traces with one kernel made at
// build time from every ray tracing shader of the game; here each pipeline gets its own, made from its stages when the
// game creates it: every distinct stage (module, entry point, specialization) is rewritten and converted (rtconv.cpp),
// the modules are joined into one Metal source, and that is compiled in the background. Traces are skipped until the
// kernel is ready (rn_rt.m), as upstream's are until its library's kernel is.
#import <Metal/Metal.h>
#include <stdatomic.h>
#include <sys/stat.h>
#include "idm.h"
#include "conv.h"

typedef struct Stage { IdmShader *mod; char *entry; IdmConvSpec spec[64]; uint32_t nspec; } Stage;
typedef struct IdmRtProgram {
    uint32_t nstage; int *mod_of;          // per stage of the pipeline: its module index
    uint32_t nmod; Stage *mods;            // per module
    RnShaderInfo *info;                    // per module, filled before the kernel is published
    IdmConvBind bind[512]; uint32_t nbind;
    void *_Atomic pso;                     // id<MTLComputePipelineState>, retained (published last)
    uint64_t t0;
    uint32_t id;
} IdmRtProgram;

static _Atomic uint32_t n_prog;

// IDM_RT_SAVE=<folder> (IDM_LOG=1: Logs/kiln/rt; 0: off): each ray tracing pipeline's modules as the converter gets them, for offline tests
// of the conversion: rt-<id>/<k>.spv, <k>.spec (IdmConvSpec[]), <k>.entry, binds
// (IdmConvBind[]), and kernel.metal with error.txt when Metal refuses the joined source. Stays on this Mac.
static void rt_save(IdmRtProgram *p, const char *name, const void *data, size_t n) {
    const char *d = getenv("IDM_RT_SAVE"), *logs = getenv("MGT_LOGS");
    char dflt[1024];
    if ((!d || !*d) && idm_detail && logs && *logs) { snprintf(dflt, sizeof dflt, "%s/kiln/rt", logs); d = dflt; }   // IDM_LOG=1: <MGT_LOGS>/kiln/rt
    if (!d || !*d || !strcmp(d, "0")) return;
    char path[1200]; snprintf(path, sizeof path, "%s/rt-%u", d, p->id); mkdir(d, 0755); mkdir(path, 0755);
    snprintf(path, sizeof path, "%s/rt-%u/%s", d, p->id, name);
    FILE *f = fopen(path, "wb"); if (f) { fwrite(data, 1, n, f); fclose(f); }
}
static void build(IdmRtProgram *p) {
    @autoreleasepool {
        uint64_t t0 = rn_now();
        IdmRtGlue *g = idm_rt_glue_new(), *gtry = NULL;   // gtry: the stages after a failed one, converted only to report them
        RnShaderInfo *info = calloc(p->nmod, sizeof *info);
        bool ok = true; uint32_t nfail = 0;
        rt_save(p, "binds", p->bind, sizeof *p->bind * p->nbind);
        for (uint32_t k = 0; k < p->nmod; k++) {
            Stage *s = &p->mods[k];
            char nm[32];
            snprintf(nm, sizeof nm, "%u.spv", k); rt_save(p, nm, s->mod->spirv, 4 * s->mod->words);
            snprintf(nm, sizeof nm, "%u.spec", k); rt_save(p, nm, s->spec, sizeof *s->spec * s->nspec);
            snprintf(nm, sizeof nm, "%u.entry", k); rt_save(p, nm, s->entry, strlen(s->entry));
            IdmConvIn in = {s->mod->spirv, s->mod->words, s->mod->hash, s->entry, RN_COMP, p->bind, p->nbind, s->spec, s->nspec};
            IdmConvOut out; char *err = NULL;
            if (!ok) {
                if (!gtry) gtry = idm_rt_glue_new();
                if (idm_rt_glue_add(gtry, &in, &out, &err) < 0) {
                    nfail++;
                    IDM_LOG("rt: pipeline %u: stage %016llx (%s) not converted either: %.600s\n", p->id, (unsigned long long)s->mod->hash, s->entry, err ? err : "?");
                    idm_save_failed_spirv(s->mod->hash, s->entry, 99, err, s->mod->spirv, s->mod->words);
                }
                free(err); idm_convert_free(&out);
                continue;
            }
            int idx = idm_rt_glue_add(g, &in, &out, &err);
            if (idx != (int)k) {
                nfail++;
                IDM_LOG("rt: pipeline %u: stage %016llx (%s) not converted: %.600s\n", p->id, (unsigned long long)s->mod->hash, s->entry, err ? err : "?");
                idm_save_failed_spirv(s->mod->hash, s->entry, 99, err, s->mod->spirv, s->mod->words);   // stage 99: ray tracing
                ok = false;
            } else {
                RnShaderInfo *si = &info[k];
                si->hash = s->mod->hash; si->stage = RN_COMP; si->push_index = out.push_index; si->rt_index = (int)k + 1;
                for (int i = 0; i < RN_SETS; i++) { si->set_index[i] = out.set_index[i]; si->set_size[i] = out.set_size[i]; }
                si->nfield = out.nfield;
                si->field = malloc(sizeof *si->field * (out.nfield ? out.nfield : 1));
                for (uint32_t i = 0; i < out.nfield; i++)
                    si->field[i] = (RnField){out.field[i].set, out.field[i].kind, out.field[i].binding, out.field[i].offset, out.field[i].count};
            }
            free(err);
            idm_convert_free(&out);
        }
        if (gtry) idm_rt_glue_free(gtry);
        if (nfail) IDM_LOG("rt: pipeline %u: %u of %u modules not converted\n", p->id, nfail, p->nmod);
        char *err = NULL;
        char *src = ok ? idm_rt_glue_source(g, &err) : NULL;
        idm_rt_glue_free(g);
        if (ok && !src) { IDM_LOG("rt: pipeline %u: no Metal source: %.400s\n", p->id, err ? err : "?"); ok = false; }
        free(err);
        uint64_t t1 = rn_now();
        const char *dump = getenv("IDM_MSL_DUMP");   // (debugging: the shader conversion's folder, as shader.m's)
        if (src && dump && *dump) {
            char path[1024]; snprintf(path, sizeof path, "%s/rt-pipeline-%u.metal", dump, p->id);
            FILE *f = fopen(path, "w"); if (f) { fputs(src, f); fclose(f); }
        }
        id<MTLComputePipelineState> pso = nil;
        if (ok) {
            MTLCompileOptions *o = [MTLCompileOptions new];
            o.languageVersion = MTLLanguageVersion3_1;
            idm_math_mode((__bridge void *)o);
            NSError *e = nil;
            id<MTLDevice> d = RN_OBJ(id<MTLDevice>, rn_gpu.mtl);
            id<MTLLibrary> lib = [d newLibraryWithSource:@(src) options:o error:&e];
            id<MTLFunction> fn = [lib newFunctionWithName:@"rt_main"];
            if (fn) pso = [d newComputePipelineStateWithFunction:fn error:&e];
            if (!pso) {
                const char *why = e.localizedDescription.UTF8String ?: "no rt_main";
                IDM_LOG("rt: pipeline %u: the ray tracing kernel did not compile: %.1500s\n", p->id, why);
                rt_save(p, "kernel.metal", src, strlen(src)); rt_save(p, "error.txt", why, strlen(why));
            }
        }
        free(src);
        if (!pso) { for (uint32_t k = 0; k < p->nmod; k++) free(info[k].field); free(info); return; }
        p->info = info;
        atomic_store_explicit(&p->pso, (__bridge_retained void *)pso, memory_order_release);
        IDM_LOG("rt: pipeline %u: kernel ready, %u modules (converted in %.2f s, compiled in %.2f s; %.2f s after the pipeline was made)\n",
                p->id, p->nmod, (t1 - t0) / 1e9, (rn_now() - t1) / 1e9, (rn_now() - p->t0) / 1e9);
    }
}

void *idm_rt_program(const VkRayTracingPipelineCreateInfoKHR *ci) {
    IdmRtProgram *p = calloc(1, sizeof *p);
    p->id = ++n_prog; p->t0 = rn_now();
    p->nstage = ci->stageCount;
    p->mod_of = calloc(ci->stageCount ? ci->stageCount : 1, sizeof *p->mod_of);
    p->mods = calloc(ci->stageCount ? ci->stageCount : 1, sizeof *p->mods);
    p->nbind = idm_layout_binds((const IdmPipelineLayout *)ci->layout, p->bind, 512);
    for (uint32_t i = 0; i < ci->stageCount; i++) {
        const VkPipelineShaderStageCreateInfo *st = &ci->pStages[i];
        Stage s = {(IdmShader *)st->module, (char *)(st->pName ? st->pName : "main")};
        s.nspec = idm_spec_values(st->pSpecializationInfo, s.spec, 64);
        int k = -1;
        for (uint32_t j = 0; j < p->nmod && k < 0; j++)
            if (p->mods[j].mod == s.mod && !strcmp(p->mods[j].entry, s.entry) && p->mods[j].nspec == s.nspec &&
                !memcmp(p->mods[j].spec, s.spec, sizeof *s.spec * s.nspec)) k = (int)j;
        if (k < 0 && s.mod) { k = (int)p->nmod++; s.entry = strdup(s.entry); p->mods[k] = s; }
        p->mod_of[i] = k;
    }
    IDM_LOG("rt: pipeline %u: %u stages, %u modules, %u groups; converting and compiling in the background\n",
            p->id, ci->stageCount, p->nmod, ci->groupCount);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ build(p); });
    return p;
}
int idm_rt_module_of(void *prog, uint32_t stage) { IdmRtProgram *p = prog; return p && stage < p->nstage ? p->mod_of[stage] : -1; }
uint32_t idm_rt_nmod(void *prog) { IdmRtProgram *p = prog; return p ? p->nmod : 0; }
void *idm_rt_pso(void *prog) { IdmRtProgram *p = prog; return p ? atomic_load_explicit(&p->pso, memory_order_acquire) : NULL; }
const RnShaderInfo *idm_rt_info(void *prog, uint32_t k) {
    IdmRtProgram *p = prog;
    return p && k < p->nmod && idm_rt_pso(p) ? &p->info[k] : NULL;
}
