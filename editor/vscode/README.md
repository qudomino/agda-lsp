# Agda for VS Code (agda-lsp)

This extension adds [Agda](https://github.com/agda/agda) to VS Code, through the
[agda-lsp](https://github.com/qudomino/agda-lsp) language server. It checks your
files as you type and shows the goals in a panel beside the editor. The commands
and their keys are those of Agda's Emacs mode.

## Installation

You have to build the server from source. The script that does this installs the
extension as well, as [the repository
explains](https://github.com/qudomino/agda-lsp#installation).

If VS Code does not find the server, set `agda-lsp.server.path` to its full path,
which is normally `~/.local/bin/agda-lsp` with `~` written out. If you also have
the extension `banacorn.agda-mode`, disable one of the two, since both handle
`.agda` files.

## The goals panel

The panel opens in the secondary side bar with the first Agda file. It shows the
goal under the cursor with its context, then the other goals, the errors, and the
output of the last command. That output is marked *earlier text* once you have
changed the file.

Click a name to go to its definition, or point at it to see its type. The button
at the top right chooses how types are printed, such as with implicit arguments.

The side bar closes when you move to a file that is not Agda. To keep it open,
turn off `agda-lsp.panel.followEditor`.

## Keys

`C-c C-l` stands for Ctrl+C followed by Ctrl+L, on macOS too. All the commands
are in the command palette too, under *Agda*.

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
needs one and the hole is empty.

On macOS, Ctrl+Space normally selects the previous input source, so `C-c C-SPC`
does not arrive. Turn that shortcut off in System Settings → Keyboard → Keyboard
Shortcuts → Input Sources.

### Changing the keys

To choose your own keys, set `agda-lsp.keybindings` to `false` and bind the
commands in VS Code's keyboard shortcuts. This also helps if another extension
takes over Ctrl+C, as vscode-neovim does.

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

## Settings

VS Code's settings editor describes the settings, under *agda-lsp*. Two are worth
knowing about if your files are large:

- `agda-lsp.checkOn`: with `"load"`, a file is checked only when you load it or
  run a command that edits it, as in the Emacs mode.
- `agda-lsp.server.maxHeap`: the server stops with an error when it needs more
  memory than this. The default is half of the memory of your machine.

If a project needs another version of Agda, or you also run `agda` on the command
line, click the version in the status bar. The page on [Agda
versions](https://github.com/qudomino/agda-lsp/blob/main/docs/agda-versions.md)
explains how to build the servers.

## Limitations

The [repository's README](https://github.com/qudomino/agda-lsp#limitations) lists
them. In particular, you need another extension to type Unicode symbols.
