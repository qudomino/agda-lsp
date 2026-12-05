#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

usage="usage: scripts/install.sh [--agda VERSION-OR-COMMIT] [--no-extension]"
agda=""
extension=1
while [ $# -gt 0 ]; do
  case "$1" in
    --agda) agda="$2"; shift 2 ;;
    --no-extension) extension=0; shift ;;
    *) echo "$usage" >&2; exit 2 ;;
  esac
done

release=$(sed -n 's/^ *Agda ==\([0-9.]*\),*$/\1/p' agda-lsp.cabal)
project=cabal.project
builddir=dist-newstyle
name=$release
if [ -n "$agda" ] && [ "$agda" != "$release" ]; then
  case "$agda" in
    *[!0-9a-f]* | ?????? | ????? | ???? | ??? | ?? | ?)
      echo "--agda takes $release or a commit of github.com/agda/agda (at least seven hexadecimal digits)" >&2
      exit 2 ;;
  esac
  commit=$(curl -fsSL "https://api.github.com/repos/agda/agda/commits/$agda" | sed -n 's/^  "sha": "\([0-9a-f]*\)",$/\1/p')
  if [ -z "$commit" ]; then
    echo "no commit $agda in github.com/agda/agda" >&2
    exit 2
  fi
  name=$(printf '%s' "$agda" | cut -c1-7)
  project="cabal.project.$name"
  builddir="dist-$name"
  {
    sed '/^package Agda$/,$d' cabal.project
    printf '\nsource-repository-package\n  type: git\n  location: https://github.com/agda/agda\n  tag: %s\n\n' "$commit"
    sed -n '/^package Agda$/,$p' cabal.project
    if [ -f "compat/agda-$name.project" ]; then cat "compat/agda-$name.project"; fi
  } > "$project"
fi

cabal build --project-file="$project" --builddir="$builddir" exe:agda-lsp
binary=$(cabal list-bin --project-file="$project" --builddir="$builddir" exe:agda-lsp)
mkdir -p "$HOME/.local/bin"
install -m 755 "$binary" "$HOME/.local/bin/agda-lsp-$name"
if [ "$name" = "$release" ]; then install -m 755 "$binary" "$HOME/.local/bin/agda-lsp"; fi
echo "installed $HOME/.local/bin/agda-lsp-$name"

if [ "$extension" = 1 ]; then
  cd editor/vscode
  npm install --silent
  npm run --silent package
  code --install-extension agda-lsp-*.vsix --force
fi
