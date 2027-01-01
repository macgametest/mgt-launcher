// Min/max samplers done in the shader: the pass over a converted Metal source (convert.cpp includes this; so does the
// the test program gmmpass.mm, which runs it over the games' saved sources). Needs ident(char) before it.
static const char *const MM_HELPERS =
    // Only the texels the filter gives a weight count (Vulkan: "with non-zero weights"; measured on an M5 Pro, whose GPU
    // follows the mode: at a texel's exact centre the one texel, 1/1024 of a texel off it still that one, 1/256 off it
    // two): a weight under 1/512 is none. An early build always took all four, which widened every reading at a texel's centre
    // by a texel (the games read their depth pyramid at centres).
    "static inline __attribute__((always_inline)) float4 idm_mm_level(texture2d<float> t, uint m, float2 uv, uint l) {\n"
    "    int2 hi = int2(int(t.get_width(l)), int(t.get_height(l))) - 1;\n"
    "    float2 f = uv * float2(hi + 1) - 0.5, fl = floor(f), w = f - fl;\n"
    "    int2 p = int2(fl);\n"
    "    int2 lo = clamp(select(p + 1, p, w < float2(1.0 - 1.0 / 512.0)), int2(0), hi);\n"   // the first column and row, where they have a weight
    "    int2 up = clamp(select(p, p + 1, w > float2(1.0 / 512.0)), int2(0), hi);\n"         // the second ones
    "    float4 a = t.read(uint2(lo), l), b = t.read(uint2(uint(up.x), uint(lo.y)), l);\n"
    "    float4 c = t.read(uint2(uint(lo.x), uint(up.y)), l), d = t.read(uint2(up), l);\n"
    "    return (m & 3u) == 1u ? min(min(a, b), min(c, d)) : max(max(a, b), max(c, d));\n"
    "}\n"
    "static inline __attribute__((always_inline)) float4 idm_mm_sample(texture2d<float> t, sampler s, uint m, float2 uv, float lod) {\n"
    "    if ((m & 3u) == 0u) return t.sample(s, uv, level(lod));\n"
    "    uint top = t.get_num_mip_levels() - 1u;\n"
    "    float l = clamp(lod, 0.0, float(top));\n"
    "    if ((m & 4u) == 0u) return idm_mm_level(t, m, uv, uint(l + 0.5));\n"
    "    uint l0 = uint(l);\n"
    "    float4 r = idm_mm_level(t, m, uv, l0);\n"
    "    if (l > float(l0)) { float4 q = idm_mm_level(t, m, uv, min(l0 + 1u, top)); r = (m & 3u) == 1u ? min(r, q) : max(r, q); }\n"
    "    return r;\n"
    "}\n";
static std::string mm_trim(const std::string &s) {
    size_t a = s.find_first_not_of(" \t\n"), b = s.find_last_not_of(" \t\n");
    return a == std::string::npos ? std::string() : s.substr(a, b - a + 1);
}
// the '(' a place is inside of (npos: none before the statement's start)
static size_t mm_open(const std::string &s, size_t at) {
    int d = 0;
    while (at > 0) {
        char ch = s[--at];
        if (ch == ')') d++;
        else if (ch == '(') { if (!d) return at; d--; }
        else if (ch == ';' || ch == '{' || ch == '}') break;
    }
    return std::string::npos;
}
// "<type> <name>" as a function's parameter (after '(' or ',', before ',' or ')'): the name's place and end, or false
static bool mm_param(const std::string &s, size_t q, size_t type_len, size_t *nb, size_t *ne) {
    if (q > 0 && ident(s[q - 1])) return false;
    *nb = q + type_len; *ne = *nb;
    while (*ne < s.size() && ident(s[*ne])) (*ne)++;
    if (*ne == *nb || (s[*ne] != ',' && s[*ne] != ')')) return false;
    size_t b = q;
    while (b > 0 && s[b - 1] == ' ') b--;
    return b > 0 && (s[b - 1] == '(' || s[b - 1] == ',');
}
static uint32_t minmax_pass(std::string &msl) {
    const size_t npos = std::string::npos;
    struct Member { uint32_t set, id; };
    struct SetInfo { bool table, need; uint32_t maxid; } si[8] = {};
    std::map<std::string, Member> member;       // the set structs' samplers
    std::set<std::string> samplers, tex2d, takes;   // every sampler's name, every 2D float texture's, functions that take a sampler
    for (size_t at = msl.find("struct spvDescriptorSetBuffer"); at != npos; at = msl.find("struct spvDescriptorSetBuffer", at + 1)) {
        uint32_t s = (uint32_t)strtoul(msl.c_str() + at + 29, nullptr, 10);
        size_t open = msl.find("{\n", at), close = msl.find("\n};", at);
        if (open == npos || close == npos || s >= 8) continue;
        for (size_t p = open + 2; p < close; ) {
            size_t e = msl.find('\n', p);
            if (e == npos || e > close) e = close;
            std::string line = msl.substr(p, e - p);
            p = e + 1;
            size_t idp = line.find(" [[id(");
            if (idp == npos) continue;
            uint32_t id = (uint32_t)strtoul(line.c_str() + idp + 6, nullptr, 10);
            if (id > si[s].maxid) si[s].maxid = id;
            size_t nb = idp;
            while (nb > 0 && ident(line[nb - 1])) nb--;
            std::string name = line.substr(nb, idp - nb), type = mm_trim(line.substr(0, nb));
            if (name == "spvBufferSizeConstants") si[s].table = true;
            else if (type == "sampler" && !name.empty()) { member[name] = {s, id}; samplers.insert(name); }
            else if (type == "texture2d<float>" && !name.empty()) tex2d.insert(name);
        }
    }
    if (member.empty()) return 0;
    size_t nb, ne;
    for (size_t q = msl.find("sampler "); q != npos; q = msl.find("sampler ", q + 1)) {
        if (!mm_param(msl, q, 8, &nb, &ne)) continue;
        size_t o = mm_open(msl, q), fb = o;
        while (o != npos && fb > 0 && ident(msl[fb - 1])) fb--;
        if (o == npos || fb == o) continue;
        takes.insert(msl.substr(fb, o - fb));
        samplers.insert(msl.substr(nb, ne - nb));
    }
    for (size_t q = msl.find("texture2d<float> "); q != npos; q = msl.find("texture2d<float> ", q + 1))
        if (mm_param(msl, q, 17, &nb, &ne)) tex2d.insert(msl.substr(nb, ne - nb));
    // a sampler written as an argument: its mode ("" if it is none we know)
    auto mode_of = [&](const std::string &a) -> std::string {
        if (!a.compare(0, 16, "spvDescriptorSet")) {
            char *e;
            uint32_t s = (uint32_t)strtoul(a.c_str() + 16, &e, 10);
            if (*e != '.' || s >= 8) return "";
            auto m = member.find(e + 1);
            if (m == member.end() || m->second.set != s) return "";
            si[s].need = true;
            return "spvDescriptorSet" + std::to_string(s) + ".spvBufferSizeConstants[" + std::to_string(m->second.id) + "]";
        }
        return samplers.count(a) ? a + "_mm" : "";
    };
    // the samples: <texture>.sample(<sampler>, <where>, level(<lod>))
    uint32_t n = 0;
    for (size_t q = msl.find(".sample("); q != npos; q = msl.find(".sample(", q + 1)) {
        size_t rb = q;
        while (rb > 0 && (ident(msl[rb - 1]) || msl[rb - 1] == '.')) rb--;
        std::string recv = msl.substr(rb, q - rb);
        size_t dot = recv.rfind('.');
        if (!tex2d.count(dot == npos ? recv : recv.substr(dot + 1))) continue;
        size_t open = q + 7, close = npos;
        std::vector<std::string> args;
        int d = 0;
        size_t a = open + 1;
        for (size_t i = open + 1; i < msl.size(); i++) {
            char ch = msl[i];
            if (ch == '(' || ch == '[' || ch == '{') d++;
            else if (ch == ')' || ch == ']' || ch == '}') { if (!d) { close = i; break; } d--; }
            else if (ch == ',' && !d) { args.push_back(mm_trim(msl.substr(a, i - a))); a = i + 1; }
            else if (ch == ';') break;
        }
        if (close == npos) continue;
        args.push_back(mm_trim(msl.substr(a, close - a)));
        if (args.size() != 3 || args[2].size() < 8 || args[2].compare(0, 6, "level(") || args[2].back() != ')') continue;
        std::string mode = mode_of(args[0]);
        if (mode.empty()) continue;
        std::string rep = "idm_mm_sample(" + recv + ", " + args[0] + ", " + mode + ", " + args[1] + ", " + args[2].substr(6, args[2].size() - 7) + ")";
        msl.replace(rb, close + 1 - rb, rep);
        q = rb;
        n++;
    }
    if (!n) return 0;
    // a sampler handed to a function that takes one: its mode after it
    for (const std::string &x : samplers)
        for (size_t q = msl.find(x); q != npos; q = msl.find(x, q + 1)) {
            size_t end = q + x.size();
            if ((q > 0 && ident(msl[q - 1])) || end >= msl.size() || (msl[end] != ',' && msl[end] != ')')) continue;
            size_t ab = q;
            if (q > 0 && msl[q - 1] == '.') {
                ab = q - 1;
                while (ab > 0 && ident(msl[ab - 1])) ab--;
                if (msl.compare(ab, 16, "spvDescriptorSet")) continue;
            }
            size_t b = ab;
            while (b > 0 && msl[b - 1] == ' ') b--;
            if (b == 0 || (msl[b - 1] != '(' && msl[b - 1] != ',')) continue;
            size_t o = mm_open(msl, ab), fb = o;
            while (o != npos && fb > 0 && ident(msl[fb - 1])) fb--;
            if (o == npos || fb == o || (fb > 0 && msl[fb - 1] == '.') || !takes.count(msl.substr(fb, o - fb))) continue;
            std::string mode = mode_of(msl.substr(ab, end - ab));
            if (mode.empty()) continue;
            msl.insert(end, ", " + mode);
        }
    for (size_t q = msl.find("sampler "); q != npos; q = msl.find("sampler ", q + 1))
        if (mm_param(msl, q, 8, &nb, &ne)) msl.insert(ne, ", uint " + msl.substr(nb, ne - nb) + "_mm");
    // the table, in a set that has none yet
    for (uint32_t s = 0; s < 8; s++) {
        if (!si[s].need || si[s].table) continue;
        size_t at = msl.find("struct spvDescriptorSetBuffer" + std::to_string(s) + "\n"), close = at == npos ? npos : msl.find("\n};", at);
        if (close == npos) return n;   // (the source then does not compile: shader.m converts it again without this)
        msl.insert(close, "\n    constant uint* spvBufferSizeConstants [[id(" + std::to_string(si[s].maxid + 1) + ")]];");
    }
    size_t at = msl.find("using namespace metal;\n");
    if (at != npos) msl.insert(at + 23, std::string("\n") + MM_HELPERS);
    return n;
}
