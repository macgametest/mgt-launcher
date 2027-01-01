// Kiln: Vulkan 1.2 and 1.3 commands mapped onto what Kiln already does (DOOM: The Dark Ages, 2026-12-09).
// - synchronization2: vkQueueSubmit2 is vkQueueSubmit's batches (swap.m); vkCmdPipelineBarrier2 and
//   vkCmdWriteTimestamp2 are the first versions (the barrier reads no arguments; a timestamp is its command buffer's
//   start or end, rn_query.m).
// - copy_commands2 and create_renderpass2: the regions and descriptions converted to the first versions'.
// - timeline semaphores: the semaphore's Metal shared event holds its value. The GPU signals it in the last command
//   buffer of the batch that signals it (swap.m); the host reads, signals and waits on it. A batch that waits for a
//   value nothing has scheduled yet waits on the CPU before it is committed (one Metal queue runs everything in
//   order, so a value scheduled before is reached before).
// - vkResetQueryPool (host query reset), calibrated timestamps.
// - vkCmdDraw(Indexed)IndirectCount: in cmd.m (only offered with IDM_PROBE=1, icd.m).
// Kiln lists none of these extensions or features unless IDM_PROBE=1 (icd.m): other games see no change.
#import <Metal/Metal.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <time.h>
#include <pthread.h>
#include "idm.h"

#define IDM_EXTERN(ret, name, params) ret VKAPI_CALL idm_##name params;
#include "idm_funcs.h"
#undef IDM_EXTERN

// ---------------- timeline semaphores ----------------
// The timeline semaphores alive (open addressing; a destroyed one leaves a tombstone)
#define TL_CAP 8192
static void *tl_slot[TL_CAP];
static os_unfair_lock tl_mu = OS_UNFAIR_LOCK_INIT;
#define TL_GONE ((void *)1)
static uint32_t tl_hash(void *p) { uint64_t k = (uint64_t)(uintptr_t)p; k ^= k >> 33; k *= 0xff51afd7ed558ccdull; k ^= k >> 33; return (uint32_t)k & (TL_CAP - 1); }
void idm_tl_add(void *sync, uint64_t initial) {
    RnSync *s = sync;
    [RN_OBJ(id<MTLSharedEvent>, s->event) setSignaledValue:initial];
    s->next = initial;
    os_unfair_lock_lock(&tl_mu);
    uint32_t h = tl_hash(sync), i;
    for (i = 0; i < TL_CAP; i++) { void **e = &tl_slot[(h + i) & (TL_CAP - 1)]; if (!*e || *e == TL_GONE) { *e = sync; break; } }
    os_unfair_lock_unlock(&tl_mu);
    if (i == TL_CAP) IDM_ONCE(2, "timeline semaphores: more than %d alive (treated as binary)\n", TL_CAP);
    IDM_ONCE(4, "timeline semaphore made (initial value %llu)\n", (unsigned long long)initial);
}
void idm_tl_remove(void *sync) {
    if (!sync) return;
    os_unfair_lock_lock(&tl_mu);
    uint32_t h = tl_hash(sync);
    for (uint32_t i = 0; i < TL_CAP; i++) {
        void **e = &tl_slot[(h + i) & (TL_CAP - 1)];
        if (!*e) break;
        if (*e == sync) { *e = TL_GONE; break; }
    }
    os_unfair_lock_unlock(&tl_mu);
}
bool idm_tl_is(void *sync) {
    if (!sync) return false;
    bool is = false;
    os_unfair_lock_lock(&tl_mu);
    uint32_t h = tl_hash(sync);
    for (uint32_t i = 0; i < TL_CAP; i++) {
        void *e = tl_slot[(h + i) & (TL_CAP - 1)];
        if (!e) break;
        if (e == sync) { is = true; break; }
    }
    os_unfair_lock_unlock(&tl_mu);
    return is;
}
static uint64_t tl_value(RnSync *s) { return [RN_OBJ(id<MTLSharedEvent>, s->event) signaledValue]; }
bool idm_tl_reached(void *sync, uint64_t v) { RnSync *s = sync; return s->next >= v || tl_value(s) >= v; }   // reached, or its signal is in the queue
// a GPU or host signal of v is scheduled (in queue order): the highest such value
void idm_tl_scheduled(void *sync, uint64_t v) {
    RnSync *s = sync;
    uint64_t cur = s->next;
    while (cur < v && !atomic_compare_exchange_weak(&s->next, &cur, v)) {}
}
// before a batch that waits for v is committed: v is reached, or a signal of it is already in the queue ahead
void idm_tl_wait_scheduled(void *sync, uint64_t v) {
    RnSync *s = sync;
    if (s->next >= v || tl_value(s) >= v) return;
    uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    IDM_ONCE(4, "timeline: a submit waits for value %llu before anything signals it (waits on the CPU)\n", (unsigned long long)v);
    while (s->next < v && tl_value(s) < v) {
        if (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0 > 5000000000ull) {
            IDM_ONCE(8, "timeline: waited 5 s for value %llu (now %llu, scheduled %llu): submitted without it\n",
                     (unsigned long long)v, (unsigned long long)tl_value(s), (unsigned long long)s->next);
            return;
        }
        usleep(100);
    }
}

VkResult VKAPI_CALL idm_GetSemaphoreCounterValue(VkDevice d, VkSemaphore sem, uint64_t *v) {
    (void)d; idm_cur_cmd = __func__;
    RnSync *s = (RnSync *)sem;
    *v = s ? tl_value(s) : 0;
    return VK_SUCCESS;
}
VkResult VKAPI_CALL idm_SignalSemaphore(VkDevice d, const VkSemaphoreSignalInfo *i) {
    (void)d; idm_cur_cmd = __func__;
    RnSync *s = (RnSync *)i->semaphore;
    if (!s) return VK_SUCCESS;
    extern bool idm_sync_trace(void);
    if (idm_sync_trace()) fprintf(stderr, "[trace] host signal T%04lx=%llu\n", ((uintptr_t)s >> 4) & 0xffff, (unsigned long long)i->value);
    idm_tl_scheduled(s, i->value);
    [RN_OBJ(id<MTLSharedEvent>, s->event) setSignaledValue:i->value];
    idm_pend_signaled();
    return VK_SUCCESS;
}
VkResult VKAPI_CALL idm_WaitSemaphores(VkDevice d, const VkSemaphoreWaitInfo *i, uint64_t timeout) {
    (void)d; idm_cur_cmd = __func__;
    bool any = i->flags & VK_SEMAPHORE_WAIT_ANY_BIT;
    extern bool idm_sync_trace(void);
    if (idm_sync_trace()) for (uint32_t k = 0; k < i->semaphoreCount; k++) { uint64_t th; pthread_threadid_np(NULL, &th); RnSync *s = (RnSync *)i->pSemaphores[k]; if (tl_value(s) < i->pValues[k]) fprintf(stderr, "[trace] %.3f ms t%llu host wait T%04lx=%llu (now %llu, sched %llu)\n", rn_now() / 1e6, (unsigned long long)th % 10000, ((uintptr_t)s >> 4) & 0xffff, (unsigned long long)i->pValues[k], (unsigned long long)tl_value(s), (unsigned long long)s->next); }
    uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    for (uint32_t spin = 0;; spin++) {
        uint32_t done = 0;
        for (uint32_t k = 0; k < i->semaphoreCount; k++) {
            RnSync *s = (RnSync *)i->pSemaphores[k];
            if (!s || tl_value(s) >= i->pValues[k]) done++;
        }
        if (any ? done > 0 || !i->semaphoreCount : done == i->semaphoreCount) return VK_SUCCESS;
        if (!timeout) return VK_TIMEOUT;
        uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (timeout != UINT64_MAX && now - t0 >= timeout) return VK_TIMEOUT;
        usleep(spin < 64 ? 20 : 200);
    }
}

// ---------------- submit2 ----------------
VkResult VKAPI_CALL idm_QueueSubmit2(VkQueue q, uint32_t n, const VkSubmitInfo2 *si, VkFence fence) {
    uint32_t ncb = 0, nsem = 0;
    for (uint32_t i = 0; i < n; i++) { ncb += si[i].commandBufferInfoCount; nsem += si[i].waitSemaphoreInfoCount + si[i].signalSemaphoreInfoCount; }
    IdmBatch *b = calloc(n ? n : 1, sizeof *b);
    VkCommandBuffer *cbs = calloc(ncb ? ncb : 1, sizeof *cbs);
    VkSemaphore *sems = calloc(nsem ? nsem : 1, sizeof *sems);
    uint64_t *vals = calloc(nsem ? nsem : 1, sizeof *vals);
    uint32_t c = 0, m = 0;
    for (uint32_t i = 0; i < n; i++) {
        b[i].ncb = si[i].commandBufferInfoCount; b[i].cb = cbs + c;
        for (uint32_t k = 0; k < b[i].ncb; k++) cbs[c++] = si[i].pCommandBufferInfos[k].commandBuffer;
        b[i].nwait = si[i].waitSemaphoreInfoCount; b[i].wait = sems + m; b[i].wait_val = vals + m;
        for (uint32_t k = 0; k < b[i].nwait; k++, m++) { sems[m] = si[i].pWaitSemaphoreInfos[k].semaphore; vals[m] = si[i].pWaitSemaphoreInfos[k].value; }
        b[i].nsig = si[i].signalSemaphoreInfoCount; b[i].sig = sems + m; b[i].sig_val = vals + m;
        for (uint32_t k = 0; k < b[i].nsig; k++, m++) { sems[m] = si[i].pSignalSemaphoreInfos[k].semaphore; vals[m] = si[i].pSignalSemaphoreInfos[k].value; }
    }
    IDM_ONCE(2, "vkQueueSubmit2 used\n");
    VkResult r = idm_submit(q, n, b, fence);
    free(b); free(cbs); free(sems); free(vals);
    return r;
}

// ---------------- barriers and timestamps (synchronization2) ----------------
void VKAPI_CALL idm_CmdPipelineBarrier2(VkCommandBuffer cb, const VkDependencyInfo *di) {
    VkPipelineStageFlags2 dst = 0;   // (the first version reads its later stages only: which passes may overlap)
    for (uint32_t i = 0; i < di->memoryBarrierCount; i++) dst |= di->pMemoryBarriers[i].dstStageMask;
    for (uint32_t i = 0; i < di->bufferMemoryBarrierCount; i++) dst |= di->pBufferMemoryBarriers[i].dstStageMask;
    for (uint32_t i = 0; i < di->imageMemoryBarrierCount; i++) dst |= di->pImageMemoryBarriers[i].dstStageMask;
    // a stage of the second version only (index input, pre-rasterization...): taken as every stage
    idm_CmdPipelineBarrier(cb, 0, dst >> 32 ? VK_PIPELINE_STAGE_ALL_COMMANDS_BIT : (VkPipelineStageFlags)dst, 0, 0, NULL, 0, NULL, 0, NULL);
}
void VKAPI_CALL idm_CmdWriteTimestamp2(VkCommandBuffer cb, VkPipelineStageFlags2 stage, VkQueryPool p, uint32_t q) {
    bool top = stage == VK_PIPELINE_STAGE_2_TOP_OF_PIPE_BIT || stage == VK_PIPELINE_STAGE_2_NONE;
    idm_CmdWriteTimestamp(cb, top ? VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT : VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, p, q);
}
// ---------------- maintenance: VK_KHR_map_memory2 (Vulkan 1.4), onto vkMapMemory ----------------
// DOOM: The Dark Ages maps its memory through vkMapMemory2KHR (2026-12-09: the probe's stub gave it no pointer and its
// main thread waited for ever). Placed maps (VK_MEMORY_MAP_PLACED_BIT_EXT) are not offered, so they are refused.
VkResult VKAPI_CALL idm_MapMemory2(VkDevice d, const VkMemoryMapInfo *i, void **out) {
    IDM_ONCE(2, "vkMapMemory2 used\n");
    if (!i || !out) return VK_ERROR_INITIALIZATION_FAILED;
    if (i->flags & VK_MEMORY_MAP_PLACED_BIT_EXT) { IDM_LOG("vkMapMemory2: a placed map asked for, refused\n"); return VK_ERROR_MEMORY_MAP_FAILED; }
    return (VkResult)IDM_CALL(vkMapMemory, U(d), U(i->memory), i->offset, i->size, 0, U(out));
}
VkResult VKAPI_CALL idm_UnmapMemory2(VkDevice d, const VkMemoryUnmapInfo *i) {
    (void)d; (void)i;   // as vkUnmapMemory: Kiln's memory stays mapped while it lives
    return VK_SUCCESS;
}

void VKAPI_CALL idm_ResetQueryPool(VkDevice d, VkQueryPool p, uint32_t first, uint32_t n) {
    (void)d;   // the command's reset reads no command buffer
    IDM_CALL(vkCmdResetQueryPool, 0, U(p), first, n);
}

// ---------------- copies (copy_commands2) ----------------
#define CONV(T, n, src, ...) T *r = calloc((n) ? (n) : 1, sizeof *r); for (uint32_t k = 0; k < (n); k++) { const __typeof__(*(src)) *s = &(src)[k]; __VA_ARGS__; }
void VKAPI_CALL idm_CmdCopyBuffer2(VkCommandBuffer cb, const VkCopyBufferInfo2 *i) {
    CONV(VkBufferCopy, i->regionCount, i->pRegions, r[k] = (VkBufferCopy){s->srcOffset, s->dstOffset, s->size})
    idm_CmdCopyBuffer(cb, i->srcBuffer, i->dstBuffer, i->regionCount, r); free(r);
}
void VKAPI_CALL idm_CmdCopyImage2(VkCommandBuffer cb, const VkCopyImageInfo2 *i) {
    CONV(VkImageCopy, i->regionCount, i->pRegions, r[k] = (VkImageCopy){s->srcSubresource, s->srcOffset, s->dstSubresource, s->dstOffset, s->extent})
    idm_CmdCopyImage(cb, i->srcImage, i->srcImageLayout, i->dstImage, i->dstImageLayout, i->regionCount, r); free(r);
}
static VkBufferImageCopy bic(const VkBufferImageCopy2 *s) {
    return (VkBufferImageCopy){s->bufferOffset, s->bufferRowLength, s->bufferImageHeight, s->imageSubresource, s->imageOffset, s->imageExtent};
}
void VKAPI_CALL idm_CmdCopyBufferToImage2(VkCommandBuffer cb, const VkCopyBufferToImageInfo2 *i) {
    CONV(VkBufferImageCopy, i->regionCount, i->pRegions, r[k] = bic(s))
    idm_CmdCopyBufferToImage(cb, i->srcBuffer, i->dstImage, i->dstImageLayout, i->regionCount, r); free(r);
}
void VKAPI_CALL idm_CmdCopyImageToBuffer2(VkCommandBuffer cb, const VkCopyImageToBufferInfo2 *i) {
    CONV(VkBufferImageCopy, i->regionCount, i->pRegions, r[k] = bic(s))
    idm_CmdCopyImageToBuffer(cb, i->srcImage, i->srcImageLayout, i->dstBuffer, i->regionCount, r); free(r);
}
void VKAPI_CALL idm_CmdBlitImage2(VkCommandBuffer cb, const VkBlitImageInfo2 *i) {
    CONV(VkImageBlit, i->regionCount, i->pRegions,
         r[k] = (VkImageBlit){.srcSubresource = s->srcSubresource, .dstSubresource = s->dstSubresource};
         memcpy(r[k].srcOffsets, s->srcOffsets, sizeof r[k].srcOffsets); memcpy(r[k].dstOffsets, s->dstOffsets, sizeof r[k].dstOffsets))
    idm_CmdBlitImage(cb, i->srcImage, i->srcImageLayout, i->dstImage, i->dstImageLayout, i->regionCount, r, i->filter); free(r);
}
void VKAPI_CALL idm_CmdResolveImage2(VkCommandBuffer cb, const VkResolveImageInfo2 *i) {
    CONV(VkImageResolve, i->regionCount, i->pRegions, r[k] = (VkImageResolve){s->srcSubresource, s->srcOffset, s->dstSubresource, s->dstOffset, s->extent})
    idm_CmdResolveImage(cb, i->srcImage, i->srcImageLayout, i->dstImage, i->dstImageLayout, i->regionCount, r); free(r);
}

// ---------------- render passes (create_renderpass2) ----------------
static VkAttachmentReference ref1(const VkAttachmentReference2 *r) { return (VkAttachmentReference){r->attachment, r->layout}; }
VkResult VKAPI_CALL idm_CreateRenderPass2(VkDevice d, const VkRenderPassCreateInfo2 *ci, const VkAllocationCallbacks *a, VkRenderPass *out) {
    idm_cur_cmd = __func__;
    VkAttachmentDescription *att = calloc(ci->attachmentCount ? ci->attachmentCount : 1, sizeof *att);
    for (uint32_t k = 0; k < ci->attachmentCount; k++) {
        const VkAttachmentDescription2 *s = &ci->pAttachments[k];
        att[k] = (VkAttachmentDescription){s->flags, s->format, s->samples, s->loadOp, s->storeOp, s->stencilLoadOp,
                                           s->stencilStoreOp, s->initialLayout, s->finalLayout};
    }
    uint32_t nref = 0;
    for (uint32_t k = 0; k < ci->subpassCount; k++) {
        const VkSubpassDescription2 *s = &ci->pSubpasses[k];
        nref += s->inputAttachmentCount + 2 * s->colorAttachmentCount + 1;
        for (const VkBaseInStructure *n = s->pNext; n; n = n->pNext)
            if (n->sType == VK_STRUCTURE_TYPE_SUBPASS_DESCRIPTION_DEPTH_STENCIL_RESOLVE) IDM_ONCE(2, "vkCreateRenderPass2: depth/stencil resolve left out\n");
        if (s->viewMask) IDM_ONCE(2, "vkCreateRenderPass2: a subpass view mask (multiview) left out\n");
    }
    VkAttachmentReference *refs = calloc(nref ? nref : 1, sizeof *refs), *rp = refs;
    VkSubpassDescription *sub = calloc(ci->subpassCount ? ci->subpassCount : 1, sizeof *sub);
    for (uint32_t k = 0; k < ci->subpassCount; k++) {
        const VkSubpassDescription2 *s = &ci->pSubpasses[k];
        VkSubpassDescription *t = &sub[k];
        t->flags = s->flags; t->pipelineBindPoint = s->pipelineBindPoint;
        t->inputAttachmentCount = s->inputAttachmentCount; t->pInputAttachments = rp;
        for (uint32_t j = 0; j < s->inputAttachmentCount; j++) *rp++ = ref1(&s->pInputAttachments[j]);
        t->colorAttachmentCount = s->colorAttachmentCount; t->pColorAttachments = rp;
        for (uint32_t j = 0; j < s->colorAttachmentCount; j++) *rp++ = ref1(&s->pColorAttachments[j]);
        if (s->pResolveAttachments) {
            t->pResolveAttachments = rp;
            for (uint32_t j = 0; j < s->colorAttachmentCount; j++) *rp++ = ref1(&s->pResolveAttachments[j]);
        }
        if (s->pDepthStencilAttachment) { t->pDepthStencilAttachment = rp; *rp++ = ref1(s->pDepthStencilAttachment); }
        t->preserveAttachmentCount = s->preserveAttachmentCount; t->pPreserveAttachments = s->pPreserveAttachments;
    }
    VkSubpassDependency *dep = calloc(ci->dependencyCount ? ci->dependencyCount : 1, sizeof *dep);
    for (uint32_t k = 0; k < ci->dependencyCount; k++) {
        const VkSubpassDependency2 *s = &ci->pDependencies[k];
        dep[k] = (VkSubpassDependency){s->srcSubpass, s->dstSubpass, s->srcStageMask, s->dstStageMask, s->srcAccessMask,
                                       s->dstAccessMask, s->dependencyFlags};
    }
    VkRenderPassCreateInfo one = {.sType = VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO, .flags = ci->flags,
        .attachmentCount = ci->attachmentCount, .pAttachments = att, .subpassCount = ci->subpassCount, .pSubpasses = sub,
        .dependencyCount = ci->dependencyCount, .pDependencies = dep};
    IDM_ONCE(2, "vkCreateRenderPass2 used\n");
    VkResult r = idm_CreateRenderPass(d, &one, a, out);
    free(att); free(refs); free(sub); free(dep);
    return r;
}
void VKAPI_CALL idm_CmdBeginRenderPass2(VkCommandBuffer cb, const VkRenderPassBeginInfo *bi, const VkSubpassBeginInfo *si) {
    idm_CmdBeginRenderPass(cb, bi, si ? si->contents : VK_SUBPASS_CONTENTS_INLINE);
}
void VKAPI_CALL idm_CmdNextSubpass2(VkCommandBuffer cb, const VkSubpassBeginInfo *si, const VkSubpassEndInfo *ei) {
    (void)ei; idm_CmdNextSubpass(cb, si ? si->contents : VK_SUBPASS_CONTENTS_INLINE);
}
void VKAPI_CALL idm_CmdEndRenderPass2(VkCommandBuffer cb, const VkSubpassEndInfo *ei) { (void)ei; idm_CmdEndRenderPass(cb); }

// ---------------- calibrated timestamps ----------------
// The device's timestamps run on the renderer's GPU-busy clock (rn_query.m), which has no fixed relation to the host
// clocks: the device domain is given the host's raw clock, so the pairs agree with each other and drift is 0.
VkResult VKAPI_CALL idm_GetCalibratedTimestampsKHR(VkDevice d, uint32_t n, const VkCalibratedTimestampInfoKHR *i, uint64_t *ts, uint64_t *dev) {
    (void)d; idm_cur_cmd = __func__;
    uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    for (uint32_t k = 0; k < n; k++)
        ts[k] = i[k].timeDomain == VK_TIME_DOMAIN_CLOCK_MONOTONIC_KHR ? clock_gettime_nsec_np(CLOCK_MONOTONIC) : clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    if (dev) *dev = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0 + 1000;
    IDM_ONCE(2, "calibrated timestamps asked for (%u domains)\n", n);
    return VK_SUCCESS;
}
