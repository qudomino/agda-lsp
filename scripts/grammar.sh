#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
# Writes the keywords that the linked Agda's lexer reads into the TextMate grammar and the Neovim syntax.
words=$("$(cabal list-bin exe:agda-lsp)" --print-keywords | LC_ALL=C sort)
echo "$words" | node editor/vscode/scripts/keywords.mjs
WORDS=$(echo $words) perl -pi -e 's/^(syntax keyword agdaKeyword ).*/$1$ENV{WORDS}/' editor/nvim/syntax/agda.vim
