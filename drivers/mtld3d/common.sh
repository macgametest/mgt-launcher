# What the MTLd3D scripts share (source it). Rust is the version MTLd3D's own release build uses (its ci.yml).
source "${${(%):-%x}:A:h:h}/common.sh"
MTLD3D_URL=https://github.com/athei/mtld3d.git
MTLD3D_TAG=v0.21.0
MTLD3D_REV=1148014c763a3f350db0c0bf6f48b2a7f3d79282   # the tag's commit
RUST_VERSION=1.100.1
MTLD3D_HERE="$MGT_ROOT/drivers/mtld3d"
export RUSTUP_HOME="$MGT_DL/rustup" CARGO_HOME="$MGT_DL/cargo-home"
