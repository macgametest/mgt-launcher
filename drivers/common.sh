# What the drivers built from git sources share (source it from a driver's build.sh).
source "${${(%):-%x}:A:h:h}/paths.sh"
source "${${(%):-%x}:A:h}/cache.sh"
JOBS=$(sysctl -n hw.ncpu)
LLVM_PREFIX="$MGT_BUILD/llvm15/install"              # drivers/llvm15/build.sh
WINE_STAGE="$MGT_BUILD/wine/work"                    # the one Wine's source and build tree (runtime/wine/build.sh)
PATHMAP="-ffile-prefix-map=$MGT_ROOT=."
export PATH="$MGT_TOOLCHAIN/llvm-mingw/bin:/opt/homebrew/bin:$PATH"
unset CFLAGS CXXFLAGS LDFLAGS CPPFLAGS CC CXX OBJC OBJCFLAGS 2>/dev/null || true

# git commands that change a source run only in a repository of its own inside sources/ or build/: never in the
# project itself.
own_repo() { # folder
  [[ ( "${1:A}" == "${MGT_SRC:A}"/* || "${1:A}" == "${MGT_BUILD:A}"/* ) && -e "$1/.git" && "$(git -C "$1" rev-parse --show-toplevel)" == "${1:A}" ]] \
    || { echo "$1 is not a source tree of its own: nothing was changed" >&2; exit 1; }
}

# The source at exactly <commit>, with its submodules, plus the patches given, in order. It is in sources/<folder name>
# and kept: only a driver update replaces it. A patch line is a file, or "<folder in the source>=<file>" for one that
# goes into a submodule. The state (commit, patch names and contents) is recorded; when it differs, everything goes
# back to the commit and every patch is applied again.
# SHALLOW=1 fetches only that commit (a full commit id), for a large source.
driver_source() { # folder name, url, commit or tag, patches...; sets SRC
  local name="$1" url="$2" rev="$3" p where file stamp want; shift 3
  SRC="$MGT_SRC/$name"; stamp="$MGT_SRC/$name.state"
  mkdir -p "$MGT_SRC"
  if [[ ! -e "$SRC/.git" ]]; then
    if [[ "${SHALLOW:-0}" == 1 ]]; then git init -q "$SRC"; git -C "$SRC" remote add origin "$url"
    else git clone -q --filter=blob:none --no-checkout "$url" "$SRC"; fi
  fi
  own_repo "$SRC"
  [[ "$(git -C "$SRC" remote get-url origin)" == "$url" ]] || { echo "$SRC comes from another place than $url" >&2; exit 1; }
  if ! git -C "$SRC" rev-parse -q --verify "$rev^{commit}" >/dev/null; then
    if [[ "${SHALLOW:-0}" == 1 ]]; then git -C "$SRC" fetch -q --depth 1 origin "$rev"; else git -C "$SRC" fetch -q --tags origin; fi
  fi
  rev="$(git -C "$SRC" rev-parse --verify "$rev^{commit}")"
  want="$(print -r -- "$url $rev"; for p in "$@"; do print -r -- "${p%%=*}"; shasum -a 256 < "${p#*=}"; done)"
  [[ -f "$stamp" && "$(<"$stamp")" == "$want" ]] && return
  rm -f "$stamp"
  git -C "$SRC" -c advice.detachedHead=false checkout -q -f --detach "$rev"
  git -C "$SRC" clean -qfd
  git -C "$SRC" submodule update -q --init --recursive --force
  git -C "$SRC" submodule foreach -q --recursive 'git reset -q --hard && git clean -qfd'
  for p in "$@"; do
    if [[ "$p" == *=* ]]; then where="$SRC/${p%%=*}"; file="${p#*=}"; else where="$SRC"; file="$p"; fi
    own_repo "$where"
    git -C "$where" apply --whitespace=nowarn "$file" || { echo "Does not apply: $file" >&2; exit 1; }
  done
  print -r -- "$want" > "$stamp"
}

# Wine accepts a module on its builtin path only with this signature.
wine_builtin() { # dll...
  local dll; for dll in "$@"; do
    python3 -c 'import sys;f=open(sys.argv[1],"r+b");f.seek(64);f.write(b"Wine builtin DLL".ljust(32,b"\0"))' "$dll"
  done
}

# Nothing that goes into the app may hold the place it was built in.
no_paths() { # folder
  if grep -rlaF -e "$MGT_ROOT/" -e "$HOME/" "$1"; then echo "these files hold the build folder's or the home folder's path" >&2; exit 1; fi
}

# The one Wine's build tree, which Mullion and DXMT link against (winecrt0, ntdll.so, winemac.so, winebuild).
need_wine_build() {
  [[ -f "$WINE_STAGE/wine-build/dlls/winemac.drv/winemac.so" && -f "$WINE_STAGE/wine-build/dlls/ntdll/ntdll.so" ]] \
    || { echo "The one Wine is not built yet (runtime/wine/build.sh)" >&2; exit 1; }
}

# For Mullion and DXMT. Wine 11.21's winecrt0 no longer carries the ARM64EC metadata (winebuild generates it now), so a
# module linked with plain MinGW takes it from MinGW's chpe.o, which also defines __icall_helper_arm64ec like winecrt0.
# The two helpers are the same code; let the linker keep one (a second cross file, after the project's own).
arm64x_link_file() { # file
  mkdir -p "${1:h}"
  printf "[built-in options]\nc_link_args = ['-marm64x', '-Wl,--allow-multiple-definition']\ncpp_link_args = ['-marm64x', '-Wl,--allow-multiple-definition']\n" > "$1"
}
