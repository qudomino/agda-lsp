#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
agda=${1:-}
release=$(sed -n 's/^ *Agda ==\([0-9.]*\),*$/\1/p' agda-lsp.cabal)
if [ -z "$agda" ] || [ "$agda" = "$release" ]; then
  echo "cabal.project dist-newstyle $release"
  exit 0
fi
case "$agda" in
  *[!0-9a-f]* | ?????? | ????? | ???? | ??? | ?? | ?)
    echo "an Agda version is $release or a commit of github.com/agda/agda (at least seven hexadecimal digits)" >&2
    exit 2 ;;
esac
name=$(printf '%s' "$agda" | cut -c1-7)
project="cabal.project.$name"
if [ ! -f "$project" ]; then
  commit=$(curl -fsSL "https://api.github.com/repos/agda/agda/commits/$agda" | sed -n 's/^  "sha": "\([0-9a-f]*\)",$/\1/p')
  if [ -z "$commit" ]; then
    echo "no commit $agda in github.com/agda/agda" >&2
    exit 2
  fi
  {
    sed '/^package Agda$/,$d' cabal.project
    printf '\nsource-repository-package\n  type: git\n  location: https://github.com/agda/agda\n  tag: %s\n\n' "$commit"
    sed -n '/^package Agda$/,$p' cabal.project
    if [ -f "compat/agda-$name.project" ]; then cat "compat/agda-$name.project"; fi
  } > "$project"
fi
echo "$project dist-$name $name"
