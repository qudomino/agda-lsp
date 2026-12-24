# Agda versions

A server is linked with one version of Agda. This page is for you if your
project needs an Agda other than 2.9.0, or if you also run `agda` on the command
line and want it to share its work with the editor.

They share work through interface files, which Agda writes for each module that
it has checked. In a library these are in `_build/VERSION`, for example
`_build/2.9.0`. An Agda reads only the interface files of its own format. Two
releases do not get in each other's way, since their directories differ. Two
development versions between the same releases use the same directory, and if
their formats differ, each checks everything again and overwrites the files of
the other. The server and your `agda` should therefore be built from the same
source.

## Building a server for another version

```sh
scripts/install.sh --agda 2.8.0 --no-extension     # a release
scripts/install.sh --agda bb9e13d --no-extension   # a commit of github.com/agda/agda
```

Each command installs a server beside the ones you have, here
`~/.local/bin/agda-lsp-2.8.0` and `~/.local/bin/agda-lsp-bb9e13d`. Without
`--no-extension`, the script also builds and installs the VS Code extension,
which is the same for every version. The plain name `agda-lsp` is a link to the
server for the default version, 2.9.0.

The code supports these versions:

| Version | Notes |
|---|---|
| 2.9.0 | the default |
| 2.8.0 | with the restrictions [below](#agda-280) |
| `bb9e13d`, `a0fa0bc` | commits before the release of 2.9.0 |

The script refuses any other release. You can give it any other commit, of at
least seven hexadecimal digits. It then warns you that it assumes the interface
of Agda 2.9.0, and the build may fail.
[Development](DEVELOPMENT.md#supporting-another-version-of-agda) explains how to
add a version.

The source of a commit is downloaded to `~/.cache/agda-lsp`, and each of these
versions is compiled in a directory of its own in the repository, such as
`dist-2.8.0`. You can delete both after the installation, at the price of a full
build next time.

A server for a release is also linked under the commit of the release's git tag,
for example `agda-lsp-3d04bac` for 2.8.0. An `agda` built from the tagged source
reports that commit as its version, and this is how the editors find the server
for it. The lists of versions in the editors show such a server once.

## Choosing the version for a project

In the root of the project, write a file named `.agda-version` that holds the
version or commit:

```
2.8.0
```

The form that `agda --version` prints for a development version,
`2.9.0-bb9e13d`, works too. Both editors start `agda-lsp-2.8.0` for such a
project, and restart it when the file changes. Neovim looks for the file from
the directory of the Agda file upwards. VS Code looks from the first folder of
the workspace upwards, so one window uses one version.

*Agda: Choose Agda version* in VS Code and `:Agda chooseAgda` in Neovim can
create the file. When it exists, they change it.

An editor's settings can name an Agda as well:

- `agda` is the path of an `agda` program. The editor asks it for its version,
  starts the server for that version, and gives the server that program's data
  directory. The primitive modules and their interface files are then the same
  files for both.
- `agdaVersion` is a version or commit, and the server uses its own data
  directory. If both settings are given in the same place, `agdaVersion`
  replaces the version that the program reports, and the data directory is still
  the program's.

In VS Code these are `agda-lsp.agda` and `agda-lsp.agdaVersion`. In Neovim they
are options of `setup`. The first of these that is present decides:

1. the settings of the project: the workspace's settings in VS Code, and in
   Neovim what `chooseAgda` has stored or `projectSettings` returns;
2. the `.agda-version` file. The program in `agda` still provides the data
   directory if it reports the same version;
3. the settings of the user;
4. the program in `server.path`, which is `agda-lsp` by default.

An `agdaVersion` in the project's settings with no `agda` there does not use the
`agda` in the user's settings.

## The command line

Every server contains the whole of its Agda, which you can run with `--agda`:

```sh
agda-lsp --agda --version
agda-lsp-2.8.0 --agda Everything.agda
```

To use the default server's Agda as your `agda`, create a script for it:

```sh
printf '#!/bin/sh\nexec agda-lsp --agda "$@"\n' > ~/.local/bin/agda && chmod +x ~/.local/bin/agda
```

If your projects use different versions, link `scripts/agda` instead. It looks
for `.agda-version` from the current directory upwards and runs the Agda of that
server. If there is no such file, it runs the next `agda` on your `PATH`. Its
own directory therefore has to come before that of any other `agda`:

```sh
ln -s "$PWD/scripts/agda" DIRECTORY/agda
```

## When `agda` reports the wrong commit

Agda records its commit in one of its modules, and only when that module is
compiled. If you build Agda from source and rebuild it incrementally, it can
report an older commit than the one it was built from. Set `agdaVersion` to the
right commit, in the same place as `agda`.

To find out which one is right, compare the version of the interface format. It
is the third field of an `.agdai` file, in bytes 16 to 23, with the least
significant byte first:

```sh
od -An -t u8 -j 16 -N 8 _build/2.9.0/agda/Double.agdai
```

In the source of each commit, it is `currentInterfaceVersion` in
`src/full/Agda/TypeChecking/Serialise.hs`.

## Agda 2.8.0

With Agda 2.8.0, the names in the panel and in the types that hovers show have
no colours by kind and no links to their definitions, because Agda does not say
which definition a printed name belongs to. *Show constraints* does not
normalise the constraints.
