# Development

This page says how to build and test agda-lsp, and which files a typical change
touches. [DESIGN.md](DESIGN.md) explains how the parts work.

## Building

`scripts/install.sh` builds and installs the server and the VS Code extension,
from the tools listed in the [main README](../README.md#installation). Open
editors restart their server when the installed file changes, so to try out a
change to the server, run the script again. For a change to the extension,
reload the VS Code window as well.

To build the server without installing it:

```sh
export GIT_CEILING_DIRECTORIES="$PWD"
cabal build exe:agda-lsp
```

Agda records the git commit of the directory that it is compiled in. Without the
variable, it would record a commit of agda-lsp.

The Neovim plugin needs no build. Point your configuration at `editor/nvim` in
your copy.

## Testing

| Tests | Command | What they need |
|---|---|---|
| the server | `scripts/test.sh`, or `scripts/test.sh --agda 2.8.0` | |
| the VS Code extension | `npm test` in `editor/vscode` | `npm install` |
| the extension in a VS Code window | `npm run test:e2e` in `editor/vscode` | a server built with `cabal build` |
| the Neovim plugin | `nvim --headless -u NONE -l test/run.lua` in `editor/nvim` | servers for 2.9.0 and 2.8.0, installed |

If you change something that depends on Agda, test the server with both versions.
To run only some of the server's tests, give a pattern:

```sh
cabal test --test-show-details=direct --test-options='-p rename'
```

One of these tests counts the bytes that the server allocates when it starts,
opens a file, checks an edit, and answers hovers and a completion. It fails when
one of them exceeds the figure recorded in `test/Work.hs` by more than a small
margin. If it fails, look for work that need not be done. Raise the figure only
for a feature that is worth the cost, in the same commit, and give the reason
there. The test does not notice time spent waiting, such as for the disk.

## Common changes

### Adding a command

1. Add it to `commands` and `interactionFor` in `src/AgdaLsp/Commands.hs`. If it
   takes a normalisation or a compute mode, add it to `modeOf` too.
2. In `editor/vscode`, register it in `src/extension.ts`, and declare it in
   `package.json` under `commands`, `menus` and `keybindings`.
3. In `editor/nvim/lua/agda-lsp`, add it to `commands.lua` and `keys.lua`. A test
   checks that the keys are the same in both editors.
4. Add its key to the table in `editor/vscode/README.md`, which serves both
   editors.

### Answering a request from the result of a check

1. Add what you need to `Snapshot` in `src/AgdaLsp/Snapshot.hs`, and compute it
   in `takeSnapshot`, as plain data. If that would print many types after every
   check, print them when they are asked for instead, as `BoundTypes` does.
2. If it contains positions, move them in `remapSnapshotWith`.
3. Decide what a failed check leaves of it, in `failedSnapshot` and
   `withLastGood`.
4. Answer the request in `handlers` in `src/AgdaLsp/Server.hs`, with
   `fromSnapshot`.

### Adding a setting

Declare it in `editor/vscode/package.json`, with a description, and in
`defaults` in `editor/nvim/lua/agda-lsp/config.lua`. If the server needs it,
read it in `parseSettings` in `src/AgdaLsp/Server.hs`, and send it from Neovim
in `serverSettings`. Then add it to the options in `editor/nvim/README.md`.

### Updating the keywords

When a new version of Agda adds a keyword, a test fails. Add the keyword to
`src/AgdaLsp/Keywords.hs`, build the server, and run `scripts/grammar.sh`, which
writes the keywords into the VS Code grammar and the Neovim syntax file.

### Supporting another version of Agda

The code that depends on the version of Agda is in the module
`AgdaLsp.Agda.Compat`, which exists once for each API of Agda:

| Directory | Agda | Cabal flag |
|---|---|---|
| `compat/2.9.0` | the 2.9.0 release | none |
| `compat/2.9-dev` | development commits before that release | `agda-2-9-dev` |
| `compat/2.8` | the 2.8.0 release | `agda-2-8` |

To add a version, create `compat/agda-VERSION.project`, or
`compat/agda-COMMIT.project` with the first seven digits of the commit, after
the example of the existing files. It sets the flag of the module that fits. If
none fits, add a directory with a new one, and a flag for it in
`agda-lsp.cabal`.

## Two things to watch out for

VS Code shows `editor/vscode/README.md` as the page of the extension. Links in
it to other files of the repository have to be complete URLs, since the
packaging tool breaks relative ones.

`vendor/lsp` is version 2.8 of the Haskell library `lsp` with one change: the
option `optSemanticTokensLegend`, which lets a server add modifiers such as
`postulate` to the standard semantic tokens. Keep it when you update the
library.
