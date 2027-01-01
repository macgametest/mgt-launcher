#!/bin/zsh
# Builds the offline shader builder for Detroit (app/detroit/detroit_build.c) into out/<target>/detroit-build.
# Uses the pinned Vulkan headers (runtime/libs/build.sh).
set -euo pipefail
source "${0:A:h:h:h}/paths.sh"
OUT="$MGT_OUT/detroit-build"
HEADERS="$MGT_BUILD/vk-headers-install/include"
[[ -f "$HEADERS/vulkan/vulkan.h" ]] || { echo "Run runtime/libs/build.sh first" >&2; exit 1; }
mkdir -p "$OUT"
# Only the Vulkan headers are needed to build; at run time the driver's library is loaded directly, no Vulkan loader.
clang -arch arm64 -mmacosx-version-min=26.0 -O2 -Wall -Wextra "-ffile-prefix-map=$MGT_ROOT=." -I"$HEADERS" -o "$OUT/detroit_build" "$MGT_ROOT/app/detroit/detroit_build.c" -lz
echo "Built $OUT/detroit_build"
