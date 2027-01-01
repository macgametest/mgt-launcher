#!/bin/zsh
# Writes the Detroit driver's own changes, as they are in its source tree (build/<target>/kosmickrisp-detroit), to
# drivers/kosmickrisp-detroit/patches/<name given>: the difference to stock Mesa plus the patches that sort before it.
# Use after working with DEV=1 builds: drivers/kosmickrisp-detroit/make-patch.sh 0101-detroit-store.patch
set -euo pipefail
HERE="${0:A:h}"
source "${HERE:h}/mesa/common.sh"
NAME="${1:?the patch file's name}"
SRC="$MGT_BUILD/kosmickrisp-detroit/mesa-$MESA_VERSION"
OUT="$HERE/patches"
mesa_own_repo "$SRC"
SAVE="$(mktemp -d)"
cd "$SRC"
git reset -q
changed=("${(@f)$(git status --porcelain | cut -c4-)}")
for f in $changed; do mkdir -p "$SAVE/${f:h}"; cp "$f" "$SAVE/$f"; done
git checkout -q -- .
git clean -qfd
for p in "$OUT"/*.patch(N); do
  [[ "${p:t}" < "$NAME" ]] && git apply "$p"
done
git add -A
for f in $changed; do mkdir -p "${f:h}"; cp "$SAVE/$f" "$f"; done
# New files are not in the index yet: name them to git, or the diff leaves them out (kk_perf.c/.h were missed that
# way on 2026-11-20 and are carried whole, in their final form, at the end of 0102).
git add -N -- $changed 2>/dev/null
git diff > "$OUT/$NAME"
git reset -q
rm -rf "$SAVE"
echo "Wrote $OUT/$NAME ($(grep -c '^diff ' "$OUT/$NAME") files)"
