# agda-lsp

agda-lsp is a language server for [Agda](https://github.com/agda/agda), with an
extension for VS Code and a plugin for Neovim. It checks a file while you edit
it, including the changes you have not saved, and a panel beside the code shows
the goals, their contexts and the errors. The goal commands and their keys are
those of Agda's Emacs mode.

The server does not run `agda` in the background. It is linked with Agda as a
library and calls the type checker directly. It is built for Agda 2.9.0 by
default, and can be [built for another version](docs/AGDA-VERSIONS.md).

## What it does

- It checks the file when you pause typing, and a newer edit cancels a check
  that is still running. As in the Emacs mode, Agda does not check the
  declarations before your edit again, and typing inside a hole does not start a
  check. While the file has an error, you can still use the goals and types from
  the last check that succeeded. A setting makes it check a file only when you
  load it.
- The panel shows the type and context of the goal under the cursor, the other
  goals, the unsolved metas, the errors and warnings, and the output of the last
  command. Names in it link to their definitions. Errors and warnings carry
  Agda's own names for them as their codes.
- Give, refine, case split, auto, solve and the other commands run Agda's own
  implementations. After a command that writes new holes, the cursor moves into
  the first of them.
- Names are coloured by Agda's own highlighting. Holes, unsolved metas,
  termination and coverage problems, unreachable clauses and similar are marked
  in the text.
- Hovering shows the type and kind of a name, the type of a bound variable, the
  goal and context of a hole, and any unsolved metas. There is also go to
  definition, find references, rename, an outline, folding and completion.
- One quick fix adds the clauses that a function is missing. Another opens the
  import of a module that exports a name which is not in scope, chosen from the
  modules Agda has loaded since the server started.
- The command *Check project* checks the modules of the project that you do not
  have open, and reports their problems.
- Library files (`.agda-lib`) show Agda's errors, dependencies that are not
  installed and directories that do not exist. Field names, installed libraries
  and directories are completed, and the libraries under `depend:` link to their
  files. In a module that no library file covers, a code action on the `module`
  line creates one.

Literate Agda is supported in every format that Agda reads: LaTeX, Markdown,
reStructuredText, Org, Typst and Forester.

## Installation

There are no prebuilt binaries, and the extension is not on the VS Code
Marketplace, so you build both from this repository. You need:

- GHC 9.10.3 and cabal, for example from
  [GHCup](https://www.haskell.org/ghcup/);
- for VS Code, version 1.106 or later with its `code` command on your `PATH`,
  and Node.js with npm;
- for Neovim, version 0.11 or later.

For VS Code, this builds the server and installs it together with the extension:

```sh
git clone https://github.com/qudomino/agda-lsp.git
cd agda-lsp
scripts/install.sh
```

For Neovim, build only the server with `scripts/install.sh --no-extension`, and
then [add the plugin to your configuration](editor/nvim/README.md#installation).

The first build compiles Agda itself and takes a while. The server is installed
as `~/.local/bin/agda-lsp`, and that directory has to be on the `PATH` that your
editor sees. To update, run `git pull` and the same script again. An editor that
is open restarts its server when the installed file changes.

## First use

Open a file such as this one, `Double.agda`:

```agda
module Double where

open import Agda.Builtin.Nat

double : Nat → Nat
double n = ?
```

After the check, the `?` becomes a hole, `{! !}`. Put the cursor in it, and the
panel shows the goal:

```
Goal ?0
Nat
Context
n : Nat
```

Press `C-c C-c` (Ctrl+C twice) to split on a variable, and enter `n`. The clause
is replaced and the cursor moves into the first new hole:

```agda
double zero = {! !}
double (suc n) = {! !}
```

Type `zero` in the hole and press `C-c C-SPC` to give it. `C-c C-f` moves to the
next hole, where you can give `suc (suc (double n))`. All the keys are in [the
table in the VS Code guide](editor/vscode/README.md#keys), which applies to
Neovim too.

## Documentation

- [Using it in VS Code](editor/vscode/README.md): keys, the panel and the
  settings.
- [Using it in Neovim](editor/nvim/README.md): the same for the plugin.
- [Agda versions](docs/AGDA-VERSIONS.md): building servers for other versions of
  Agda, choosing one for a project, and using the same Agda on the command line.
- [Development](docs/DEVELOPMENT.md): building, testing and changing the code.
- [Design](docs/DESIGN.md): how the server and the two plugins work.

In another editor, any LSP client can start `agda-lsp`, which takes no arguments
and speaks LSP on its standard input and output. The standard features work
there, and the commands for a hole are offered as code actions. The panel and
the other commands need a client written for them, using the [requests described
in the design](docs/DESIGN.md#the-protocol).

## Limitations

- A file is checked with its unsaved changes, but the modules it imports are
  read from disk. The modules that import a file see your changes to it only
  after you save it. Changes that other programs make to a file are noticed as
  well.
- Completion offers keywords, the modules that can follow `import`, the names in
  scope at the top level of the module, the names defined in the file, and the
  variables of the clause or goal. It does not offer a name that is brought into
  scope by an `open` inside a nested module.
- Rename refuses operators, as the old name and as the new one, and names
  defined outside the project. It also refuses a name that other modules can use
  while any module of the project has errors, since the uses in that module are
  unknown. Uses through another name, given by `renaming`, are left as they are.
  If the new name clashes with one already in scope, you find out from Agda's
  error afterwards.
- References do not include uses in a module that is not open and has errors.
  The search for a symbol in the workspace covers only the open files.
- The first hover on a variable bound by a lambda or a `let`, outside a goal,
  checks the file once more to find its type.
- Two commands of the Emacs mode are missing: running a backend's interactive
  command (`C-c C-i`) and removing the goals and highlighting (`C-c C-x C-d`).
- There is no input method for Unicode symbols. You need a separate extension or
  plugin for that.

## Licence

agda-lsp has no licence at present. The copy of the `lsp` library in
`vendor/lsp` keeps [its own](vendor/lsp/LICENSE).
