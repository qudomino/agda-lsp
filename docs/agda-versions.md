# Agda versions

Each server contains one version of Agda. You need another server if a project
uses a version other than 2.9.0.

If you also run `agda` on the command line, it should have the same version as
the server, and for a development version the same commit. The two then share the
interface files in `_build`, where Agda keeps the results of its checks.
Otherwise each may have to check everything again.

## Building a server for another version

```sh
scripts/install.sh --agda 2.8.0 --no-extension     # a release
scripts/install.sh --agda bb9e13d --no-extension   # a commit of github.com/agda/agda
```

The new server is installed beside the others, here as
`~/.local/bin/agda-lsp-2.8.0` or `~/.local/bin/agda-lsp-bb9e13d`. The extension
is the same for every version.

The releases 2.9.0 and 2.8.0 are supported, and the commits `bb9e13d` and
`a0fa0bc`. For any other commit the build may fail until you [adapt the
code](development.md#supporting-another-version-of-agda).

With Agda 2.8.0, names in the panel and in the types of hovers have no colours
or links, because that version does not say which definition they belong to.

## Choosing the version for a project

Write the version or commit in a file named `.agda-version` in the root of the
project:

```
2.8.0
```

Both editors then start the server for that version, and offer to build it if you
do not have it. VS Code uses one version for each window, from the first folder
of the workspace.

You can also choose with *Agda: Choose Agda version* in VS Code or `:Agda
chooseAgda` in Neovim, or in the settings. `agdaVersion` is a version or commit,
and `agda` is the path of an `agda` program whose version the server should
match. A setting for one project takes precedence over `.agda-version`, which
takes precedence over your general settings.

An `agda` that you built from source can report an older commit than its own. If
the editor then looks for the wrong server, set `agdaVersion` in the same place
as `agda`.

## Using a server as `agda`

With `--agda`, a server behaves as the `agda` program:

```sh
agda-lsp-2.8.0 --agda Everything.agda
```

The script `scripts/agda` does this for you. In a project with an `.agda-version`
file it runs the Agda of that server, and elsewhere the next `agda` on your
`PATH`. Link it into a directory that comes before that of any other `agda`:

```sh
ln -s "$PWD/scripts/agda" DIRECTORY/agda
```
