# Design

This document explains how agda-lsp works, for a programmer who is about to
change it. [development.md](development.md) says how to build and test it, and
which files a typical change touches.

## Overview

```mermaid
flowchart LR
  subgraph editor[Editor]
    client["LSP client<br>diagnostics, colours, hovers"]
    plugin["Extension or plugin<br>goals panel, commands, keys"]
  end
  subgraph server["Server (agda-lsp)"]
    handlers["Request handlers"]
    snapshots[("Snapshots")]
    work["Checks and commands"]
    agda[("Agda's state")]
  end
  client <-->|LSP| handlers
  plugin <-->|"LSP and agda/* messages"| handlers
  handlers -->|read| snapshots
  handlers -->|start| work
  work -->|"store results"| snapshots
  work <-->|"use, one at a time"| agda
```

The server is linked with Agda as a library. It checks the text of each open
document and copies what the editor may ask for into a *snapshot*: the
highlighting, the types of names, the goals, the diagnostics and so on. Most
requests are answered from the snapshot, without waiting for Agda. Goal commands
do need Agda, and take turns with the checks.

| Module in `src/AgdaLsp` | Contents |
|---|---|
| `Server` | the handlers, the scheduling of checks, the running of commands |
| `Agda.Session` | Agda's state, and loading a text into it |
| `Agda.Compat` | what differs between versions of Agda, in `compat/` |
| `Snapshot` | what is kept of a check, and how it follows later edits |
| `Scope` | the names in scope at a position |
| `Text` | converting positions, and moving them with edits |
| `Commands`, `CaseSplit` | which of Agda's commands each command runs, and the edits that result |
| `Render` | Agda's printed output, as pieces of text with colours and links |
| `SiteIndex` | the definitions of the loaded modules by the place where they are bound |
| `Project` | the modules of a project that are not open |
| `Library` | `.agda-lib` files |
| `Aspect`, `Keywords` | highlighting as semantic tokens, and Agda's keywords |

## Agda's state and threads

Agda's interactive mode has one global state, so only one piece of work can use
Agda at a time. `Session` guards the state with a lock. It also saves a copy of
the state for each open document, which `inDocument` restores before it runs
some work. A command in file A after a check of file B therefore continues from
A's state, and A is not checked again.

The types of variables and the scopes for completion are computed without the
lock, in a copy of the state (`inCopyOf`), so that they do not wait for a check.

The handlers run one after another on the thread that reads the messages, so
they must return quickly. Anything that uses Agda or waits for a check runs on a
thread of its own. There are three kinds of cancellable work:

- *Checks*, at most one for each document. A new edit cancels the running one.
- *Commands*. `$/cancelRequest` for its request cancels one command, with the
  check that it started, if any. Once a command has sent its edits to the editor,
  it can no longer be cancelled.
- *Jobs*, such as printing the goal for the panel. A newer job of the same kind
  cancels the older one, and so does any new check, so that no job waits behind
  a long check.

`agda/abort` cancels all of them. The server cancels work by throwing an
asynchronous exception into its thread, and then restores the state from before
the work.

## A check, from edit to diagnostics

1. The editor sends `textDocument/didChange`. If the edit is inside a hole, the
   last snapshot is moved onto the new text, and nothing is checked.
2. Otherwise `schedule` cancels the running check and starts a new one, which
   first waits for the delay in the setting `debounce`.
3. `check` takes the lock and restores the document's state. `loadText` parses
   and checks the editor's text as if it were the file on disk.
4. `takeSnapshot` copies the results out of the state, or `failedSnapshot` does
   if there was an error. The lock is released.
5. The server publishes the diagnostics and sends `agda/checked`.
6. Every `?` is replaced by `{! !}` with an edit.

Here a second edit arrives while the check of the first is running:

```mermaid
sequenceDiagram
  participant E as Editor
  participant S as Server
  participant A as Agda
  E->>S: textDocument/didChange
  Note over S: debounce delay
  S->>A: check the text
  E->>S: textDocument/didChange
  S--xA: cancel the check
  Note over A: state restored
  Note over S: debounce delay
  S->>A: check the new text
  A-->>S: results, copied into a snapshot
  S->>E: textDocument/publishDiagnostics
  S->>E: agda/checked
  opt the text contains ?
    S->>E: workspace/applyEdit, writing {! !}
  end
```

With `checkOn` set to `load`, only *Load* and commands that edit the text start
a check.

Three details of `Agda.Session` are easy to break:

- **Agda's cache of declarations.** Agda can skip the declarations before the
  first one that changed, but it remembers this only for the last module
  checked. The server keeps one such cache for each document. It discards the
  cache of an interrupted check, because Agda cannot start from an incomplete
  one.
- **Interface files.** Agda writes an interface file after a check, but one for
  unsaved text would not correspond to the file on disk. `checkText` therefore
  puts the earlier interface file back, however the check ends.
- **Copying the text.** `parseSourceText` passes Agda a copy (`T.copy`), since
  Agda before 2.9.0 cannot write the interface file if the text is a slice of a
  larger one.

Imported modules are read from disk. When a file changes there, the server
checks the open documents that import it again.

## Snapshots

A snapshot is evaluated data, except for `snapBoundTypes` and `snapScopes`. The
types of names, goals and metas are printed after each successful check, and
stored as text.

The types of variables are printed only when a hover or completion asks for
them, since a large module has thousands. For this, `snapBoundTypes` keeps the
state that the check ended in, and remembers what it has printed. That state
does not follow later edits. `snapMoved` records the edits, and converts
positions between the checked text and the current one.

A variable bound by a lambda or a `let` with no goal in its scope has no type in
that state. When you hover over one, `probeType` checks the file again with a
hole in place of the variable, and reads its type from the context of that hole.

Agda does not keep the scopes inside a module after a check. The first completion
therefore runs its scope checker again (`scopesOf`), which records a scope with
each expression and declaration. `scopeAt` chooses among them, and uses the
layout of the current text to find the block that a new line belongs to.

### Following edits

A request that arrives during a check waits for it, but for at most one second
after the check was due to start. It is then answered from the last snapshot,
moved onto the current text by `remapSnapshot`. What lay inside a replaced
region is dropped. During the first check of a document there is no snapshot
yet, so requests wait until it ends.

When a check fails, `withLastGood` fills in the goals and types from the last
successful snapshot, and commands run on the state of that check
(`inLastGoodState`).

### Positions

Agda counts code points from 1. LSP counts from 0, and in UTF-16 code units, in
which characters such as `𝔹` take two. `TextIndex` converts between them.

Agda also converts line endings to `\n` when it reads a file. `agdaText` does
the same to the editor's text, because otherwise the hashes in the interface
files would not match the sources.

## Commands

The editor sends every command as `agda.run`. `runCommand` waits for the
document's check, finds the goal under the cursor, and runs the function behind
the Emacs mode, `runInteraction`. It turns Agda's answer into an edit, or into
something for the panel to display.

Some commands need more than this:

- *Solve* and *Auto* return solutions, which the server then gives to their
  goals, so that Agda decides about parentheses.
- *Case split* in a clause with `rewrite` gets invalid clauses from Agda ([issue
  #513](https://github.com/agda/agda/issues/513)). `CaseSplit` repairs them.
- *Compile* reads the file from disk, so the server refuses it while the text is
  unsaved.

## The project

The project of a file is every module in the include directories of its library,
or below its root if it has no library file. *Check project*, references and
rename load the modules that are not open as if they were imported, so Agda uses
their interface files where these are up to date.

This work has an Agda state of its own, and releases the lock between modules so
that the checks of open documents have their turn.

Rename refuses to run if the uses of the name in some module are unknown because
of an error. It leaves alone the uses under another name, given by `renaming`.

## Library files

`Library` answers requests on `.agda-lib` files from the editor's text. The
syntax errors come from Agda's own parser, which can only read a file, so the
text is first written to a temporary one. The positions come from a small
scanner that follows the layout rules of that parser.

## The protocol

The server starts without arguments and speaks LSP on standard input and output.
It asks the client for the configuration section `agda-lsp`, and uses
`debounce`, `agdaArgs`, `checkOn` and `printing` from it. The last maps Agda's
printing options, such as `show-implicit`, to booleans.

These requests are its own. A `textDocument` is an object with a `uri`, and a
question mark means that the parameter is optional.

| Request | Parameters | Result |
|---|---|---|
| `agda/goals` | `textDocument`, `position`?, `rewrite`? | the goals, unsolved metas and diagnostics, and which goal is at the position |
| `agda/goal` | `textDocument`, `position`, `rewrite`? | the type and context of the goal at the position |
| `agda/hover` | `textDocument`, `position` | a hover with colours and links |
| `agda/decorations` | `textDocument` | the holes and Agda's problem marks, as kinds and ranges |
| `agda/name` | `uri`, `module`, `offset` | the name, type and kind of the definition at that place |
| `agda/location` | `uri`, `file`, `module`, `offset` | where that place is in the current text of its file |
| `agda/abort` | | cancels all checks, commands and jobs |

Commands are sent with `workspace/executeCommand`:

| Command | Argument |
|---|---|
| `agda.run` | `uri`, `position`?, `command`, `rewrite`?, `computeMode`?, `expr`?, `backend`?, `flag`? |
| `agda.checkProject` | `uri` |

The names for `command` are in `Commands.hs`, and `flag` stands for the prefix
`C-u` before give and refine. A cancelled command is answered with the error
`RequestCancelled`. The server also sends three notifications:

| Notification | Contents |
|---|---|
| `agda/checked` | a check of `uri` at `version` has ended, and whether it succeeded (`loaded`) |
| `agda/progress` | a `message` of Agda during a check, or `done` when it ends |
| `agda/display` | what a command displays: Agda's own JSON, with the printed text added as `rendered`, the `goal` of the command and the `version` of the text that it ran on |

Printed text comes in *segments*. The `type` and `modifiers` of a segment are
those of semantic tokens, and its `definition` can be passed to `agda/location`
and `agda/name`. Contexts are a `table` of rows, so that the client can align
them itself.

## The editors

The VS Code extension is in `editor/vscode/src`, and the Neovim plugin in
`editor/nvim/lua/agda-lsp`. Both choose the server for the right version of
Agda, by the same rules, in `versions.ts` and `versions.lua`. These two files
have to be changed together.

In VS Code, the goals panel is a web page (`webview/panel.tsx`) that exchanges
messages with `panel.ts`. VS Code does not tell extensions the colours of the
theme, so `themeColours.ts` and `themeFiles.ts` read them from the theme's
files.

In Neovim, the files of one project share a server. Neovim watches only the
project's directory, so the plugin itself tells the server when a file outside
it is saved.
