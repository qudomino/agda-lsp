# agda-lsp: design

A language server for Agda that links Agda 2.9.0 as a library and type-checks
the editor's text inside the server process. A VS Code extension in
`editor/vscode` starts it and adds a goals panel.

## Checking

Agda's interaction state is global: one `TCState` (signature, metas,
interaction points, loaded interfaces) and one `CommandState` (the current file
and its interaction points). All Agda work therefore runs on one worker thread,
which takes jobs from a queue. Request handlers never touch Agda's state
directly.

A check of a document:

1. waits 300 ms after the last change to the document (debounce), and is
   cancelled if another change arrives first;
2. restores the state saved after the document's last check (or a fresh one),
   keeping the persistent state, i.e. the interfaces loaded so far;
3. parses the editor's text: `parseSourceText`, a copy of
   `Agda.Interaction.Imports.parseSource` that takes the text instead of
   reading the file;
4. type-checks it with `typeCheckMain`, as Agda's `cmd_load'` does, with the
   file's own path, so ranges, the project root and `.agda-lib` lookup refer to
   the real file;
5. builds a `Snapshot` from the resulting state (below), saves the state for the
   document, and publishes diagnostics.

Imported modules are read from disk. Unsaved changes in an open document reach
the documents importing it only once saved; this keeps the interfaces in the
project's `_build` the single source of truth for imports.

Cancelling a check (a newer change arrived) interrupts the worker with an
asynchronous exception and restores the state saved before the check, as
Agda's own abort does.

Each open document has its own saved `(TCState, CommandState)`. A goal command
on document A after a check of document B restores A's state instead of
re-checking A.

## Snapshots

A snapshot is computed in the worker right after a check, while the state is
valid, and holds plain data. Requests that only read (hover, definition,
references, semantic tokens, symbols, completion, the goals panel) are answered
from the latest snapshot without waiting for the worker.

- **Text**: the checked text, for converting Agda's positions (1-based code
  point offsets, line and column) to LSP positions (0-based, UTF-16 code
  units). Agda sources use characters outside the BMP (`𝔹`, `𝟘`), so the two
  differ.
- **Tokens**: Agda's highlighting (`stSyntaxInfo`): per range, the aspect
  (keyword, name kind, …), other aspects (unsolved meta, termination problem,
  …) and the definition site of names.
- **Names**: for every definition of the module and of the names its tokens
  refer to, the binding site, kind and rendered type.
- **Goals**: every interaction point: range, rendered type, and context
  (names and types), both as written and normalised.
- **Diagnostics**: the error (if the check failed), the warnings, and the
  unsolved goals and metas.
- **Scope**: the names in scope at the top level of the module, for
  completion.
- **Symbols**: the module's definitions, nested by submodule.

## LSP features

| Feature | Source |
|---|---|
| Diagnostics | snapshot |
| Semantic tokens | snapshot tokens: name kinds, keywords, literals, comments, holes |
| Go to definition | definition site of the token under the cursor |
| References | tokens with the same definition site, in all open documents' snapshots |
| Hover | name: kind and type; hole: goal and context |
| Document symbols | snapshot symbols |
| Completion | keywords and names in scope |
| Code actions at a goal | give, refine, case split, auto: run as Agda's interaction commands in the worker, with the document's saved state; the edits come from Agda's `Resp_GiveAction` and `Resp_MakeCase` |
| `agda/goals` request | goals of a document and the goal under the cursor, for the panel |
| `agda/checked` notification | sent after each check, so the panel can refresh |

## VS Code extension

- Starts `agda-lsp` (setting `agda-lsp.server.path`).
- Goals panel: a webview in the side bar listing the document's goals, with
  the type and context of the goal under the cursor, a normalise toggle, and
  click to jump to a goal.
- Commands: give, refine, case split, auto (code actions at the cursor), next
  and previous goal, restart.
- A minimal TextMate grammar for comments, strings and pragmas; everything else
  is coloured by semantic tokens.

## Tests

`test/` drives the server with `lsp-test` against small fixture projects in
`test/fixtures`: diagnostics with correct UTF-16 ranges, hover, definition
across modules, references, symbols, completion, semantic tokens, each goal
action, the goals request, cancellation under rapid edits, and that an
exception in one request does not stop the server.
