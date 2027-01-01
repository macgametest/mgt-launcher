// Shader modules, pipeline layouts, render passes, framebuffers and pipelines (rn_pipeline.m's graphics() and
// rn_compute_create, from the API's create infos: shaders converted here instead of a prebuilt library, the render
// pass's subpass for the target formats, Vulkan's dynamic states).
#import <Metal/Metal.h>
#include <pthread.h>
#include <stdatomic.h>
#include "idm.h"

static id<MTLDevice> dev(void) { return RN_OBJ(id<MTLDevice>, rn_gpu.mtl); }

// ---------------- shader modules ----------------
VkResult VKAPI_CALL idm_CreateShaderModule(VkDevice d, const VkShaderModuleCreateInfo *ci, const VkAllocationCallbacks *a, VkShaderModule *out) {
    (void)d; (void)a;
    IdmShader *s = calloc(1, sizeof *s);
    s->words = ci->codeSize / 4;
    s->spirv = malloc(ci->codeSize);
    memcpy(s->spirv, ci->pCode, ci->codeSize);
    uint64_t h = 0xcbf29ce484222325ull;
    const uint8_t *p = (const uint8_t *)ci->pCode;
    for (size_t i = 0; i < ci->codeSize; i++) { h ^= p[i]; h *= 0x100000001b3ull; }
    s->hash = h;
    // id Tech 6's particle counter reset: a plain store raced by other workgroups' atomics becomes atomic (spvfix.c)
    if (!getenv("IDM_NO_SPVFIX")) {
        size_t words = 0; int fixed = 0;
        uint32_t *fx = spv_fix_atomic_resets(s->spirv, s->words, &words, &fixed);
        if (fx) {
            free(s->spirv); s->spirv = fx; s->words = words;
            IDM_ONCE(8, "shader %016llx: %d store(s) beside atomics made atomic (particle counter reset)\n", (unsigned long long)h, fixed);
        }
    }
    *out = (VkShaderModule)s;
    return VK_SUCCESS;
}
void VKAPI_CALL idm_DestroyShaderModule(VkDevice d, VkShaderModule m, const VkAllocationCallbacks *a) {
    (void)d; (void)a;
    IdmShader *s = (IdmShader *)m;
    if (s) { free(s->spirv); free(s); }
}

// ---------------- pipeline layouts ----------------
VkResult VKAPI_CALL idm_CreatePipelineLayout(VkDevice d, const VkPipelineLayoutCreateInfo *ci, const VkAllocationCallbacks *a, VkPipelineLayout *out) {
    (void)d; (void)a;
    IdmPipelineLayout *l = calloc(1, sizeof *l);
    l->nset = MIN(ci->setLayoutCount, (uint32_t)RN_SETS);
    if (ci->setLayoutCount > RN_SETS) IDM_ONCE(4, "a pipeline layout with %u sets (%d are taken)\n", ci->setLayoutCount, RN_SETS);
    for (uint32_t i = 0; i < l->nset; i++) {
        RnSetLayout *s = (RnSetLayout *)ci->pSetLayouts[i];
        l->set[i] = s;
        for (uint32_t b = 0; s && b < s->nbind; b++)
            if (s->bind[b].descriptorType == VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER_DYNAMIC || s->bind[b].descriptorType == VK_DESCRIPTOR_TYPE_STORAGE_BUFFER_DYNAMIC)
                l->ndyn[i] += s->bind[b].descriptorCount;
    }
    *out = (VkPipelineLayout)l;
    return VK_SUCCESS;
}
void VKAPI_CALL idm_DestroyPipelineLayout(VkDevice d, VkPipelineLayout l, const VkAllocationCallbacks *a) {
    (void)d; (void)a;
    // pipelines keep a pointer to their layout (Vulkan lets a layout go first): kept
    (void)l;
}

// ---------------- pipeline caches: none (each stage is converted once per process, macOS keeps the compiled code) ----
VkResult VKAPI_CALL idm_CreatePipelineCache(VkDevice d, const VkPipelineCacheCreateInfo *ci, const VkAllocationCallbacks *a, VkPipelineCache *out) {
    (void)d; (void)ci; (void)a;
    *out = (VkPipelineCache)calloc(1, 16);
    return VK_SUCCESS;
}
void VKAPI_CALL idm_DestroyPipelineCache(VkDevice d, VkPipelineCache c, const VkAllocationCallbacks *a) { (void)d; (void)a; free((void *)c); }
VkResult VKAPI_CALL idm_GetPipelineCacheData(VkDevice d, VkPipelineCache c, size_t *size, void *data) {
    (void)d; (void)c; (void)data;
    *size = 0;
    return VK_SUCCESS;
}
VkResult VKAPI_CALL idm_MergePipelineCaches(VkDevice d, VkPipelineCache dst, uint32_t n, const VkPipelineCache *src) {
    (void)d; (void)dst; (void)n; (void)src;
    return VK_SUCCESS;
}

// ---------------- render passes and framebuffers ----------------
VkResult VKAPI_CALL idm_CreateRenderPass(VkDevice d, const VkRenderPassCreateInfo *ci, const VkAllocationCallbacks *a, VkRenderPass *out) {
    (void)d; (void)a;
    IdmRenderPass *p = calloc(1, sizeof *p);
    p->natt = MIN(ci->attachmentCount, (uint32_t)(IDM_ATT * 2));
    memcpy(p->att, ci->pAttachments, sizeof *p->att * p->natt);
    p->depth = VK_ATTACHMENT_UNUSED;
    for (int i = 0; i < 8; i++) p->color[i] = p->resolve[i] = VK_ATTACHMENT_UNUSED;
    if (ci->subpassCount > 1) IDM_ONCE(8, "a render pass with %u subpasses (the first is drawn)\n", ci->subpassCount);
    if (ci->subpassCount) {
        const VkSubpassDescription *sp = &ci->pSubpasses[0];
        if (sp->inputAttachmentCount) IDM_ONCE(4, "a subpass with input attachments\n");
        p->ncolor = MIN(sp->colorAttachmentCount, 8u);
        p->info.ncolor = p->ncolor;
        for (uint32_t i = 0; i < p->ncolor; i++) {
            uint32_t k = sp->pColorAttachments[i].attachment;
            p->color[i] = k < p->natt ? k : VK_ATTACHMENT_UNUSED;
            p->info.color[i] = k < p->natt ? rn_mtl_format(p->att[k].format) : 0;
            if (k < p->natt) p->samples = MAX(p->samples, (uint32_t)p->att[k].samples);
            if (sp->pResolveAttachments) {
                uint32_t r = sp->pResolveAttachments[i].attachment;
                p->resolve[i] = r < p->natt ? r : VK_ATTACHMENT_UNUSED;
            }
        }
        if (sp->pDepthStencilAttachment && sp->pDepthStencilAttachment->attachment < p->natt) {
            p->depth = sp->pDepthStencilAttachment->attachment;
            p->info.depth = rn_mtl_format(p->att[p->depth].format);
            p->samples = MAX(p->samples, (uint32_t)p->att[p->depth].samples);
        }
    }
    for (uint32_t i = 0; i < ci->dependencyCount; i++) {
        const VkSubpassDependency *dp = &ci->pDependencies[i];
        if (dp->srcSubpass == VK_SUBPASS_EXTERNAL) p->dep_in |= dp->dstStageMask;
        else if (dp->dstSubpass == VK_SUBPASS_EXTERNAL) p->dep_out |= dp->dstStageMask;
    }
    if (!p->samples) p->samples = 1;
    *out = (VkRenderPass)p;
    return VK_SUCCESS;
}
void VKAPI_CALL idm_DestroyRenderPass(VkDevice d, VkRenderPass p, const VkAllocationCallbacks *a) { (void)d; (void)a; free((void *)p); }
void VKAPI_CALL idm_GetRenderAreaGranularity(VkDevice d, VkRenderPass p, VkExtent2D *g) { (void)d; (void)p; *g = (VkExtent2D){1, 1}; }

VkResult VKAPI_CALL idm_CreateFramebuffer(VkDevice d, const VkFramebufferCreateInfo *ci, const VkAllocationCallbacks *a, VkFramebuffer *out) {
    (void)d; (void)a;
    IdmFramebuffer *f = calloc(1, sizeof *f);
    f->n = MIN(ci->attachmentCount, (uint32_t)(IDM_ATT * 2));
    if (ci->flags & VK_FRAMEBUFFER_CREATE_IMAGELESS_BIT) IDM_ONCE(4, "an imageless framebuffer\n");
    for (uint32_t i = 0; i < f->n && !(ci->flags & VK_FRAMEBUFFER_CREATE_IMAGELESS_BIT); i++) f->view[i] = (RnImageView *)ci->pAttachments[i];
    f->w = ci->width; f->h = ci->height; f->layers = ci->layers ? ci->layers : 1;
    *out = (VkFramebuffer)f;
    return VK_SUCCESS;
}
void VKAPI_CALL idm_DestroyFramebuffer(VkDevice d, VkFramebuffer f, const VkAllocationCallbacks *a) { (void)d; (void)a; free((void *)f); }

// ---------------- the Vulkan to Metal tables (rn_pipeline.m) ----------------
static MTLVertexFormat vertex_format(VkFormat f) {
    switch (f) {
    case VK_FORMAT_R32_SFLOAT: return MTLVertexFormatFloat;
    case VK_FORMAT_R32G32_SFLOAT: return MTLVertexFormatFloat2;
    case VK_FORMAT_R32G32B32_SFLOAT: return MTLVertexFormatFloat3;
    case VK_FORMAT_R32G32B32A32_SFLOAT: return MTLVertexFormatFloat4;
    case VK_FORMAT_R32_UINT: return MTLVertexFormatUInt;
    case VK_FORMAT_R32G32_UINT: return MTLVertexFormatUInt2;
    case VK_FORMAT_R32G32B32_UINT: return MTLVertexFormatUInt3;
    case VK_FORMAT_R32G32B32A32_UINT: return MTLVertexFormatUInt4;
    case VK_FORMAT_R32_SINT: return MTLVertexFormatInt;
    case VK_FORMAT_R32G32_SINT: return MTLVertexFormatInt2;
    case VK_FORMAT_R32G32B32_SINT: return MTLVertexFormatInt3;
    case VK_FORMAT_R32G32B32A32_SINT: return MTLVertexFormatInt4;
    case VK_FORMAT_R16_SFLOAT: return MTLVertexFormatHalf;
    case VK_FORMAT_R16G16_SFLOAT: return MTLVertexFormatHalf2;
    case VK_FORMAT_R16G16B16A16_SFLOAT: return MTLVertexFormatHalf4;
    case VK_FORMAT_R16G16_UNORM: return MTLVertexFormatUShort2Normalized;
    case VK_FORMAT_R16G16_SNORM: return MTLVertexFormatShort2Normalized;
    case VK_FORMAT_R16G16B16A16_UNORM: return MTLVertexFormatUShort4Normalized;
    case VK_FORMAT_R16G16B16A16_SNORM: return MTLVertexFormatShort4Normalized;
    case VK_FORMAT_R16_UINT: return MTLVertexFormatUShort;
    case VK_FORMAT_R16G16_UINT: return MTLVertexFormatUShort2;
    case VK_FORMAT_R16G16B16A16_UINT: return MTLVertexFormatUShort4;
    case VK_FORMAT_R16_SINT: return MTLVertexFormatShort;
    case VK_FORMAT_R16G16_SINT: return MTLVertexFormatShort2;
    case VK_FORMAT_R16G16B16A16_SINT: return MTLVertexFormatShort4;
    case VK_FORMAT_R8_UNORM: return MTLVertexFormatUCharNormalized;
    case VK_FORMAT_R8_UINT: return MTLVertexFormatUChar;
    case VK_FORMAT_R8G8_UNORM: return MTLVertexFormatUChar2Normalized;
    case VK_FORMAT_R8G8_SNORM: return MTLVertexFormatChar2Normalized;
    case VK_FORMAT_R8G8_UINT: return MTLVertexFormatUChar2;
    case VK_FORMAT_R8G8B8A8_UNORM: return MTLVertexFormatUChar4Normalized;
    case VK_FORMAT_R8G8B8A8_SNORM: return MTLVertexFormatChar4Normalized;
    case VK_FORMAT_R8G8B8A8_UINT: return MTLVertexFormatUChar4;
    case VK_FORMAT_R8G8B8A8_SINT: return MTLVertexFormatChar4;
    case VK_FORMAT_B8G8R8A8_UNORM: return MTLVertexFormatUChar4Normalized_BGRA;
    case VK_FORMAT_A2B10G10R10_UNORM_PACK32: return MTLVertexFormatUInt1010102Normalized;
    case VK_FORMAT_A2B10G10R10_SNORM_PACK32: return MTLVertexFormatInt1010102Normalized;
    case VK_FORMAT_B10G11R11_UFLOAT_PACK32: return MTLVertexFormatFloatRG11B10;
    // Scaled formats (integers read as floats: 300 is 300.0): Metal's integer formats into a float input do exactly
    // that, so they share the integer formats. Also the 8- and 16-bit formats the table above leaves out.
    case VK_FORMAT_R8_USCALED: return MTLVertexFormatUChar;
    case VK_FORMAT_R8_SSCALED: case VK_FORMAT_R8_SINT: return MTLVertexFormatChar;
    case VK_FORMAT_R8_SNORM: return MTLVertexFormatCharNormalized;
    case VK_FORMAT_R8G8_USCALED: return MTLVertexFormatUChar2;
    case VK_FORMAT_R8G8_SSCALED: case VK_FORMAT_R8G8_SINT: return MTLVertexFormatChar2;
    case VK_FORMAT_R8G8B8_UNORM: return MTLVertexFormatUChar3Normalized;
    case VK_FORMAT_R8G8B8_SNORM: return MTLVertexFormatChar3Normalized;
    case VK_FORMAT_R8G8B8_USCALED: case VK_FORMAT_R8G8B8_UINT: return MTLVertexFormatUChar3;
    case VK_FORMAT_R8G8B8_SSCALED: case VK_FORMAT_R8G8B8_SINT: return MTLVertexFormatChar3;
    case VK_FORMAT_R8G8B8A8_USCALED: return MTLVertexFormatUChar4;
    case VK_FORMAT_R8G8B8A8_SSCALED: return MTLVertexFormatChar4;
    case VK_FORMAT_R16_UNORM: return MTLVertexFormatUShortNormalized;
    case VK_FORMAT_R16_SNORM: return MTLVertexFormatShortNormalized;
    case VK_FORMAT_R16_USCALED: return MTLVertexFormatUShort;
    case VK_FORMAT_R16_SSCALED: return MTLVertexFormatShort;
    case VK_FORMAT_R16G16_USCALED: return MTLVertexFormatUShort2;
    case VK_FORMAT_R16G16_SSCALED: return MTLVertexFormatShort2;
    case VK_FORMAT_R16G16B16_UNORM: return MTLVertexFormatUShort3Normalized;
    case VK_FORMAT_R16G16B16_SNORM: return MTLVertexFormatShort3Normalized;
    case VK_FORMAT_R16G16B16_USCALED: case VK_FORMAT_R16G16B16_UINT: return MTLVertexFormatUShort3;
    case VK_FORMAT_R16G16B16_SSCALED: case VK_FORMAT_R16G16B16_SINT: return MTLVertexFormatShort3;
    case VK_FORMAT_R16G16B16_SFLOAT: return MTLVertexFormatHalf3;
    case VK_FORMAT_R16G16B16A16_USCALED: return MTLVertexFormatUShort4;
    case VK_FORMAT_R16G16B16A16_SSCALED: return MTLVertexFormatShort4;
    default: return MTLVertexFormatInvalid;
    }
}
static MTLBlendFactor blend_factor(VkBlendFactor f) {
    static const MTLBlendFactor t[] = {MTLBlendFactorZero, MTLBlendFactorOne, MTLBlendFactorSourceColor,
        MTLBlendFactorOneMinusSourceColor, MTLBlendFactorDestinationColor, MTLBlendFactorOneMinusDestinationColor,
        MTLBlendFactorSourceAlpha, MTLBlendFactorOneMinusSourceAlpha, MTLBlendFactorDestinationAlpha,
        MTLBlendFactorOneMinusDestinationAlpha, MTLBlendFactorBlendColor, MTLBlendFactorOneMinusBlendColor,
        MTLBlendFactorBlendAlpha, MTLBlendFactorOneMinusBlendAlpha, MTLBlendFactorSourceAlphaSaturated,
        MTLBlendFactorSource1Color, MTLBlendFactorOneMinusSource1Color, MTLBlendFactorSource1Alpha,
        MTLBlendFactorOneMinusSource1Alpha};
    return (unsigned)f < sizeof t / sizeof *t ? t[f] : MTLBlendFactorOne;
}
static MTLBlendOperation blend_op(VkBlendOp o) {
    static const MTLBlendOperation t[] = {MTLBlendOperationAdd, MTLBlendOperationSubtract,
        MTLBlendOperationReverseSubtract, MTLBlendOperationMin, MTLBlendOperationMax};
    return (unsigned)o < 5 ? t[o] : MTLBlendOperationAdd;
}
static MTLStencilOperation stencil_op(VkStencilOp o) {
    static const MTLStencilOperation t[] = {MTLStencilOperationKeep, MTLStencilOperationZero,
        MTLStencilOperationReplace, MTLStencilOperationIncrementClamp, MTLStencilOperationDecrementClamp,
        MTLStencilOperationInvert, MTLStencilOperationIncrementWrap, MTLStencilOperationDecrementWrap};
    return (unsigned)o < 8 ? t[o] : MTLStencilOperationKeep;
}
static MTLStencilDescriptor *stencil(const VkStencilOpState *s) {
    MTLStencilDescriptor *d = [MTLStencilDescriptor new];
    d.stencilCompareFunction = (MTLCompareFunction)rn_compare(s->compareOp);
    d.stencilFailureOperation = stencil_op(s->failOp);
    d.depthFailureOperation = stencil_op(s->depthFailOp);
    d.depthStencilPassOperation = stencil_op(s->passOp);
    d.readMask = s->compareMask; d.writeMask = s->writeMask;
    return d;
}

// time spent in Metal making pipeline states (the GPU compile; macOS's own Metal cache may serve it), for the log
static _Atomic uint64_t ns_gfx, ns_comp, n_gfx, n_comp;
void idm_pipeline_stats(uint64_t out[4]) { out[0] = n_gfx; out[1] = ns_gfx; out[2] = n_comp; out[3] = ns_comp; }
static void pipeline_free(IdmPipeline *p) {
    if (!p) return;
    if (p->rn.mtl) rn_defer_release(p->rn.mtl);
    if (p->rn.dss) rn_defer_release(p->rn.dss);
    if (p->rn.dsd) RN_RELEASE(p->rn.dsd);
    for (uint32_t i = 0; i < p->nmasks; i++) rn_defer_release(p->masks[i].dss);
    for (int i = 0; i < RN_STAGES; i++) idm_shader_info_free(p->rn.stage[i]);
    idm_shader_info_free(p->task); idm_shader_info_free(p->mesh_si);
    if (p->desc) CFRelease(p->desc);
    if (p->vchk) rn_defer_release(p->vchk);
    pthread_mutex_destroy(&p->mu);
    free(p);
}
static IdmPipeline *pipeline_new(VkPipelineLayout layout) {
    IdmPipeline *p = calloc(1, sizeof *p);
    pthread_mutex_init(&p->mu, NULL);
    p->layout = (IdmPipelineLayout *)layout;
    p->zero_slot = -1;
    p->draw_index = -1;
    return p;
}

// mesh pipelines' helper functions: the grid object of an NV pipeline without a task shader (one object thread starts
// the draw's count mesh workgroups; idm_draw {count, first} at object buffer 0, cmd.m) and the fragment function of a
// pipeline that has none (Metal's mesh pipelines need one)
static id<MTLFunction> mesh_helper(const char *name) {
    static id<MTLLibrary> lib; static dispatch_once_t once;
    dispatch_once(&once, ^{
        MTLCompileOptions *o = [MTLCompileOptions new];
        o.languageVersion = MTLLanguageVersion3_0;
        NSError *err = nil;
        lib = [dev() newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\n"
                   "[[object]] void idm_grid(const device uint2 *draw [[buffer(0)]], mesh_grid_properties mgp) {\n"
                   "    mgp.set_threadgroups_per_grid(uint3(draw->x, 1, 1));\n}\n"
                   "fragment void idm_nofrag() {}\n" options:o error:&err];
        if (!lib) IDM_LOG("mesh helpers not compiled: %s\n", err.localizedDescription.UTF8String);
    });
    return [lib newFunctionWithName:@(name)];
}
static uint32_t threads(const uint32_t wg[3]) { return MAX(wg[0], 1u) * MAX(wg[1], 1u) * MAX(wg[2], 1u); }

// ---------------- graphics pipelines ----------------
// the vertex format for a shader input that reads zeros: the input's own type
static MTLVertexFormat zero_format(MTLDataType t) {
    switch (t) {
    case MTLDataTypeFloat: return MTLVertexFormatFloat;   case MTLDataTypeFloat2: return MTLVertexFormatFloat2;
    case MTLDataTypeFloat3: return MTLVertexFormatFloat3; case MTLDataTypeFloat4: return MTLVertexFormatFloat4;
    case MTLDataTypeHalf: return MTLVertexFormatHalf;     case MTLDataTypeHalf2: return MTLVertexFormatHalf2;
    case MTLDataTypeHalf3: return MTLVertexFormatHalf3;   case MTLDataTypeHalf4: return MTLVertexFormatHalf4;
    case MTLDataTypeInt: return MTLVertexFormatInt;       case MTLDataTypeInt2: return MTLVertexFormatInt2;
    case MTLDataTypeInt3: return MTLVertexFormatInt3;     case MTLDataTypeInt4: return MTLVertexFormatInt4;
    case MTLDataTypeUInt: return MTLVertexFormatUInt;     case MTLDataTypeUInt2: return MTLVertexFormatUInt2;
    case MTLDataTypeUInt3: return MTLVertexFormatUInt3;   case MTLDataTypeUInt4: return MTLVertexFormatUInt4;
    case MTLDataTypeShort: return MTLVertexFormatShort;   case MTLDataTypeShort2: return MTLVertexFormatShort2;
    case MTLDataTypeShort4: return MTLVertexFormatShort4; case MTLDataTypeUShort: return MTLVertexFormatUShort;
    case MTLDataTypeUShort2: return MTLVertexFormatUShort2; case MTLDataTypeUShort4: return MTLVertexFormatUShort4;
    case MTLDataTypeChar: return MTLVertexFormatChar;     case MTLDataTypeChar2: return MTLVertexFormatChar2;
    case MTLDataTypeChar4: return MTLVertexFormatChar4;   case MTLDataTypeUChar: return MTLVertexFormatUChar;
    case MTLDataTypeUChar2: return MTLVertexFormatUChar2; case MTLDataTypeUChar4: return MTLVertexFormatUChar4;
    default: return MTLVertexFormatInvalid;
    }
}

// IDM_TRACE=1: where a graphics pipeline being made is (a step number) and what the game passed, per thread, in a
// slot freed when it returns; a thread that faults inside never frees its slot, and the trace's quiet report lists it
// (idm_pipe_inflight_dump): Indiana Jones and the Great Circle, 2026-12-10 (two threads entered and never returned).
typedef struct { _Atomic uint32_t tid; volatile int step; uint64_t t0; char info[400]; } PipeSlot;
static PipeSlot pipe_slots[64];
static __thread PipeSlot *my_slot;
#define STEP(n) do { if (my_slot) my_slot->step = (n); } while (0)
static void pipe_enter(const VkGraphicsPipelineCreateInfo *ci) {
    if (!idm_trace_on()) return;
    uint32_t t = pthread_mach_thread_np(pthread_self());
    for (int i = 0; i < 64; i++) {
        uint32_t z = 0;
        if (!atomic_compare_exchange_strong(&pipe_slots[i].tid, &z, t)) continue;
        PipeSlot *sl = my_slot = &pipe_slots[i]; sl->step = 0; sl->t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        int o = snprintf(sl->info, sizeof sl->info, "stack %zu KB, flags 0x%x, %u stages (", pthread_get_stacksize_np(pthread_self()) >> 10, ci->flags, ci->stageCount);
        for (uint32_t k = 0; k < ci->stageCount && k < 6 && o < 300; k++) o += snprintf(sl->info + o, sizeof sl->info - o, "%s0x%x", k ? " " : "", ci->pStages[k].stage);
        o += snprintf(sl->info + o, sizeof sl->info - o, "), render pass %s, states vi %p ia %p ts %p vp %p rs %p ms %p ds %p cb %p dy %p, pNext",
                      ci->renderPass ? "yes" : "no", (void *)ci->pVertexInputState, (void *)ci->pInputAssemblyState, (void *)ci->pTessellationState,
                      (void *)ci->pViewportState, (void *)ci->pRasterizationState, (void *)ci->pMultisampleState, (void *)ci->pDepthStencilState,
                      (void *)ci->pColorBlendState, (void *)ci->pDynamicState);
        for (const VkBaseInStructure *n = ci->pNext; n && o < 390; n = n->pNext) o += snprintf(sl->info + o, sizeof sl->info - o, " %d", (int)n->sType);
        return;
    }
}
// IDM_PIPE_STACK=1: Metal's pipeline compile on a thread of Kiln's own with a 64 MB stack (default: on the caller's
// thread). A test of whether the compile ran out of the game's stack (Indiana Jones and the Great Circle, 2026-12-10):
// it did not (Metal aborted in its validation, shader.m), and an abort on a thread of Kiln's own hangs under Wine
// where on the game's thread it is an error the game sees.
static bool pipe_stack_on(void) {
    static int v = -1;
    if (v < 0) { const char *e = getenv("IDM_PIPE_STACK"); v = e && *e == '1'; if (v) IDM_LOG("pipeline: Metal compiles on a 64 MB stack (IDM_PIPE_STACK=1)\n"); }
    return v;
}
typedef struct { id (^blk)(void); id out; } BigCall;
static void *big_run(void *a) { BigCall *c = a; @autoreleasepool { c->out = c->blk(); } return NULL; }
static id on_big_stack(id (^blk)(void)) {
    if (!pipe_stack_on()) return blk();
    BigCall c = { blk, nil };
    pthread_attr_t at; pthread_attr_init(&at); pthread_attr_setstacksize(&at, 64u << 20);
    pthread_t t;
    if (pthread_create(&t, &at, big_run, &c)) { pthread_attr_destroy(&at); return blk(); }
    pthread_attr_destroy(&at);
    pthread_join(t, NULL);
    return c.out;
}
static void pipe_exit(void) { if (my_slot) { atomic_store(&my_slot->tid, 0); my_slot = NULL; } }
void idm_pipe_inflight_dump(void) {
    for (int i = 0; i < 64; i++) {
        uint32_t t = atomic_load(&pipe_slots[i].tid);
        if (t) IDM_LOG("trace: thread %u is still inside vkCreateGraphicsPipelines at step %d for %.1f s: %s\n", t, pipe_slots[i].step,
                       (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - pipe_slots[i].t0) / 1e9, pipe_slots[i].info);
    }
}
static IdmPipeline *graphics(const VkGraphicsPipelineCreateInfo *ci) {
    IdmPipeline *ip = pipeline_new(ci->layout);
    RnPipeline *p = &ip->rn;
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    id<MTLFunction> obj_fn = nil, mesh_fn = nil;
    bool has_task = false;
    STEP(1);
    for (uint32_t i = 0; i < ci->stageCount; i++) has_task |= ci->pStages[i].stage == VK_SHADER_STAGE_TASK_BIT_EXT;
    for (uint32_t i = 0; i < ci->stageCount; i++) {
        const VkPipelineShaderStageCreateInfo *st = &ci->pStages[i];
        IdmShader *s = (IdmShader *)st->module;
        int k = st->stage == VK_SHADER_STAGE_VERTEX_BIT ? RN_VERT : st->stage == VK_SHADER_STAGE_FRAGMENT_BIT ? RN_FRAG
              : st->stage == VK_SHADER_STAGE_TASK_BIT_EXT && idm_mesh_on() ? IDM_TASK
              : st->stage == VK_SHADER_STAGE_MESH_BIT_EXT && idm_mesh_on() ? IDM_MESH : -1;   // (NV's stage bits are EXT's)
        if (k < 0) { IDM_ONCE(8, "pipeline: stage 0x%x not supported\n", st->stage); continue; }
        STEP(100 + (int)i * 10 + k);
        void *fnp = NULL;
        IdmMeshStage ms = {0, -1, 0};
        RnShaderInfo *si = k >= IDM_TASK ? idm_mesh_stage(s, st->pName, k, k == IDM_TASK || !has_task, st->pSpecializationInfo, ip->layout, &fnp, &ms)
                         : k == RN_VERT ? idm_mesh_stage(s, st->pName, k, 0, st->pSpecializationInfo, ip->layout, &fnp, &ms)   // (ms: gl_DrawID read)
                                         : idm_shader_stage(s, st->pName, k, st->pSpecializationInfo, ip->layout, &fnp);
        if (!si) { pipeline_free(ip); return NULL; }
        STEP(105 + (int)i * 10);
        id<MTLFunction> fn = (__bridge_transfer id<MTLFunction>)fnp;
        if (k == RN_VERT) { d.vertexFunction = fn; p->stage[k] = si; ip->vs_draw_id = ms.draw_id != 0; }
        else if (k == RN_FRAG) { d.fragmentFunction = fn; p->stage[k] = si; }
        else if (k == IDM_TASK) { obj_fn = fn; ip->task = si; memcpy(ip->obj_wg, si->wg, sizeof ip->obj_wg); }
        else { mesh_fn = fn; ip->mesh_si = si; memcpy(ip->mesh_wg, si->wg, sizeof ip->mesh_wg); }
        if (ms.nv) { ip->nv = true; if (k == IDM_TASK || !has_task) ip->draw_index = ms.draw_index; }
        if (s) snprintf(p->name, sizeof p->name, "%016llx", (unsigned long long)s->hash);
    }
    ip->mesh = mesh_fn != nil;
    if (!d.vertexFunction && !ip->mesh) { pipeline_free(ip); return NULL; }
    STEP(200);
    // vertex input: binding b -> buffer index RN_VB_INDEX(b) (none for mesh shaders)
    const VkPipelineVertexInputStateCreateInfo *vi = ip->mesh ? NULL : ci->pVertexInputState;
    MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
    uint64_t given = 0;     // locations with an attribute
    int top = -1;           // the highest binding
    for (uint32_t i = 0; vi && i < vi->vertexAttributeDescriptionCount; i++) {
        const VkVertexInputAttributeDescription *a = &vi->pVertexAttributeDescriptions[i];
        MTLVertexFormat f = vertex_format(a->format);
        if (f == MTLVertexFormatInvalid) { IDM_ONCE(8, "pipeline: vertex format %d not mapped\n", a->format); continue; }
        vd.attributes[a->location].format = f;
        vd.attributes[a->location].offset = a->offset;
        vd.attributes[a->location].bufferIndex = RN_VB_INDEX(a->binding);
        if (a->location < 64) given |= 1ull << a->location;
        if (ip->nva < 32 && a->binding < 16) ip->va[ip->nva++] = (IdmVa){(uint8_t)a->location, (uint8_t)a->binding, a->offset, (uint32_t)a->format};
    }
    for (uint32_t i = 0; vi && i < vi->vertexBindingDescriptionCount; i++) {
        const VkVertexInputBindingDescription *b = &vi->pVertexBindingDescriptions[i];
        MTLVertexBufferLayoutDescriptor *l = vd.layouts[RN_VB_INDEX(b->binding)];
        l.stride = b->stride ? b->stride : 4;
        l.stepFunction = b->stride == 0 ? MTLVertexStepFunctionConstant
                       : b->inputRate == VK_VERTEX_INPUT_RATE_INSTANCE ? MTLVertexStepFunctionPerInstance : MTLVertexStepFunctionPerVertex;
        if (l.stepFunction == MTLVertexStepFunctionConstant) l.stepRate = 0;
        top = MAX(top, (int)b->binding);
        if (b->binding < 16) { ip->vb_used |= 1u << b->binding; ip->vb_stride[b->binding] = b->stride; ip->vb_inst[b->binding] = b->inputRate == VK_VERTEX_INPUT_RATE_INSTANCE; }
    }
    // A shader input the pipeline gives no attribute: Vulkan allows it (its value is undefined), Metal refuses the
    // pipeline. It reads zeros from one constant element at the vertex buffer index below the bindings' (cmd.m binds it).
    uint32_t zeros = 0;
    STEP(210);
    for (MTLVertexAttribute *va in ip->mesh ? nil : d.vertexFunction.vertexAttributes) {
        NSUInteger loc = va.attributeIndex;
        if (!va.active || (loc < 64 && (given >> loc & 1))) continue;
        MTLVertexFormat f = zero_format(va.attributeType);
        if (f == MTLVertexFormatInvalid) { IDM_ONCE(8, "pipeline: shader input %lu of type %lu has no zero format\n", (unsigned long)loc, (unsigned long)va.attributeType); continue; }
        int slot = RN_VB_INDEX(top + 1);
        const RnShaderInfo *vs = p->stage[RN_VERT];
        bool clash = vs->push_index >= slot;
        for (int k = 0; k < RN_SETS; k++) clash |= vs->set_index[k] >= slot;
        if (clash) { IDM_ONCE(8, "pipeline: no free buffer index for zero vertex data (bindings to %d)\n", top); break; }
        vd.attributes[loc].format = f;
        vd.attributes[loc].offset = 0;
        vd.attributes[loc].bufferIndex = slot;
        vd.layouts[slot].stride = 16;
        vd.layouts[slot].stepFunction = MTLVertexStepFunctionConstant;
        vd.layouts[slot].stepRate = 0;
        ip->zero_slot = slot;
        zeros++;
        IDM_ONCE(16, "pipeline %s: shader input %s(%lu) has no vertex attribute: it reads zeros\n", p->name, va.name.UTF8String ?: "?", (unsigned long)loc);
    }
    if (given || zeros) d.vertexDescriptor = vd;
    STEP(300);
    // targets: the render pass's first subpass
    IdmRenderPass *rp = (IdmRenderPass *)ci->renderPass;
    const RnPassInfo *pass = rp ? &rp->info : NULL;
    RnPassInfo dyn = {0};   // dynamic rendering: the formats come with the pipeline (VkPipelineRenderingCreateInfo)
    if (!rp) {
        const VkPipelineRenderingCreateInfo *pr = NULL;
        for (const VkBaseInStructure *s = ci->pNext; s; s = s->pNext)
            if (s->sType == VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO) pr = (const VkPipelineRenderingCreateInfo *)s;
        if (pr) {
            dyn.ncolor = MIN(pr->colorAttachmentCount, 8u);
            for (uint32_t i = 0; i < dyn.ncolor; i++) dyn.color[i] = pr->pColorAttachmentFormats[i] ? rn_mtl_format(pr->pColorAttachmentFormats[i]) : 0;
            VkFormat z = pr->depthAttachmentFormat ? pr->depthAttachmentFormat : pr->stencilAttachmentFormat;
            dyn.depth = z ? rn_mtl_format(z) : 0;
            if (pr->viewMask) IDM_ONCE(2, "pipeline %s: dynamic rendering's view mask (multiview) left out\n", p->name);
            pass = &dyn;
        } else IDM_ONCE(4, "a graphics pipeline without a render pass or dynamic rendering's formats: no targets\n");
    }
    // State Vulkan says is ignored in a case may be left pointing anywhere in that case (a stale pointer): read only
    // where it counts. Input assembly: not with mesh shaders. Multisample, viewport, depth-stencil, colour blend: not
    // with rasterization off; depth-stencil without a depth or stencil target; colour blend without colour targets.
    // (Indiana Jones and the Great Circle: vkCreateGraphicsPipelines faulted on three threads at once, 2026-12-10.)
    const VkPipelineRasterizationStateCreateInfo *rs0 = ci->pRasterizationState;
    bool discard = rs0 && rs0->rasterizerDiscardEnable;
    bool any_color = false;
    for (uint32_t i = 0; pass && i < pass->ncolor && i < 8; i++) any_color |= pass->color[i] != 0;
    STEP(320);
    const VkPipelineColorBlendStateCreateInfo *cb = !discard && any_color ? ci->pColorBlendState : NULL;
    const VkPipelineDynamicStateCreateInfo *dy = ci->pDynamicState;
    for (uint32_t i = 0; dy && i < dy->dynamicStateCount; i++)
        switch (dy->pDynamicStates[i]) {
        case VK_DYNAMIC_STATE_VIEWPORT: ip->dyn |= IDM_DYN_VIEWPORT; break;
        case VK_DYNAMIC_STATE_SCISSOR: ip->dyn |= IDM_DYN_SCISSOR; break;
        case VK_DYNAMIC_STATE_DEPTH_BIAS: ip->dyn |= IDM_DYN_BIAS; break;
        case VK_DYNAMIC_STATE_BLEND_CONSTANTS: ip->dyn |= IDM_DYN_BLEND; break;
        case VK_DYNAMIC_STATE_STENCIL_COMPARE_MASK: ip->dyn |= IDM_DYN_CMP_MASK; break;
        case VK_DYNAMIC_STATE_STENCIL_WRITE_MASK: ip->dyn |= IDM_DYN_WR_MASK; break;
        case VK_DYNAMIC_STATE_STENCIL_REFERENCE: ip->dyn |= IDM_DYN_REF; break;
        case VK_DYNAMIC_STATE_CULL_MODE: ip->dyn |= IDM_DYN_CULL; break;      // (extended dynamic state, Vulkan 1.3)
        case VK_DYNAMIC_STATE_FRONT_FACE: ip->dyn |= IDM_DYN_FRONT; break;
        case VK_DYNAMIC_STATE_LINE_WIDTH: case VK_DYNAMIC_STATE_DEPTH_BOUNDS:
            IDM_DETAIL(4, "pipeline %s: dynamic state %d accepted and ignored\n", p->name, dy->pDynamicStates[i]); break;
        default: IDM_ONCE(8, "pipeline: dynamic state %d not offered\n", dy->pDynamicStates[i]); break;
        }
    STEP(330);
    if (pass) {
        for (uint32_t i = 0; i < pass->ncolor; i++) {
            if (!pass->color[i]) continue;
            MTLRenderPipelineColorAttachmentDescriptor *c = d.colorAttachments[i];
            c.pixelFormat = (MTLPixelFormat)pass->color[i];
            if (cb && i < cb->attachmentCount) {
                const VkPipelineColorBlendAttachmentState *b = &cb->pAttachments[i];
                c.blendingEnabled = b->blendEnable;
                ip->blends |= b->blendEnable != VK_FALSE;
                c.sourceRGBBlendFactor = blend_factor(b->srcColorBlendFactor);
                c.destinationRGBBlendFactor = blend_factor(b->dstColorBlendFactor);
                c.rgbBlendOperation = blend_op(b->colorBlendOp);
                c.sourceAlphaBlendFactor = blend_factor(b->srcAlphaBlendFactor);
                c.destinationAlphaBlendFactor = blend_factor(b->dstAlphaBlendFactor);
                c.alphaBlendOperation = blend_op(b->alphaBlendOp);
                VkBlendFactor fs[4] = {b->srcColorBlendFactor, b->dstColorBlendFactor, b->srcAlphaBlendFactor, b->dstAlphaBlendFactor};
                for (int k = 0; k < 4; k++)
                    if (b->blendEnable && fs[k] >= VK_BLEND_FACTOR_CONSTANT_COLOR && fs[k] <= VK_BLEND_FACTOR_ONE_MINUS_CONSTANT_ALPHA) p->blend_const = true;
                c.writeMask = (b->colorWriteMask & 1 ? MTLColorWriteMaskRed : 0) | (b->colorWriteMask & 2 ? MTLColorWriteMaskGreen : 0) |
                              (b->colorWriteMask & 4 ? MTLColorWriteMaskBlue : 0) | (b->colorWriteMask & 8 ? MTLColorWriteMaskAlpha : 0);
            }
        }
        if (p->blend_const) memcpy(p->blend, cb->blendConstants, sizeof p->blend);
        if (idm_is_depth(pass->depth)) d.depthAttachmentPixelFormat = (MTLPixelFormat)pass->depth;
        if (idm_has_stencil(pass->depth)) d.stencilAttachmentPixelFormat = (MTLPixelFormat)pass->depth;
    }
    if (cb && cb->logicOpEnable) IDM_DETAIL(4, "pipeline %s: logic op %d ignored\n", p->name, cb->logicOp);
    if (cb && pass && cb->attachmentCount < pass->ncolor)
        IDM_DETAIL(4, "pipeline %s: %u blend states for %u colour targets\n", p->name, cb->attachmentCount, pass->ncolor);
    STEP(400);
    const VkPipelineInputAssemblyStateCreateInfo *ia = ip->mesh ? NULL : ci->pInputAssemblyState;
    VkPrimitiveTopology topo = ia ? ia->topology : VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST;
    if (topo == VK_PRIMITIVE_TOPOLOGY_TRIANGLE_FAN) IDM_ONCE(4, "pipeline: triangle fans are drawn as lists\n");
    p->prim = topo == VK_PRIMITIVE_TOPOLOGY_POINT_LIST ? MTLPrimitiveTypePoint : topo == VK_PRIMITIVE_TOPOLOGY_LINE_LIST ? MTLPrimitiveTypeLine
            : topo == VK_PRIMITIVE_TOPOLOGY_LINE_STRIP ? MTLPrimitiveTypeLineStrip : topo == VK_PRIMITIVE_TOPOLOGY_TRIANGLE_STRIP ? MTLPrimitiveTypeTriangleStrip
            : MTLPrimitiveTypeTriangle;
    d.inputPrimitiveTopology = p->prim == MTLPrimitiveTypePoint ? MTLPrimitiveTopologyClassPoint
                             : (p->prim == MTLPrimitiveTypeLine || p->prim == MTLPrimitiveTypeLineStrip) ? MTLPrimitiveTopologyClassLine
                             : MTLPrimitiveTopologyClassTriangle;
    STEP(410);
    const VkPipelineMultisampleStateCreateInfo *ms = discard ? NULL : ci->pMultisampleState;
    d.rasterSampleCount = ms && ms->rasterizationSamples ? ms->rasterizationSamples : 1;
    d.alphaToCoverageEnabled = ms && ms->alphaToCoverageEnable;
    if (ms && (ms->sampleShadingEnable || ms->alphaToOneEnable || ms->pSampleMask))
        IDM_DETAIL(4, "pipeline %s: sample shading %d, alpha to one %d, sample mask %s ignored\n", p->name, ms->sampleShadingEnable,
                   ms->alphaToOneEnable, ms->pSampleMask ? "set" : "none");
    const VkPipelineRasterizationStateCreateInfo *rs = ci->pRasterizationState;
    STEP(420);
    if (rs && rs->rasterizerDiscardEnable) d.rasterizationEnabled = NO;
    STEP(500);
    NSError *err = nil;
    uint64_t t0 = rn_now();
    id<MTLRenderPipelineState> ps = nil;
    if (ip->mesh) {   // the same targets and raster state on Metal's mesh pipeline descriptor
        MTLMeshRenderPipelineDescriptor *md = [MTLMeshRenderPipelineDescriptor new];
        if (!obj_fn && ip->nv) { obj_fn = mesh_helper("idm_grid"); ip->grid = true; ip->obj_wg[0] = ip->obj_wg[1] = ip->obj_wg[2] = 1; }
        if (!obj_fn) ip->obj_wg[0] = ip->obj_wg[1] = ip->obj_wg[2] = 1;
        md.objectFunction = obj_fn;
        md.meshFunction = mesh_fn;
        md.fragmentFunction = d.fragmentFunction ?: mesh_helper("idm_nofrag");
        for (int i = 0; i < 8; i++) md.colorAttachments[i] = d.colorAttachments[i];
        md.depthAttachmentPixelFormat = d.depthAttachmentPixelFormat;
        md.stencilAttachmentPixelFormat = d.stencilAttachmentPixelFormat;
        md.rasterSampleCount = d.rasterSampleCount;
        md.alphaToCoverageEnabled = d.alphaToCoverageEnabled;
        md.rasterizationEnabled = d.rasterizationEnabled;
        if (obj_fn) md.maxTotalThreadsPerObjectThreadgroup = threads(ip->obj_wg);   // (Metal refuses a count without the stage)
        md.maxTotalThreadsPerMeshThreadgroup = threads(ip->mesh_wg);
        md.payloadMemoryLength = obj_fn && !ip->grid ? 16384 : 0;   // EXT's and NV's limit (icd.m)
        if (md.objectFunction || !ip->nv)
        {
            __block NSError *e2 = nil;
            ps = on_big_stack(^id { NSError *e = nil; id r = [dev() newRenderPipelineStateWithMeshDescriptor:md options:MTLPipelineOptionNone reflection:nil error:&e]; e2 = e; return r; });
            err = e2;
        }
    } else {
        if (idm_probe_on()) d.supportIndirectCommandBuffers = YES;   // count draws run from an indirect command buffer (cmd.m)
        __block NSError *e2 = nil;
        ps = on_big_stack(^id { NSError *e = nil; id r = [dev() newRenderPipelineStateWithDescriptor:d error:&e]; e2 = e; return r; });
        err = e2;
    }
    ns_gfx += rn_now() - t0;
    STEP(510);
    if (!ps) {
        IDM_ONCE(20, "pipeline %s: %s\n", p->name, err ? err.localizedDescription.UTF8String : "the mesh helpers are missing");
        pipeline_free(ip); return NULL;
    }
    p->mtl = RN_RETAIN(ps);
    if (!ip->mesh && ip->nva && idm_vtx_check()) ip->desc = (__bridge_retained void *)[d copy];   // for the checked form (vchk.m)
    if (rs) {
        p->cull = rs->cullMode == VK_CULL_MODE_FRONT_BIT ? MTLCullModeFront : rs->cullMode == VK_CULL_MODE_BACK_BIT ? MTLCullModeBack : MTLCullModeNone;
        if (rs->cullMode == VK_CULL_MODE_FRONT_AND_BACK) IDM_ONCE(4, "pipeline: culling both faces (drawn with none)\n");
        p->ccw = rs->frontFace == VK_FRONT_FACE_COUNTER_CLOCKWISE;
        p->depth_bias = rs->depthBiasEnable;
        p->clip = !rs->depthClampEnable;
        // VK_EXT_depth_clip_enable: clipping set apart from clamping (Indiana Jones and the Great Circle). Metal has
        // clip (depth clamped as written) or clamp (no clip): clipping off is drawn clamped, whatever depthClampEnable says
        for (const VkBaseInStructure *x = rs->pNext; x; x = x->pNext)
            if (x->sType == VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_DEPTH_CLIP_STATE_CREATE_INFO_EXT) {
                bool on = ((const VkPipelineRasterizationDepthClipStateCreateInfoEXT *)x)->depthClipEnable;
                if (on == !p->clip) IDM_ONCE(4, "pipeline: depth clip %s with depth clamp %s (VK_EXT_depth_clip_enable)\n", on ? "on" : "off", rs->depthClampEnable ? "on" : "off");
                p->clip = on;
            }
        p->fill_lines = rs->polygonMode == VK_POLYGON_MODE_LINE;
        if (rs->lineWidth != 1.0f && !(p->prim == MTLPrimitiveTypeTriangle || p->prim == MTLPrimitiveTypeTriangleStrip) )
            IDM_DETAIL(4, "pipeline %s: line width %.1f drawn as 1\n", p->name, rs->lineWidth);
        ip->bias[0] = rs->depthBiasConstantFactor; ip->bias[1] = rs->depthBiasClamp; ip->bias[2] = rs->depthBiasSlopeFactor;
    } else p->clip = true;
    STEP(610);
    const VkPipelineViewportStateCreateInfo *vs = discard ? NULL : ci->pViewportState;
    if (vs && vs->viewportCount > 1) IDM_DETAIL(4, "pipeline %s: %u viewports, only the first is used\n", p->name, vs->viewportCount);
    if (vs && vs->pViewports && !(ip->dyn & IDM_DYN_VIEWPORT)) ip->vp = vs->pViewports[0];
    if (vs && vs->pScissors && !(ip->dyn & IDM_DYN_SCISSOR)) ip->sc = vs->pScissors[0];
    STEP(620);
    const VkPipelineDepthStencilStateCreateInfo *ds = !discard && pass && pass->depth ? ci->pDepthStencilState : NULL;
    MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
    if (ds && ds->depthBoundsTestEnable) IDM_DETAIL(4, "pipeline %s: depth bounds test ignored\n", p->name);
    if (ds && ds->stencilTestEnable && (ds->front.reference != ds->back.reference || ds->front.compareMask != ds->back.compareMask ||
                                        ds->front.writeMask != ds->back.writeMask))
        IDM_DETAIL(4, "pipeline %s: back-face stencil reference or masks differ: the front's are used\n", p->name);
    if (ds && pass && pass->depth) {
        if (ds->depthTestEnable) dd.depthCompareFunction = (MTLCompareFunction)rn_compare(ds->depthCompareOp);
        dd.depthWriteEnabled = ds->depthTestEnable && ds->depthWriteEnable;
        if (ds->stencilTestEnable && idm_has_stencil(pass->depth)) {
            dd.frontFaceStencil = stencil(&ds->front);
            dd.backFaceStencil = stencil(&ds->back);
            ip->stencil = true;
            ip->sref = ds->front.reference; ip->cmp_mask = ds->front.compareMask; ip->wr_mask = ds->front.writeMask;
            if (ip->dyn & (IDM_DYN_CMP_MASK | IDM_DYN_WR_MASK)) p->dsd = RN_RETAIN(dd);
        }
    }
    STEP(700);
    p->dss = RN_RETAIN([dev() newDepthStencilStateWithDescriptor:dd]);
    return ip;
}

// the depth-stencil state with dynamic stencil compare / write masks (both faces), made on first use
void *idm_pipeline_dss(IdmPipeline *p, uint32_t cmp, uint32_t wr) {
    if (!p->rn.dsd) return p->rn.dss;
    uint32_t key = (cmp & 0xff) | (wr & 0xff) << 8;
    pthread_mutex_lock(&p->mu);
    for (uint32_t i = 0; i < p->nmasks; i++) if (p->masks[i].key == key) { void *s = p->masks[i].dss; pthread_mutex_unlock(&p->mu); return s; }
    void *made;
    @autoreleasepool {
        MTLDepthStencilDescriptor *dd = [RN_OBJ(MTLDepthStencilDescriptor *, p->rn.dsd) copy];
        MTLStencilDescriptor *f = [dd.frontFaceStencil copy], *b = [dd.backFaceStencil copy];
        f.readMask = b.readMask = cmp & 0xff;
        f.writeMask = b.writeMask = wr & 0xff;
        dd.frontFaceStencil = f; dd.backFaceStencil = b;
        made = RN_RETAIN([dev() newDepthStencilStateWithDescriptor:dd]);
    }
    if (p->nmasks < 32) p->masks[p->nmasks++] = (typeof(p->masks[0])){key, made};
    else { IDM_ONCE(4, "a pipeline with more than 32 stencil mask pairs\n"); rn_defer_release(made); made = p->rn.dss; }
    pthread_mutex_unlock(&p->mu);
    return made;
}

// what a pipeline stage asks of the subgroup size (VK_EXT_subgroup_size_control, Vulkan 1.3): its flags and a
// required size, each kind logged once (Apple GPUs run 32 wide whatever is asked)
static void subgroup_ask(const VkPipelineShaderStageCreateInfo *st, const char *what) {
    static _Atomic uint64_t seen[16]; static _Atomic int n;
    uint32_t req = 0;
    for (const VkBaseInStructure *s = st->pNext; s; s = s->pNext)
        if (s->sType == VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_REQUIRED_SUBGROUP_SIZE_CREATE_INFO)
            req = ((const VkPipelineShaderStageRequiredSubgroupSizeCreateInfo *)s)->requiredSubgroupSize;
    uint32_t fl = st->flags & (VK_PIPELINE_SHADER_STAGE_CREATE_ALLOW_VARYING_SUBGROUP_SIZE_BIT | VK_PIPELINE_SHADER_STAGE_CREATE_REQUIRE_FULL_SUBGROUPS_BIT);
    if (!req && !fl) return;
    uint64_t k = (uint64_t)req << 8 | fl << 4 | (what[0] == 'c');
    for (int i = 0; i < MIN(n, 16); i++) if (seen[i] == k) return;
    int i = n++; if (i < 16) seen[i] = k;
    IDM_LOG("subgroup size asked by a %s stage: required %u, flags 0x%x (varying 1, full 2)\n", what, req, fl);
}
void idm_chain_note(const char *where, const void *chain, const int *known, int nknown);   // icd.m
// the structures and settings a graphics pipeline carries that Kiln does not read: logged once per kind
static void graphics_note(const VkGraphicsPipelineCreateInfo *ci) {
    static const int top[] = {VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO};
    static const int stage[] = {VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_REQUIRED_SUBGROUP_SIZE_CREATE_INFO};
    idm_chain_note("a graphics pipeline", ci->pNext, top, 1);
    for (uint32_t k = 0; ci->pStages && k < ci->stageCount; k++) idm_chain_note("a graphics pipeline's shader stage", ci->pStages[k].pNext, stage, 1);
    if (ci->pVertexInputState) idm_chain_note("a pipeline's vertex input state", ci->pVertexInputState->pNext, NULL, 0);
    if (ci->pInputAssemblyState) idm_chain_note("a pipeline's input assembly state", ci->pInputAssemblyState->pNext, NULL, 0);
    if (ci->pTessellationState) idm_chain_note("a pipeline's tessellation state", ci->pTessellationState->pNext, NULL, 0);
    if (ci->pViewportState) idm_chain_note("a pipeline's viewport state", ci->pViewportState->pNext, NULL, 0);
    if (ci->pRasterizationState) {
        static const int rk[] = {VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_DEPTH_CLIP_STATE_CREATE_INFO_EXT};
        idm_chain_note("a pipeline's rasterization state", ci->pRasterizationState->pNext, rk, 1);
    }
    if (ci->pMultisampleState) idm_chain_note("a pipeline's multisample state", ci->pMultisampleState->pNext, NULL, 0);
    if (ci->pDepthStencilState) idm_chain_note("a pipeline's depth-stencil state", ci->pDepthStencilState->pNext, NULL, 0);
    if (ci->pColorBlendState) idm_chain_note("a pipeline's colour blend state", ci->pColorBlendState->pNext, NULL, 0);
    if (ci->pDynamicState) idm_chain_note("a pipeline's dynamic state list", ci->pDynamicState->pNext, NULL, 0);
    // flags (and the 64-bit flags of VkPipelineCreateFlags2CreateInfo): each new value once
    uint64_t f = ci->flags;
    for (const VkBaseInStructure *s = ci->pNext; s; s = s->pNext)
        if (s->sType == VK_STRUCTURE_TYPE_PIPELINE_CREATE_FLAGS_2_CREATE_INFO_KHR) f = ((const VkPipelineCreateFlags2CreateInfoKHR *)s)->flags;
    static uint64_t seen[32]; static int nseen; static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
    bool said = false;
    pthread_mutex_lock(&mu);
    for (int i = 0; i < nseen; i++) if (seen[i] == f) said = true;
    if (!said && nseen < 32) seen[nseen++] = f;
    pthread_mutex_unlock(&mu);
    if (!said && f) IDM_LOG("skipped: a graphics pipeline's create flags 0x%llx, not read by Kiln\n", (unsigned long long)f);
}
VkResult VKAPI_CALL idm_CreateGraphicsPipelines(VkDevice d, VkPipelineCache c, uint32_t n, const VkGraphicsPipelineCreateInfo *ci,
                                                const VkAllocationCallbacks *a, VkPipeline *out) {
    (void)d; (void)c; (void)a;
    for (uint32_t i = 0; i < n; i++) graphics_note(&ci[i]);
    // a pipeline that failed is null (logged): its draws are skipped
    for (uint32_t i = 0; i < n; i++) for (uint32_t k = 0; k < ci[i].stageCount && ci[i].pStages; k++) subgroup_ask(&ci[i].pStages[k], "graphics");
    for (uint32_t i = 0; i < n; i++) @autoreleasepool { pipe_enter(&ci[i]); out[i] = (VkPipeline)graphics(&ci[i]); pipe_exit(); }
    uint64_t m = n_gfx += n;
    if (m % 500 < n) IDM_LOG("pipelines: %llu graphics (Metal %.1f s in all)\n", (unsigned long long)m, ns_gfx / 1e9);
    return VK_SUCCESS;
}

// ---------------- compute pipelines ----------------
VkResult VKAPI_CALL idm_CreateComputePipelines(VkDevice d, VkPipelineCache c, uint32_t n, const VkComputePipelineCreateInfo *ci,
                                               const VkAllocationCallbacks *a, VkPipeline *out) {
    (void)d; (void)c; (void)a;
    for (uint32_t i = 0; i < n; i++) {
        out[i] = VK_NULL_HANDLE;
        subgroup_ask(&ci[i].stage, "compute");
        { static const int stage[] = {VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_REQUIRED_SUBGROUP_SIZE_CREATE_INFO};
          idm_chain_note("a compute pipeline", ci[i].pNext, NULL, 0);
          idm_chain_note("a compute pipeline's shader stage", ci[i].stage.pNext, stage, 1); }
        @autoreleasepool {
            IdmPipeline *ip = pipeline_new(ci[i].layout);
            IdmShader *s = (IdmShader *)ci[i].stage.module;
            void *fnp = NULL;
            ip->rn.stage[RN_COMP] = idm_shader_stage(s, ci[i].stage.pName, RN_COMP, ci[i].stage.pSpecializationInfo, ip->layout, &fnp);
            if (!ip->rn.stage[RN_COMP]) { pipeline_free(ip); continue; }
            if (s) snprintf(ip->rn.name, sizeof ip->rn.name, "%016llx", (unsigned long long)s->hash);
            id<MTLFunction> fn = (__bridge_transfer id<MTLFunction>)fnp;
            NSError *err = nil;
            uint64_t t0 = rn_now();
            id<MTLComputePipelineState> ps = [dev() newComputePipelineStateWithFunction:fn error:&err];
            ns_comp += rn_now() - t0; n_comp++;
            if (!ps) { IDM_ONCE(20, "compute %s: %s\n", ip->rn.name, err.localizedDescription.UTF8String); pipeline_free(ip); continue; }
            const uint32_t *wg = ip->rn.stage[RN_COMP]->wg;
            if ((uint64_t)MAX(wg[0], 1u) * MAX(wg[1], 1u) * MAX(wg[2], 1u) > ps.maxTotalThreadsPerThreadgroup)
                IDM_ONCE(8, "compute %s: workgroup %ux%ux%u over the pipeline's %lu threads\n", ip->rn.name, wg[0], wg[1], wg[2],
                         (unsigned long)ps.maxTotalThreadsPerThreadgroup);
            ip->rn.compute = true;
            ip->rn.mtl = RN_RETAIN(ps);
            out[i] = (VkPipeline)ip;
        }
    }
    return VK_SUCCESS;
}

void VKAPI_CALL idm_DestroyPipeline(VkDevice d, VkPipeline p, const VkAllocationCallbacks *a) {
    (void)d; (void)a;
    // a ray tracing pipeline (rn_rt.m: its first word 'RTPI'; an IdmPipeline starts with a pointer): kept, as its kernel
    // and group table may still be in flight (a game makes a few)
    if (p && *(const uint32_t *)p == 0x52545049u) return;
    pipeline_free((IdmPipeline *)p);
}
