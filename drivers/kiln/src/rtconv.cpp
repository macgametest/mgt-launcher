// Ray tracing stages to Metal, in the process: DOOM Eternal Recomp's tools/rt_shaders.py and tools/rt_glue.py
// (NightSightProductions, MIT), done when the game creates a ray tracing pipeline instead of once at build time.
//
// Metal has no ray tracing pipelines and SPIRV-Cross translates no ray tracing stage. So each stage (ray generation,
// miss, closest hit, any hit) is rewritten into a compute module SPIRV-Cross takes, converted (convert.cpp), and the
// modules become functions of one Metal source with one kernel, rt_main:
//
//   SPIR-V rewrite (per module, rt_shaders.py)
//     - execution model -> GLCompute (LocalSize 1 1 1)
//     - the ray tracing builtins -> Private variables rt_<builtin>; the incoming payload -> rt_payload, hit attributes
//       -> rt_hitattr, outgoing payloads -> Private: the glue fills them from the trace
//     - the shader record buffer -> a storage buffer in descriptor set 7 (discrete: an entry parameter the glue fills
//       with the hit record's address + 32, past the group handle)
//     - OpTraceRayKHR -> a call to an empty function rt_trace_<n> (the glue gives it a body: ::rt_trace)
//     - OpIgnoreIntersectionKHR / OpTerminateRayKHR -> rt_ignored = true; return
//     - NVIDIA's hit objects (SPV_NV_shader_invocation_reorder): hit_objects below
//   Metal glue (per module and once, rt_glue.py)
//     - each module in namespace m<k>; its entry point a plain function entry(RtIn&, its parameters)
//     - rt_trace: a Metal intersection_query over the top level structure; non-opaque candidates run the hit group's
//       any hit, the committed hit its closest hit, or the miss shader runs. Hit groups are found the Vulkan way
//       (rn_rt.m writes the group handles {magic, group index, pipeline}; the pipeline's group table names the modules)
//     - kernel rt_main: one thread per launch id; the ray generation record's group picks the module
//
// What differs from upstream's: one source per pipeline (its stages only), modules named by their index, resources
// named by id (convert.cpp), specialization constants given as plain constants (two modules in one source could give
// the same function constant index different types), and the text edits written out by hand (no look-behind in
// std::regex).
#include "conv.h"
#include <cstdlib>
#include <cstring>
#include <map>
#include <regex>
#include <set>
#include <string>
#include <vector>

typedef std::vector<uint32_t> Ins;

static char *dup(const std::string &s) {
    char *p = (char *)malloc(s.size() + 1);
    memcpy(p, s.c_str(), s.size() + 1);
    return p;
}

// ---------------- SPIR-V (rt_shaders.py) ----------------
enum {
    OP_NAME = 5, OP_ENTRY = 15, OP_EXECMODE = 16, OP_DECORATE = 71,
    OP_TYPEVOID = 19, OP_TYPEBOOL = 20, OP_TYPEPOINTER = 32, OP_TYPEFUNCTION = 33,
    OP_CONSTTRUE = 41, OP_CONSTFALSE = 42,
    OP_FUNCTION = 54, OP_FUNCPARAM = 55, OP_FUNCEND = 56, OP_FUNCCALL = 57, OP_VARIABLE = 59, OP_STORE = 62,
    OP_LABEL = 248, OP_RETURN = 253,
    OP_TRACERAY = 4445, OP_IGNORE = 4448, OP_TERMINATE = 4449,
    // VK_NV_ray_tracing's (SPV_NV_ray_tracing): the trace names its payload by location; ignore and terminate end no block
    OP_CONSTANT = 43, OP_PHI = 245, OP_IGNORE_NV = 5335, OP_TERMINATE_NV = 5336, OP_TRACE_NV = 5337,
    // SPV_NV_shader_invocation_reorder's (hit_objects)
    OP_HO_FIRST = 5249, OP_HO_EMPTY = 5259, OP_HO_TRACE = 5260, OP_HO_EXECUTE = 5264, OP_REORDER_HO = 5279, OP_REORDER_HINT = 5280,
    OP_TYPEHITOBJECT = 5281,
};
enum { SC_INPUT = 1, SC_PRIVATE = 6, SC_STORAGEBUFFER = 12 };
static const std::map<uint32_t, std::string> SC_RT = {
    {5328, "callable"}, {5329, "callable_in"}, {5338, "payload"}, {5339, "hitattr"}, {5342, "payload_in"}, {5343, "record"}};
static const std::map<uint32_t, std::string> BUILTIN = {
    {5319, "LaunchId"}, {5320, "LaunchSize"}, {5321, "WorldRayOrigin"}, {5322, "WorldRayDirection"},
    {5323, "ObjectRayOrigin"}, {5324, "ObjectRayDirection"}, {5325, "RayTmin"}, {5326, "RayTmax"},
    {5327, "InstanceCustomIndex"}, {5332, "HitT"}, {5333, "HitKind"}, {5351, "IncomingRayFlags"},
    {5352, "GeometryIndex"}, {7, "PrimitiveId"}, {6, "InstanceId"}, {43, "InstanceIndex"},
    {5330, "ObjectToWorld"}, {5331, "WorldToObject"}};   // (4x3 matrices: Metal's instance transforms)
static const std::map<uint32_t, std::string> MODEL = {
    {5313, "rgen"}, {5314, "rint"}, {5315, "rahit"}, {5316, "rchit"}, {5317, "rmiss"}, {5318, "rcall"}};

// opcodes with a result id but no result type (words[1] is the result), or neither
static bool no_type(uint32_t o) {
    static const std::set<uint32_t> s = {1, 2, 3, 4, 5, 6, 7, 8, 10, 11, 14, 15, 16, 17, 56, 62, 63, 71, 72, 73, 74, 75, 224, 225,
                                         246, 247, 248, 249, 250, 251, 252, 253, 254, 255, 256, 257, 317, 330, 331, 332, 99,
                                         4445, 4448, 4449, 5259, 5260, 5264, 5279, 5280, 5281, 5335, 5336, 5337, 5632, 5633, 322, 4472, 5341, 4456};
    return (o >= 19 && o <= 39) || s.count(o);
}
static uint32_t op(const Ins &i) { return i[0] & 0xffff; }
static Ins mk(uint32_t o, std::initializer_list<uint32_t> ops) {
    Ins r; r.push_back((uint32_t)(ops.size() + 1) << 16 | o);
    r.insert(r.end(), ops.begin(), ops.end());
    return r;
}
static Ins mkv(uint32_t o, const std::vector<uint32_t> &ops) {
    Ins r; r.push_back((uint32_t)(ops.size() + 1) << 16 | o);
    r.insert(r.end(), ops.begin(), ops.end());
    return r;
}
static std::vector<uint32_t> string_words(const std::string &s) {
    std::vector<uint32_t> w((s.size() + 4) / 4, 0);
    memcpy(w.data(), s.c_str(), s.size());
    return w;
}
static Ins name_of(uint32_t id, const std::string &n) {
    std::vector<uint32_t> ops = {id};
    for (uint32_t x : string_words(n)) ops.push_back(x);
    return mkv(OP_NAME, ops);
}
static bool is_dec(uint32_t o) { return o == OP_DECORATE || o == 72 || o == 332 || o == 5632 || o == 5633; }

// ---- NVIDIA's hit objects (SPV_NV_shader_invocation_reorder; Indiana Jones and the Great Circle's NVIDIA shaders) ----
// A ray generation shader traces a ray into a hit object, may have the GPU reorder its threads by it, and then runs the
// hit's shader (or the miss shader). Metal cannot reorder threads (the reordering is only a hint: left out), so:
//   - a trace followed in its block by the run of the same object's shader with the same payload, with nothing between
//     that the hit shader could change or see, is one ordinary trace (OpTraceRayKHR);
//   - any other object is a record in the glue (RtHitObj), one per variable, told by a number: the instructions become
//     calls to functions rt_hit_<what>(number, ...), whose bodies module_msl writes.
// The readings of an object, by instruction: the function's name and the value in the record (ho)
static const std::map<uint32_t, std::pair<const char *, const char *>> HO_GET = {
    {5252, {"w2o", "ho.v.WorldToObject"}}, {5253, {"o2w", "ho.v.ObjectToWorld"}}, {5254, {"objdir", "ho.v.ObjectRayDirection"}},
    {5255, {"objorg", "ho.v.ObjectRayOrigin"}}, {5257, {"record", "as_type<uint2>(ho.rec + 32ul)"}}, {5267, {"kind", "ho.v.HitKind"}},
    {5268, {"prim", "ho.v.PrimitiveId"}}, {5269, {"geom", "ho.v.GeometryIndex"}}, {5270, {"inst", "ho.v.InstanceId"}},
    {5271, {"custom", "ho.v.InstanceCustomIndex"}}, {5272, {"dir", "ho.v.WorldRayDirection"}}, {5273, {"org", "ho.v.WorldRayOrigin"}},
    {5274, {"tmax", "ho.v.RayTmax"}}, {5275, {"tmin", "ho.v.RayTmin"}}, {5276, {"isempty", "ho.state == 0u"}},
    {5277, {"ishit", "ho.state == 2u"}}, {5278, {"ismiss", "ho.state == 1u"}}};

struct HoOut { std::vector<Ins> names, types, globals, funcs; uint32_t slots = 0; };
static bool hit_objects(std::vector<Ins> &ins, uint32_t &bound, const std::string &stage, HoOut &x, std::string &err) {
    uint32_t tho = 0;
    for (auto &i : ins) if (op(i) == OP_TYPEHITOBJECT) tho = i[1];
    if (!tho) return true;
    if (stage != "rgen") { err = "hit object in a " + stage + " stage"; return false; }
    std::set<uint32_t> ptrs;                          // pointers to the type
    std::map<uint32_t, int> slot;                     // the variables: -1 (each trace runs its shader at once) or a record's number
    std::map<uint32_t, uint32_t> base, vclass, vptr, rtype;   // access chain -> its variable; a variable's class and type; types of results
    uint32_t U = 0, tvoid = 0;
    for (auto &i : ins) {
        uint32_t o = op(i);
        if (!no_type(o) && i.size() >= 3) rtype[i[2]] = i[1];
        if (o == 21 && i[2] == 32 && !i[3]) U = i[1];
        else if (o == OP_TYPEVOID) tvoid = i[1];
        else if (o == OP_TYPEPOINTER && i[3] == tho) ptrs.insert(i[1]);
        else if ((o == 28 || o == 29) && i[2] == tho) { err = "array of hit objects"; return false; }
        else if (o == OP_VARIABLE) { vclass[i[2]] = i[3]; vptr[i[2]] = i[1]; if (ptrs.count(i[1])) slot[i[2]] = -1; }
        else if (o == 65 || o == 66) base[i[2]] = base.count(i[3]) ? base[i[3]] : i[3];
        else if (o == OP_FUNCPARAM && ptrs.count(i[1])) { err = "hit object as a function's parameter"; return false; }
    }
    // the run that belongs to the trace at ins[k] (0: none): see above
    auto run_of = [&](size_t k) -> size_t {
        uint32_t ho = ins[k][1], pay = ins[k][12];
        for (size_t j = k + 1; j < ins.size(); j++) {
            const Ins &i = ins[j]; uint32_t o = op(i);
            if (o == OP_HO_EXECUTE) return i[1] == ho && i[2] == pay ? j : 0;
            if (o == OP_REORDER_HO || o == OP_REORDER_HINT) continue;
            if (o == 61) {                            // a load: only of this thread's own variables, not of the payload
                uint32_t v = base.count(i[3]) ? base[i[3]] : i[3];
                auto c = vclass.find(v);
                if (v == pay || c == vclass.end() || (c->second != 7 && c->second != SC_PRIVATE)) return 0;
            } else if (o == 65 || o == 66) { if (i[3] == pay) return 0; }
            else if (o == 12 || (o >= 79 && o <= 84) || (o >= 109 && o <= 205) || o == 8 || o == 317) {}   // arithmetic
            else return 0;
        }
        return 0;
    };
    std::map<size_t, size_t> fused; std::set<size_t> runs;
    for (size_t k = 0; k < ins.size(); k++)
        if (op(ins[k]) == OP_HO_TRACE) {
            if (ins[k].size() < 13) { err = "short OpHitObjectTraceRayNV"; return false; }
            if (size_t r = run_of(k)) { fused[k] = r; runs.insert(r); }
        }
    for (size_t k = 0; k < ins.size(); k++) {         // a variable used in any other way gets a record
        uint32_t o = op(ins[k]);
        bool other = (o == OP_HO_TRACE && !fused.count(k)) || (o == OP_HO_EXECUTE && !runs.count(k));
        uint32_t v = other ? ins[k][1] : HO_GET.count(o) ? ins[k][3] : 0;
        if (!v) continue;
        auto s = slot.find(v);
        if (s == slot.end()) { err = "hit object is no variable"; return false; }
        if (s->second < 0) s->second = (int)x.slots++;
    }
    uint32_t dummy = 0;
    std::vector<uint32_t> num;                        // the records' numbers as constants
    if (x.slots) {
        if (!U) { U = bound++; x.types.push_back(mk(21, {U, 32, 0})); }
        for (uint32_t k = 0; k < x.slots; k++) { num.push_back(bound++); x.types.push_back(mk(OP_CONSTANT, {U, num[k], k})); }
        // every function writes a private variable, so SPIRV-Cross keeps its calls, their order and their results where they are
        uint32_t pp = bound++; dummy = bound++;
        x.types.push_back(mk(OP_TYPEPOINTER, {pp, SC_PRIVATE, U}));
        x.globals.push_back(mk(OP_VARIABLE, {pp, dummy, SC_PRIVATE}));
        x.names.push_back(name_of(dummy, "idm_ho_order"));
    }
    std::map<std::string, uint32_t> fns;              // rt_hit_<what>: by name, one per payload (trace, run) or result type
    uint32_t n_tr = 0, n_ex = 0;
    std::map<uint32_t, std::string> tr_name, ex_name;
    auto fn = [&](const std::string &name, uint32_t ret, const std::vector<uint32_t> &params) {
        uint32_t &f = fns[name];
        if (f) return f;
        uint32_t ft = bound++; f = bound++;
        std::vector<uint32_t> t = {ft, ret}; t.insert(t.end(), params.begin(), params.end());
        x.types.push_back(mkv(OP_TYPEFUNCTION, t));
        uint32_t zero = 0;
        if (ret != tvoid) { zero = bound++; x.types.push_back(mk(46, {ret, zero})); }   // OpConstantNull
        x.funcs.push_back(mk(OP_FUNCTION, {ret, f, 0, ft}));
        uint32_t a0 = 0;
        for (uint32_t q : params) { uint32_t a = bound++; if (!a0) a0 = a; x.funcs.push_back(mk(OP_FUNCPARAM, {q, a})); }
        x.funcs.push_back(mk(OP_LABEL, {bound++}));
        x.funcs.push_back(mk(OP_STORE, {dummy, a0}));
        x.funcs.push_back(ret == tvoid ? mk(OP_RETURN, {}) : mk(254, {zero}));
        x.funcs.push_back(mk(OP_FUNCEND, {}));
        x.names.push_back(name_of(f, name));
        return f;
    };
    std::vector<Ins> o2;
    for (size_t k = 0; k < ins.size(); k++) {
        Ins i = ins[k]; uint32_t o = op(i);
        if (o == 17 && i[1] == 5383) continue;                                                    // the capability
        if (o == 10 && !strcmp((const char *)&i[1], "SPV_NV_shader_invocation_reorder")) continue;
        if (o == OP_DECORATE && i[2] == 5386) continue;                                           // HitObjectShaderRecordBufferNV
        if (o == OP_TYPEHITOBJECT || (o == OP_TYPEPOINTER && ptrs.count(i[1]))) continue;
        if ((o == OP_VARIABLE && slot.count(i[2])) || ((o == OP_NAME || o == OP_DECORATE) && slot.count(i[1]))) continue;
        if (o == OP_REORDER_HO || o == OP_REORDER_HINT) continue;
        if (o == OP_ENTRY) {                                                                      // out of the interface
            size_t w = 3; while (w < i.size() && memchr(&i[w], 0, 4) == nullptr) w++;
            Ins e(i.begin(), i.begin() + w + 1);
            for (size_t q = w + 1; q < i.size(); q++) if (!slot.count(i[q])) e.push_back(i[q]);
            if (dummy) e.push_back(dummy);
            e[0] = (uint32_t)e.size() << 16 | OP_ENTRY; o2.push_back(e); continue;
        }
        if (o == OP_HO_EMPTY) {
            auto s = slot.find(i[1]);
            if (s == slot.end()) { err = "hit object is no variable"; return false; }
            if (s->second >= 0) o2.push_back(mk(OP_FUNCCALL, {tvoid, bound++, fn("rt_hit_empty", tvoid, {U}), num[s->second]}));
            continue;
        }
        if (o == OP_HO_TRACE && fused.count(k) && slot[i[1]] < 0) { i.erase(i.begin() + 1); i[0] = (uint32_t)i.size() << 16 | OP_TRACERAY; o2.push_back(i); continue; }
        if (o == OP_HO_EXECUTE && runs.count(k) && slot[i[1]] < 0) continue;
        if (o == OP_HO_TRACE || o == OP_HO_EXECUTE) {
            bool tr = o == OP_HO_TRACE;
            uint32_t pay = tr ? i[12] : i[2];
            if (!vptr.count(pay)) { err = "hit object payload is no variable"; return false; }
            std::vector<uint32_t> args = {num[slot[i[1]]]}, params = {U};
            if (tr) for (size_t q = 2; q < 12; q++) {
                auto ty = rtype.find(i[q]);
                if (ty == rtype.end()) { err = "hit object trace argument type unknown"; return false; }
                args.push_back(i[q]); params.push_back(ty->second);
            }
            args.push_back(pay); params.push_back(vptr[pay]);
            std::string &nm = (tr ? tr_name : ex_name)[pay];
            if (nm.empty()) nm = tr ? "rt_hit_trace" + std::to_string(n_tr++) : "rt_hit_run" + std::to_string(n_ex++);
            std::vector<uint32_t> c = {tvoid, bound++, fn(nm, tvoid, params)};
            c.insert(c.end(), args.begin(), args.end());
            o2.push_back(mkv(OP_FUNCCALL, c)); continue;
        }
        auto g = HO_GET.find(o);
        if (g != HO_GET.end()) {
            uint32_t f = fn(std::string("rt_hit_") + g->second.first + "_" + std::to_string(i[1]), i[1], {U});
            o2.push_back(mk(OP_FUNCCALL, {i[1], i[2], f, num[slot[i[3]]]})); continue;
        }
        if (o >= OP_HO_FIRST && o < OP_TYPEHITOBJECT) { err = "hit object instruction " + std::to_string(o) + " not supported"; return false; }
        o2.push_back(i);
    }
    ins.swap(o2);
    return true;
}

// the module rewritten for SPIRV-Cross and its stage (rgen, rahit, rchit, rmiss). hits: the hit object records it needs
static bool rewrite(const uint32_t *code, size_t words, std::vector<uint32_t> &out, std::string &stage, uint32_t &hits, std::string &err) {
    if (words < 5 || code[0] != 0x07230203) { err = "not SPIR-V"; return false; }
    std::vector<uint32_t> hdr(code, code + 5);
    uint32_t bound = hdr[3];
    std::vector<Ins> ins;
    for (size_t i = 5; i < words;) {
        uint32_t n = code[i] >> 16;
        if (!n || i + n > words) { err = "bad instruction"; return false; }
        ins.emplace_back(code + i, code + i + n); i += n;
    }
    auto new_id = [&]() { return bound++; };
    const Ins *entry = nullptr;
    for (auto &i : ins) if (op(i) == OP_ENTRY) { entry = &i; break; }
    if (!entry) { err = "no entry point"; return false; }
    auto m = MODEL.find((*entry)[1]);
    if (m == MODEL.end()) { err = "not a ray tracing stage"; return false; }
    stage = m->second;
    if (stage != "rgen" && stage != "rchit" && stage != "rahit" && stage != "rmiss") { err = "stage " + stage + " not supported"; return false; }
    uint32_t main_id = (*entry)[2];
    HoOut ho;
    if (!hit_objects(ins, bound, stage, ho, err)) return false;
    hits = ho.slots;
    std::map<uint32_t, uint32_t> types;   // result id -> type id
    uint32_t tvoid = 0;
    for (auto &i : ins) {
        if (!no_type(op(i)) && i.size() >= 3) types[i[2]] = i[1];
        if (op(i) == OP_TYPEVOID) tvoid = i[1];
    }
    std::map<uint32_t, std::string> builtin, rename;
    std::map<uint32_t, uint32_t> var_sc;
    std::vector<uint32_t> rename_order;
    for (auto &i : ins)
        if (op(i) == OP_DECORATE && i.size() >= 4 && i[2] == 11 && BUILTIN.count(i[3])) builtin[i[1]] = BUILTIN.at(i[3]);
    for (auto &i : ins) if (op(i) == OP_VARIABLE && i.size() >= 4) var_sc[i[2]] = i[3];
    std::map<uint32_t, uint32_t> pointee;   // pointer type -> the type it points to
    for (auto &i : ins) if (op(i) == OP_TYPEPOINTER && i.size() >= 4) pointee[i[1]] = i[3];
    std::set<uint32_t> in_builtin;   // input variables decorated BuiltIn
    for (auto &i : ins)
        if (op(i) == OP_DECORATE && i.size() >= 4 && i[2] == 11 && var_sc.count(i[1]) && var_sc[i[1]] == SC_INPUT) in_builtin.insert(i[1]);
    for (auto &b : builtin) { rename[b.first] = "rt_" + b.second; rename_order.push_back(b.first); }
    for (auto &v : var_sc) {
        auto k = SC_RT.find(v.second);
        if (k == SC_RT.end()) continue;
        const char *n = k->second == "payload_in" ? "rt_payload" : k->second == "hitattr" ? "rt_hitattr" : k->second == "record" ? "rt_record" : nullptr;
        if (n && !rename.count(v.first)) { rename[v.first] = n; rename_order.push_back(v.first); }
    }
    auto rt_sc = [](uint32_t sc) { auto k = SC_RT.find(sc); return k != SC_RT.end() && k->second == "record" ? (uint32_t)SC_STORAGEBUFFER : (uint32_t)SC_PRIVATE; };
    std::vector<Ins> o1;
    for (auto i : ins) {
        uint32_t o = op(i);
        if (o == OP_ENTRY) i[1] = 5;                                                      // GLCompute
        else if (o == OP_DECORATE && builtin.count(i[1]) && i[2] == 11) continue;        // BuiltIn dropped
        // Volatile (21) and Coherent (23) on an input built-in that stays one (the subgroup lane and size: Vulkan asks
        // for Volatile on them in ray tracing stages): SPIRV-Cross then used the name in the kernel but made no
        // parameter of it, and Metal refused the whole kernel (DOOM: The Dark Ages, 7 of 73 modules). A value fixed
        // per thread: nothing to keep
        else if (o == OP_DECORATE && (i[2] == 21 || i[2] == 23) && !builtin.count(i[1]) && in_builtin.count(i[1])) continue;
        else if (o == OP_NAME && rename.count(i[1])) continue;
        else if (o == OP_TYPEPOINTER && (i[2] == SC_INPUT || SC_RT.count(i[2]))) i[2] = rt_sc(i[2]);
        else if (o == OP_VARIABLE && in_builtin.count(i[2]) && !builtin.count(i[2])) {
            // an input built-in Kiln does not fill (the subgroup lane and size) stays an input, on a pointer type of its
            // own: made private, SPIRV-Cross used its name and declared nothing (DOOM: The Dark Ages, 7 of 73
            // modules: 'gl_SubgroupInvocationID' undeclared, the whole kernel refused)
            auto t = pointee.find(i[1]);
            if (t != pointee.end()) {
                uint32_t pt = new_id();
                o1.push_back(mk(OP_TYPEPOINTER, {pt, SC_INPUT, t->second}));
                i[1] = pt;
            }
        }
        else if (o == OP_VARIABLE && (i[3] == SC_INPUT || SC_RT.count(i[3]))) i[3] = rt_sc(i[3]);
        o1.push_back(i);
    }
    ins.swap(o1);
    std::vector<Ins> extra_names = ho.names, extra_dec, extra_types = ho.types, extra_globals = ho.globals, extra_funcs = ho.funcs;
    for (uint32_t v : rename_order) {
        extra_names.push_back(name_of(v, rename[v]));
        if (rename[v] == "rt_record") { extra_dec.push_back(mk(OP_DECORATE, {v, 34, 7})); extra_dec.push_back(mk(OP_DECORATE, {v, 33, 0})); }
    }
    // any hit: OpIgnoreIntersectionKHR / OpTerminateRayKHR -> rt_ignored = true; return. NV's end no block: what
    // follows one goes on in a new block no branch reaches (an OpPhi naming the block then names the new one: it
    // is what branches on)
    bool ignores = false;
    for (auto &i : ins) ignores |= op(i) == OP_IGNORE || op(i) == OP_TERMINATE || op(i) == OP_IGNORE_NV || op(i) == OP_TERMINATE_NV;
    if (ignores) {
        uint32_t tbool = 0;
        for (auto &i : ins) if (op(i) == OP_TYPEBOOL) { tbool = i[1]; break; }
        if (!tbool) { tbool = new_id(); extra_types.push_back(mk(OP_TYPEBOOL, {tbool})); }
        uint32_t ptr = new_id(), f = new_id(), t = new_id(), var = new_id();
        extra_types.push_back(mk(OP_TYPEPOINTER, {ptr, SC_PRIVATE, tbool}));
        extra_types.push_back(mk(OP_CONSTFALSE, {tbool, f}));
        extra_types.push_back(mk(OP_CONSTTRUE, {tbool, t}));
        extra_globals.push_back(mk(OP_VARIABLE, {ptr, var, SC_PRIVATE, f}));
        extra_names.push_back(name_of(var, "rt_ignored"));
        std::vector<Ins> o2;
        std::map<uint32_t, uint32_t> moved;   // a split block's label -> the label of its last part
        uint32_t block = 0;
        for (auto &i : ins) {
            if (op(i) == OP_LABEL) block = i[1];
            if (op(i) == OP_IGNORE || op(i) == OP_TERMINATE) { o2.push_back(mk(OP_STORE, {var, t})); o2.push_back(mk(OP_RETURN, {})); }
            else if (op(i) == OP_IGNORE_NV || op(i) == OP_TERMINATE_NV) {
                uint32_t rest = new_id();
                o2.push_back(mk(OP_STORE, {var, t})); o2.push_back(mk(OP_RETURN, {})); o2.push_back(mk(OP_LABEL, {rest}));
                moved[block] = rest;
            } else o2.push_back(i);
        }
        for (auto &i : o2)
            if (op(i) == OP_PHI)
                for (size_t k = 4; k < i.size(); k += 2) { auto mv = moved.find(i[k]); if (mv != moved.end()) i[k] = mv->second; }
        ins.swap(o2);
    }
    // ray generation: OpTraceRayKHR -> OpFunctionCall rt_trace_<n> (one stub per payload variable). OpTraceNV names
    // the payload by a constant: the location of a ray payload variable
    std::map<uint32_t, uint32_t> consts, location;
    for (auto &i : ins) {
        if (op(i) == OP_CONSTANT && i.size() >= 4) consts[i[2]] = i[3];
        if (op(i) == OP_DECORATE && i.size() >= 4 && i[2] == 30) location[i[1]] = i[3];
    }
    std::map<uint32_t, uint32_t> stubs;
    std::vector<Ins> o3;
    for (auto &i : ins) {
        if (op(i) != OP_TRACERAY && op(i) != OP_TRACE_NV) { o3.push_back(i); continue; }
        if (i.size() < 12) { err = "short OpTraceRayKHR"; return false; }
        std::vector<uint32_t> args(i.begin() + 1, i.begin() + 12);   // as flags mask sbtOffset sbtStride miss origin tmin dir tmax payload
        if (op(i) == OP_TRACE_NV) {
            auto c = consts.find(args[10]);
            if (c == consts.end()) { err = "OpTraceNV payload is no constant"; return false; }
            uint32_t pv = 0;
            for (auto &v : var_sc)
                if (v.second == 5338 && location.count(v.first) && location[v.first] == c->second) { pv = v.first; break; }
            if (!pv) { err = "OpTraceNV: no payload at location " + std::to_string(c->second); return false; }
            args[10] = pv;
        }
        uint32_t pv = args[10];
        if (!stubs.count(pv)) {
            std::vector<uint32_t> argt;
            for (int k = 0; k < 10; k++) {
                auto t = types.find(args[k]);
                if (t == types.end()) { err = "trace argument type unknown"; return false; }
                argt.push_back(t->second);
            }
            uint32_t ptr_t = 0;
            for (auto &j : ins) if (op(j) == OP_VARIABLE && j[2] == pv) { ptr_t = j[1]; break; }
            if (!ptr_t) { err = "trace payload is no variable"; return false; }
            argt.push_back(ptr_t);
            uint32_t fty = new_id(), fn = new_id();
            std::vector<uint32_t> fops = {fty, tvoid}; fops.insert(fops.end(), argt.begin(), argt.end());
            extra_types.push_back(mkv(OP_TYPEFUNCTION, fops));
            extra_funcs.push_back(mk(OP_FUNCTION, {tvoid, fn, 0, fty}));
            for (uint32_t t : argt) extra_funcs.push_back(mk(OP_FUNCPARAM, {t, new_id()}));
            extra_funcs.push_back(mk(OP_LABEL, {new_id()}));
            extra_funcs.push_back(mk(OP_RETURN, {}));
            extra_funcs.push_back(mk(OP_FUNCEND, {}));
            extra_names.push_back(name_of(fn, "rt_trace_" + std::to_string(stubs.size())));
            stubs[pv] = fn;
        }
        std::vector<uint32_t> cops = {tvoid, new_id(), stubs[pv]}; cops.insert(cops.end(), args.begin(), args.end());
        o3.push_back(mkv(OP_FUNCCALL, cops));
    }
    ins.swap(o3);
    // reassemble: names before the first decoration, decorations after the last one, types and globals before the first
    // function, LocalSize after the entry point, the stubs at the end
    int first_fn = -1, first_dec = -1, last_dec = -1, ep = -1;
    for (int k = 0; k < (int)ins.size(); k++) {
        uint32_t o = op(ins[k]);
        if (o == OP_FUNCTION && first_fn < 0) first_fn = k;
        if (is_dec(o)) { if (first_dec < 0) first_dec = k; last_dec = k; }
        if (o == OP_ENTRY && ep < 0) ep = k;
    }
    if (first_fn < 0) { err = "no function"; return false; }
    // a module without decorations (a miss shader writing only its payload): names and decorations go where the
    // annotations would start, at the first instruction after the debug section
    int anchor = -1;
    if (first_dec < 0) {
        static const std::set<uint32_t> head = {2, 3, 4, 5, 6, 7, 8, 10, 11, 14, 15, 16, 17, 317, 330, 331};
        for (int k = 0; k < (int)ins.size() && anchor < 0; k++) if (!head.count(op(ins[k]))) anchor = k;
    }
    std::vector<Ins> res;
    for (int k = 0; k < (int)ins.size(); k++) {
        if (k == anchor) { res.insert(res.end(), extra_names.begin(), extra_names.end()); res.insert(res.end(), extra_dec.begin(), extra_dec.end()); }
        if (k == first_fn) { res.insert(res.end(), extra_types.begin(), extra_types.end()); res.insert(res.end(), extra_globals.begin(), extra_globals.end()); }
        if (k == first_dec) res.insert(res.end(), extra_names.begin(), extra_names.end());
        res.push_back(ins[k]);
        if (k == ep) res.push_back(mk(OP_EXECMODE, {main_id, 17, 1, 1, 1}));
        if (k == last_dec) res.insert(res.end(), extra_dec.begin(), extra_dec.end());
    }
    res.insert(res.end(), extra_funcs.begin(), extra_funcs.end());
    hdr[3] = bound;
    out = hdr;
    for (auto &i : res) out.insert(out.end(), i.begin(), i.end());
    return true;
}

// ---------------- Metal glue (rt_glue.py) ----------------
static const std::set<std::string> RTIN_FIELDS = {
    "LaunchId", "LaunchSize", "WorldRayOrigin", "WorldRayDirection", "ObjectRayOrigin", "ObjectRayDirection",
    "RayTmin", "RayTmax", "HitT", "PrimitiveId", "InstanceCustomIndex", "InstanceId", "InstanceIndex",
    "GeometryIndex", "HitKind", "IncomingRayFlags", "ObjectToWorld", "WorldToObject"};

static bool ident(char c) { return isalnum((unsigned char)c) || c == '_'; }
static std::string trim(const std::string &s) {
    size_t a = s.find_first_not_of(" \t\n"), b = s.find_last_not_of(" \t\n");
    return a == std::string::npos ? "" : s.substr(a, b - a + 1);
}
static std::vector<std::string> split_params(const std::string &s) {   // at top-level commas (templates may hold some)
    std::vector<std::string> r; int depth = 0; std::string cur;
    for (char c : s) {
        if (c == '<' || c == '(') depth++;
        else if (c == '>' || c == ')') depth--;
        if (c == ',' && depth == 0) { r.push_back(trim(cur)); cur.clear(); } else cur += c;
    }
    if (!trim(cur).empty()) r.push_back(trim(cur));
    return r;
}
static std::string last_word(const std::string &p) {
    size_t e = p.find_last_not_of(" \t"), b = p.find_last_of(" \t&*", e);
    return p.substr(b == std::string::npos ? 0 : b + 1, e - (b == std::string::npos ? 0 : b + 1) + 1);
}
static void replace_all(std::string &s, const std::string &a, const std::string &b) {
    for (size_t at = s.find(a); at != std::string::npos; at = s.find(a, at + b.size())) s.replace(at, a.size(), b);
}

// the functions rt_hit_<what> (hit_objects): their parameters as SPIRV-Cross wrote them (the record's number first, a
// payload by reference, the variable that keeps the order last), their bodies here
static bool hit_functions(std::string &msl, std::string &err) {
    for (size_t at = msl.find(" rt_hit_"); at != std::string::npos; at = msl.find(" rt_hit_", at + 1)) {
        size_t lp = msl.find('(', at), rp = msl.find(')', lp), ls = msl.rfind('\n', at);
        if (lp == std::string::npos || rp == std::string::npos || ls == std::string::npos) break;
        if (msl.compare(rp, 4, ")\n{\n") != 0) continue;   // a call
        size_t end = msl.find("\n}\n", rp);
        if (end == std::string::npos) { err = "hit object function not closed"; return false; }
        std::string ret = trim(msl.substr(ls + 1, at - ls - 1)), name = msl.substr(at + 1, lp - at - 1), what = name.substr(7);
        std::vector<std::string> ps = split_params(msl.substr(lp + 1, rp - lp - 1)), nm;
        for (auto &p : ps) nm.push_back(last_word(p));
        std::string head = ret + " " + name + "(thread RtIn& rtin", body = "    thread RtHitObj& ho = rtin.hits[" + (nm.empty() ? "0" : nm[0]) + "];\n";
        bool tr = !what.compare(0, 5, "trace"), run = !what.compare(0, 3, "run");
        size_t pay = tr ? 11 : 1;
        if (tr || run) {
            if (ps.size() <= pay) { err = "hit object function with " + std::to_string(ps.size()) + " parameters"; return false; }
            replace_all(ps[pay], "thread const ", "thread ");
            body += tr ? "    ::rt_hit_trace(rtin, ho" : "    ::rt_hit_run(rtin, ho";
            for (size_t i = 1; tr && i < 11; i++) body += ", " + nm[i];
            body += ", (thread void*)&" + nm[pay] + ", sizeof(" + nm[pay] + "));";
        } else if (what == "empty") body += "    ho.state = 0u;";
        else {
            const char *v = nullptr;
            for (auto &g : HO_GET) if (!what.compare(0, strlen(g.second.first) + 1, std::string(g.second.first) + "_")) v = g.second.second;
            if (!v) { err = "hit object function " + name; return false; }
            body += "    return " + ret + "(" + v + ");";
        }
        for (auto &p : ps) head += ", " + p;
        msl.replace(ls + 1, end - ls - 1, head + ")\n{\n" + body);
        at = ls + 1 + head.size();
    }
    for (size_t at = msl.find("rt_hit_"); at != std::string::npos; at = msl.find("rt_hit_", at + 1)) {   // the calls
        if (at && (ident(msl[at - 1]) || msl[at - 1] == ':')) continue;
        size_t e = at; while (e < msl.size() && ident(msl[e])) e++;
        if (e < msl.size() && msl[e] == '(' && msl.compare(e + 1, 11, "thread RtIn")) msl.insert(e + 1, "rtin, ");
    }
    return true;
}

struct Mod {
    std::string stage, text;                  // namespace text
    std::vector<std::string> params;          // the entry point's parameters, attributes removed
    std::map<uint32_t, std::string> sets;     // argument buffer sets the module declares -> the address space its entry takes
};

// a module's Metal source (convert.cpp's, entry point s_<hash>) -> namespace m<k> with entry(RtIn&, its parameters)
static bool module_msl(int k, uint64_t hash, std::string msl, const std::string &stage, Mod &m, std::string &err) {
    // lines that belong once to the whole source
    {
        std::string o; size_t p = 0;
        while (p < msl.size()) {
            size_t e = msl.find('\n', p); if (e == std::string::npos) e = msl.size();
            std::string line = msl.substr(p, e - p);
            if (line.compare(0, 8, "#include") && line.compare(0, 7, "#pragma") && line.compare(0, 15, "using namespace")) o += line + "\n";
            p = e + 1;
        }
        msl.swap(o);
    }
    // trace stubs get a body that calls ::rt_trace (the payload by reference, writable)
    for (size_t at = msl.find("void rt_trace_"); at != std::string::npos; at = msl.find("void rt_trace_", at + 1)) {
        size_t np = at + 5, lp = msl.find('(', np);
        if (lp == std::string::npos) break;
        std::string name = msl.substr(np, lp - np);
        size_t rp = msl.find(')', lp);
        if (rp == std::string::npos || msl.compare(rp, 6, ")\n{\n}\n") != 0) continue;   // a call or a body: not the stub
        std::vector<std::string> ps = split_params(msl.substr(lp + 1, rp - lp - 1));
        if (ps.size() != 11) { err = "trace stub with " + std::to_string(ps.size()) + " parameters"; return false; }
        std::vector<std::string> names;
        for (auto &p : ps) names.push_back(last_word(p));
        replace_all(ps[10], "thread const ", "thread ");
        std::string body = "void " + name + "(thread RtIn& rtin, RtFnTab rtfns";
        for (auto &p : ps) body += ", " + p;
        body += ")\n{\n    ::rt_trace(rtin, rtfns";
        for (int i = 0; i < 10; i++) body += ", " + names[i];
        body += ", (thread void*)&" + names[10] + ", sizeof(" + names[10] + "));\n}\n";
        msl.replace(at, rp + 6 - at, body);
        at += body.size() - 1;
    }
    // the calls pass the trace state on
    for (size_t at = msl.find("rt_trace_"); at != std::string::npos; at = msl.find("rt_trace_", at + 1)) {
        if (at >= 5 && !msl.compare(at - 5, 5, "void ")) continue;   // a definition
        if (at && (isalnum((unsigned char)msl[at - 1]) || msl[at - 1] == '_' || msl[at - 1] == ':')) continue;
        size_t e = at + 9;
        while (e < msl.size() && isdigit((unsigned char)msl[e])) e++;
        if (e == at + 9 || e >= msl.size() || msl[e] != '(' || !msl.compare(e + 1, 11, "thread RtIn")) continue;
        msl.insert(e + 1, "rtin, rtfns, ");
    }
    if (!hit_functions(msl, err)) return false;
    // the entry point -> entry(RtIn&, its parameters without attributes)
    char fn[40]; snprintf(fn, sizeof fn, "kernel void s_%016llx(", (unsigned long long)hash);
    size_t ka = msl.find(fn);
    if (ka == std::string::npos) { err = "no entry point"; return false; }
    size_t pa = ka + strlen(fn), pe = msl.find(")\n{", pa);
    if (pe == std::string::npos) { err = "entry point not closed"; return false; }
    std::string plist = std::regex_replace(msl.substr(pa, pe - pa), std::regex(R"(\s*\[\[[^\]]*\]\])"), "");
    m.params = split_params(plist);
    std::string head = "static inline void entry(thread RtIn& rtin";
    if (stage == "rgen") head += ", RtFnTab rtfns";
    for (auto &p : m.params) head += ", " + p;
    head += ")\n{";
    msl.replace(ka, pe + 3 - ka, head);
    // the Private stand-ins, initialised from the trace
    {
        // (SPIRV-Cross declares a variable where it is first written when that is in the top scope: "uint rt_payload =
        // <value>;" is a write, kept after the binding)
        static const std::regex decl(R"(^(\s+)([\w:<>]+) rt_(\w+)(?: = ([^;]*))?;$)");
        std::string o; size_t p = 0;
        while (p < msl.size()) {
            size_t e = msl.find('\n', p); if (e == std::string::npos) e = msl.size();
            std::string line = msl.substr(p, e - p);
            std::smatch mm;
            if (line.find(" rt_") != std::string::npos && std::regex_match(line, mm, decl)) {
                std::string ind = mm[1], t = mm[2], n = mm[3], v = mm[4];
                if (n == "payload") line = ind + "thread " + t + "& rt_payload = *(thread " + t + "*)rtin.payload;" + (v.empty() ? "" : " rt_payload = " + v + ";");
                else if (n == "hitattr") line = ind + t + " rt_hitattr = " + t + "(rtin.bary);";
                else if (n == "ignored") line = ind + "thread bool& rt_ignored = rtin.ignored;" + (v.empty() ? "" : " rt_ignored = " + v + ";");
                else if (RTIN_FIELDS.count(n)) line = ind + t + " rt_" + n + " = " + t + "(rtin." + n + ");";
            }
            o += line; if (e < msl.size()) o += "\n";
            p = e + 1;
        }
        msl.swap(o);
    }
    if (stage != "rgen") replace_all(msl, "thread RtIn& rtin", "thread RtHitIn& rtin");   // hit / miss: no trace state
    // the argument buffer sets it declares, and the address space its entry takes each in
    for (size_t at = msl.find("struct spvDescriptorSetBuffer"); at != std::string::npos; at = msl.find("struct spvDescriptorSetBuffer", at + 1))
        m.sets[(uint32_t)strtoul(msl.c_str() + at + 29, nullptr, 10)] = "constant";
    for (auto &p : m.params) {
        std::smatch mm;
        if (std::regex_match(p, mm, std::regex(R"((constant|device|const device) spvDescriptorSetBuffer(\d+)& \w+)")))
            m.sets[(uint32_t)std::stoul(mm[2])] = mm[1];
    }
    char ns[32]; snprintf(ns, sizeof ns, "m%d", k);
    m.text = std::string("namespace ") + ns + " {\n" + msl + "\n} // " + ns + "\n";
    m.stage = stage;
    return true;
}

static const char PRELUDE[] = R"(#include <metal_stdlib>
#include <simd/simd.h>
using namespace metal;
using namespace raytracing;
struct RtCtx { ulong raygen, miss, miss_stride, hit, hit_stride; uint size_x, size_y, size_z, ngroup; ulong stats, cap; ulong inst[2]; uint ninst[2]; };   // rn_rt.m's
// (stats: 0, or where the kernel adds up its work, RT_RN_RT_TIME=1: rays, candidates, any hit calls, those ignored,
// closest hits, misses. cap: 0, or the capture's ray buffer, RT_RN_RT_CAPTURE=1: {count, room, pad, pad}, then per ray
// origin, tmin, direction, tmax, flags, mask)
struct RtSets;
// the hit / miss shaders' interface: the inputs and the payload (16 bytes at most) by value (RtVals); the instance
// transforms are the hit's (Metal's query gives both), the object-space ray is the world ray through them
#define RT_FIELDS \
    uint3 LaunchId, LaunchSize; float3 WorldRayOrigin, WorldRayDirection, ObjectRayOrigin, ObjectRayDirection; \
    float RayTmin, RayTmax, HitT; uint PrimitiveId, InstanceCustomIndex, InstanceId, InstanceIndex, GeometryIndex, HitKind, IncomingRayFlags; \
    float4x3 ObjectToWorld, WorldToObject; float2 bary; bool ignored; uint gl_SubgroupSize, gl_SubgroupInvocationID;
struct RtVals { RT_FIELDS uint4 payload; };
struct RtFnTab {};   // (the hit / miss shaders: rt_dispatch, one copy of each, not inlined per trace)
static void rt_dispatch(int m, thread RtVals& c, ulong rec, ulong sets);
struct RtHitIn { RT_FIELDS thread void* payload; device const RtSets* sets; };
@HITOBJ@struct RtIn { RT_FIELDS thread void* payload; device const RtSets* sets; constant RtCtx* ctx; device const int4* groups;
@HITS@              uint n_ray, n_cand, n_any, n_ign, n_hit, n_miss; };   // (the work counts of this thread, RT_RN_RT_TIME=1)
template<typename A, typename B> static inline void rt_copy(thread A& a, thread const B& b) {
    a.LaunchId = b.LaunchId; a.LaunchSize = b.LaunchSize; a.WorldRayOrigin = b.WorldRayOrigin; a.WorldRayDirection = b.WorldRayDirection;
    a.ObjectRayOrigin = b.ObjectRayOrigin; a.ObjectRayDirection = b.ObjectRayDirection; a.RayTmin = b.RayTmin; a.RayTmax = b.RayTmax;
    a.HitT = b.HitT; a.PrimitiveId = b.PrimitiveId; a.InstanceCustomIndex = b.InstanceCustomIndex; a.InstanceId = b.InstanceId;
    a.InstanceIndex = b.InstanceIndex; a.GeometryIndex = b.GeometryIndex; a.HitKind = b.HitKind; a.IncomingRayFlags = b.IncomingRayFlags;
    a.ObjectToWorld = b.ObjectToWorld; a.WorldToObject = b.WorldToObject; a.bary = b.bary; a.ignored = b.ignored; a.gl_SubgroupSize = b.gl_SubgroupSize; a.gl_SubgroupInvocationID = b.gl_SubgroupInvocationID;
}
static void rt_trace(thread RtIn& in, RtFnTab fns, acceleration_structure<instancing> as, uint flags, uint mask, uint sbt_off, uint sbt_stride,
                     uint miss, float3 o, float tmin, float3 d, float tmax, thread void* payload, uint size);
@HITFN@)";
// (the marks above, in a pipeline with hit object records; empty without)
static const char HITOBJ[] = "// a hit object: state 0 empty, 1 a miss, 2 a hit; rec: its shader record's address\n"
                             "struct RtHitObj { RtVals v; ulong rec; uint state; };\n";
static const char HITS[] = "              thread RtHitObj* hits;\n";
static const char HITFN[] =
    "static void rt_hit_trace(thread RtIn& in, thread RtHitObj& ho, acceleration_structure<instancing> as, uint flags, uint mask, uint sbt_off, uint sbt_stride,\n"
    "                         uint miss, float3 o, float tmin, float3 d, float tmax, thread void* payload, uint size);\n"
    "static void rt_hit_run(thread RtIn& in, thread RtHitObj& ho, thread void* payload, uint size);\n";

static const char TRACE[] = R"(
// ---- vkCmdTraceRaysKHR's ray: Vulkan's pipeline rules over a Metal intersection_query ----
// Shader binding table: a record is a 32-byte group handle (rn_rt.m: {magic, group index, ...}) followed by the
// record's data. A group is {closest hit, any hit, general (raygen / miss)} module indices, -1 for none.
static int4 rt_group(thread RtIn& in, ulong rec) {
    device const uint* h = reinterpret_cast<device const uint*>(rec);
    return h[0] == 0x52545049u && h[1] < in.ctx->ngroup ? in.groups[h[1]] : int4(-1);
}
// An instance's hit group offset, all 24 bits: its Metal user id holds the custom index (bits 0-23) and only the offset's
// low 8; the whole offset is in its converted record (rn_rt.m's MtInst, 18 words: 14 is the offset, 15 the user id),
// found by the instance's number in the bound top-level structures (two at most; the user id tells which).
// Wolfenstein: Youngblood has one record an instance, up to 4111.
static uint rt_hit_offset(thread RtIn& in, uint user, uint inst) {
    for (uint t = 0u; t < 2u; t++) {
        if (inst >= in.ctx->ninst[t]) continue;
        device const uint* r = reinterpret_cast<device const uint*>(in.ctx->inst[t]) + 18u * inst;
        if (r[15] == user) return r[14];
    }
    return user >> 24;
}
// The hit group record of a triangle: the instance's record offset + the trace's offset + the trace's stride * the
// geometry's index in its BLAS (Vulkan's rule, the offsets 4 bits)
static ulong rt_hit_record(thread RtIn& in, uint user, uint inst, uint geometry, uint sbt_off, uint sbt_stride) {
    return in.ctx->hit + in.ctx->hit_stride * ulong(rt_hit_offset(in, user, inst) + (sbt_off & 15u) + (sbt_stride & 15u) * geometry);
}
// One shader of a record: its inputs by value, the payload in and out (16 bytes at most)
static bool rt_run(int module, thread RtIn& in, ulong rec, thread void* payload, uint size) {
    RtVals c; rt_copy(c, in); c.ignored = false; c.payload = uint4(0);
    thread uint* p = (thread uint*)payload;
    uint n = min((size + 3u) / 4u, 4u);
    for (uint i = 0; i < n; i++) c.payload[i] = p[i];
    rt_dispatch(module, c, rec + 32, reinterpret_cast<ulong>(in.sets));
    for (uint i = 0; i < n; i++) p[i] = c.payload[i];
    return c.ignored;
}
// gl_RayFlags: 1 opaque, 2 no opaque, 4 terminate on first hit, 8 skip closest hit, 16 / 32 cull back / front facing
// triangles, 64 / 128 cull opaque / no opaque
)";
static const char TRACE_HEAD[] = R"(static void rt_trace(thread RtIn& in, RtFnTab fns, acceleration_structure<instancing> as, uint flags, uint mask, uint sbt_off, uint sbt_stride,
                     uint miss, float3 o, float tmin, float3 d, float tmax, thread void* payload, uint size) {
)";
static const char TRAVERSE[] = R"(    intersection_params ip;
    ip.assume_geometry_type(geometry_type::triangle);
    if (flags & 1u) ip.force_opacity(forced_opacity::opaque);
    else if (flags & 2u) ip.force_opacity(forced_opacity::non_opaque);
    if (flags & 16u) ip.set_triangle_cull_mode(triangle_cull_mode::back);
    else if (flags & 32u) ip.set_triangle_cull_mode(triangle_cull_mode::front);
    if (flags & 64u) ip.set_opacity_cull_mode(opacity_cull_mode::opaque);
    else if (flags & 128u) ip.set_opacity_cull_mode(opacity_cull_mode::non_opaque);
    if (flags & 4u) ip.accept_any_intersection(true);
    intersection_query<instancing, triangle_data> q;
    q.reset(ray(o, d, tmin, tmax), as, mask & 0xffu, ip);
    in.n_ray++;
    if (in.ctx->cap != 0ul) {
        device atomic_uint* c = reinterpret_cast<device atomic_uint*>(in.ctx->cap);
        uint i = atomic_fetch_add_explicit(c, 1u, memory_order_relaxed);
        if (i < reinterpret_cast<device const uint*>(in.ctx->cap)[1]) {
            device float* r = reinterpret_cast<device float*>(in.ctx->cap + 16ul) + 10u * i;
            r[0] = o.x; r[1] = o.y; r[2] = o.z; r[3] = tmin; r[4] = d.x; r[5] = d.y; r[6] = d.z; r[7] = tmax;
            reinterpret_cast<device uint*>(r)[8] = flags; reinterpret_cast<device uint*>(r)[9] = mask;
        }
    }

    // what every shader of this ray sees
    RtIn h = in;
    h.WorldRayOrigin = o; h.WorldRayDirection = d; h.RayTmin = tmin; h.IncomingRayFlags = flags; h.payload = payload;

    // Candidates are the triangles that are not opaque. A hit group's any hit shader accepts or ignores each (what it
    // wrote to the payload stays either way); a group without one accepts.
    while (q.next()) {
        if (q.get_candidate_intersection_type() != intersection_type::triangle) continue;
        in.n_cand++;
        ulong rec = rt_hit_record(in, q.get_candidate_user_instance_id(), q.get_candidate_instance_id(), q.get_candidate_geometry_id(), sbt_off, sbt_stride);
        int any = rt_group(in, rec).y;
        if (any >= 0) {
            in.n_any++;
            h.RayTmax = h.HitT = q.get_candidate_triangle_distance();
            h.PrimitiveId = q.get_candidate_primitive_id(); h.GeometryIndex = q.get_candidate_geometry_id();
            h.InstanceId = h.InstanceIndex = q.get_candidate_instance_id();
            h.InstanceCustomIndex = q.get_candidate_user_instance_id() & 0xffffffu;
            h.bary = q.get_candidate_triangle_barycentric_coord();
            h.HitKind = q.is_candidate_triangle_front_facing() ? 0xFEu : 0xFFu;
            h.ObjectToWorld = q.get_candidate_object_to_world_transform(); h.WorldToObject = q.get_candidate_world_to_object_transform();
            h.ObjectRayOrigin = h.WorldToObject * float4(o, 1.0f); h.ObjectRayDirection = h.WorldToObject * float4(d, 0.0f);
            if (rt_run(any, h, rec, payload, size)) { in.n_ign++; continue; }
        }
        q.commit_triangle_intersection();
        if (flags & 4u) { q.abort(); break; }
    }

)";
static const char TRACE_END[] = R"(    if (q.get_committed_intersection_type() != intersection_type::triangle) {   // nothing hit: the miss shader
        ulong rec = in.ctx->miss + in.ctx->miss_stride * ulong(miss & 0xffffu);
        int m = rt_group(in, rec).z;
        h.RayTmax = h.HitT = tmax;
        in.n_miss++;
        if (m >= 0) rt_run(m, h, rec, payload, size);
        return;
    }
    if (flags & 8u) return;
    ulong rec = rt_hit_record(in, q.get_committed_user_instance_id(), q.get_committed_instance_id(), q.get_committed_geometry_id(), sbt_off, sbt_stride);
    int closest = rt_group(in, rec).x;
    if (closest < 0) return;
)";
static const char COMMITTED[] = R"(    h.RayTmax = h.HitT = q.get_committed_distance();
    h.PrimitiveId = q.get_committed_primitive_id(); h.GeometryIndex = q.get_committed_geometry_id();
    h.InstanceId = h.InstanceIndex = q.get_committed_instance_id();
    h.InstanceCustomIndex = q.get_committed_user_instance_id() & 0xffffffu;
    h.bary = q.get_committed_triangle_barycentric_coord();
    h.HitKind = q.is_committed_triangle_front_facing() ? 0xFEu : 0xFFu;
    h.ObjectToWorld = q.get_committed_object_to_world_transform(); h.WorldToObject = q.get_committed_world_to_object_transform();
    h.ObjectRayOrigin = h.WorldToObject * float4(o, 1.0f); h.ObjectRayDirection = h.WorldToObject * float4(d, 0.0f);
)";
static const char TRACE_TAIL[] = R"(    in.n_hit++;
    rt_run(closest, h, rec, payload, size);
}
)";
// the same ray into a hit object, and the run of its closest hit or miss shader later
static const char HIT_HEAD[] = R"(static void rt_hit_trace(thread RtIn& in, thread RtHitObj& ho, acceleration_structure<instancing> as, uint flags, uint mask, uint sbt_off, uint sbt_stride,
                         uint miss, float3 o, float tmin, float3 d, float tmax, thread void* payload, uint size) {
)";
static const char HIT_END[] = R"(    if (q.get_committed_intersection_type() != intersection_type::triangle) {
        h.RayTmax = h.HitT = tmax;
        rt_copy(ho.v, h); ho.state = 1u;
        ho.rec = in.ctx->miss + in.ctx->miss_stride * ulong(miss & 0xffffu);
        return;
    }
)";
static const char HIT_TAIL[] = R"(    rt_copy(ho.v, h); ho.state = 2u;
    ho.rec = rt_hit_record(in, q.get_committed_user_instance_id(), q.get_committed_instance_id(), q.get_committed_geometry_id(), sbt_off, sbt_stride);
}
static void rt_hit_run(thread RtIn& in, thread RtHitObj& ho, thread void* payload, uint size) {
    if (ho.state == 0u) return;
    int4 g = rt_group(in, ho.rec);
    int module = ho.state == 1u ? g.z : g.x;
    if (ho.state == 1u) in.n_miss++;
    if (module < 0) return;
    if (ho.state == 2u) in.n_hit++;
    RtIn h = in; rt_copy(h, ho.v);
    rt_run(module, h, ho.rec, payload, size);
}
)";

static const char KERNEL_HEAD[] = R"(// one kernel for every ray generation module: the raygen record's group (in GPU memory) picks the module
kernel void rt_main(device const RtSets& sets [[buffer(0)]], constant RtCtx& ctx [[buffer(1)]],
                    device const int4* groups [[buffer(2)]],
                    uint3 tid [[thread_position_in_grid]],
                    uint simd_size [[threads_per_simdgroup]], uint simd_lane [[thread_index_in_simdgroup]]) {
    if (tid.x >= ctx.size_x || tid.y >= ctx.size_y || tid.z >= ctx.size_z) return;
    RtIn in = {};
@HITARR@    in.LaunchId = tid; in.LaunchSize = uint3(ctx.size_x, ctx.size_y, ctx.size_z);
    in.sets = &sets; in.ctx = &ctx; in.groups = groups;
    in.gl_SubgroupSize = simd_size; in.gl_SubgroupInvocationID = simd_lane;
    ulong rec = ctx.raygen + 32;
    switch (rt_group(in, ctx.raygen).z) {
)";

// the kernel's end: this thread's work counts, summed per SIMD group, added to the trace's counters (RT_RN_RT_TIME=1)
static const char KERNEL_TAIL[] = R"(    if (ctx.stats) {
        device atomic_uint* st = reinterpret_cast<device atomic_uint*>(ctx.stats);
        uint v[6] = {simd_sum(in.n_ray), simd_sum(in.n_cand), simd_sum(in.n_any), simd_sum(in.n_ign), simd_sum(in.n_hit), simd_sum(in.n_miss)};
        if (simd_is_first()) for (uint i = 0; i < 6; i++) if (v[i]) atomic_fetch_add_explicit(&st[i], v[i], memory_order_relaxed);
    }
}
)";

static bool call_args(int k, const Mod &m, std::vector<std::string> &out, std::string &err) {
    static const std::regex set_p(R"((?:constant|device|const device) spvDescriptorSetBuffer(\d+)& \w+)");
    static const std::regex sub_p(R"(uint (gl_Subgroup(?:Size|InvocationID)))");
    static const std::regex rec_p(R"(((?:const )?device) (\w+)& rt_record)");
    for (auto &p : m.params) {
        std::smatch mm;
        if (std::regex_match(p, mm, set_p)) { out.push_back("*in.sets->s" + std::to_string(k) + "_" + mm[1].str()); continue; }
        if (std::regex_match(p, mm, sub_p)) { out.push_back("in." + mm[1].str()); continue; }
        if (std::regex_match(p, mm, rec_p)) {
            out.push_back("*reinterpret_cast<" + mm[1].str() + " m" + std::to_string(k) + "::" + mm[2].str() + "*>(rec)"); continue;
        }
        err = "entry parameter not handled: " + p;
        return false;
    }
    return true;
}

struct IdmRtGlue { std::vector<Mod> mods; uint32_t hits = 0; };   // hits: the most hit object records one module needs

extern "C" IdmRtGlue *idm_rt_glue_new(void) { return new IdmRtGlue(); }
extern "C" void idm_rt_glue_free(IdmRtGlue *g) { delete g; }

extern "C" int idm_rt_glue_add(IdmRtGlue *g, const IdmConvIn *in0, IdmConvOut *out, char **err) {
    *err = nullptr;
    memset(out, 0, sizeof *out);
    std::string e, stage;
    std::vector<uint32_t> spv;
    uint32_t hits = 0;
    if (!rewrite(in0->spirv, in0->words, spv, stage, hits, e)) { *err = dup("SPIR-V rewrite: " + e); return -1; }
    IdmConvIn in = *in0;
    in.spirv = spv.data(); in.words = spv.size(); in.stage = 2; in.rt = 1;   // RN_COMP
    if (idm_convert(&in, out)) { *err = dup(std::string("SPIRV-Cross: ") + (out->error ? out->error : "?")); return -1; }
    Mod m;
    int k = (int)g->mods.size();
    if (!module_msl(k, in.hash, out->msl, stage, m, e)) { *err = dup("glue: " + e); return -1; }
    std::vector<std::string> args;
    if (!call_args(k, m, args, e)) { *err = dup("glue: " + e); return -1; }
    g->mods.push_back(m);
    if (hits > g->hits) g->hits = hits;
    return k;
}

extern "C" char *idm_rt_glue_source(IdmRtGlue *g, char **err) {
    *err = nullptr;
    std::string s = PRELUDE, kernel = KERNEL_HEAD;
    const bool ho = g->hits != 0;
    replace_all(s, "@HITOBJ@", ho ? HITOBJ : ""); replace_all(s, "@HITS@", ho ? HITS : ""); replace_all(s, "@HITFN@", ho ? HITFN : "");
    replace_all(kernel, "@HITARR@", ho ? "    RtHitObj hits[" + std::to_string(g->hits) + "]; for (uint i = 0; i < " + std::to_string(g->hits) + "u; i++) hits[i].state = 0u;\n    in.hits = hits;\n" : "");
    for (auto &m : g->mods) s += m.text;
    // every module's argument buffers, 8 sets a module: member s<k>_<set> (rn_rt_set writes the addresses)
    s += "struct RtSets {\n";
    for (size_t k = 0; k < g->mods.size(); k++)
        for (uint32_t st = 0; st < 8; st++) {
            auto f = g->mods[k].sets.find(st);
            if (f != g->mods[k].sets.end())
                s += "    " + f->second + " m" + std::to_string(k) + "::spvDescriptorSetBuffer" + std::to_string(st) + "* s" + std::to_string(k) + "_" + std::to_string(st) + ";\n";
            else s += "    ulong s" + std::to_string(k) + "_" + std::to_string(st) + ";\n";
        }
    s += "};\n";
    std::string cases, rg;
    for (size_t k = 0; k < g->mods.size(); k++) {
        const Mod &m = g->mods[k];
        std::vector<std::string> args; std::string e;
        if (!call_args((int)k, m, args, e)) { *err = dup(e); return nullptr; }
        std::string a; for (auto &x : args) a += ", " + x;
        std::string ks = std::to_string(k);
        if (m.stage != "rgen") {
            s += "static inline void rt_fn_" + ks + "(thread RtVals& c, ulong rec, ulong sets) {\n    if (!sets) return;\n    RtHitIn in; rt_copy(in, c);\n"
                 "    in.payload = (thread void*)&c.payload; in.sets = reinterpret_cast<device const RtSets*>(sets);\n    m" + ks + "::entry(in" + a +
                 ");\n    c.ignored = in.ignored;\n}\n";
            cases += "    case " + ks + ": rt_fn_" + ks + "(c, rec, sets); break;\n";
        } else rg += "    case " + ks + ": m" + ks + "::entry(in, RtFnTab()" + a + "); break;\n";
    }
    s += "__attribute__((noinline)) static void rt_dispatch(int m, thread RtVals& c, ulong rec, ulong sets) {\n    switch (m) {\n" + cases +
         "    default: break;\n    }\n}\n";
    s += std::string(TRACE) + TRACE_HEAD + TRAVERSE + TRACE_END + COMMITTED + TRACE_TAIL;
    if (ho) s += std::string(HIT_HEAD) + TRAVERSE + HIT_END + COMMITTED + HIT_TAIL;
    s += kernel + rg + "    default: break;\n    }\n" + KERNEL_TAIL;
    return dup(s);
}
