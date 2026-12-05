#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
agda=${1:-}
release=$(sed -n 's/^ *build-depends: *Agda ==\([0-9.]*\)$/\1/p' agda-lsp.cabal | tail -n 1)
if [ -z "$agda" ] || [ "$agda" = "$release" ]; then
  echo "cabal.project dist-newstyle $release"
  exit 0
fi
case "$agda" in
  [0-9]*.[0-9]*)
    if [ ! -f "compat/agda-$agda.project" ]; then
      echo "agda-lsp does not support Agda $agda: there is no compat/agda-$agda.project" >&2
      exit 2
    fi
    project="cabal.project.$agda"
    { cat cabal.project; echo; cat "compat/agda-$agda.project"; } > "$project"
    echo "$project dist-$agda $agda"
    exit 0 ;;
esac
case "$agda" in
  *[!0-9a-f]* | ?????? | ????? | ???? | ??? | ?? | ?)
    echo "an Agda version is $release or a commit of github.com/agda/agda (at least seven hexadecimal digits)" >&2
    exit 2 ;;
esac
name=$(printf '%s' "$agda" | cut -c1-7)
cache="${XDG_CACHE_HOME:-$HOME/.cache}/agda-lsp"
repository="$cache/agda.git"
source="$cache/agda-$name"
project="cabal.project.$name"
mkdir -p "$cache"

if [ ! -d "$source/.git" ]; then
  if [ ! -d "$repository" ]; then
    partial=$(mktemp -d "$cache/agda.git.XXXXXX")
    trap 'rm -rf "$partial"' EXIT
    git clone -q --bare --filter=tree:0 https://github.com/agda/agda "$partial"
    mv "$partial" "$repository"
    trap - EXIT
  fi
  if ! commit=$(git -C "$repository" rev-parse -q --verify "$agda^{commit}"); then
    git -C "$repository" fetch -q --filter=tree:0 origin '+refs/heads/*:refs/heads/*' '+refs/tags/*:refs/tags/*'
    if ! commit=$(git -C "$repository" rev-parse -q --verify "$agda^{commit}"); then
      echo "no commit $agda in github.com/agda/agda" >&2
      exit 2
    fi
  fi
  partial=$(mktemp -d "$cache/agda-$name.XXXXXX")
  trap 'rm -rf "$partial"' EXIT
  git -C "$partial" init -q
  git -C "$partial" fetch -q --depth 1 https://github.com/agda/agda "$commit"
  git -C "$partial" checkout -q FETCH_HEAD
  mv "$partial" "$source"
  trap - EXIT
fi

if [ ! -f "compat/agda-$name.project" ]; then
  echo "warning: compat/agda-$name.project does not exist, so agda-lsp is built against the API of Agda $release; if that fails, add the file, setting the flag of the compat module that fits this commit" >&2
fi
{
  sed "s|^packages: \(.*\)$|packages: \1 $source|" cabal.project
  if [ -f "compat/agda-$name.project" ]; then cat "compat/agda-$name.project"; fi
} > "$project"
echo "$project dist-$name $name"
