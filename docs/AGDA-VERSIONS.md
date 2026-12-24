# Agda versions

A server is linked with one version of Agda. This page is for you if a project
needs an Agda other than 2.9.0, or if you also run `agda` on the command line.

In the second case, the server and your `agda` should be the same version, and
for a development version the same commit. They then share the interface files in
`_build`, where Agda keeps the results of checking a module. Otherwise each may
have to check everything again.

## Building a server for another version

```sh
scripts/install.sh --agda 2.8.0 --no-extension     # a release
scripts/install.sh --agda bb9e13d --no-extension   # a commit of github.com/agda/agda
```

Each command installs a server beside the ones you have, here
`~/.local/bin/agda-lsp-2.8.0` and `~/.local/bin/agda-lsp-bb9e13d`. The VS Code
extension is the same for every version, so you do not need to install it again.

The supported releases are 2.9.0 and 2.8.0. You can give the script any commit,
but it has been adapted only to `bb9e13d` and `a0fa0bc`, and the build may fail
for others. [Development](DEVELOPMENT.md#supporting-another-version-of-agda)
explains how to add a version.

These builds take up space in `~/.cache/agda-lsp` and in directories such as
`dist-2.8.0` in the repository. You can delete both after the installation.

With Agda 2.8.0, the names in the panel and in the types that hovers show are
neither coloured nor linked, because that version does not say which definition
a printed name belongs to.

## Choosing the version for a project

In the root of the project, write a file named `.agda-version` that holds the
version or commit:

```
2.8.0
```

Both editors look for this file, start the server for that version, and offer to
build one if there is none. VS Code uses one version for each window, from the
first folder of the workspace.

You can also let the editor choose, with *Agda: Choose Agda version* in VS Code
or `:Agda chooseAgda` in Neovim, or with one of these settings:

- `agda` is the path of an `agda` program. The editor starts the server for the
  version that the program reports, and the two share the interface files of
  Agda's primitive modules as well.
- `agdaVersion` is a version or commit.

A setting for one project takes precedence over `.agda-version`, which takes
precedence over your general settings.

An `agda` that you build from source can report an older commit than its own,
because Agda records the commit only when one particular module is compiled. If
the editor looks for the wrong server, set `agdaVersion` to the right commit in
the same place as `agda`.

## The command line

Every server contains the whole of its Agda, which you can run with `--agda`:

```sh
agda-lsp-2.8.0 --agda Everything.agda
```

To use this as your `agda`, link `scripts/agda` into a directory on your `PATH`:

```sh
ln -s "$PWD/scripts/agda" DIRECTORY/agda
```

In a project with an `.agda-version` file, it runs the Agda of that server.
Elsewhere it runs the next `agda` on your `PATH`, so `DIRECTORY` has to come
before that of any other `agda`.
