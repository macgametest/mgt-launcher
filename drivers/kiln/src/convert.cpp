// SPIR-V to Metal source with SPIRV-Cross, in the process: the conversion of the recomp's tools/shaders.py (MIT),
// done per pipeline stage at pipeline creation instead of once at build time.
//
// What is the same: Metal 3.0, tier-2 argument buffers, entry point s_<hash>, vertex y flipped, doubles as floats, a
// vertex at w = -inf turned into an all-NaN position (Apple's clipper does not drop those triangles), and the manifest
// read back from the Metal source (each argument buffer's members, 8 bytes per element, in declaration order).
// What is added: resources named by their SPIR-V id (idm<id>, whatever names the module carries), runtime arrays and
// arrays declared smaller than their binding sized from the pipeline layout, specialization constants given to Metal as function constant values, native texel buffers,
// stores past a storage buffer's bound range dropped (guard_writes).
#include "conv.h"
#include "spirv_msl.hpp"
#include <algorithm>
#include <cstdlib>
#include <cstring>
#include <map>
#include <atomic>
#include <regex>
#include <set>
#include <stdexcept>
#include <string>
#include <vector>

using namespace spirv_cross;

enum { ST_VERT, ST_FRAG, ST_COMP, ST_TASK, ST_MESH };   // RN_VERT, RN_FRAG, RN_COMP, IDM_TASK, IDM_MESH
std::vector<uint32_t> idm_nv_mesh_to_ext(const uint32_t *spirv, size_t n, const char *entry, bool first);   // nvmesh.cpp
std::vector<uint32_t> idm_per_vertex(const uint32_t *code, size_t words, const char *entry, uint32_t &n);   // pervtx.cpp
bool idm_per_vertex_msl(std::string &msl, uint32_t n);

static char *dup(const std::string &s) {
    char *p = (char *)malloc(s.size() + 1);
    memcpy(p, s.c_str(), s.size() + 1);
    return p;
}
static bool ident(char c) { return isalnum((unsigned char)c) || c == '_'; }

extern "C" void idm_convert_free(IdmConvOut *o) {
    free(o->msl); free(o->error); free(o->field);
    o->msl = o->error = nullptr; o->field = nullptr; o->nfield = 0;
}

// The fragment size built-ins (FragSizeEXT / FragmentSizeNV 5292, an ivec2; FragInvocationCountEXT /
// InvocationsPerPixelNV 5293, an int) have no Metal counterpart and SPIRV-Cross leaves them unconverted. Without a
// shading rate image or a fragment density map (the driver offers neither) Vulkan gives 1x1 and 1: each becomes a
// Private variable holding that, moved to the end of the globals with the types and constants it needs. Empty: none.
static std::vector<uint32_t> frag_size_one(const uint32_t *code, size_t words) {
    if (words < 5) return {};
    std::vector<std::vector<uint32_t>> ins;
    for (size_t i = 5; i < words;) {
        uint32_t n = code[i] >> 16;
        if (!n || i + n > words) return {};
        ins.emplace_back(code + i, code + i + n); i += n;
    }
    auto op = [](const std::vector<uint32_t> &i) { return i[0] & 0xffff; };
    std::map<uint32_t, uint32_t> fix;   // variable -> built-in
    for (auto &i : ins)
        if (op(i) == 71 && i.size() >= 4 && i[2] == 11 && (i[3] == 5292 || i[3] == 5293)) fix[i[1]] = i[3];
    if (fix.empty()) return {};
    uint32_t bound = code[3];
    std::map<uint32_t, std::vector<uint32_t>> def;   // result id -> its instruction (types)
    std::map<std::pair<uint32_t, uint32_t>, uint32_t> ptr;   // (storage class, pointee) -> pointer type
    for (auto &i : ins) {
        uint32_t o = op(i);
        if ((o == 21 || o == 23) && i.size() >= 2) def[i[1]] = i;   // OpTypeInt, OpTypeVector
        if (o == 32 && i.size() >= 4) { def[i[1]] = i; ptr[{i[2], i[3]}] = i[1]; }
    }
    std::vector<std::vector<uint32_t>> extra;   // new types and constants, then the variables
    auto pointer = [&](uint32_t pointee) {
        auto k = ptr.find({6u, pointee});
        if (k != ptr.end()) return k->second;
        uint32_t id = bound++;
        extra.push_back({4u << 16 | 32, id, 6, pointee});
        ptr[{6u, pointee}] = id;
        return id;
    };
    std::map<uint32_t, uint32_t> retype;   // an Input pointer type of a fixed variable's access chains -> Private
    std::vector<std::vector<uint32_t>> vars;
    for (auto &i : ins) {
        uint32_t o = op(i);
        if ((o == 65 || o == 66) && i.size() >= 4 && fix.count(i[3])) {   // OpAccessChain / OpInBoundsAccessChain
            auto t = def.find(i[1]);
            if (t != def.end() && t->second[2] == 1) retype[i[1]] = pointer(t->second[3]);
        }
    }
    for (auto &i : ins) {
        if (op(i) != 59 || i.size() < 4 || !fix.count(i[2])) continue;   // OpVariable
        auto pt = def.find(i[1]);
        if (pt == def.end()) return {};
        uint32_t t = pt->second[3], one;
        auto td = def.find(t);
        if (td == def.end()) return {};
        if (op(td->second) == 21) { one = bound++; extra.push_back({4u << 16 | 43, t, one, 1}); }   // OpConstant
        else {
            uint32_t c = td->second[2], n = td->second[3], k = bound++;
            extra.push_back({4u << 16 | 43, c, k, 1});
            std::vector<uint32_t> cc = {(3 + n) << 16 | 44, t, one = bound++};   // OpConstantComposite
            for (uint32_t j = 0; j < n; j++) cc.push_back(k);
            extra.push_back(cc);
        }
        vars.push_back({5u << 16 | 59, pointer(t), i[2], 6, one});
    }
    bool interface_private = code[1] >= 0x00010400;   // SPIR-V 1.4 lists every global the entry uses
    std::vector<uint32_t> out(code, code + 5);
    bool placed = false;
    for (auto &i : ins) {
        uint32_t o = op(i);
        if (o == 17 && i.size() >= 2 && (i[1] == 5291)) continue;               // OpCapability ShadingRateNV / FragmentDensityEXT
        if ((o == 71 || o == 72) && i.size() >= 2 && fix.count(i[1])) continue;  // its decorations
        if (o == 59 && i.size() >= 3 && fix.count(i[2])) continue;               // moved below
        if (o == 54 && !placed) {                                                // the first function: the globals end
            for (auto &e : extra) out.insert(out.end(), e.begin(), e.end());
            for (auto &v : vars) out.insert(out.end(), v.begin(), v.end());
            placed = true;
        }
        std::vector<uint32_t> w = i;
        if (o == 15 && !interface_private) {   // OpEntryPoint: the interface after the name
            size_t k = 3;
            while (k < w.size() && (w[k] >> 24) != 0 && (w[k] & 0xff) && (w[k] >> 8 & 0xff) && (w[k] >> 16 & 0xff)) k++;
            k++;
            std::vector<uint32_t> nw(w.begin(), w.begin() + std::min(k, w.size()));
            for (size_t j = k; j < w.size(); j++) if (!fix.count(w[j])) nw.push_back(w[j]);
            nw[0] = (uint32_t)nw.size() << 16 | 15;
            w = nw;
        }
        if ((o == 65 || o == 66) && w.size() >= 4 && fix.count(w[3]) && retype.count(w[1])) w[1] = retype[w[1]];
        out.insert(out.end(), w.begin(), w.end());
    }
    if (!placed) return {};
    out[3] = bound;
    return out;
}

// Writes past a storage buffer's bound range. Windows drivers drop a store whose index is past the range the
// descriptor binds (robust buffer access, the GPU's own bounds); Metal writes it, into whatever follows the range in
// memory. Wolfenstein: Youngblood's skinning shaders run one thread more than they have triangles; its vertices land in
// the next mesh's output, and the ray tracing builds get vertices far outside the scene (the slowdown after a level
// change). Each store (plain or atomic) into the runtime array of a lone storage buffer becomes "if (index < the
// array's length)": OpArrayLength, which SPIRV-Cross reads from spvBufferSizeConstants, filled by the driver with each
// buffer's bound range (cmd.m). A dropped store adds 1 to idm_drop, a counter the driver gives each shader in the same
// argument buffer (cmd.m logs the counts). Left as they are (counted): stores in a loop header or continue block and
// atomics that return a value; not seen: stores through arrays of buffers, function parameters or other pointers.
// Empty: nothing to guard.
struct Guard { uint32_t guarded = 0, left = 0; };
static std::vector<uint32_t> guard_writes(const uint32_t *code, size_t words, Guard &g) {
    if (words < 5) return {};
    std::vector<std::vector<uint32_t>> ins;
    for (size_t i = 5; i < words;) {
        uint32_t n = code[i] >> 16;
        if (!n || i + n > words) return {};
        ins.emplace_back(code + i, code + i + n); i += n;
    }
    auto op = [](const std::vector<uint32_t> &i) { return i[0] & 0xffff; };
    std::map<uint32_t, std::vector<uint32_t>> type, chain;   // types; access chains (by result id)
    std::map<uint32_t, uint32_t> konst, rtype, vclass, vtype, vset;   // constants; result types; variables: class, type, set
    std::map<uint32_t, bool> blockdec;                       // struct -> Block (true) or BufferBlock (false)
    std::map<uint32_t, int> conts;                           // continue targets
    bool in_fn = false;
    for (auto &i : ins) {
        uint32_t o = op(i);
        if (o == 54) in_fn = true;
        if (o == 56) in_fn = false;
        if (o >= 19 && o <= 39 && i.size() >= 2) { type[i[1]] = i; continue; }
        if (o == 43 && i.size() >= 4) konst[i[2]] = i[3];
        if (o == 71 && i.size() >= 3 && (i[2] == 2 || i[2] == 3)) blockdec[i[1]] = i[2] == 2;
        if (o == 71 && i.size() >= 4 && i[2] == 34) vset[i[1]] = i[3];
        if (o == 59 && i.size() >= 4) { vclass[i[2]] = i[3]; vtype[i[2]] = i[1]; }
        if ((o == 65 || o == 66) && i.size() >= 4) chain[i[2]] = i;
        if (o == 246 && i.size() >= 3) conts[i[2]] = 1;
        if ((in_fn || o == 43) && i.size() >= 3 && type.count(i[1]) && !rtype.count(i[2])) rtype[i[2]] = i[1];
    }
    // a pointer into the runtime array of a lone storage buffer: its variable, the array's member, the element index
    auto target = [&](uint32_t ptr, uint32_t &var, uint32_t &member, uint32_t &index) {
        std::vector<uint32_t> idx;
        uint32_t p = ptr;
        for (int depth = 0; depth < 8; depth++) {
            auto c = chain.find(p);
            if (c == chain.end()) break;
            idx.insert(idx.begin(), c->second.begin() + 4, c->second.end());
            p = c->second[3];
        }
        auto vc = vclass.find(p);
        if (vc == vclass.end() || idx.size() < 2) return false;
        auto pt = type.find(vtype[p]);
        if (pt == type.end() || pt->second.size() < 4) return false;
        uint32_t s = pt->second[3];
        auto st = type.find(s);
        if (st == type.end() || op(st->second) != 30) return false;   // OpTypeStruct (an array of buffers: not here)
        auto bd = blockdec.find(s);
        if (bd == blockdec.end() || !((vc->second == 12 && bd->second) || (vc->second == 2 && !bd->second))) return false;
        auto m = konst.find(idx[0]);
        if (m == konst.end() || 2 + (size_t)m->second >= st->second.size()) return false;
        auto at = type.find(st->second[2 + m->second]);
        if (at == type.end() || op(at->second) != 29) return false;   // OpTypeRuntimeArray
        auto it = rtype.find(idx[1]);
        if (it == rtype.end()) return false;
        auto t = type.find(it->second);
        if (t == type.end() || op(t->second) != 21 || t->second[2] != 32) return false;   // a 32-bit index
        auto vs = vset.find(p);
        if (vs == vset.end() || vs->second >= 8) return false;   // in an argument buffer
        var = p; member = m->second; index = idx[1];
        return true;
    };
    // the stores to guard: the counter goes in the first one's set, in its storage class
    uint32_t cls = 0, dset = 0;
    {
        std::map<uint32_t, int> skip;   // blocks with a loop merge, continue targets
        uint32_t label = 0;
        for (auto &i : ins) {
            uint32_t o = op(i);
            if (o == 248) label = i[1];
            if (o == 246) skip[label] = 1;
        }
        for (auto &c : conts) skip[c.first] = 1;
        label = 0;
        for (auto &i : ins) {
            uint32_t o = op(i), var, member, index;
            if (o == 248) label = i[1];
            if ((o == 62 || o == 228) && i.size() >= 3 && target(i[1], var, member, index)) {
                if (skip.count(label)) { g.left++; continue; }
                if (!cls) { cls = vclass[var]; dset = vset[var]; }
            } else if (o >= 229 && o <= 242 && i.size() >= 4 && target(i[3], var, member, index)) g.left++;
        }
        if (!cls) return {};
        conts = skip;   // (from here: the blocks not to split)
    }
    uint32_t bound = code[3];
    std::vector<std::vector<uint32_t>> extra, names, decs;
    auto find_type = [&](uint32_t o, uint32_t a, uint32_t b) -> uint32_t {   // an existing type: opcode, words 2 and 3
        for (auto &t : type)
            if (op(t.second) == o && (o == 20 || (t.second.size() >= 4 && t.second[2] == a && t.second[3] == b))) return t.first;
        return 0;
    };
    uint32_t U = find_type(21, 32, 0), B = find_type(20, 0, 0);
    if (!U) { U = bound++; extra.push_back({4u << 16 | 21, U, 32, 0}); }
    if (!B) { B = bound++; extra.push_back({2u << 16 | 20, B}); }
    uint32_t c0 = bound++, c1 = bound++;
    extra.push_back({4u << 16 | 43, U, c0, 0});
    extra.push_back({4u << 16 | 43, U, c1, 1});
    // the counter: {dropped stores, a bit per store that dropped one (store k: bit k % 32, the constant in the source)}
    uint32_t cbit[32];
    for (int k = 0; k < 32; k++) { cbit[k] = bound++; extra.push_back({4u << 16 | 43, U, cbit[k], 1u << k}); }
    uint32_t site = 0;
    uint32_t D = bound++, PD = bound++, DV = bound++, PU = find_type(32, cls, U);
    extra.push_back({4u << 16 | 30, D, U, U});
    extra.push_back({4u << 16 | 32, PD, cls, D});
    if (!PU) { PU = bound++; extra.push_back({4u << 16 | 32, PU, cls, U}); }
    extra.push_back({4u << 16 | 59, PD, DV, cls});
    auto name = [&](uint32_t id, const char *s) {
        size_t n = strlen(s) / 4 + 1;
        std::vector<uint32_t> w(2 + n, 0);
        w[0] = (uint32_t)(2 + n) << 16 | 5; w[1] = id;
        memcpy(&w[2], s, strlen(s));
        names.push_back(w);
    };
    name(D, "idm_drop_t"); name(DV, "idm_drop");
    decs.push_back({3u << 16 | 71, D, cls == 12 ? 2u : 3u});    // Block / BufferBlock
    decs.push_back({5u << 16 | 72, D, 0, 35, 0});                // member 0 at offset 0
    decs.push_back({5u << 16 | 72, D, 1, 35, 4});                // member 1 at offset 4
    decs.push_back({4u << 16 | 71, DV, 34, dset});               // DescriptorSet
    decs.push_back({4u << 16 | 71, DV, 33, 0xffff});             // Binding: none of the layout's
    bool interface_all = code[1] >= 0x00010400;                  // SPIR-V 1.4 lists every global the entry uses
    std::vector<uint32_t> out(code, code + 5);
    auto put = [&](const std::vector<uint32_t> &w) { out.insert(out.end(), w.begin(), w.end()); };
    bool named = false, decorated = false, placed = false;
    std::vector<std::vector<uint32_t>> fn;   // the current function, written when it ends (OpPhi parents fixed)
    std::map<uint32_t, uint32_t> last;       // a split block's label -> the label of its last part
    uint32_t label = 0;
    for (auto &i : ins) {
        uint32_t o = op(i);
        bool annotation = o == 71 || o == 72 || o == 73 || o == 74 || o == 75 || o == 332 || o == 5632 || o == 5633;
        if (!named && (annotation || (o >= 19 && o <= 52) || o == 54)) { for (auto &w : names) put(w); named = true; }
        if (!decorated && ((o >= 19 && o <= 52) || o == 59 || o == 54)) { for (auto &w : decs) put(w); decorated = true; }
        if (o == 54 && !placed) { for (auto &w : extra) put(w); placed = true; }
        if (o == 15 && interface_all) {   // OpEntryPoint: the counter added to the interface
            std::vector<uint32_t> w = i; w.push_back(DV); w[0] = (uint32_t)w.size() << 16 | 15; put(w); continue;
        }
        if (!placed) { put(i); continue; }
        if (o == 248) label = i[1];
        uint32_t var, member, index;
        if ((o == 62 || o == 228) && i.size() >= 3 && !conts.count(label) && target(i[1], var, member, index)) {
            uint32_t len = bound++, ok = bound++, T = bound++, F = bound++, M = bound++, ac = bound++, add = bound++, ac2 = bound++, orr = bound++;
            fn.push_back({5u << 16 | 68, U, len, var, member});       // OpArrayLength
            fn.push_back({5u << 16 | 176, B, ok, index, len});        // OpULessThan
            fn.push_back({3u << 16 | 247, M, 0});                     // OpSelectionMerge
            fn.push_back({4u << 16 | 250, ok, T, F});                 // OpBranchConditional
            fn.push_back({2u << 16 | 248, T}); fn.push_back(i); fn.push_back({2u << 16 | 249, M});
            fn.push_back({2u << 16 | 248, F});
            fn.push_back({5u << 16 | 65, PU, ac, DV, c0});            // &idm_drop.n
            fn.push_back({7u << 16 | 234, U, add, ac, c1, c0, c1});   // OpAtomicIAdd, device scope, relaxed, 1
            fn.push_back({5u << 16 | 65, PU, ac2, DV, c1});           // &idm_drop.stores
            fn.push_back({7u << 16 | 241, U, orr, ac2, c1, c0, cbit[site++ % 32]});   // OpAtomicOr: this store's bit
            fn.push_back({2u << 16 | 249, M});
            fn.push_back({2u << 16 | 248, M});
            uint32_t first = label;
            for (auto &l : last) if (l.second == label) first = l.first;
            last[first] = M; label = M;
            g.guarded++;
            continue;
        }
        fn.push_back(i);
        if (o == 56) {   // OpFunctionEnd: a branch from a split block now comes from its last part
            for (auto &w : fn) {
                if ((w[0] & 0xffff) == 245)
                    for (size_t k = 4; k < w.size(); k += 2) { auto l = last.find(w[k]); if (l != last.end()) w[k] = l->second; }
                put(w);
            }
            fn.clear(); last.clear();
        }
    }
    if (!placed || !named || !decorated || !g.guarded) return {};
    out[3] = bound;
    return out;
}
// Ray queries' instance custom index and hit group offset share an instance's one Metal user id (rn_rt.m's instance
// conversion: the index in bits 0-23, the offset's low 8 bits in 24-31). SPIRV-Cross reads the user id for the custom
// index and has nothing for the offset (it stops: "BindingTableRecordOffset is not supported in MSL"). Each reading
// becomes the custom index one into a new id, then & 0xffffff (the index) or >> 24 (the offset) into the old one.
// Empty: neither read.
static std::vector<uint32_t> rq_instance_fields(const uint32_t *code, size_t words, uint32_t &n) {
    n = 0;
    if (words < 5) return {};
    std::vector<std::vector<uint32_t>> ins;
    bool any = false;
    for (size_t i = 5; i < words;) {
        uint32_t c = code[i] >> 16, o = code[i] & 0xffff;
        if (!c || i + c > words) return {};
        if ((o == 6019 || o == 6021) && c == 5) any = true;
        ins.emplace_back(code + i, code + i + c); i += c;
    }
    if (!any) return {};
    uint32_t bound = code[3];
    std::map<uint32_t, std::pair<uint32_t, uint32_t>> k;   // integer type -> its constants 24 and 0xffffff
    std::vector<std::vector<uint32_t>> konst;
    for (auto &i : ins) {
        uint32_t o = i[0] & 0xffff;
        if ((o == 6019 || o == 6021) && i.size() == 5 && !k.count(i[1])) {
            uint32_t a = bound++, b = bound++;
            konst.push_back({4u << 16 | 43, i[1], a, 24u}); konst.push_back({4u << 16 | 43, i[1], b, 0xffffffu});
            k[i[1]] = {a, b};
        }
    }
    std::vector<uint32_t> out(code, code + 5);
    bool placed = false;
    for (auto &i : ins) {
        uint32_t o = i[0] & 0xffff;
        if (o == 54 && !placed) { for (auto &w : konst) out.insert(out.end(), w.begin(), w.end()); placed = true; }   // before the first OpFunction
        if ((o == 6019 || o == 6021) && i.size() == 5) {
            uint32_t t = bound++, type = i[1], res = i[2];
            std::vector<uint32_t> get = {5u << 16 | 6019, type, t, i[3], i[4]};
            std::vector<uint32_t> cut = o == 6021 ? std::vector<uint32_t>{5u << 16 | 194, type, res, t, k[type].first}    // OpShiftRightLogical
                                                  : std::vector<uint32_t>{5u << 16 | 199, type, res, t, k[type].second};  // OpBitwiseAnd
            out.insert(out.end(), get.begin(), get.end()); out.insert(out.end(), cut.begin(), cut.end());
            n++;
            continue;
        }
        out.insert(out.end(), i.begin(), i.end());
    }
    if (!placed) return {};
    out[3] = bound;
    return out;
}
// 64-bit compare-exchange in GPU memory (Indiana Jones and the Great Circle's ray generation shader: a hash table
// insert, "the key into an empty slot"). Metal has no 64-bit compare-exchange (only min and max without a result,
// tested), and SPIRV-Cross refuses every 64-bit atomic. Done here on the two 32-bit
// halves: the high half claimed first, then the low half; a low half that does not match puts the high half back.
// Exact without a race; two threads racing for one slot can see the other's half-written value (for a hash table:
// a key stored twice at worst). Other 64-bit atomics still fail as before.
static const char CAS64[] = R"(static inline ulong spvCas64(device ulong* p, ulong cmp, ulong val)
{
    device metal::atomic_uint* w = (device metal::atomic_uint*)p;   // [0] low half, [1] high half (little-endian)
    uint clo = uint(cmp), chi = uint(cmp >> 32), vlo = uint(val), vhi = uint(val >> 32);
    uint ohi = chi;
    if (chi != vhi) {
        while (!metal::atomic_compare_exchange_weak_explicit(&w[1], &ohi, vhi, metal::memory_order_relaxed, metal::memory_order_relaxed))
            if (ohi != chi) return ulong(ohi) << 32 | metal::atomic_load_explicit(&w[0], metal::memory_order_relaxed);
    } else {
        ohi = metal::atomic_load_explicit(&w[1], metal::memory_order_relaxed);
        if (ohi != chi) return ulong(ohi) << 32 | metal::atomic_load_explicit(&w[0], metal::memory_order_relaxed);
    }
    uint olo = clo;
    while (!metal::atomic_compare_exchange_weak_explicit(&w[0], &olo, vlo, metal::memory_order_relaxed, metal::memory_order_relaxed))
        if (olo != clo) {
            if (chi != vhi) metal::atomic_store_explicit(&w[1], chi, metal::memory_order_relaxed);
            return ulong(chi) << 32 | olo;
        }
    return cmp;
})";
// an atomic on one component of a vector in GPU memory: SPIRV-Cross writes (device atomic_uint*)&v.x, Metal refuses
// the address of a vector element ("address of vector element requested"; Great Circle's ray generation shader):
// written as the vector's address plus the component, ((device atomic_uint*)&v + 0)
static void vector_atomics(std::string &msl, uint32_t &n) {
    static const char *const heads[] = {"(device atomic_uint*)&", "(device atomic_int*)&", "(device atomic_float*)&",
                                        "(volatile device atomic_uint*)&", "(volatile device atomic_int*)&"};
    for (const char *h : heads) {
        size_t hl = strlen(h);
        for (size_t at = msl.find(h); at != std::string::npos; at = msl.find(h, at + 1)) {
            size_t b = at + hl, e = b; int depth = 0;   // the operand: to the comma or bracket closing its level
            for (; e < msl.size(); e++) {
                char ch = msl[e];
                if (ch == '(' || ch == '[') depth++;
                else if (ch == ')' || ch == ']') { if (!depth) break; depth--; }
                else if (ch == ',' && !depth) break;
            }
            if (e - b < 3 || msl[e - 2] != '.' || !strchr("xyzw", msl[e - 1])) continue;
            int comp = msl[e - 1] == 'w' ? 3 : msl[e - 1] - 'x';
            std::string base = msl.substr(b, e - 2 - b), cast(h, hl - 1);
            std::string r = "(" + cast + "&" + base + " + " + std::to_string(comp) + ")";
            msl.replace(at, e - at, r);
            n++;
        }
    }
}
class KilnMSL : public CompilerMSL {
public:
    using CompilerMSL::CompilerMSL;
    uint32_t n_cas64 = 0;
protected:
    void emit_instruction(const Instruction &instr) override {
        if (static_cast<spv::Op>(instr.op) == spv::OpAtomicCompareExchange) {
            const uint32_t *ops = stream(instr);
            const SPIRType &t = get<SPIRType>(ops[0]);
            const SPIRType &pt = expression_type(ops[2]);
            if (t.width == 64 && (pt.storage == spv::StorageClassPhysicalStorageBuffer || pt.storage == spv::StorageClassStorageBuffer)) {
                // operands: result type, id, pointer, scope, semantics (equal, unequal), value, comparator
                std::string e = "spvCas64((device ulong*)" + to_enclosed_pointer_expression(ops[2]) + ", " + to_unpacked_expression(ops[7]) + ", " +
                                to_unpacked_expression(ops[6]) + ")";
                emit_op(ops[0], ops[1], e, false);
                flush_all_atomic_capable_variables();
                n_cas64++;
                return;
            }
        }
        CompilerMSL::emit_instruction(instr);
    }
};
static bool guard_on() { const char *v = getenv("IDM_WRITE_GUARD"); return !(v && !strcmp(v, "0")); }

// A write to a picture the shader also reads (access::read_write) waits for the reads before it. Vulkan orders a pixel's
// read and its later write within one invocation; on Apple's GPUs the write can land before the read is served, and the
// read then returns what was written. SPIRV-Cross puts a texture fence before each read (a write, then a read), none
// before a write. DOOM: The Dark Ages takes the lit ground out from under water this way (read it, write black, keep
// what was read): black squares in the water. IDM_RW_FENCE=0 (debugging) leaves the fences out.
// ---- min/max samplers done in the shader ----
// After DOOM The Dark Ages Recomp (NightSightProductions, MIT, b5c24cc: rn_minmax_emulated in rn_pipeline.m): an Apple
// GPU before the M5 ignores a sampler's reduction mode and gives the weighted average, so a game's depth pyramid, built
// and read with min/max samplers, holds averages and its hidden-object test hides what is in view. Where the driver
// says so (idm_convert_minmax), every sample of a 2D float texture at an explicit level becomes idm_mm_sample, which
// takes the sampler's mode from the table of 32-bit values after its set's members (spvBufferSizeConstants, field 'z':
// the driver writes a sampler's mode into the sampler's slot there: 0 average, 1 min, 2 max, +4 when it filters between
// two levels) and, for min or max, reads the texels a linear filter would give a weight (four, two, or one at a texel's
// centre) and returns their smallest or largest (edges clamped; a sampler's own LOD range and its repeat modes are not followed). A function that takes a
// sampler takes its mode after it.
static std::atomic<int> mm_on{0};
static std::atomic<uint64_t> mm_sites{0}, mm_shaders{0};
static thread_local int mm_skip;
extern "C" void idm_convert_minmax(int on) { mm_on = on; }
extern "C" void idm_convert_minmax_skip(int skip) { mm_skip = skip; }
extern "C" void idm_convert_minmax_stats(uint64_t out[2]) { out[0] = mm_sites; out[1] = mm_shaders; }
static bool mm_active() { return mm_on.load() && !mm_skip; }
#include "minmax.inc"   // minmax_pass
static bool rw_fence_on() { const char *v = getenv("IDM_RW_FENCE"); return !(v && !strcmp(v, "0")); }
static void write_fences(std::string &msl) {
    static const std::string acc = "access::read_write>", wr = ".write(";
    std::set<std::string> rw;   // the names declared with that access: members of a set, parameters, arrays of them
    auto word = [](char c) { return isalnum((unsigned char)c) || c == '_'; };
    for (size_t q = msl.find(acc); q != std::string::npos; q = msl.find(acc, q + 1)) {
        size_t n = q + acc.size(), end = msl.find_first_of(";\n", n);
        if (n < msl.size() && msl[n] == ',') n = msl.find('>', n);   // array<texture2d<..., access::read_write>, 8> name
        while (n < end && n < msl.size() && !word(msl[n])) n++;
        size_t e = n;
        while (e < msl.size() && word(msl[e])) e++;
        if (n < end && e > n) rw.insert(msl.substr(n, e - n));
    }
    if (rw.empty()) return;
    std::string out;
    size_t from = 0;
    for (size_t q = msl.find(wr); q != std::string::npos; q = msl.find(wr, q + 1)) {
        size_t line = msl.rfind('\n', q) + 1, at = msl.find_first_not_of(" \t", line);
        if (line < from || at == std::string::npos || at >= q) continue;
        std::string img = msl.substr(at, q - at);              // the statement up to ".write(": the picture written
        if (img.find_first_of("=;{}") != std::string::npos) continue;
        size_t e = img.find('[') == std::string::npos ? img.size() : img.find('['), b = e;   // its name, without an index
        while (b && word(img[b - 1])) b--;
        if (!rw.count(img.substr(b, e - b))) continue;
        out.append(msl, from, line - from);
        out += msl.substr(line, at - line) + "idm_rw_fence(" + img + ");\n";
        from = line;
    }
    if (!from) return;
    out.append(msl, from, std::string::npos);
    static const std::string ns = "using namespace metal;\n";
    size_t u = out.find(ns);
    if (u == std::string::npos) return;
    out.insert(u + ns.size(), "\ntemplate <typename T> static inline void idm_rw_fence(T img) { img.fence(); }\n");
    msl.swap(out);
}

static int convert(const IdmConvIn *in, IdmConvOut *o, bool guard) {
    memset(o, 0, sizeof *o);
    o->push_index = o->draw_index = -1;
    for (int i = 0; i < 8; i++) o->set_index[i] = -1;
    char fn[32];
    snprintf(fn, sizeof fn, "s_%016llx", (unsigned long long)in->hash);
    try {
        // VK_NV_mesh_shader's stages: rewritten as VK_EXT_mesh_shader's first (nvmesh.cpp)
        std::vector<uint32_t> ext;
        if (in->stage == ST_TASK || in->stage == ST_MESH) ext = idm_nv_mesh_to_ext(in->spirv, in->words, in->entry, in->first);
        if (in->stage == ST_FRAG) { ext = frag_size_one(in->spirv, in->words); o->frag_size = !ext.empty(); }
        if (!ext.empty()) {
            o->nv = !o->frag_size;
            const char *dump = getenv("IDM_MSL_DUMP");   // the rewritten SPIR-V beside the Metal source (shader.m)
            if (dump && *dump) {
                char p[1024]; snprintf(p, sizeof p, "%s/%016llx-%s-%d-ext.spv", dump, (unsigned long long)in->hash, in->entry, in->stage);
                if (FILE *f = fopen(p, "wb")) { fwrite(ext.data(), 4, ext.size(), f); fclose(f); }
            }
        }
        if (in->stage == ST_FRAG) {   // the corners' values of a triangle (PerVertexKHR inputs): pervtx.cpp
            std::vector<uint32_t> pv = idm_per_vertex(ext.empty() ? in->spirv : ext.data(), ext.empty() ? in->words : ext.size(), in->entry, o->per_vertex);
            if (!pv.empty()) ext.swap(pv);
        }
        {   // ray queries' instance custom index and hit group offset (rq_instance_fields)
            uint32_t n;
            std::vector<uint32_t> rq = rq_instance_fields(ext.empty() ? in->spirv : ext.data(), ext.empty() ? in->words : ext.size(), n);
            if (!rq.empty()) { ext.swap(rq); o->rq_fields = n; }
        }
        // stores past a storage buffer's bound range dropped, as on Windows (guard_writes; not for ray tracing stages)
        if (guard && !in->rt) {
            Guard gw;
            std::vector<uint32_t> gs = guard_writes(ext.empty() ? in->spirv : ext.data(), ext.empty() ? in->words : ext.size(), gw);
            o->guarded = gw.guarded; o->guard_left = gw.left;
            if (!gs.empty()) {
                ext.swap(gs);
                const char *dump = getenv("IDM_MSL_DUMP");   // the guarded SPIR-V beside the Metal source (shader.m)
                if (dump && *dump) {
                    char p[1024]; snprintf(p, sizeof p, "%s/%016llx-%s-%d-guard.spv", dump, (unsigned long long)in->hash, in->entry, in->stage);
                    if (FILE *f = fopen(p, "wb")) { fwrite(ext.data(), 4, ext.size(), f); fclose(f); }
                }
            }
        }
        KilnMSL c(ext.empty() ? in->spirv : ext.data(), ext.empty() ? in->words : ext.size());
        for (auto cap : c.get_declared_capabilities())
            if (cap == spv::CapabilityInt64Atomics) { c.add_header_line(CAS64); break; }
        spv::ExecutionModel model = in->stage == ST_VERT ? spv::ExecutionModelVertex
                                  : in->stage == ST_FRAG ? spv::ExecutionModelFragment
                                  : in->stage == ST_TASK ? spv::ExecutionModelTaskEXT
                                  : in->stage == ST_MESH ? spv::ExecutionModelMeshEXT : spv::ExecutionModelGLCompute;
        c.set_entry_point(in->entry, model);
        c.rename_entry_point(in->entry, fn, model);
        c.set_entry_point(fn, model);

        CompilerMSL::Options mo = c.get_msl_options();
        mo.platform = CompilerMSL::Options::macOS;
        mo.set_msl_version(3, 0);
        mo.argument_buffers = true;
        mo.argument_buffers_tier = CompilerMSL::Options::ArgumentBuffersTier::Tier2;
        mo.texture_buffer_native = true;   // a buffer view is a buffer texture (icd.m)
        // the subgroup size a constant 32 (Apple GPUs' SIMD-group width, what Kiln answers): Metal refuses the
        // [[threads_per_simdgroup]] input in a vertex function (Indiana Jones and the Great Circle: 7 vertex shaders)
        mo.fixed_subgroup_size = 32;
        if (in->stage == ST_VERT) mo.draw_id_buffer_index = IDM_DRAW_INFO_INDEX;   // gl_DrawID: the draw's info (below)
        c.set_msl_options(mo);
        if (in->stage == ST_VERT || in->stage == ST_MESH) {
            CompilerGLSL::Options co = c.get_common_options();
            co.vertex.flip_vert_y = true;   // Vulkan clip space y points down, Metal's up
            c.set_common_options(co);
        }

        // the shader record of a ray tracing stage (rtconv.cpp): a buffer of its own, not in an argument buffer
        if (in->rt) c.add_discrete_descriptor_set(7);

        // specialization constants: the given values replace the defaults (the workgroup size is read from them);
        // Metal gets every one as a function constant value (a ray tracing stage: a plain constant, as several
        // modules share one source)
        for (auto &sc : c.get_specialization_constants()) {
            SPIRConstant &k = c.get_constant(sc.id);
            for (uint32_t i = 0; i < in->nspec; i++)
                if (in->spec[i].id == sc.constant_id) {
                    if (in->spec[i].size == 8) k.m.c[0].r[0].u64 = in->spec[i].value;
                    else k.m.c[0].r[0].u32 = (uint32_t)in->spec[i].value;
                }
            if (in->rt) { k.specialization = false; continue; }
            SPIRType::BaseType bt = c.get_type(k.constant_type).basetype;
            char t = bt == SPIRType::Boolean ? 'b' : bt == SPIRType::Int ? 'i' : bt == SPIRType::UInt ? 'u' : bt == SPIRType::Float ? 'f' : 0;
            if (t && o->nkonst < 64) { o->konst[o->nkonst].id = sc.constant_id; o->konst[o->nkonst].type = t; o->konst[o->nkonst].value = k.scalar(); o->nkonst++; }
        }

        // resources: named by id, (set, binding, kind) by id. An array is sized from the layout when the shader declares
        // it without a size or smaller than its binding: Windows drivers place descriptors by the layout, so element k
        // of the binding is what index k reads, whatever size the shader declares (Wolfenstein: Youngblood declares 8
        // of a binding's 6144 and indexes past them). SPIRV-Cross takes the layout's count for an argument buffer's
        // array when it is given a resource binding for it.
        ShaderResources res = c.get_shader_resources(c.get_active_interface_variables());
        struct Var { uint32_t set, binding; char kind; };
        std::map<uint32_t, Var> var;
        uint32_t big_id = 8192;   // above every automatic id: these arrays are their set's last members, in this order
        auto take = [&](const SmallVector<Resource> &v, char kind) {
            for (auto &r : v) {
                if (c.get_name(r.id) == "idm_draw" || c.get_name(r.id) == "idm_drop") continue;   // nvmesh.cpp's draw buffer,
                                                                                                    // guard_writes' counter: by name below
                if (!in->rt || c.get_name(r.id).compare(0, 3, "rt_")) c.set_name(r.id, "idm" + std::to_string((uint32_t)r.id));
                uint32_t set = c.get_decoration(r.id, spv::DecorationDescriptorSet);
                uint32_t binding = c.get_decoration(r.id, spv::DecorationBinding);
                var[(uint32_t)r.id] = {set, binding, kind};
                const SPIRType &t = c.get_type(r.type_id);
                if (t.array.size() == 1) {
                    uint32_t declared = t.array_size_literal.back() ? t.array.back() : c.get_constant(t.array.back()).scalar();
                    uint32_t count = 0;
                    for (uint32_t i = 0; i < in->nbind; i++)
                        if (in->bind[i].set == set && in->bind[i].binding == binding) count = in->bind[i].count;
                    if (count > declared) {
                        MSLResourceBinding b;
                        b.stage = model; b.desc_set = set; b.binding = binding; b.count = count;
                        b.msl_buffer = b.msl_texture = b.msl_sampler = big_id;
                        big_id += count;   // an array takes one id per element
                        c.add_msl_resource_binding(b);
                        if (declared) o->widened++;
                    }
                }
            }
        };
        take(res.uniform_buffers, 'b'); take(res.storage_buffers, 'b');
        take(res.sampled_images, 't'); take(res.separate_images, 't');
        take(res.separate_samplers, 's'); take(res.storage_images, 'w');
        take(res.acceleration_structures, 'b');
        for (auto &r : res.push_constant_buffers) c.set_name(r.id, "idm" + std::to_string((uint32_t)r.id));

        std::string msl = c.compile();
        if (o->per_vertex && !idm_per_vertex_msl(msl, o->per_vertex)) throw std::runtime_error("a corner value's input not found in the Metal source");
        uint32_t n_vec_atomics = 0;
        vector_atomics(msl, n_vec_atomics);
        if (rw_fence_on()) write_fences(msl);

        // OpArrayLength gives the entry point a buffer of sizes at index 25 as well (SPIRV-Cross's buffer_size_buffer_index)
        // even when every size comes from an argument buffer: unused, it goes (25 is also vertex buffer binding 5's index)
        {
            const std::string arg = ", constant uint* spvBufferSizeConstants [[buffer(";
            size_t q = msl.find(arg), e = q == std::string::npos ? q : msl.find("]]", q);
            bool used = false;
            for (size_t u = msl.find("spvBufferSizeConstants["); u != std::string::npos && !used; u = msl.find("spvBufferSizeConstants[", u + 1))
                used = !u || msl[u - 1] != '.';
            if (e != std::string::npos && !used) msl.erase(q, e + 2 - q);
        }
        // Metal has no doubles: the few shaders that use them run in float
        if (msl.find("double") != std::string::npos) {
            msl = std::regex_replace(msl, std::regex(R"(\bdouble([234]?)\b)"), "float$1");
            msl = std::regex_replace(msl, std::regex(R"(\b([0-9]+\.[0-9]*(?:e[+-]?[0-9]+)?)lf\b)"), "$1f");   // their literals (1.0lf)
        }
        // GLSL functions SPIRV-Cross writes out by name and MSL lacks: VK_AMD_gcn_shader's cube map face of a direction
        // (the face rules of a cube map lookup: the major axis, z before y before x on ties; face 0..5 = +x -x +y -y +z
        // -z, coordinates in 0..1) and its time, ARB_shader_clock's clock (Metal has no shader clock: 0). DOOM: The
        // Dark Ages uses the AMD ones with an AMD identity.
        {
            std::string add;
            bool face = msl.find("cubeFaceIndexAMD(") != std::string::npos, coord = msl.find("cubeFaceCoordAMD(") != std::string::npos;
            if (face || coord)
                add += "static inline uint idm_cube_face(float3 p) {\n"
                       "    float3 a = abs(p);\n"
                       "    if (a.z >= a.x && a.z >= a.y) return p.z < 0.0 ? 5u : 4u;\n"
                       "    if (a.y >= a.x) return p.y < 0.0 ? 3u : 2u;\n"
                       "    return p.x < 0.0 ? 1u : 0u;\n"
                       "}\n";
            if (face) add += "static inline float cubeFaceIndexAMD(float3 p) { return float(idm_cube_face(p)); }\n";
            if (coord)
                add += "static inline float2 cubeFaceCoordAMD(float3 p) {\n"
                       "    uint f = idm_cube_face(p); float3 a = abs(p); float2 sc; float ma;\n"
                       "    switch (f) {\n"
                       "    case 0u: sc = float2(-p.z, -p.y); ma = a.x; break;\n"
                       "    case 1u: sc = float2( p.z, -p.y); ma = a.x; break;\n"
                       "    case 2u: sc = float2( p.x,  p.z); ma = a.y; break;\n"
                       "    case 3u: sc = float2( p.x, -p.z); ma = a.y; break;\n"
                       "    case 4u: sc = float2( p.x, -p.y); ma = a.z; break;\n"
                       "    default: sc = float2(-p.x, -p.y); ma = a.z; break;\n"
                       "    }\n"
                       "    return 0.5 * (sc / max(ma, 1e-30) + 1.0);\n"
                       "}\n";
            if (msl.find("timeAMD(") != std::string::npos) add += "static inline ulong timeAMD() { return 0ul; }\n";
            if (msl.find("clock2x32ARB(") != std::string::npos) add += "static inline uint2 clock2x32ARB() { return uint2(0u); }\n";
            if (msl.find("clockARB(") != std::string::npos) add += "static inline ulong clockARB() { return 0ul; }\n";
            size_t at = msl.find("using namespace metal;\n");
            if (!add.empty() && at != std::string::npos) msl.insert(at + 23, "\n" + add);
        }
        if (in->stage == ST_VERT && msl.find("0xff800000u") != std::string::npos)
            msl = std::regex_replace(msl, std::regex(R"(gl_Position = float4\([^;]*as_type<float>\(0xff800000u /\* -inf \*/\)\);)"),
                                     "gl_Position = float4(as_type<float>(0x7fc00000u /* NaN: culls the primitive */));");

        if (mm_active() && !in->rt) {   // min/max samplers done in the shader (minmax_pass)
            o->minmax = minmax_pass(msl);
            if (o->minmax) { mm_sites += o->minmax; mm_shaders++; }
        }
        // the argument buffer structs: struct spvDescriptorSetBufferN { <type> idm<id>[Smplr] [[id(k)]]; ... };
        // Two members that are no resource: spvBufferSizeConstants (SPIRV-Cross's, for OpArrayLength: field 'z', its
        // binding the number of 8-byte slots before the table of buffer sizes the driver puts after them, one uint per
        // slot) and idm_drop (guard_writes' counter: field 'd')
        std::vector<IdmConvField> fields;
        std::map<uint32_t, uint32_t> idslot[8];   // a set's member [[id(N)]] -> its first slot (offset / 8)
        for (size_t at = msl.find("struct spvDescriptorSetBuffer"); at != std::string::npos;
             at = msl.find("struct spvDescriptorSetBuffer", at + 1)) {
            uint32_t s = (uint32_t)strtoul(msl.c_str() + at + 29, nullptr, 10);
            size_t open = msl.find("{\n", at), close = msl.find("\n};", at);
            if (open == std::string::npos || close == std::string::npos || s >= 8) continue;
            uint32_t off = 0;
            int table = -1;
            size_t p = open + 2;
            while (p < close) {
                size_t e = msl.find('\n', p);
                if (e == std::string::npos || e > close) e = close;
                std::string line = msl.substr(p, e - p);
                p = e + 1;
                size_t idp = line.find("[[id(");
                if (idp == std::string::npos) continue;
                idslot[s][(uint32_t)strtoul(line.c_str() + idp + 5, nullptr, 10)] = off / 8;
                if (line.find(" spvBufferSizeConstants [[") != std::string::npos) {
                    table = (int)fields.size();
                    fields.push_back({(uint8_t)s, (uint8_t)'z', 0, off, 1}); off += 8; continue;
                }
                if (line.find(" idm_drop [[") != std::string::npos) { fields.push_back({(uint8_t)s, (uint8_t)'d', 0, off, 1}); off += 8; continue; }
                // the member: idm<digits>, then Smplr (the sampler half of a combined image sampler), then [N]
                size_t m = std::string::npos;
                for (size_t q = line.find("idm"); q != std::string::npos; q = line.find("idm", q + 1))
                    if ((q == 0 || !ident(line[q - 1])) && isdigit((unsigned char)line[q + 3])) { m = q; break; }
                if (m == std::string::npos) { o->unparsed++; off += 8; continue; }
                char *end;
                uint32_t vid = (uint32_t)strtoul(line.c_str() + m + 3, &end, 10);
                bool smplr = !strncmp(end, "Smplr", 5);
                if (smplr) end += 5;
                while (*end == ' ') end++;
                uint32_t cnt = *end == '[' ? (uint32_t)strtoul(end + 1, nullptr, 10) : 1;
                std::string head = line.substr(0, m);   // the type
                size_t a = head.find("array<");
                if (a != std::string::npos) {   // array<texture2d<float>, N> idm<id>
                    size_t gt = head.rfind('>'), comma = head.rfind(',', gt);
                    if (gt != std::string::npos && comma != std::string::npos) cnt = (uint32_t)strtoul(head.c_str() + comma + 1, nullptr, 10);
                }
                if (!cnt) cnt = 1;
                auto v = var.find(vid);
                if (v != var.end()) {
                    char kind = v->second.kind;
                    if (smplr) kind = 's';
                    else if (kind == 't' && (head.find("access::write") != std::string::npos || head.find("access::read_write") != std::string::npos)) kind = 'w';
                    else if (kind == 'b' && head.find_first_not_of(" \t") != std::string::npos &&
                             !head.compare(head.find_first_not_of(" \t"), 7, "device ")) kind = 'B';
                    fields.push_back({(uint8_t)v->second.set, (uint8_t)kind, (uint16_t)v->second.binding, off, cnt});
                } else o->unparsed++;
                off += 8 * cnt;
            }
            if (table >= 0 && off / 8 > 0xffff) {   // the table's place does not fit the field: guarded, converted again without
                if (guard) return 2;
                fields.erase(fields.begin() + table); o->unparsed++; table = -1;
            }
            if (table >= 0) { fields[table].binding = (uint16_t)(off / 8); off += (4 * (off / 8) + 7) & ~7u; }
            o->set_size[s] = off;
        }
        // the sizes read by [[id(N)]] (SPIRV-Cross's buffer index): by slot instead, where the driver puts them
        for (size_t q = msl.find(".spvBufferSizeConstants["); q != std::string::npos; q = msl.find(".spvBufferSizeConstants[", q + 1)) {
            size_t d = msl.rfind("spvDescriptorSet", q);
            if (d == std::string::npos) continue;
            char *e;
            uint32_t s = (uint32_t)strtoul(msl.c_str() + d + 16, &e, 10);
            if (e != msl.c_str() + q || s >= 8) continue;
            size_t a = q + 24;
            uint32_t id = (uint32_t)strtoul(msl.c_str() + a, &e, 10);
            size_t n = (size_t)(e - (msl.c_str() + a));
            auto f = idslot[s].find(id);
            if (!n || f == idslot[s].end()) { o->unparsed++; continue; }
            msl.replace(a, n, std::to_string(f->second));
        }
        // Every vertex shader takes its draw's info at buffer IDM_DRAW_INFO_INDEX (cmd.m's draw_info): {the draw's index
        // in a multi-draw (gl_DrawID, which SPIRV-Cross reads from there), 0, the GPU address of a count draw's count
        // (0: none)}. A draw at or past the count returns at once with its position NaN: nothing is drawn, and nothing
        // past the arguments the engine counted is read (count draws: Metal has none; Kiln makes every possible draw).
        if (in->stage == ST_VERT) {
            size_t sg = msl.find(std::string(" ") + fn + "(");
            size_t se = sg == std::string::npos ? sg : msl.find(")\n{", sg);
            if (sg != std::string::npos && se != std::string::npos && msl.rfind("vertex ", sg) != std::string::npos) {
                o->draw_id = msl.find("spvDrawIndex") != std::string::npos;   // (before ours below)
                const std::string idx = std::to_string(IDM_DRAW_INFO_INDEX);
                if (msl.substr(sg, se - sg).find("spvDrawIndex [[buffer(" + idx + ")]]") == std::string::npos) {
                    std::string arg = "constant uint* spvDrawIndex [[buffer(" + idx + ")]]";
                    msl.insert(se, msl[se - 1] == '(' ? arg : ", " + arg);
                    se = msl.find(")\n{", sg);
                }
                const std::string decl = std::string("    ") + fn + "_out out = {};\n";
                size_t d = msl.find(decl, se);
                if (d != std::string::npos && msl.find("gl_Position [[position") != std::string::npos) {
                    msl.insert(d + decl.size(),
                        "    if (((constant ulong*)spvDrawIndex)[1] != 0ul && spvDrawIndex[0] >= *reinterpret_cast<device const uint*>(((constant ulong*)spvDrawIndex)[1]))\n"
                        "    {\n        out.gl_Position = float4(as_type<float>(0x7fc00000u));\n        return out;\n    }\n");
                    o->draw_info = 1;
                }
            }
        }
        // the entry point's buffers: spvDescriptorSetBufferN& x [[buffer(k)]], the push constants
        size_t sig = msl.find(std::string(" ") + fn + "(");
        size_t sig_end = sig == std::string::npos ? sig : msl.find(")\n", sig);
        if (sig != std::string::npos && sig_end != std::string::npos) {
            std::string args = msl.substr(sig, sig_end - sig);
            for (size_t q = args.find("spvDescriptorSetBuffer"); q != std::string::npos; q = args.find("spvDescriptorSetBuffer", q + 1)) {
                uint32_t s = (uint32_t)strtoul(args.c_str() + q + 22, nullptr, 10);
                size_t b = args.find("[[buffer(", q), comma = args.find(',', q);
                if (b == std::string::npos || (comma != std::string::npos && comma < b) || s >= 8) continue;
                o->set_index[s] = (int)strtol(args.c_str() + b + 9, nullptr, 10);
            }
            for (auto &r : res.push_constant_buffers) {
                std::string want = "& idm" + std::to_string((uint32_t)r.id) + " [[buffer(";
                size_t q = args.find(want);
                if (q != std::string::npos) o->push_index = (int)strtol(args.c_str() + q + want.size(), nullptr, 10);
            }
            size_t q = args.find("& idm_draw [[buffer(");
            if (q != std::string::npos) o->draw_index = (int)strtol(args.c_str() + q + 20, nullptr, 10);
            if (o->nv && in->first && o->draw_index < 0) throw std::runtime_error("nv mesh: idm_draw not found in the entry point");
        }
        if (in->stage == ST_COMP || in->stage == ST_TASK || in->stage == ST_MESH) {
            SpecializationConstant x, y, z;
            c.get_work_group_size_specialization_constants(x, y, z);
            SpecializationConstant *xyz[3] = {&x, &y, &z};
            for (int i = 0; i < 3; i++)
                o->wg[i] = xyz[i]->id ? c.get_constant(xyz[i]->id).scalar() : c.get_execution_mode_argument(spv::ExecutionModeLocalSize, i);
        }
        o->msl = dup(msl);
        o->nfield = (uint32_t)fields.size();
        o->field = (IdmConvField *)malloc(sizeof(IdmConvField) * (fields.size() ? fields.size() : 1));
        if (!fields.empty()) memcpy(o->field, fields.data(), sizeof(IdmConvField) * fields.size());
        return 0;
    } catch (const std::exception &e) {
        o->error = dup(e.what());
        return 1;
    }
}

// ---- for convcache.cpp, which keeps what is converted here ----
// Kiln's own switches that change what a shader comes out as (a part of its file's name in the cache): 1 the write
// guard, 2 no fences at read-write pictures, 4 min/max samplers done in the shader
uint32_t idm_convert_switches() { return guard_on() | (rw_fence_on() ? 0u : 2u) | (mm_active() ? 4u : 0u); }
int idm_convert_run(const IdmConvIn *in, IdmConvOut *o) {
    int r = convert(in, o, guard_on());
    if (r == 2) { idm_convert_free(o); r = convert(in, o, false); }
    return r;
}
