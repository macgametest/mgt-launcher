#!/bin/sh
# Turns the name checks on and sets the project's name and mail address, for the code and for the repositories inside it
# (docs/ and tests/, where they exist). Run it once in a new or downloaded copy. Safe to run again.
set -eu
root="$(cd "$(dirname "$0")/.." && pwd)"
for folder in . docs tests; do
  [ -e "$root/$folder/.git" ] || continue
  [ "$folder" = . ] && hooks=.githooks || hooks=../.githooks
  git -C "$root/$folder" config user.name MacGameTest
  git -C "$root/$folder" config user.email contact@macgametest.com
  git -C "$root/$folder" config core.hooksPath "$hooks"
  echo "name checks on: $folder"
done
