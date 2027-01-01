# What the KosmicKrisp builds share (source it from a driver's build.sh). Mesa's source and the Python packages come
# from downloads/ (drivers/mesa/fetch.sh). Homebrew's LLVM and friends are used by the host tools only.
source "${${(%):-%x}:A:h:h:h}/paths.sh"
# The release every KosmicKrisp build uses; a build that is ahead (the stock one) sets its own before sourcing this.
MESA_VERSION=${MESA_VERSION:-26.3.1}
MESA_TAR="$MGT_DL/mesa/mesa-$MESA_VERSION.tar.xz"
MESA_DIR="$MGT_ROOT/drivers/mesa"
MESA_WORK="$MGT_BUILD/mesa"
MESA_VENV="$MESA_WORK/venv"
MESA_TOOLS="$MESA_WORK/tools-$MESA_VERSION"
BREW=/opt/homebrew/opt
export PATH="/opt/homebrew/bin:$PATH"

# A build's reset and clean run only in a source tree that is a git repository of its own, inside build/. Without
# this, git would take the next repository above it: the project itself.
mesa_own_repo() { # folder
  [[ ( "${1:A}" == "${MGT_SRC:A}"/* || "${1:A}" == "${MGT_BUILD:A}"/* ) && -d "$1/.git" && "$(git -C "$1" rev-parse --show-toplevel)" == "${1:A}" ]] \
    || { echo "$1 is not a source tree of its own: nothing was reset" >&2; exit 1; }
}

# FRESH=1: a driver's own build folder is made again. Only a folder below build/<target>/ is ever removed.
mesa_fresh() { # folder
  [[ "${FRESH:-0}" == 1 ]] || return 0
  [[ -n "$1" && "${1:A}" == "${MGT_BUILD:A}"/?* ]] || { echo "Not a build folder: $1" >&2; exit 1; }
  rm -rf "$1"
}

mesa_venv() {
  [[ -x "$MESA_VENV/bin/mako-render" ]] && return
  mkdir -p "$MESA_WORK"
  python3 -m venv "$MESA_VENV"
  "$MESA_VENV/bin/pip" install -q --disable-pip-version-check --no-index --no-deps --require-hashes \
    --find-links "$MGT_DL/mesa/wheels" -r "$MESA_DIR/requirements.txt"
}

mesa_unpack() { # folder that gets mesa-<version>/
  (cd "${MESA_TAR:h}" && grep " ${MESA_TAR:t}\$" "$MESA_DIR/SHA256SUMS" | shasum -a 256 -c - >/dev/null) \
    || { echo "${MESA_TAR:t}: missing or its checksum differs (drivers/mesa/fetch.sh)" >&2; exit 1; }
  mkdir -p "$1"; tar -xf "$MESA_TAR" -C "$1"
}

# The host tools a driver build runs (mesa_clc, vtn_bindgen2), from the same Mesa, unpatched.
mesa_tools() {
  mesa_venv
  if [[ ! -x "$MESA_TOOLS/src/compiler/clc/mesa_clc" || ! -x "$MESA_TOOLS/src/compiler/spirv/vtn_bindgen2" ]]; then
    [[ -d "$MESA_WORK/mesa-$MESA_VERSION" ]] || mesa_unpack "$MESA_WORK"
    ( export PATH="$MESA_VENV/bin:$BREW/llvm/bin:$PATH"
      export PKG_CONFIG_PATH="$BREW/llvm/lib/pkgconfig:$BREW/spirv-llvm-translator/lib/pkgconfig:$BREW/spirv-tools/lib/pkgconfig:$BREW/spirv-headers/lib/pkgconfig:$BREW/libclc/share/pkgconfig:$BREW/libclc/lib/pkgconfig"
      [[ -f "$MESA_TOOLS/build.ninja" ]] || CC=/usr/bin/clang CXX=/usr/bin/clang++ OBJC=/usr/bin/clang OBJCXX=/usr/bin/clang++ \
        meson setup "$MESA_TOOLS" "$MESA_WORK/mesa-$MESA_VERSION" \
          --buildtype=release -Dplatforms=macos -Dgallium-drivers= -Dvulkan-drivers=kosmickrisp -Dopengl=false \
          -Dllvm=enabled -Dmesa-clc=enabled -Dinstall-mesa-clc=true -Dzstd=disabled
      ninja -C "$MESA_TOOLS" src/compiler/clc/mesa_clc src/compiler/spirv/vtn_bindgen2 )
  fi
  export PATH="$MESA_VENV/bin:$BREW/llvm/bin:$MESA_TOOLS/src/compiler/clc:$MESA_TOOLS/src/compiler/spirv:$PATH"
}

# A driver's own source: Mesa as a git tree (so only files whose patches changed are built again) + its patches.
# Mesa writes that commit's id into the driver's version text, so its date is fixed: the same source always gets the
# same id, whenever and wherever it is set up. The dates are those of the drivers built before (2026-11), so their ids stay.
mesa_source() { # work folder, patch folder, commit date ("<seconds> <zone>"); sets SRC. DEV=1 keeps the tree as it is.
  SRC="$1/mesa-$MESA_VERSION"
  if [[ ! -d "$SRC/.git" ]]; then
    mesa_unpack "$1"
    git -C "$SRC" init -q
    git -C "$SRC" add -A
    GIT_AUTHOR_DATE="$3" GIT_COMMITTER_DATE="$3" git -C "$SRC" -c user.name=build -c user.email=build@localhost commit -q -m "Mesa $MESA_VERSION"
  fi
  mesa_own_repo "$SRC"
  [[ -n "${DEV:-}" ]] && return
  git -C "$SRC" checkout -q -- .
  git -C "$SRC" clean -qfd
  local p; for p in "$2"/*.patch(N); do git -C "$SRC" apply "$p" || { echo "Does not apply: $p" >&2; exit 1; }; done
}

# The driver itself. Only the tools may see Homebrew's libraries: a driver linked to them would not load on other Macs.
mesa_driver() { # source, build folder; sets LIB
  unset PKG_CONFIG_PATH
  [[ -f "$2/build.ninja" ]] || meson setup "$2" "$1" --native-file "$MESA_DIR/arm64-darwin.ini" \
    --buildtype=release -Dplatforms=macos -Dvulkan-drivers=kosmickrisp -Dgallium-drivers= -Dopengl=false \
    -Dzstd=disabled -Dllvm=disabled -Dshared-llvm=disabled -Dmesa-clc=system -Dprefer_static=true
  ninja -C "$2"
  LIB="$2/src/kosmickrisp/vulkan/libvulkan_kosmickrisp.dylib"
  mesa_system_only "$LIB"
}

mesa_system_only() { # library
  if grep -q /opt/homebrew <<< "$(otool -L "$1")"; then
    echo "The driver links Homebrew libraries, so it would not load on other Macs." >&2; exit 1
  fi
}

mesa_icd() { # build folder, library path to write, output file
  python3 - "$1/src/kosmickrisp/vulkan" "$2" "$3" <<'PY'
import glob, json, sys
spec = json.load(open(glob.glob(sys.argv[1] + "/*icd*.json")[0]))
spec["ICD"]["library_path"] = sys.argv[2]
json.dump(spec, open(sys.argv[3], "w"), indent=4)
PY
}

# No finished driver may hold the place it was built in.
mesa_no_paths() { # output folder
  if grep -rlaF -e "$MGT_ROOT/" -e "$HOME/" "$1"; then echo "these files hold the build folder's or the home folder's path" >&2; exit 1; fi
}
