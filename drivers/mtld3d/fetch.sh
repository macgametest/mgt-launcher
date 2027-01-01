#!/bin/zsh
# What MTLd3D's build needs besides its source: Rust with its Windows targets, into downloads/. No files of Microsoft's
# since v0.16.0: every Windows part links llvm-mingw's libraries.
set -euo pipefail
source "${0:A:h}/common.sh"
rustup toolchain install "$RUST_VERSION" --profile minimal --component llvm-tools --no-self-update
rustup target add --toolchain "$RUST_VERSION" i686-pc-windows-msvc aarch64-pc-windows-msvc arm64ec-pc-windows-msvc aarch64-apple-darwin
