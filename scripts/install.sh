#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

agda=""
extension=1
while [ $# -gt 0 ]; do
  case "$1" in
    --agda) agda="$2"; shift 2 ;;
    --no-extension) extension=0; shift ;;
    *) echo "usage: scripts/install.sh [--agda VERSION-OR-COMMIT] [--no-extension]" >&2; exit 2 ;;
  esac
done

set -- $(scripts/project.sh "$agda")
project=$1 builddir=$2 name=$3
release=$(sed -n 's/^ *Agda ==\([0-9.]*\),*$/\1/p' agda-lsp.cabal)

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
