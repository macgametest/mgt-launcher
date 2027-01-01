// SPIR-V to Metal source, in the process (convert.cpp: SPIRV-Cross). The same conversion as the recomp's build-time
// tools/shaders.py, which made the manifest the renderer binds by: Metal 3, tier-2 argument buffers (one 8-byte value
// per element: a GPU address, texture or sampler resource ID, in declaration order), entry point s_<hash>, vertex y
// flipped. Plain C: shader.m reads it.
#pragma once
#include <stdint.h>
#include <stddef.h>

// a vertex shader's draw info: {draw index, 0, count address} (convert.cpp, cmd.m's draw_info)
#define IDM_DRAW_INFO_INDEX 18

typedef struct IdmConvBind { uint32_t set, binding, count, type; } IdmConvBind;   // the pipeline layout's bindings
typedef struct IdmConvSpec { uint32_t id; uint32_t size; uint64_t value; } IdmConvSpec;   // specialization constants

typedef struct IdmConvIn {
    const uint32_t *spirv; size_t words;
    uint64_t hash;                  // names the entry point s_<hash>
    const char *entry;
    int stage;                      // RN_VERT, RN_FRAG, RN_COMP, IDM_TASK, IDM_MESH
    const IdmConvBind *bind; uint32_t nbind;
    const IdmConvSpec *spec; uint32_t nspec;
    int rt;                         // a ray tracing stage rewritten as compute (rtconv.cpp): set 7 discrete (the shader
                                    // record), rt_* names kept, specialization constants as plain constants
    int first;                      // a mesh or task stage that is its pipeline's first (an NV one gets idm_draw: nvmesh.cpp)
} IdmConvIn;

typedef struct IdmConvField { uint8_t set; uint8_t kind; uint16_t binding; uint32_t offset, count; } IdmConvField;
typedef struct IdmConvOut {
    char *msl;                      // malloc'd
    char *error;                    // malloc'd, when the conversion failed
    int push_index;                 // -1: none
    int set_index[8];               // buffer index of the set's argument buffer, -1: unused
    uint32_t set_size[8];
    IdmConvField *field; uint32_t nfield;   // malloc'd
    uint32_t wg[3];
    uint32_t unparsed;              // argument buffer members that are not resources (counted as 8 bytes, left 0)
    uint32_t widened;               // arrays declared smaller than their binding, sized from the layout
    uint32_t draw_id;               // a vertex shader that reads gl_DrawID (SPIRV-Cross's spvDrawIndex)
    uint32_t draw_info;             // a vertex shader that skips draws past a count draw's count (convert.cpp)
    uint32_t rq_fields;             // ray queries' custom index / hit group offset readings rewritten (rq_instance_fields)
    struct { uint32_t id; char type; uint32_t value; } konst[64];   // every specialization constant: Metal function
    uint32_t nkonst;                                                // constant values (type b, i, u, f)
    int nv;                         // an NV mesh or task shader, rewritten as EXT's (nvmesh.cpp)
    int draw_index;                 // its idm_draw {count, first} buffer index, -1: none
    int frag_size;                  // fragment size / invocation count built-ins read as 1x1 and 1 (convert.cpp)
    uint32_t per_vertex;            // a fragment shader's inputs read per corner of the triangle (pervtx.cpp): Metal 4.0
    uint32_t minmax;                // samples whose sampler's min/max mode is followed in the shader (convert.cpp's minmax_pass)
    uint32_t guarded, guard_left;   // stores into storage buffers guarded against their bound range, and left as they
                                    // are (convert.cpp's guard_writes); fields 'z' (the size table) and 'd' (the counter)
    uint32_t spare;                 // 0 (the end of 1.83's structure, there as padding)
    // New fields here, at the end, and never one changed or taken out: the files of the cache hold this structure, and an
    // older file's missing fields read 0 (convcache.cpp)
} IdmConvOut;

#ifdef __cplusplus
extern "C" {
#endif
int idm_convert(const IdmConvIn *in, IdmConvOut *out);   // 0: done
// min/max samplers done in the shader (convert.cpp's minmax_pass): on for every conversion from now; off for
// this thread's conversions (a source that did not compile with it); samples rewritten and shaders with any
void idm_convert_minmax(int on);
void idm_convert_minmax_skip(int skip);
void idm_convert_minmax_stats(uint64_t out[2]);
void idm_convert_free(IdmConvOut *out);
// the cache of converted shaders (IDM_SHADER_CACHE): read from it, saved to it, files found damaged or foreign
void idm_convert_cache_stats(uint64_t out[3]);
// ray tracing stages (rtconv.cpp): each stage added becomes a module of one Metal source with the kernel rt_main
typedef struct IdmRtGlue IdmRtGlue;
IdmRtGlue *idm_rt_glue_new(void);
// a stage's SPIR-V (in: as for idm_convert; stage and rt are set here): its module index, or -1 with *err (malloc'd).
// out: its argument buffers, as idm_convert gives them (the caller frees it with idm_convert_free)
int idm_rt_glue_add(IdmRtGlue *g, const IdmConvIn *in, IdmConvOut *out, char **err);
char *idm_rt_glue_source(IdmRtGlue *g, char **err);   // the whole Metal source (malloc'd), NULL with *err
void idm_rt_glue_free(IdmRtGlue *g);
#ifdef __cplusplus
}
#endif
