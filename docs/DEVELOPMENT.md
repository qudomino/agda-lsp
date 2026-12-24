# Development

This page is for anyone who wants to change the code: how to build and test it,
and which files a typical change touches. [DESIGN.md](DESIGN.md) explains how
the parts work.

## Building

The [main README](../README.md#installation) lists what you need.
`scripts/install.sh` builds and installs everything, and editors that are open
restart their server when the installed file changes. To try out a change, run
it again.

To build without installing:

```sh
export GIT_CEILING_DIRECTORIES="$PWD"
cabal build exe:agda-lsp
```

The variable matters when Agda itself is compiled. Agda records the git commit
of the directory it is compiled in, and cabal unpacks it below this repository,
so without the variable it would record a commit of agda-lsp. The scripts set it
themselves.

The VS Code extension on its own:

```sh
cd editor/vscode
npm install
npm run package
code --install-extension agda-lsp-0.1.0.vsix
```

`editor/vscode/README.md` is the page that VS Code shows for the extension. Its
links to other files of the repository have to be complete URLs. The packaging
tool resolves relative ones from the root of the repository, which breaks them.

The Neovim plugin needs no build. Point your configuration at `editor/nvim` in
your copy and restart Neovim.

## Testing

| Tests | Command | What they need |
|---|---|---|
| the server | `scripts/test.sh` | nothing else |
| the server with another Agda | `scripts/test.sh --agda 2.8.0` | nothing else |
| the VS Code extension | `npm test` in `editor/vscode` | `npm install` |
| the extension in a VS Code window | `npm run test:e2e` in `editor/vscode` | a server built with `cabal build` |
| the Neovim plugin | `nvim --headless -u NONE -l test/run.lua` in `editor/nvim` | `agda-lsp` installed on the `PATH` |

The server's tests are in `test/Main.hs`. They start the server and talk to it
with `lsp-test`, on copies of the modules in `test/fixtures`. To run some of
them, give a pattern to the test framework:

```sh
cabal test --test-show-details=direct --test-options='-p rename'
```

The extension's own tests (`npm test`) run without VS Code, and cover the panel,
the hovers, the choice of server and the grammars among others. The Neovim tests
start a second Neovim, press keys in it and look at the result. An argument
after `test/run.lua` runs only the tests whose name contains it.

If you change something that depends on Agda, run the server's tests against
2.8.0 as well.

## Common changes

### Adding a command

1. Add it to `commands` and `interactionFor` in `src/AgdaLsp/Commands.hs`. If it
   takes a normalisation or a compute mode, add it to `modeOf`, so that the
   panel can say which one was used.
2. In `editor/vscode`, register it in `src/extension.ts`, and declare it in
   `package.json` under `commands`, `menus` and, if it has a key, `keybindings`.
3. In `editor/nvim/lua/agda-lsp`, add it to `commands.lua` and, if it has a key,
   to `keys.lua`. A test checks that every key of the extension runs the same
   command in Neovim.
4. Add it to the table of keys in `editor/vscode/README.md`, which serves both
   editors.

If Agda answers the command with a kind of information that `displayDoc` in
`src/AgdaLsp/Render.hs` does not know, add it there.

### Answering a request from the result of a check

1. Add what you need to `Snapshot` in `src/AgdaLsp/Snapshot.hs`, and compute it
   in `takeSnapshot`. It has to be plain data, because Agda's state is no longer
   available when a request is answered.
2. If it contains positions, move them in `remapSnapshotWith`.
3. Decide what a failed check leaves of it, in `failedSnapshot` and
   `withLastGood`.
4. Answer the request in `handlers` in `src/AgdaLsp/Server.hs`, with
   `fromSnapshot`.

### Adding a setting

Declare it in `editor/vscode/package.json` and in `defaults` in
`editor/nvim/lua/agda-lsp/config.lua`. If the server needs it, read it in
`parseSettings` in `src/AgdaLsp/Server.hs`, and send it from Neovim in
`serverSettings`. Then add it to the settings in the two READMEs.

### Updating the keywords

The VS Code grammar and the Neovim syntax list the keywords that Agda's lexer
reads. Agda does not export such a list, so `src/AgdaLsp/Keywords.hs` contains
candidates and asks the lexer about each. After adding a candidate, build the
server and run `scripts/grammar.sh`, which writes the keywords into both files.
Tests fail when a keyword is missing from the candidates or when the files
differ from the lexer.

### Supporting another version of Agda

All code that depends on the version is in the module `AgdaLsp.Agda.Compat`,
which exists once for each interface of Agda that is supported:

| Directory | Agda | Cabal flag |
|---|---|---|
| `compat/2.9.0` | the 2.9.0 release | none |
| `compat/2.9-dev` | development commits before that release | `agda-2-9-dev` |
| `compat/2.8` | the 2.8.0 release | `agda-2-8` |

To add a version, create `compat/agda-VERSION.project`, or
`compat/agda-COMMIT.project` with the first seven digits of the commit. It sets
the flag of the module that fits and, for a release, the version of Agda. The
existing files are examples. If none of the modules fits, add a directory with a
new one and a flag for it in `agda-lsp.cabal`.

`scripts/project.sh VERSION` writes a cabal project file for that version,
`cabal.project.VERSION`. `scripts/install.sh` and `scripts/test.sh` use it.

## The vendored library

`vendor/lsp` is version 2.8 of the Haskell library `lsp` with one change. The
original always announces the standard kinds of semantic tokens, so a server
cannot add modifiers such as `postulate`. The copy has an option for it,
`optSemanticTokensLegend`.
