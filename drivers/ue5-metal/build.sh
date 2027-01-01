#!/bin/zsh
# Builds ue5-metal (a trial): a Direct3D 12 driver for Unreal Engine 5
# games, its Metal renderer from SH2-Recomp (NightSightProductions, MIT). Two halves:
#   win/: d3d12core.dll (every object; command lists record into a stream), d3d12.dll, dxgi.dll. ARM64X, MinGW.
#         tools/gen_stubs.py makes every COM table from the MinGW headers.
#   mac/: d3d12core.so, the Mac half Wine calls (shared/calls.h): Metal, and Apple's Metal Shader Converter
#         (libmetalirconverter, weak-linked, copied beside it as Apple signed it). The converter is not fetched: its pkg
#         from developer.apple.com, unpacked with pkgutil --expand-full into $MGT_BUILD/ue5-metal/msc (debug only until
#         its licence question is decided, ORIGINS.md).
# Output: out/<target>/trials/ue5-metal/{aarch64-windows,aarch64-unix}. Never a part in use.
set -euo pipefail
source "${0:A:h:h}/common.sh"
HERE="${0:A:h}"
W="$MGT_BUILD/ue5-metal"; OUT="$MGT_OUT/trials/ue5-metal"
SH2_URL=https://github.com/NightSightProductions/SH2-Recomp.git
SH2_REV=718fc0fd55dd8d5107a0caff6482dd5eb4e76cce            # main on 2026-12-09
need_wine_build
mkdir -p "$W/win" "$W/mac"

# SH2-Recomp's source, without its "framework" submodule (the recompiler: not used, not fetched)
if [[ ! -e "$MGT_SRC/sh2-recomp/.git" ]]; then
  git clone -q --filter=blob:none --no-checkout "$SH2_URL" "$MGT_SRC/sh2-recomp"
fi
git -C "$MGT_SRC/sh2-recomp" config submodule.framework.update none
driver_source sh2-recomp "$SH2_URL" "$SH2_REV"; SH2="$SRC"

# ---- the Windows half ----
INC="$MGT_TOOLCHAIN/llvm-mingw/generic-w64-mingw32/include"
python3 -I -B "$HERE/tools/gen_stubs.py" "$INC" "$W/win/stubs.c" ID3D12Device10 ID3D12CommandQueue ID3D12CommandAllocator \
  ID3D12GraphicsCommandList7 ID3D12Fence1 ID3D12Heap1 ID3D12Resource2 ID3D12DescriptorHeap ID3D12RootSignature \
  ID3D12PipelineState ID3D12QueryHeap ID3D12CommandSignature ID3D12PipelineLibrary1 \
  IDXGIFactory7 IDXGIAdapter4 IDXGIOutput6 IDXGISwapChain4
WB="$WINE_STAGE/wine-build"
CC=(arm64ec-w64-mingw32-gcc -marm64x -O2 -g0 -std=gnu11 -Wall -Wno-unused-parameter -Wno-unused-function -Wno-dll-attribute-on-redeclaration $PATHMAP
    -D_WIN32_WINNT=0xa00 -DWINE_NO_TRACE_MSGS -I "$HERE/win")
LINK=(arm64ec-w64-mingw32-gcc -marm64x -shared -static -Wl,--file-alignment=4096 -Wl,--allow-multiple-definition)
WINELIBS=("$WB/libs/winecrt0/aarch64-windows/libwinecrt0.a" "$WB/dlls/ntdll/aarch64-windows/libntdll.a")
CORE=(main device queue dxgi rootsig resource cmd swapchain pipeline)
typeset -a objs
for f in $CORE; do "${CC[@]}" -c "$HERE/win/$f.c" -o "$W/win/$f.o"; objs+=("$W/win/$f.o"); done
"${CC[@]}" -w -c "$W/win/stubs.c" -o "$W/win/stubs.o"; objs+=("$W/win/stubs.o")
"${LINK[@]}" -o "$W/win/d3d12core.dll" $objs -Wl,--out-implib="$W/win/libd3d12core.a" \
  -Wl,--start-group $WINELIBS -lkernel32 -luser32 -luuid -ldxguid -Wl,--end-group
"${CC[@]}" -c "$HERE/win/d3d12.c" -o "$W/win/d3d12.o"
"${LINK[@]}" -o "$W/win/d3d12.dll" "$W/win/d3d12.o" "$HERE/win/d3d12.def" "$W/win/libd3d12core.a" -Wl,--start-group $WINELIBS -lkernel32 -Wl,--end-group
"${CC[@]}" -c "$HERE/win/dxgi_dll.c" -o "$W/win/dxgi_dll.o"
"${LINK[@]}" -o "$W/win/dxgi.dll" "$W/win/dxgi_dll.o" "$W/win/libd3d12core.a" -Wl,--start-group $WINELIBS -lkernel32 -Wl,--end-group

# ---- the Mac half ----
MSC="$W/msc/MetalShaderConverter.pkg/Payload/usr/local"
[[ -e "$MSC/lib/libmetalirconverter.dylib" ]] || { echo "No Metal Shader Converter: unpack its pkg into $W/msc (pkgutil --expand-full)"; exit 1; }
MIN=-mmacosx-version-min=26.0
OBJC=(xcrun clang -c -x objective-c -std=gnu11 -fobjc-arc -arch arm64 $MIN -O2 -g0 -Wall -Wno-unused-function $PATHMAP
      "-ffile-prefix-map=$MGT_SRC=sources" -I "$HERE/mac" -I "$MSC/include")
MAC=(main queue replay converter views resource swapchain)
typeset -a mobjs
for f in $MAC; do "${OBJC[@]}" "$HERE/mac/$f.m" -o "$W/mac/$f.o"; mobjs+=("$W/mac/$f.o"); done
xcrun clang -dynamiclib -arch arm64 $MIN -o "$W/mac/d3d12core.so" $mobjs -install_name d3d12core.so \
  -undefined dynamic_lookup -Wl,-weak_library,"$MSC/lib/libmetalirconverter.dylib" -Wl,-rpath,@loader_path -framework Metal -framework QuartzCore -framework ImageIO -framework CoreGraphics -framework UniformTypeIdentifiers -framework Foundation -framework AppKit

# ---- out ----
rm -rf "$OUT"; mkdir -p "$OUT/aarch64-windows" "$OUT/aarch64-unix"
cp "$W/win/d3d12core.dll" "$W/win/d3d12.dll" "$W/win/dxgi.dll" "$OUT/aarch64-windows/"
wine_builtin "$OUT"/aarch64-windows/*.dll
cp "$W/mac/d3d12core.so" "$OUT/aarch64-unix/"
xcrun strip -x "$OUT/aarch64-unix/d3d12core.so"; codesign --force --sign - "$OUT/aarch64-unix/d3d12core.so" 2>/dev/null
cp "$MSC/lib/libmetalirconverter.dylib" "$OUT/aarch64-unix/"
cp "$SH2/LICENSE" "$OUT/LICENSE-SH2-Recomp.txt"
cp "$MSC/include/metal_irconverter/LICENSE.txt" "$OUT/LICENSE-metal_irconverter-headers.txt"
echo "ue5-metal (trial) $(git -C "$MGT_ROOT" rev-parse --short HEAD)$([[ -n "$(git -C "$MGT_ROOT" status --porcelain -- drivers/ue5-metal)" ]] && echo +)" > "$OUT/VERSION"
no_paths "$OUT"
echo "Built $OUT ($(cat "$OUT/VERSION"))"
