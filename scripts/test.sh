#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
# Agda records the git commit of the directory it is compiled in, and cabal
# unpacks Hackage packages under the build directory, inside this repository.
export GIT_CEILING_DIRECTORIES="$PWD"
agda=""
if [ "${1:-}" = "--agda" ]; then agda=$2; fi
set -- $(scripts/project.sh "$agda")
cabal test --project-file="$1" --builddir="$2" --test-show-details=direct
