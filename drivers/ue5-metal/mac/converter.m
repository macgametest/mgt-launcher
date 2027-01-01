// Root signatures and pipelines through Apple's Metal Shader Converter (libmetalirconverter, weak-linked: without it
// ue5m_converter_load() says so and no pipeline is made). The converter takes each root signature as the program
// serialized it; its top-level argument buffer holds the root parameters in order (32-bit constants at 4-byte
// alignment, tables and root descriptors as 8-byte addresses), which replay.m fills per draw.
// The shape of convert() (one compiler per thread, the reflection read after linking, dual-source blending decided by
// a function constant) follows SH2-Recomp's src/render/rn_shader.m and rn_pipeline.m (MIT, ORIGINS.md).
#include "ue5m_mac.h"
#include "../shared/pipeline.h"
#include <pthread.h>
#include <metal_irconverter/metal_irconverter.h>

// weak: without the library beside us these are NULL, and no pipeline is made
extern __typeof(IRCompilerCreate) IRCompilerCreate __attribute__((weak_import));
int ue5m_converter_load(void) {
    int there = IRCompilerCreate != NULL;
    if (!there) ue5m_mlog("no Metal Shader Converter (libmetalirconverter.dylib) beside d3d12core.so: pipelines are not made");
    return there;
}

static pthread_key_t compiler_key;
static pthread_once_t compiler_once = PTHREAD_ONCE_INIT;
static void compiler_free(void *p) { IRCompilerDestroy(p); }
static void compiler_init(void) { pthread_key_create(&compiler_key, compiler_free); }
static IRCompiler *compiler(void) {
    pthread_once(&compiler_once, compiler_init);
    IRCompiler *c = pthread_getspecific(compiler_key);
    if (!c) {
        c = IRCompilerCreate();
        IRCompilerSetMinimumGPUFamily(c, IRGPUFamilyMetal3);
        IRCompilerSetMinimumDeploymentTarget(c, IROperatingSystem_macOS, "26.0");
        pthread_setspecific(compiler_key, c);
    }
    return c;
}

@implementation UE5MRootSig
- (void)dealloc {
    if (_ir) IRRootSignatureDestroy(_ir);
    if (_static_samplers) ue5m_untrack(_static_samplers);
}
@end

// a root signature's static samplers as a descriptor table (IRDescriptorTableEntry each), kept with it
static id<MTLBuffer> static_samplers(const IRStaticSamplerDescriptor *ss, uint32_t n) {
    id<MTLBuffer> b = [ue5m_device newBufferWithLength:24 * n options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked];
    uint64_t *e = b.contents;
    for (uint32_t i = 0; i < n; i++) {
        struct uc_sampler u = {.filter = ss[i].Filter, .address = {ss[i].AddressU, ss[i].AddressV, ss[i].AddressW},
                               .lod_bias = ss[i].MipLODBias, .max_anisotropy = ss[i].MaxAnisotropy, .compare = ss[i].ComparisonFunc,
                               .min_lod = ss[i].MinLOD, .max_lod = ss[i].MaxLOD};
        if (ss[i].BorderColor != IRStaticBorderColorTransparentBlack) u.border[3] = 1;
        if (ss[i].BorderColor == IRStaticBorderColorOpaqueWhite) u.border[0] = u.border[1] = u.border[2] = 1;
        if (ue5m_sampler_create(&u)) { ue5m_mlog("static sampler %u not made", i); continue; }
        uint32_t bias; memcpy(&bias, &ss[i].MipLODBias, 4);
        e[3 * i] = u.id; e[3 * i + 1] = 0; e[3 * i + 2] = bias;
    }
    ue5m_track(b);
    return b;
}

int ue5m_rootsig_create(void *p) {
    struct uc_rootsig *a = p;
    IRError *err = NULL;
    IRVersionedRootSignatureDescriptor *d = IRVersionedRootSignatureDescriptorCreateFromBlob(a->blob, (uint32_t)a->size, &err);
    if (!d) {
        snprintf(a->error, sizeof a->error, "the converter does not read it (error %u)", err ? IRErrorGetCode(err) : 0);
        if (err) IRErrorDestroy(err);
        return 1;
    }
    IRRootSignature *rs = IRRootSignatureCreateFromDescriptor(d, &err);
    if (!rs) {
        snprintf(a->error, sizeof a->error, "the converter refuses it (error %u)", err ? IRErrorGetCode(err) : 0);
        if (err) IRErrorDestroy(err);
        IRVersionedRootSignatureDescriptorRelease(d);
        return 1;
    }
    UE5MRootSig *r = [UE5MRootSig new];
    r.ir = rs;
    uint32_t n = d->version == IRRootSignatureVersion_1_0 ? d->desc_1_0.NumParameters : d->desc_1_1.NumParameters;
    uint32_t at = 0;
    for (uint32_t i = 0; i < n && i < 64; i++) {
        IRRootParameterType t = d->version == IRRootSignatureVersion_1_0 ? d->desc_1_0.pParameters[i].ParameterType
                                                                          : d->desc_1_1.pParameters[i].ParameterType;
        uint32_t words = d->version == IRRootSignatureVersion_1_0 ? d->desc_1_0.pParameters[i].Constants.Num32BitValues
                                                                  : d->desc_1_1.pParameters[i].Constants.Num32BitValues;
        r->kind[i] = (uint8_t)t;
        if (t == IRRootParameterType32BitConstants) { at = (at + 3) & ~3u; r->offset[i] = at; at += 4 * words; }
        else { at = (at + 7) & ~7u; r->offset[i] = at; at += 8; }
    }
    r->count = n < 64 ? n : 64;
    r->size = (at + 7) & ~7u;
    uint32_t nss = d->version == IRRootSignatureVersion_1_0 ? d->desc_1_0.NumStaticSamplers : d->desc_1_1.NumStaticSamplers;
    const IRStaticSamplerDescriptor *ss = d->version == IRRootSignatureVersion_1_0 ? d->desc_1_0.pStaticSamplers : d->desc_1_1.pStaticSamplers;
    // the converter's own layout: its size, and the static samplers' pointers (in order, after the parameters)
    size_t nl = IRRootSignatureGetResourceCount(rs);
    IRResourceLocation *loc = calloc(nl ? nl : 1, sizeof *loc);
    IRRootSignatureGetResourceLocations(rs, loc);
    uint32_t params_end = r->size;
    for (size_t i = 0; i < nl; i++) {
        uint32_t end = loc[i].topLevelOffset + (uint32_t)loc[i].sizeBytes;
        if (end > r->size) r->size = (end + 7) & ~7u;
        if (loc[i].topLevelOffset >= params_end && r->nstatic < 16) r->static_offset[r->nstatic++] = loc[i].topLevelOffset;
    }
    if (nss) {
        r.static_samplers = static_samplers(ss, nss);
        for (uint32_t k = 0; k < r->nstatic; k++)
            r->static_value[k] = r.static_samplers.gpuAddress + 24ull * (k < nss ? k : 0);
        if (r->nstatic != nss && r->nstatic != 1)
            ue5m_mlog("root signature: %u static samplers, %u pointers for them", nss, r->nstatic);
    }
    if (ue5m_log_on) {
        for (size_t i = 0; i < nl && i < 8; i++)
            MTRACE("root signature: resource %zu (type %u, space %d, slot %d, %s) at %u, %llu bytes; ours: %u parameters, %u bytes",
                   i, loc[i].resourceType, (int)loc[i].space, (int)loc[i].slot, loc[i].resourceName ? loc[i].resourceName : "-",
                   loc[i].topLevelOffset, (unsigned long long)loc[i].sizeBytes, r->count, r->size);
    }
    free(loc);
    IRVersionedRootSignatureDescriptorRelease(d);
    a->handle = HANDLE_OF(r);
    return 0;
}

// one stage: DXIL to a Metal function, and what the reflection says about it
struct stage {
    id<MTLFunction> function;
    uint8_t attribute[64];              // vertex: our input element -> stage-in attribute index (0xff: not read)
    uint32_t tg[3];                     // compute
    int needs_draw_params;
};

static NSString *convert(const void *dxil, uint32_t size, IRRootSignature *rs, int pixel, int dual_source,
                         const struct pipe_desc *pd, struct stage *out) {
    IRCompiler *c = compiler();
    IRCompilerSetGlobalRootSignature(c, rs);
    IRCompilerSetStageInGenerationMode(c, IRStageInCodeGenerationModeUseMetalVertexFetch);
    if (pixel) IRCompilerSetDualSourceBlendingConfiguration(c, IRDualSourceBlendingConfigurationDecideAtRuntime);
    IRObject *in = IRObjectCreateFromDXIL(dxil, size, IRBytecodeOwnershipNone);
    IRError *err = NULL;
    IRObject *obj = IRCompilerAllocCompileAndLink(c, NULL, in, &err);
    NSString *problem = nil;
    if (!obj) {
        unsigned code = err ? IRErrorGetCode(err) : 0;
        problem = [NSString stringWithFormat:@"converter error %u%s", code,
                   code == IRErrorCodeUnsupportedWaveSize ? " (a wave size other than 32)" : ""];
        if (err) IRErrorDestroy(err);
        IRObjectDestroy(in);
        return problem;
    }
    IRShaderStage stage = IRObjectGetMetalIRShaderStage(obj);
    IRMetalLibBinary *lib = IRMetalLibBinaryCreate();
    IRShaderReflection *refl = IRShaderReflectionCreate();
    if (IRObjectGetMetalLibBinary(obj, stage, lib) && IRObjectGetReflection(obj, stage, refl)) {
        dispatch_data_t data = IRMetalLibGetBytecodeData(lib);
        NSError *e = nil;
        id<MTLLibrary> ml = [ue5m_device newLibraryWithData:data error:&e];
        NSString *name = @(IRShaderReflectionGetEntryPointFunctionName(refl));
        if (!ml) problem = [NSString stringWithFormat:@"Metal does not load it: %s", e.localizedDescription.UTF8String];
        else if (pixel) {
            MTLFunctionConstantValues *cv = [MTLFunctionConstantValues new];
            bool on = dual_source;
            [cv setConstantValue:&on type:MTLDataTypeBool withName:@"dualSourceBlendingEnabled"];
            out->function = [ml newFunctionWithName:name constantValues:cv error:&e];
            if (!out->function) out->function = [ml newFunctionWithName:name];
        } else out->function = [ml newFunctionWithName:name];
        if (ml && !out->function) problem = @"no entry point";
        IRVersionedVSInfo vs;
        memset(out->attribute, 0xff, sizeof out->attribute);
        if (stage == IRShaderStageVertex && IRShaderReflectionCopyVertexInfo(refl, IRReflectionVersion_1_0, &vs)) {
            out->needs_draw_params = vs.info_1_0.needs_draw_params;
            for (size_t i = 0; i < vs.info_1_0.num_vertex_inputs; i++) {
                const char *nm = vs.info_1_0.vertex_inputs[i].name;
                for (uint32_t k = 0; k < pd->element_count && k < 64; k++) {
                    char want[48];
                    snprintf(want, sizeof want, "%s%u", pd->element[k].semantic, pd->element[k].index);
                    if (!strcasecmp(nm, want) || (!pd->element[k].index && !strcasecmp(nm, pd->element[k].semantic)))
                        out->attribute[k] = vs.info_1_0.vertex_inputs[i].attributeIndex;
                }
            }
            IRShaderReflectionReleaseVertexInfo(&vs);
        }
        IRVersionedCSInfo cs;
        if (stage == IRShaderStageCompute && IRShaderReflectionCopyComputeInfo(refl, IRReflectionVersion_1_0, &cs)) {
            memcpy(out->tg, cs.info_1_0.tg_size, sizeof out->tg);
            IRShaderReflectionReleaseComputeInfo(&cs);
        }
    } else problem = @"no Metal library from the converter";
    IRShaderReflectionDestroy(refl);
    IRMetalLibBinaryDestroy(lib);
    IRObjectDestroy(obj);
    IRObjectDestroy(in);
    return problem;
}

// ---- D3D12's enums to Metal's ----
static MTLBlendFactor blend_factor(uint32_t b) {
    static const MTLBlendFactor t[] = {MTLBlendFactorZero, MTLBlendFactorZero, MTLBlendFactorOne, MTLBlendFactorSourceColor,
        MTLBlendFactorOneMinusSourceColor, MTLBlendFactorSourceAlpha, MTLBlendFactorOneMinusSourceAlpha,
        MTLBlendFactorDestinationAlpha, MTLBlendFactorOneMinusDestinationAlpha, MTLBlendFactorDestinationColor,
        MTLBlendFactorOneMinusDestinationColor, MTLBlendFactorSourceAlphaSaturated, MTLBlendFactorZero, MTLBlendFactorZero,
        MTLBlendFactorBlendColor, MTLBlendFactorOneMinusBlendColor, MTLBlendFactorSource1Color,
        MTLBlendFactorOneMinusSource1Color, MTLBlendFactorSource1Alpha, MTLBlendFactorOneMinusSource1Alpha,
        MTLBlendFactorBlendAlpha, MTLBlendFactorOneMinusBlendAlpha};
    return b < sizeof t / sizeof *t ? t[b] : MTLBlendFactorOne;
}
static int is_dual_source(uint32_t b) { return b >= 16 && b <= 19; }
static MTLBlendOperation blend_op(uint32_t o) {
    switch (o) { case 2: return MTLBlendOperationSubtract; case 3: return MTLBlendOperationReverseSubtract;
                 case 4: return MTLBlendOperationMin; case 5: return MTLBlendOperationMax; default: return MTLBlendOperationAdd; }
}
MTLCompareFunction ue5m_compare(uint32_t f) {
    static const MTLCompareFunction t[] = {MTLCompareFunctionNever, MTLCompareFunctionNever, MTLCompareFunctionLess,
        MTLCompareFunctionEqual, MTLCompareFunctionLessEqual, MTLCompareFunctionGreater, MTLCompareFunctionNotEqual,
        MTLCompareFunctionGreaterEqual, MTLCompareFunctionAlways};
    return f < sizeof t / sizeof *t ? t[f] : MTLCompareFunctionAlways;
}
static MTLStencilOperation stencil_op(uint32_t o) {
    static const MTLStencilOperation t[] = {MTLStencilOperationKeep, MTLStencilOperationKeep, MTLStencilOperationZero,
        MTLStencilOperationReplace, MTLStencilOperationIncrementClamp, MTLStencilOperationDecrementClamp,
        MTLStencilOperationInvert, MTLStencilOperationIncrementWrap, MTLStencilOperationDecrementWrap};
    return o < sizeof t / sizeof *t ? t[o] : MTLStencilOperationKeep;
}
static MTLVertexFormat vertex_format(uint32_t f) {
    switch (f) {
    case 2: return MTLVertexFormatFloat4; case 3: return MTLVertexFormatUInt4; case 4: return MTLVertexFormatInt4;
    case 6: return MTLVertexFormatFloat3; case 7: return MTLVertexFormatUInt3; case 8: return MTLVertexFormatInt3;
    case 10: return MTLVertexFormatHalf4; case 11: return MTLVertexFormatUShort4Normalized; case 12: return MTLVertexFormatUShort4;
    case 13: return MTLVertexFormatShort4Normalized; case 14: return MTLVertexFormatShort4;
    case 16: return MTLVertexFormatFloat2; case 17: return MTLVertexFormatUInt2; case 18: return MTLVertexFormatInt2;
    case 24: return MTLVertexFormatUInt1010102Normalized; case 26: return MTLVertexFormatFloatRG11B10;
    case 28: return MTLVertexFormatUChar4Normalized; case 29: return MTLVertexFormatUChar4Normalized;
    case 30: return MTLVertexFormatUChar4; case 31: return MTLVertexFormatChar4Normalized; case 32: return MTLVertexFormatChar4;
    case 34: return MTLVertexFormatHalf2; case 35: return MTLVertexFormatUShort2Normalized; case 36: return MTLVertexFormatUShort2;
    case 37: return MTLVertexFormatShort2Normalized; case 38: return MTLVertexFormatShort2;
    case 41: return MTLVertexFormatFloat; case 42: return MTLVertexFormatUInt; case 43: return MTLVertexFormatInt;
    case 49: return MTLVertexFormatUChar2Normalized; case 50: return MTLVertexFormatUChar2;
    case 51: return MTLVertexFormatChar2Normalized; case 52: return MTLVertexFormatChar2;
    case 54: return MTLVertexFormatHalf; case 56: return MTLVertexFormatUShortNormalized; case 57: return MTLVertexFormatUShort;
    case 58: return MTLVertexFormatShortNormalized; case 59: return MTLVertexFormatShort;
    case 61: return MTLVertexFormatUCharNormalized; case 62: return MTLVertexFormatUChar;
    case 63: return MTLVertexFormatCharNormalized; case 64: return MTLVertexFormatChar;
    case 87: case 88: return MTLVertexFormatUChar4Normalized_BGRA;
    default: return MTLVertexFormatInvalid;
    }
}

@implementation UE5MPipeline
@end

static int pipeline_create(void *p);
int ue5m_pipeline_create(void *p) {
    uint64_t t0 = ue5m_now_ns();
    int r = pipeline_create(p);
    ue5m_prof.pipelines++;
    ue5m_prof.pipeline_ns += ue5m_now_ns() - t0;
    return r;
}
static uint64_t fnv1a(const uint8_t *p, uint64_t n) {
    uint64_t h = 0xcbf29ce484222325ull;
    while (n--) { h ^= *p++; h *= 0x100000001b3ull; }
    return h;
}
static int pipeline_create(void *p) {
    struct uc_pipeline *a = p;
    const struct pipe_desc *d = a->desc;
    const uint8_t *blob = a->desc;
    UE5MRootSig *rs = a->rootsig ? OBJ(UE5MRootSig *, a->rootsig) : nil;
    if (!rs) { snprintf(a->error, sizeof a->error, "no root signature"); return 1; }
    @autoreleasepool {
        UE5MPipeline *pl = [UE5MPipeline new];
        pl.rootsig = rs;
        int first = d->compute ? PS_CS : PS_VS;
        pl->hash[0] = d->shader_size[first] ? fnv1a(blob + d->shader_offset[first], d->shader_size[first]) : 0;
        pl->hash[1] = !d->compute && d->shader_size[PS_PS] ? fnv1a(blob + d->shader_offset[PS_PS], d->shader_size[PS_PS]) : 0;
        NSError *e = nil;
        if (d->compute) {
            struct stage cs = {0};
            NSString *why = convert(blob + d->shader_offset[PS_CS], d->shader_size[PS_CS], rs.ir, 0, 0, d, &cs);
            if (why) { snprintf(a->error, sizeof a->error, "compute shader: %s", why.UTF8String); return 1; }
            pl.compute = [ue5m_device newComputePipelineStateWithFunction:cs.function error:&e];
            if (!pl.compute) { snprintf(a->error, sizeof a->error, "compute pipeline: %s", e.localizedDescription.UTF8String); return 1; }
            for (int i = 0; i < 3; i++) pl->tg[i] = cs.tg[i] ? cs.tg[i] : 1;
            pl->is_compute = 1;
            a->handle = HANDLE_OF(pl);
            return 0;
        }
        if (d->shader_size[PS_HS] || d->shader_size[PS_DS] || d->shader_size[PS_GS] || d->shader_size[PS_MS] || !d->shader_size[PS_VS]) {
            snprintf(a->error, sizeof a->error, "%s are not made yet", !d->shader_size[PS_VS] ? "mesh pipelines" :
                     d->shader_size[PS_GS] ? "geometry shaders" : "tessellation pipelines");
            return 1;
        }
        int dual = 0;
        for (int i = 0; i < 8; i++)
            if (d->blend[i].enable && (is_dual_source(d->blend[i].src) || is_dual_source(d->blend[i].dst) ||
                                       is_dual_source(d->blend[i].src_alpha) || is_dual_source(d->blend[i].dst_alpha))) dual = 1;
        struct stage vs = {0}, ps = {0};
        NSString *why = convert(blob + d->shader_offset[PS_VS], d->shader_size[PS_VS], rs.ir, 0, 0, d, &vs);
        if (why) { snprintf(a->error, sizeof a->error, "vertex shader: %s", why.UTF8String); return 1; }
        if (d->shader_size[PS_PS]) {
            why = convert(blob + d->shader_offset[PS_PS], d->shader_size[PS_PS], rs.ir, 1, dual, d, &ps);
            if (why) { snprintf(a->error, sizeof a->error, "pixel shader: %s", why.UTF8String); return 1; }
        }
        MTLRenderPipelineDescriptor *rd = [MTLRenderPipelineDescriptor new];
        rd.vertexFunction = vs.function;
        rd.fragmentFunction = ps.function;
        MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
        uint32_t used_slots = 0;
        for (uint32_t k = 0; k < d->element_count; k++) {
            if (vs.attribute[k] == 0xff) continue;
            const struct pipe_element *el = &d->element[k];
            MTLVertexAttributeDescriptor *at = vd.attributes[11 + vs.attribute[k]];   // kIRStageInAttributeStartIndex
            at.format = vertex_format(el->format);
            at.offset = el->offset;
            at.bufferIndex = 6 + el->slot;                                           // kIRVertexBufferBindPoint
            MTLVertexBufferLayoutDescriptor *l = vd.layouts[6 + el->slot];
            l.stride = MTLBufferLayoutStrideDynamic;
            l.stepFunction = el->per_instance ? (el->step_rate ? MTLVertexStepFunctionPerInstance : MTLVertexStepFunctionConstant)
                                              : MTLVertexStepFunctionPerVertex;
            l.stepRate = el->per_instance ? el->step_rate : 1;
            used_slots |= 1u << el->slot;
            if (at.format == MTLVertexFormatInvalid) MTRACE("vertex format %u has no Metal format", el->format);
        }
        rd.vertexDescriptor = vd;
        pl->vertex_slots = used_slots;
        for (uint32_t i = 0; i < d->rt_count && i < 8; i++) {
            MTLRenderPipelineColorAttachmentDescriptor *c = rd.colorAttachments[i];
            c.pixelFormat = ue5m_format(d->rt_format[i]);
            const struct pipe_blend *b = &d->blend[i];
            c.blendingEnabled = b->enable;
            c.sourceRGBBlendFactor = blend_factor(b->src); c.destinationRGBBlendFactor = blend_factor(b->dst);
            c.rgbBlendOperation = blend_op(b->op);
            c.sourceAlphaBlendFactor = blend_factor(b->src_alpha); c.destinationAlphaBlendFactor = blend_factor(b->dst_alpha);
            c.alphaBlendOperation = blend_op(b->op_alpha);
            c.writeMask = (b->write_mask & 1 ? MTLColorWriteMaskRed : 0) | (b->write_mask & 2 ? MTLColorWriteMaskGreen : 0) |
                          (b->write_mask & 4 ? MTLColorWriteMaskBlue : 0) | (b->write_mask & 8 ? MTLColorWriteMaskAlpha : 0);
        }
        MTLPixelFormat df = ue5m_format(d->ds_format);
        if (df != MTLPixelFormatInvalid) {
            rd.depthAttachmentPixelFormat = df;
            if (df == MTLPixelFormatDepth32Float_Stencil8 || df == MTLPixelFormatX32_Stencil8) rd.stencilAttachmentPixelFormat = df;
        }
        rd.rasterSampleCount = d->samples ? d->samples : 1;
        rd.alphaToCoverageEnabled = d->alpha_to_coverage;
        switch (d->topology_type) {
        case 1: rd.inputPrimitiveTopology = MTLPrimitiveTopologyClassPoint; break;
        case 2: rd.inputPrimitiveTopology = MTLPrimitiveTopologyClassLine; break;
        case 3: rd.inputPrimitiveTopology = MTLPrimitiveTopologyClassTriangle; break;
        default: break;
        }
        pl.render = [ue5m_device newRenderPipelineStateWithDescriptor:rd error:&e];
        if (!pl.render) { snprintf(a->error, sizeof a->error, "render pipeline: %s", e.localizedDescription.UTF8String); return 1; }
        pl->needs_draw_params = vs.needs_draw_params;
        if (df != MTLPixelFormatInvalid) {
            MTLDepthStencilDescriptor *ds = [MTLDepthStencilDescriptor new];
            ds.depthCompareFunction = d->depth_enable ? ue5m_compare(d->depth_func) : MTLCompareFunctionAlways;
            ds.depthWriteEnabled = d->depth_enable && d->depth_write;
            if (d->stencil_enable) {
                const struct pipe_stencil_face *f[2] = {&d->front, &d->back};
                MTLStencilDescriptor *s[2] = {[MTLStencilDescriptor new], [MTLStencilDescriptor new]};
                for (int i = 0; i < 2; i++) {
                    s[i].stencilCompareFunction = ue5m_compare(f[i]->func);
                    s[i].stencilFailureOperation = stencil_op(f[i]->fail);
                    s[i].depthFailureOperation = stencil_op(f[i]->depth_fail);
                    s[i].depthStencilPassOperation = stencil_op(f[i]->pass);
                    s[i].readMask = d->stencil_read_mask; s[i].writeMask = d->stencil_write_mask;
                }
                ds.frontFaceStencil = s[0]; ds.backFaceStencil = s[1];
            }
            pl.depth = [ue5m_device newDepthStencilStateWithDescriptor:ds];
        }
        pl->cull = d->cull == 2 ? MTLCullModeFront : d->cull == 3 ? MTLCullModeBack : MTLCullModeNone;
        pl->front_ccw = d->front_ccw;
        pl->wireframe = d->fill == 2;
        pl->depth_clip = d->depth_clip;
        pl->depth_bias = (float)d->depth_bias; pl->depth_bias_clamp = d->depth_bias_clamp; pl->slope_bias = d->slope_scaled_depth_bias;
        pl->has_depth = df != MTLPixelFormatInvalid;
        a->handle = HANDLE_OF(pl);
    }
    return 0;
}
