local async = require("agda-lsp.async")
local clients = require("agda-lsp.client")

local M = {}

function M.show(client, location)
  vim.lsp.util.show_document(location, client.offset_encoding, { reuse_win = true, focus = true })
  vim.cmd("normal! zv")
end

function M.definition(client, bufnr, definition)
  async.run(function()
    local win = vim.api.nvim_get_current_win()
    local _, location = async.request(client, "agda/location", {
      uri = vim.uri_from_bufnr(bufnr),
      file = definition.file,
      module = definition.module,
      offset = definition.offset,
    }, bufnr)
    if not location or not vim.api.nvim_win_is_valid(win) then return end
    vim.api.nvim_set_current_win(win)
    M.show(client, location)
  end)
end

function M.place(place)
  if not vim.uv.fs_stat(place.file) then return vim.notify("No file " .. place.file, vim.log.levels.WARN) end
  local target = vim.fn.bufadd(place.file)
  vim.fn.bufload(target)
  vim.bo[target].buflisted = true
  local win = vim.fn.bufwinid(target)
  vim.cmd("normal! m'")
  if win ~= -1 then vim.api.nvim_set_current_win(win) else vim.api.nvim_win_set_buf(0, target) end
  local row = math.min(place.line, vim.api.nvim_buf_line_count(target))
  local line = vim.api.nvim_buf_get_lines(target, row - 1, row, false)[1] or ""
  vim.api.nvim_win_set_cursor(0, { row, vim.str_byteindex(line, "utf-32", math.max(place.column - 1, 0), false) })
  vim.cmd("normal! zv")
end

function M.describe(client, bufnr, definition)
  async.run(function()
    local win = vim.api.nvim_get_current_win()
    local _, info = async.request(client, "agda/name", {
      uri = vim.uri_from_bufnr(bufnr),
      module = definition.module,
      offset = definition.offset,
    }, bufnr)
    if vim.api.nvim_get_current_win() ~= win then return end
    local lines = info and vim.split(("%s : %s\n%s"):format(info.name, info.type, info.kind), "\n") or { "No information." }
    vim.lsp.util.open_floating_preview(lines, "agda", { focus_id = "agda-name" })
  end)
end

return M
