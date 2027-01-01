# Source it after paths.sh (drivers/common.sh does).
# Saved shaders outlive a build: the value they are saved under is ours, not the build's. So each change of what a driver
# is made from needs a decision first: "raise" (a new value, always when not sure) or "keep" (and why old results still
# fit). It is written in <folder>/cache-decision.txt, with the checksum of what the driver is made from:
#   inputs=<checksum>
#   decision=keep|raise: <reason>
# Without a decision for this checksum the build stops before it makes anything. Given: the folder, then files and
# other texts (commits, versions of tools).
cache_decision() { # folder, files and texts...
  local folder="$1" file="$1/cache-decision.txt" have x; shift
  have="$(for x in "$@"; do
    if [[ -f "$x" ]]; then print -r -- "${x:t}"; shasum -a 256 < "$x"; else print -r -- "$x"; fi
  done | shasum -a 256)"; have="${have%% *}"
  if [[ -f "$file" ]] && grep -qx "inputs=$have" "$file" && grep -qE '^decision=(keep|raise): .+' "$file"; then return; fi
  echo "What this driver is made from has changed. Decide about its saved shaders first (cache_decision in" >&2
  echo "drivers/cache.sh), then write it to ${file#$MGT_ROOT/}: inputs=$have" >&2
  exit 1
}
