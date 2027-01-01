// Secondary command buffers.
// Metal 4 has no such thing for a whole Vulkan command set, so a secondary buffer is a list of calls: kept here, played into the primary buffer.
#import <Metal/Metal.h>
#include "idm.h"
#define IDM_EXTERN(ret, name, params) ret VKAPI_CALL idm_##name params;
#include "idm_funcs.h"
#undef IDM_EXTERN
typedef struct { void (*play)(VkCommandBuffer, const uint8_t *); uint32_t size; } Op;
typedef struct { uint8_t *mem; size_t len, cap; uint32_t ops; } Sec;
#define SEC(cb) (((IdmCmd *)(cb))->rn.level == VK_COMMAND_BUFFER_LEVEL_SECONDARY)
#define UP(n) (((n) + 15) & ~(size_t)15)
static uint8_t *sec_add(VkCommandBuffer cb, void (*play)(VkCommandBuffer, const uint8_t *), size_t size) {
    IdmCmd *ic = (IdmCmd *)cb; Sec *s = ic->sec; if (!s) s = ic->sec = calloc(1, sizeof *s);
    size_t all = UP(sizeof(Op)) + size;
    if (s->len + all > s->cap) { s->cap = MAX(s->cap * 2, s->len + all + 65536); s->mem = realloc(s->mem, s->cap); }
    uint8_t *p = s->mem + s->len; *(Op *)p = (Op){play, (uint32_t)all}; s->len += all; s->ops++;
    return p + UP(sizeof(Op));
}
void idm_sec_free(void *x) { Sec *s = x; if (s) { free(s->mem); free(s); } }

// CmdBindPipeline
typedef struct { VkPipelineBindPoint a0; VkPipeline a1;  } A_CmdBindPipeline;
static void play_CmdBindPipeline(VkCommandBuffer cb, const uint8_t *m) { const A_CmdBindPipeline *x = (const A_CmdBindPipeline *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    VkPipelineBindPoint a0 = x->a0;
    VkPipeline a1 = x->a1;
    idm_CmdBindPipeline(cb, a0, a1); }
static void VKAPI_CALL sec_CmdBindPipeline(VkCommandBuffer cb, VkPipelineBindPoint a0, VkPipeline a1) {
    if (!SEC(cb)) { idm_CmdBindPipeline(cb, a0, a1); return; }
    size_t size = UP(sizeof(A_CmdBindPipeline));
    uint8_t *m = sec_add(cb, play_CmdBindPipeline, size); A_CmdBindPipeline *x = (A_CmdBindPipeline *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
}
// CmdBindDescriptorSets
typedef struct { VkPipelineBindPoint a0; VkPipelineLayout a1; uint32_t a2; uint32_t a3; uint32_t a5; uint8_t p4; uint8_t p6; } A_CmdBindDescriptorSets;
static void play_CmdBindDescriptorSets(VkCommandBuffer cb, const uint8_t *m) { const A_CmdBindDescriptorSets *x = (const A_CmdBindDescriptorSets *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    VkPipelineBindPoint a0 = x->a0;
    VkPipelineLayout a1 = x->a1;
    uint32_t a2 = x->a2;
    uint32_t a3 = x->a3;
    uint32_t a5 = x->a5;
    const VkDescriptorSet *a4 = x->p4 ? (const VkDescriptorSet *)(m + at) : NULL; at += UP((size_t)a3 * sizeof(VkDescriptorSet));
    const uint32_t *a6 = x->p6 ? (const uint32_t *)(m + at) : NULL; at += UP((size_t)a5 * sizeof(uint32_t));
    idm_CmdBindDescriptorSets(cb, a0, a1, a2, a3, a4, a5, a6); }
static void VKAPI_CALL sec_CmdBindDescriptorSets(VkCommandBuffer cb, VkPipelineBindPoint a0, VkPipelineLayout a1, uint32_t a2, uint32_t a3, const VkDescriptorSet * a4, uint32_t a5, const uint32_t * a6) {
    if (!SEC(cb)) { idm_CmdBindDescriptorSets(cb, a0, a1, a2, a3, a4, a5, a6); return; }
    size_t size = UP(sizeof(A_CmdBindDescriptorSets));
    size_t z4 = (size_t)a3 * sizeof(VkDescriptorSet), o4 = size; size += UP(z4);
    size_t z6 = (size_t)a5 * sizeof(uint32_t), o6 = size; size += UP(z6);
    uint8_t *m = sec_add(cb, play_CmdBindDescriptorSets, size); A_CmdBindDescriptorSets *x = (A_CmdBindDescriptorSets *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
    x->a2 = a2;
    x->a3 = a3;
    x->p4 = a4 != NULL; if (a4) memcpy(m + o4, a4, z4);
    x->a5 = a5;
    x->p6 = a6 != NULL; if (a6) memcpy(m + o6, a6, z6);
}
// CmdBindVertexBuffers
typedef struct { uint32_t a0; uint32_t a1; uint8_t p2; uint8_t p3; } A_CmdBindVertexBuffers;
static void play_CmdBindVertexBuffers(VkCommandBuffer cb, const uint8_t *m) { const A_CmdBindVertexBuffers *x = (const A_CmdBindVertexBuffers *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    uint32_t a0 = x->a0;
    uint32_t a1 = x->a1;
    const VkBuffer *a2 = x->p2 ? (const VkBuffer *)(m + at) : NULL; at += UP((size_t)a1 * sizeof(VkBuffer));
    const VkDeviceSize *a3 = x->p3 ? (const VkDeviceSize *)(m + at) : NULL; at += UP((size_t)a1 * sizeof(VkDeviceSize));
    idm_CmdBindVertexBuffers(cb, a0, a1, a2, a3); }
static void VKAPI_CALL sec_CmdBindVertexBuffers(VkCommandBuffer cb, uint32_t a0, uint32_t a1, const VkBuffer * a2, const VkDeviceSize * a3) {
    if (!SEC(cb)) { idm_CmdBindVertexBuffers(cb, a0, a1, a2, a3); return; }
    size_t size = UP(sizeof(A_CmdBindVertexBuffers));
    size_t z2 = (size_t)a1 * sizeof(VkBuffer), o2 = size; size += UP(z2);
    size_t z3 = (size_t)a1 * sizeof(VkDeviceSize), o3 = size; size += UP(z3);
    uint8_t *m = sec_add(cb, play_CmdBindVertexBuffers, size); A_CmdBindVertexBuffers *x = (A_CmdBindVertexBuffers *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
    x->p2 = a2 != NULL; if (a2) memcpy(m + o2, a2, z2);
    x->p3 = a3 != NULL; if (a3) memcpy(m + o3, a3, z3);
}
// CmdBindIndexBuffer
typedef struct { VkBuffer a0; VkDeviceSize a1; VkIndexType a2;  } A_CmdBindIndexBuffer;
static void play_CmdBindIndexBuffer(VkCommandBuffer cb, const uint8_t *m) { const A_CmdBindIndexBuffer *x = (const A_CmdBindIndexBuffer *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    VkBuffer a0 = x->a0;
    VkDeviceSize a1 = x->a1;
    VkIndexType a2 = x->a2;
    idm_CmdBindIndexBuffer(cb, a0, a1, a2); }
static void VKAPI_CALL sec_CmdBindIndexBuffer(VkCommandBuffer cb, VkBuffer a0, VkDeviceSize a1, VkIndexType a2) {
    if (!SEC(cb)) { idm_CmdBindIndexBuffer(cb, a0, a1, a2); return; }
    size_t size = UP(sizeof(A_CmdBindIndexBuffer));
    uint8_t *m = sec_add(cb, play_CmdBindIndexBuffer, size); A_CmdBindIndexBuffer *x = (A_CmdBindIndexBuffer *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
    x->a2 = a2;
}
// CmdPushConstants
typedef struct { VkPipelineLayout a0; VkShaderStageFlags a1; uint32_t a2; uint32_t a3; uint8_t p4; } A_CmdPushConstants;
static void play_CmdPushConstants(VkCommandBuffer cb, const uint8_t *m) { const A_CmdPushConstants *x = (const A_CmdPushConstants *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    VkPipelineLayout a0 = x->a0;
    VkShaderStageFlags a1 = x->a1;
    uint32_t a2 = x->a2;
    uint32_t a3 = x->a3;
    const void *a4 = x->p4 ? (const void *)(m + at) : NULL; at += UP((size_t)a3 * 1);
    idm_CmdPushConstants(cb, a0, a1, a2, a3, a4); }
static void VKAPI_CALL sec_CmdPushConstants(VkCommandBuffer cb, VkPipelineLayout a0, VkShaderStageFlags a1, uint32_t a2, uint32_t a3, const void * a4) {
    if (!SEC(cb)) { idm_CmdPushConstants(cb, a0, a1, a2, a3, a4); return; }
    size_t size = UP(sizeof(A_CmdPushConstants));
    size_t z4 = (size_t)a3 * 1, o4 = size; size += UP(z4);
    uint8_t *m = sec_add(cb, play_CmdPushConstants, size); A_CmdPushConstants *x = (A_CmdPushConstants *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
    x->a2 = a2;
    x->a3 = a3;
    x->p4 = a4 != NULL; if (a4) memcpy(m + o4, a4, z4);
}
// CmdSetViewport
typedef struct { uint32_t a0; uint32_t a1; uint8_t p2; } A_CmdSetViewport;
static void play_CmdSetViewport(VkCommandBuffer cb, const uint8_t *m) { const A_CmdSetViewport *x = (const A_CmdSetViewport *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    uint32_t a0 = x->a0;
    uint32_t a1 = x->a1;
    const VkViewport *a2 = x->p2 ? (const VkViewport *)(m + at) : NULL; at += UP((size_t)a1 * sizeof(VkViewport));
    idm_CmdSetViewport(cb, a0, a1, a2); }
static void VKAPI_CALL sec_CmdSetViewport(VkCommandBuffer cb, uint32_t a0, uint32_t a1, const VkViewport * a2) {
    if (!SEC(cb)) { idm_CmdSetViewport(cb, a0, a1, a2); return; }
    size_t size = UP(sizeof(A_CmdSetViewport));
    size_t z2 = (size_t)a1 * sizeof(VkViewport), o2 = size; size += UP(z2);
    uint8_t *m = sec_add(cb, play_CmdSetViewport, size); A_CmdSetViewport *x = (A_CmdSetViewport *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
    x->p2 = a2 != NULL; if (a2) memcpy(m + o2, a2, z2);
}
// CmdSetScissor
typedef struct { uint32_t a0; uint32_t a1; uint8_t p2; } A_CmdSetScissor;
static void play_CmdSetScissor(VkCommandBuffer cb, const uint8_t *m) { const A_CmdSetScissor *x = (const A_CmdSetScissor *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    uint32_t a0 = x->a0;
    uint32_t a1 = x->a1;
    const VkRect2D *a2 = x->p2 ? (const VkRect2D *)(m + at) : NULL; at += UP((size_t)a1 * sizeof(VkRect2D));
    idm_CmdSetScissor(cb, a0, a1, a2); }
static void VKAPI_CALL sec_CmdSetScissor(VkCommandBuffer cb, uint32_t a0, uint32_t a1, const VkRect2D * a2) {
    if (!SEC(cb)) { idm_CmdSetScissor(cb, a0, a1, a2); return; }
    size_t size = UP(sizeof(A_CmdSetScissor));
    size_t z2 = (size_t)a1 * sizeof(VkRect2D), o2 = size; size += UP(z2);
    uint8_t *m = sec_add(cb, play_CmdSetScissor, size); A_CmdSetScissor *x = (A_CmdSetScissor *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
    x->p2 = a2 != NULL; if (a2) memcpy(m + o2, a2, z2);
}
// CmdSetDepthBias
typedef struct { float a0; float a1; float a2;  } A_CmdSetDepthBias;
static void play_CmdSetDepthBias(VkCommandBuffer cb, const uint8_t *m) { const A_CmdSetDepthBias *x = (const A_CmdSetDepthBias *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    float a0 = x->a0;
    float a1 = x->a1;
    float a2 = x->a2;
    idm_CmdSetDepthBias(cb, a0, a1, a2); }
static void VKAPI_CALL sec_CmdSetDepthBias(VkCommandBuffer cb, float a0, float a1, float a2) {
    if (!SEC(cb)) { idm_CmdSetDepthBias(cb, a0, a1, a2); return; }
    size_t size = UP(sizeof(A_CmdSetDepthBias));
    uint8_t *m = sec_add(cb, play_CmdSetDepthBias, size); A_CmdSetDepthBias *x = (A_CmdSetDepthBias *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
    x->a2 = a2;
}
// CmdSetCullMode
typedef struct { VkCullModeFlags a0;  } A_CmdSetCullMode;
static void play_CmdSetCullMode(VkCommandBuffer cb, const uint8_t *m) { const A_CmdSetCullMode *x = (const A_CmdSetCullMode *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    VkCullModeFlags a0 = x->a0;
    idm_CmdSetCullMode(cb, a0); }
static void VKAPI_CALL sec_CmdSetCullMode(VkCommandBuffer cb, VkCullModeFlags a0) {
    if (!SEC(cb)) { idm_CmdSetCullMode(cb, a0); return; }
    size_t size = UP(sizeof(A_CmdSetCullMode));
    uint8_t *m = sec_add(cb, play_CmdSetCullMode, size); A_CmdSetCullMode *x = (A_CmdSetCullMode *)m; (void)x;
    x->a0 = a0;
}
// CmdSetFrontFace
typedef struct { VkFrontFace a0;  } A_CmdSetFrontFace;
static void play_CmdSetFrontFace(VkCommandBuffer cb, const uint8_t *m) { const A_CmdSetFrontFace *x = (const A_CmdSetFrontFace *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    VkFrontFace a0 = x->a0;
    idm_CmdSetFrontFace(cb, a0); }
static void VKAPI_CALL sec_CmdSetFrontFace(VkCommandBuffer cb, VkFrontFace a0) {
    if (!SEC(cb)) { idm_CmdSetFrontFace(cb, a0); return; }
    size_t size = UP(sizeof(A_CmdSetFrontFace));
    uint8_t *m = sec_add(cb, play_CmdSetFrontFace, size); A_CmdSetFrontFace *x = (A_CmdSetFrontFace *)m; (void)x;
    x->a0 = a0;
}
// CmdSetLineWidth
typedef struct { float a0;  } A_CmdSetLineWidth;
static void play_CmdSetLineWidth(VkCommandBuffer cb, const uint8_t *m) { const A_CmdSetLineWidth *x = (const A_CmdSetLineWidth *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    float a0 = x->a0;
    idm_CmdSetLineWidth(cb, a0); }
static void VKAPI_CALL sec_CmdSetLineWidth(VkCommandBuffer cb, float a0) {
    if (!SEC(cb)) { idm_CmdSetLineWidth(cb, a0); return; }
    size_t size = UP(sizeof(A_CmdSetLineWidth));
    uint8_t *m = sec_add(cb, play_CmdSetLineWidth, size); A_CmdSetLineWidth *x = (A_CmdSetLineWidth *)m; (void)x;
    x->a0 = a0;
}
// CmdSetBlendConstants
typedef struct {  uint8_t p0; } A_CmdSetBlendConstants;
static void play_CmdSetBlendConstants(VkCommandBuffer cb, const uint8_t *m) { const A_CmdSetBlendConstants *x = (const A_CmdSetBlendConstants *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    const float *a0 = x->p0 ? (const float *)(m + at) : NULL; at += UP((size_t)4 * sizeof(float));
    idm_CmdSetBlendConstants(cb, a0); }
static void VKAPI_CALL sec_CmdSetBlendConstants(VkCommandBuffer cb, const float a0[4]) {
    if (!SEC(cb)) { idm_CmdSetBlendConstants(cb, a0); return; }
    size_t size = UP(sizeof(A_CmdSetBlendConstants));
    size_t z0 = (size_t)4 * sizeof(float), o0 = size; size += UP(z0);
    uint8_t *m = sec_add(cb, play_CmdSetBlendConstants, size); A_CmdSetBlendConstants *x = (A_CmdSetBlendConstants *)m; (void)x;
    x->p0 = a0 != NULL; if (a0) memcpy(m + o0, a0, z0);
}
// CmdSetStencilCompareMask
typedef struct { VkStencilFaceFlags a0; uint32_t a1;  } A_CmdSetStencilCompareMask;
static void play_CmdSetStencilCompareMask(VkCommandBuffer cb, const uint8_t *m) { const A_CmdSetStencilCompareMask *x = (const A_CmdSetStencilCompareMask *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    VkStencilFaceFlags a0 = x->a0;
    uint32_t a1 = x->a1;
    idm_CmdSetStencilCompareMask(cb, a0, a1); }
static void VKAPI_CALL sec_CmdSetStencilCompareMask(VkCommandBuffer cb, VkStencilFaceFlags a0, uint32_t a1) {
    if (!SEC(cb)) { idm_CmdSetStencilCompareMask(cb, a0, a1); return; }
    size_t size = UP(sizeof(A_CmdSetStencilCompareMask));
    uint8_t *m = sec_add(cb, play_CmdSetStencilCompareMask, size); A_CmdSetStencilCompareMask *x = (A_CmdSetStencilCompareMask *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
}
// CmdSetStencilWriteMask
typedef struct { VkStencilFaceFlags a0; uint32_t a1;  } A_CmdSetStencilWriteMask;
static void play_CmdSetStencilWriteMask(VkCommandBuffer cb, const uint8_t *m) { const A_CmdSetStencilWriteMask *x = (const A_CmdSetStencilWriteMask *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    VkStencilFaceFlags a0 = x->a0;
    uint32_t a1 = x->a1;
    idm_CmdSetStencilWriteMask(cb, a0, a1); }
static void VKAPI_CALL sec_CmdSetStencilWriteMask(VkCommandBuffer cb, VkStencilFaceFlags a0, uint32_t a1) {
    if (!SEC(cb)) { idm_CmdSetStencilWriteMask(cb, a0, a1); return; }
    size_t size = UP(sizeof(A_CmdSetStencilWriteMask));
    uint8_t *m = sec_add(cb, play_CmdSetStencilWriteMask, size); A_CmdSetStencilWriteMask *x = (A_CmdSetStencilWriteMask *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
}
// CmdSetStencilReference
typedef struct { VkStencilFaceFlags a0; uint32_t a1;  } A_CmdSetStencilReference;
static void play_CmdSetStencilReference(VkCommandBuffer cb, const uint8_t *m) { const A_CmdSetStencilReference *x = (const A_CmdSetStencilReference *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    VkStencilFaceFlags a0 = x->a0;
    uint32_t a1 = x->a1;
    idm_CmdSetStencilReference(cb, a0, a1); }
static void VKAPI_CALL sec_CmdSetStencilReference(VkCommandBuffer cb, VkStencilFaceFlags a0, uint32_t a1) {
    if (!SEC(cb)) { idm_CmdSetStencilReference(cb, a0, a1); return; }
    size_t size = UP(sizeof(A_CmdSetStencilReference));
    uint8_t *m = sec_add(cb, play_CmdSetStencilReference, size); A_CmdSetStencilReference *x = (A_CmdSetStencilReference *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
}
// CmdDraw
typedef struct { uint32_t a0; uint32_t a1; uint32_t a2; uint32_t a3;  } A_CmdDraw;
static void play_CmdDraw(VkCommandBuffer cb, const uint8_t *m) { const A_CmdDraw *x = (const A_CmdDraw *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    uint32_t a0 = x->a0;
    uint32_t a1 = x->a1;
    uint32_t a2 = x->a2;
    uint32_t a3 = x->a3;
    idm_CmdDraw(cb, a0, a1, a2, a3); }
static void VKAPI_CALL sec_CmdDraw(VkCommandBuffer cb, uint32_t a0, uint32_t a1, uint32_t a2, uint32_t a3) {
    if (!SEC(cb)) { idm_CmdDraw(cb, a0, a1, a2, a3); return; }
    size_t size = UP(sizeof(A_CmdDraw));
    uint8_t *m = sec_add(cb, play_CmdDraw, size); A_CmdDraw *x = (A_CmdDraw *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
    x->a2 = a2;
    x->a3 = a3;
}
// CmdDrawIndexed
typedef struct { uint32_t a0; uint32_t a1; uint32_t a2; int32_t a3; uint32_t a4;  } A_CmdDrawIndexed;
static void play_CmdDrawIndexed(VkCommandBuffer cb, const uint8_t *m) { const A_CmdDrawIndexed *x = (const A_CmdDrawIndexed *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    uint32_t a0 = x->a0;
    uint32_t a1 = x->a1;
    uint32_t a2 = x->a2;
    int32_t a3 = x->a3;
    uint32_t a4 = x->a4;
    idm_CmdDrawIndexed(cb, a0, a1, a2, a3, a4); }
static void VKAPI_CALL sec_CmdDrawIndexed(VkCommandBuffer cb, uint32_t a0, uint32_t a1, uint32_t a2, int32_t a3, uint32_t a4) {
    if (!SEC(cb)) { idm_CmdDrawIndexed(cb, a0, a1, a2, a3, a4); return; }
    size_t size = UP(sizeof(A_CmdDrawIndexed));
    uint8_t *m = sec_add(cb, play_CmdDrawIndexed, size); A_CmdDrawIndexed *x = (A_CmdDrawIndexed *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
    x->a2 = a2;
    x->a3 = a3;
    x->a4 = a4;
}
// CmdDrawIndirect
typedef struct { VkBuffer a0; VkDeviceSize a1; uint32_t a2; uint32_t a3;  } A_CmdDrawIndirect;
static void play_CmdDrawIndirect(VkCommandBuffer cb, const uint8_t *m) { const A_CmdDrawIndirect *x = (const A_CmdDrawIndirect *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    VkBuffer a0 = x->a0;
    VkDeviceSize a1 = x->a1;
    uint32_t a2 = x->a2;
    uint32_t a3 = x->a3;
    idm_CmdDrawIndirect(cb, a0, a1, a2, a3); }
static void VKAPI_CALL sec_CmdDrawIndirect(VkCommandBuffer cb, VkBuffer a0, VkDeviceSize a1, uint32_t a2, uint32_t a3) {
    if (!SEC(cb)) { idm_CmdDrawIndirect(cb, a0, a1, a2, a3); return; }
    size_t size = UP(sizeof(A_CmdDrawIndirect));
    uint8_t *m = sec_add(cb, play_CmdDrawIndirect, size); A_CmdDrawIndirect *x = (A_CmdDrawIndirect *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
    x->a2 = a2;
    x->a3 = a3;
}
// CmdDrawIndexedIndirect
typedef struct { VkBuffer a0; VkDeviceSize a1; uint32_t a2; uint32_t a3;  } A_CmdDrawIndexedIndirect;
static void play_CmdDrawIndexedIndirect(VkCommandBuffer cb, const uint8_t *m) { const A_CmdDrawIndexedIndirect *x = (const A_CmdDrawIndexedIndirect *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    VkBuffer a0 = x->a0;
    VkDeviceSize a1 = x->a1;
    uint32_t a2 = x->a2;
    uint32_t a3 = x->a3;
    idm_CmdDrawIndexedIndirect(cb, a0, a1, a2, a3); }
static void VKAPI_CALL sec_CmdDrawIndexedIndirect(VkCommandBuffer cb, VkBuffer a0, VkDeviceSize a1, uint32_t a2, uint32_t a3) {
    if (!SEC(cb)) { idm_CmdDrawIndexedIndirect(cb, a0, a1, a2, a3); return; }
    size_t size = UP(sizeof(A_CmdDrawIndexedIndirect));
    uint8_t *m = sec_add(cb, play_CmdDrawIndexedIndirect, size); A_CmdDrawIndexedIndirect *x = (A_CmdDrawIndexedIndirect *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
    x->a2 = a2;
    x->a3 = a3;
}
// CmdDrawMeshTasksEXT
typedef struct { uint32_t a0; uint32_t a1; uint32_t a2;  } A_CmdDrawMeshTasksEXT;
static void play_CmdDrawMeshTasksEXT(VkCommandBuffer cb, const uint8_t *m) { const A_CmdDrawMeshTasksEXT *x = (const A_CmdDrawMeshTasksEXT *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    uint32_t a0 = x->a0;
    uint32_t a1 = x->a1;
    uint32_t a2 = x->a2;
    idm_CmdDrawMeshTasksEXT(cb, a0, a1, a2); }
static void VKAPI_CALL sec_CmdDrawMeshTasksEXT(VkCommandBuffer cb, uint32_t a0, uint32_t a1, uint32_t a2) {
    if (!SEC(cb)) { idm_CmdDrawMeshTasksEXT(cb, a0, a1, a2); return; }
    size_t size = UP(sizeof(A_CmdDrawMeshTasksEXT));
    uint8_t *m = sec_add(cb, play_CmdDrawMeshTasksEXT, size); A_CmdDrawMeshTasksEXT *x = (A_CmdDrawMeshTasksEXT *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
    x->a2 = a2;
}
// CmdDrawMeshTasksIndirectEXT
typedef struct { VkBuffer a0; VkDeviceSize a1; uint32_t a2; uint32_t a3;  } A_CmdDrawMeshTasksIndirectEXT;
static void play_CmdDrawMeshTasksIndirectEXT(VkCommandBuffer cb, const uint8_t *m) { const A_CmdDrawMeshTasksIndirectEXT *x = (const A_CmdDrawMeshTasksIndirectEXT *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    VkBuffer a0 = x->a0;
    VkDeviceSize a1 = x->a1;
    uint32_t a2 = x->a2;
    uint32_t a3 = x->a3;
    idm_CmdDrawMeshTasksIndirectEXT(cb, a0, a1, a2, a3); }
static void VKAPI_CALL sec_CmdDrawMeshTasksIndirectEXT(VkCommandBuffer cb, VkBuffer a0, VkDeviceSize a1, uint32_t a2, uint32_t a3) {
    if (!SEC(cb)) { idm_CmdDrawMeshTasksIndirectEXT(cb, a0, a1, a2, a3); return; }
    size_t size = UP(sizeof(A_CmdDrawMeshTasksIndirectEXT));
    uint8_t *m = sec_add(cb, play_CmdDrawMeshTasksIndirectEXT, size); A_CmdDrawMeshTasksIndirectEXT *x = (A_CmdDrawMeshTasksIndirectEXT *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
    x->a2 = a2;
    x->a3 = a3;
}
// CmdClearAttachments
typedef struct { uint32_t a0; uint32_t a2; uint8_t p1; uint8_t p3; } A_CmdClearAttachments;
static void play_CmdClearAttachments(VkCommandBuffer cb, const uint8_t *m) { const A_CmdClearAttachments *x = (const A_CmdClearAttachments *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    uint32_t a0 = x->a0;
    uint32_t a2 = x->a2;
    const VkClearAttachment *a1 = x->p1 ? (const VkClearAttachment *)(m + at) : NULL; at += UP((size_t)a0 * sizeof(VkClearAttachment));
    const VkClearRect *a3 = x->p3 ? (const VkClearRect *)(m + at) : NULL; at += UP((size_t)a2 * sizeof(VkClearRect));
    idm_CmdClearAttachments(cb, a0, a1, a2, a3); }
static void VKAPI_CALL sec_CmdClearAttachments(VkCommandBuffer cb, uint32_t a0, const VkClearAttachment * a1, uint32_t a2, const VkClearRect * a3) {
    if (!SEC(cb)) { idm_CmdClearAttachments(cb, a0, a1, a2, a3); return; }
    size_t size = UP(sizeof(A_CmdClearAttachments));
    size_t z1 = (size_t)a0 * sizeof(VkClearAttachment), o1 = size; size += UP(z1);
    size_t z3 = (size_t)a2 * sizeof(VkClearRect), o3 = size; size += UP(z3);
    uint8_t *m = sec_add(cb, play_CmdClearAttachments, size); A_CmdClearAttachments *x = (A_CmdClearAttachments *)m; (void)x;
    x->a0 = a0;
    x->p1 = a1 != NULL; if (a1) memcpy(m + o1, a1, z1);
    x->a2 = a2;
    x->p3 = a3 != NULL; if (a3) memcpy(m + o3, a3, z3);
}
// CmdDispatch
typedef struct { uint32_t a0; uint32_t a1; uint32_t a2;  } A_CmdDispatch;
static void play_CmdDispatch(VkCommandBuffer cb, const uint8_t *m) { const A_CmdDispatch *x = (const A_CmdDispatch *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    uint32_t a0 = x->a0;
    uint32_t a1 = x->a1;
    uint32_t a2 = x->a2;
    idm_CmdDispatch(cb, a0, a1, a2); }
static void VKAPI_CALL sec_CmdDispatch(VkCommandBuffer cb, uint32_t a0, uint32_t a1, uint32_t a2) {
    if (!SEC(cb)) { idm_CmdDispatch(cb, a0, a1, a2); return; }
    size_t size = UP(sizeof(A_CmdDispatch));
    uint8_t *m = sec_add(cb, play_CmdDispatch, size); A_CmdDispatch *x = (A_CmdDispatch *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
    x->a2 = a2;
}
// CmdDispatchIndirect
typedef struct { VkBuffer a0; VkDeviceSize a1;  } A_CmdDispatchIndirect;
static void play_CmdDispatchIndirect(VkCommandBuffer cb, const uint8_t *m) { const A_CmdDispatchIndirect *x = (const A_CmdDispatchIndirect *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    VkBuffer a0 = x->a0;
    VkDeviceSize a1 = x->a1;
    idm_CmdDispatchIndirect(cb, a0, a1); }
static void VKAPI_CALL sec_CmdDispatchIndirect(VkCommandBuffer cb, VkBuffer a0, VkDeviceSize a1) {
    if (!SEC(cb)) { idm_CmdDispatchIndirect(cb, a0, a1); return; }
    size_t size = UP(sizeof(A_CmdDispatchIndirect));
    uint8_t *m = sec_add(cb, play_CmdDispatchIndirect, size); A_CmdDispatchIndirect *x = (A_CmdDispatchIndirect *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
}
// CmdSetEvent
typedef struct { VkEvent a0; VkPipelineStageFlags a1;  } A_CmdSetEvent;
static void play_CmdSetEvent(VkCommandBuffer cb, const uint8_t *m) { const A_CmdSetEvent *x = (const A_CmdSetEvent *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    VkEvent a0 = x->a0;
    VkPipelineStageFlags a1 = x->a1;
    idm_CmdSetEvent(cb, a0, a1); }
static void VKAPI_CALL sec_CmdSetEvent(VkCommandBuffer cb, VkEvent a0, VkPipelineStageFlags a1) {
    if (!SEC(cb)) { idm_CmdSetEvent(cb, a0, a1); return; }
    size_t size = UP(sizeof(A_CmdSetEvent));
    uint8_t *m = sec_add(cb, play_CmdSetEvent, size); A_CmdSetEvent *x = (A_CmdSetEvent *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
}
// CmdResetEvent
typedef struct { VkEvent a0; VkPipelineStageFlags a1;  } A_CmdResetEvent;
static void play_CmdResetEvent(VkCommandBuffer cb, const uint8_t *m) { const A_CmdResetEvent *x = (const A_CmdResetEvent *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    VkEvent a0 = x->a0;
    VkPipelineStageFlags a1 = x->a1;
    idm_CmdResetEvent(cb, a0, a1); }
static void VKAPI_CALL sec_CmdResetEvent(VkCommandBuffer cb, VkEvent a0, VkPipelineStageFlags a1) {
    if (!SEC(cb)) { idm_CmdResetEvent(cb, a0, a1); return; }
    size_t size = UP(sizeof(A_CmdResetEvent));
    uint8_t *m = sec_add(cb, play_CmdResetEvent, size); A_CmdResetEvent *x = (A_CmdResetEvent *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
}
// CmdWaitEvents
typedef struct { uint32_t a0; VkPipelineStageFlags a2; VkPipelineStageFlags a3; uint32_t a4; uint32_t a6; uint32_t a8; uint8_t p1; uint8_t p5; uint8_t p7; uint8_t p9; } A_CmdWaitEvents;
static void play_CmdWaitEvents(VkCommandBuffer cb, const uint8_t *m) { const A_CmdWaitEvents *x = (const A_CmdWaitEvents *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    uint32_t a0 = x->a0;
    VkPipelineStageFlags a2 = x->a2;
    VkPipelineStageFlags a3 = x->a3;
    uint32_t a4 = x->a4;
    uint32_t a6 = x->a6;
    uint32_t a8 = x->a8;
    const VkEvent *a1 = x->p1 ? (const VkEvent *)(m + at) : NULL; at += UP((size_t)a0 * sizeof(VkEvent));
    const VkMemoryBarrier *a5 = x->p5 ? (const VkMemoryBarrier *)(m + at) : NULL; at += UP((size_t)a4 * sizeof(VkMemoryBarrier));
    const VkBufferMemoryBarrier *a7 = x->p7 ? (const VkBufferMemoryBarrier *)(m + at) : NULL; at += UP((size_t)a6 * sizeof(VkBufferMemoryBarrier));
    const VkImageMemoryBarrier *a9 = x->p9 ? (const VkImageMemoryBarrier *)(m + at) : NULL; at += UP((size_t)a8 * sizeof(VkImageMemoryBarrier));
    idm_CmdWaitEvents(cb, a0, a1, a2, a3, a4, a5, a6, a7, a8, a9); }
static void VKAPI_CALL sec_CmdWaitEvents(VkCommandBuffer cb, uint32_t a0, const VkEvent * a1, VkPipelineStageFlags a2, VkPipelineStageFlags a3, uint32_t a4, const VkMemoryBarrier * a5, uint32_t a6, const VkBufferMemoryBarrier * a7, uint32_t a8, const VkImageMemoryBarrier * a9) {
    if (!SEC(cb)) { idm_CmdWaitEvents(cb, a0, a1, a2, a3, a4, a5, a6, a7, a8, a9); return; }
    size_t size = UP(sizeof(A_CmdWaitEvents));
    size_t z1 = (size_t)a0 * sizeof(VkEvent), o1 = size; size += UP(z1);
    size_t z5 = (size_t)a4 * sizeof(VkMemoryBarrier), o5 = size; size += UP(z5);
    size_t z7 = (size_t)a6 * sizeof(VkBufferMemoryBarrier), o7 = size; size += UP(z7);
    size_t z9 = (size_t)a8 * sizeof(VkImageMemoryBarrier), o9 = size; size += UP(z9);
    uint8_t *m = sec_add(cb, play_CmdWaitEvents, size); A_CmdWaitEvents *x = (A_CmdWaitEvents *)m; (void)x;
    x->a0 = a0;
    x->p1 = a1 != NULL; if (a1) memcpy(m + o1, a1, z1);
    x->a2 = a2;
    x->a3 = a3;
    x->a4 = a4;
    x->p5 = a5 != NULL; if (a5) memcpy(m + o5, a5, z5);
    x->a6 = a6;
    x->p7 = a7 != NULL; if (a7) memcpy(m + o7, a7, z7);
    x->a8 = a8;
    x->p9 = a9 != NULL; if (a9) memcpy(m + o9, a9, z9);
}
// CmdSetDepthBounds
typedef struct { float a0; float a1;  } A_CmdSetDepthBounds;
static void play_CmdSetDepthBounds(VkCommandBuffer cb, const uint8_t *m) { const A_CmdSetDepthBounds *x = (const A_CmdSetDepthBounds *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    float a0 = x->a0;
    float a1 = x->a1;
    idm_CmdSetDepthBounds(cb, a0, a1); }
static void VKAPI_CALL sec_CmdSetDepthBounds(VkCommandBuffer cb, float a0, float a1) {
    if (!SEC(cb)) { idm_CmdSetDepthBounds(cb, a0, a1); return; }
    size_t size = UP(sizeof(A_CmdSetDepthBounds));
    uint8_t *m = sec_add(cb, play_CmdSetDepthBounds, size); A_CmdSetDepthBounds *x = (A_CmdSetDepthBounds *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
}
// CmdPipelineBarrier
typedef struct { VkPipelineStageFlags a0; VkPipelineStageFlags a1; VkDependencyFlags a2; uint32_t a3; uint32_t a5; uint32_t a7; uint8_t p4; uint8_t p6; uint8_t p8; } A_CmdPipelineBarrier;
static void play_CmdPipelineBarrier(VkCommandBuffer cb, const uint8_t *m) { const A_CmdPipelineBarrier *x = (const A_CmdPipelineBarrier *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    VkPipelineStageFlags a0 = x->a0;
    VkPipelineStageFlags a1 = x->a1;
    VkDependencyFlags a2 = x->a2;
    uint32_t a3 = x->a3;
    uint32_t a5 = x->a5;
    uint32_t a7 = x->a7;
    const VkMemoryBarrier *a4 = x->p4 ? (const VkMemoryBarrier *)(m + at) : NULL; at += UP((size_t)a3 * sizeof(VkMemoryBarrier));
    const VkBufferMemoryBarrier *a6 = x->p6 ? (const VkBufferMemoryBarrier *)(m + at) : NULL; at += UP((size_t)a5 * sizeof(VkBufferMemoryBarrier));
    const VkImageMemoryBarrier *a8 = x->p8 ? (const VkImageMemoryBarrier *)(m + at) : NULL; at += UP((size_t)a7 * sizeof(VkImageMemoryBarrier));
    idm_CmdPipelineBarrier(cb, a0, a1, a2, a3, a4, a5, a6, a7, a8); }
static void VKAPI_CALL sec_CmdPipelineBarrier(VkCommandBuffer cb, VkPipelineStageFlags a0, VkPipelineStageFlags a1, VkDependencyFlags a2, uint32_t a3, const VkMemoryBarrier * a4, uint32_t a5, const VkBufferMemoryBarrier * a6, uint32_t a7, const VkImageMemoryBarrier * a8) {
    if (!SEC(cb)) { idm_CmdPipelineBarrier(cb, a0, a1, a2, a3, a4, a5, a6, a7, a8); return; }
    size_t size = UP(sizeof(A_CmdPipelineBarrier));
    size_t z4 = (size_t)a3 * sizeof(VkMemoryBarrier), o4 = size; size += UP(z4);
    size_t z6 = (size_t)a5 * sizeof(VkBufferMemoryBarrier), o6 = size; size += UP(z6);
    size_t z8 = (size_t)a7 * sizeof(VkImageMemoryBarrier), o8 = size; size += UP(z8);
    uint8_t *m = sec_add(cb, play_CmdPipelineBarrier, size); A_CmdPipelineBarrier *x = (A_CmdPipelineBarrier *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
    x->a2 = a2;
    x->a3 = a3;
    x->p4 = a4 != NULL; if (a4) memcpy(m + o4, a4, z4);
    x->a5 = a5;
    x->p6 = a6 != NULL; if (a6) memcpy(m + o6, a6, z6);
    x->a7 = a7;
    x->p8 = a8 != NULL; if (a8) memcpy(m + o8, a8, z8);
}
// CmdCopyBuffer
typedef struct { VkBuffer a0; VkBuffer a1; uint32_t a2; uint8_t p3; } A_CmdCopyBuffer;
static void play_CmdCopyBuffer(VkCommandBuffer cb, const uint8_t *m) { const A_CmdCopyBuffer *x = (const A_CmdCopyBuffer *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    VkBuffer a0 = x->a0;
    VkBuffer a1 = x->a1;
    uint32_t a2 = x->a2;
    const VkBufferCopy *a3 = x->p3 ? (const VkBufferCopy *)(m + at) : NULL; at += UP((size_t)a2 * sizeof(VkBufferCopy));
    idm_CmdCopyBuffer(cb, a0, a1, a2, a3); }
static void VKAPI_CALL sec_CmdCopyBuffer(VkCommandBuffer cb, VkBuffer a0, VkBuffer a1, uint32_t a2, const VkBufferCopy * a3) {
    if (!SEC(cb)) { idm_CmdCopyBuffer(cb, a0, a1, a2, a3); return; }
    size_t size = UP(sizeof(A_CmdCopyBuffer));
    size_t z3 = (size_t)a2 * sizeof(VkBufferCopy), o3 = size; size += UP(z3);
    uint8_t *m = sec_add(cb, play_CmdCopyBuffer, size); A_CmdCopyBuffer *x = (A_CmdCopyBuffer *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
    x->a2 = a2;
    x->p3 = a3 != NULL; if (a3) memcpy(m + o3, a3, z3);
}
// CmdCopyImage
typedef struct { VkImage a0; VkImageLayout a1; VkImage a2; VkImageLayout a3; uint32_t a4; uint8_t p5; } A_CmdCopyImage;
static void play_CmdCopyImage(VkCommandBuffer cb, const uint8_t *m) { const A_CmdCopyImage *x = (const A_CmdCopyImage *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    VkImage a0 = x->a0;
    VkImageLayout a1 = x->a1;
    VkImage a2 = x->a2;
    VkImageLayout a3 = x->a3;
    uint32_t a4 = x->a4;
    const VkImageCopy *a5 = x->p5 ? (const VkImageCopy *)(m + at) : NULL; at += UP((size_t)a4 * sizeof(VkImageCopy));
    idm_CmdCopyImage(cb, a0, a1, a2, a3, a4, a5); }
static void VKAPI_CALL sec_CmdCopyImage(VkCommandBuffer cb, VkImage a0, VkImageLayout a1, VkImage a2, VkImageLayout a3, uint32_t a4, const VkImageCopy * a5) {
    if (!SEC(cb)) { idm_CmdCopyImage(cb, a0, a1, a2, a3, a4, a5); return; }
    size_t size = UP(sizeof(A_CmdCopyImage));
    size_t z5 = (size_t)a4 * sizeof(VkImageCopy), o5 = size; size += UP(z5);
    uint8_t *m = sec_add(cb, play_CmdCopyImage, size); A_CmdCopyImage *x = (A_CmdCopyImage *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
    x->a2 = a2;
    x->a3 = a3;
    x->a4 = a4;
    x->p5 = a5 != NULL; if (a5) memcpy(m + o5, a5, z5);
}
// CmdCopyBufferToImage
typedef struct { VkBuffer a0; VkImage a1; VkImageLayout a2; uint32_t a3; uint8_t p4; } A_CmdCopyBufferToImage;
static void play_CmdCopyBufferToImage(VkCommandBuffer cb, const uint8_t *m) { const A_CmdCopyBufferToImage *x = (const A_CmdCopyBufferToImage *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    VkBuffer a0 = x->a0;
    VkImage a1 = x->a1;
    VkImageLayout a2 = x->a2;
    uint32_t a3 = x->a3;
    const VkBufferImageCopy *a4 = x->p4 ? (const VkBufferImageCopy *)(m + at) : NULL; at += UP((size_t)a3 * sizeof(VkBufferImageCopy));
    idm_CmdCopyBufferToImage(cb, a0, a1, a2, a3, a4); }
static void VKAPI_CALL sec_CmdCopyBufferToImage(VkCommandBuffer cb, VkBuffer a0, VkImage a1, VkImageLayout a2, uint32_t a3, const VkBufferImageCopy * a4) {
    if (!SEC(cb)) { idm_CmdCopyBufferToImage(cb, a0, a1, a2, a3, a4); return; }
    size_t size = UP(sizeof(A_CmdCopyBufferToImage));
    size_t z4 = (size_t)a3 * sizeof(VkBufferImageCopy), o4 = size; size += UP(z4);
    uint8_t *m = sec_add(cb, play_CmdCopyBufferToImage, size); A_CmdCopyBufferToImage *x = (A_CmdCopyBufferToImage *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
    x->a2 = a2;
    x->a3 = a3;
    x->p4 = a4 != NULL; if (a4) memcpy(m + o4, a4, z4);
}
// CmdCopyImageToBuffer
typedef struct { VkImage a0; VkImageLayout a1; VkBuffer a2; uint32_t a3; uint8_t p4; } A_CmdCopyImageToBuffer;
static void play_CmdCopyImageToBuffer(VkCommandBuffer cb, const uint8_t *m) { const A_CmdCopyImageToBuffer *x = (const A_CmdCopyImageToBuffer *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    VkImage a0 = x->a0;
    VkImageLayout a1 = x->a1;
    VkBuffer a2 = x->a2;
    uint32_t a3 = x->a3;
    const VkBufferImageCopy *a4 = x->p4 ? (const VkBufferImageCopy *)(m + at) : NULL; at += UP((size_t)a3 * sizeof(VkBufferImageCopy));
    idm_CmdCopyImageToBuffer(cb, a0, a1, a2, a3, a4); }
static void VKAPI_CALL sec_CmdCopyImageToBuffer(VkCommandBuffer cb, VkImage a0, VkImageLayout a1, VkBuffer a2, uint32_t a3, const VkBufferImageCopy * a4) {
    if (!SEC(cb)) { idm_CmdCopyImageToBuffer(cb, a0, a1, a2, a3, a4); return; }
    size_t size = UP(sizeof(A_CmdCopyImageToBuffer));
    size_t z4 = (size_t)a3 * sizeof(VkBufferImageCopy), o4 = size; size += UP(z4);
    uint8_t *m = sec_add(cb, play_CmdCopyImageToBuffer, size); A_CmdCopyImageToBuffer *x = (A_CmdCopyImageToBuffer *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
    x->a2 = a2;
    x->a3 = a3;
    x->p4 = a4 != NULL; if (a4) memcpy(m + o4, a4, z4);
}
// CmdBlitImage
typedef struct { VkImage a0; VkImageLayout a1; VkImage a2; VkImageLayout a3; uint32_t a4; VkFilter a6; uint8_t p5; } A_CmdBlitImage;
static void play_CmdBlitImage(VkCommandBuffer cb, const uint8_t *m) { const A_CmdBlitImage *x = (const A_CmdBlitImage *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    VkImage a0 = x->a0;
    VkImageLayout a1 = x->a1;
    VkImage a2 = x->a2;
    VkImageLayout a3 = x->a3;
    uint32_t a4 = x->a4;
    VkFilter a6 = x->a6;
    const VkImageBlit *a5 = x->p5 ? (const VkImageBlit *)(m + at) : NULL; at += UP((size_t)a4 * sizeof(VkImageBlit));
    idm_CmdBlitImage(cb, a0, a1, a2, a3, a4, a5, a6); }
static void VKAPI_CALL sec_CmdBlitImage(VkCommandBuffer cb, VkImage a0, VkImageLayout a1, VkImage a2, VkImageLayout a3, uint32_t a4, const VkImageBlit * a5, VkFilter a6) {
    if (!SEC(cb)) { idm_CmdBlitImage(cb, a0, a1, a2, a3, a4, a5, a6); return; }
    size_t size = UP(sizeof(A_CmdBlitImage));
    size_t z5 = (size_t)a4 * sizeof(VkImageBlit), o5 = size; size += UP(z5);
    uint8_t *m = sec_add(cb, play_CmdBlitImage, size); A_CmdBlitImage *x = (A_CmdBlitImage *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
    x->a2 = a2;
    x->a3 = a3;
    x->a4 = a4;
    x->p5 = a5 != NULL; if (a5) memcpy(m + o5, a5, z5);
    x->a6 = a6;
}
// CmdResolveImage
typedef struct { VkImage a0; VkImageLayout a1; VkImage a2; VkImageLayout a3; uint32_t a4; uint8_t p5; } A_CmdResolveImage;
static void play_CmdResolveImage(VkCommandBuffer cb, const uint8_t *m) { const A_CmdResolveImage *x = (const A_CmdResolveImage *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    VkImage a0 = x->a0;
    VkImageLayout a1 = x->a1;
    VkImage a2 = x->a2;
    VkImageLayout a3 = x->a3;
    uint32_t a4 = x->a4;
    const VkImageResolve *a5 = x->p5 ? (const VkImageResolve *)(m + at) : NULL; at += UP((size_t)a4 * sizeof(VkImageResolve));
    idm_CmdResolveImage(cb, a0, a1, a2, a3, a4, a5); }
static void VKAPI_CALL sec_CmdResolveImage(VkCommandBuffer cb, VkImage a0, VkImageLayout a1, VkImage a2, VkImageLayout a3, uint32_t a4, const VkImageResolve * a5) {
    if (!SEC(cb)) { idm_CmdResolveImage(cb, a0, a1, a2, a3, a4, a5); return; }
    size_t size = UP(sizeof(A_CmdResolveImage));
    size_t z5 = (size_t)a4 * sizeof(VkImageResolve), o5 = size; size += UP(z5);
    uint8_t *m = sec_add(cb, play_CmdResolveImage, size); A_CmdResolveImage *x = (A_CmdResolveImage *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
    x->a2 = a2;
    x->a3 = a3;
    x->a4 = a4;
    x->p5 = a5 != NULL; if (a5) memcpy(m + o5, a5, z5);
}
// CmdFillBuffer
typedef struct { VkBuffer a0; VkDeviceSize a1; VkDeviceSize a2; uint32_t a3;  } A_CmdFillBuffer;
static void play_CmdFillBuffer(VkCommandBuffer cb, const uint8_t *m) { const A_CmdFillBuffer *x = (const A_CmdFillBuffer *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    VkBuffer a0 = x->a0;
    VkDeviceSize a1 = x->a1;
    VkDeviceSize a2 = x->a2;
    uint32_t a3 = x->a3;
    idm_CmdFillBuffer(cb, a0, a1, a2, a3); }
static void VKAPI_CALL sec_CmdFillBuffer(VkCommandBuffer cb, VkBuffer a0, VkDeviceSize a1, VkDeviceSize a2, uint32_t a3) {
    if (!SEC(cb)) { idm_CmdFillBuffer(cb, a0, a1, a2, a3); return; }
    size_t size = UP(sizeof(A_CmdFillBuffer));
    uint8_t *m = sec_add(cb, play_CmdFillBuffer, size); A_CmdFillBuffer *x = (A_CmdFillBuffer *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
    x->a2 = a2;
    x->a3 = a3;
}
// CmdUpdateBuffer
typedef struct { VkBuffer a0; VkDeviceSize a1; VkDeviceSize a2; uint8_t p3; } A_CmdUpdateBuffer;
static void play_CmdUpdateBuffer(VkCommandBuffer cb, const uint8_t *m) { const A_CmdUpdateBuffer *x = (const A_CmdUpdateBuffer *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    VkBuffer a0 = x->a0;
    VkDeviceSize a1 = x->a1;
    VkDeviceSize a2 = x->a2;
    const void *a3 = x->p3 ? (const void *)(m + at) : NULL; at += UP((size_t)a2 * 1);
    idm_CmdUpdateBuffer(cb, a0, a1, a2, a3); }
static void VKAPI_CALL sec_CmdUpdateBuffer(VkCommandBuffer cb, VkBuffer a0, VkDeviceSize a1, VkDeviceSize a2, const void * a3) {
    if (!SEC(cb)) { idm_CmdUpdateBuffer(cb, a0, a1, a2, a3); return; }
    size_t size = UP(sizeof(A_CmdUpdateBuffer));
    size_t z3 = (size_t)a2 * 1, o3 = size; size += UP(z3);
    uint8_t *m = sec_add(cb, play_CmdUpdateBuffer, size); A_CmdUpdateBuffer *x = (A_CmdUpdateBuffer *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
    x->a2 = a2;
    x->p3 = a3 != NULL; if (a3) memcpy(m + o3, a3, z3);
}
// CmdClearColorImage
typedef struct { VkImage a0; VkImageLayout a1; uint32_t a3; uint8_t p2; uint8_t p4; } A_CmdClearColorImage;
static void play_CmdClearColorImage(VkCommandBuffer cb, const uint8_t *m) { const A_CmdClearColorImage *x = (const A_CmdClearColorImage *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    VkImage a0 = x->a0;
    VkImageLayout a1 = x->a1;
    uint32_t a3 = x->a3;
    const VkClearColorValue *a2 = x->p2 ? (const VkClearColorValue *)(m + at) : NULL; at += UP((size_t)1 * sizeof(VkClearColorValue));
    const VkImageSubresourceRange *a4 = x->p4 ? (const VkImageSubresourceRange *)(m + at) : NULL; at += UP((size_t)a3 * sizeof(VkImageSubresourceRange));
    idm_CmdClearColorImage(cb, a0, a1, a2, a3, a4); }
static void VKAPI_CALL sec_CmdClearColorImage(VkCommandBuffer cb, VkImage a0, VkImageLayout a1, const VkClearColorValue * a2, uint32_t a3, const VkImageSubresourceRange * a4) {
    if (!SEC(cb)) { idm_CmdClearColorImage(cb, a0, a1, a2, a3, a4); return; }
    size_t size = UP(sizeof(A_CmdClearColorImage));
    size_t z2 = (size_t)1 * sizeof(VkClearColorValue), o2 = size; size += UP(z2);
    size_t z4 = (size_t)a3 * sizeof(VkImageSubresourceRange), o4 = size; size += UP(z4);
    uint8_t *m = sec_add(cb, play_CmdClearColorImage, size); A_CmdClearColorImage *x = (A_CmdClearColorImage *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
    x->p2 = a2 != NULL; if (a2) memcpy(m + o2, a2, z2);
    x->a3 = a3;
    x->p4 = a4 != NULL; if (a4) memcpy(m + o4, a4, z4);
}
// CmdClearDepthStencilImage
typedef struct { VkImage a0; VkImageLayout a1; uint32_t a3; uint8_t p2; uint8_t p4; } A_CmdClearDepthStencilImage;
static void play_CmdClearDepthStencilImage(VkCommandBuffer cb, const uint8_t *m) { const A_CmdClearDepthStencilImage *x = (const A_CmdClearDepthStencilImage *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    VkImage a0 = x->a0;
    VkImageLayout a1 = x->a1;
    uint32_t a3 = x->a3;
    const VkClearDepthStencilValue *a2 = x->p2 ? (const VkClearDepthStencilValue *)(m + at) : NULL; at += UP((size_t)1 * sizeof(VkClearDepthStencilValue));
    const VkImageSubresourceRange *a4 = x->p4 ? (const VkImageSubresourceRange *)(m + at) : NULL; at += UP((size_t)a3 * sizeof(VkImageSubresourceRange));
    idm_CmdClearDepthStencilImage(cb, a0, a1, a2, a3, a4); }
static void VKAPI_CALL sec_CmdClearDepthStencilImage(VkCommandBuffer cb, VkImage a0, VkImageLayout a1, const VkClearDepthStencilValue * a2, uint32_t a3, const VkImageSubresourceRange * a4) {
    if (!SEC(cb)) { idm_CmdClearDepthStencilImage(cb, a0, a1, a2, a3, a4); return; }
    size_t size = UP(sizeof(A_CmdClearDepthStencilImage));
    size_t z2 = (size_t)1 * sizeof(VkClearDepthStencilValue), o2 = size; size += UP(z2);
    size_t z4 = (size_t)a3 * sizeof(VkImageSubresourceRange), o4 = size; size += UP(z4);
    uint8_t *m = sec_add(cb, play_CmdClearDepthStencilImage, size); A_CmdClearDepthStencilImage *x = (A_CmdClearDepthStencilImage *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
    x->p2 = a2 != NULL; if (a2) memcpy(m + o2, a2, z2);
    x->a3 = a3;
    x->p4 = a4 != NULL; if (a4) memcpy(m + o4, a4, z4);
}
// CmdBeginQuery
typedef struct { VkQueryPool a0; uint32_t a1; VkQueryControlFlags a2;  } A_CmdBeginQuery;
static void play_CmdBeginQuery(VkCommandBuffer cb, const uint8_t *m) { const A_CmdBeginQuery *x = (const A_CmdBeginQuery *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    VkQueryPool a0 = x->a0;
    uint32_t a1 = x->a1;
    VkQueryControlFlags a2 = x->a2;
    idm_CmdBeginQuery(cb, a0, a1, a2); }
static void VKAPI_CALL sec_CmdBeginQuery(VkCommandBuffer cb, VkQueryPool a0, uint32_t a1, VkQueryControlFlags a2) {
    if (!SEC(cb)) { idm_CmdBeginQuery(cb, a0, a1, a2); return; }
    size_t size = UP(sizeof(A_CmdBeginQuery));
    uint8_t *m = sec_add(cb, play_CmdBeginQuery, size); A_CmdBeginQuery *x = (A_CmdBeginQuery *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
    x->a2 = a2;
}
// CmdEndQuery
typedef struct { VkQueryPool a0; uint32_t a1;  } A_CmdEndQuery;
static void play_CmdEndQuery(VkCommandBuffer cb, const uint8_t *m) { const A_CmdEndQuery *x = (const A_CmdEndQuery *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    VkQueryPool a0 = x->a0;
    uint32_t a1 = x->a1;
    idm_CmdEndQuery(cb, a0, a1); }
static void VKAPI_CALL sec_CmdEndQuery(VkCommandBuffer cb, VkQueryPool a0, uint32_t a1) {
    if (!SEC(cb)) { idm_CmdEndQuery(cb, a0, a1); return; }
    size_t size = UP(sizeof(A_CmdEndQuery));
    uint8_t *m = sec_add(cb, play_CmdEndQuery, size); A_CmdEndQuery *x = (A_CmdEndQuery *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
}
// CmdResetQueryPool
typedef struct { VkQueryPool a0; uint32_t a1; uint32_t a2;  } A_CmdResetQueryPool;
static void play_CmdResetQueryPool(VkCommandBuffer cb, const uint8_t *m) { const A_CmdResetQueryPool *x = (const A_CmdResetQueryPool *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    VkQueryPool a0 = x->a0;
    uint32_t a1 = x->a1;
    uint32_t a2 = x->a2;
    idm_CmdResetQueryPool(cb, a0, a1, a2); }
static void VKAPI_CALL sec_CmdResetQueryPool(VkCommandBuffer cb, VkQueryPool a0, uint32_t a1, uint32_t a2) {
    if (!SEC(cb)) { idm_CmdResetQueryPool(cb, a0, a1, a2); return; }
    size_t size = UP(sizeof(A_CmdResetQueryPool));
    uint8_t *m = sec_add(cb, play_CmdResetQueryPool, size); A_CmdResetQueryPool *x = (A_CmdResetQueryPool *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
    x->a2 = a2;
}
// CmdWriteTimestamp
typedef struct { VkPipelineStageFlagBits a0; VkQueryPool a1; uint32_t a2;  } A_CmdWriteTimestamp;
static void play_CmdWriteTimestamp(VkCommandBuffer cb, const uint8_t *m) { const A_CmdWriteTimestamp *x = (const A_CmdWriteTimestamp *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    VkPipelineStageFlagBits a0 = x->a0;
    VkQueryPool a1 = x->a1;
    uint32_t a2 = x->a2;
    idm_CmdWriteTimestamp(cb, a0, a1, a2); }
static void VKAPI_CALL sec_CmdWriteTimestamp(VkCommandBuffer cb, VkPipelineStageFlagBits a0, VkQueryPool a1, uint32_t a2) {
    if (!SEC(cb)) { idm_CmdWriteTimestamp(cb, a0, a1, a2); return; }
    size_t size = UP(sizeof(A_CmdWriteTimestamp));
    uint8_t *m = sec_add(cb, play_CmdWriteTimestamp, size); A_CmdWriteTimestamp *x = (A_CmdWriteTimestamp *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
    x->a2 = a2;
}
// CmdCopyQueryPoolResults
typedef struct { VkQueryPool a0; uint32_t a1; uint32_t a2; VkBuffer a3; VkDeviceSize a4; VkDeviceSize a5; VkQueryResultFlags a6;  } A_CmdCopyQueryPoolResults;
static void play_CmdCopyQueryPoolResults(VkCommandBuffer cb, const uint8_t *m) { const A_CmdCopyQueryPoolResults *x = (const A_CmdCopyQueryPoolResults *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    VkQueryPool a0 = x->a0;
    uint32_t a1 = x->a1;
    uint32_t a2 = x->a2;
    VkBuffer a3 = x->a3;
    VkDeviceSize a4 = x->a4;
    VkDeviceSize a5 = x->a5;
    VkQueryResultFlags a6 = x->a6;
    idm_CmdCopyQueryPoolResults(cb, a0, a1, a2, a3, a4, a5, a6); }
static void VKAPI_CALL sec_CmdCopyQueryPoolResults(VkCommandBuffer cb, VkQueryPool a0, uint32_t a1, uint32_t a2, VkBuffer a3, VkDeviceSize a4, VkDeviceSize a5, VkQueryResultFlags a6) {
    if (!SEC(cb)) { idm_CmdCopyQueryPoolResults(cb, a0, a1, a2, a3, a4, a5, a6); return; }
    size_t size = UP(sizeof(A_CmdCopyQueryPoolResults));
    uint8_t *m = sec_add(cb, play_CmdCopyQueryPoolResults, size); A_CmdCopyQueryPoolResults *x = (A_CmdCopyQueryPoolResults *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
    x->a2 = a2;
    x->a3 = a3;
    x->a4 = a4;
    x->a5 = a5;
    x->a6 = a6;
}
// CmdDrawIndirectCount
typedef struct { VkBuffer a0; VkDeviceSize a1; VkBuffer a2; VkDeviceSize a3; uint32_t a4; uint32_t a5;  } A_CmdDrawIndirectCount;
static void play_CmdDrawIndirectCount(VkCommandBuffer cb, const uint8_t *m) { const A_CmdDrawIndirectCount *x = (const A_CmdDrawIndirectCount *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    VkBuffer a0 = x->a0;
    VkDeviceSize a1 = x->a1;
    VkBuffer a2 = x->a2;
    VkDeviceSize a3 = x->a3;
    uint32_t a4 = x->a4;
    uint32_t a5 = x->a5;
    idm_CmdDrawIndirectCount(cb, a0, a1, a2, a3, a4, a5); }
static void VKAPI_CALL sec_CmdDrawIndirectCount(VkCommandBuffer cb, VkBuffer a0, VkDeviceSize a1, VkBuffer a2, VkDeviceSize a3, uint32_t a4, uint32_t a5) {
    if (!SEC(cb)) { idm_CmdDrawIndirectCount(cb, a0, a1, a2, a3, a4, a5); return; }
    size_t size = UP(sizeof(A_CmdDrawIndirectCount));
    uint8_t *m = sec_add(cb, play_CmdDrawIndirectCount, size); A_CmdDrawIndirectCount *x = (A_CmdDrawIndirectCount *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
    x->a2 = a2;
    x->a3 = a3;
    x->a4 = a4;
    x->a5 = a5;
}
// CmdDrawIndexedIndirectCount
typedef struct { VkBuffer a0; VkDeviceSize a1; VkBuffer a2; VkDeviceSize a3; uint32_t a4; uint32_t a5;  } A_CmdDrawIndexedIndirectCount;
static void play_CmdDrawIndexedIndirectCount(VkCommandBuffer cb, const uint8_t *m) { const A_CmdDrawIndexedIndirectCount *x = (const A_CmdDrawIndexedIndirectCount *)m; (void)x; size_t at = UP(sizeof *x); (void)at;
    VkBuffer a0 = x->a0;
    VkDeviceSize a1 = x->a1;
    VkBuffer a2 = x->a2;
    VkDeviceSize a3 = x->a3;
    uint32_t a4 = x->a4;
    uint32_t a5 = x->a5;
    idm_CmdDrawIndexedIndirectCount(cb, a0, a1, a2, a3, a4, a5); }
static void VKAPI_CALL sec_CmdDrawIndexedIndirectCount(VkCommandBuffer cb, VkBuffer a0, VkDeviceSize a1, VkBuffer a2, VkDeviceSize a3, uint32_t a4, uint32_t a5) {
    if (!SEC(cb)) { idm_CmdDrawIndexedIndirectCount(cb, a0, a1, a2, a3, a4, a5); return; }
    size_t size = UP(sizeof(A_CmdDrawIndexedIndirectCount));
    uint8_t *m = sec_add(cb, play_CmdDrawIndexedIndirectCount, size); A_CmdDrawIndexedIndirectCount *x = (A_CmdDrawIndexedIndirectCount *)m; (void)x;
    x->a0 = a0;
    x->a1 = a1;
    x->a2 = a2;
    x->a3 = a3;
    x->a4 = a4;
    x->a5 = a5;
}
static VkResult VKAPI_CALL sec_BeginCommandBuffer(VkCommandBuffer cb, const VkCommandBufferBeginInfo *bi) {
    if (!SEC(cb)) return idm_BeginCommandBuffer(cb, bi);
    Sec *s = ((IdmCmd *)cb)->sec; if (s) s->len = s->ops = 0;
    return VK_SUCCESS;
}
static VkResult VKAPI_CALL sec_EndCommandBuffer(VkCommandBuffer cb) { return SEC(cb) ? VK_SUCCESS : idm_EndCommandBuffer(cb); }
static VkResult VKAPI_CALL sec_ResetCommandBuffer(VkCommandBuffer cb, VkCommandBufferResetFlags f) {
    if (!SEC(cb)) return idm_ResetCommandBuffer(cb, f);
    Sec *s = ((IdmCmd *)cb)->sec; if (s) s->len = s->ops = 0;
    return VK_SUCCESS;
}
void idm_ksa_mark(VkCommandBuffer cb);   // ksafg.m
static void play_mark(VkCommandBuffer cb, const uint8_t *m) { (void)m; idm_ksa_mark(cb); }
void idm_sec_mark(VkCommandBuffer cb) { if (SEC(cb)) sec_add(cb, play_mark, 0); else idm_ksa_mark(cb); }
void VKAPI_CALL idm_CmdExecuteCommands(VkCommandBuffer cb, uint32_t n, const VkCommandBuffer *cbs) {
    static _Atomic uint64_t lists, ops, ns; uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    for (uint32_t i = 0; i < n; i++) {
        const Sec *s = cbs[i] ? ((IdmCmd *)cbs[i])->sec : NULL; if (!s) continue;
        for (size_t at = 0; at < s->len;) { const Op *o = (const Op *)(s->mem + at); o->play(cb, s->mem + at + UP(sizeof *o)); at += o->size; }
        ops += s->ops;
    }
    ns += clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0; uint64_t k = ++lists;
    if (k == 1 || k % 5000 == 0) IDM_LOG("secondary command buffers: %llu played, %llu commands, %.1f us each time\n", (unsigned long long)k, (unsigned long long)ops, ns / 1e3 / k);
}
PFN_vkVoidFunction idm_sec_lookup(const char *name) {
    static const struct { const char *n; PFN_vkVoidFunction f; } t[] = {
#define T(x) {"vk" #x, (PFN_vkVoidFunction)sec_##x},
        T(CmdBindPipeline) T(CmdBindDescriptorSets) T(CmdBindVertexBuffers) T(CmdBindIndexBuffer) T(CmdPushConstants) T(CmdSetViewport) T(CmdSetScissor) T(CmdSetDepthBias) T(CmdSetCullMode) T(CmdSetFrontFace) T(CmdSetLineWidth) T(CmdSetBlendConstants) T(CmdSetStencilCompareMask) T(CmdSetStencilWriteMask) T(CmdSetStencilReference) T(CmdDraw) T(CmdDrawIndexed) T(CmdDrawIndirect) T(CmdDrawIndexedIndirect) T(CmdDrawMeshTasksEXT) T(CmdDrawMeshTasksIndirectEXT) T(CmdClearAttachments) T(CmdDispatch) T(CmdDispatchIndirect) T(CmdSetEvent) T(CmdResetEvent) T(CmdWaitEvents) T(CmdSetDepthBounds) T(CmdPipelineBarrier) T(CmdCopyBuffer) T(CmdCopyImage) T(CmdCopyBufferToImage) T(CmdCopyImageToBuffer) T(CmdBlitImage) T(CmdResolveImage) T(CmdFillBuffer) T(CmdUpdateBuffer) T(CmdClearColorImage) T(CmdClearDepthStencilImage) T(CmdBeginQuery) T(CmdEndQuery) T(CmdResetQueryPool) T(CmdWriteTimestamp) T(CmdCopyQueryPoolResults) T(CmdDrawIndirectCount) T(CmdDrawIndexedIndirectCount) T(BeginCommandBuffer) T(EndCommandBuffer) T(ResetCommandBuffer)
    };
    for (size_t i = 0; i < sizeof t / sizeof *t; i++) if (!strcmp(t[i].n, name)) return t[i].f;
    return NULL;
}
