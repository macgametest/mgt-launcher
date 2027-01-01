// Kiln: a Vulkan driver on Metal for id Tech's Vulkan games under Wine (DOOM Eternal first).
//
// The renderer of DOOM Eternal Recomp (NightSightProductions, MIT) implements most of Vulkan's object functions for
// id Tech 7 on Metal: devices, memory, buffers, images, samplers, descriptor sets, queries, fences. Those are used as
// they are, called through idm_call (their functions take the Win64 argument registers of a recompiled call). What
// the recomp did inside the engine instead (command recording, render passes, pipelines from a prebuilt shader
// library, the swap chain) is done here at the API: the game's own Vulkan calls, through the Vulkan loader.
//
// The model, as theirs:
//   one Metal device, Metal 3, one queue: every VkQueue commits to the same MTLCommandQueue, in submission order;
//   resources are untracked: encoders run one after another (the order fence), a pipeline barrier inside a compute
//   encoder is a memory barrier;
//   descriptor sets are tier-2 argument buffers encoded at draw time from a ring (rn_draw.m's code, cmd.m);
//   a command buffer records straight into a Metal command buffer from vkBeginCommandBuffer, committed at submit.
#pragma once
#include "rn.h"
#include "rn_objects.h"
#include "rn_pipeline.h"
#ifdef __OBJC__
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#include "rn_mtl.h"
#endif
#include <vulkan/vk_icd.h>

void idm_memory_search(bool dlss);   // dlssdiag.m: IDM_DLSS_SCAN, IDM_SCAN
// rtdiag.m (IDM_LOG=1): DOOM Eternal's ray tracing check, its values read from the game's memory
void idm_rt_gate(const char *when);
void idm_rt_gate_format(const char *call, VkFormat f, VkFormatFeatureFlags buffer);
void idm_rt_gate_exts(const VkExtensionProperties *p, uint32_t n);
#define IDM_LOG(...) rt_log("[kiln] " __VA_ARGS__)
#define IDM_ONCE(n, ...) do { static _Atomic int said_; if (said_++ < (n)) IDM_LOG(__VA_ARGS__); } while (0)
// IDM_LOG=1: lines on what the driver leaves out or works around quietly, each kind up to n times, into the driver's
// log file only (icd.m)
extern int idm_detail;
void idm_log_detail(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
#define IDM_DETAIL(n, ...) do { if (idm_detail) { static _Atomic int said_; if (said_++ < (n)) idm_log_detail("[kiln] " __VA_ARGS__); } } while (0)
#define IDM_MAGIC ((void *)(uintptr_t)ICD_LOADER_MAGIC)
#define U(x) ((uint64_t)(uintptr_t)(x))

// ---- which Vulkan command this thread is in (IDM_LOG=1 names each Metal encoder after the one that opened it) ----
extern __thread const char *idm_cur_cmd;
// IDM_SKIP=<pipeline>[,<pipeline>...]: draws and dispatches of those pipelines (names as the log gives them) are left
// out; a debugging aid to find the work that hangs the GPU (cmd.m)
bool idm_skipped(const char *pipeline_name);
void idm_math_mode(void *opts);   // IDM_MATH (shader.m): 0 safe, 1 relaxed, 2 fast math for the game's shaders (an MTLCompileOptions)
bool idm_zero_mem_on(void); void idm_zero_memory(void *mem);   // IDM_ZERO_MEM=1 (cmd.m): new memory cleared (an RnMemory)
int idm_strict(void);   // IDM_STRICT bits (cmd.m): 1 dispatch barriers, 2 submits wait for the GPU, 4 draw barriers
// IDM_WATCH=<pipeline>[,...] (with IDM_LOG=1): the storage buffers those pipelines' fragment stage reads in set 0, as
// the CPU sees them when the draw is recorded, at vkQueueSubmit and after the GPU ran the command buffer (cmd.m);
// IDM_SUBMIT_DELAY=<ms>: vkQueueSubmit waits that long before the GPU gets the work (debugging)
void idm_watch_submit(void *mtl_cb);

// ---- calling the renderer's Vulkan functions (I_vulkan_1_dll_<name>(CPU *)) ----
uint64_t idm_call_(void (*fn)(CPU *), const uint64_t *args, int n);
#define IDM_CALL(name, ...) ({ extern void I_vulkan_1_dll_##name(CPU *); const uint64_t a_[] = {__VA_ARGS__}; \
                               idm_cur_cmd = #name; idm_call_(I_vulkan_1_dll_##name, a_, (int)(sizeof a_ / sizeof *a_)); })

// ---- dispatchable objects of our own (the loader writes its dispatch table into the first word) ----
typedef struct IdmInstance { void *magic; uint32_t api; } IdmInstance;
typedef struct IdmPhys { void *magic; IdmInstance *inst; } IdmPhys;
typedef struct IdmDevice { void *magic; IdmPhys *phys; } IdmDevice;

// ---- pipeline layouts, render passes, framebuffers ----
typedef struct IdmPipelineLayout {
    uint32_t nset;
    RnSetLayout *set[RN_SETS];
    uint32_t ndyn[RN_SETS];      // dynamic buffers in each set (their offsets come with vkCmdBindDescriptorSets)
} IdmPipelineLayout;

#define IDM_ATT 9                // 8 colors and a depth / stencil
typedef struct IdmRenderPass {
    uint32_t natt;
    VkAttachmentDescription att[IDM_ATT * 2];
    uint32_t ncolor;
    uint32_t color[8], resolve[8];   // attachment indices (VK_ATTACHMENT_UNUSED: none)
    uint32_t depth;
    uint32_t samples;
    VkPipelineStageFlags dep_in, dep_out;   // the external dependencies' later stages: of this pass, of what follows it
    RnPassInfo info;                 // the formats pipelines are made for (subpass 0)
} IdmRenderPass;

typedef struct IdmFramebuffer {
    uint32_t n;
    RnImageView *view[IDM_ATT * 2];
    uint32_t w, h, layers;
} IdmFramebuffer;

// ---- shaders and pipelines (pipeline.m, shader.m, convert.cpp) ----
typedef struct IdmShader {
    uint32_t *spirv; size_t words;
    uint64_t hash;                   // FNV-1a 64 of the SPIR-V: the Metal function is s_<hash>
} IdmShader;
// one stage converted to Metal (shader.m; cached for the process by SPIR-V, entry point, specialization and layout):
// the function (retained) and where its resources go (the manifest's lines). The info is the caller's: free with
// idm_shader_info_free.
RnShaderInfo *idm_shader_stage(IdmShader *s, const char *entry, int stage, const VkSpecializationInfo *spec,
                               const IdmPipelineLayout *layout, void **function);
// mesh shaders (VK_EXT_mesh_shader, VK_NV_mesh_shader as EXT's: nvmesh.cpp): their stages after the renderer's
enum { IDM_TASK = RN_STAGES, IDM_MESH };
bool idm_probe_on(void);   // IDM_PROBE=1, or a game that asks for Vulkan 1.3 (icd.m)
typedef struct IdmMeshStage { int nv; int draw_index; int draw_id; } IdmMeshStage;   // an NV stage; its idm_draw buffer index (-1: none); a vertex shader reads gl_DrawID
// as idm_shader_stage, for a task or mesh stage; first: the pipeline's first stage
RnShaderInfo *idm_mesh_stage(IdmShader *s, const char *entry, int stage, int first, const VkSpecializationInfo *spec,
                             const IdmPipelineLayout *layout, void **function, IdmMeshStage *ms);
bool idm_mesh_on(void);                  // mesh shaders offered (icd.m: Apple family 9 on, unless IDM_NO_MESH=1)
void idm_shader_info_free(RnShaderInfo *si);
void idm_save_failed_spirv(uint64_t hash, const char *entry, int stage, const char *error, const uint32_t *spirv, size_t words);   // shader.m
// spvfix.c (Recomp-Framework): a patched copy of the SPIR-V (malloc'd), or NULL when nothing changed
uint32_t *spv_fix_atomic_resets(const uint32_t *code, size_t words, size_t *out_words, int *nfixed);

enum { IDM_DYN_VIEWPORT = 1, IDM_DYN_SCISSOR = 2, IDM_DYN_BIAS = 4, IDM_DYN_BLEND = 8, IDM_DYN_CMP_MASK = 16,
       IDM_DYN_WR_MASK = 32, IDM_DYN_REF = 64, IDM_DYN_CULL = 128, IDM_DYN_FRONT = 256 };
typedef struct IdmVa { uint8_t loc, binding; uint32_t offset, fmt; } IdmVa;   // a vertex attribute (VkFormat fmt)
typedef struct IdmKonst { uint32_t id; char type; uint32_t value; } IdmKonst;     // a function constant (shader.m)
typedef struct IdmPipeline {
    RnPipeline rn;                   // first: what the draw code reads
    IdmPipelineLayout *layout;
    uint32_t dyn;                    // IDM_DYN_*
    float bias[3];                   // constant, clamp, slope (static depth bias)
    uint32_t sref, cmp_mask, wr_mask;   // static stencil state (front face)
    bool stencil;
    int zero_slot;                   // vertex buffer index of the zero data for inputs with no attribute, -1: none
    VkViewport vp; VkRect2D sc;      // static viewport and scissor (the first)
    pthread_mutex_t mu;              // depth-stencil states for dynamic stencil masks
    struct { uint32_t key; void *dss; } masks[32]; uint32_t nmasks;
    // a mesh pipeline (rn.mtl from MTLMeshRenderPipelineDescriptor; rn.stage[RN_FRAG] its fragment stage)
    bool mesh, nv;                   // nv: drawn with vkCmdDrawMeshTasks*NV
    RnShaderInfo *task, *mesh_si;    // the task (object) and mesh stages
    uint32_t obj_wg[3], mesh_wg[3];  // threads per object and mesh threadgroup
    int draw_index;                  // NV: the first stage's idm_draw buffer index (object stage with a task shader, else mesh)
    bool vs_draw_id;                 // its vertex shader reads gl_DrawID (count draws cannot use an indirect command buffer: cmd.m)
    bool blends;                     // a colour target has blending on (IDM_COUNT_ICB_BLEND=0: cmd.m)
    bool grid;                       // NV without a task shader: the object stage is the grid function (pipeline.m)
    uint16_t vb_used;                // vertex bindings it declares (IDM_LOG=1's vertex binding log, cmd.m)
    uint32_t vb_stride[16]; uint8_t vb_inst[16];
    // checked vertex reads (vchk.m): the attributes, the descriptor kept to make the checked form on the first
    // indirect draw, the form (id<MTLRenderPipelineState>), 1 made / -1 not, the buffer index of the bound lengths
    IdmVa va[32]; uint32_t nva;
    void *desc, *vchk; int vchk_state, vchk_len_index;
} IdmPipeline;
int idm_vtx_check(void);                     // 0 off, 1 indirect draws, 2 every draw (IDM_VTX_CHECK)
void *idm_vchk_pipeline(IdmPipeline *ip);    // its checked form, made on first use; NULL: none
char *idm_vchk_source(const char *msl, const char *fn, const IdmPipeline *ip, int *len_index, const char **why);
char *idm_shader_vertex_source(void *fn, IdmKonst **k, uint32_t *nk);   // a vertex function's Metal source (malloc'd; shader.m)
void *idm_pipeline_dss(IdmPipeline *p, uint32_t cmp, uint32_t wr);
void idm_draw_stats(uint64_t out[7]);   // draws, skipped for no pipeline / outside a pass / no index buffer; large tables written
                                        // at recording, written again at submit, not followed (over 64 in one command buffer) (cmd.m)

// ---- command buffers (cmd.m) ----
// a small descriptor set written into the argument ring for a recorded draw or dispatch: written again at submit
// when the game changed the set after recording (Vulkan's update-after-bind; cmd.m, idm_cmd_late_refresh)
typedef struct IdmLate { RnSet *set; uint64_t version; const RnShaderInfo *si; uint8_t *cpu; uint64_t gpu; uint32_t s; uint32_t dyn[16]; } IdmLate;   // gpu: where cpu is on the GPU (the ring or an overflow buffer)
// IDM_LOG=1: an indexed indirect draw whose indirect arguments and indices are read back once the GPU is done (cmd.m)
typedef struct IdmRb { void *ind, *ib; uint64_t ind_at, ib_at, ib_len; bool ib32; uint32_t vb_len, vb_stride; char pipe[17]; uint64_t vs; void *pass_buf; } IdmRb;   // pass_buf: the arguments at the end of the render pass (retained)
typedef struct IdmCmd {
    RnCmd rn;                        // first: the dispatchable word, the open Metal command buffer and encoder
    struct IdmCmdPool *pool;
    struct IdmCmd *pool_next;
    uint8_t stream;                  // this recording's order (idm_stream's values), chosen when it begins
    IdmLate *late; uint32_t cap_late;   // kept from one recording to the next (nlate is reset)
    struct IdmArgPiece *arg_pieces; uint32_t arg_at;   // its own argument memory (cmd.m): the pieces this recording took, the fill of the newest
    void *closed;                    // the recorded Metal command buffer, waiting for vkQueueSubmit (retained)
    uint64_t icb_tok;                // this recording's commands in the count draws' indirect command buffer (cmd.m, icb_take); 0: none
    void **chain; uint32_t nchain, cap_chain;   // those before it (count draws' lists ahead of a pass: cmd.m, chain_next), committed first, in order
    void *list_enc;                  // the open pass's list encoder: at the end of chain[nchain - 1] (retained)
    // (here, above what vkBeginCommandBuffer zeroes. Below it the pointer was zeroed at each
    // begin and its 60 KB never freed: one block for each command buffer begun that had an indirect dispatch.)
    void *clamp;                     // the indirect dispatch counts checked since the last barrier (cmd.m, IDM_CLAMP); kept from one recording to the next, emptied at each begin
    uint32_t submits;                // times submitted since it was recorded
    // bound state
    IdmPipeline *gfx, *comp;
    RnSet *gfx_sets[RN_SETS], *comp_sets[RN_SETS];
    uint32_t gfx_dyn[RN_SETS][16], comp_dyn[RN_SETS][16];   // dynamic offsets per set
    struct { RnBuffer *b; VkDeviceSize off; } vb[16];
    RnBuffer *ib; VkDeviceSize ib_off; bool ib32;
    uint32_t push[64];
    VkViewport vp; VkRect2D sc;
    float bias[3], blend[4]; uint32_t sref, cmp_mask, wr_mask;
    uint8_t cull; bool ccw;          // vkCmdSetCullMode / vkCmdSetFrontFace (MTLCullMode; counter-clockwise front)
    uint32_t vb_dirty;               // vertex buffers to set on the encoder
    bool ring_mesh;                  // the argument ring made resident for the object and mesh stages (reset with rn.rs.valid)
    uint32_t arg_told_r, arg_told_m, arg_told_c;   // argument buffers of command buffers the open encoder was told of (render, mesh stages, compute)
    // what the open render encoder was last given (draws skip repeats; reset with rn.rs.valid)
    VkViewport last_vp; struct { uint32_t x, y, w, h; } last_sc; float last_bias[3]; uint32_t last_sref; void *last_comp_pipe;
    // the open render pass
    IdmRenderPass *pass; IdmFramebuffer *fb;
    IdmRenderPass dyn_pass; IdmFramebuffer dyn_fb;   // vkCmdBeginRendering's, made from its attachments (cmd.m)
    void *pass_rp; bool store_deferred;              // the open render encoder's descriptor, its store actions given at its end (cmd.m: count draws split passes)
    // which passes may overlap (cmd.m, pass_wait) and which get their lists ahead (count_ahead)
    bool vtx_free;                   // the next pass's vertex stage needs nothing of the passes before it (false at the start, after a barrier for it)
    bool list_full, has_list, resumed; uint64_t pass_key;
    bool comp_big;                   // a large dispatch since the compute encoder's last barrier
    bool di_set;                                      // a draw info other than {0, 0, 0} bound in this encoder (cmd.m's draw_info)
    void *occ_pool; uint32_t occ_query;   // an open occlusion query
    // the large tables (bindless sets) its draws use: written again at submit when the game changed one after
    // recording (cmd.m, idm_cmd_tables_refresh)
    struct { RnSet *set; uint64_t sig; uint32_t idx; } tables[64]; uint32_t ntables, tables_over;
    // the frame dump (dump.m): the pipelines the open encoder ran
    char dbg_pipe[6][17]; uint32_t dbg_npipe, dbg_more;
    uint32_t nlate, late_over;       // small sets noted (IdmLate), notes over the limit
    IdmRb rb[4]; uint32_t nrb;       // IDM_LOG=1's indirect readback (cmd.m)
} IdmCmd;
// one batch of a submit (swap.m): its command buffers and its semaphores (values: timeline semaphores only, vk12.m)
typedef struct IdmBatch {
    uint32_t ncb; const VkCommandBuffer *cb;
    uint32_t nwait; const VkSemaphore *wait; const uint64_t *wait_val;   // wait_val, sig_val: NULL when none were given
    uint32_t nsig; const VkSemaphore *sig; const uint64_t *sig_val;
} IdmBatch;
VkResult idm_submit(VkQueue q, uint32_t n, const IdmBatch *b, VkFence fence);   // swap.m: vkQueueSubmit and vkQueueSubmit2
// timeline semaphores (vk12.m): RnSync's shared event holds the value, its next the highest value scheduled
void idm_tl_add(void *sync, uint64_t initial);
void idm_tl_remove(void *sync);
bool idm_tl_is(void *sync);
void idm_tl_scheduled(void *sync, uint64_t v);
void idm_tl_wait_scheduled(void *sync, uint64_t v);
bool idm_tl_reached(void *sync, uint64_t v);
void idm_pend_signaled(void);
void idm_pend_drain(VkQueue q);   // swap.m: submits kept back for a timeline signal
bool idm_sync_trace(void);        // IDM_SUBMIT_TRACE=1
bool idm_trace_on(void);   // trace.m: IDM_TRACE=1, every device function counted
PFN_vkVoidFunction idm_trace_wrap(const char *name, PFN_vkVoidFunction f);
void idm_cmd_tables_refresh(IdmCmd *ic);   // swap.m, before the command buffer is committed
void idm_cmd_late_refresh(IdmCmd *ic);     // swap.m, likewise: small sets changed after recording
void idm_guard_stats(uint64_t out[3]);     // shaders with guarded stores, stores guarded, stores left (shader.m)
void idm_drop_report(int final);           // dropped stores past a buffer's bound range, logged (cmd.m)
void idm_shader_stats(uint64_t out[4]);    // shaders converted, failed; ns in SPIRV-Cross, ns in the Metal library compile (shader.m)
void idm_pipeline_stats(uint64_t out[4]);  // graphics pipelines, ns making them; compute pipelines, ns (pipeline.m)
// ledger.m: debugging aids, each off unless its variable is set (the memory log, the slot ledger, the probe buffer)
#define IDM_PROBE_INDEX 30                 // the probe buffer's fragment buffer index (no converted fragment shader uses it)
void idm_place_note(int kind, void *obj, void *mem, uint64_t off, uint64_t size);   // a buffer (0) or image (1) bound to memory
void idm_place_gone(void *obj, void *mem);
void idm_place_mem_gone(void *mem);
void idm_sparse_note(uint32_t n, const VkBindSparseInfo *bi);
int idm_ledger_on(void);
void idm_ledger_view(void *view, int made);
void idm_ledger_writes(uint32_t nw, const VkWriteDescriptorSet *w, uint32_t nc, const VkCopyDescriptorSet *c);
void idm_ledger_sets_gone(uint32_t n, const VkDescriptorSet *s);
int idm_big_peek(void *set, uint32_t binding, uint32_t el, uint64_t want, uint32_t *differ, uint32_t *behind, uint64_t *other);   // cmd.m
uint64_t idm_big_other(void);   // cmd.m: times a large table's copy was written for a shader with the table at another set number
bool idm_big_audit(void *set, uint32_t *copies, uint32_t *fresh, uint64_t *bad);   // cmd.m
void idm_ledger_used(void *set);
void *idm_probe_buffer(void);              // id<MTLBuffer>, NULL when off
void idm_diag_frame(uint64_t frame);
void idm_diag_end(void);                   // at device destroy
void idm_record_stats(uint64_t out[4]);    // view and sampler records made, reused (icd.m: destroyed ones are kept and reused)
void idm_late_stats(uint64_t out[3]);      // small sets changed after recording: all, in update-after-bind layouts; notes dropped
// ---- the GPU pass timer (gpuprof.m; RT_RN_GPUPROF, debugging) ----
bool idm_prof_on(void);
uint8_t idm_cmd_family(RnCmd *cmd);                                 // cmd.m: the queue family of its pool
struct IdmBatch; void idm_prof_batch(const struct IdmBatch *b, void *const *cbs, uint32_t n);   // swap.m: a batch about to be committed
void idm_prof_frame(void);                                          // swap.m, at every present
void idm_prof_name(RnCmd *cmd, const char *pipeline);               // a draw or dispatch on the open encoder
enum { IDM_TRY_OVERLAP = 1, IDM_TRY_AHEAD = 2, IDM_TRY_PASS = 4, IDM_TRY_ASYNC = 8, IDM_TRY_PREP = 16,
       IDM_TRY_CLAMP = 32, IDM_TRY_RTFULL = 64 };   // (IDM_GUARD_TRY=1, the guards that can be switched while the game runs)
// ---- the compute queue's work beside the graphics queue's (cmd.m, swap.m; IDM_ASYNC=0: in line, as before) ----
// The ray tracing work in a command buffer of the second queue family keeps an order of its own (a second fence) and
// waits for the first family's work only where its submit waits for a semaphore that work signals (a gate, swap.m):
// Vulkan's own rule. Everything else in such a command buffer waits for both orders and holds both up.
// idm_stream says whose encoders are made now: 0 the first family's, 1 the second family's with all of it in line,
// 2 the second family's with its ray tracing work apart. Set for the length of a Vulkan command by IDM_STREAM.
extern __thread uint8_t idm_stream;
static inline void idm_stream_leave(uint8_t *was) { idm_stream = *was; }
#define IDM_STREAM(cb) __attribute__((cleanup(idm_stream_leave), unused)) uint8_t idm_stream_was = idm_stream; idm_stream = (cb) ? ((IdmCmd *)(cb))->stream : 0
void *idm_gate(bool to_side);   // cmd.m: a command buffer (+1 retained) that waits for both orders and holds up the second family's (to_side) or the main one
void idm_order_join(void *mtl_cb);   // an encoder on it that waits for both orders and holds up both
void *idm_side_fence(void);     // the second order's fence (id<MTLFence>)
extern _Atomic uint32_t idm_try_off;             // speedtry.m: IDM_SPEED_TRY=1
void idm_try_commit(void *cb); void idm_try_made(void); void idm_try_present(void);
bool idm_switch(const char *name, int *state);   // cmd.m: a speed change's switch, on unless it is 0
bool idm_overlap_on(void);                       // cmd.m: IDM_OVERLAP
void *idm_prof_encoder(RnCmd *cmd, int kind, const char *name, bool together);   // together: its dispatches may overlap (barriers order them);     // a compute or copy encoder (+1 retained, as rn_cb_encoder), timed when on
void idm_prof_dispatch(RnCmd *cmd, double threads);                 // a dispatch on the open encoder (0 threads: indirect)
bool idm_prof_split(RnCmd *cmd, const char *pipeline);              // RT_RN_GPUPROF_EACH=1: the open compute encoder has another pipeline's name
#ifdef __OBJC__
void idm_prof_render(RnCmd *cmd, MTLRenderPassDescriptor *rp, const char *name);   // before a render encoder is made from rp
void idm_prof_start(RnCmd *cmd, void *enc);   // Metal 4: a timed encoder, made and given its waits: its first timestamp
void idm_prof_stop(void *enc);                 // Metal 4: before a timed encoder's endEncoding: its last ones
void idm_prof_forget(void *enc);               // Metal 4: an encoder ended unrun (its command buffer dropped)
void idm_hw_init(void);                        // The hang watch (hangwatch.m): at vkCreateDevice, Metal 4
void idm_big_init(void);                       // Large allocations in the log (biglog.m): at vkCreateDevice
void idm_hud_line(void);                       // The driver's name on the Metal HUD (hudline.m): at vkCreateSwapchainKHR
void idm_hw_work(void *cb, const char *name, bool indirect);   // a draw or dispatch recorded into cb's open encoder
#endif
// ---- the frame dump (dump.m; IDM_DUMP_FRAME / IDM_DUMP, debugging) ----
void idm_dump_presented(void);             // swap.m, at every present
bool idm_dump_capturing(void);             // the frame to dump is being recorded
bool idm_shot_due(uint64_t frame);         // IDM_SHOT=<n>: this present's picture is saved (dump.m)
#ifdef __OBJC__
void idm_shot_save(id<MTLTexture> t, uint64_t frame);
void idm_shot_ask(const char *name);       // the next present's picture is saved at full size under this name (a string that stays)
#endif
void idm_dump_note(IdmCmd *ic, const char *pipeline);   // a draw or dispatch, while capturing
// ---- the draw log (drawlog.m; IDM_DRAW_LOG, debugging): the game's draws over a run of frames, with their pictures ----
extern volatile bool idm_drawlog_active;   // a window is open: only then are the calls below made
void idm_drawlog_present(uint64_t frame);  // swap.m, at every present
void idm_drawlog_begin(IdmCmd *ic);        // vkBeginCommandBuffer
void idm_drawlog_pass(IdmCmd *ic);         // a render pass has begun
void idm_drawlog_draw(IdmCmd *ic, char kind, uint32_t count, uint32_t inst, uint32_t first, int32_t vo, uint32_t first_inst);
void idm_drawlog_note(IdmCmd *ic, const char *fmt, ...) __attribute__((format(printf, 2, 3)));
void idm_drawlog_submit(IdmCmd *ic);       // vkQueueSubmit, before the GPU gets it
void idm_dump_enc_end(IdmCmd *ic, int kind);            // an encoder ended, while capturing
// DLSS on MetalFX (metalfx.m): VK_NVX_binary_import and VK_NVX_image_view_handle, offered with IDM_DLSS=1 (icd.m)
VkResult VKAPI_CALL idm_CreateCuModuleNVX(VkDevice, const VkCuModuleCreateInfoNVX *, const VkAllocationCallbacks *, VkCuModuleNVX *);
void VKAPI_CALL idm_DestroyCuModuleNVX(VkDevice, VkCuModuleNVX, const VkAllocationCallbacks *);
VkResult VKAPI_CALL idm_CreateCuFunctionNVX(VkDevice, const VkCuFunctionCreateInfoNVX *, const VkAllocationCallbacks *, VkCuFunctionNVX *);
void VKAPI_CALL idm_DestroyCuFunctionNVX(VkDevice, VkCuFunctionNVX, const VkAllocationCallbacks *);
void VKAPI_CALL idm_CmdCuLaunchKernelNVX(VkCommandBuffer, const VkCuLaunchInfoNVX *);
uint32_t VKAPI_CALL idm_GetImageViewHandleNVX(VkDevice, const VkImageViewHandleInfoNVX *);
uint64_t VKAPI_CALL idm_GetImageViewHandle64NVX(VkDevice, const VkImageViewHandleInfoNVX *);
VkResult VKAPI_CALL idm_GetImageViewAddressNVX(VkDevice, VkImageView, VkImageViewAddressPropertiesNVX *);
void idm_dump_sets(const char *pipeline, const RnShaderInfo *const stages[2], RnSet *const *sets);   // a draw's sets, while capturing
const char *idm_program_name(void);        // the game's .exe name (icd.m)
typedef struct IdmCmdPool { uint32_t family; IdmCmd *cmds; pthread_mutex_t mu; } IdmCmdPool;

// ---- ray tracing (rtprog.m, rtconv.cpp; upstream's rn_rt.m does the rest): an M3 or later, IDM_RT=0: off ----
struct IdmConvBind; struct IdmConvSpec;
uint32_t idm_layout_binds(const IdmPipelineLayout *layout, struct IdmConvBind *bind, uint32_t max);   // shader.m
uint32_t idm_spec_values(const VkSpecializationInfo *spec, struct IdmConvSpec *sp, uint32_t max);
// a ray tracing pipeline's program: its stages' modules (the same module, entry point and specialization once), converted
// and compiled into one kernel in the background. The module index of a stage is known at once; the kernel (and each
// module's argument buffer layout) once it is ready: idm_rt_pso gives NULL until then.
void *idm_rt_program(const VkRayTracingPipelineCreateInfoKHR *p);
// VK_NV_ray_tracing (rtnv.m): an NV structure's KHR one; descriptor writes with NV's type as KHR's (NULL: none)
VkAccelerationStructureKHR idm_nv_as_khr(uint64_t nv);
VkWriteDescriptorSet *idm_nv_writes(uint32_t n, const VkWriteDescriptorSet *w);
void idm_nv_writes_free(uint32_t n, VkWriteDescriptorSet *o, const VkWriteDescriptorSet *w);
int idm_rt_module_of(void *prog, uint32_t stage);          // -1: none
uint32_t idm_rt_nmod(void *prog);
const RnShaderInfo *idm_rt_info(void *prog, uint32_t k);   // NULL until ready
void *idm_rt_pso(void *prog);                              // id<MTLComputePipelineState>, unretained
bool rn_rt_enabled(void);

// ---- swap chains (swap.m) ----
typedef struct IdmSwapchain {
    RnSurface *surface;
    uint32_t n;
    RnImage *img[4];
    VkFormat format;
    uint32_t pf;                     // MTLPixelFormat
    VkExtent2D extent;
    VkPresentModeKHR mode;
    uint32_t next;
    bool retired;
    bool hdr;                        // HDR10 (PQ, Rec.2020): the layer shows ITU-R 2100 PQ with EDR
    uint64_t copy_val[4];            // The present queue's signal behind each image's last copy (rn_present_copy_done)
} IdmSwapchain;
void idm_swap_hdr_metadata(IdmSwapchain *s);   // the layer's EDR metadata from vkSetHdrMetadataEXT's luminances

// ---- the queue (swap.m) ----
void idm_submit_mark(void *last_cb);
void idm_icb_submit(IdmCmd *ic);        // cmd.m: and its commands in the count draws' indirect command buffer
void idm_args_submit(IdmCmd *ic);       // cmd.m: a recorded command buffer goes into a submit: its argument memory until it has run
void idm_args_stats(uint64_t out[5]);
// fencewatch.m (IDM_LOG=1): a fence waited on or polled for over 3 s is logged with its resets and submits
enum { IDM_FW_SUBMIT, IDM_FW_RESET, IDM_FW_ACQUIRE, IDM_FW_SPARSE, IDM_FW_PRESENT };
void idm_fw_note(int op, void *fence, uint64_t value, uint32_t ncb);
void idm_fw_forget(void *fence);
void idm_fw_last_cb(void *cb);
VkResult idm_fw_wait(VkDevice d, uint32_t n, const VkFence *f, VkBool32 all, uint64_t timeout);
VkResult idm_fw_status(VkDevice d, VkFence f);
void *idm_cb_watched(void);
void idm_cbw_dispatch(void *cb, const char *name, uint32_t x, uint32_t y, uint32_t z, void *ind_buf, uint64_t ind_off);   // a dispatch recorded into it (indirect: its id<MTLBuffer>, unretained)
void idm_cbw_committed(void *cb);   // before it is committed: the GPU progress watch follows it   // IDM_LOG=1, Metal 3: a command buffer whose failure is logged with its encoders' state (fencewatch.m)   // the argument ring's frame mark, encoded on the last command buffer of a submit

// ---- shared helpers ----
bool idm_has_stencil(uint32_t pf);
bool idm_is_depth(uint32_t pf);
void rn_wait_idle(void);
void rn_ring_mark(void *event, uint64_t value);
