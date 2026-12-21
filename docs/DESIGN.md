# agda-lsp: design

A language server for Agda that links Agda as a library (the 2.9.0 release,
or a development commit) and type-checks the editor's text inside the server
process. A VS Code extension in `editor/vscode` and a Neovim plugin in
`editor/nvim` start it and add a goals panel.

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
   keeping the persistent state, i.e. the interfaces loaded so far, but with
   the document's own declaration cache (below);
3. parses the editor's text: `parseSourceText`, a copy of
   `Agda.Interaction.Imports.parseSource` that takes the text instead of
   reading the file. It gives Agda a copy of the text in an array of its own:
   before the 2.9.0 release Agda computed the serialised size of a `Text` from
   its whole underlying array, so writing the interface of a slice failed;
4. type-checks it with `typeCheckMain`, as Agda's `cmd_load'` does, with the
   file's own path, so ranges, the project root and `.agda-lib` lookup refer to
   the real file;
5. builds a `Snapshot` from the resulting state (below), saves the state for the
   document, and publishes diagnostics.

The session runs with `optGHCiInteraction`, the option of Agda's interactive
mode (`--interaction`), which turns on Agda's declaration cache
(`Agda.TypeChecking.Monad.Caching`): a check records the state after each
declaration, and the next check of the same module restores it for each
declaration that is unchanged and preceded only by unchanged ones, checking
from the first change on. Agda keeps one cache, in the persistent state, for
the last module checked; the server keeps one per open document instead,
storing `stLoadedFileCache` after a check and restoring it before the next one,
so that checking another file does not discard it. A cache whose current log
is not empty (a check stopped midway) is not stored, since Agda only ever
starts from an empty one. The option otherwise changes only the directory in
which the GHC and LaTeX back ends work, which is what compiling from the
Emacs mode does too.

Imported modules are read from disk. Unsaved changes in an open document reach
the documents importing it only once saved; this keeps the interfaces in the
project's `_build` the single source of truth for imports. The server asks the
client to watch Agda files and `.agda-lib` files (dynamic registration of
`workspace/didChangeWatchedFiles`); when one changes on disk, whether saved in
the editor or written by another program, the open documents for that file are
checked again at once and the open documents importing it after a debounce,
and a changed library file checks every open document again. Without watching,
saving in the editor does the same.

Every check goes through one registry of checks, one per document, so that a
newer change, an abort or closing the document cancels it. Cancelling a check
interrupts the worker with an asynchronous exception and restores the state
saved before the check, as Agda's own abort does; the interface file of a
module checked with unsaved text is put back however the check ends. Load and
goal commands wait for the document's check instead of starting their own.

With `agda-lsp.checkOn` set to `load`, only Load starts a check, and a goal
command that edits the text starts one once its edit has reached the
server, as the Emacs mode reloads after a case split. Opening, editing,
saving and changes on disk or to Agda's arguments start none. Commands run
on Agda's state from the last check, with the snapshot moved onto the
current text, which also carries its diagnostics through edits; the
`{! !}` that replaces a `?` after a check is followed onto that hole. The
implicit and irrelevant arguments shown are set in that state, by Agda's
`ShowImplicitArgs` and `ShowIrrelevantArgs`, before each piece of work on
it; the other printing options take effect at the next check.

Other work on the Agda session (the panel's goal and goal list, name lookups,
and the hover's type probe) runs as the latest job of its kind: a newer job of
the same kind, a scheduled check, an abort or closing the document cancels it,
so such work never queues behind a long check. Shutdown stops all work.

Each open document has its own saved `(TCState, CommandState)`. A goal command
on document A after a check of document B restores A's state instead of
re-checking A.

## Snapshots

A snapshot is computed in the worker right after a check, while the state is
valid, and holds plain data. Requests that only read (hover, definition,
references, semantic tokens, symbols, completion, the goals panel) are answered
from the snapshot of the document's current text. While a check of the document
is pending they wait until a second after it started; after that, or after an
aborted or failed check, they are answered from the last snapshot moved onto
the current text. The moves come from the editor's content changes, chained
from version to version; when those do not cover the change, from comparing the
two texts. A start and an end of a range move differently at an insertion
point, since inserted text comes after what ends there and before what starts
there. The goals result says when it describes an older text.

When a check fails, its snapshot takes what the failed check did not reach
from the last successful one, moved onto the current text. Ranges taken
from Agda's state are moved onto the current text before they are edited.

- **Text**: the checked text, for converting Agda's positions (1-based code
  point offsets) to LSP positions (0-based, UTF-16 code units). Agda sources
  use characters outside the BMP (`𝔹`, `𝟘`), so the two differ. Agda reads
  every file with its line endings converted (`\r\n`, `\r`, form feed and
  the Unicode line separators become `\n`), so the server gives it the
  editor's text converted the same way, and its offsets are into that text;
  positions are computed from the editor's own lines, which end at `\n`,
  `\r\n` or `\r`. Otherwise offsets in other files, read by Agda, and the
  source hashes in the interfaces written would not match.
- **Tokens**: Agda's highlighting (`stSyntaxInfo`): per range, the aspect
  (keyword, name kind, …), other aspects (unsolved meta, termination problem,
  …) and the definition site of names.
- **Names**: for every definition of the module and of the names its tokens
  refer to, the binding site, kind and rendered type.
- **Goals**: every interaction point: range, rendered type, and context
  (names and types), both as written and normalised.
- **Metas**: every unsolved meta that is not an interaction point: name,
  range and rendered type.
- **Variables**: the types of bound variables by their binding sites: pattern
  variables from each clause's telescope, matched to the variables bound in
  its left-hand side (`clauseLHSRange`); module parameters from each
  section's telescope, matched to the variables bound in the module's header;
  and the variables in goals' contexts, whose names carry their binding
  sites. A variable bound by a lambda outside any goal gets its type from
  checking the file again with a hole at one of its uses (a probe, run as a
  cancellable job). Each clause's extent (`clauseFullRange`) and variables
  are kept for completion.
- **Diagnostics**: the error (if the check failed), the warnings, and the
  unsolved goals and metas.
- **Scope**: the names in scope at the top level of the module, for
  completion.
- **Include directories**: where Agda looks for modules, for completion.
- **Symbols**: the module's definitions, nested by submodule.

## LSP features

| Feature | Source |
|---|---|
| Diagnostics | snapshot |
| Semantic tokens | snapshot tokens: name kinds, keywords, literals, comments, holes |
| Go to definition | definition site of the token under the cursor |
| References | tokens with the same definition site, in all open documents' snapshots and the project's other modules (below) |
| Hover | name: kind and type; hole: goal and context |
| Document symbols | snapshot symbols |
| Completion | keywords, names in scope, and module names after `import` |
| Code actions at a goal | give, refine, introduce, case split, auto, solve, elaborate and give |
| `agda.run` command | every command of Agda's Emacs mode (below) |
| `agda/goals` request | goals of a document and the goal under the cursor, for the panel |
| `agda/goal` request | type and context of the goal under the cursor, for the panel |
| `agda/abort` request | cancels the running checks, commands and jobs |
| `agda/location` request | the current place of a definition site that the panel shows |
| `agda/checked` notification | sent after each check, so the panel can refresh |
| `agda/progress` notification | Agda's running messages during a check (`Checking M (file).`), with the document version, then `done` when the check ends for any reason |
| `agda/display` notification | what a command displays, as Agda's JSON interaction mode encodes it |

## The project

A file's project is the set of modules under the include directories of its
libraries (`projectDirectories`), or under its project root when it has no
`.agda-lib`. The modules that are not open are loaded as importing them
would load them (`importModule`, `Agda.Interaction.Imports.getNonMainModuleInfo`,
from a reset state with the module's own options): from the interface when
the module's text and its imports are unchanged since the interface was
written, and otherwise by checking the module, which writes its interface
unless it has unsolved metas. Agda decides what is up to date; the server
keeps, per module, the uses of names taken from the highlighting of the
loaded interface, by the interface's full hash.

Each piece of work across the project (checking it, finding references,
renaming) loads the modules in one state of its own (`inProject`), started
from a reset state and kept between modules, so that each module is loaded
once, as in one run of Agda; the session's lock is taken for one module at a
time, so that checks of open documents are not held up for longer.

- **Check project** (`agda.checkProject`) loads every such module in turn
  and publishes their warnings, or the error that stopped them, for their
  files.
- **References** add the uses in those modules to those in the open
  documents.
- **Rename** of a name that is not local takes the name as written at its
  definition, and edits every token whose definition site is the name's and
  whose text is the name, or ends with it after a dot (a qualified name or a
  projection); a token with that site but other text is another name for it,
  given by `renaming`, and is left. It refuses operators, a new name that is
  not one identifier for Agda's lexer, names defined outside the project, a
  defining module with unsaved changes, and any module that has errors,
  whose uses are therefore unknown.

## Library files

A library file is not checked by Agda; its requests are answered by
`AgdaLsp.Library` from the editor's text.

- **Diagnostics.** Agda's parser of library files
  (`Agda.Interaction.Library.Parse.parseLibFile`) reads only from disk, so
  the editor's text is written to a temporary file for it. Its error, which
  ends the parse, and its warnings are placed on the line or field they name.
  When the file parses, each library under `depend:` is looked up among the
  installed libraries as Agda looks it up (`findLib'`), and a name that
  matches none, or several, is an error; each directory under `include:`
  that does not exist is a warning. The diagnostics are published after the
  same debounce delay as a check, and again when a library file changes on
  disk.
- **Installed libraries** are those of Agda's `libraries` file
  (`getInstalledLibraries`), or of the file given by `--library-file` in
  `agda-lsp.agdaArgs`, read again for each request, so that a change to them
  is seen at once.
- **Positions.** The fields and the words in them are found by the layout
  rules of Agda's parser: a field starts at a line that is not indented and
  has a colon, its content runs to the next such line, `--` followed by
  white space starts a comment, the libraries under `depend:` are separated
  by commas or white space, and the directories under `include:` by spaces,
  with `\ ` and `\\` as escapes.
- **Code actions.** In a library file with nothing but white space and
  comments, a quick fix writes `name:`, after the file's name, and
  `include: .`. In a module that no library file covers (none in its
  directory or the directories above it), an action on its `module` line
  creates such a file in the root of its project (the directory above the
  module's qualifiers), named after that directory.

## Agda's commands

Every command of Agda's Emacs mode runs through Agda's own implementation
(`Agda.Interaction.InteractionTop.runInteraction`) with the document's saved
state, so its behaviour is Agda's. The server only supplies the goal, its range
and the text in the hole, and turns the responses into edits
(`Resp_GiveAction`, `Resp_MakeCase` for functions and extended lambdas,
`Resp_SolveAll`, `Resp_Mimer`) and displays (everything else, encoded with
`Agda.Interaction.JSONTop`). As in the Emacs mode, the solutions of solve and
auto are given to their goals, so that Agda decides on parentheses, and a
solution that Agda does not accept is left in its hole; case split
replaces the clause's left- and right-hand sides, whose range Agda records for
the interaction point, and keeps its where declarations. Agda has a bug in
case split in a clause with rewrite equations (Agda issue #513, open since
2011): it splits the with-function that rewriting is checked as, and gives
that function's clauses, with the with-patterns of the rewriting, which
are not valid clauses (`f zero b e | _ | refl = ?` for
`f a b e rewrite e = {! a !}`); the Emacs mode inserts them as they are. The
server works around it: for such a clause it calls Agda's `makeCase`
itself, removes those with-patterns and writes each clause with the
clause's own rewrite equations, printed by Agda. Compile reads the file
from disk, so it refuses unsaved text (the extension saves first), and runs on
a copy of the document's command state in Agda's interaction mode, in which the
backends place their output under the project root.

| Emacs mode | Command | Interaction |
|---|---|---|
| `C-c C-l` | load | check now |
| `C-c C-?` | metas | `Cmd_metas` |
| `C-c C-=` | constraints | `Cmd_constraints` |
| `C-c C-s` | solveAll / solveOne | `Cmd_solveAll`, `Cmd_solveOne` |
| `C-c C-a` | autoAll / autoOne | `Cmd_autoAll`, `Cmd_autoOne` |
| `C-c C-d` | infer / inferToplevel | `Cmd_infer`, `Cmd_infer_toplevel` |
| `C-c C-n` | compute / computeToplevel | `Cmd_compute`, `Cmd_compute_toplevel` |
| `C-c C-o` | moduleContents / moduleContentsToplevel | `Cmd_show_module_contents`, `…_toplevel` |
| `C-c C-z` | searchAbout | `Cmd_search_about_toplevel` |
| `C-c C-w` | whyInScope / whyInScopeToplevel | `Cmd_why_in_scope`, `…_toplevel` |
| `C-c C-x C-c` | compile | `Cmd_compile` |
| `C-c C-x C-h` | toggleImplicit, showImplicit | `ToggleImplicitArgs`, `ShowImplicitArgs` |
| `C-c C-x C-i` | toggleIrrelevant, showIrrelevant | `ToggleIrrelevantArgs`, `ShowIrrelevantArgs` |
| `C-c C-x C-a` | abort | cancels the job |
| `C-c C-SPC` | give | `Cmd_give` |
| `C-c C-r` | refine, refineOrIntro, intro | `Cmd_refine`, `Cmd_refine_or_intro`, `Cmd_intro` |
| `C-c C-m` | elaborateGive | `Cmd_elaborate_give` |
| `C-c C-c` | makeCase | `Cmd_make_case` |
| `C-c C-h` | helperFunction | `Cmd_helper_function` |
| `C-c C-t` | goalType | `Cmd_goal_type` |
| `C-c C-e` | context | `Cmd_context` |
| `C-c C-,` | goalTypeContext | `Cmd_goal_type_context` |
| `C-c C-.` | goalTypeContextInfer | `Cmd_goal_type_context_infer` |
| `C-c C-;` | goalTypeContextCheck | `Cmd_goal_type_context_check` |
| `C-c C-f`, `C-c C-b` | next and previous goal | in the extension |

Commands that take a normalisation (Emacs: `C-u` prefixes) take a `rewrite`
argument (`AsIs`, `Instantiated`, `HeadNormal`, `Simplified`, `Normalised`);
`compute` takes a `computeMode`.

## Agda versions

A server links one Agda, and reads and writes only interface files of that
Agda's interface version (`currentInterfaceVersion`). To share `_build` with
the `agda` someone uses, the server must be built from the same commit; the
package version (2.9.0 for the release and the commits before it) names the
`_build` directory but does not tell them apart.

One source tree builds against several Agdas. Where Agda's API differs, the
code goes through `AgdaLsp.Agda.Compat`, which has one implementation per API
under `compat/` (`compat/2.9.0` for the release, `compat/2.9-dev` for the
development commits `a0fa0bc` and `bb9e13d`, `compat/2.8` for the 2.8.0
release), chosen by the cabal flags `agda-2-9-dev` and `agda-2-8`. The
differences so far: where back ends and the module-to-file map are stored
(session state or `TCState`), where `AbstractName` and `KindOfName` are
defined, the arguments of `Resp_HighlightingInfo` and `Cmd_constraints`, the
results of `prettyInfoError` and of the goals display, whether
`prettyNormalForm` and `prettyInferredType` are exported,
`theCurrentFilePath`, the text of running messages (a document tree or a
string), the reference holding the type-checking state (strict or not),
`parseFile`'s flag for Markdown-only Agda blocks, the name of
`warningNameToString`, whether setting the scope recomputes its inverse
maps, and the `URL` aspect. Agda's documents are the `pretty` package's
annotated documents in every version, so the coloured segments of the panel
and hovers are rendered with it directly (`renderDecoratedM`, in the style
of Agda's `render`). Agda 2.8 prints names without definition sites, so
there they are neither coloured by kind nor linked.

`scripts/project.sh VERSION` writes `cabal.project.VERSION`, the main project
with `compat/agda-VERSION.project`, which sets the flag and the Agda version
from Hackage; `scripts/install.sh` also installs a release's server under its
git tag's short commit. `scripts/project.sh COMMIT` writes `cabal.project.COMMIT`: the main project
plus a checkout of the commit under `~/.cache/agda-lsp/agda-COMMIT` as a
local package, plus `compat/agda-COMMIT.project`, which sets the flag. The
checkout is a git repository because Agda takes the commit it reports
(`--version`) from git when it is compiled. An abbreviated commit is resolved
in `~/.cache/agda-lsp/agda.git`, a clone of Agda's history without trees or
files; the checkout fetches only that commit, and is made in a temporary
directory moved into place when complete, so an interrupted fetch leaves
nothing behind. Without `compat/agda-COMMIT.project` the script warns that
the release's API is assumed. `scripts/install.sh --agda COMMIT`
builds with that project in `dist-COMMIT` and installs
`~/.local/bin/agda-lsp-COMMIT`; `scripts/test.sh --agda COMMIT` runs the tests
against it. `agda-lsp --agda ARGS` runs the linked Agda's own command line.

The extension chooses the server per workspace (`editor/vscode/src/versions.ts`),
from the first of these that applies:

- `agda-lsp.agda` or `agda-lsp.agdaVersion` set in the workspace's settings,
  read as below.
- A `.agda-version` file in the workspace folder or a directory above it,
  whose first non-blank line is a version or commit (`2.9.0`, `bb9e13d`,
  `2.9.0-bb9e13d`). The extension starts `agda-lsp-VERSION`; it passes the
  data directory of the configured `agda` only when that executable reports
  the same version. It watches the file and restarts when it changes.
  `scripts/agda` reads the same file, searching from the current directory,
  and runs `agda-lsp-VERSION --agda`, or else the next `agda` on `PATH`.
- `agda-lsp.agda` or `agda-lsp.agdaVersion` in the user's settings:

- `agda-lsp.agda` names an `agda` executable. The extension reads its commit
  from `agda --version`, starts `agda-lsp-COMMIT`, and sets `Agda_datadir` to
  `agda --print-agda-data-dir`, so that the primitive modules and their
  interfaces are the same files that `agda` uses.
- `agda-lsp.agdaVersion` names the server's commit directly. With
  `agda-lsp.agda` it replaces the commit that executable reports, which is
  wrong when Agda was rebuilt without recompiling the module that records it.
- Neither: `agda-lsp.server.path`, by default the release.

A missing server is reported with an offer to build it in a terminal
(`agda-lsp.sourceDirectory`). The status bar shows the version in use and runs
**Agda: Choose Agda version**, which lists the installed `agda-lsp-*`; when a
`.agda-version` file is in effect, choosing a server rewrites the file, and
otherwise the command offers to create one with the version in use.

## VS Code extension

- Starts the server for the workspace's Agda (above).
- Goals panel: a webview in the side bar listing the document's goals, with
  the type and context of the goal under the cursor, a normalise toggle, and
  click to jump to a goal, an error, or a location Agda prints. Agda aligns a
  context, and the names of module contents and search results, by padding
  names with spaces, which assumes every character is one column wide; the
  server sends these rows as table cells instead, and the panel lays them out
  as a grid.
- Hovers: rendered from `agda/hover`, with names linked to their definitions.
- Commands: all of the above, with the Emacs mode's key chords in Agda files
  (setting `agda-lsp.keybindings`). Commands with a goal form and a top-level
  form (infer, compute, …) use the goal under the cursor, or else ask for an
  expression. Goal commands that need an expression ask for one when the hole
  is empty. After a goal command that rewrites text (give, refine, case
  split, …), the extension follows the range of its edit through later
  edits, such as `?` becoming `{! !}`, and once the check after it is done,
  moves the cursor into the first hole in that range.
- A minimal TextMate grammar for comments, strings and pragmas; everything else
  is coloured by semantic tokens. Each literate format (Markdown, LaTeX,
  reStructuredText, Org, Typst, Forester) is a language of its own, whose
  grammar embeds the Agda grammar in the code blocks Agda reads
  (`Agda.Syntax.Parser.Literate`), so prose is not coloured as code before the
  first check. Library files are the language `agda-lib`, with a grammar of
  their own for the fields, the values of each and comments.

## Neovim plugin

A Lua plugin on Neovim's LSP client, using the same requests and
notifications as the VS Code extension. Its modules are under
`editor/nvim/lua/agda-lsp`:

- `client` starts the server and handles its messages; `versions` and
  `choose` choose it, by the rules above. Files of one project share a
  server; a file outside the working directory, such as one of a library,
  joins a server that is already running for the same Agda. Neovim watches
  only the project's directory for changes on disk, so the plugin itself
  reports the saving of other files.
- `commands` runs the commands, `keys` maps the chords and the prefix, and
  `goals` moves between goals. An extmark over the text that a command wrote
  follows it through later edits, and the cursor moves into the first hole in
  it once the check is done.
- `panel` holds what the panel shows, by the same rules as the webview;
  `render` turns the server's segments into lines, highlights and actions,
  aligning table rows by display width. `hover` uses the same rendering.
- `decorations` draws the backgrounds and the goal numbers after each check.

The filetypes have the names of the VS Code languages. The syntax files colour
keywords, comments, strings and pragmas before the first check, inside the
code blocks of literate files.

## Tests

`scripts/test.sh [--agda COMMIT]` runs the tests against the release or a
commit. `test/` drives the server with `lsp-test` against small fixture projects in
`test/fixtures`: diagnostics with correct UTF-16 ranges, hover, definition
across modules, references, symbols, completion, semantic tokens, each goal
action, the goals request, cancellation under rapid edits, and that an
exception in one request does not stop the server.

`editor/vscode/test` has headless tests of the panel (happy-dom) and of the
choice of server (`versions.test.mjs`, with fake `agda` executables), and an
end-to-end suite (`npm run test:e2e`) that starts a VS Code window.

`editor/nvim/test/run.lua` (`nvim --headless -u NONE -l test/run.lua [NAME]` in
`editor/nvim`) drives a second Neovim through its RPC interface, with real key
input, against the installed `agda-lsp` and a copy of the fixtures. It also
checks that every chord of the VS Code extension runs the same command in
Neovim, and that both have the same keywords.
