// compare-converter.sh: converts SPIR-V files with the converter it is linked with and prints, for each and for each way
// of converting it, what the driver gets: a sum of the Metal source and one of everything else. No Metal, no driver.
// converted <list of files>  (CONVERTED_DUMP=<folder>: the Metal sources there)
#include "conv.h"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <sstream>
#include <string>
#include <vector>
static uint64_t sum(const void *p, size_t n, uint64_t h = 1469598103934665603ull) {
    for (size_t i = 0; i < n; i++) h = (h ^ ((const uint8_t *)p)[i]) * 1099511628211ull;
    return h;
}
extern "C" void idm_convert_minmax(int on);
#ifdef CONVERTED_SPLIT   // the cache in a file of its own (convcache.cpp): without it, idm_convert is the converter
int idm_convert_run(const IdmConvIn *in, IdmConvOut *o);
extern "C" int idm_convert(const IdmConvIn *in, IdmConvOut *o) { return idm_convert_run(in, o); }
#endif
static std::string rest(const IdmConvOut &o) {   // by name: the structure may have grown between the two
    std::ostringstream s;
    s << o.push_index << ' ' << o.nv << ' ' << o.draw_index << ' ' << o.frag_size << ' ' << o.per_vertex << ' ' << o.minmax << ' ' << o.unparsed << ' '
      << o.widened << ' ' << o.draw_id << ' ' << o.draw_info << ' ' << o.rq_fields << ' ' << o.guarded << ' ' << o.guard_left << ' ' << o.nkonst;
    for (int i = 0; i < 8; i++) s << ' ' << o.set_index[i] << ' ' << o.set_size[i];
    for (int i = 0; i < 3; i++) s << ' ' << o.wg[i];
    for (uint32_t i = 0; i < o.nkonst; i++) s << ' ' << o.konst[i].id << o.konst[i].type << o.konst[i].value;
    for (uint32_t i = 0; i < o.nfield; i++) s << ' ' << (int)o.field[i].set << o.field[i].kind << o.field[i].binding << ' ' << o.field[i].offset << ' ' << o.field[i].count;
    return s.str();
}
int main(int argc, char **argv) {
    std::ifstream list(argc > 1 ? argv[1] : "/dev/null");
    const char *dump = getenv("CONVERTED_DUMP");
    // bindings with many descriptors, for shaders that declare an array smaller than its binding or without a size
    std::vector<IdmConvBind> big;
    for (uint32_t s = 0; s < 4; s++) for (uint32_t b = 0; b < 64; b++) big.push_back({s, b, 4096, 0});
    for (std::string path; std::getline(list, path);) {
        std::ifstream f(path, std::ios::binary);
        std::string b((std::istreambuf_iterator<char>(f)), {});
        std::vector<uint32_t> w(b.size() / 4); memcpy(w.data(), b.data(), w.size() * 4);
        if (w.size() < 5 || w[0] != 0x07230203) continue;
        uint64_t hash = sum(w.data(), w.size() * 4);
        for (size_t i = 5; i < w.size() && (w[i] >> 16); i += w[i] >> 16) {
            if ((w[i] & 0xffff) != 15) continue;   // OpEntryPoint
            uint32_t m = w[i + 1]; std::string entry = (const char *)&w[i + 3];
            int stage = m == 0 ? 0 : m == 4 ? 1 : m == 5 ? 2 : m == 5267 || m == 5364 ? 3 : m == 5268 || m == 5365 ? 4 : m >= 5313 && m <= 5318 ? 5 : -1;
            if (stage < 0) continue;
            for (int way = 0; way < 6; way++) {   // plain; large bindings; min/max samplers on; both; first stage; no write guard
                if (way == 4 && stage != 3 && stage != 4) continue;
                setenv("IDM_WRITE_GUARD", way == 5 ? "0" : "1", 1);
                idm_convert_minmax(way == 2 || way == 3);
                bool many = way == 1 || way == 3;
                IdmConvIn in = {w.data(), w.size(), hash, entry.c_str(), stage, many ? big.data() : nullptr, many ? (uint32_t)big.size() : 0, nullptr, 0, 0, way == 4};
                IdmConvOut o; char *err = nullptr; int bad;
                IdmRtGlue *g = nullptr;
                if (stage == 5) { g = idm_rt_glue_new(); bad = idm_rt_glue_add(g, &in, &o, &err) < 0; }   // (a ray tracing stage: as rtprog.m)
                else bad = idm_convert(&in, &o);
                if (bad) printf("%016llx %s %d way %d: not converted: %.120s\n", (unsigned long long)hash, entry.c_str(), stage, way, err ? err : o.error ? o.error : "?");
                else {
                    std::string r = rest(o);
                    printf("%016llx %s %d way %d: source %016llx rest %016llx\n", (unsigned long long)hash, entry.c_str(), stage, way,
                           (unsigned long long)sum(o.msl, strlen(o.msl)), (unsigned long long)sum(r.data(), r.size()));
                    if (dump) { char p[1200]; snprintf(p, sizeof p, "%s/%016llx-%s-%d-%d.metal", dump, (unsigned long long)hash, entry.c_str(), stage, way);
                                std::ofstream(p) << o.msl << "\n// " << r << "\n"; }
                }
                fflush(stdout);
                if (g) idm_rt_glue_free(g);
                if (!bad) idm_convert_free(&o);
            }
        }
    }
}
