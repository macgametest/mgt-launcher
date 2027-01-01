// Functions that id Tech games do not use (first needed by Detroit: Become Human): events, and what follows.
// Events: one word each in a shared buffer. Within a queue Kiln already runs work in order, so waiting is a barrier; the word is for vkGetEventStatus.
#import <Metal/Metal.h>
#include <pthread.h>
#include <stdatomic.h>
#include "idm.h"
#define IDM_EXTERN(ret, name, params) ret VKAPI_CALL idm_##name params;
#include "idm_funcs.h"
#undef IDM_EXTERN
PFN_vkVoidFunction idm_fn(const char *name);
__attribute__((constructor)) static void lost_later(void) { setenv("RT_RN_LOST_MS", "60000", 0); }   // a level load's thousands of pipelines held finished work back for 4 to 15 s
#define FN(n) ((PFN_vk##n)idm_fn("vk" #n))
enum { EV_MAX = 65536 };
static pthread_mutex_t ev_mu = PTHREAD_MUTEX_INITIALIZER;
static VkBuffer ev_buf; static volatile uint32_t *ev_word; static uint32_t ev_top, ev_nfree, ev_free[EV_MAX];
static _Atomic uint64_t n_set, n_reset, n_wait, n_status, n_host;
static bool ev_ready(VkDevice d) {
    if (ev_word) return true;
    VkBufferCreateInfo bi = {.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = EV_MAX * 4, .usage = VK_BUFFER_USAGE_TRANSFER_DST_BIT};
    VkMemoryRequirements mr; VkDeviceMemory m; void *p = NULL;
    if (FN(CreateBuffer)(d, &bi, NULL, &ev_buf)) return false;
    FN(GetBufferMemoryRequirements)(d, ev_buf, &mr);
    VkPhysicalDevice pd; uint32_t one = 1; (void)pd; (void)one;
    VkPhysicalDeviceMemoryProperties mp; ((PFN_vkGetPhysicalDeviceMemoryProperties)idm_fn("vkGetPhysicalDeviceMemoryProperties"))(NULL, &mp);
    uint32_t t = 0; const VkMemoryPropertyFlags want = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    while (t < mp.memoryTypeCount && !((mr.memoryTypeBits >> t & 1) && (mp.memoryTypes[t].propertyFlags & want) == want)) t++;
    VkMemoryAllocateInfo ai = {.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = mr.size, .memoryTypeIndex = t};
    if (t == mp.memoryTypeCount || FN(AllocateMemory)(d, &ai, NULL, &m) || FN(BindBufferMemory)(d, ev_buf, m, 0) || FN(MapMemory)(d, m, 0, VK_WHOLE_SIZE, 0, &p) || !p) return false;
    memset(p, 0, EV_MAX * 4); ev_word = p;
    return true;
}
#define SLOT(e) ((uint32_t)(uintptr_t)(e) - 1)
VkResult VKAPI_CALL idm_CreateEvent(VkDevice d, const VkEventCreateInfo *i, const VkAllocationCallbacks *a, VkEvent *e) {
    (void)i; (void)a;
    pthread_mutex_lock(&ev_mu);
    bool ok = ev_ready(d) && (ev_nfree || ev_top < EV_MAX);
    uint32_t s = ok ? (ev_nfree ? ev_free[--ev_nfree] : ev_top++) : 0;
    pthread_mutex_unlock(&ev_mu);
    if (!ok) { IDM_ONCE(4, "events: none left or no memory for them\n"); return VK_ERROR_OUT_OF_DEVICE_MEMORY; }
    ev_word[s] = 0; *e = (VkEvent)(uintptr_t)(s + 1);
    return VK_SUCCESS;
}
void VKAPI_CALL idm_DestroyEvent(VkDevice d, VkEvent e, const VkAllocationCallbacks *a) {
    (void)d; (void)a; if (!e) return;
    pthread_mutex_lock(&ev_mu); ev_free[ev_nfree++] = SLOT(e); pthread_mutex_unlock(&ev_mu);
}
VkResult VKAPI_CALL idm_GetEventStatus(VkDevice d, VkEvent e) { (void)d; n_status++; return ev_word[SLOT(e)] ? VK_EVENT_SET : VK_EVENT_RESET; }
VkResult VKAPI_CALL idm_SetEvent(VkDevice d, VkEvent e) { (void)d; n_host++; ev_word[SLOT(e)] = 0x01010101u; return VK_SUCCESS; }
VkResult VKAPI_CALL idm_ResetEvent(VkDevice d, VkEvent e) { (void)d; ev_word[SLOT(e)] = 0; return VK_SUCCESS; }
static void ev_write(VkCommandBuffer cb, VkEvent e, VkPipelineStageFlags st, uint32_t v) {
    idm_CmdPipelineBarrier(cb, st, VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, NULL, 0, NULL, 0, NULL);
    idm_CmdFillBuffer(cb, ev_buf, SLOT(e) * 4ull, 4, v);
}
void VKAPI_CALL idm_CmdSetEvent(VkCommandBuffer cb, VkEvent e, VkPipelineStageFlags st) {
    uint64_t n = ++n_set; ev_write(cb, e, st, 0x01010101u);
    if (n == 1 || n % 20000 == 0) IDM_LOG("events: %llu set, %llu reset, %llu waited for by the GPU; %llu asked and %llu set by the game\n", (unsigned long long)n,
        (unsigned long long)n_reset, (unsigned long long)n_wait, (unsigned long long)n_status, (unsigned long long)n_host);
}
void VKAPI_CALL idm_CmdResetEvent(VkCommandBuffer cb, VkEvent e, VkPipelineStageFlags st) { n_reset++; ev_write(cb, e, st, 0); }
void VKAPI_CALL idm_CmdWaitEvents(VkCommandBuffer cb, uint32_t n, const VkEvent *e, VkPipelineStageFlags src, VkPipelineStageFlags dst, uint32_t nm, const VkMemoryBarrier *m,
                                  uint32_t nb, const VkBufferMemoryBarrier *b, uint32_t ni, const VkImageMemoryBarrier *im) {
    (void)n; (void)e; n_wait++;
    idm_CmdPipelineBarrier(cb, src & ~VK_PIPELINE_STAGE_HOST_BIT, dst, 0, nm, m, nb, b, ni, im);
}
void VKAPI_CALL idm_CmdSetDepthBounds(VkCommandBuffer cb, float lo, float hi) { (void)cb; IDM_ONCE(2, "depth bounds %.3f to %.3f set (not tested)\n", lo, hi); }
void VKAPI_CALL idm_GetDeviceMemoryCommitment(VkDevice d, VkDeviceMemory m, VkDeviceSize *s) { (void)d; (void)m; *s = 0; }
void VKAPI_CALL idm_TrimCommandPool(VkDevice d, VkCommandPool p, VkCommandPoolTrimFlags f) { (void)d; (void)p; (void)f; }
// Descriptor update templates: the entries, written as plain descriptor writes
typedef struct { uint32_t n; VkDescriptorUpdateTemplateEntry e[]; } Tmpl;
VkResult VKAPI_CALL idm_CreateDescriptorUpdateTemplate(VkDevice d, const VkDescriptorUpdateTemplateCreateInfo *i, const VkAllocationCallbacks *a, VkDescriptorUpdateTemplate *o) {
    (void)d; (void)a; Tmpl *t = malloc(sizeof *t + i->descriptorUpdateEntryCount * sizeof *t->e);
    t->n = i->descriptorUpdateEntryCount; memcpy(t->e, i->pDescriptorUpdateEntries, t->n * sizeof *t->e); *o = (VkDescriptorUpdateTemplate)t;
    return VK_SUCCESS;
}
void VKAPI_CALL idm_DestroyDescriptorUpdateTemplate(VkDevice d, VkDescriptorUpdateTemplate t, const VkAllocationCallbacks *a) { (void)d; (void)a; free((void *)t); }
void VKAPI_CALL idm_UpdateDescriptorSetWithTemplate(VkDevice d, VkDescriptorSet set, VkDescriptorUpdateTemplate tm, const void *data) {
    const Tmpl *t = (const Tmpl *)tm;
    IDM_ONCE(1, "descriptor update templates are used\n");
    for (uint32_t i = 0; i < t->n; i++) {
        const VkDescriptorUpdateTemplateEntry *e = &t->e[i]; const uint8_t *src = (const uint8_t *)data + e->offset;
        VkWriteDescriptorSet w = {.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = set, .dstBinding = e->dstBinding, .dstArrayElement = e->dstArrayElement, .descriptorCount = e->descriptorCount, .descriptorType = e->descriptorType};
        bool buf = e->descriptorType == VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER || e->descriptorType == VK_DESCRIPTOR_TYPE_STORAGE_BUFFER || e->descriptorType == VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER_DYNAMIC || e->descriptorType == VK_DESCRIPTOR_TYPE_STORAGE_BUFFER_DYNAMIC;
        bool tex = e->descriptorType == VK_DESCRIPTOR_TYPE_UNIFORM_TEXEL_BUFFER || e->descriptorType == VK_DESCRIPTOR_TYPE_STORAGE_TEXEL_BUFFER;
        size_t z = buf ? sizeof(VkDescriptorBufferInfo) : tex ? sizeof(VkBufferView) : sizeof(VkDescriptorImageInfo);
        uint8_t *tmp = malloc(z * (e->descriptorCount ? e->descriptorCount : 1));
        for (uint32_t k = 0; k < e->descriptorCount; k++) memcpy(tmp + z * k, src + e->stride * k, z);
        if (buf) w.pBufferInfo = (void *)tmp; else if (tex) w.pTexelBufferView = (void *)tmp; else w.pImageInfo = (void *)tmp;
        FN(UpdateDescriptorSets)(d, 1, &w, 0, NULL); free(tmp);
    }
}
