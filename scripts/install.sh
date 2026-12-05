#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
# Agda records the git commit of the directory it is compiled in, and cabal
# unpacks Hackage packages under the build directory, inside this repository.
export GIT_CEILING_DIRECTORIES="$PWD"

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
release=$(sed -n 's/^ *build-depends: *Agda ==\([0-9.]*\)$/\1/p' agda-lsp.cabal | tail -n 1)

cabal build --project-file="$project" --builddir="$builddir" exe:agda-lsp
binary=$(cabal list-bin --project-file="$project" --builddir="$builddir" exe:agda-lsp)
mkdir -p "$HOME/.local/bin"
install -m 755 "$binary" "$HOME/.local/bin/agda-lsp-$name"
if [ "$name" = "$release" ]; then ln -sf "agda-lsp-$name" "$HOME/.local/bin/agda-lsp"; fi
echo "installed $HOME/.local/bin/agda-lsp-$name"
case "$name" in
  [0-9]*.[0-9]*)
    tag=$(git ls-remote https://github.com/agda/agda "refs/tags/v$name^{}" "refs/tags/v$name" 2>/dev/null | sort -k2 -r | head -n 1 | cut -c1-7)
    if [ -n "$tag" ]; then
      ln -sf "agda-lsp-$name" "$HOME/.local/bin/agda-lsp-$tag"
      echo "linked $HOME/.local/bin/agda-lsp-$tag to agda-lsp-$name, for an Agda $name built from its git tag"
    fi ;;
esac

if [ "$extension" = 1 ]; then
  cd editor/vscode
  npm install --silent
  npm run --silent package
  code --install-extension agda-lsp-*.vsix --force
fi
