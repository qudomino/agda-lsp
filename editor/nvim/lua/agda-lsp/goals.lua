local async = require("agda-lsp.async")
local clients = require("agda-lsp.client")

local M = {}

function M.request(client, bufnr, cursor, rewrite)
  local err, result = async.request(client, "agda/goals", {
    textDocument = clients.textDocument(bufnr),
    position = cursor and clients.position(client, bufnr, cursor) or nil,
    rewrite = rewrite,
  }, bufnr)
  if err or not result then return nil end
  if result.current == vim.NIL then result.current = nil end
  return result
end

function M.holeText(client, bufnr, cursor)
  local goals = M.request(client, bufnr, cursor)
  for _, goal in ipairs(goals and goals.goals or {}) do
    if goal.id == goals.current then
      local text = clients.text(client, bufnr, goal.range)
      return vim.trim(text:match("^{!(.*)!}$") or "")
    end
  end
  return nil
end

local function before(a, b)
  return a[1] < b[1] or (a[1] == b[1] and a[2] < b[2])
end

local function inside(client, bufnr, goal)
  local line, column = clients.bytes(client, bufnr, goal.range.start)
  local text = clients.text(client, bufnr, goal.range)
  local skipped = text:match("^{! ") and 3 or text:match("^{!") and 2 or 0
  return { line, column + skipped }
end

local function moveTo(win, position)
  vim.api.nvim_win_call(win, function() vim.cmd("normal! m'") end)
  vim.api.nvim_win_set_cursor(win, { position[1] + 1, position[2] })
  vim.api.nvim_win_call(win, function() vim.cmd("normal! zv") end)
end

function M.jump(direction)
  local win, bufnr = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
  local client = clients.get(bufnr)
  if not client then return end
  async.run(function()
    local cursor = vim.api.nvim_win_get_cursor(win)
    local goals = M.request(client, bufnr, cursor)
    if not goals or #goals.goals == 0 then return vim.notify("This document has no goals.") end
    local at = { cursor[1] - 1, cursor[2] }
    local sorted = {}
    for _, goal in ipairs(goals.goals) do
      table.insert(sorted, {
        goal = goal,
        from = { clients.bytes(client, bufnr, goal.range.start) },
        to = { clients.bytes(client, bufnr, goal.range["end"]) },
      })
    end
    table.sort(sorted, function(a, b) return before(a.from, b.from) end)
    local target
    if direction > 0 then
      for _, candidate in ipairs(sorted) do
        if before(at, candidate.from) then
          target = candidate
          break
        end
      end
      target = target or sorted[1]
    else
      for _, candidate in ipairs(sorted) do
        if before(candidate.to, at) then target = candidate end
      end
      target = target or sorted[#sorted]
    end
    if vim.api.nvim_win_get_buf(win) == bufnr then moveTo(win, inside(client, bufnr, target.goal)) end
  end)
end

local lastChecked = {}
local pending = {}

local function finish(bufnr)
  local move = pending[bufnr]
  pending[bufnr] = nil
  if move then clients.untrackEdit(bufnr, move.tracked) end
end

local function attempt(bufnr)
  local move = pending[bufnr]
  if not move or not move.edited then return end
  if (lastChecked[bufnr] or -1) < (vim.lsp.util.buf_versions[bufnr] or 0) then return end
  async.run(function()
    local client = clients.get(bufnr)
    if not client then return finish(bufnr) end
    local goals = M.request(client, bufnr)
    if pending[bufnr] ~= move then return end
    if not vim.api.nvim_win_is_valid(move.win) or vim.api.nvim_get_current_win() ~= move.win or vim.api.nvim_win_get_buf(move.win) ~= bufnr then
      return finish(bufnr)
    end
    if (lastChecked[bufnr] or -1) < (vim.lsp.util.buf_versions[bufnr] or 0) then return end
    local from, to = clients.trackedRegion(bufnr, move.tracked)
    if not goals or not goals.loaded or not from then return finish(bufnr) end
    local first
    for _, goal in ipairs(goals.goals) do
      local start = { clients.bytes(client, bufnr, goal.range.start) }
      if not before(start, from) and before(start, to) then
        if not vim.startswith(clients.text(client, bufnr, goal.range), "{!") then return end
        if not first or before(start, first.start) then first = { start = start, goal = goal } end
      end
    end
    finish(bufnr)
    if first then moveTo(move.win, inside(client, bufnr, first.goal)) end
  end)
end

function M.expectNewHole(bufnr, win)
  finish(bufnr)
  local move = { win = win, tracked = clients.trackEdit(bufnr) }
  pending[bufnr] = move
  return function(edited)
    if pending[bufnr] ~= move then return end
    if not edited then return finish(bufnr) end
    move.edited = true
    attempt(bufnr)
  end
end

clients.on("checked", function(params, bufnr)
  lastChecked[bufnr] = params.version
  attempt(bufnr)
end)

clients.on("attached", function(bufnr)
  lastChecked[bufnr] = nil
end)

return M
