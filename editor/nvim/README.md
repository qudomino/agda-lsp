# Agda for Neovim (agda-lsp)

This plugin adds support for [Agda](https://github.com/agda/agda) to Neovim,
through the agda-lsp language server. It adds a goals panel and the commands and
keys of Agda's Emacs mode to what Neovim's own LSP client provides.

<img src="../../docs/images/case-split.gif" width="834" alt="Defining a function with the goals panel open">

## Installation

You need Neovim 0.11 or later, and [the server](../../README.md#installation),
which `scripts/install.sh --no-extension` builds and installs.

The plugin is the directory `editor/nvim` of the repository. With lazy.nvim,
where `dir` is the place of your copy:

```lua
{ dir = "~/git/agda-lsp/editor/nvim", main = "agda-lsp", lazy = false, opts = {} }
```

Without a plugin manager, put this in your `init.lua`:

```lua
vim.opt.runtimepath:prepend(vim.fn.expand("~/git/agda-lsp/editor/nvim"))
require("agda-lsp").setup({})
```

Open an Agda file, and the panel appears on the right. If Neovim reports that
`agda-lsp` is not on the `PATH`, set the option `server.path` to its full path.

## Keys and commands

The keys are [the same as in VS Code](../vscode/README.md#keys), in normal and
insert mode. There are two things to know about them:

- `C-,`, `C-.`, `C-;`, `C-=` and `C-?` reach Neovim only in a terminal with the
  kitty keyboard protocol, such as Ghostty, kitty, WezTerm or foot.
- A `C-c` on its own in insert mode takes effect only after `timeoutlen`, since
  Neovim waits for the rest of the keys.

The Emacs mode's prefix `C-u` is `<leader>u` in normal mode, and has the same
effect on each command. For example, `<leader>u<leader>u C-c C-,` shows the goal
normalised.

`:Agda NAME` runs any command, and completes its name. Some have no key, such as
`:Agda settings`, which chooses how types are printed, and `:Agda checkProject`.
An expression can follow the name, as in `:Agda makeCase n`. The panel names a
command that runs for more than a second, and `:Agda cancel` stops it. To map
keys of your own, set `keybindings = false` and use `<Cmd>Agda give<CR>`.

## The goals panel

The panel shows the goal under the cursor with its context, then the other
goals, the errors, and the output of the last command. An error of a command
disappears when you edit the file or move to another goal. Other output stays,
marked `earlier text` once the file has changed. These keys work in the panel:

| Key | |
|---|---|
| `<CR>`, `gd` | go to the item or definition under the cursor |
| `K` | show the type of the name under the cursor |
| `s` | choose how types are printed |
| `x` | dismiss the last command's output |
| `q` | close the panel; `:Agda panel` opens it again |

## Hover

`K` in an Agda file shows the type of the name under the cursor, unless you have
mapped `K` yourself. Press it a second time to move into the window, where `<CR>`
goes to the definition of a name. With `keybindings = false`, `K` is Neovim's own
hover, without colours or links; `require("agda-lsp").hover()` shows this one.

## Options

These are the options of `setup` with their defaults:

```lua
{
  server = {
    path = "agda-lsp",
    env = {},               -- environment variables
    maxHeap = "",           -- the most heap memory, such as "8G"; "" is half of the memory, "0" no limit
  },
  agda = "",                -- an agda program whose version the server should match
  agdaVersion = "",         -- the Agda version or commit of the server
  sourceDirectory = "",     -- the agda-lsp repository; "" is the one that contains this plugin
  agdaArgs = {},            -- command-line options for Agda
  checkOn = "edit",         -- "load" checks only on Load and after a command that edits
  debounce = 300,           -- milliseconds without an edit before a check
  rewrite = "Simplified",   -- "AsIs", "Instantiated", "HeadNormal", "Simplified", "Normalised"
  computeMode = "DefaultCompute", -- "HeadCompute", "IgnoreAbstract", "UseShowInstance"
  backend = "GHC",          -- the first in the list that compile shows
  keybindings = true,
  prefixKey = "<leader>u",  -- "" for none
  goalNumbers = true,       -- the number after each hole
  decorations = { hidden = {} }, -- marks not to show, such as "CatchallClause"
  panel = {
    auto = true,            -- open and close the panel with the Agda windows
    position = "right",     -- or "bottom"
    size = 0.3,             -- a fraction of the screen, or a number of columns or lines up to half of it
  },
  projectSettings = nil,    -- a function from a project's root to options for that project
}
```

For example, this uses Agda 2.8.0 in one project:

```lua
projectSettings = function(root)
  if vim.fs.basename(root) == "old-development" then return { agdaVersion = "2.8.0" } end
  return {}
end
```

You can also choose the version with `:Agda chooseAgda`, or with a file in the
project. The page on [Agda versions](../../docs/AGDA-VERSIONS.md) explains how.
For a status line, `require("agda-lsp").status()` returns the version in use.

The highlight groups for the marks and the panel are in
`lua/agda-lsp/highlights.lua`.

## Limitations

The limitations are those of the server, listed in the [main
README](../../README.md#limitations). In particular, you need another plugin to
type Unicode symbols.
