# agda-lsp

agda-lsp is a language server for [Agda](https://github.com/agda/agda), with an
extension for VS Code and a plugin for Neovim. It checks a file as you edit it
and shows the goals and errors in a panel beside the code. The commands and
their keys are those of Agda's Emacs mode.

<img src="docs/images/case-split.gif" width="834" alt="Defining a function in Neovim: a case split, then an expression for each hole, with the goals panel on the right">

The server contains Agda itself, in version 2.9.0 unless you [build it for
another](docs/agda-versions.md). It does not use the `agda` program that you
may have installed.

## Features

- Files are checked as you type, without saving. While there is an error, the
  goals and types of the last successful check stay available.
- In a test on a large file, the results of most edits arrived a little sooner than
  in the Emacs mode. [Performance](docs/performance.md) gives the times.
- The goals panel shows the goal under the cursor and its context.
- Give, refine, case split, auto and the other commands run Agda's own code.
- Hovers, go to definition, references, rename, completion and an outline work
  as in other languages.
- Names in the panel and in hovers link to their definitions.
- Quick fixes add missing clauses and imports.
- *Check project* reports the problems in modules that you do not have open.
- Literate Agda and library files (`.agda-lib`) are supported.

Here refine (`C-c C-r`) and auto (`C-c C-a`) complete a proof by induction:

<img src="docs/images/proof.gif" width="834" alt="Proving that addition is associative: the panel shows the goal and its context as each hole is filled">

Here a hover shows the type of a function, and a link in it leads to a definition:

<img src="docs/images/hover.gif" width="834" alt="A hover showing the type of a function, and a jump from a name in that type to its definition">

## Installation

There are no prebuilt binaries. To build the server you need GHC 9.10.3 and
cabal, for example from [GHCup](https://www.haskell.org/ghcup/).

**VS Code** (1.106 or later) also needs npm, and the `code` command on your
`PATH`. The script builds and installs both the server and the extension:

```sh
git clone https://github.com/qudomino/agda-lsp.git
cd agda-lsp
scripts/install.sh
```

**Neovim** (0.11 or later): run `scripts/install.sh --no-extension` instead, and
then [add the plugin to your configuration](editor/nvim/README.md#installation).

The first build also compiles Agda, which takes a while. The server is installed
as `~/.local/bin/agda-lsp`, so that directory has to be on your `PATH`. To update,
run `git pull` and the script again.

## First use

Open a file such as this one, `Double.agda`:

```agda
module Double where

open import Agda.Builtin.Nat

double : Nat → Nat
double n = ?
```

The `?` becomes a hole, `{! !}`. Put the cursor in it, press `C-c C-c` (Ctrl+C
twice) to split on a variable, and enter `n`:

```agda
double zero = {! !}
double (suc n) = {! !}
```

Type `zero` in the first hole and press `C-c C-SPC` to give it. `C-c C-f` moves to
the next hole, where you can give `suc (suc (double n))`.

The guides for [VS Code](editor/vscode/README.md) and
[Neovim](editor/nvim/README.md) list the other keys. In another editor, any LSP
client can start `agda-lsp` and use the standard features, but the panel and most
commands need a client that knows [the server's own
requests](docs/design.md#the-protocol).

To change the code, start with [Development](docs/development.md).

## Limitations

- Changes to a module reach the modules that import it when you save it.
- Operators cannot be renamed, and a name that other modules can use cannot be
  renamed while a module of the project has errors.
- Renaming a module or record leaves qualified names such as `Pair.left` as they
  were, and renaming a hidden argument leaves `{n = 1}`.
- References leave out modules that have errors and are not open.
- The Emacs mode's commands `C-c C-i` (a backend's interactive command) and
  `C-c C-x C-d` (remove goals and highlighting) are missing.
- There is no input method for Unicode symbols. You need another extension or
  plugin for that.

## Use of AI

This project was designed and directed by a software engineer with a formal education in
computer science and extensive experience of building software without AI. The code was
written largely by AI agents, under their direction.

## Licence

agda-lsp is under the [MIT licence](LICENSE). The copy of the `lsp` library in
`vendor/lsp` keeps [its own](vendor/lsp/LICENSE).
