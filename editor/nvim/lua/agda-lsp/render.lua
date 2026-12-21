local Canvas = {}
Canvas.__index = Canvas

function Canvas.new(width)
  return setmetatable({ lines = { "" }, marks = {}, actions = {}, indent = "", width = width }, Canvas)
end

function Canvas:position()
  return #self.lines - 1, #self.lines[#self.lines]
end

function Canvas:write(text, highlight, action)
  local fromRow, fromCol = self:position()
  for i, piece in ipairs(vim.split(text, "\n", { plain = true })) do
    if i > 1 then
      table.insert(self.lines, piece ~= "" and self.indent .. piece or "")
    else
      if self.lines[#self.lines] == "" and piece ~= "" and #self.lines > 1 and self.indent ~= "" then piece = self.indent .. piece end
      self.lines[#self.lines] = self.lines[#self.lines] .. piece
    end
  end
  local toRow, toCol = self:position()
  if fromRow == toRow and fromCol == toCol then return self end
  if highlight then table.insert(self.marks, { fromRow, fromCol, toRow, toCol, highlight }) end
  if action then table.insert(self.actions, vim.tbl_extend("error", { from = { fromRow, fromCol }, to = { toRow, toCol } }, action)) end
  return self
end

function Canvas:fresh()
  if self.lines[#self.lines] ~= "" then table.insert(self.lines, "") end
  return self
end

function Canvas:gap()
  while #self.lines > 1 and self.lines[#self.lines] == "" and self.lines[#self.lines - 1] == "" do table.remove(self.lines) end
  self:fresh()
  if #self.lines > 1 and self.lines[#self.lines - 1] ~= "" then table.insert(self.lines, "") end
  return self
end

local function plainText(segments)
  return table.concat(vim.tbl_map(function(segment) return segment.text or "" end, segments))
end

local function highlightOf(segment)
  if not segment.type then return nil end
  local groups = { ("@lsp.type.%s.agda"):format(segment.type) }
  for _, modifier in ipairs(segment.modifiers or {}) do
    table.insert(groups, ("@lsp.typemod.%s.%s.agda"):format(segment.type, modifier))
  end
  return groups
end

local function placeAt(text, init)
  local best
  for _, pattern in ipairs({
    "()([^%s:()%[%]\"]+%.agda):(%d+)%.(%d+)()",
    "()([^%s:()%[%]\"]+%.lagda):(%d+)%.(%d+)()",
    "()([^%s:()%[%]\"]+%.lagda%.%a+):(%d+)%.(%d+)()",
  }) do
    local from, file, line, column, to = text:match(pattern, init)
    if from and (not best or from < best.from) then
      local range = text:match("^%-%d+%.%d+()", to) or text:match("^%-%d+()", to)
      best = { from = from, to = range or to, file = file, line = tonumber(line), column = tonumber(column) }
    end
  end
  return best
end

function Canvas:linked(text, highlight)
  local at = 1
  while true do
    local place = placeAt(text, at)
    if not place then break end
    self:write(text:sub(at, place.from - 1), highlight)
    self:write(text:sub(place.from, place.to - 1), "AgdaPanelLink", { place = place })
    at = place.to
  end
  return self:write(text:sub(at), highlight)
end

function Canvas:rows(rows)
  local limit = math.floor(self.width * 0.4)
  local column = 0
  for _, row in ipairs(rows) do
    local width = vim.fn.strdisplaywidth(plainText(row[1]))
    if width <= limit then column = math.max(column, width) end
  end
  local outer = self.indent
  for _, row in ipairs(rows) do
    self:fresh()
    self:segments(row[1])
    local _, written = self:position()
    local width = vim.fn.strdisplaywidth(self.lines[#self.lines]:sub(#outer + 1, written))
    self:write((" "):rep(math.max(column - width, 0) + 1))
    self:write(plainText(row[2]) .. " ", "AgdaPanelDim")
    self.indent = outer .. (" "):rep(column + 3)
    self:segments(row[3])
    self.indent = outer
  end
  return self
end

function Canvas:segments(segments)
  local afterHeading = false
  for _, segment in ipairs(segments) do
    if segment.role == "heading" then
      self:fresh():write(segment.text, "AgdaPanelHeading"):fresh()
      afterHeading = true
    elseif segment.table then
      self:fresh():rows(segment.table)
      table.insert(self.lines, "")
      afterHeading = false
    else
      local text = afterHeading and segment.text:gsub("^\n", "") or segment.text
      afterHeading = false
      if segment.role == "label" then
        self:write(text, "AgdaPanelDim")
      elseif segment.definition then
        self:write(text, highlightOf(segment), { definition = segment.definition })
      else
        self:linked(text, highlightOf(segment))
      end
    end
  end
  return self
end

function Canvas:finish()
  while #self.lines > 1 and self.lines[#self.lines] == "" do table.remove(self.lines) end
  return self
end

function Canvas:highlight(bufnr, namespace)
  vim.api.nvim_buf_clear_namespace(bufnr, namespace, 0, -1)
  for _, mark in ipairs(self.marks) do
    if mark[1] < #self.lines then
      vim.api.nvim_buf_set_extmark(bufnr, namespace, mark[1], mark[2], {
        end_row = math.min(mark[3], #self.lines - 1),
        end_col = mark[3] < #self.lines and mark[4] or #self.lines[#self.lines],
        hl_group = mark[5],
        strict = false,
      })
    end
  end
end

function Canvas:actionAt(row, column)
  for i = #self.actions, 1, -1 do
    local action = self.actions[i]
    local after = row > action.from[1] or (row == action.from[1] and column >= action.from[2])
    local before = row < action.to[1] or (row == action.to[1] and column < action.to[2])
    if after and before then return action end
  end
  return nil
end

function Canvas:lineAction(row)
  for _, action in ipairs(self.actions) do
    if action.wholeLine and row >= action.from[1] and row <= action.to[1] then return action end
  end
  return nil
end

return Canvas
