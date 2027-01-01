# Where everything is, for every zsh build script (`source` it first). Nothing here is an absolute path: the project is
# the folder this file is in. MGT_TARGET: what is built (default arm64; another name stops, until its targets/ file exists).
MGT_ROOT="${${(%):-%x}:A:h}"
MGT_TARGET="${MGT_TARGET:-arm64}"
[[ "$MGT_TARGET" =~ '^[a-z0-9_]+$' && -f "$MGT_ROOT/targets/$MGT_TARGET.json" ]] || {
  echo "Unknown target: $MGT_TARGET (no targets/$MGT_TARGET.json)" >&2; exit 1; }
MGT_DL="$MGT_ROOT/downloads"                  # pinned downloads
MGT_SRC="$MGT_ROOT/sources"                   # original sources (drivers, Wine, FEX): kept, only an update replaces one
MGT_BUILD="$MGT_ROOT/build/$MGT_TARGET"       # build trees, can always be deleted
MGT_OUT="$MGT_ROOT/out/$MGT_TARGET"           # finished parts
MGT_TOOLCHAIN="$MGT_ROOT/build/toolchain"     # llvm-mingw, unpacked from downloads/ (the same for every target)
MGT_SUMS="$MGT_ROOT/runtime/SHA256SUMS"
mkdir -p "$MGT_DL" "$MGT_SRC" "$MGT_BUILD" "$MGT_OUT"

# mgt_verify <file name in downloads/>: stops unless its checksum is recorded and right.
mgt_verify() {
  local line; line="$(grep " $1\$" "$MGT_SUMS")" || { echo "No recorded checksum for $1" >&2; exit 1; }
  (cd "$MGT_DL" && print -r -- "$line" | shasum -a 256 -c - >/dev/null) || { echo "Checksum differs: $1" >&2; exit 1; }
}

# mgt_tree <folder>: the git tree id of every file in a folder (ignore files too), to check a kept source. Writes
# only a temporary index in build/, never into the folder.
mgt_tree() {
  local g; g="$(mktemp -d "$MGT_BUILD/tree.XXXXXX")"
  git init -q --bare "$g"
  (cd "$1" && GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git --git-dir="$g" --work-tree=. -c core.bare=false \
    -c core.autocrlf=false -c core.fileMode=true add -A -f .) || { rm -rf "${g:?}"; return 1; }
  git --git-dir="$g" write-tree; rm -rf "${g:?}"
}

# mgt_fex_version: from runtime/fex/series/<target>.version (a FEX tag, or a commit and a label) sets FEX_VER,
# FEX_LABEL, FEX_TGZ (its archive in downloads/) and FEX_SRC (its source with the submodules, unpatched, in sources/).
mgt_fex_version() {
  FEX_LABEL=""; read -r FEX_VER FEX_LABEL < "$MGT_ROOT/runtime/fex/series/$MGT_TARGET.version"
  if [[ "$FEX_VER" =~ '^[0-9a-f]{40}$' ]]; then FEX_TGZ="FEX-$FEX_VER.tar.gz"; FEX_LABEL="${FEX_LABEL:-FEX-${FEX_VER[1,10]}}"
  else FEX_TGZ="$FEX_VER.tar.gz"; FEX_LABEL="${FEX_LABEL:-$FEX_VER}"; fi
  FEX_SRC="$MGT_SRC/$FEX_LABEL"
}
