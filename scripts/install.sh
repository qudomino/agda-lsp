#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
cabal build exe:agda-lsp
mkdir -p "$HOME/.local/bin"
install -m 755 "$(cabal list-bin exe:agda-lsp)" "$HOME/.local/bin/agda-lsp"
cd editor/vscode
npm install --silent
npm run --silent package
code --install-extension agda-lsp-*.vsix --force
