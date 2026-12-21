local async = require("agda-lsp.async")
local clients = require("agda-lsp.client")
local navigate = require("agda-lsp.navigate")
local Canvas = require("agda-lsp.render")

local M = {}

local namespace = vim.api.nvim_create_namespace("agda-lsp.hover")

local function prose(canvas, text)
  local strong, emphasised = text:match("^%*%*(.-)%*%*(.*)$")
  if strong then return canvas:write(strong, "AgdaPanelHeading"):write(emphasised) end
  return canvas:write(text:match("^%*(.*)%*$") or text, "AgdaPanelDim")
end

local function render(parts)
  local canvas = Canvas.new(math.min(vim.o.columns, 100))
  for _, part in ipairs(parts) do
    canvas:fresh()
    if part.text then
      prose(canvas, part.text)
    elseif part.rows then
      canvas:rows(part.rows)
    else
      canvas:segments(part.code)
    end
  end
  return canvas:finish()
end

function M.show()
  local win, bufnr = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
  local client = clients.get(bufnr)
  if not client or not require("agda-lsp.config").isAgda(bufnr) then return vim.lsp.buf.hover() end
  async.run(function()
    local cursor = vim.api.nvim_win_get_cursor(win)
    local _, hover = async.request(client, "agda/hover", {
      textDocument = clients.textDocument(bufnr),
      position = clients.position(client, bufnr, cursor),
    }, bufnr)
    if vim.api.nvim_get_current_win() ~= win or not vim.deep_equal(vim.api.nvim_win_get_cursor(win), cursor) then return end
    if not hover then return vim.notify("No information available") end
    local canvas = render(hover.parts)
    local float = vim.lsp.util.open_floating_preview(canvas.lines, nil, { focus_id = "agda-hover" })
    if vim.b[float].agdaHover then return end
    vim.b[float].agdaHover = true
    canvas:highlight(float, namespace)
    for _, lhs in ipairs({ "<CR>", "gd", "<2-LeftMouse>" }) do
      vim.keymap.set("n", lhs, function()
        local at = vim.api.nvim_win_get_cursor(0)
        local action = canvas:actionAt(at[1] - 1, at[2])
        if not action or not action.definition then return end
        vim.api.nvim_win_close(0, true)
        vim.api.nvim_set_current_win(win)
        navigate.definition(client, bufnr, action.definition)
      end, { buffer = float, nowait = true })
    end
  end)
end

return M
