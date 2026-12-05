#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
agda=""
if [ "${1:-}" = "--agda" ]; then agda=$2; fi
set -- $(scripts/project.sh "$agda")
cabal test --project-file="$1" --builddir="$2" --test-show-details=direct
