# Agda for VS Code (agda-lsp)

This extension adds support for [Agda](https://github.com/agda/agda) to VS Code,
through the [agda-lsp](https://github.com/qudomino/agda-lsp) language
server. It checks your files while you type and shows the goals in a panel
beside the editor. The commands and their keys are those of Agda's Emacs mode.

## Installation

The extension needs the `agda-lsp` program, which has to be built from source.
In a copy of the [repository](https://github.com/qudomino/agda-lsp),
`scripts/install.sh` builds the server, installs it as `~/.local/bin/agda-lsp`,
and installs this extension. The repository's README lists what the build needs.

If VS Code does not find the server, its `PATH` does not include `~/.local/bin`.
Set `agda-lsp.server.path` to the full path of the program instead.

The extension `banacorn.agda-mode` also handles `.agda` files. If you have it,
disable one of the two in each workspace.

## The goals panel

The panel is in the secondary side bar, and opens with the first Agda file. It
follows the cursor, and shows from top to bottom:

- the name of the file and whether it has been checked, with Agda's messages
  while a check is running;
- the type and context of the goal under the cursor;
- the other goals and the unsolved metas, with their types and line numbers;
- the errors and warnings;
- the output of the last command, which you can close with ×.

Click a goal, a meta, or the position of an error to go to it. Click a name to
go to its definition, or point at it to see its type. Locations in Agda's
messages are links as well, and so are the names in hovers over the code. A
label beside each goal and result says which normalisation it was printed with.

The button at the top right opens the display settings, which are kept for the
current workspace:

- the normalisation of goals and types, and the compute mode of *Compute normal
  form*. Until you choose them here, they are those of the settings
  `agda-lsp.rewrite` and `agda-lsp.computeMode`;
- whether to show implicit arguments, irrelevant arguments, and all the
  arguments of metavariables;
- whether to keep pattern synonyms unexpanded, and to write projections after
  their argument.

The options in the last two groups have Agda's defaults until you change them.
They are given to Agda as command-line options, so changing one checks the open
documents again. The setting `agda-lsp.agdaArgs`, a library's flags and a file's
`OPTIONS` pragma take precedence over them.

When you move to an editor that is not an Agda file, the side bar closes, and
the panel returns with the next Agda editor. Library files leave the side bar as
it is. Turn this off with `agda-lsp.panel.followEditor`. *Agda: Show the goals
panel* opens the panel at any time.

## Keys

`C-c C-l` stands for Ctrl+C followed by Ctrl+L, on macOS too. The commands are
in the command palette under *Agda*, with the titles in this table. The last
column is the command's identifier: after `agda-lsp.` in `keybindings.json`, and
after `:Agda` in the Neovim plugin.

| Keys | Command | Identifier |
|---|---|---|
| `C-c C-l` | Load | `load` |
| `C-c C-f` | Next goal | `nextGoal` |
| `C-c C-b` | Previous goal | `previousGoal` |
| `C-c C-SPC` | Give | `give` |
| `C-c C-r` | Refine | `refine` |
| `C-c C-m` | Elaborate and give | `elaborateGive` |
| `C-c C-c` | Case split | `makeCase` |
| `C-c C-a` | Auto | `auto` |
| `C-c C-s` | Solve constraints | `solve` |
| `C-c C-h` | Helper function type | `helperFunction` |
| `C-c C-t` | Goal type | `goalType` |
| `C-c C-e` | Context | `context` |
| `C-c C-,` | Goal type and context | `goalTypeContext` |
| `C-c C-.` | Goal type, context and inferred type | `goalTypeContextInfer` |
| `C-c C-;` | Goal type, context and checked type | `goalTypeContextCheck` |
| `C-c C-d` | Infer type | `infer` |
| `C-c C-n` | Compute normal form | `compute` |
| `C-c C-o` | Module contents | `moduleContents` |
| `C-c C-z` | Search about | `searchAbout` |
| `C-c C-w` | Why in scope | `whyInScope` |
| `C-c C-?` | Show goals | `metas` |
| `C-c C-=` | Show constraints | `constraints` |
| `C-c C-x C-c` | Compile | `compile` |
| `C-c C-x C-h` | Toggle display of implicit arguments | `toggleImplicit` |
| `C-c C-x C-i` | Toggle display of irrelevant arguments | `toggleIrrelevant` |
| `C-c C-x C-n` | Set normalisation | `setRewrite` |
| `C-c C-x C-a` | Abort | `abort` |
| `C-c C-x C-r` | Restart the language server | `restart` |

`C-c C-?` is bound as Ctrl+Shift+/, which is where `?` is on a US keyboard.

A command for a goal uses the text in the hole. If the command needs an
expression and the hole is empty, it asks for one. Infer type, compute, module
contents and why in scope also work outside a goal, where they ask for the
expression and use the top-level scope. Auto and solve work on the goal under
the cursor, or on all goals when there is none. The type that *Helper function
type* finds is copied to the clipboard.

These commands have no key: *Introduce*, *Check project*, *Choose Agda version*,
*Show Agda's version*, *Show the goals panel*, and separate commands to show and
to hide implicit and irrelevant arguments.

### Changing the keys

Set `agda-lsp.keybindings` to `false` to turn all of these keys off. To add your
own, bind a command in `keybindings.json`:

```json
{ "key": "ctrl+c ctrl+space", "command": "agda-lsp.give", "when": "editorTextFocus && editorLangId =~ /^(agda|lagda-[a-z]+)$/" }
```

This is also the remedy if vscode-neovim takes over Ctrl+C, which it binds to
escape. Your own bindings take precedence over those of every extension, so add
the chords that you use to that file.

On macOS, Ctrl+Space selects the previous input source, so `C-c C-SPC` does not
arrive. Turn that shortcut off in System Settings → Keyboard → Keyboard
Shortcuts → Input Sources.

### The prefix `C-u`

In the Emacs mode, `C-u` before a command changes how it runs. Here it works
only with `C-u C-c C-SPC`, which gives without checks such as termination and
positivity, and `C-u C-c C-r`, which introduces a pattern-matching lambda when
it refines an empty hole of function type.

For the other commands, bind a key with the normalisation that you want:

```json
{ "key": "ctrl+u ctrl+c ctrl+,", "command": "agda-lsp.goalTypeContext", "args": { "rewrite": "Normalised" } }
```

The arguments are `rewrite` and `computeMode`, with the values of the settings
of the same name, `expr` for the expression, `backend` for *Compile*, and `flag`
for the effect of `C-u` on give and refine. As in the Emacs mode, *Show goals*,
*Helper function type*, *Auto*, and *Solve constraints* outside a goal do not
normalise their results unless a binding asks for it.

## Settings

| Setting | Default | Meaning |
|---|---|---|
| `agda-lsp.server.path` | `"agda-lsp"` | The server program, as a name on the `PATH` or a full path. |
| `agda-lsp.server.env` | `{}` | Environment variables for the server. |
| `agda-lsp.server.maxHeap` | `""` | The most memory the server may use for its heap, such as `"8G"`. When it needs more, it stops with an error. Empty means half of the physical memory, and `"0"` no limit. |
| `agda-lsp.agdaArgs` | `[]` | Command-line options for Agda, such as `["--no-termination-check"]`. |
| `agda-lsp.checkOn` | `"edit"` | `"edit"` checks after each change. `"load"` checks only on *Load* and after a goal command that changes the text, as in the Emacs mode. |
| `agda-lsp.debounce` | `300` | How many milliseconds without an edit to wait for before checking. |
| `agda-lsp.rewrite` | `"Simplified"` | The normalisation of goals, contexts and types: `"AsIs"`, `"Instantiated"`, `"HeadNormal"`, `"Simplified"` or `"Normalised"`. |
| `agda-lsp.computeMode` | `"DefaultCompute"` | How *Compute normal form* evaluates. `"HeadCompute"` stops at the weak head normal form, `"IgnoreAbstract"` also unfolds abstract definitions, and `"UseShowInstance"` applies `show` and displays the string. |
| `agda-lsp.backend` | `"GHC"` | The backend for *Compile*. It has no effect at present, because *Compile* asks for a backend each time. |
| `agda-lsp.keybindings` | `true` | Whether the keys above are active in Agda files. |
| `agda-lsp.panel.followEditor` | `true` | Whether the side bar closes when you leave the Agda files and returns with them. If you have chosen another view in the side bar, that view stays. |
| `agda-lsp.decorations.hidden` | `[]` | The kinds of marks not to show in the text (below). |
| `agda-lsp.agda` | `""` | An `agda` program whose version the server should match. |
| `agda-lsp.agdaVersion` | `""` | The Agda version or commit of the server to start. |
| `agda-lsp.sourceDirectory` | `""` | Your copy of the agda-lsp repository, which the extension needs to build a server for another version. |

With `agda-lsp.checkOn` set to `"load"`, the goal commands use the last check,
and its highlighting and errors move with your edits. Showing or hiding implicit
and irrelevant arguments takes effect at once, and the other display options at
the next load.

To always compile with the same backend, bind *Compile* with a `backend`
argument: `GHC`, `GHCNoMain`, `JS`, `LaTeX`, `QuickLaTeX` or `HTML`. The command
saves the file first, since Agda compiles what is on disk.

## Colours

The names are coloured by your theme through VS Code's semantic highlighting, in
the editor, the panel and hovers. For `editor.semanticTokenColorCustomizations`,
the extension adds the modifiers `postulate`, `primitive`, `coinductive` (of a
constructor) and `generalizable` (of a variable), as in
`function.postulate:agda`.

Agda's other marks are backgrounds in fixed colours. You can hide any of these
kinds with `agda-lsp.decorations.hidden`:

| Kind | What it marks |
|---|---|
| `Hole` | a hole |
| `UnsolvedMeta`, `UnsolvedConstraint` | something that Agda could not infer |
| `TerminationProblem`, `PositivityProblem`, `CoverageProblem`, `ConfluenceProblem`, `InstanceProblem` | what the check of that name reports |
| `MissingDefinition` | a type signature without a definition |
| `Deadcode` | an unreachable clause or right-hand side |
| `CatchallClause` | a clause whose equation does not hold definitionally for every argument it matches |
| `ShadowingInTelescope` | a variable that is shadowed by a later one in the same telescope |
| `DottedPattern` | a dotted pattern |
| `CosmeticProblem` | a matter of style |

The number after each hole is an inlay hint, so `editor.inlayHints.enabled`
controls it.

## Choosing an Agda version

A server is linked with one version of Agda. If you also use `agda` on the
command line, or if a project needs a particular version, use a server that was
built for it. Otherwise the two do not share their interface files.

*Agda: Choose Agda version*, or a click on the version in the status bar, lists
the servers that you have installed. It can also match an `agda` program that
you pick, or write the version to a file named `.agda-version` in the workspace,
which the extension reads from then on. If there is no server for the version,
the extension offers to build one, provided that `agda-lsp.sourceDirectory` is
set.

The page on [Agda
versions](https://github.com/qudomino/agda-lsp/blob/main/docs/AGDA-VERSIONS.md)
explains how to build the servers and in which order these settings apply.

## Limitations

The limitations are those of the server, listed in the [repository's
README](https://github.com/qudomino/agda-lsp#limitations). In particular,
there is no input method for Unicode symbols, so you need another extension for
that.
