// Kiln: VK_NV_ray_tracing (Wolfenstein: Youngblood's ray tracing), offered with the KHR ray tracing functions
// (an M3 or later; IDM_RT=0: off). NVIDIA's extension came before KHR's and differs from it mostly in how it names memory:
//   - a structure has memory of its own (vkGetAccelerationStructureMemoryRequirementsNV,
//     vkBindAccelerationStructureMemoryNV): here a buffer on that memory, and a KHR structure on the buffer;
//   - geometry, instances and scratch are buffers and offsets: here their buffer device addresses;
//   - an instance names its bottom level structure by vkGetAccelerationStructureHandleNV: here the KHR address;
//   - a trace names its shader binding tables by buffer, offset and stride: here KHR's address regions;
//   - the descriptor type and the compacted size query type have values of their own (icd.m changes them to KHR's).
// The shaders' NV instructions are rewritten with KHR's (rtconv.cpp). Everything else is rtapi.m's.
#include "idm.h"
#define IDM_EXTERN(ret, name, params) ret VKAPI_CALL idm_##name params;
#include "idm_funcs.h"
#undef IDM_EXTERN

#define NV_MAGIC 0x564e5341u   // "ASNV"
typedef struct IdmNvAs {
    uint32_t magic;
    VkAccelerationStructureTypeKHR type;
    VkBuildAccelerationStructureFlagsKHR flags;
    VkDeviceSize size, build_scratch, update_scratch;   // what vkGetAccelerationStructureMemoryRequirementsNV gives
    VkBuffer buf;                                        // on the bound memory
    VkAccelerationStructureKHR khr;                      // on buf (0 until bound)
    VkDeviceAddress addr;                                // its handle, the KHR address
} IdmNvAs;

static IdmNvAs *nv_of(VkAccelerationStructureNV h) {
    IdmNvAs *a = (IdmNvAs *)(uintptr_t)h;
    return a && a->magic == NV_MAGIC ? a : NULL;
}
VkAccelerationStructureKHR idm_nv_as_khr(uint64_t h) { IdmNvAs *a = nv_of((VkAccelerationStructureNV)h); return a ? a->khr : VK_NULL_HANDLE; }

static VkDeviceAddress addr_of(VkDevice d, VkBuffer b, VkDeviceSize off) {
    if (!b) return 0;
    VkBufferDeviceAddressInfo i = {VK_STRUCTURE_TYPE_BUFFER_DEVICE_ADDRESS_INFO, NULL, b};
    VkDeviceAddress a = IDM_CALL(vkGetBufferDeviceAddress, U(d), U(&i));
    return a ? a + off : 0;
}

// One NV geometry as KHR's: with addresses for a build (d given), without for the sizes
static uint32_t geo_khr(VkDevice d, const VkGeometryNV *g, VkAccelerationStructureGeometryKHR *o, bool addresses) {
    memset(o, 0, sizeof *o);
    o->sType = VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_GEOMETRY_KHR;
    o->flags = g->flags;   // (opaque, no duplicate any hit: the same bits)
    if (g->geometryType != VK_GEOMETRY_TYPE_TRIANGLES_NV) {   // AABBs: rn_rt.m builds them empty (no intersection shaders)
        o->geometryType = VK_GEOMETRY_TYPE_AABBS_KHR;
        o->geometry.aabbs.sType = VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_GEOMETRY_AABBS_DATA_KHR;
        o->geometry.aabbs.stride = g->geometry.aabbs.stride;
        if (addresses) o->geometry.aabbs.data.deviceAddress = addr_of(d, g->geometry.aabbs.aabbData, g->geometry.aabbs.offset);
        return g->geometry.aabbs.numAABBs;
    }
    const VkGeometryTrianglesNV *t = &g->geometry.triangles;
    VkAccelerationStructureGeometryTrianglesDataKHR *k = &o->geometry.triangles;
    o->geometryType = VK_GEOMETRY_TYPE_TRIANGLES_KHR;
    k->sType = VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_GEOMETRY_TRIANGLES_DATA_KHR;
    k->vertexFormat = t->vertexFormat; k->vertexStride = t->vertexStride;
    k->maxVertex = t->vertexCount ? t->vertexCount - 1 : 0;
    k->indexType = t->indexType;   // (VK_INDEX_TYPE_NONE_NV is KHR's NONE)
    if (addresses) {
        k->vertexData.deviceAddress = addr_of(d, t->vertexData, t->vertexOffset);
        if (t->indexType != VK_INDEX_TYPE_NONE_KHR) k->indexData.deviceAddress = addr_of(d, t->indexData, t->indexOffset);
        k->transformData.deviceAddress = addr_of(d, t->transformData, t->transformOffset);
    }
    return (t->indexType == VK_INDEX_TYPE_NONE_KHR ? t->vertexCount : t->indexCount) / 3;
}

// A build of info as KHR's: the geometry list (allocated: free it) and its primitive counts
static VkAccelerationStructureGeometryKHR *build_khr(VkDevice d, const VkAccelerationStructureInfoNV *info, VkBuffer inst, VkDeviceSize inst_off,
                                                     bool addresses, VkAccelerationStructureBuildGeometryInfoKHR *bi, uint32_t **counts) {
    bool top = info->type == VK_ACCELERATION_STRUCTURE_TYPE_TOP_LEVEL_NV;
    uint32_t n = top ? 1 : info->geometryCount;
    VkAccelerationStructureGeometryKHR *g = calloc(n ? n : 1, sizeof *g);
    *counts = calloc(n ? n : 1, sizeof **counts);
    if (top) {
        g->sType = VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_GEOMETRY_KHR;
        g->geometryType = VK_GEOMETRY_TYPE_INSTANCES_KHR;
        g->geometry.instances.sType = VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_GEOMETRY_INSTANCES_DATA_KHR;
        g->geometry.instances.arrayOfPointers = VK_FALSE;   // (VkGeometryInstanceNV is KHR's instance record)
        if (addresses) g->geometry.instances.data.deviceAddress = addr_of(d, inst, inst_off);
        (*counts)[0] = info->instanceCount;
    } else for (uint32_t i = 0; i < n; i++) (*counts)[i] = geo_khr(d, &info->pGeometries[i], &g[i], addresses);
    *bi = (VkAccelerationStructureBuildGeometryInfoKHR){VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_BUILD_GEOMETRY_INFO_KHR};
    bi->type = top ? VK_ACCELERATION_STRUCTURE_TYPE_TOP_LEVEL_KHR : VK_ACCELERATION_STRUCTURE_TYPE_BOTTOM_LEVEL_KHR;
    bi->flags = info->flags;   // (the same bits)
    bi->mode = VK_BUILD_ACCELERATION_STRUCTURE_MODE_BUILD_KHR;
    bi->geometryCount = n; bi->pGeometries = g;
    return g;
}

// ---- structures ----
VkResult VKAPI_CALL idm_CreateAccelerationStructureNV(VkDevice d, const VkAccelerationStructureCreateInfoNV *ci, const VkAllocationCallbacks *al,
                                                      VkAccelerationStructureNV *out) {
    (void)al;
    IdmNvAs *a = calloc(1, sizeof *a);
    a->magic = NV_MAGIC;
    a->type = ci->info.type == VK_ACCELERATION_STRUCTURE_TYPE_TOP_LEVEL_NV ? VK_ACCELERATION_STRUCTURE_TYPE_TOP_LEVEL_KHR : VK_ACCELERATION_STRUCTURE_TYPE_BOTTOM_LEVEL_KHR;
    a->flags = ci->info.flags;
    VkAccelerationStructureBuildGeometryInfoKHR bi; uint32_t *counts;
    VkAccelerationStructureGeometryKHR *g = build_khr(d, &ci->info, VK_NULL_HANDLE, 0, false, &bi, &counts);
    VkAccelerationStructureBuildSizesInfoKHR si = {VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_BUILD_SIZES_INFO_KHR};
    idm_GetAccelerationStructureBuildSizesKHR(d, VK_ACCELERATION_STRUCTURE_BUILD_TYPE_DEVICE_KHR, &bi, counts, &si);
    free(g); free(counts);
    a->size = MAX(si.accelerationStructureSize, ci->compactedSize);   // (a compacted copy's target: its size given)
    a->build_scratch = si.buildScratchSize; a->update_scratch = si.updateScratchSize;
    *out = (VkAccelerationStructureNV)(uintptr_t)a;
    IDM_ONCE(4, "rt: NV structure made (%s, %u geometries, %u instances, %llu bytes)\n", a->type == VK_ACCELERATION_STRUCTURE_TYPE_TOP_LEVEL_KHR ? "top" : "bottom",
             ci->info.geometryCount, ci->info.instanceCount, (unsigned long long)a->size);
    return VK_SUCCESS;
}
void VKAPI_CALL idm_DestroyAccelerationStructureNV(VkDevice d, VkAccelerationStructureNV h, const VkAllocationCallbacks *al) {
    IdmNvAs *a = nv_of(h);
    if (!a) return;
    if (a->khr) idm_DestroyAccelerationStructureKHR(d, a->khr, al);
    if (a->buf) IDM_CALL(vkDestroyBuffer, U(d), U(a->buf), 0);
    a->magic = 0; free(a);
}
// the memory types a buffer can take (asked once, of a small buffer)
static uint32_t buffer_types(VkDevice d) {
    static _Atomic uint32_t bits;
    if (bits) return bits;
    VkBufferCreateInfo bi = {VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, NULL, 0, 256,
                             VK_BUFFER_USAGE_ACCELERATION_STRUCTURE_STORAGE_BIT_KHR | VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT};
    uint64_t b = 0; VkMemoryRequirements r = {0};
    if (IDM_CALL(vkCreateBuffer, U(d), U(&bi), 0, U(&b)) == VK_SUCCESS) {
        IDM_CALL(vkGetBufferMemoryRequirements, U(d), b, U(&r));
        IDM_CALL(vkDestroyBuffer, U(d), b, 0);
    }
    return bits = r.memoryTypeBits ? r.memoryTypeBits : 1;
}
void VKAPI_CALL idm_GetAccelerationStructureMemoryRequirementsNV(VkDevice d, const VkAccelerationStructureMemoryRequirementsInfoNV *i,
                                                                 VkMemoryRequirements2KHR *r) {
    IdmNvAs *a = nv_of(i->accelerationStructure);
    VkDeviceSize s = !a ? 256 : i->type == VK_ACCELERATION_STRUCTURE_MEMORY_REQUIREMENTS_TYPE_BUILD_SCRATCH_NV ? a->build_scratch
                   : i->type == VK_ACCELERATION_STRUCTURE_MEMORY_REQUIREMENTS_TYPE_UPDATE_SCRATCH_NV ? a->update_scratch : a->size;
    r->memoryRequirements.size = (MAX(s, 256) + 255) & ~(VkDeviceSize)255;
    r->memoryRequirements.alignment = 256;
    r->memoryRequirements.memoryTypeBits = buffer_types(d);
}
VkResult VKAPI_CALL idm_BindAccelerationStructureMemoryNV(VkDevice d, uint32_t n, const VkBindAccelerationStructureMemoryInfoNV *bi) {
    for (uint32_t k = 0; k < n; k++) {
        IdmNvAs *a = nv_of(bi[k].accelerationStructure);
        if (!a) return VK_ERROR_UNKNOWN;
        if (a->khr) { idm_DestroyAccelerationStructureKHR(d, a->khr, NULL); a->khr = 0; }   // (bound again)
        if (a->buf) { IDM_CALL(vkDestroyBuffer, U(d), U(a->buf), 0); a->buf = 0; }
        VkBufferCreateInfo ci = {VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, NULL, 0, (a->size + 255) & ~(VkDeviceSize)255,
                                 VK_BUFFER_USAGE_ACCELERATION_STRUCTURE_STORAGE_BIT_KHR | VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT};
        uint64_t b = 0;
        VkResult r = (VkResult)IDM_CALL(vkCreateBuffer, U(d), U(&ci), 0, U(&b));
        if (!r) r = (VkResult)IDM_CALL(vkBindBufferMemory, U(d), b, U(bi[k].memory), bi[k].memoryOffset);
        if (r) { if (b) IDM_CALL(vkDestroyBuffer, U(d), b, 0); return r; }
        a->buf = (VkBuffer)b;
        VkAccelerationStructureCreateInfoKHR kc = {VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_CREATE_INFO_KHR, NULL, 0, a->buf, 0, a->size, a->type, 0};
        r = idm_CreateAccelerationStructureKHR(d, &kc, NULL, &a->khr);
        if (r) return r;
        VkAccelerationStructureDeviceAddressInfoKHR ai = {VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_DEVICE_ADDRESS_INFO_KHR, NULL, a->khr};
        a->addr = idm_GetAccelerationStructureDeviceAddressKHR(d, &ai);
    }
    return VK_SUCCESS;
}
VkResult VKAPI_CALL idm_GetAccelerationStructureHandleNV(VkDevice d, VkAccelerationStructureNV h, size_t size, void *data) {
    (void)d;
    IdmNvAs *a = nv_of(h);
    if (!a || !a->khr || size < 8) return VK_ERROR_UNKNOWN;
    memcpy(data, &a->addr, 8);
    return VK_SUCCESS;
}
void VKAPI_CALL idm_CmdBuildAccelerationStructureNV(VkCommandBuffer cb, const VkAccelerationStructureInfoNV *info, VkBuffer inst, VkDeviceSize inst_off,
                                                    VkBool32 update, VkAccelerationStructureNV dst, VkAccelerationStructureNV src,
                                                    VkBuffer scratch, VkDeviceSize scratch_off) {
    IdmNvAs *D = nv_of(dst), *S = nv_of(src);
    if (!D || !D->khr) { IDM_ONCE(4, "rt: an NV build into a structure with no memory (skipped)\n"); return; }
    VkDevice d = VK_NULL_HANDLE;   // (the renderer's address functions take no device)
    VkAccelerationStructureBuildGeometryInfoKHR bi; uint32_t *counts;
    VkAccelerationStructureGeometryKHR *g = build_khr(d, info, inst, inst_off, true, &bi, &counts);
    bi.mode = update && S && S->khr ? VK_BUILD_ACCELERATION_STRUCTURE_MODE_UPDATE_KHR : VK_BUILD_ACCELERATION_STRUCTURE_MODE_BUILD_KHR;
    bi.srcAccelerationStructure = bi.mode == VK_BUILD_ACCELERATION_STRUCTURE_MODE_UPDATE_KHR ? S->khr : VK_NULL_HANDLE;
    bi.dstAccelerationStructure = D->khr;
    bi.scratchData.deviceAddress = addr_of(d, scratch, scratch_off);
    VkAccelerationStructureBuildRangeInfoKHR *r = calloc(bi.geometryCount ? bi.geometryCount : 1, sizeof *r);
    for (uint32_t i = 0; i < bi.geometryCount; i++) r[i].primitiveCount = counts[i];
    const VkAccelerationStructureBuildRangeInfoKHR *rr = r;
    idm_CmdBuildAccelerationStructuresKHR(cb, 1, &bi, &rr);
    free(r); free(g); free(counts);
}
void VKAPI_CALL idm_CmdCopyAccelerationStructureNV(VkCommandBuffer cb, VkAccelerationStructureNV dst, VkAccelerationStructureNV src,
                                                   VkCopyAccelerationStructureModeKHR mode) {
    IdmNvAs *D = nv_of(dst), *S = nv_of(src);
    if (!D || !S || !D->khr || !S->khr) return;
    VkCopyAccelerationStructureInfoKHR ci = {VK_STRUCTURE_TYPE_COPY_ACCELERATION_STRUCTURE_INFO_KHR, NULL, S->khr, D->khr, mode};   // (clone, compact: the same values)
    idm_CmdCopyAccelerationStructureKHR(cb, &ci);
}
void VKAPI_CALL idm_CmdWriteAccelerationStructuresPropertiesNV(VkCommandBuffer cb, uint32_t n, const VkAccelerationStructureNV *as, VkQueryType t,
                                                               VkQueryPool pool, uint32_t first) {
    VkAccelerationStructureKHR *k = calloc(n ? n : 1, sizeof *k);
    for (uint32_t i = 0; i < n; i++) k[i] = idm_nv_as_khr((uint64_t)as[i]);
    if ((uint32_t)t == VK_QUERY_TYPE_ACCELERATION_STRUCTURE_COMPACTED_SIZE_NV) t = VK_QUERY_TYPE_ACCELERATION_STRUCTURE_COMPACTED_SIZE_KHR;
    idm_CmdWriteAccelerationStructuresPropertiesKHR(cb, n, k, t, pool, first);
    free(k);
}

// ---- pipelines and traces ----
VkResult VKAPI_CALL idm_CreateRayTracingPipelinesNV(VkDevice d, VkPipelineCache c, uint32_t n, const VkRayTracingPipelineCreateInfoNV *ci,
                                                    const VkAllocationCallbacks *al, VkPipeline *out) {
    VkResult res = VK_SUCCESS;
    for (uint32_t i = 0; i < n; i++) {
        VkRayTracingShaderGroupCreateInfoKHR *g = calloc(ci[i].groupCount ? ci[i].groupCount : 1, sizeof *g);
        for (uint32_t k = 0; k < ci[i].groupCount; k++) {
            const VkRayTracingShaderGroupCreateInfoNV *s = &ci[i].pGroups[k];
            g[k] = (VkRayTracingShaderGroupCreateInfoKHR){VK_STRUCTURE_TYPE_RAY_TRACING_SHADER_GROUP_CREATE_INFO_KHR, NULL, s->type,
                                                          s->generalShader, s->closestHitShader, s->anyHitShader, s->intersectionShader, NULL};
        }
        VkRayTracingPipelineCreateInfoKHR k = {VK_STRUCTURE_TYPE_RAY_TRACING_PIPELINE_CREATE_INFO_KHR};
        k.flags = ci[i].flags; k.stageCount = ci[i].stageCount; k.pStages = ci[i].pStages;
        k.groupCount = ci[i].groupCount; k.pGroups = g;
        k.maxPipelineRayRecursionDepth = MIN(ci[i].maxRecursionDepth, 1u);
        k.layout = ci[i].layout; k.basePipelineHandle = ci[i].basePipelineHandle; k.basePipelineIndex = ci[i].basePipelineIndex;
        VkResult r = idm_CreateRayTracingPipelinesKHR(d, VK_NULL_HANDLE, c, 1, &k, al, &out[i]);
        free(g);
        if (r) { out[i] = VK_NULL_HANDLE; res = r; }
    }
    IDM_ONCE(4, "rt: NV ray tracing pipeline made (%u at once)\n", n);
    return res;
}
VkResult VKAPI_CALL idm_GetRayTracingShaderGroupHandlesNV(VkDevice d, VkPipeline p, uint32_t first, uint32_t n, size_t size, void *data) {
    return idm_GetRayTracingShaderGroupHandlesKHR(d, p, first, n, size, data);
}
VkResult VKAPI_CALL idm_CompileDeferredNV(VkDevice d, VkPipeline p, uint32_t shader) { (void)d; (void)p; (void)shader; return VK_SUCCESS; }
void VKAPI_CALL idm_CmdTraceRaysNV(VkCommandBuffer cb, VkBuffer rg_b, VkDeviceSize rg_o, VkBuffer ms_b, VkDeviceSize ms_o, VkDeviceSize ms_s,
                                   VkBuffer ht_b, VkDeviceSize ht_o, VkDeviceSize ht_s, VkBuffer cl_b, VkDeviceSize cl_o, VkDeviceSize cl_s,
                                   uint32_t w, uint32_t h, uint32_t depth) {
    VkDevice d = VK_NULL_HANDLE;
    // (the trace kernel reads a region's address and stride; the sizes are what Vulkan asks to be there)
    VkStridedDeviceAddressRegionKHR rg = {addr_of(d, rg_b, rg_o), 32, 32};
    VkStridedDeviceAddressRegionKHR ms = {addr_of(d, ms_b, ms_o), ms_s, ms_b ? MAX(ms_s, 32) : 0};
    VkStridedDeviceAddressRegionKHR ht = {addr_of(d, ht_b, ht_o), ht_s, ht_b ? MAX(ht_s, 32) : 0};
    VkStridedDeviceAddressRegionKHR cl = {addr_of(d, cl_b, cl_o), cl_s, 0};   // (callable shaders do not run: none asked for)
    IDM_ONCE(2, "rt: NV trace %ux%ux%u\n", w, h, depth);
    idm_CmdTraceRaysKHR(cb, &rg, &ms, &ht, &cl, w, h, depth);
}

// ---- descriptors (icd.m): NV's type and write structure as KHR's ----
// the writes with NV's type: a copy with KHR's type and a KHR pNext naming the KHR structures (free with nv_writes_free)
VkWriteDescriptorSet *idm_nv_writes(uint32_t n, const VkWriteDescriptorSet *w) {
    bool any = false;
    for (uint32_t i = 0; i < n && !any; i++) any = (uint32_t)w[i].descriptorType == VK_DESCRIPTOR_TYPE_ACCELERATION_STRUCTURE_NV;
    if (!any) return NULL;
    VkWriteDescriptorSet *o = malloc(n * sizeof *o);
    memcpy(o, w, n * sizeof *o);
    for (uint32_t i = 0; i < n; i++) {
        if ((uint32_t)w[i].descriptorType != VK_DESCRIPTOR_TYPE_ACCELERATION_STRUCTURE_NV) continue;
        o[i].descriptorType = VK_DESCRIPTOR_TYPE_ACCELERATION_STRUCTURE_KHR;
        const VkBaseInStructure *s = w[i].pNext;
        while (s && s->sType != VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET_ACCELERATION_STRUCTURE_NV) s = s->pNext;
        const VkWriteDescriptorSetAccelerationStructureNV *nv = (const void *)s;
        uint32_t c = nv ? nv->accelerationStructureCount : 0;
        VkWriteDescriptorSetAccelerationStructureKHR *k = calloc(1, sizeof *k + (c ? c : 1) * sizeof(VkAccelerationStructureKHR));
        VkAccelerationStructureKHR *h = (VkAccelerationStructureKHR *)(k + 1);
        for (uint32_t j = 0; j < c; j++) h[j] = idm_nv_as_khr((uint64_t)nv->pAccelerationStructures[j]);
        *k = (VkWriteDescriptorSetAccelerationStructureKHR){VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET_ACCELERATION_STRUCTURE_KHR, NULL, c, h};
        o[i].pNext = k;
    }
    return o;
}
void idm_nv_writes_free(uint32_t n, VkWriteDescriptorSet *o, const VkWriteDescriptorSet *w) {
    if (!o) return;
    for (uint32_t i = 0; i < n; i++) if (o[i].pNext != w[i].pNext) free((void *)o[i].pNext);
    free(o);
}
