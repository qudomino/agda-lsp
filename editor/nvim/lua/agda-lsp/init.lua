local config = require("agda-lsp.config")

local M = {}

function M.setup(options)
  config.setup(options)
end

local started = false

function M.start()
  if started then return end
  started = true
  local highlights = require("agda-lsp.highlights")
  highlights.define()
  vim.api.nvim_create_autocmd("ColorScheme", {
    group = vim.api.nvim_create_augroup("agda-lsp.highlights", { clear = true }),
    callback = highlights.define,
  })
  require("agda-lsp.decorations").start()
  require("agda-lsp.panel").start()
end

function M.run(name, args)
  M.start()
  require("agda-lsp.commands").run(name, args)
end

function M.hover()
  require("agda-lsp.hover").show()
end

function M.status()
  local bufnr = vim.api.nvim_get_current_buf()
  local filetype = vim.bo[bufnr].filetype
  if filetype ~= "agda-lib" and not config.isAgda(bufnr) then return "" end
  local server = require("agda-lsp.client").server(bufnr)
  if not server then return "Agda" end
  return vim.trim("Agda " .. server.label)
end

return M
