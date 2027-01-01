#!/bin/zsh
# Builds Kiln: a Vulkan driver on Metal 4 for id Tech's Vulkan games under Wine (MGT Kiln: the main driver for those games).
# It is the Metal renderer of DOOM Eternal Recomp (NightSightProductions, MIT; patches/*.patch fit it for Wine) with
# our src/ around it (the loader interface, command recording, pipelines, the shader conversion, the swap chain, ray
# tracing's run-time conversion: rtconv.cpp, rtprog.m, rtapi.m, rtnv.m for VK_NV_ray_tracing; rtdiag.m logs DOOM Eternal's ray tracing check) and
# SPIRV-Cross (Apache 2.0) compiled in. common.sh names the sources' commits.
# tools/probe_gen.py makes IDM_PROBE=1's lists from the Vulkan registry at build.
# Output: out/<target>/kiln (library, icd.json, VERSION.txt, SHA256.txt, licences; nvext/: DLSS, build-ngx.sh).
set -euo pipefail

source "${0:A:h}/common.sh"
# The converter's id: the cache of converted shaders goes by it, so a new Kiln goes on with what older ones converted.
# CONVERTER_ID holds it with the fingerprint of the converter it stands for. Another converter than that stops the build
# until someone decided (tools/compare-converter.sh says what changed). KILN_CONVERTER=trial: a trial with a converter
# nobody compared yet converts for itself, under an id of its own.
CONV_NOW=$(converter_print "$IDM_HERE/src")
CONV_ID=$(sed -n 's/^id //p' "$IDM_HERE/CONVERTER_ID"); CONV_FOR=$(sed -n 's/^fingerprint //p' "$IDM_HERE/CONVERTER_ID")
[[ "$CONV_ID" =~ '^[0-9a-f]{32}$' && "$CONV_FOR" =~ '^[0-9a-f]{32}$' ]] || { echo "CONVERTER_ID needs an id and a fingerprint." >&2; exit 1; }
if [[ "$CONV_NOW" != "$CONV_FOR" ]]; then
  if [[ "${KILN_CONVERTER:-}" == trial ]]; then
    CONV_ID="trial-${CONV_NOW[1,26]}"; echo "The converter differs from CONVERTER_ID's: this trial converts under $CONV_ID"
  else
    { echo "The shader converter changed (${(j:, :)CONVERTER_FILES} or SPIRV-Cross), and CONVERTER_ID does not know it yet."
      echo "Compare it first: zsh drivers/kiln/tools/compare-converter.sh <commit before the change> <folders of .spv files>"
      echo "  every shader the same: only the fingerprint in CONVERTER_ID changes"
      echo "  only shaders with one feature differ: raise that feature's number (src/convcache.cpp), then the fingerprint"
      echo "  others differ too: a new id as well (32 digits; every shader is converted again, once a game)"
      echo "The fingerprint now: $CONV_NOW"; } >&2
    exit 1
  fi
fi
render_source; spvc_source; vkh_source
OUT="${KILN_OUT:-$MGT_OUT/kiln}"   # KILN_OUT=<folder>: a trial build elsewhere (the part in use stays)
export KILN_OUT="$OUT"
O="$IDM_WORK/obj"; mkdir -p "$O"
R="$RENDER_SRC/src/render"
MIN=-mmacosx-version-min=26.0
# Kiln's own version: VERSION, raised by hand for each build that goes into an app, and (<code commit>), "+" when
# drivers/kiln has uncommitted changes. Ours only: what games see (driver id, version, KosmicKrisp's ids: patch 0002) never changes with it.
ROOT="${IDM_HERE:h:h}"
KILN_DIRTY=; [[ -z "$(git -C "$ROOT" status --porcelain -- drivers/kiln)" ]] || KILN_DIRTY=+
KILN_VERSION="MGT Kiln $(<"$IDM_HERE/VERSION") ($(git -C "$ROOT" rev-parse --short HEAD)$KILN_DIRTY)"
COMMON=(-arch arm64 $MIN -O2 -g0 -fvisibility=hidden $PATHMAP "-ffile-prefix-map=$MGT_SRC=sources")
# IDM_PROBE=1's lists (every device extension, every feature structure): made from the registry of the headers used
python3 -I -B "$IDM_HERE/tools/probe_gen.py" "$VKH_SRC" > "$IDM_WORK/probe_gen.h"
python3 -I -B "$IDM_HERE/tools/probe_gen.py" "$VKH_SRC" results > "$IDM_WORK/trace_gen.h"
OBJC=(xcrun clang -c -x objective-c -std=gnu11 -fobjc-arc "${COMMON[@]}" -DVK_USE_PLATFORM_METAL_EXT "-DKILN_VERSION=\"$KILN_VERSION\""
      -I "$IDM_HERE/src" -I "$R" -I "$VKH_SRC/include" -I "$IDM_WORK")
CXX=(xcrun clang++ -c -std=c++17 "${COMMON[@]}" -I "$SPVC_SRC")

# what is compiled: the renderer's object code (theirs), ours, SPIRV-Cross (core, GLSL, MSL)
THEIRS=(rn_device rn_resource rn_descriptor rn_image rn_format rn_mtl rn_query rn_copy rn_rt)
OURS=(icd cmd pipeline shader swap upload dump drawlog metalfx framegen speedtry dlssdiag rtapi rtprog rtdiag rtnv fencewatch vchk vk12 trace ledger gpuprof hangwatch biglog hudline)
SPVC=(spirv_cross spirv_parser spirv_cross_parsed_ir spirv_cfg spirv_glsl spirv_msl)

typeset -a jobs_files
compile() { # object, command...
  local obj="$1"; shift
  ( "$@" -o "$O/$obj.o" > "$O/$obj.log" 2>&1 || { echo "FAILED" >> "$O/$obj.log"; exit 1 } ) &
  jobs_files+=("$obj")
}
for f in $THEIRS; do compile "$f" "${OBJC[@]}" -w "$R/$f.m"; done
for f in $OURS; do compile "$f" "${OBJC[@]}" -Wall -Wno-unused-function -Wno-missing-braces "$IDM_HERE/src/$f.m"; done
for f in $SPVC; do
  # SPIRV-Cross changes only with an update: compiled once
  [[ -f "$O/$f.o" && "$O/$f.o" -nt "$SPVC_SRC/$f.cpp" ]] || compile "$f" "${CXX[@]}" -w "$SPVC_SRC/$f.cpp"
done
compile convert "${CXX[@]}" -Wall "$IDM_HERE/src/convert.cpp"
compile convcache "${CXX[@]}" -Wall -DKILN_CONVERTER_ID="\"$CONV_ID\"" "$IDM_HERE/src/convcache.cpp"   # the cache of converted shaders
compile rtconv "${CXX[@]}" -Wall "$IDM_HERE/src/rtconv.cpp"   # ray tracing stages (round 15a)
compile nvmesh "${CXX[@]}" -Wall "$IDM_HERE/src/nvmesh.cpp"   # NV mesh shaders as EXT's (round 16)
compile pervtx "${CXX[@]}" -Wall "$IDM_HERE/src/pervtx.cpp"   # a triangle's corner values in fragment shaders
compile spvfix xcrun clang -c -std=c11 "${COMMON[@]}" -w "$IDM_HERE/src/spvfix.c"   # theirs, as it is
compile guardmsl xcrun clang -c -std=gnu11 "${COMMON[@]}" -Wall "$IDM_HERE/src/guardmsl.c"   # guards in a shader's Metal source
wait
failed=0
for f in $jobs_files; do
  if grep -q '^FAILED$' "$O/$f.log"; then failed=1; echo "== $f" >&2; grep -E "error|note: " "$O/$f.log" | head -n 30 >&2
  elif grep -q "warning:" "$O/$f.log"; then echo "== $f: $(grep -c 'warning:' "$O/$f.log") warnings ($O/$f.log)"; fi
done
(( failed == 0 )) || exit 1

rm -rf "$OUT"; mkdir -p "$OUT"
LIB="$OUT/libvulkan_kiln.dylib"
objs=("$O"/${^THEIRS}.o "$O"/${^OURS}.o "$O"/${^SPVC}.o "$O/convert.o" "$O/convcache.o" "$O/rtconv.o" "$O/nvmesh.o" "$O/pervtx.o" "$O/spvfix.o" "$O/guardmsl.o")
xcrun clang++ -dynamiclib -arch arm64 $MIN -o "$LIB" $objs -install_name libvulkan_kiln.dylib \
  -exported_symbols_list <(printf '%s\n' _vk_icdNegotiateLoaderICDInterfaceVersion _vk_icdGetInstanceProcAddr _vk_icdGetPhysicalDeviceProcAddr) \
  -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework CoreFoundation -framework IOKit -framework AppKit \
  -framework CoreImage -framework CoreGraphics -framework ImageIO -lcompression \
  > "$IDM_WORK/link.log" 2>&1 || { grep -v "^ld: warning" "$IDM_WORK/link.log" | head -n 60 >&2; exit 1; }
if grep -q /opt/homebrew <<< "$(otool -L "$LIB")"; then
  echo "The driver links Homebrew libraries, so it would not load on other Macs." >&2; exit 1
fi
xcrun strip -x "$LIB"
codesign --force --sign - "$LIB" 2>/dev/null
python3 - "$OUT" <<'PY'
import json, sys
spec = {"file_format_version": "1.0.0",
        "ICD": {"library_path": "./libvulkan_kiln.dylib", "api_version": "1.2.0", "is_portability_driver": True}}
json.dump(spec, open(sys.argv[1] + "/icd.json", "w"), indent=4)
PY
patches=$(cd "$IDM_HERE/patches" && ls *.patch | tr '\n' ' ')
{ echo "$KILN_VERSION"   # first line: the app shows it
  echo "Kiln (DOOM-Eternal-Recomp ${RENDER_REV[1,10]}, SPIRV-Cross $SPVC_TAG), MGT patches: $patches"; } > "$OUT/VERSION.txt"
shasum -a 256 "$LIB" | cut -d' ' -f1 > "$OUT/SHA256.txt"
echo kiln > "$OUT/CACHE_ID"   # from the Drivers folder it uses the same shader caches as the app's (install-trial-driver.sh)
# licence texts travel with the library
cp "$RENDER_SRC/LICENSE" "$OUT/LICENSE-DOOM-Eternal-Recomp.txt"
cp "$SPVC_SRC/LICENSE" "$OUT/LICENSE-SPIRV-Cross.txt"
cp "$VKH_SRC/LICENSE.md" "$OUT/LICENSE-Vulkan-Headers.md"
# Recomp-Framework's licence, from the top of src/spvfix.c (its one file here)
sed -n '4,24p' "$IDM_HERE/src/spvfix.c" | sed -E 's#^// ?##' > "$OUT/LICENSE-Recomp-Framework.txt"
no_paths "$OUT"
# DLSS: its own NGX core and NVAPI (build-ngx.sh)
if [[ "${MGT_WITHOUT_DLSS:-0}" == 1 ]]; then echo "without DLSS (MGT_WITHOUT_DLSS=1)"; else zsh "$IDM_HERE/build-ngx.sh"; fi
cat "$OUT/VERSION.txt"
