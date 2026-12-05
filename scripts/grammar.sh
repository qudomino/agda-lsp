#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
# Writes the keywords that the linked Agda's lexer reads into the TextMate grammar.
"$(cabal list-bin exe:agda-lsp)" --print-keywords | node editor/vscode/scripts/keywords.mjs
