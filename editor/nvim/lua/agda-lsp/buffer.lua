local M = {}

function M.setup(bufnr)
  if bufnr == 0 then bufnr = vim.api.nvim_get_current_buf() end
  vim.bo[bufnr].commentstring = "-- %s"
  vim.bo[bufnr].comments = "s1fl:{-,mb:-,ex:-},:--"
  vim.bo[bufnr].iskeyword = "@,48-57,33,35-39,42-45,47,58,60-63,94-96,124,126,192-255"
  vim.b[bufnr].undo_ftplugin = "setlocal commentstring< comments< iskeyword<"
  require("agda-lsp").start()
  require("agda-lsp.keys").map(bufnr)
  require("agda-lsp.client").attach(bufnr)
end

return M
