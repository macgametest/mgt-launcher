#!/bin/zsh
# Mesa's source and the Python packages its build scripts need (pinned, hashes in requirements.txt), into
# downloads/mesa/. Only what is missing is downloaded.
set -euo pipefail
source "${0:A:h}/common.sh"
mkdir -p "$MGT_DL/mesa/wheels"
[[ -f "$MESA_TAR" ]] || { curl -fL --retry 3 -o "$MESA_TAR.part" "https://archive.mesa3d.org/${MESA_TAR:t}"; mv "$MESA_TAR.part" "$MESA_TAR"; }
(cd "${MESA_TAR:h}" && grep " ${MESA_TAR:t}\$" "$MESA_DIR/SHA256SUMS" | shasum -a 256 -c -)
wheels=("$MGT_DL"/mesa/wheels/*.whl(N))
(( ${#wheels} >= 4 )) || python3 -m pip download -q --disable-pip-version-check --only-binary=:all: --no-deps \
  --require-hashes -r "$MESA_DIR/requirements.txt" --dest "$MGT_DL/mesa/wheels"
ls "$MGT_DL/mesa/wheels"
