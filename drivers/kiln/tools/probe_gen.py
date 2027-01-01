#!/usr/bin/env python3
"""Kiln's probe tables (IDM_PROBE=1, icd.m), made at build from the Vulkan registry Kiln is compiled against.

Usage: probe_gen.py <Vulkan-Headers folder>  > probe_gen.h
       probe_gen.py <Vulkan-Headers folder> results  > trace_gen.h   (IDM_TRACE=1, trace.m)
- probe_exts: every device extension the registry supports for Vulkan (name, spec version)
- probe_feats: every structure that extends VkPhysicalDeviceFeatures2 and holds only VkBool32 fields after sType and
  pNext, and that vulkan_core.h defines (sType, size, name, field names)
- probe_core: the field names of VkPhysicalDeviceFeatures
- probe_stypes: every structure's sType and name that vulkan_core.h defines (the log of structures Kiln skips)
"""
import sys
import xml.etree.ElementTree as ET

root = sys.argv[1]
reg = ET.parse(f"{root}/registry/vk.xml").getroot()
if len(sys.argv) > 2 and sys.argv[2] == "results":
    # the commands that return a VkResult (aliases too), sorted for bsearch
    res, alias = set(), {}
    for c in reg.find("commands").findall("command"):
        if c.get("alias"):
            alias[c.get("name")] = c.get("alias")
        elif c.findtext("proto/type") == "VkResult":
            res.add(c.findtext("proto/name"))
    res |= {a for a, t in alias.items() if t in res}
    print("// made by drivers/kiln/tools/probe_gen.py from the Vulkan registry (IDM_TRACE=1); do not edit")
    print("#pragma once")
    print("static const char *const trace_result_cmds[] = {")
    print("\n".join(f'    "{n}",' for n in sorted(res)))
    print("};")
    sys.exit(0)
core_h = open(f"{root}/include/vulkan/vulkan_core.h").read()


def members(t):
    return [(m.findtext("type"), m.findtext("name"), m.get("values")) for m in t.findall("member")
            if m.get("api") in (None, "vulkan")]


exts = []
for e in reg.find("extensions").findall("extension"):
    if e.get("type") != "device" or "vulkan" not in (e.get("supported") or "").split(","):
        continue
    spec = None
    for r in e.findall("require"):
        for en in r.findall("enum"):
            if en.get("name", "").endswith("_SPEC_VERSION") and en.get("value"):
                spec = en.get("value")
    exts.append((e.get("name"), int(spec) if spec and spec.isdigit() else 1))

feats, core, stypes = [], [], []
for t in reg.find("types").findall("type"):
    if t.get("category") != "struct" or t.get("alias"):
        continue
    name = t.get("name")
    ms = members(t)
    if ms and ms[0][1] == "sType" and ms[0][2] and f"{ms[0][2]} =" in core_h and f"typedef struct {name} {{" in core_h:
        stypes.append((ms[0][2], name))
    if name == "VkPhysicalDeviceFeatures":
        core = [n for ty, n, _ in ms]
        continue
    if "VkPhysicalDeviceFeatures2" not in (t.get("structextends") or "").split(","):
        continue
    if len(ms) < 3 or ms[0][1] != "sType" or ms[1][1] != "pNext" or not ms[0][2]:
        continue
    if any(ty != "VkBool32" for ty, _, _ in ms[2:]) or f"typedef struct {name} {{" not in core_h:
        continue
    if f"{ms[0][2]} =" not in core_h:
        continue
    feats.append((ms[0][2], name, [n for _, n, _ in ms[2:]]))

out = ["// made by drivers/kiln/tools/probe_gen.py from the Vulkan registry (IDM_PROBE=1); do not edit", "#pragma once"]
out.append("static const VkExtensionProperties probe_exts[] = {")
out += [f'    {{"{n}", {v}}},' for n, v in exts]
out.append("};")
out.append("typedef struct ProbeFeat { VkStructureType s; size_t size; const char *name; const char *const *field; uint32_t nfield; } ProbeFeat;")
for i, (_, _, fields) in enumerate(feats):
    out.append(f"static const char *const probe_f{i}[] = {{" + ", ".join(f'"{f}"' for f in fields) + "};")
out.append("static const ProbeFeat probe_feats[] = {")
for i, (stype, name, fields) in enumerate(feats):
    out.append(f'    {{{stype}, sizeof({name}), "{name}", probe_f{i}, {len(fields)}}},')
out.append("};")
out.append("static const char *const probe_core[] = {" + ", ".join(f'"{n}"' for n in core) + "};")
out.append("typedef struct ProbeStype { VkStructureType s; const char *name; } ProbeStype;")
out.append("static const ProbeStype probe_stypes[] = {")
out += [f'    {{{st}, "{n}"}},' for st, n in stypes]
out.append("};")
print("\n".join(out))
