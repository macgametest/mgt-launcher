# Mullion Next of 2026-12-26: upstream's main at 71baf66 (352 commits past the release v0.5.1) with our patches, a debug
# driver to compare with (drivers/mullion/build.sh with MGT_MULLION_NAME=mullion-next-20261226), installed in the Drivers
# folder (drivers/install-trial-driver.sh). In no app. 64-bit only: upstream took the 32-bit part out (#668).
MULLION_TAG=v0.5.1+352
MULLION_REV=71baf66267a1023dade0402a9ff6a79520204958
MULLION_32BIT=0
# the shader converter needs LLVM 23 with its static libraries, and Clang 23 for the Mac side (Homebrew's llvm@23). Its
# libraries are made for this Mac's macOS, so the driver is for this Mac
LLVM_PREFIX="${MULLION_LLVM:-/opt/homebrew/opt/llvm@23}"
MULLION_CLANG="$LLVM_PREFIX/bin"
