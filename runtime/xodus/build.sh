#!/bin/zsh
# Builds the two Xodus programs Xbox games need (xodus-cli, xodus-service): icex/xodus at the commit below + patches/,
# into out/<target>/xodus. The options that matter are here and nowhere else:
# - --features xodus/key-chain-file: the sign-in is kept in a plain file of the launcher's own folder
#   (.xodus-keyring.ron), nothing in the Keychain. Without it Xodus uses the Keychain, finds no sign-in and every
#   Xbox game ends at once with "Stored device credentials could not be read" (2026-11-23).
# - --remap-path-prefix: rustc writes source paths into the programs for panic messages; no program carries the
#   folder it was built in.
# The crates are the ones in Cargo.lock, kept in downloads/cargo-home (cargo checks their checksums; only a missing one
# is downloaded). OFFLINE=1 downloads nothing.
#   SIGN_ID    signing identity (default "Developer ID Application"); TIMESTAMP=1 for a release (needs the network)
set -euo pipefail
HERE="${0:A:h}"
source "${HERE:h:h}/drivers/common.sh"
XODUS_REV=9e7ef3d3823b35170020742e4220e190c3f0bfc8
OUT="$MGT_OUT/xodus"
SIGN_ID="${SIGN_ID:-Developer ID Application}"
TS=(--timestamp=none); [[ "${TIMESTAMP:-0}" == 1 ]] && TS=(--timestamp)
export CARGO_HOME="$MGT_DL/cargo-home" CARGO_TARGET_DIR="$MGT_BUILD/xodus"
driver_source xodus https://github.com/icex/xodus.git "$XODUS_REV" "$HERE"/patches/*.patch
cd "$SRC"
[[ "${OFFLINE:-0}" == 1 ]] || cargo fetch --locked --target aarch64-apple-darwin
RUSTFLAGS="--remap-path-prefix=$MGT_ROOT=." cargo build --release --offline --locked --features xodus/key-chain-file
rm -rf "$OUT"; mkdir -p "$OUT"
for b in xodus-cli xodus-service; do
  cp "$CARGO_TARGET_DIR/release/$b" "$OUT/"
  grep -qaF "xodus-keyring.ron" "$OUT/$b" || { echo "$b has no plain-file credential store" >&2; exit 1; }
done
no_paths "$OUT"
for b in "$OUT"/xodus-*; do codesign --force --options runtime "${TS[@]}" -s "$SIGN_ID" "$b"; done
cp LICENSE "$OUT/LICENSE"
echo "icex/xodus ${XODUS_REV[1,7]} + $(ls "$HERE"/patches/*.patch | wc -l | tr -d ' ') patches" > "$OUT/VERSION.txt"
echo "Built $OUT ($(cat "$OUT/VERSION.txt"))"
