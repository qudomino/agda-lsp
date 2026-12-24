vim.opt.runtimepath:prepend(vim.env.AGDA_LSP_PLUGIN)
vim.opt.termguicolors = true
vim.opt.shortmess:append("IF")
vim.opt.swapfile = false
vim.opt.ruler = false
vim.opt.showcmd = false
vim.opt.showmode = false
vim.opt.laststatus = 0
vim.opt.fillchars = { eob = " " }
vim.cmd("filetype plugin on")
require("agda-lsp").setup({ goalNumbers = false })
