# agda-lsp

agda-lsp is a language server for [Agda](https://github.com/agda/agda), with an
extension for VS Code and a plugin for Neovim. It checks a file as you edit it
and shows the goals and errors in a panel beside the code. The commands and
their keys are those of Agda's Emacs mode.

<img src="docs/images/case-split.gif" width="834" alt="Defining a function in Neovim: a case split, then an expression for each hole, with the goals panel on the right">

The server contains Agda as a library and does not run the `agda` program. Each
server is therefore tied to one version of Agda, which is 2.9.0 unless you
[build it for another](docs/agda-versions.md).

## Features

- Unsaved changes are checked when you pause typing. While the file has an
  error, you can still use the goals and types of the last successful check.
- The panel shows the goal under the cursor with its context, and the names in
  it link to their definitions.
- Give, refine, case split, auto and the other commands run Agda's own code, so
  they behave as in the Emacs mode.
- Hovers, go to definition, references, rename, completion and an outline work
  as in other languages. Names are coloured by Agda's own highlighting.
- Quick fixes add the clauses that a function is missing, or import a name that
  is not in scope from a module that Agda has already loaded.
- *Check project* reports the problems in modules that you do not have open.
- Library files (`.agda-lib`) have completion and error messages too, and
  literate Agda works in every format that Agda reads.

Here refine (`C-c C-r`) and auto (`C-c C-a`) complete a proof by induction. The
panel shows what each hole still needs:

<img src="docs/images/proof.gif" width="834" alt="Proving that addition is associative: the panel shows the goal and its context as each hole is filled">

The type in a hover has links too. In Neovim, `K` shows it, a second `K` moves the
cursor into it, and Enter opens the definition of the name under the cursor:

<img src="docs/images/hover.gif" width="834" alt="A hover showing the type of a function, and a jump from a name in that type to its definition">

## Installation

There are no prebuilt binaries. To build the server you need GHC 9.10.3 and
cabal, for example from [GHCup](https://www.haskell.org/ghcup/).

**VS Code** (1.106 or later). You also need npm, and the `code` command on your
`PATH`. This builds and installs both the server and the extension:

```sh
git clone https://github.com/qudomino/agda-lsp.git
cd agda-lsp
scripts/install.sh
```

**Neovim** (0.11 or later). Run `scripts/install.sh --no-extension` instead, and
then [add the plugin to your configuration](editor/nvim/README.md#installation).

The first build compiles Agda itself, which takes a while. The server is
installed as `~/.local/bin/agda-lsp`, so that directory has to be on your
`PATH`. To update, run `git pull` and the script again.

## First use

Open a file such as this one, `Double.agda`:

```agda
module Double where

open import Agda.Builtin.Nat

double : Nat → Nat
double n = ?
```

After the check, the `?` becomes a hole, `{! !}`. Put the cursor in it, and the
panel shows the goal, `Nat`, and its context, `n : Nat`.

Press `C-c C-c` (Ctrl+C twice) to split on a variable, and enter `n`. The cursor
moves into the first new hole:

```agda
double zero = {! !}
double (suc n) = {! !}
```

Type `zero` there and press `C-c C-SPC` to give it. `C-c C-f` moves to the next
hole, where you can give `suc (suc (double n))`. The first recording on this page
shows these steps in Neovim.

The guides for [VS Code](editor/vscode/README.md) and
[Neovim](editor/nvim/README.md) have the rest of the keys and the settings. If
you want to change the code, start with [Development](docs/development.md) and
[Design](docs/design.md).

In another editor, any LSP client can start `agda-lsp` and use the standard
features. The panel and most of the commands need a client written for them,
with the [requests listed in the design](docs/design.md#the-protocol).

## Limitations

- Imported modules are read from disk, so save a module before you use its
  changes in another.
- Rename does not work for operators. A name that other modules can use cannot be
  renamed while any module of the project has errors.
- Renaming a module or a record does not change its name in front of a dot, as in
  `Pair.left`, and renaming a hidden argument does not change `{n = 1}`.
- References leave out modules that have errors and are not open.
- Two commands of the Emacs mode are missing: running a backend's interactive
  command (`C-c C-i`), and removing the goals and highlighting (`C-c C-x C-d`).
- There is no input method for Unicode symbols, so you need another extension or
  plugin for that.

## Use of AI

This project was designed and directed by a software engineer with a formal education in
computer science and extensive experience of building software without AI. The code was
written largely by AI agents, under their direction.

## Licence

agda-lsp is under the [MIT licence](LICENSE). The copy of the `lsp` library in
`vendor/lsp` keeps [its own](vendor/lsp/LICENSE).
