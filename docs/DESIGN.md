# Design

This document explains how agda-lsp works, for a programmer who is about to
change it. [DEVELOPMENT.md](DEVELOPMENT.md) says how to build and test it, and
which files a typical change touches.

## Overview

There are two processes: the editor, with the extension or plugin in it, and the
server.

```
 editor                                      server (agda-lsp)
+-----------------------------+             +--------------------------------------+
| LSP client                  |  LSP over   | request handlers  (Server.hs)        |
|   diagnostics, tokens, ...  |  stdin and  |        |                  |          |
|                             |  stdout     |   snapshots           checks and     |
| extension or plugin         | <---------> |   (plain data)        commands       |
|   goals panel, commands,    |  and agda/* |        ^                  |          |
|   keys, marks in the text   |  messages   |        +------ Agda's state (one)    |
+-----------------------------+             +--------------------------------------+
```

The server is linked with Agda as a library. It keeps the text of each open
document, checks it with Agda, and copies what the editor may ask for into a
*snapshot*: the tokens, the types of names, the goals, the diagnostics and so
on. Most requests are answered from the snapshot, without using Agda. Goal
commands and a few other requests do need Agda, and take turns with the checks.

The server speaks the Language Server Protocol, extended by a few requests and
notifications whose names begin with `agda/`. The two editor clients use the
same ones.

### Where the code is

| Module in `src/AgdaLsp` | Contents |
|---|---|
| `Server` | the handlers, the scheduling of checks, the running of commands |
| `Agda.Session` | Agda's state: one lock, the saved state of each document, loading a text, running a command |
| `Agda.Compat` | what differs between versions of Agda, in `compat/` |
| `Snapshot` | what is kept of a check, and how it follows later edits |
| `Text` | positions in Agda's and the editor's terms, and how edits move them |
| `Commands` | the commands: which of Agda's each one runs, and the edits that Agda's answers mean |
| `CaseSplit` | case split in clauses with `rewrite` |
| `Render` | Agda's printed documents, as pieces of text with colours and links |
| `SiteIndex` | the definitions of the loaded modules by the place where they are bound |
| `Project` | the modules of a project that are not open |
| `Library` | `.agda-lib` files |
| `Aspect`, `Keywords` | Agda's kinds of highlighting as semantic tokens, and Agda's keywords |

The VS Code extension is in `editor/vscode/src`, the Neovim plugin in
`editor/nvim/lua/agda-lsp`, and the scripts for building with several versions
of Agda in `scripts`.

## Agda's state and threads

Agda's interactive mode has one global state. `TCState` holds the signature, the
metas, the interaction points (Agda's name for goals) and the loaded interfaces.
`CommandState` holds the current file and its interaction points. Only one piece
of work can use them at a time, so `Session` has a lock, and all work with Agda
runs while holding it.

Each open document has a saved pair of these states. `inDocument` takes the
lock, restores the pair of the document, runs the work, and saves the result. A
command in file A after a check of file B thus continues from A's state, and A
is not checked again. The interfaces that have been loaded are kept from one
document to the next, as the *persistent* part of the state.

The handlers of requests and notifications run one after another, on the thread
that reads the messages. They must return quickly, so a request that has to wait
for a check waits on a thread of its own. Work that needs Agda also runs on
separate threads. Three kinds are registered so that they can be cancelled:

- *Checks*, at most one for each document. A new edit, closing the document or
  an abort cancels it.
- *Commands* on a goal or file, which only an abort cancels.
- *Jobs*: the goal and the goal list of the panel, looking up a name, and
  finding a type for a hover. Only the latest of each kind matters, so a newer
  one cancels it, as does the scheduling of any check. No job waits behind a
  long check.

Work on the whole project is not registered. *Check project* can be cancelled
from its progress message, and references and rename run to the end.

To cancel work, the server throws an asynchronous exception into its thread. The
state from before the work is then restored, as Agda's own abort does.

## A check, from edit to diagnostics

1. The editor sends `textDocument/didChange`. The handler applies the change to
   its copy of the text and records how it moves the positions after it.
2. If the edit is inside a hole and no check is pending, the last snapshot is
   moved onto the new text, and that is all. Otherwise `schedule` cancels the
   document's running check and starts a new one, which first waits for the
   debounce delay (the setting `debounce`). Opening a document and *Load*
   schedule one without the delay.
3. `check` takes the lock and restores the document's state. `loadText` parses
   the editor's text and type-checks it with `typeCheckMain`, as Agda's load
   command does. The text is given the path of the real file, so that Agda finds
   the project root and the library file.
4. `takeSnapshot` copies the results out of the state, or `failedSnapshot` if
   there was an error. The lock is released.
5. The snapshot is stored and its diagnostics are published. The server sends
   `agda/checked`, and asks the editor to request the semantic tokens again.
6. Every `?` is replaced by `{! !}` with an edit.

During the first check of a document there is no snapshot, so the highlighting
found so far is sent every half second. Agda's messages about its progress are
passed on as `agda/progress`.

### What Agda does not check again

The server switches on `optGHCiInteraction`, the option of Agda's interactive
mode, which turns on its cache of declarations. A check records the state after
each declaration. The next check restores it for each declaration up to the
first one that has changed. Agda has one such cache, for the last module
checked. The server keeps one for each open document, so that checking another
file does not discard it. The cache of a check that stopped midway is not kept,
since Agda can only start from a complete one. The option's only other effect is
on the directory in which the GHC and LaTeX backends work, which is what
compiling from the Emacs mode uses as well.

### Imports and interface files

Imported modules are read from disk, not from the editor. The interface files in
the project's `_build` therefore always correspond to files on disk. A check of
unsaved text would write an interface file for that text, so `checkText` puts
the earlier one back, however the check ends.

`parseSourceText` gives Agda a copy of the text (`T.copy`). Versions before
2.9.0 compute the size of a serialised text from its whole underlying array, and
cannot write the interface file if the text is a slice of a larger one.

The server asks the editor to watch Agda files and library files. When one
changes, by saving or by another program, its own document is checked at once,
and the documents that import it after the debounce delay. A change to a library
file checks all open documents. If the editor cannot watch files, saving has the
same effect.

### Checking only on load

With `checkOn` set to `load`, only *Load* and a goal command that edits the text
start a check. Commands run on the state from the last check. The snapshot is
moved onto the current text, with its diagnostics, so they follow the edits. The
holes written for `?` after a check are tracked in the same way
(`holesWritten`).

Implicit and irrelevant arguments are then shown or hidden by Agda's own
commands, before each piece of work on the state. The other printing options
take effect at the next check.

## Snapshots

A snapshot is plain data, fully evaluated, and has no reference to Agda's state.
The type `Snapshot` lists its contents:

| Fields | Contents | Used for |
|---|---|---|
| `snapText` | the checked text | converting positions |
| `snapTokens` | Agda's highlighting: the kind of each token, its problems, and the place where the name is defined | semantic tokens, marks, definitions, references |
| `snapNames` | the kind, type and file of each name that a token refers to | hover |
| `snapGoals`, `snapMetas` | the goals with their types and contexts, and the unsolved metas with theirs | panel, hover |
| `snapBound`, `snapClauses` | the types of bound variables by the place where they are bound, and the variables of each clause | hover, completion |
| `snapDiagnostics` | the error, the warnings and the unsolved metas, with quick fixes | diagnostics, code actions |
| `snapScope`, `snapQualified` | the names in scope at the top level, and those that each module in scope exports | completion |
| `snapSymbols`, `snapDeclarations` | the definitions, nested by module, and the extents of declarations | outline, folding |
| `snapExported` | the names that other modules can use | rename |
| `snapImports`, `snapModuleFiles`, `snapModuleSites`, `snapIncludeDirs` | the files and modules involved | checking importers, links, completion of imports |

### Printed types

A type in a snapshot is stored as printed text (`Printed`), because it can be
printed only while Agda's state is at hand. The snapshot holds the text, and
also the same text in segments with colours and links.

All of these types are printed after each successful check, while the lock is
held:

- the type of every name that a token refers to (`nameInfos`);
- the types and contexts of the goals, and the types of the metas;
- the types of the variables of every clause (`clauseVariables`), and of the
  variables bound in signatures and module parameters (`typeBinders`);
- the types in the outline (`documentSymbols`).

Goals, contexts and metas are printed simplified. If the panel asks for another
normalisation, the `agda/goals` request runs Agda's command for the goal list
again.

### Types of bound variables

A pattern variable gets its type from the telescope of its clause, matched to
the variable bound on the left-hand side. A module parameter or a variable bound
in a signature gets it from the telescope of the module or from the type. For a
variable in the context of a goal, the context records where it is bound.

This leaves the variables that are bound by a lambda or a `let` with no goal in
their scope. When you hover over one, `probeType` checks the file again with a
hole in place of one of its uses, and reads the type from the context of that
hole. This runs as a job, and its result is kept until the text changes.

### Following edits

A request about a text that has not been checked yet waits for the pending
check, but only until one second after it was due to start. Then it is answered
from the last snapshot, moved onto the current text. The same happens after a
check that was aborted. Before the first check of a document has ended there is
nothing to move, so requests wait for it. Completion does not wait if there is
any snapshot at all.

`remapSnapshot` moves a snapshot with a `Move`, which says where each position
of the old text is in the new one. The server composes it from the editor's
changes, one from each version to the next. If they do not lead from one text to
the other, it compares the two texts instead. Text inserted at a position comes
after what ends there and before what starts there, so the start and the end of
a range move differently. What lies inside a replaced region has no new
position, and is dropped.

When a check fails, `withLastGood` fills in the goals, types and names from the
last successful snapshot, moved onto the current text. The commands then run on
the state of that check (`inLastGoodState`).

### Positions

Agda counts code points from 1, and LSP counts lines from 0 and columns in
UTF-16 code units. The two differ in Agda code that uses characters such as `𝔹`
and `𝟘`. `TextIndex` converts between them.

Agda also converts line endings when it reads a file: `\r\n`, `\r`, form feeds
and Unicode's line separators become `\n`. The server gives Agda the editor's
text converted in the same way (`agdaText`). Without this, the hashes of the
sources in the interface files would not match those of the files, and positions
in other files would be wrong. LSP positions are computed from the editor's own
lines, which end at `\n`, `\r\n` or `\r`.

## Commands

The editors run a command with the LSP request `workspace/executeCommand` and
the command `agda.run`. `runCommand` then does the following:

1. It waits for the document's check, or starts one if the snapshot is out of
   date.
2. It finds the goal under the cursor, and takes the expression from the request
   or from the hole.
3. It runs one of Agda's interaction commands on the document's state, with
   `runInteraction`, the function behind the Emacs mode. `interactionFor` in
   `Commands` says which.
4. It turns Agda's responses into edits (`editsOf`), or into something for the
   panel to display. Ranges from Agda's state are first moved onto the current
   text.

Each command behaves as in the Emacs mode, because the code that runs is the
same. Three of them need more:

- *Solve* and *Auto* return solutions, and the server gives each one to its
  goal, as the Emacs mode does. Agda then decides about parentheses. A solution
  that Agda does not accept is left in its hole.
- *Case split* replaces the whole clause, but keeps its `where` declarations. In
  a clause with `rewrite`, Agda returns clauses that are not valid, with the
  patterns of the function that the rewriting is translated to ([Agda issue
  #513](https://github.com/agda/agda/issues/513)). For such a clause,
  `CaseSplit` removes these patterns and writes the clause's own `rewrite`
  equations.
- *Compile* reads the file from disk, so the server refuses it while the text is
  unsaved. It runs on a copy of the state, so that a failure leaves the goals
  usable.

*Infer type*, *Compute normal form*, *Module contents*, *Why in scope*, *Auto*
and *Solve constraints* have two forms in Agda, one for a goal and one for the
top level. The editor picks one by the position of the cursor. The top-level
forms end in `Toplevel` or `All`.

A command that takes a normalisation gets it as `rewrite`, with the values
`AsIs`, `Instantiated`, `HeadNormal`, `Simplified` and `Normalised`. *Compute*
gets a `computeMode`.

## The project

The project of a file consists of the modules in the include directories of its
library, or below its project root if it has no library file, without `_build`
and hidden directories. The open modules have snapshots. The others are loaded
as if they were imported (`importModule`). Agda reads the interface file of such
a module if it is up to date. Otherwise it checks the module, and writes a new
interface file unless metas are left unsolved. The server keeps the uses of
names in each module, by the hash of its interface.

Three features work across the project:

- *Check project* loads every module that is not open, and publishes its
  warnings or its error.
- *Find references* adds the uses in those modules to those in the open
  documents.
- *Rename* edits all uses of a name that other modules can see. It takes the
  name as it is written in the definition. If a token refers to the same
  definition with other text, `renaming` gave it another name, and it is left
  alone. The rename is refused if the uses in some module are unknown because of
  an error, or if the module with the definition has unsaved changes. A name
  that no other module can use is renamed in its own document alone.

Each of these works in an Agda state of its own, which is kept from one module
to the next, so that every module is loaded once (`inProject`). The lock is
released between modules, so that the checks of open documents have their turn.

## Library files

Agda does not check `.agda-lib` files as documents, so `Library` answers
requests on them from the editor's text.

Agda's parser for library files reads from disk, so the text is written to a
temporary file for it. The server places the parser's error and warnings on the
line or field that they name. It also reports each library under `depend:` that
is not installed or that is ambiguous, and each directory under `include:` that
does not exist. This runs after the debounce delay, and again when any library
file changes.

The installed libraries are those of Agda's `libraries` file, or of the file
that `--library-file` in `agdaArgs` names. They are read again for each request.
The positions of the fields and their contents come from a small scanner that
follows the layout rules of Agda's parser.

There are two code actions. One fills an empty library file with a name and an
include directory. The other creates a library file for a module that none
covers, in the root of its project, which is the directory above the parts of
the module's name.

## The protocol

The server starts without arguments and speaks LSP on standard input and output.
It asks the client for the configuration section `agda-lsp`, and uses
`debounce`, `agdaArgs`, `checkOn` and `printing` from it. The last is an object
from Agda's printing options, such as `show-implicit`, to booleans. The editors
handle all other settings themselves.

These are the standard features and what each is computed from:

| Feature | Source |
|---|---|
| diagnostics, semantic tokens, outline, folding, highlights, definition | the document's snapshot |
| hover | the snapshot, or a new check for some variables ([above](#types-of-bound-variables)) |
| completion | the snapshot, and the include directories after `import` |
| inlay hints | the numbers of the goals in the snapshot |
| code actions | the quick fixes of the diagnostics, some of the commands in a hole, and the creation of a library file |
| workspace symbols | the snapshots of all open documents |
| references, rename | the snapshots and the other modules of the project |
| document links | library files only |

The server's own messages are listed here with their parameters. A document is
given as `textDocument`, an object with a `uri`, except where the table says
`uri`.

| Request | Parameters | Result |
|---|---|---|
| `agda/goals` | `textDocument`, and optionally `position` and `rewrite` | the goals, the unsolved metas, the diagnostics, the goal at the position, and whether all this is up to date |
| `agda/goal` | `textDocument`, `position`, and optionally `rewrite` | the type and context of the goal at the position |
| `agda/hover` | `textDocument`, `position` | the hover in segments with colours and links |
| `agda/decorations` | `textDocument` | the holes and Agda's problem marks, as kinds and ranges |
| `agda/name` | `uri`, `module`, `offset` | the name, type and kind of the definition at that place |
| `agda/location` | `uri`, `file`, `module`, `offset` | where that place is in the current text of its file |
| `agda/abort` | none | cancels all checks, commands and jobs |

| Command (`workspace/executeCommand`) | Argument |
|---|---|
| `agda.run` | `uri`, `position`, `command`, and optionally `rewrite`, `computeMode`, `expr`, `backend`, `flag` |
| `agda.checkProject` | `uri` |

| Notification | Contents |
|---|---|
| `agda/checked` | a check of `uri` at `version` has ended, and whether it succeeded (`loaded`) |
| `agda/progress` | a `message` of Agda during a check, and `done` when it ends for any reason |
| `agda/display` | what a command displays: Agda's JSON for its interactive mode, with the printed text in segments added as `rendered` |

In a segment, `type` and `modifiers` are those of semantic tokens, `definition`
is a place to pass to `agda/location` and `agda/name`, and `table` holds rows.
The server sends contexts and lists of names as rows, because Agda aligns them
by padding with spaces, which assumes that every character is one column wide.

## Agda versions

[AGDA-VERSIONS.md](AGDA-VERSIONS.md) describes how versions are built and
chosen, and [DEVELOPMENT.md](DEVELOPMENT.md#supporting-another-version-of-agda)
how to add one. The implementation has three parts.

`AgdaLsp.Agda.Compat` hides the differences between the versions of Agda's API.
It has one implementation for each API, and cabal flags select one.

`scripts/project.sh` prepares a version for building. For a release, the project
file takes Agda from Hackage. For a commit, it adds a checkout in
`~/.cache/agda-lsp` as a local package. The checkout is a git repository because
Agda takes the commit that it reports from git. To resolve an abbreviated
commit, the script keeps a clone of Agda's history without files in the same
directory. Both are created in temporary directories and moved into place when
they are complete, so an interrupted download leaves nothing half-finished
behind.

The editors choose the server, in `editor/vscode/src/versions.ts` and
`editor/nvim/lua/agda-lsp/versions.lua`. These follow the same rules, and have
to be changed together. To share interface files with the `agda` that a user has
configured, they set the environment variable `Agda_datadir` to what
`agda --print-agda-data-dir` prints.

## The VS Code extension

`extension.ts` starts and restarts the server and registers the commands. The
goals panel is a webview: `panel.ts` is its side in the extension, and
`webview/panel.tsx` its page, written with Preact.

The panel and the hovers show Agda code in the theme's colours. VS Code does not
tell extensions what these are, so `themeColours.ts` and `themeFiles.ts` read
the theme's files. `decorations.ts` draws the marks in the text.

After a command that rewrites text, the cursor should move into the first new
hole. The range of the edit is followed through later edits, such as `?`
becoming `{! !}` (`editRegion.ts`), until the check after it is done.

The TextMate grammars colour keywords, comments, strings and pragmas before the
first check, and semantic tokens the rest. Each literate format is a language of
its own, whose grammar embeds the Agda grammar in the code blocks that Agda
reads. Otherwise the prose would be coloured as code. Library files are the
language `agda-lib`, with a grammar for their fields.

## The Neovim plugin

The plugin is built on Neovim's LSP client. It has these modules:

| Module | Contents |
|---|---|
| `client` | starts the server, and handles its messages and edits |
| `versions`, `choose` | which server to start, and the command to choose one |
| `config`, `store` | the options, and what is chosen for each project |
| `commands`, `keys`, `goals` | the commands, the chords and the prefix, and moving between goals |
| `panel`, `hover`, `render` | the panel and the hover. `render` turns segments into lines, highlights and actions |
| `decorations`, `highlights` | the marks, the goal numbers and their colours |
| `navigate`, `buffer`, `async` | going to places, the setup of a buffer, and waiting for answers |

Files of one project share a server. A file outside the working directory, such
as a module of a library that you jump to, joins a server that is already
running for the same Agda. Neovim watches only the project's directory, so the
plugin itself tells the server when such a file is saved.

The filetypes have the names of the languages in VS Code, and the syntax files
do what the grammars do there. The new hole after a command is found with an
extmark over the edited text.
