# agda-lsp

A language server for Agda 2.9.0 that links Agda as a library and type-checks
the editor's text in its own process, and a VS Code extension with a goals
panel. See `docs/DESIGN.md` for how it works.

## Features

- Checking while you type (debounced, cancelled by newer edits), of the
  editor's text rather than the saved file.
- Diagnostics: errors, warnings and unsolved metas.
- Semantic highlighting from Agda's own highlighting.
- Hover: the type and kind of names, and the goal of a hole.
- Go to definition, references in open documents, document symbols,
  completion of keywords and names in scope.
- Every command of Agda's Emacs mode, run by Agda's own implementation: give,
  refine, introduce, elaborate and give, case split, auto, solve, helper
  function, goal type and context (with inferred or checked type), infer,
  compute, module contents, search about, why in scope, constraints, goals,
  compile, implicit and irrelevant argument display, abort.
- A goals panel in VS Code: the goal under the cursor with its context, all
  goals, unsolved metas, errors and warnings, and the output of the last
  command.

## Building

Needs GHC 9.10.3 and cabal (for example from ghcup).

```sh
cabal build
cabal install exe:agda-lsp --overwrite-policy=always   # into ~/.local/bin or ~/.cabal/bin
cabal test
```

The first build compiles Agda 2.9.0 as a library, which takes a while.

## VS Code

```sh
cd editor/vscode
npm install
npm run package
code --install-extension agda-lsp-0.1.0.vsix
```

Set `agda-lsp.server.path` if `agda-lsp` is not on the `PATH` VS Code sees.

The extension and `banacorn.agda-mode` both handle `.agda` files; disable one
of them in a workspace.

### Keys

In Agda files the Emacs mode's chords work (turn them off with
`agda-lsp.keybindings`):

| Keys | Command |
|---|---|
| `C-c C-l` | load |
| `C-c C-SPC` | give |
| `C-c C-r` | refine |
| `C-c C-m` | elaborate and give |
| `C-c C-c` | case split |
| `C-c C-a` | auto |
| `C-c C-s` | solve |
| `C-c C-h` | helper function type |
| `C-c C-t` | goal type |
| `C-c C-e` | context |
| `C-c C-,` | goal type and context |
| `C-c C-.` | goal type, context and inferred type |
| `C-c C-;` | goal type, context and checked type |
| `C-c C-d` | infer type |
| `C-c C-n` | compute normal form |
| `C-c C-o` | module contents |
| `C-c C-z` | search about |
| `C-c C-w` | why in scope |
| `C-c C-?` | show goals |
| `C-c C-=` | show constraints |
| `C-c C-f`, `C-c C-b` | next and previous goal |
| `C-c C-x C-c` | compile |
| `C-c C-x C-h` | toggle implicit arguments |
| `C-c C-x C-i` | toggle irrelevant arguments |
| `C-c C-x C-n` | set the normalisation |
| `C-c C-x C-a` | abort |
| `C-c C-x C-r` | restart the server |

The normalisation of goals and types is the setting `agda-lsp.rewrite`, also
chosen in the panel. A key binding can pass another one to a command:

```json
{ "key": "ctrl+u ctrl+c ctrl+,", "command": "agda-lsp.goalTypeContext", "args": { "rewrite": "Normalised" } }
```

## Limitations

- An open document is checked with its unsaved text, but the modules it
  imports are read from disk: save a module for the modules importing it to
  see its changes.
- References cover the documents that are open.
