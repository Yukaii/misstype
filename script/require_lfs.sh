#!/usr/bin/env bash
# Fails when a Git LFS file is still a pointer (checkout without `git lfs pull`).
# The core treats a pointer as a malformed model and decodes without it, so a
# package built from such a checkout would ship silently without the model.
#
#   script/require_lfs.sh [FILE...]   (default: Resources/word_model.bin)
set -euo pipefail
cd "$(dirname "$0")/.."
(($# == 0)) && set -- Resources/word_model.bin
status=0
for f in "$@"; do
  if [[ ! -f $f ]]; then
    echo "require_lfs: $f is missing" >&2
    status=1
  elif [[ $(head -c 40 "$f" | tr -d '\0') == "version https://git-lfs.github.com/spec/"* ]]; then
    echo "require_lfs: $f is a Git LFS pointer; install git-lfs and run 'git lfs pull'" >&2
    status=1
  fi
done
exit $status
