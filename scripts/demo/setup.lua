vim.opt.runtimepath:prepend(vim.env.AGDA_LSP_PLUGIN)
for name in pairs(package.loaded) do
  if vim.startswith(name, "agda-lsp") then package.loaded[name] = nil end
end
require("agda-lsp").setup({ goalNumbers = false })
vim.opt.shortmess:append("IF")
vim.opt.laststatus = 0
vim.opt.ruler = false
vim.opt.showcmd = false
