// VK_NV_mesh_shader's shaders as VK_EXT_mesh_shader's: SPIR-V to SPIR-V, before SPIRV-Cross (convert.cpp), which
// converts EXT mesh and task shaders to Metal's mesh and object functions.
//
// What differs, and what is done here:
// - Names: the MeshShadingNV capability, the extension, the TaskNV / MeshNV execution models become EXT's.
// - Outputs: NV's primitive count and flat primitive index array are outputs any thread may write, read by the GPU
//   when the workgroup ends; EXT sets them with OpSetMeshOutputsEXT and writes an array of index vectors. Here both
//   become workgroup variables, and a new entry function calls the shader's own, then (after a barrier) copies the
//   flat indices into EXT's index vectors (each thread a share) and sets the counts.
// - Task count: NV's task count output becomes a workgroup variable; the new entry function ends with
//   OpEmitMeshTasksEXT(count, 1, 1) and the payload (NV's "taskNV" block, which becomes EXT's task payload).
// - Packed index writes (writePackedPrimitiveIndices4x8NV) become four byte-sized stores.
// - NVIDIA's multi-view outputs (per-view positions, viewport masks) have no EXT form: members nobody writes are cut
//   from the output blocks; a shader that uses them is refused.
// - The first stage's draw: NV draws workgroups first .. first + count - 1 (vkCmdDrawMeshTasksNV's firstTask), and an
//   indirect draw's count is known only on the GPU. The first stage gets a buffer idm_draw {count, first} (descriptor
//   set 30, a buffer of its own in Metal: cmd.m binds it per draw); the workgroup id it reads is the given one plus
//   first, and a workgroup at or past count does nothing.
#include "spirv.hpp"
#include <cstdint>
#include <cstring>
#include <map>
#include <set>
#include <stdexcept>
#include <string>
#include <vector>

using namespace spv;

namespace {
struct Ins { uint32_t op; std::vector<uint32_t> w; };   // w: the operands, after the opcode word
enum { S_CAP, S_EXT, S_IMPORT, S_MEMMODEL, S_ENTRY, S_MODE, S_DEBUG, S_ANNOT, S_GLOBAL, S_FUNC, S_N };

static int section(uint32_t op) {
    switch (op) {
    case OpCapability: return S_CAP;
    case OpExtension: return S_EXT;
    case OpExtInstImport: return S_IMPORT;
    case OpMemoryModel: return S_MEMMODEL;
    case OpEntryPoint: return S_ENTRY;
    case OpExecutionMode: case OpExecutionModeId: return S_MODE;
    case OpString: case OpSourceExtension: case OpSource: case OpSourceContinued: case OpName: case OpMemberName:
    case OpModuleProcessed: return S_DEBUG;
    case OpDecorate: case OpMemberDecorate: case OpDecorationGroup: case OpGroupDecorate: case OpGroupMemberDecorate:
    case OpDecorateId: case OpDecorateString: case OpMemberDecorateString: return S_ANNOT;
    default: return S_GLOBAL;
    }
}
static std::string str(const uint32_t *w, size_t n, size_t *used) {
    std::string s;
    size_t i = 0;
    for (; i < n; i++) {
        bool end = false;
        for (int b = 0; b < 4; b++) { char c = (char)(w[i] >> (8 * b)); if (!c) { end = true; break; } s += c; }
        if (end) { i++; break; }
    }
    if (used) *used = i;
    return s;
}
static std::vector<uint32_t> words(const std::string &s) {
    std::vector<uint32_t> w((s.size() + 4) / 4, 0);
    for (size_t i = 0; i < s.size(); i++) w[i / 4] |= (uint32_t)(uint8_t)s[i] << (8 * (i % 4));
    return w;
}
static bool is_type(uint32_t op) { return op >= OpTypeVoid && op <= OpTypePipe && op != OpTypeForwardPointer; }
static bool is_chain(uint32_t op) { return op == OpAccessChain || op == OpInBoundsAccessChain || op == OpPtrAccessChain; }
static bool nv_only(uint32_t b) {
    return b == BuiltInPositionPerViewNV || b == BuiltInViewportMaskPerViewNV || b == BuiltInClipDistancePerViewNV ||
           b == BuiltInCullDistancePerViewNV || b == BuiltInLayerPerViewNV || b == BuiltInViewportMaskNV;
}

struct Mod {
    uint32_t hdr[5];
    std::vector<Ins> sec[S_N];

    uint32_t id() { return hdr[3]++; }
    // a global definition (type, constant, variable) by its result id
    const Ins *def(uint32_t r) const {
        for (auto &i : sec[S_GLOBAL]) {
            if (i.w.empty() || i.op == OpLine || i.op == OpNoLine || i.op == OpTypeForwardPointer) continue;
            uint32_t res = is_type(i.op) ? i.w[0] : i.w.size() > 1 ? i.w[1] : 0;
            if (res == r) return &i;
        }
        return nullptr;
    }
    Ins *def_mut(uint32_t r) { return const_cast<Ins *>(def(r)); }
    uint32_t type(uint32_t op, const std::vector<uint32_t> &ops, bool fresh = false) {
        if (!fresh)
            for (auto &i : sec[S_GLOBAL])
                if (i.op == op && i.w.size() == ops.size() + 1 && std::equal(ops.begin(), ops.end(), i.w.begin() + 1)) return i.w[0];
        uint32_t r = id();
        Ins t{op, {r}};
        t.w.insert(t.w.end(), ops.begin(), ops.end());
        sec[S_GLOBAL].push_back(t);
        return r;
    }
    uint32_t uint_t() { return type(OpTypeInt, {32, 0}); }
    uint32_t bool_t() { return type(OpTypeBool, {}); }
    uint32_t vec_t(uint32_t n) { return n == 1 ? uint_t() : type(OpTypeVector, {uint_t(), n}); }
    uint32_t ptr(uint32_t sc, uint32_t pointee) { return type(OpTypePointer, {sc, pointee}); }
    uint32_t pointee(uint32_t ptr_type) const {
        const Ins *t = def(ptr_type);
        if (!t || t->op != OpTypePointer) throw std::runtime_error("nv mesh: not a pointer type");
        return t->w[2];
    }
    uint32_t konst(uint32_t v) {
        uint32_t u = uint_t();
        for (auto &i : sec[S_GLOBAL])
            if (i.op == OpConstant && i.w.size() == 3 && i.w[0] == u && i.w[2] == v) return i.w[1];
        uint32_t r = id();
        sec[S_GLOBAL].push_back({OpConstant, {u, r, v}});
        return r;
    }
    uint32_t var(uint32_t sc, uint32_t pointee_type) {
        uint32_t r = id();
        sec[S_GLOBAL].push_back({OpVariable, {ptr(sc, pointee_type), r, sc}});
        return r;
    }
    void decorate(uint32_t target, std::vector<uint32_t> d) {
        Ins i{OpDecorate, {target}};
        i.w.insert(i.w.end(), d.begin(), d.end());
        sec[S_ANNOT].push_back(i);
    }
    void name(uint32_t target, const std::string &n) {
        for (auto it = sec[S_DEBUG].begin(); it != sec[S_DEBUG].end();)
            it = it->op == OpName && it->w[0] == target ? sec[S_DEBUG].erase(it) : it + 1;
        Ins i{OpName, {target}};
        auto s = words(n);
        i.w.insert(i.w.end(), s.begin(), s.end());
        sec[S_DEBUG].push_back(i);
    }
};

// a function body under construction
struct Fn {
    Mod &m;
    std::vector<Ins> code;
    uint32_t op(uint32_t o, uint32_t type, std::vector<uint32_t> args) {   // an instruction with a result
        uint32_t r = m.id();
        Ins i{o, {type, r}};
        i.w.insert(i.w.end(), args.begin(), args.end());
        code.push_back(i);
        return r;
    }
    void put(uint32_t o, std::vector<uint32_t> args) { code.push_back({o, args}); }
    uint32_t label() { uint32_t r = m.id(); put(OpLabel, {r}); return r; }
};
}

// The rewritten module, or an empty vector when the entry point is no NV mesh or task shader. Throws on what it cannot
// rewrite. first: this is the pipeline's first stage (the task shader, or the mesh shader without one).
std::vector<uint32_t> idm_nv_mesh_to_ext(const uint32_t *spirv, size_t n, const char *entry, bool first) {
    if (n < 5 || spirv[0] != MagicNumber) throw std::runtime_error("nv mesh: not SPIR-V");
    Mod m;
    memcpy(m.hdr, spirv, sizeof m.hdr);
    bool in_func = false;
    for (size_t at = 5; at < n;) {
        uint32_t len = spirv[at] >> 16, op = spirv[at] & 0xffff;
        if (!len || at + len > n) throw std::runtime_error("nv mesh: bad instruction length");
        if (op == OpFunction) in_func = true;
        m.sec[in_func ? S_FUNC : section(op)].push_back({op, std::vector<uint32_t>(spirv + at + 1, spirv + at + len)});
        at += len;
    }

    // the entry point
    uint32_t fn = 0, model = 0;
    std::vector<uint32_t> name_words;
    for (auto &e : m.sec[S_ENTRY]) {
        size_t used;
        std::string nm = str(e.w.data() + 2, e.w.size() - 2, &used);
        if ((e.w[0] == ExecutionModelTaskNV || e.w[0] == ExecutionModelMeshNV) && nm == entry) {
            fn = e.w[1]; model = e.w[0];
            name_words.assign(e.w.begin() + 2, e.w.begin() + 2 + used);
        }
    }
    if (!fn) return {};
    bool mesh = model == ExecutionModelMeshNV;
    m.sec[S_ENTRY].clear();
    if (m.hdr[1] < 0x00010400) m.hdr[1] = 0x00010400;

    // capability and extension
    bool have_ext_cap = false;
    for (auto it = m.sec[S_CAP].begin(); it != m.sec[S_CAP].end();) {
        if (it->w[0] == CapabilityMeshShadingNV || it->w[0] == CapabilityMeshShadingEXT) {
            if (have_ext_cap) { it = m.sec[S_CAP].erase(it); continue; }
            it->w[0] = CapabilityMeshShadingEXT; have_ext_cap = true;
        }
        ++it;
    }
    if (!have_ext_cap) m.sec[S_CAP].push_back({OpCapability, {CapabilityMeshShadingEXT}});
    for (auto it = m.sec[S_EXT].begin(); it != m.sec[S_EXT].end();) {
        std::string e = str(it->w.data(), it->w.size(), nullptr);
        if (e == "SPV_NV_mesh_shader" || e == "SPV_EXT_mesh_shader") it = m.sec[S_EXT].erase(it); else ++it;
    }
    m.sec[S_EXT].push_back({OpExtension, words("SPV_EXT_mesh_shader")});

    // execution modes: the entry point's, kept (NV's output modes have EXT's values)
    uint32_t max_v = 0, max_p = 0, per_prim = 3, threads = 1;
    for (auto it = m.sec[S_MODE].begin(); it != m.sec[S_MODE].end();) {
        if (it->w[0] != fn) { it = m.sec[S_MODE].erase(it); continue; }
        uint32_t mode = it->w[1];
        if (it->op == OpExecutionMode) {
            if (mode == ExecutionModeOutputVertices) max_v = it->w[2];
            else if (mode == ExecutionModeOutputPrimitivesNV) max_p = it->w[2];
            else if (mode == ExecutionModeOutputTrianglesNV) per_prim = 3;
            else if (mode == ExecutionModeOutputLinesNV) per_prim = 2;
            else if (mode == ExecutionModeOutputPoints) per_prim = 1;
            else if (mode == ExecutionModeLocalSize) threads = it->w[2] * it->w[3] * it->w[4];
        }
        ++it;
    }

    // built-ins and the task payload
    uint32_t task_count = 0, prim_count = 0, prim_idx = 0, wgid = 0, lidx = 0;
    std::set<uint32_t> payload_types;
    std::map<uint32_t, uint32_t> cut;   // output block struct -> members kept
    for (auto &d : m.sec[S_ANNOT]) {
        if (d.op == OpDecorate && d.w[1] == DecorationBuiltIn) {
            uint32_t b = d.w[2], v = d.w[0];
            if (b == BuiltInTaskCountNV) task_count = v;
            else if (b == BuiltInPrimitiveCountNV) prim_count = v;
            else if (b == BuiltInPrimitiveIndicesNV) prim_idx = v;
            else if (b == BuiltInWorkgroupId) wgid = v;
            else if (b == BuiltInLocalInvocationIndex) lidx = v;
            else if (b == BuiltInMeshViewCountNV || b == BuiltInMeshViewIndicesNV || nv_only(b))
                throw std::runtime_error("nv mesh: multi-view built-in " + std::to_string(b) + " (no EXT form)");
            else if (b == BuiltInWorkgroupSize) {
                const Ins *k = m.def(v);
                if (k && k->op == OpSpecConstantComposite) threads = 1;   // a size given at pipeline creation: each thread
            }                                                            // copies as if alone (same values, more stores)
        } else if (d.op == OpMemberDecorate && d.w[2] == DecorationPerTaskNV) payload_types.insert(d.w[0]);
        else if (d.op == OpMemberDecorate && d.w[2] == DecorationBuiltIn && nv_only(d.w[3])) {
            auto c = cut.find(d.w[0]);
            if (c == cut.end() || d.w[1] < c->second) cut[d.w[0]] = d.w[1];
        }
    }
    if (!threads) threads = 1;
    // a cut member must be the last ones, all NVIDIA's
    for (auto &d : m.sec[S_ANNOT])
        if (d.op == OpMemberDecorate && d.w[2] == DecorationBuiltIn) {
            auto c = cut.find(d.w[0]);
            if (c != cut.end() && d.w[1] >= c->second && !nv_only(d.w[3]))
                throw std::runtime_error("nv mesh: an output block with built-ins after NVIDIA's multi-view ones");
        }

    // payload variables (Input in a mesh shader, Output in a task shader)
    uint32_t payload = 0;
    for (auto &i : m.sec[S_GLOBAL])
        if (i.op == OpVariable && (i.w[2] == StorageClassInput || i.w[2] == StorageClassOutput) &&
            payload_types.count(m.pointee(i.w[0]))) {
            if (payload) throw std::runtime_error("nv mesh: more than one task block");
            payload = i.w[1];
        }

    // variables whose storage class changes: chains on them get pointer types of the new class
    std::map<uint32_t, uint32_t> moved;   // pointer id -> storage class
    auto move = [&](uint32_t v, uint32_t sc) {
        if (!v) return;
        Ins *i = m.def_mut(v);
        if (!i || i->op != OpVariable) throw std::runtime_error("nv mesh: built-in is no variable");
        uint32_t p = m.ptr(sc, m.pointee(i->w[0]));   // (may add a type: the variable moves after it)
        auto &g = m.sec[S_GLOBAL];
        for (size_t k = 0; k < g.size(); k++)
            if (g[k].op == OpVariable && g[k].w[1] == v) {
                Ins var = g[k];
                var.w[0] = p; var.w[2] = sc;
                g.erase(g.begin() + k);
                g.push_back(var);
                break;
            }
        moved[v] = sc;
    };
    move(task_count, StorageClassWorkgroup);
    move(prim_count, StorageClassWorkgroup);
    move(prim_idx, StorageClassWorkgroup);
    move(payload, StorageClassTaskPayloadWorkgroupEXT);

    // decorations: NVIDIA's built-ins that became plain variables, the payload's block and member layout, multi-view
    std::set<uint32_t> plain = {task_count, prim_count, prim_idx};
    for (auto it = m.sec[S_ANNOT].begin(); it != m.sec[S_ANNOT].end();) {
        const Ins &d = *it;
        bool drop = false;
        if (d.op == OpDecorate && plain.count(d.w[0]) && d.w[0]) drop = d.w[1] == DecorationBuiltIn;
        else if (d.op == OpDecorate && payload_types.count(d.w[0])) drop = d.w[1] == DecorationBlock;
        else if (d.op == OpMemberDecorate && payload_types.count(d.w[0])) drop = d.w[2] == DecorationPerTaskNV || d.w[2] == DecorationOffset;
        else if (d.op == OpMemberDecorate) {
            auto c = cut.find(d.w[0]);
            drop = d.w[2] == DecorationPerViewNV || (c != cut.end() && d.w[1] >= c->second);
        }
        it = drop ? m.sec[S_ANNOT].erase(it) : it + 1;
    }
    for (auto it = m.sec[S_DEBUG].begin(); it != m.sec[S_DEBUG].end();) {
        bool drop = (it->op == OpName && plain.count(it->w[0]) && it->w[0]);
        if (it->op == OpMemberName) { auto c = cut.find(it->w[0]); drop = c != cut.end() && it->w[1] >= c->second; }
        it = drop ? m.sec[S_DEBUG].erase(it) : it + 1;
    }
    for (auto &c : cut) {
        Ins *s = m.def_mut(c.first);
        if (s && s->op == OpTypeStruct && s->w.size() > c.second + 1) s->w.resize(c.second + 1);
    }

    // the function bodies: packed index writes expanded; the workgroup id of the first stage read from a variable that
    // holds the shifted one; chains on moved variables retyped; cut members never reached
    for (auto &i : m.sec[S_FUNC])   // packed writes only: the flat array (rounded up to whole words) is made here
        if (i.op == OpWritePackedPrimitiveIndices4x8NV && !prim_idx) {
            uint32_t len = m.konst((max_p * per_prim + 3) & ~3u);
            prim_idx = m.var(StorageClassWorkgroup, m.type(OpTypeArray, {m.uint_t(), len}, true));
            moved[prim_idx] = StorageClassWorkgroup;
            break;
        }
    uint32_t wg_shifted = 0;
    if (first && wgid) {
        wg_shifted = m.var(StorageClassPrivate, m.vec_t(3));
        moved[wg_shifted] = StorageClassPrivate;
    }
    std::map<uint32_t, uint32_t> ptr_type;   // pointer results in functions -> their type
    for (auto &i : m.sec[S_GLOBAL]) if (i.op == OpVariable) ptr_type[i.w[1]] = i.w[0];
    std::vector<Ins> body;
    body.reserve(m.sec[S_FUNC].size());
    for (auto &in : m.sec[S_FUNC]) {
        Ins i = in;
        if (wg_shifted) {   // reads of the workgroup id
            if ((i.op == OpLoad || is_chain(i.op) || i.op == OpCopyObject) && i.w.size() > 2 && i.w[2] == wgid) i.w[2] = wg_shifted;
            else if (i.op == OpCopyMemory && i.w[1] == wgid) i.w[1] = wg_shifted;
        }
        if (i.op == OpWritePackedPrimitiveIndices4x8NV) {
            if (!prim_idx) throw std::runtime_error("nv mesh: packed index write without the index array");
            uint32_t u = m.uint_t(), p = m.ptr(StorageClassWorkgroup, u);
            for (uint32_t b = 0; b < 4; b++) {
                uint32_t v = m.id(), k = m.id(), a = m.id();
                body.push_back({OpBitFieldUExtract, {u, v, i.w[1], m.konst(8 * b), m.konst(8)}});
                body.push_back({OpIAdd, {u, k, i.w[0], m.konst(b)}});
                body.push_back({OpAccessChain, {p, a, prim_idx, k}});
                body.push_back({OpStore, {a, v}});
            }
            continue;
        }
        if (i.op == OpVariable || i.op == OpFunctionParameter) ptr_type[i.w[1]] = i.w[0];
        if (is_chain(i.op) || i.op == OpCopyObject) {
            uint32_t base = i.w[2];
            auto mv = moved.find(base);
            if (mv != moved.end()) {
                i.w[0] = m.ptr(mv->second, m.pointee(i.w[0]));
                moved[i.w[1]] = mv->second;
            }
            ptr_type[i.w[1]] = i.w[0];
            // a cut member reached: refused
            if (is_chain(i.op) && !cut.empty() && ptr_type.count(base)) {
                uint32_t t = m.pointee(ptr_type[base]);
                for (size_t k = i.op == OpPtrAccessChain ? 4 : 3; k < i.w.size(); k++) {
                    const Ins *ti = m.def(t);
                    if (!ti) break;
                    if (ti->op == OpTypeStruct) {
                        const Ins *ki = m.def(i.w[k]);
                        if (!ki || ki->op != OpConstant) break;
                        uint32_t member = ki->w[2];
                        auto c = cut.find(t);
                        if (c != cut.end() && member >= c->second) throw std::runtime_error("nv mesh: a multi-view output is written");
                        if (member + 1 >= ti->w.size()) break;
                        t = ti->w[member + 1];
                    } else if (ti->op == OpTypeArray || ti->op == OpTypeRuntimeArray) t = ti->w[1];
                    else break;
                }
            }
        } else if (i.op == OpFunctionCall) {
            for (size_t k = 3; k < i.w.size(); k++)
                if (moved.count(i.w[k])) throw std::runtime_error("nv mesh: a mesh built-in passed to a function");
        } else if (i.op == OpPhi || i.op == OpSelect) {
            for (size_t k = 2; k < i.w.size(); k++)
                if (moved.count(i.w[k])) throw std::runtime_error("nv mesh: a mesh built-in pointer selected");
        }
        body.push_back(i);
    }
    m.sec[S_FUNC] = body;

    // the new entry function
    const Ins *fdef = nullptr;
    for (auto &i : m.sec[S_FUNC]) if (i.op == OpFunction && i.w[1] == fn) { fdef = &i; break; }
    if (!fdef) throw std::runtime_error("nv mesh: entry function not found");
    uint32_t void_t = fdef->w[0], fn_t = fdef->w[3];
    uint32_t u = m.uint_t(), b = m.bool_t();
    uint32_t c0 = m.konst(0), c1 = m.konst(1);
    if (!lidx && mesh) {
        lidx = m.var(StorageClassInput, u);
        m.decorate(lidx, {DecorationBuiltIn, BuiltInLocalInvocationIndex});
    }
    if (!wgid && first) {
        wgid = m.var(StorageClassInput, m.vec_t(3));
        m.decorate(wgid, {DecorationBuiltIn, BuiltInWorkgroupId});
    }
    uint32_t draw = 0;
    if (first) {   // idm_draw {count, first}: set 30, binding 0 (Metal: a buffer of its own)
        uint32_t st = m.type(OpTypeStruct, {u, u}, true);
        m.decorate(st, {DecorationBlock});
        m.sec[S_ANNOT].push_back({OpMemberDecorate, {st, 0, DecorationOffset, 0}});
        m.sec[S_ANNOT].push_back({OpMemberDecorate, {st, 1, DecorationOffset, 4}});
        draw = m.var(StorageClassStorageBuffer, st);
        m.decorate(draw, {DecorationNonWritable});
        m.decorate(draw, {DecorationDescriptorSet, 30});
        m.decorate(draw, {DecorationBinding, 0});
        m.name(st, "IdmDraw");
        m.name(draw, "idm_draw");
    }
    m.name(fn, "idm_nv_main");
    uint32_t entry_fn = m.id();
    Fn f{m, {}};
    f.put(OpFunction, {void_t, entry_fn, 0, fn_t});
    f.label();
    if (first) {
        uint32_t v3 = m.vec_t(3), psb = m.ptr(StorageClassStorageBuffer, u);
        uint32_t wg = f.op(OpLoad, v3, {wgid});
        uint32_t x = f.op(OpCompositeExtract, u, {wg, 0});
        uint32_t first_v = f.op(OpLoad, u, {f.op(OpAccessChain, psb, {draw, c1})});
        if (wg_shifted) f.put(OpStore, {wg_shifted, f.op(OpCompositeInsert, v3, {f.op(OpIAdd, u, {x, first_v}), wg, 0})});
        uint32_t count = f.op(OpLoad, u, {f.op(OpAccessChain, psb, {draw, c0})});
        uint32_t ok = f.op(OpULessThan, b, {x, count});
        uint32_t l_run = m.id(), l_skip = m.id(), l_merge = m.id();
        f.put(OpSelectionMerge, {l_merge, 0});
        f.put(OpBranchConditional, {ok, l_run, l_skip});
        f.put(OpLabel, {l_skip});
        if (mesh) f.put(OpReturn, {});
        else f.put(OpEmitMeshTasksEXT, {c0, c1, c1});
        f.put(OpLabel, {l_run});
        f.op(OpFunctionCall, void_t, {fn});
        f.put(OpBranch, {l_merge});
        f.put(OpLabel, {l_merge});
    } else f.op(OpFunctionCall, void_t, {fn});
    f.put(OpControlBarrier, {m.konst(ScopeWorkgroup), m.konst(ScopeWorkgroup),
                             m.konst(MemorySemanticsAcquireReleaseMask | MemorySemanticsWorkgroupMemoryMask)});
    if (!mesh) {
        uint32_t n_tasks = task_count ? f.op(OpLoad, u, {task_count}) : c0;
        std::vector<uint32_t> a = {n_tasks, c1, c1};
        if (payload) a.push_back(payload);
        f.put(OpEmitMeshTasksEXT, a);
    } else {
        uint32_t cmax_p = m.konst(max_p);
        uint32_t pc = prim_count ? f.op(OpLoad, u, {prim_count}) : c0;
        pc = f.op(OpSelect, u, {f.op(OpUGreaterThan, b, {pc, cmax_p}), cmax_p, pc});
        if (prim_idx && max_p) {
            // EXT's index vectors: output uvecN[max_p], each thread copying primitives lid, lid + threads, ...
            uint32_t vt = m.vec_t(per_prim);
            uint32_t arr = m.type(OpTypeArray, {vt, cmax_p}, true);
            uint32_t out = m.var(StorageClassOutput, arr);
            m.decorate(out, {DecorationBuiltIn, per_prim == 3 ? BuiltInPrimitiveTriangleIndicesEXT
                                              : per_prim == 2 ? BuiltInPrimitiveLineIndicesEXT : BuiltInPrimitivePointIndicesEXT});
            uint32_t pwg = m.ptr(StorageClassWorkgroup, u), pout = m.ptr(StorageClassOutput, vt);
            uint32_t li = f.op(OpLoad, u, {lidx});
            for (uint32_t k = 0; k * threads < max_p; k++) {
                uint32_t i = k ? f.op(OpIAdd, u, {li, m.konst(k * threads)}) : li;
                uint32_t in = f.op(OpULessThan, b, {i, pc});
                uint32_t l_copy = m.id(), l_next = m.id();
                f.put(OpSelectionMerge, {l_next, 0});
                f.put(OpBranchConditional, {in, l_copy, l_next});
                f.put(OpLabel, {l_copy});
                uint32_t base = per_prim == 1 ? i : f.op(OpIMul, u, {i, m.konst(per_prim)});
                std::vector<uint32_t> v;
                for (uint32_t j = 0; j < per_prim; j++) {
                    uint32_t s = j ? f.op(OpIAdd, u, {base, m.konst(j)}) : base;
                    v.push_back(f.op(OpLoad, u, {f.op(OpAccessChain, pwg, {prim_idx, s})}));
                }
                uint32_t val = per_prim == 1 ? v[0] : f.op(OpCompositeConstruct, vt, v);
                f.put(OpStore, {f.op(OpAccessChain, pout, {out, i}), val});
                f.put(OpBranch, {l_next});
                f.put(OpLabel, {l_next});
            }
        }
        f.put(OpSetMeshOutputsEXT, {m.konst(max_v), pc});
        f.put(OpReturn, {});
    }
    f.put(OpFunctionEnd, {});
    m.sec[S_FUNC].insert(m.sec[S_FUNC].end(), f.code.begin(), f.code.end());

    // the entry point: EXT's model, the new function, every global variable (SPIR-V 1.4)
    Ins ep{OpEntryPoint, {mesh ? (uint32_t)ExecutionModelMeshEXT : (uint32_t)ExecutionModelTaskEXT, entry_fn}};
    ep.w.insert(ep.w.end(), name_words.begin(), name_words.end());
    for (auto &i : m.sec[S_GLOBAL]) if (i.op == OpVariable && i.w[2] != StorageClassFunction) ep.w.push_back(i.w[1]);
    m.sec[S_ENTRY].push_back(ep);
    for (auto &i : m.sec[S_MODE]) i.w[0] = entry_fn;

    std::vector<uint32_t> outw(m.hdr, m.hdr + 5);
    for (int s = 0; s < S_N; s++)
        for (auto &i : m.sec[s]) {
            outw.push_back((uint32_t)(i.w.size() + 1) << 16 | i.op);
            outw.insert(outw.end(), i.w.begin(), i.w.end());
        }
    return outw;
}
