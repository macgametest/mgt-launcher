// Tessellation (Vulkan's control and evaluation stages) on Metal 4, whose render encoder draws no patches. The vertex and
// the control stage run as compute kernels that write buffers (convert.cpp's ST_TVERT, ST_TESC), our own tessellator
// (tess_msl.h) makes each patch's triangles, and the evaluation stage is an ordinary vertex function that looks its patch
// and coordinate up (ST_TESE). Here: the pipelines; the draw is in cmd.m (tess_draw). Triangle patches only.
#import <Metal/Metal.h>
#include "idm.h"
#include "tess_msl.h"
#define dev() RN_OBJ(id<MTLDevice>, rn_gpu.mtl)
void *idm_tess_kernel(int k) {   // 0 prep, 1 count, 2 sum, 3 emit
    static id<MTLComputePipelineState> ps[4]; static dispatch_once_t once;
    dispatch_once(&once, ^{
        MTLCompileOptions *o = [MTLCompileOptions new]; o.languageVersion = MTLLanguageVersion3_0;
        NSError *e = nil; id<MTLLibrary> l = [dev() newLibraryWithSource:@(idm_tess_msl) options:o error:&e];
        static const char *const n[4] = {"prep", "count", "sum", "emit"};
        for (int i = 0; i < 4 && l; i++) ps[i] = [dev() newComputePipelineStateWithFunction:[l newFunctionWithName:@(n[i])] error:&e];
        if (!ps[0] || !ps[1] || !ps[2] || !ps[3]) IDM_LOG("tessellation: the kernels failed: %s\n", e.localizedDescription.UTF8String ?: "?");
    });
    return ps[0] && ps[1] && ps[2] && ps[3] ? (__bridge void *)ps[k] : NULL;
}
static void modes(const IdmShader *s, IdmTess *t, bool *tri, bool *other) {   // OpExecutionMode: either stage may name them
    for (size_t i = 5; s && i < s->words;) {
        uint32_t n = s->spirv[i] >> 16, op = s->spirv[i] & 0xffff;
        if (!n || i + n > s->words) break;
        if (op == 16 && n >= 3)
            switch (s->spirv[i + 2]) {
            case 1: t->spacing = 0; break;   case 2: t->spacing = 1; break;   case 3: t->spacing = 2; break;   // equal, fractional even, fractional odd
            case 4: t->ccw = 0; break;       case 5: t->ccw = 1; break;
            case 10: case 24: case 25: *other = true; break;   // point mode, quads, isolines
            case 22: *tri = true; break;
            case 26: if (n >= 4) t->op = s->spirv[i + 3]; break;
            }
        if (op == 54) break;   // (the first function: no modes after it)
        i += n;
    }
}
static uint32_t size_at(NSArray<id<MTLBinding>> *bs, uint32_t index) {
    for (id<MTLBinding> b in bs) if (b.type == MTLBindingTypeBuffer && b.index == index) return (uint32_t)((id<MTLBufferBinding>)b).bufferDataSize;
    return 0;
}
void idm_tess_free(IdmTess *t) {
    if (!t) return;
    if (t->vs_pso) rn_defer_release(t->vs_pso);
    if (t->cs_pso) rn_defer_release(t->cs_pso);
    idm_shader_info_free(t->vs); idm_shader_info_free(t->cs);
    free(t);
}
// the stages before the evaluation stage; *points: its patch's control points. NULL: not a tessellation Kiln draws (said once)
IdmTess *idm_tess_new(const VkGraphicsPipelineCreateInfo *ci, const IdmPipelineLayout *layout, const char *name) {
    const VkPipelineShaderStageCreateInfo *v = NULL, *c = NULL, *e = NULL;
    for (uint32_t i = 0; i < ci->stageCount; i++) {
        const VkPipelineShaderStageCreateInfo *s = &ci->pStages[i];
        if (s->stage == VK_SHADER_STAGE_VERTEX_BIT) v = s;
        else if (s->stage == VK_SHADER_STAGE_TESSELLATION_CONTROL_BIT) c = s;
        else if (s->stage == VK_SHADER_STAGE_TESSELLATION_EVALUATION_BIT) e = s;
    }
    if (!v || !c || !e || !ci->pTessellationState || !idm_tess_kernel(0)) return NULL;
    IdmTess *t = calloc(1, sizeof *t); bool tri = false, other = false;
    t->cp = ci->pTessellationState->patchControlPoints;
    modes((IdmShader *)c->module, t, &tri, &other); modes((IdmShader *)e->module, t, &tri, &other);
    if (!tri || other || !t->op || !t->cp) { IDM_ONCE(8, "pipeline %s: tessellation of another kind than triangles: not drawn\n", name); free(t); return NULL; }
    if (ci->pVertexInputState && ci->pVertexInputState->vertexAttributeDescriptionCount) {   // (a kernel would need Metal's stage-in; no game asked for it yet)
        IDM_ONCE(8, "pipeline %s: tessellation with vertex attributes: not drawn\n", name); free(t); return NULL; }
    void *vf = NULL, *cf = NULL; IdmMeshStage ms;
    t->vs = idm_mesh_stage((IdmShader *)v->module, v->pName, IDM_TVERT, 0, v->pSpecializationInfo, layout, &vf, &ms);
    t->cs = idm_mesh_stage((IdmShader *)c->module, c->pName, IDM_TESC, (int)t->op, c->pSpecializationInfo, layout, &cf, &ms);
    id<MTLFunction> vfn = (__bridge_transfer id<MTLFunction>)vf, cfn = (__bridge_transfer id<MTLFunction>)cf;
    NSError *err = nil; MTLComputePipelineReflection *vr = nil, *cr = nil;
    MTLPipelineOption want = MTLPipelineOptionBindingInfo | MTLPipelineOptionBufferTypeInfo;
    id<MTLComputePipelineState> vp = vfn ? [dev() newComputePipelineStateWithFunction:vfn options:want reflection:&vr error:&err] : nil;
    id<MTLComputePipelineState> cp = cfn ? [dev() newComputePipelineStateWithFunction:cfn options:want reflection:&cr error:&err] : nil;
    if (vp) t->vs_pso = RN_RETAIN(vp);
    if (cp) t->cs_pso = RN_RETAIN(cp);
    if (vp && cp) {
        t->vsize = size_at(vr.bindings, 28); t->csize = size_at(cr.bindings, 28);
        uint32_t in = size_at(cr.bindings, 22);
        // the group of the control stage holds whole patches (its barriers wait for a patch's points)
        t->vs_group = (uint32_t)MIN(vp.maxTotalThreadsPerThreadgroup, 64u);
        t->cs_group = (uint32_t)MIN(cp.maxTotalThreadsPerThreadgroup, 96u) / t->op * t->op;
        if (t->vsize && t->csize && (!in || in == t->vsize) && !size_at(cr.bindings, 27) && t->cs_group) return t;
        IDM_ONCE(8, "pipeline %s: tessellation: the stages do not fit (%u bytes a vertex, %u read; %u a control point; values of a whole patch %u): not drawn\n",
                 name, t->vsize, in, t->csize, size_at(cr.bindings, 27));
    } else IDM_ONCE(8, "pipeline %s: tessellation: %s\n", name, err.localizedDescription.UTF8String ?: "a stage was not made");
    idm_tess_free(t);
    return NULL;
}
