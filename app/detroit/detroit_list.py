#!/usr/bin/env python3
"""Makes the pipeline list of Detroit: Become Human for the offline shader builder (app/detroit/detroit_build.c)
from a recording of the game's full pass (logging layer, MGT_VKLOG_RECORD).

The list says, per pipeline, which two shaders (by SHA-256 of their SPIR-V, first 16 bytes) and which settings the
game asks the driver for. It holds no shader code: the builder reads the shaders from the game's own files.

  detroit_list.py <vkrec-*.jsonl> [more recordings ...] <out.bin>

Order: first the pipelines of the game's shader step of the first recording (made with its per-thread caches), in the
order the game made them; then, appended, every other graphics pipeline of all recordings (the ones the game makes
at start and in play with its first cache: 221 more in the first full recording); then the compute pipelines. So a
list made from more recordings keeps the earlier entries where they were, and a build made from the shorter list
stays valid: only the added entries have to be built.

Format of <out.bin> (little-endian), read by detroit_build.c:
  "MGTDPL2\\0", u32 counts: extensions, shaders, set layouts, pipeline layouts, render passes, templates, pipelines
  extensions: u32 length + bytes each; 55 bytes: the enabled VkPhysicalDeviceFeatures; 20 bytes: descriptor indexing
  shaders: 16-byte SHA + u32 SPIR-V size + u32 stage (1 vertex, 16 fragment)
  set layout: u32 flags, u32 bindings, then per binding u32 binding, type, count, stages, binding flags
  pipeline layout: u32 sets, u32 set layout index each
  render pass: u32 attachments, 9 x i32 each (flags, format, samples, load, store, stencil load, stencil store,
               initial, final); u32 colour references, (u32 attachment, u32 layout) each; u32 has depth, the same pair
  template: see write_template
  pipeline: u32 vertex shader, u32 fragment shader (0xFFFFFFFF none), u32 pipeline layout, u32 template
  then "CPL1", u32 compute pipelines, each u32 shader (stage 32 in the shader table), u32 pipeline layout
"""
import collections, json, struct, sys

NONE = 0xFFFFFFFF


def canon(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"))


def main():
    recordings, out_path = sys.argv[1:-1], sys.argv[-1]
    device = None
    pipelines = collections.OrderedDict()
    computes = collections.OrderedDict()
    interned = {name: collections.OrderedDict() for name in ("shader", "set", "layout", "rp", "template")}
    later, later_compute = [], []

    def intern(kind, key, value=None):
        table = interned[kind]
        if key not in table:
            table[key] = (len(table), value if value is not None else key)
        return table[key][0]

    def add(item):
        """One resolved graphics pipeline into the tables; the order of the interning is the list's order."""
        stages, rp_text, template, layout_sets = item
        shaders = {stage: intern("shader", sha, (sha, size, stage)) for stage, sha, size in stages}
        template = dict(template, rp=intern("rp", rp_text))
        layout = intern("layout", canon([intern("set", text) for text in layout_sets]))
        pipelines[(shaders[1], shaders.get(16, NONE), layout, intern("template", canon(template)))] = True

    refused = total = outside = 0
    for number, recording in enumerate(recordings):
        modules, set_layouts, layouts, passes = {}, {}, {}, {}
        first_cache = None
        for line in open(recording):
            try:
                row = json.loads(line)
            except ValueError:
                continue
            kind = row["k"]
            if kind == "cache" and first_cache is None:
                first_cache = row["h"]
            elif kind == "device" and device is None:
                device = row
            elif kind == "module":
                modules[row["h"]] = (row["sha"], row["size"])
            elif kind == "setlayout":
                assert not any(binding["imm"] for binding in row["bindings"]), "immutable samplers are not in the format"
                set_layouts[row["h"]] = canon({"flags": row["flags"], "bindings": [[b["b"], b["type"], b["count"], b["stages"], b["bflags"]] for b in row["bindings"]]})
            elif kind == "layout":
                assert not row["push"] and not row["next"], "push constants are not in the format"
                layouts[row["h"]] = canon([set_layouts[h] for h in row["sets"]])
            elif kind == "renderpass":
                assert row["v"] == 1 and not row["next"] and not row["deps"] and len(row["subpasses"]) == 1 and not row["flags"]
                sub = row["subpasses"][0]
                assert not sub["in"] and not sub["resolve"] and not sub["preserve"] and sub["bind"] == 0 and not sub["flags"]
                passes[row["h"]] = canon({"atts": row["atts"], "color": sub["color"], "depth": sub["depth"]})
            elif kind == "cp":
                stage = row["stage"]
                assert stage["stage"] == 32 and stage["name"] == "main" and stage["spec"] is None and not stage["next"] and not stage["flags"]
                assert not row["next"] and row["flags"] == 0
                later_compute.append((modules[stage["module"]], json.loads(layouts[row["layout"]])))
            elif kind == "gp":
                in_step = number == 0 and row["cache"] != first_cache
                if in_step:
                    total += 1
                    refused += row["r"] != 0
                else:
                    outside += 1
                assert not row["next"] and row["flags"] == 0 and row["base"] == "0x0" and row["tess"] is None and row["subpass"] == 0
                stages = []
                for stage in row["stages"]:
                    assert stage["name"] == "main" and stage["spec"] is None and not stage["next"] and not stage["flags"]
                    sha, size = modules[stage["module"]]
                    stages.append((stage["stage"], sha, size))
                assert {s[0] for s in stages} <= {1, 16} and any(s[0] == 1 for s in stages)
                rp = json.loads(passes[row["rp"]])
                color_used = any(ref[0] != NONE for ref in rp["color"])
                depth_used = bool(rp["depth"]) and rp["depth"][0] != NONE
                vi, rs, ms, vp = row["vi"], row["rs"], row["ms"], row["vp"]
                assert not vi["div"] and not vi["next"] and not rs["next"] and not rs["discard"]
                assert vp and vp["viewports"] == 1 and vp["scissors"] == 1 and not vp["next"]
                assert ms and ms["samples"] == 1 and ms["mask"] is None and not ms["a2c"] and not ms["a2o"] and not ms["next"]
                ds = row["ds"] if depth_used else None
                cb = row["cb"] if color_used else None
                assert ds is None or not ds["next"]
                assert cb is None or not cb["next"]
                template = {"vi": [vi["bindings"], vi["attrs"]], "ia": row["ia"],
                            "rs": [rs["clamp"], rs["poly"], rs["cull"], rs["front"], rs["bias"], rs["biasv"], rs["width"]],
                            "ds": ds and [ds["test"], ds["write"], ds["op"], ds["bounds"], ds["stencil"], ds["front"], ds["back"], ds["range"]],
                            "cb": cb and [cb["logic"], cb["lop"], cb["atts"], cb["const"]], "dyn": row["dyn"],
                            "ms": [ms["shading"], ms["min"]]}
                item = (stages, passes[row["rp"]], template, json.loads(layouts[row["layout"]]))
                if in_step:
                    add(item)
                else:
                    later.append(item)
    in_step_count = len(pipelines)
    for item in later:
        add(item)
    for (sha, size), layout_sets in later_compute:
        computes[(intern("shader", sha, (sha, size, 32)), intern("layout", canon([intern("set", text) for text in layout_sets])))] = True

    out = bytearray(b"MGTDPL2\0")
    extensions = device["extensions"]
    features = device["features"]
    indexing = next((bits for stype, bits in device["chain"] if stype == 1000161001), "")
    assert len(features) == 55 and len(indexing) in (0, 20)
    out += struct.pack("<7I", len(extensions), len(interned["shader"]), len(interned["set"]), len(interned["layout"]), len(interned["rp"]),
                       len(interned["template"]), len(pipelines))
    for name in extensions:
        out += struct.pack("<I", len(name)) + name.encode()
    out += bytes(int(c) for c in features) + bytes(int(c) for c in (indexing or "0" * 20))
    for index, (sha, size, stage) in interned["shader"].values():
        out += bytes.fromhex(sha) + struct.pack("<II", size, stage)
    for index, text in interned["set"].values():
        value = json.loads(text)
        out += struct.pack("<II", value["flags"], len(value["bindings"]))
        for binding in value["bindings"]:
            out += struct.pack("<5I", *binding)
    for index, text in interned["layout"].values():
        sets = json.loads(text)
        out += struct.pack("<I", len(sets)) + struct.pack("<%dI" % len(sets), *sets)
    for index, text in interned["rp"].values():
        value = json.loads(text)
        out += struct.pack("<I", len(value["atts"]))
        for att in value["atts"]:
            out += struct.pack("<9i", *att)
        out += struct.pack("<I", len(value["color"]))
        for ref in value["color"]:
            out += struct.pack("<II", *ref)
        depth = value["depth"]
        out += struct.pack("<III", 1 if depth else 0, *(depth or [NONE, 0]))
    for index, text in interned["template"].values():
        out += write_template(json.loads(text))
    for vs, fs, layout, template in pipelines:
        out += struct.pack("<4I", vs, fs, layout, template)
    out += b"CPL1" + struct.pack("<I", len(computes))
    for shader, layout in computes:
        out += struct.pack("<II", shader, layout)
    open(out_path, "wb").write(out)
    print(f"pipelines of the game's shader step: {total} (refused by the driver then: {refused}); different: {in_step_count}")
    print(f"graphics pipelines made outside the step in {len(recordings)} recording(s): {outside}; different and not in the step: {len(pipelines) - in_step_count}")
    print(f"compute pipelines: {len(later_compute)}; different: {len(computes)}")
    print(f"shaders {len(interned['shader'])}, set layouts {len(interned['set'])}, pipeline layouts {len(interned['layout'])}, "
          f"render passes {len(interned['rp'])}, templates {len(interned['template'])}")
    print(f"written: {out_path} ({len(out)} bytes)")


def write_template(t):
    """u32 render pass; u32 vertex bindings + 3 x u32 each (binding, stride, rate); u32 attributes + 4 x u32 each
    (location, binding, format, offset); u32 topology, u32 restart; u32 depth clamp, polygon mode, cull, front face,
    depth bias + 4 floats (bias constant, clamp, slope, line width); u32 has depth-stencil + u32 test, write, compare,
    bounds, stencil, 7 x u32 front, 7 x u32 back, 2 floats; u32 has blend + u32 logic, logic op, attachments, 8 x u32
    each, 4 floats; u32 dynamic states + u32 each; u32 sample shading, float minimum sample shading."""
    out = struct.pack("<I", t["rp"])
    bindings, attrs = t["vi"]
    out += struct.pack("<I", len(bindings)) + b"".join(struct.pack("<3I", *b) for b in bindings)
    out += struct.pack("<I", len(attrs)) + b"".join(struct.pack("<4I", *a) for a in attrs)
    out += struct.pack("<II", *t["ia"])
    clamp, poly, cull, front, bias, biasv, width = t["rs"]
    out += struct.pack("<5I4f", clamp, poly, cull, front, bias, *biasv, width)
    ds = t["ds"]
    out += struct.pack("<I", 1 if ds else 0)
    if ds:
        out += struct.pack("<5I7I7I2f", *ds[:5], *ds[5], *ds[6], *ds[7])
    cb = t["cb"]
    out += struct.pack("<I", 1 if cb else 0)
    if cb:
        out += struct.pack("<3I", cb[0], cb[1], len(cb[2])) + b"".join(struct.pack("<8I", *a) for a in cb[2]) + struct.pack("<4f", *cb[3])
    out += struct.pack("<I", len(t["dyn"])) + struct.pack("<%dI" % len(t["dyn"]), *t["dyn"])
    out += struct.pack("<If", *t["ms"])
    return out


if __name__ == "__main__":
    main()
