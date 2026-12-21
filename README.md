# agda-lsp

A language server for Agda 2.9.0 that links Agda as a library and type-checks
the editor's text in its own process, with a VS Code extension and a Neovim
plugin that add a goals panel. See `docs/DESIGN.md` for how it works.

## Features

- Checking while you type (debounced, cancelled by newer edits), of the
  editor's text rather than the saved file. As in the Emacs mode, a check
  after an edit reuses Agda's results for the declarations before it. Typing inside a hole does not
  check again, and when the file has an error, what the last successful
  check found stays usable. With `agda-lsp.checkOn` set to `load`, a file
  is checked only by Load (`C-c C-l`) and after a goal command that changes
  its text, as in the Emacs mode; goal commands use the last check, and its
  highlighting and errors follow the edits.
- Diagnostics: errors, warnings and unsolved metas, with Agda's name for
  each as its code.
- Semantic highlighting from Agda's own highlighting, with modifiers for
  postulates, primitives, coinductive constructors and generalizable
  variables; Agda's problem categories (unsolved metas, termination,
  coverage, dead code, …) and the holes as backgrounds; goal numbers after
  the holes.
- Hover: the type and kind of names, the type of bound variables (pattern,
  lambda, let and module parameters), the goal and context of a hole, the
  unsolved metas at the position with their types, and for any other token
  its kind (keyword, pragma, symbol, …).
- Quick fixes: adding the clauses that coverage checking finds missing, as
  Agda prints them, each with a hole; for a name that is not in scope,
  opening the import of a module that exports it, among the modules Agda
  has loaded since the server started.
- Go to definition, references and highlights of a name, document and
  workspace symbols, folding, rename, completion of keywords, names in
  scope, qualified names, local variables, and module names after
  `import`.
- The project: **Agda: Check project** checks the modules of the current
  file's project (the include directories of its `.agda-lib`, or its project
  root) that are not open, as importing them would: a module whose interface
  and imports are up to date is read from its interface, and the others are
  checked. Their errors and warnings appear in Problems. References include
  the uses in those modules, and renaming a name defined in the project
  edits its uses in all of them, after bringing them up to date the same way.
- Every command of Agda's Emacs mode, run by Agda's own implementation: give,
  refine, introduce, elaborate and give, case split, auto, solve, helper
  function, goal type and context (with inferred or checked type), infer,
  compute, module contents, search about, why in scope, constraints, goals,
  compile, implicit and irrelevant argument display, abort. `?` becomes
  `{! !}` after a check, as in the Emacs mode. After give, refine,
  elaborate and give, introduce, auto and case split, the cursor moves into
  the first hole of the text they wrote.
- A goals panel in VS Code and Neovim: Agda's progress while a file is checked (the
  modules it is checking), the goal under the cursor with its context, all
  goals, the unsolved metas with their types and lines, errors and
  warnings, and the output of the last command, rendered as Agda prints
  them, in the theme's colours, with names that link to their definition
  and show their type on hover. Errors, and the locations Agda prints, link
  to their place in the file. Its settings button chooses the
  normalisation, the compute mode and how Agda prints terms.
- Names in hovers, and each module of a qualified name, link to their
  definition.
- Library files (`.agda-lib`): highlighting; Agda's errors and warnings in
  them while you type, and the libraries under `depend:` that Agda cannot
  find, and the directories under `include:` that do not exist; links from
  the libraries to their library files, and go to definition of them; hover
  for the libraries, the directories and the field names; completion of the
  field names, of the installed libraries under `depend:` and of the
  directories under `include:`. A code action fills an empty library file,
  and on the `module` line of a file that no library file covers, one
  creates a library file in the root of its project.

## Building

Needs GHC 9.10.3 and cabal (for example from ghcup).

```sh
cabal build
cabal install exe:agda-lsp --overwrite-policy=always   # into ~/.local/bin or ~/.cabal/bin
cabal test
```

The first build compiles Agda 2.9.0 as a library, which takes a while.

The keywords of the VS Code grammar and of the Neovim syntax are those the
linked Agda's lexer reads; `scripts/grammar.sh` writes them, and a test fails
when they differ.

`scripts/install.sh` builds the server, installs it as `~/.local/bin/agda-lsp`
and installs the VS Code extension; the extension restarts the server when
the binary changes.

`agda-lsp --agda ARGS` runs Agda itself, the same build the server links, so
that both use the same interface files:

```sh
printf '#!/bin/sh\nexec agda-lsp --agda "$@"\n' > ~/.local/bin/agda && chmod +x ~/.local/bin/agda
```

### Several Agda versions

A server links one Agda, and only that Agda's interface files are
compatible with it. The default is the 2.9.0 release. To build one for
another Agda, give a release version (2.8.0 is supported) or a commit:

```sh
scripts/install.sh --agda 2.8.0       # installs ~/.local/bin/agda-lsp-2.8.0
scripts/install.sh --agda bb9e13d     # installs ~/.local/bin/agda-lsp-bb9e13d
scripts/test.sh --agda 2.8.0          # runs the tests against it
```

A release is built from Hackage; a release's server is also linked
under the short commit of its git tag (`agda-lsp-3d04bac` for 2.8.0), so
that an `agda` built from the tagged source, which reports that commit,
finds it, and `agda-lsp` is a link to the server of the release the
default build uses. **Agda: Choose Agda version** lists each server once. A commit is checked out under `~/.cache/agda-lsp/agda-COMMIT`
and built there. With Agda 2.8, printed terms carry no definition sites,
so names in the panel and in hovers are not coloured by kind or linked. Differences in Agda's API between versions are in
`AgdaLsp.Agda.Compat`, with one implementation per version in `compat/`,
selected by a cabal flag that `compat/agda-COMMIT.project` sets.

In VS Code, `agda-lsp.agda` names the `agda` executable whose Agda the
server should match: the extension starts `agda-lsp-COMMIT` for the commit
that `agda --version` reports and gives it that Agda's data directory
(`agda --print-agda-data-dir`), so both read and write the same interface
files. If that executable reports the wrong commit, set
`agda-lsp.agdaVersion` to the right one, in the same settings as
`agda-lsp.agda`; an `agda-lsp.agdaVersion` set in a more specific place (a
workspace over the user settings) chooses a server on its own, which then
uses its own data directory. The status bar shows the version
in use; **Agda: Choose Agda version** switches it, and offers to build a
missing server when `agda-lsp.sourceDirectory` names this repository.

A project can name its Agda in a `.agda-version` file at its root, holding a
version or commit such as `2.9.0` or `bb9e13d`. The extension uses it unless
the workspace's own settings name an Agda, and **Agda: Choose Agda version**
can create or change it. For the command line, `scripts/agda` reads the same
file (searching from the current directory upwards) and runs that version's
`agda-lsp-VERSION --agda`, or the next `agda` on `PATH` when there is no such
file. Link it as `agda` in a directory that comes before any other `agda`
on `PATH`:

```sh
ln -s "$PWD/scripts/agda" DIRECTORY/agda
```

Agda records its commit only when the module holding it is compiled, so an
incrementally rebuilt Agda can report an older commit than it was built
from. The interface version tells them apart: it is the third field of an
`.agdai` file's header (bytes 16 to 23, little-endian), and
`currentInterfaceVersion` in `src/full/Agda/TypeChecking/Serialise.hs` of
each commit.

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

vscode-neovim binds `Ctrl+C` to escape, and VS Code may give that binding
precedence over the chords. Bindings in the user's `keybindings.json` take
precedence over every extension's, so add the chords there:

```json
{ "key": "ctrl+c ctrl+space", "command": "agda-lsp.give", "when": "editorTextFocus && editorLangId =~ /^(agda|lagda-[a-z]+)$/" }
```

On macOS, `Ctrl+Space` selects the previous input source unless that
shortcut is turned off in System Settings → Keyboard → Keyboard Shortcuts →
Input Sources.

The panel's settings button chooses, for the current workspace, the
normalisation of goals and types, the compute mode, and Agda's printing
options: whether implicit arguments, irrelevant arguments and all arguments
of metavariables are shown, whether pattern synonyms are kept, and whether
projections are written after their argument. Until a workspace chooses
them, the normalisation and the compute mode are the settings
`agda-lsp.rewrite` and `agda-lsp.computeMode`, and the printing options are
Agda's defaults. The printing options are given to Agda before
`agda-lsp.agdaArgs`, so those arguments, a library's flags and a file's
`OPTIONS` take precedence over them; changing one checks the open documents
again. The toggle and show/hide commands for implicit and irrelevant
arguments (`C-c C-x C-h`, `C-c C-x C-i`) change the same options. The panel
names the normalisation (or, for compute, the compute mode) that each goal
and result was produced with. As in the Emacs mode, show goals, auto, solve (outside a
goal) and the helper function type show their results as they are unless a
normalisation is asked for. A key binding can pass another one to a command:

```json
{ "key": "ctrl+u ctrl+c ctrl+,", "command": "agda-lsp.goalTypeContext", "args": { "rewrite": "Normalised" } }
```

## Neovim

`editor/nvim` is a plugin for Neovim 0.11 or later, without dependencies.
With lazy.nvim:

```lua
{ dir = "~/git/agda-lsp/editor/nvim", main = "agda-lsp", lazy = false, opts = {} }
```

It starts the server for `.agda`, literate Agda and `.agda-lib` files, and
Neovim's own LSP client provides diagnostics, semantic highlighting,
definitions, references, symbols, rename and completion. The plugin adds the
goals panel, the commands, the goal numbers and the backgrounds of holes and
problems.

The keys are those in the table above, in normal and insert mode. The Emacs
mode's `C-u` is `<leader>u`, pressed up to three times before a chord: for
example, `<leader>u<leader>u C-c C-,` shows the goal normalised, as
`C-u C-u C-c C-,` does in the Emacs mode. `C-,`, `C-.`,
`C-;`, `C-=` and `C-?` need a terminal with the kitty keyboard protocol
(Ghostty, kitty, WezTerm, foot, …). While these keys are mapped, a `C-c` on its
own in insert mode takes effect after `timeoutlen`. Neovim takes `C-c` as an
interrupt when it is busy, as for any mapping that starts with it.

Every command is also `:Agda NAME`, with completion, such as `:Agda makeCase n`
or `:Agda compile GHC`; `:Agda! give` is give with `C-u`. The commands without
a key are `panel` (open or close it), `hover`, `settings`, `setComputeMode`,
`chooseAgda`, `checkProject`, `intro`, `version`, and the `show` and `hide`
forms of the printing options.

In the panel:

| Key | |
|---|---|
| `<CR>`, `gd`, double click | go to the goal, meta, problem, location or definition under the cursor |
| `K`, `gh` | the type of the name under the cursor |
| `s` | display settings: normalisation, compute mode, printing options |
| `x` | dismiss the last command's output |
| `q` | close the panel, until the next command |

`require("agda-lsp").hover()` shows the server's hover in the colours of the
semantic highlighting; in it (call it twice to enter it) `<CR>` goes to the
definition of a name. `require("agda-lsp").status()` is the Agda version in
use, for a status line.

The options are the names of the VS Code settings below without the
`agda-lsp.` prefix, with these defaults:

```lua
{
  server = { path = "agda-lsp", env = {}, maxHeap = "" },
  agda = "", agdaVersion = "", agdaArgs = {}, sourceDirectory = "",
  checkOn = "edit", debounce = 300,
  rewrite = "Simplified", computeMode = "DefaultCompute", backend = "GHC",
  keybindings = true,
  decorations = { hidden = {} },
  -- Neovim only
  prefixKey = "<leader>u",
  goalNumbers = true,
  panel = { auto = true, position = "right", size = 0.38 }, -- or "bottom"; a fraction, or columns or lines
  projectSettings = nil, -- function(root) returning options for that project
}
```

With `panel.auto`, the panel opens with the first Agda window of a tab page
and closes when the tab page no longer shows an Agda file. The server is
chosen as in VS Code (`.agda-version`, `agda`, `agdaVersion`), with
`projectSettings` in the place of the workspace's settings. What
`:Agda chooseAgda` and the display settings choose is kept per project in
Neovim's state directory. The LSP configuration can be extended with
`vim.lsp.config("agda_lsp", { … })`.

The names in the panel and in hovers have the highlight groups of semantic
tokens (`@lsp.type.function.agda`, `@lsp.typemod.function.postulate.agda`, …);
the holes and problems are `AgdaHole`, `AgdaUnsolvedMeta`,
`AgdaTerminationProblem` and so on, by the names of `decorations.hidden`.

## Settings

- `agda-lsp.agdaArgs`: Agda's command-line options.
- `agda-lsp.checkOn`: `edit` checks after each change (the default), `load`
  only on Load and after a goal command that changes the text.
- `agda-lsp.rewrite`, `agda-lsp.computeMode`: the normalisation and compute
  mode until a workspace chooses them in the panel.
- `agda-lsp.backend`: the backend of *Compile*.
- `agda-lsp.decorations.hidden`: kinds of decorations not to show.
- `agda-lsp.keybindings`: the Emacs mode's key chords.
- `agda-lsp.panel.followEditor`: close the secondary side bar when you move
  from an Agda editor to another while the goals panel is showing, and show the
  panel again when you return to an Agda editor; a view you chose in the side
  bar instead of the panel is kept, and library files leave the side bar as it
  is. The first Agda editor always shows the panel (on by default).

## Limitations

- An open document is checked with its unsaved text, but the modules it
  imports are read from disk: save a module for the modules importing it to
  see its changes. Changes made on disk by other programs are picked up too.
- Rename refuses operators, names defined outside the project, and names
  whose uses in some module are unknown because it has errors. Uses through
  another name given by `renaming` are kept, and a clash of the new name
  with one already in scope shows up as Agda's error after the rename.
- References in the modules that are not open come from importing them; a
  module with errors contributes none until it is fixed.
- The first hover on a variable bound by a lambda or let checks the file
  once more.
