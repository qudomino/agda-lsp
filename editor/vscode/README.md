# Agda for VS Code (agda-lsp)

This extension adds support for [Agda](https://github.com/agda/agda) to VS Code,
through the [agda-lsp](https://github.com/qudomino/agda-lsp) language
server. It checks your files as you type and shows the goals in a panel beside
the editor. The commands and their keys are those of Agda's Emacs mode.

## Installation

You have to build the server from source. The
[repository](https://github.com/qudomino/agda-lsp#installation) explains
how, and its script installs this extension as well.

If VS Code does not find the server, set `agda-lsp.server.path` to its full
path, which is normally `~/.local/bin/agda-lsp` with `~` written out. If you
also have the extension `banacorn.agda-mode`, disable one of the two, since both
handle `.agda` files.

## The goals panel

The panel opens in the secondary side bar with the first Agda file. It shows the
goal under the cursor with its context, then the other goals, the errors, and
the output of the last command. Click a name to go to its definition, or point
at it to see its type.

An error of a command disappears when you edit the file or move to another goal.
Other output stays, marked *earlier text* once the file has changed.

The button at the top right chooses how types are printed: their normalisation,
and whether to show implicit arguments. These choices are kept for the
workspace.

The side bar closes when you move to a file that is not Agda. If you turn off
`agda-lsp.panel.followEditor`, it stays as it is, and the panel opens only when
you run a command such as *Agda: Show the goals panel*.

## Keys

`C-c C-l` stands for Ctrl+C followed by Ctrl+L, on macOS too. All the commands
are also in the command palette under *Agda*.

| Keys | Command |
|---|---|
| `C-c C-l` | Load |
| `C-c C-f` | Next goal |
| `C-c C-b` | Previous goal |
| `C-c C-SPC` | Give |
| `C-c C-r` | Refine |
| `C-c C-m` | Elaborate and give |
| `C-c C-c` | Case split |
| `C-c C-a` | Auto |
| `C-c C-s` | Solve constraints |
| `C-c C-h` | Helper function type, copied to the clipboard |
| `C-c C-t` | Goal type |
| `C-c C-e` | Context |
| `C-c C-,` | Goal type and context |
| `C-c C-.` | Goal type, context and inferred type |
| `C-c C-;` | Goal type, context and checked type |
| `C-c C-d` | Infer type |
| `C-c C-n` | Compute normal form |
| `C-c C-o` | Module contents |
| `C-c C-z` | Search about |
| `C-c C-w` | Why in scope |
| `C-c C-?` | Show goals |
| `C-c C-=` | Show constraints |
| `C-c C-x C-c` | Compile |
| `C-c C-x C-h` | Toggle display of implicit arguments |
| `C-c C-x C-i` | Toggle display of irrelevant arguments |
| `C-c C-x C-n` | Set normalisation |
| `C-c C-x C-a` | Abort |
| `C-c C-x C-r` | Restart the language server |

A command for a goal uses the text in the hole, and asks for an expression if it
needs one and the hole is empty. *Infer type*, *Compute normal form*, *Module
contents* and *Why in scope* also work outside a goal.

If a command runs for more than a second, a notification lets you cancel it.
*Abort* cancels every command and check.

On macOS, Ctrl+Space normally selects the previous input source, so
`C-c C-SPC` does not arrive. Turn that shortcut off in System Settings →
Keyboard → Keyboard Shortcuts → Input Sources.

### Changing the keys

Set `agda-lsp.keybindings` to `false` to turn all of these keys off, and bind
the commands that you want in VS Code's keyboard shortcuts. Bindings of your own
also help if another extension takes over Ctrl+C, as vscode-neovim does.

The Emacs mode's prefix `C-u` works only before give and refine. For the other
commands, bind a key with the normalisation that you want:

```json
{
  "key": "ctrl+u ctrl+c ctrl+,",
  "command": "agda-lsp.goalTypeContext",
  "args": { "rewrite": "Normalised" },
  "when": "editorTextFocus && editorLangId =~ /^(agda|lagda-[a-z]+)$/"
}
```

*Compile* asks for a backend each time, and the setting `agda-lsp.backend` has
no effect at present. To skip the question, bind the command with an argument
such as `{ "backend": "JS" }`.

## Settings

The settings are described in VS Code's settings editor, under *agda-lsp*. These
are the ones you are most likely to need:

- `agda-lsp.checkOn`: set it to `"load"` to check a file only when you load it,
  as in the Emacs mode. This helps when a check takes long.
- `agda-lsp.agdaArgs`: command-line options for Agda.
- `agda-lsp.server.maxHeap`: the most memory the server may use, such as
  `"16G"`. By default this is half of the memory of your machine, and the server
  stops with an error when it needs more.
- `agda-lsp.decorations.hidden`: the kinds of coloured background not to show,
  such as `["CatchallClause"]`.

To colour postulates and primitives in your own way, use the modifiers
`postulate` and `primitive` in `editor.semanticTokenColorCustomizations`, as in
`function.postulate:agda`.

## Choosing an Agda version

If a project needs another version of Agda, or you also run `agda` on the
command line, click the version in the status bar. It lists the servers that you
have installed, and can match one to your `agda` program. The page on [Agda
versions](https://github.com/qudomino/agda-lsp/blob/main/docs/AGDA-VERSIONS.md)
explains why this matters and how to build the servers.

## Limitations

The limitations are those of the server, listed in the [repository's
README](https://github.com/qudomino/agda-lsp#limitations). In particular,
you need another extension to type Unicode symbols.
