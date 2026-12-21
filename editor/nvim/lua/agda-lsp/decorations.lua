local async = require("agda-lsp.async")
local clients = require("agda-lsp.client")
local config = require("agda-lsp.config")
local goals = require("agda-lsp.goals")

local M = {}

local kinds = vim.api.nvim_create_namespace("agda-lsp.decorations")
local numbers = vim.api.nvim_create_namespace("agda-lsp.goal-numbers")

local generations = {}

local function draw(client, bufnr, found)
  vim.api.nvim_buf_clear_namespace(bufnr, kinds, 0, -1)
  local hidden = config.forRoot(clients.rootOf(bufnr)).decorations.hidden
  for _, decoration in ipairs(found) do
    if not vim.list_contains(hidden, decoration.kind) then
      local row, column = clients.bytes(client, bufnr, decoration.range.start)
      local endRow, endColumn = clients.bytes(client, bufnr, decoration.range["end"])
      vim.api.nvim_buf_set_extmark(bufnr, kinds, row, column, {
        end_row = endRow,
        end_col = endColumn,
        hl_group = "Agda" .. decoration.kind,
        priority = decoration.kind == "Hole" and 111 or 110,
        strict = false,
      })
    end
  end
end

local function number(client, bufnr, result)
  vim.api.nvim_buf_clear_namespace(bufnr, numbers, 0, -1)
  for _, goal in ipairs(result and result.goals or {}) do
    local row, column = clients.bytes(client, bufnr, goal.range["end"])
    vim.api.nvim_buf_set_extmark(bufnr, numbers, row, column, {
      virt_text = { { "?" .. goal.id, "AgdaGoalNumber" } },
      virt_text_pos = "inline",
      strict = false,
    })
  end
end

function M.refresh(bufnr)
  if not config.isAgda(bufnr) then return end
  local client = clients.get(bufnr)
  if not client then return end
  local generation = (generations[bufnr] or 0) + 1
  generations[bufnr] = generation
  async.run(function()
    local tick = vim.api.nvim_buf_get_changedtick(bufnr)
    local err, found = async.request(client, "agda/decorations", { textDocument = clients.textDocument(bufnr) }, bufnr)
    if err then return end
    local result = config.options().goalNumbers and goals.request(client, bufnr) or nil
    if generations[bufnr] ~= generation or not vim.api.nvim_buf_is_valid(bufnr) then return end
    if vim.api.nvim_buf_get_changedtick(bufnr) ~= tick then
      return vim.defer_fn(function()
        if generations[bufnr] == generation then M.refresh(bufnr) end
      end, 200)
    end
    draw(client, bufnr, found or {})
    number(client, bufnr, result)
  end)
end

function M.start()
  clients.on("checked", function(_, bufnr) M.refresh(bufnr) end)
  clients.on("attached", M.refresh)
end

return M
