#!/bin/zsh
# LLVM 15 as static libraries, for Mullion's and DXMT's shader converter. Its source: downloads/ (checked).
set -euo pipefail
source "${0:A:h:h}/common.sh"
LLVM_VER=15.0.7
prefix="$LLVM_PREFIX"; build="$MGT_BUILD/llvm15/build"; src="$MGT_BUILD/src/llvm-project-$LLVM_VER.src"
[[ -f "$prefix/lib/libLLVMCore.a" ]] && { echo "LLVM $LLVM_VER is there already"; exit 0; }
mgt_verify "llvm-project-$LLVM_VER.src.tar.xz"
[[ -d "$src" ]] || { mkdir -p "${src:h}"; tar -xf "$MGT_DL/llvm-project-$LLVM_VER.src.tar.xz" -C "${src:h}"; }
libs=(LLVMPasses LLVMTarget LLVMObjCARCOpts LLVMCoroutines LLVMipo LLVMInstrumentation LLVMVectorize
  LLVMLinker LLVMIRReader LLVMAsmParser LLVMFrontendOpenMP LLVMScalarOpts LLVMInstCombine
  LLVMAggressiveInstCombine LLVMTransformUtils LLVMBitWriter LLVMAnalysis LLVMProfileData LLVMSymbolize
  LLVMDebugInfoPDB LLVMDebugInfoMSF LLVMDebugInfoDWARF LLVMObject LLVMTextAPI LLVMMCParser LLVMMC
  LLVMDebugInfoCodeView LLVMBitReader LLVMCore LLVMRemarks LLVMBitstreamReader LLVMBinaryFormat
  LLVMSupport LLVMDemangle)
cmake -G Ninja -S "$src/llvm" -B "$build" -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_C_COMPILER=/usr/bin/clang -DCMAKE_CXX_COMPILER=/usr/bin/clang++ \
  -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=26.0 \
  -DLLVM_TARGETS_TO_BUILD=AArch64 -DLLVM_ENABLE_ZLIB=OFF -DLLVM_ENABLE_ZSTD=OFF -DLLVM_ENABLE_TERMINFO=OFF \
  -DLLVM_ENABLE_LIBXML2=OFF -DLLVM_ENABLE_LIBEDIT=OFF -DLLVM_ENABLE_LIBPFM=OFF -DLLVM_ENABLE_BINDINGS=OFF \
  -DLLVM_INCLUDE_TESTS=OFF -DLLVM_INCLUDE_BENCHMARKS=OFF -DLLVM_INCLUDE_EXAMPLES=OFF \
  -DLLVM_ENABLE_RTTI=OFF -DLLVM_ENABLE_EH=OFF -DBUILD_SHARED_LIBS=OFF
ninja -C "$build" -j"$JOBS" "${libs[@]}"
rm -rf "$prefix"; mkdir -p "$prefix/lib" "$prefix/include"
for l in "${libs[@]}"; do cp "$build/lib/lib$l.a" "$prefix/lib/"; done
cp -R "$src/llvm/include/llvm" "$src/llvm/include/llvm-c" "$prefix/include/"
cp -R "$build/include/llvm/." "$prefix/include/llvm/"
echo "Built LLVM $LLVM_VER in $prefix"
