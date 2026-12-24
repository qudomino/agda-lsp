# Agda for Neovim (agda-lsp)

This plugin adds support for [Agda](https://github.com/agda/agda) to Neovim,
through the agda-lsp language server. It starts the server for Agda files, shows
the goals in a panel, and provides the commands and keys of Agda's Emacs mode.
Neovim's own LSP client does the rest: diagnostics, semantic highlighting,
definitions, references, symbols, rename and completion.

## Installation

You need Neovim 0.11 or later, and the server, which is built from this
repository. The [main README](../../README.md#installation) says what the build
needs. This installs only the server, as `~/.local/bin/agda-lsp`:

```sh
scripts/install.sh --no-extension
```

The plugin is the directory `editor/nvim` of the repository and depends on no
other plugin. With lazy.nvim, where `dir` is the place of your copy:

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

## Keys

The keys are those of [the table for VS Code](../vscode/README.md#keys), in
normal and insert mode. That section also says which text a command uses and
when it asks for an expression. The type that the helper function command finds
is copied to the clipboard and the unnamed register.

The Emacs mode's prefix `C-u` is `<leader>u` in normal mode, and you can press
it up to three times before a chord. For example, `<leader>u<leader>u C-c C-,`
shows the goal normalised, as `C-u C-u C-c C-,` does in the Emacs mode. Any
other key cancels it.

| Command | Once | Twice | Three times |
|---|---|---|---|
| give, refine | as `C-u` in the Emacs mode | the same | the same |
| compute | unfold abstract definitions | use the `show` instance | weak head normal form |
| show goals, auto, helper function, solve outside a goal | simplified | normalised | head normal form |
| the other commands that show types | instantiated | normalised | head normal form |

There are three things to know about these keys:

- `C-,`, `C-.`, `C-;`, `C-=` and `C-?` reach Neovim only in a terminal with the
  kitty keyboard protocol, such as Ghostty, kitty, WezTerm or foot.
- While the keys are mapped, a `C-c` on its own in insert mode takes effect only
  after `timeoutlen`.
- If you press `C-c` while Neovim is busy, Neovim takes it as an interrupt and
  not as the start of a mapping.

To map your own keys instead, set `keybindings = false`, and call the commands
as `require("agda-lsp").run("give")` or `<Cmd>Agda give<CR>`.

## Commands

`:Agda NAME` runs a command, with completion for the name. The names are the
identifiers in the table of keys. An expression can follow, as in
`:Agda makeCase n` or `:Agda compile GHC`, and `:Agda! give` is give with `C-u`.
*Compile* writes the file first, since Agda compiles what is on disk.

These have no key:

| Name | |
|---|---|
| `panel` | open or close the panel |
| `hover` | show the hover in colour (below) |
| `settings` | choose the normalisation, the compute mode and the printing options |
| `setComputeMode` | choose the compute mode |
| `chooseAgda` | choose the Agda version |
| `checkProject` | check the modules of the project that are not open |
| `intro` | introduce a constructor or a lambda in the hole |
| `version` | show Agda's version |
| `showImplicit`, `hideImplicit` | show or hide implicit arguments |
| `showIrrelevant`, `hideIrrelevant` | show or hide irrelevant arguments |

## The goals panel

The panel shows the goal under the cursor with its context, the other goals, the
unsolved metas, the errors and warnings, and the output of the last command.
While a check is running, it shows Agda's messages. These keys work in it:

| Key | |
|---|---|
| `<CR>`, `gd`, double click | go to the goal, meta, problem, location or definition under the cursor |
| `K`, `gh` | show the type of the name under the cursor |
| `s` | the display settings, as `:Agda settings` |
| `x` | dismiss the last command's output |
| `q` | close the panel |

With the option `panel.auto`, the panel opens with the first Agda window of a
tab page, and closes when the tab page shows no Agda file any more. If you close
it with `q`, it stays closed in that tab page until you run a command.

What you choose in the display settings and with `chooseAgda` is kept for each
project, in `agda-lsp.json` in Neovim's state directory
(`:echo stdpath("state")`).

## Hover

`K` in an Agda file is Neovim's own hover, which shows the types without
colours. The plugin has its own version with the colours of the semantic
highlighting. No key is mapped to it, so map one if you want it:

```lua
vim.api.nvim_create_autocmd("FileType", {
  pattern = { "agda", "lagda-*" },
  callback = function(event)
    vim.keymap.set("n", "K", function() require("agda-lsp").hover() end, { buffer = event.buf })
  end,
})
```

Press the key a second time to move into the window. There, `<CR>` or `gd` goes
to the definition of the name under the cursor.

## Options

These are the options of `setup` with their defaults:

```lua
{
  server = {
    path = "agda-lsp",
    env = {},               -- environment variables for the server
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
  backend = "GHC",          -- no effect at present: compile asks for a backend unless you name one
  keybindings = true,
  prefixKey = "<leader>u",  -- "" for none
  goalNumbers = true,       -- the number after each hole
  decorations = { hidden = {} }, -- kinds of marks not to show, such as "CatchallClause"
  panel = {
    auto = true,
    position = "right",     -- or "bottom"
    size = 0.38,            -- a fraction of the screen, or a number of columns or lines
  },
  projectSettings = nil,    -- a function from a project's root to options for that project
}
```

The options that VS Code has too are explained in more detail in [its table of
settings](../vscode/README.md#settings), and the kinds of marks [under its
colours](../vscode/README.md#colours).

A project's root is the closest directory above the file with a `.agda-version`
file or a `.git`, or else with a library file, or else the directory of the
file. `projectSettings` can change every option for one project, except
`keybindings`, `prefixKey`, `goalNumbers`, `panel` and `sourceDirectory`:

```lua
projectSettings = function(root)
  if vim.fs.basename(root) == "old-development" then return { agdaVersion = "2.8.0" } end
  return {}
end
```

The configuration of the LSP client can be extended with
`vim.lsp.config("agda_lsp", { … })`.

If you turn on Neovim's inlay hints, the server shows the goal numbers as well.
Set `goalNumbers = false` to see them once.

## Highlight groups

Names in the file, the panel and the coloured hover have the groups of semantic
tokens, such as `@lsp.type.function.agda` and
`@lsp.typemod.function.postulate.agda`. The marks in the text are named after
their kinds: `AgdaHole`, `AgdaUnsolvedMeta`, `AgdaTerminationProblem` and so on.
The panel has `AgdaPanelHeading`, `AgdaPanelHole`, `AgdaPanelError` and a few
more, which are listed in `lua/agda-lsp/highlights.lua`.

Before the first check, a syntax file colours keywords, comments, strings and
pragmas.

## Choosing an Agda version

`:Agda chooseAgda` lists the servers that you have installed. It can also match
an `agda` program, or write the version in use to a `.agda-version` file in the
project's root. If there is no server for the version, the plugin offers to
build one. The page on [Agda versions](../../docs/AGDA-VERSIONS.md) explains how
to build them yourself and which setting takes precedence.

`require("agda-lsp").status()` returns the version in use, for a status line,
and an empty string in a buffer that is not Agda.

## Limitations

The limitations of the server are in the [main
README](../../README.md#limitations). In particular, there is no input method
for Unicode symbols, so you need another plugin for that.
