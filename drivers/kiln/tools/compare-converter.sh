#!/bin/zsh
# Does a change to the shader converter make shaders come out different? Converts the same SPIR-V files with the converter
# of a commit and with the one in the folder, and compares the Metal sources and all else the driver gets.
#   zsh drivers/kiln/tools/compare-converter.sh <commit> <folder of .spv files>...      (KILN_COMPARE_OUT=<folder>: kept there)
# "all the same": CONVERTER_ID keeps its id, only its fingerprint changes (build.sh). Else the list says which shaders
# differ and what they have in common. IDM_WRITE_GUARD, min/max samplers and large bindings are tried both ways.
set -euo pipefail
source "${0:A:h:h}/common.sh"
COMMIT="${1:?commit}"; shift; (( $# )) || { echo "give one or more folders of .spv files" >&2; exit 1; }
W="${KILN_COMPARE_OUT:-$MGT_BUILD/kiln/compare}"; rm -rf "${W:?}/old" "${W:?}/new"; mkdir -p "$W/old" "$W/new"
spvc_source; spvc_now=$SPVC_REV
old_rev=$(git -C "$MGT_ROOT" show "$COMMIT:drivers/kiln/common.sh" | sed -nE 's/^SPVC_REV=([0-9a-f]+).*/\1/p')
[[ "$old_rev" == "$spvc_now" ]] || { echo "SPIRV-Cross itself changed ($old_rev to $spvc_now): build both and compare by hand." >&2; exit 1; }
for f in $CONVERTER_FILES rtconv.cpp; do
  git -C "$MGT_ROOT" show "$COMMIT:drivers/kiln/src/$f" > "$W/old/$f"; cp "$IDM_HERE/src/$f" "$W/new/$f"
done
O="$W/spvc"; mkdir -p "$O"; CXX=(xcrun clang++ -std=c++17 -O2 -g0 -w -arch arm64 -I "$SPVC_SRC")
SPVC=(spirv_cross spirv_parser spirv_cross_parsed_ir spirv_cfg spirv_glsl spirv_msl)
for f in $SPVC; do [[ "$O/$f.o" -nt "$SPVC_SRC/$f.cpp" ]] || "${CXX[@]}" -c "$SPVC_SRC/$f.cpp" -o "$O/$f.o" & done
for v in old new; do
  split=(); grep -q '^int idm_convert_run(' "$W/$v/convert.cpp" && split=(-DCONVERTED_SPLIT)
  for f in convert nvmesh pervtx rtconv; do "${CXX[@]}" -I "$W/$v" -c "$W/$v/$f.cpp" -o "$W/$v/$f.o" & done
  "${CXX[@]}" $split -I "$W/$v" -c "$IDM_HERE/tools/converted.cpp" -o "$W/$v/converted.o" &
done
wait
for v in old new; do "${CXX[@]}" "$W/$v"/*.o "$O"/*.o -o "$W/$v/converted"; done
find "$@" -name '*.spv' | sort > "$W/list"
# one of each content
python3 -I -B - "$W/list" <<'P'
import sys,hashlib
seen=set(); out=[]
for p in open(sys.argv[1]).read().split("\n"):
    if p:
        h=hashlib.sha256(open(p,"rb").read()).digest()
        if h not in seen: seen.add(h); out.append(p)
N=8   # parts, converted side by side
for i in range(N): open(f"{sys.argv[1]}.{i}","w").write("".join(x+"\n" for x in out[i::N]))
print(len(out),"different shader files")
P
for v in old new; do for i in {0..7}; do "$W/$v/converted" "$W/list.$i" > "$W/$v/out.$i" 2> "$W/$v/err.$i" & done; done; wait
cat "$W"/old/out.* | sort > "$W/old.txt"; cat "$W"/new/out.* | sort > "$W/new.txt"
n=$(wc -l < "$W/old.txt" | tr -d ' '); [[ $n -gt 0 && $n == $(wc -l < "$W/new.txt" | tr -d ' ') ]] || { echo "the two did not convert the same list ($W)" >&2; exit 1; }
echo "$n conversions, $(grep -c 'not converted' "$W/old.txt" || true) of them refused by the old converter, $(grep -c 'not converted' "$W/new.txt" || true) by the new"
if cmp -s "$W/old.txt" "$W/new.txt"; then echo "all the same"; exit 0; fi
diff "$W/old.txt" "$W/new.txt" | sed -n 's/^> //p' > "$W/different.txt" || true
echo "$(wc -l < "$W/different.txt" | tr -d ' ') conversions of $(cut -c1-16 "$W/different.txt" | sort -u | wc -l | tr -d ' ') shaders differ ($W/different.txt); by stage (0 vertex, 1 fragment, 2 compute, 3 task, 4 mesh, 5 ray tracing):"
awk '{print $3}' "$W/different.txt" | sort | uniq -c
exit 1
