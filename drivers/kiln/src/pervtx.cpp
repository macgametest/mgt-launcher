// The values of a triangle's three corners in a fragment shader (VK_KHR_ / VK_NV_fragment_shader_barycentric's
// PerVertexKHR inputs), which SPIRV-Cross does not translate ("PerVertexKHR decoration is not supported in MSL").
// Metal 4.0 has them: an input of the type vertex_value<T>, read with get(vertex_index::first), second, third; the bits
// arrive as the vertex shader wrote them, in Vulkan's order. Indiana Jones and the Great Circle's NVIDIA shaders pack
// several numbers into each corner's float.
//
// In the SPIR-V (idm_per_vertex): the input "T v[3]" becomes a private array, filled where the entry point starts from
// one plain input through three functions, v[k] = idm_vtx<k>(input). In the Metal source (idm_per_vertex_msl): that
// input's member gets the type vertex_value<T>, and the functions an overload that takes it. The source then needs
// Metal language 4.0 (shader.m).
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <map>
#include <regex>
#include <set>
#include <string>
#include <vector>

typedef std::vector<uint32_t> Ins;
static uint32_t op(const Ins &i) { return i[0] & 0xffff; }
static Ins mk(uint32_t o, std::vector<uint32_t> ops) { ops.insert(ops.begin(), (uint32_t)(ops.size() + 1) << 16 | o); return ops; }
static Ins name_of(uint32_t id, const std::string &s) {
    std::vector<uint32_t> w(1 + s.size() / 4 + 1, 0);
    w[0] = id; memcpy(&w[1], s.c_str(), s.size());
    return mk(5, w);
}
enum { SC_INPUT = 1, SC_PRIVATE = 6, DEC_LOCATION = 30, DEC_COMPONENT = 31, DEC_PERVERTEX = 5285 };

// Empty: no such input, or a use of one this does not know (SPIRV-Cross then names the decoration). n: inputs changed
std::vector<uint32_t> idm_per_vertex(const uint32_t *code, size_t words, const char *entry, uint32_t &n) {
    n = 0;
    if (words < 5) return {};
    std::vector<Ins> ins;
    for (size_t i = 5; i < words;) {
        uint32_t k = code[i] >> 16;
        if (!k || i + k > words) return {};
        ins.emplace_back(code + i, code + i + k); i += k;
    }
    struct Pv { uint32_t elem = 0, arr = 0, in = 0; std::vector<Ins> dec; };
    std::map<uint32_t, Pv> pv;                       // the inputs, by variable
    std::map<uint32_t, Ins> type;
    std::map<uint32_t, uint32_t> konst;
    uint32_t entry_fn = 0, U = 0;
    for (auto &i : ins) {
        uint32_t o = op(i);
        if (o == 71 && i.size() == 3 && i[2] == DEC_PERVERTEX) pv[i[1]];
        if (o >= 19 && o <= 39 && i.size() >= 2) { type[i[1]] = i; if (o == 21 && i[2] == 32 && !i[3]) U = i[1]; }
        if (o == 43 && i.size() >= 4) konst[i[2]] = i[3];
        if (o == 15 && i[1] == 4 && !strcmp((const char *)&i[3], entry)) entry_fn = i[2];
    }
    if (pv.empty() || !entry_fn) return {};
    for (auto &i : ins) {
        if (op(i) != 59 || !pv.count(i[2])) continue;
        Pv &p = pv[i[2]];
        auto pt = type.find(i[1]);
        if (i[3] != SC_INPUT || pt == type.end() || op(pt->second) != 32) return {};
        auto at = type.find(pt->second[3]);
        if (at == type.end() || op(at->second) != 28 || konst[at->second[3]] != 3) return {};   // an array of three
        auto et = type.find(at->second[2]);
        if (et == type.end() || op(et->second) < 21 || op(et->second) > 23) return {};          // of numbers or vectors
        p.arr = at->first; p.elem = et->first;
    }
    for (auto &p : pv) if (!p.second.elem) return {};
    // pointers into them: access chains (and chains on those); any other use than a chain or a load is not known here
    std::map<uint32_t, uint32_t> into;               // chain result -> the type it points to
    for (auto &i : ins) {
        uint32_t o = op(i);
        if (o == 5 || o == 6 || o == 15 || o == 59 || o == 61) continue;
        if (o == 71 && pv.count(i[1])) { if (i[2] == DEC_LOCATION || i[2] == DEC_COMPONENT) pv[i[1]].dec.push_back(i); continue; }
        if ((o == 65 || o == 66) && i.size() >= 4 && (pv.count(i[3]) || into.count(i[3]))) { into[i[2]] = type[i[1]][3]; continue; }
        // a call or a store with the pointer: not seen
        if (o == 57) { for (size_t k = 4; k < i.size(); k++) if (pv.count(i[k]) || into.count(i[k])) return {}; }
        if (o == 83 && (pv.count(i[3]) || into.count(i[3]))) return {};   // OpCopyObject
    }
    uint32_t bound = code[3];
    std::vector<Ins> names, decs, globals, funcs, prologue;
    if (!U) { U = bound++; globals.push_back(mk(21, {U, 32, 0})); }
    uint32_t index[3];
    for (uint32_t k = 0; k < 3; k++) { index[k] = bound++; globals.push_back(mk(43, {U, index[k], k})); }
    std::map<uint32_t, uint32_t> priv, inp;          // pointer types by what they point to
    auto ptr = [&](std::map<uint32_t, uint32_t> &m, uint32_t sc, uint32_t t) {
        uint32_t &p = m[t];
        if (!p) { p = bound++; globals.push_back(mk(32, {p, sc, t})); }
        return p;
    };
    struct Fn { uint32_t fn[3]; };
    std::map<uint32_t, Fn> fns;                      // idm_vtx0..2, by element type
    for (auto &v : pv) {
        Pv &p = v.second;
        if (!fns.count(p.elem)) {
            Fn f; uint32_t ft = bound++;
            globals.push_back(mk(33, {ft, p.elem, p.elem}));
            for (uint32_t k = 0; k < 3; k++) {
                uint32_t a = bound++; f.fn[k] = bound++;
                funcs.push_back(mk(54, {p.elem, f.fn[k], 0, ft})); funcs.push_back(mk(55, {p.elem, a}));
                funcs.push_back(mk(248, {bound++})); funcs.push_back(mk(254, {a})); funcs.push_back(mk(56, {}));
                names.push_back(name_of(f.fn[k], "idm_vtx" + std::to_string(k)));
            }
            fns[p.elem] = f;
        }
        p.in = bound++;
        ptr(inp, SC_INPUT, p.elem); ptr(priv, SC_PRIVATE, p.arr); ptr(priv, SC_PRIVATE, p.elem);
        names.push_back(name_of(p.in, "idmpv" + std::to_string(v.first)));
        for (auto d : p.dec) { d[1] = p.in; decs.push_back(d); }
        for (uint32_t k = 0; k < 3; k++) {
            uint32_t l = bound++, r = bound++, c = bound++;
            prologue.push_back(mk(61, {p.elem, l, p.in}));
            prologue.push_back(mk(57, {p.elem, r, fns[p.elem].fn[k], l}));
            prologue.push_back(mk(65, {priv[p.elem], c, v.first, index[k]}));
            prologue.push_back(mk(62, {c, r}));
        }
    }
    for (auto &c : into) ptr(priv, SC_PRIVATE, c.second);
    for (auto &v : pv) globals.push_back(mk(59, {inp[v.second.elem], v.second.in, SC_INPUT}));
    std::vector<uint32_t> out(code, code + 5);
    auto put = [&](const Ins &w) { out.insert(out.end(), w.begin(), w.end()); };
    auto put_all = [&](const std::vector<Ins> &v) { for (auto &w : v) put(w); };
    bool named = false, decorated = false, placed = false, in_entry = false, started = false, filled = false;
    for (auto i : ins) {
        uint32_t o = op(i);
        bool annotation = (o >= 71 && o <= 75) || o == 332 || o == 5632 || o == 5633;
        if (!named && (annotation || (o >= 19 && o <= 52) || o == 54)) { put_all(names); named = true; }
        if (!decorated && ((o >= 19 && o <= 52) || o == 59 || o == 54)) { put_all(decs); decorated = true; }
        if (o == 54) { if (!placed) { put_all(globals); placed = true; } in_entry = i[2] == entry_fn; started = false; }
        if (o == 71 && pv.count(i[1])) continue;     // the private array has no decoration
        if (o == 15 && i[2] == entry_fn) {           // the interface: the plain inputs too (the arrays stay listed: globals)
            for (auto &v : pv) i.push_back(v.second.in);
            i[0] = (uint32_t)i.size() << 16 | 15;
        }
        if (o == 59 && pv.count(i[2])) {             // after the new types: with the variables before the first function
            globals.push_back(mk(59, {priv[pv[i[2]].arr], i[2], SC_PRIVATE}));
            continue;
        }
        if ((o == 65 || o == 66) && into.count(i[2])) i[1] = priv[into[i[2]]];
        if (in_entry && !filled && started && o != 59 && o != 8 && o != 317) { put_all(prologue); filled = true; }
        if (in_entry && o == 248) started = true;
        put(i);
    }
    put_all(funcs);
    if (!named || !decorated || !placed || !filled) return {};
    out[3] = bound;
    n = (uint32_t)pv.size();
    return out;
}

// the Metal source of such a shader: false when a part is not where it should be
bool idm_per_vertex_msl(std::string &msl, uint32_t n) {
    // "    float idmpv1997 [[user(locn25_1)]];" -> "    vertex_value<float> idmpv1997 [[user(locn25_1)]];"
    static const std::regex member(R"(^(\s+)(\w+) (idmpv\d+) \[\[(user\(\w+\))[^\]]*\]\];$)");
    std::string o; size_t p = 0; uint32_t found = 0;
    while (p < msl.size()) {
        size_t e = msl.find('\n', p); if (e == std::string::npos) e = msl.size();
        std::string line = msl.substr(p, e - p);
        std::smatch m;
        if (line.find(" idmpv") != std::string::npos && std::regex_match(line, m, member)) {
            line = m[1].str() + "vertex_value<" + m[2].str() + "> " + m[3].str() + " [[" + m[4].str() + "]];"; found++;
        }
        o += line; if (e < msl.size()) o += "\n";
        p = e + 1;
    }
    const std::string head = "using namespace metal;\n";
    size_t at = o.find(head);
    if (found != n || at == std::string::npos) return false;
    o.insert(at + head.size(),
             "\ntemplate<typename T> static inline __attribute__((always_inline)) T idm_vtx0(vertex_value<T> v) { return v.get(vertex_index::first); }\n"
             "template<typename T> static inline __attribute__((always_inline)) T idm_vtx1(vertex_value<T> v) { return v.get(vertex_index::second); }\n"
             "template<typename T> static inline __attribute__((always_inline)) T idm_vtx2(vertex_value<T> v) { return v.get(vertex_index::third); }\n");
    msl.swap(o);
    return true;
}
