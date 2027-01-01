// Kiln: the ray tracing functions (VK_KHR_ray_tracing_pipeline, VK_KHR_acceleration_structure,
// VK_KHR_deferred_host_operations), offered on an M3 or later unless IDM_RT=0 (rn_device.m). They are DOOM Eternal Recomp's
// (src/render/rn_rt.m, MIT), called through idm_call as the renderer's other Vulkan functions are; what Metal has no
// counterpart for and the games do not use (host builds and copies, indirect traces, callable shaders) is refused and
// logged.
#include "idm.h"

// ---- deferred host operations: everything completes at once ----
VkResult VKAPI_CALL idm_CreateDeferredOperationKHR(VkDevice d, const VkAllocationCallbacks *a, VkDeferredOperationKHR *op) {
    return (VkResult)IDM_CALL(vkCreateDeferredOperationKHR, U(d), U(a), U(op));
}
void VKAPI_CALL idm_DestroyDeferredOperationKHR(VkDevice d, VkDeferredOperationKHR op, const VkAllocationCallbacks *a) {
    IDM_CALL(vkDestroyDeferredOperationKHR, U(d), (uint64_t)op, U(a));
}
uint32_t VKAPI_CALL idm_GetDeferredOperationMaxConcurrencyKHR(VkDevice d, VkDeferredOperationKHR op) {
    return (uint32_t)IDM_CALL(vkGetDeferredOperationMaxConcurrencyKHR, U(d), (uint64_t)op);
}
VkResult VKAPI_CALL idm_GetDeferredOperationResultKHR(VkDevice d, VkDeferredOperationKHR op) {
    return (VkResult)IDM_CALL(vkGetDeferredOperationResultKHR, U(d), (uint64_t)op);
}
VkResult VKAPI_CALL idm_DeferredOperationJoinKHR(VkDevice d, VkDeferredOperationKHR op) {
    return (VkResult)IDM_CALL(vkDeferredOperationJoinKHR, U(d), (uint64_t)op);
}

// ---- pipelines ----
VkResult VKAPI_CALL idm_CreateRayTracingPipelinesKHR(VkDevice d, VkDeferredOperationKHR op, VkPipelineCache c, uint32_t n,
                                                     const VkRayTracingPipelineCreateInfoKHR *ci, const VkAllocationCallbacks *a, VkPipeline *out) {
    return (VkResult)IDM_CALL(vkCreateRayTracingPipelinesKHR, U(d), (uint64_t)op, (uint64_t)c, n, U(ci), U(a), U(out));
}
VkResult VKAPI_CALL idm_GetRayTracingShaderGroupHandlesKHR(VkDevice d, VkPipeline p, uint32_t first, uint32_t n, size_t size, void *data) {
    return (VkResult)IDM_CALL(vkGetRayTracingShaderGroupHandlesKHR, U(d), (uint64_t)p, first, n, size, U(data));
}
VkResult VKAPI_CALL idm_GetRayTracingCaptureReplayShaderGroupHandlesKHR(VkDevice d, VkPipeline p, uint32_t first, uint32_t n, size_t size, void *data) {
    return idm_GetRayTracingShaderGroupHandlesKHR(d, p, first, n, size, data);
}
// the trace kernel keeps its stack in registers: no stack size to give or set
VkDeviceSize VKAPI_CALL idm_GetRayTracingShaderGroupStackSizeKHR(VkDevice d, VkPipeline p, uint32_t g, VkShaderGroupShaderKHR s) {
    (void)d; (void)p; (void)g; (void)s; return 0;
}
void VKAPI_CALL idm_CmdSetRayTracingPipelineStackSizeKHR(VkCommandBuffer cb, uint32_t size) { (void)cb; (void)size; }

// ---- acceleration structures ----
VkResult VKAPI_CALL idm_CreateAccelerationStructureKHR(VkDevice d, const VkAccelerationStructureCreateInfoKHR *ci, const VkAllocationCallbacks *a,
                                                       VkAccelerationStructureKHR *out) {
    return (VkResult)IDM_CALL(vkCreateAccelerationStructureKHR, U(d), U(ci), U(a), U(out));
}
void VKAPI_CALL idm_DestroyAccelerationStructureKHR(VkDevice d, VkAccelerationStructureKHR as, const VkAllocationCallbacks *a) {
    IDM_CALL(vkDestroyAccelerationStructureKHR, U(d), (uint64_t)as, U(a));
}
VkDeviceAddress VKAPI_CALL idm_GetAccelerationStructureDeviceAddressKHR(VkDevice d, const VkAccelerationStructureDeviceAddressInfoKHR *i) {
    return IDM_CALL(vkGetAccelerationStructureDeviceAddressKHR, U(d), U(i));
}
void VKAPI_CALL idm_GetDeviceAccelerationStructureCompatibilityKHR(VkDevice d, const VkAccelerationStructureVersionInfoKHR *v,
                                                                   VkAccelerationStructureCompatibilityKHR *out) {
    IDM_CALL(vkGetDeviceAccelerationStructureCompatibilityKHR, U(d), U(v), U(out));
}
void VKAPI_CALL idm_GetAccelerationStructureBuildSizesKHR(VkDevice d, VkAccelerationStructureBuildTypeKHR t, const VkAccelerationStructureBuildGeometryInfoKHR *bi,
                                                          const uint32_t *max, VkAccelerationStructureBuildSizesInfoKHR *out) {
    IDM_CALL(vkGetAccelerationStructureBuildSizesKHR, U(d), (uint64_t)t, U(bi), U(max), U(out));
}
void VKAPI_CALL idm_CmdBuildAccelerationStructuresKHR(VkCommandBuffer cb, uint32_t n, const VkAccelerationStructureBuildGeometryInfoKHR *bi,
                                                      const VkAccelerationStructureBuildRangeInfoKHR *const *ranges) {
    IDM_STREAM(cb);
    IDM_CALL(vkCmdBuildAccelerationStructuresKHR, U(cb), n, U(bi), U(ranges));
}
void VKAPI_CALL idm_CmdWriteAccelerationStructuresPropertiesKHR(VkCommandBuffer cb, uint32_t n, const VkAccelerationStructureKHR *as, VkQueryType t,
                                                                VkQueryPool pool, uint32_t first) {
    IDM_STREAM(cb);
    IDM_CALL(vkCmdWriteAccelerationStructuresPropertiesKHR, U(cb), n, U(as), (uint64_t)t, (uint64_t)pool, first);
}
void VKAPI_CALL idm_CmdCopyAccelerationStructureKHR(VkCommandBuffer cb, const VkCopyAccelerationStructureInfoKHR *i) {
    IDM_STREAM(cb);
    IDM_CALL(vkCmdCopyAccelerationStructureKHR, U(cb), U(i));
}

// ---- traces ----
void VKAPI_CALL idm_CmdTraceRaysKHR(VkCommandBuffer cb, const VkStridedDeviceAddressRegionKHR *rg, const VkStridedDeviceAddressRegionKHR *ms,
                                    const VkStridedDeviceAddressRegionKHR *ht, const VkStridedDeviceAddressRegionKHR *cl, uint32_t w, uint32_t h, uint32_t d) {
    IdmCmd *ic = (IdmCmd *)cb; IDM_STREAM(cb);
    if (cl && cl->size) IDM_ONCE(4, "rt: a trace with callable shaders (not supported: none run)\n");
    @autoreleasepool { IDM_CALL(vkCmdTraceRaysKHR, U(cb), U(rg), U(ms), U(ht), U(cl), w, h, d); }
    ic->last_comp_pipe = NULL;   // (the compute encoder now has the trace kernel: the next dispatch sets its own)
}

// ---- not supported: logged, refused ----
#define REFUSE(what) IDM_ONCE(4, "rt: " what " is not supported (refused)\n")
void VKAPI_CALL idm_CmdTraceRaysIndirectKHR(VkCommandBuffer cb, const VkStridedDeviceAddressRegionKHR *rg, const VkStridedDeviceAddressRegionKHR *ms,
                                            const VkStridedDeviceAddressRegionKHR *ht, const VkStridedDeviceAddressRegionKHR *cl, VkDeviceAddress a) {
    (void)cb; (void)rg; (void)ms; (void)ht; (void)cl; (void)a; REFUSE("vkCmdTraceRaysIndirectKHR");
}
void VKAPI_CALL idm_CmdBuildAccelerationStructuresIndirectKHR(VkCommandBuffer cb, uint32_t n, const VkAccelerationStructureBuildGeometryInfoKHR *bi,
                                                              const VkDeviceAddress *a, const uint32_t *st, const uint32_t *const *mx) {
    (void)cb; (void)n; (void)bi; (void)a; (void)st; (void)mx; REFUSE("vkCmdBuildAccelerationStructuresIndirectKHR");
}
void VKAPI_CALL idm_CmdCopyAccelerationStructureToMemoryKHR(VkCommandBuffer cb, const VkCopyAccelerationStructureToMemoryInfoKHR *i) {
    (void)cb; (void)i; REFUSE("vkCmdCopyAccelerationStructureToMemoryKHR");
}
void VKAPI_CALL idm_CmdCopyMemoryToAccelerationStructureKHR(VkCommandBuffer cb, const VkCopyMemoryToAccelerationStructureInfoKHR *i) {
    (void)cb; (void)i; REFUSE("vkCmdCopyMemoryToAccelerationStructureKHR");
}
// host commands (accelerationStructureHostCommands is not offered)
VkResult VKAPI_CALL idm_BuildAccelerationStructuresKHR(VkDevice d, VkDeferredOperationKHR op, uint32_t n, const VkAccelerationStructureBuildGeometryInfoKHR *bi,
                                                       const VkAccelerationStructureBuildRangeInfoKHR *const *r) {
    (void)d; (void)op; (void)n; (void)bi; (void)r; REFUSE("vkBuildAccelerationStructuresKHR (host)"); return VK_ERROR_FEATURE_NOT_PRESENT;
}
VkResult VKAPI_CALL idm_CopyAccelerationStructureKHR(VkDevice d, VkDeferredOperationKHR op, const VkCopyAccelerationStructureInfoKHR *i) {
    (void)d; (void)op; (void)i; REFUSE("vkCopyAccelerationStructureKHR (host)"); return VK_ERROR_FEATURE_NOT_PRESENT;
}
VkResult VKAPI_CALL idm_CopyAccelerationStructureToMemoryKHR(VkDevice d, VkDeferredOperationKHR op, const VkCopyAccelerationStructureToMemoryInfoKHR *i) {
    (void)d; (void)op; (void)i; REFUSE("vkCopyAccelerationStructureToMemoryKHR (host)"); return VK_ERROR_FEATURE_NOT_PRESENT;
}
VkResult VKAPI_CALL idm_CopyMemoryToAccelerationStructureKHR(VkDevice d, VkDeferredOperationKHR op, const VkCopyMemoryToAccelerationStructureInfoKHR *i) {
    (void)d; (void)op; (void)i; REFUSE("vkCopyMemoryToAccelerationStructureKHR (host)"); return VK_ERROR_FEATURE_NOT_PRESENT;
}
VkResult VKAPI_CALL idm_WriteAccelerationStructuresPropertiesKHR(VkDevice d, uint32_t n, const VkAccelerationStructureKHR *as, VkQueryType t,
                                                                 size_t size, void *data, size_t stride) {
    (void)d; (void)n; (void)as; (void)t; (void)size; (void)data; (void)stride;
    REFUSE("vkWriteAccelerationStructuresPropertiesKHR (host)"); return VK_ERROR_FEATURE_NOT_PRESENT;
}
