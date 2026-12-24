local async = require("agda-lsp.async")
local clients = require("agda-lsp.client")
local config = require("agda-lsp.config")
local goals = require("agda-lsp.goals")
local navigate = require("agda-lsp.navigate")
local Canvas = require("agda-lsp.render")

local M = {}

local namespace = vim.api.nvim_create_namespace("agda-lsp.panel")

local buffer
local canvas
local view
local display
local progress = {}
local source
local closedByUser = {}

local function windowIn(tab)
  if not buffer or not vim.api.nvim_buf_is_valid(buffer) then return nil end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab or 0)) do
    if vim.api.nvim_win_get_buf(win) == buffer then return win end
  end
  return nil
end

local function isGoalList(response)
  return response.kind == "DisplayInfo" and response.info and response.info.kind == "AllGoalsWarnings"
end

local function isGoalDisplay(response)
  if response.kind ~= "DisplayInfo" or not response.info then return false end
  local info = response.info
  if info.kind == "Context" then return true end
  local kind = info.kind == "GoalSpecific" and info.goalInfo and info.goalInfo.kind
  return kind == "GoalType" or kind == "CurrentGoal"
end

local function goalDisplay(shown)
  if not shown or shown.kind ~= "Responses" or shown.goal == nil or shown.goal == vim.NIL then return nil end
  return vim.iter(shown.responses):any(isGoalDisplay) and shown or nil
end

local function isError(shown)
  if shown.kind == "Failure" then return true end
  return vim.iter(shown.responses or {}):any(function(response)
    return response.kind == "DisplayInfo" and response.info ~= nil and response.info.kind == "Error"
  end)
end

local function goalOf(shown)
  return shown.goal ~= vim.NIL and shown.goal or nil
end

local function tags(shown)
  local value = shown.rewrite or shown.computeMode
  local found = {}
  if value then table.insert(found, config.modeLabels[value] or value) end
  if display and display.shown == shown and display.outdated then table.insert(found, "earlier text") end
  return #found > 0 and table.concat(found, "  ") or nil
end

local function heading(title, tag)
  canvas:gap():write(title, "AgdaPanelHeading")
  if tag then canvas:write("  " .. tag, "AgdaPanelDim") end
  canvas:fresh()
end

local function renderResponse(response)
  canvas:fresh()
  if response.rendered then
    canvas:segments(response.rendered.segments)
  elseif response.kind == "RunningInfo" then
    canvas:linked(response.message or "", "AgdaPanelDim")
  elseif response.kind == "Mimer" then
    canvas:write(response.solution and "Solution: " .. response.solution or "No solution found.")
  else
    canvas:write(vim.inspect(response.info or response))
  end
end

local function withoutGoalLabel(response)
  local segments = response.rendered and response.rendered.segments
  if not segments or not segments[1] or segments[1].role ~= "label" or segments[1].text ~= "Goal:" then return response end
  local rest = vim.list_slice(segments, 2)
  if rest[1] and not rest[1].role and not rest[1].table then
    rest[1] = vim.tbl_extend("force", rest[1], { text = (rest[1].text:gsub("^%s+", "")) })
  end
  return vim.tbl_extend("force", response, { rendered = { title = response.rendered.title, segments = rest } })
end

local function renderGoal()
  local current, goal = view.goals, view.goal
  if goal and goal.error then return canvas:gap():write(goal.error, "AgdaPanelError") end
  if goal and goal.pending then return canvas:gap():write("Waiting for Agda…", "AgdaPanelDim") end
  if current.unchecked then
    local message = current.checking and "Waiting for Agda…" or "Not checked yet: load the file (C-c C-l)."
    return canvas:gap():write(message, "AgdaPanelDim")
  end
  if not goal or not goal.responses then
    return canvas:gap():write(#current.goals > 0 and "The cursor is not in a goal." or "No goals.", "AgdaPanelDim")
  end
  local asked = display and display.bufnr == view.bufnr and goalDisplay(display.shown)
  local shown = asked and asked.goal == goal.goal and asked or goal
  canvas:gap():write("Goal ", "AgdaPanelHeading"):write("?" .. goal.goal, "AgdaPanelHole")
  local tag = tags(shown)
  if tag then canvas:write("  " .. tag, "AgdaPanelDim") end
  canvas:fresh()
  if #shown.responses == 0 then canvas:write("Nothing to show.", "AgdaPanelDim") end
  for _, response in ipairs(shown.responses) do renderResponse(withoutGoalLabel(response)) end
end

local function renderRow(name, entry, range)
  canvas:fresh()
  local row, column = canvas:position()
  if name then
    canvas:write(name, "AgdaPanelHole"):write(" : ", "AgdaPanelDim")
    canvas.indent = (" "):rep(vim.fn.strdisplaywidth(name) + 3)
  end
  if entry.segments and #entry.segments > 0 then canvas:segments(entry.segments) else canvas:write(entry.type) end
  canvas.indent = ""
  if not range then return end
  canvas:write(("  %d"):format(range.start.line + 1), "AgdaPanelDim")
  local endRow, endColumn = canvas:position()
  table.insert(canvas.actions, 1, { from = { row, column }, to = { endRow, endColumn }, range = range, wholeLine = true })
end

local function renderLists()
  local others = vim.tbl_filter(function(goal) return goal.id ~= view.goals.current end, view.goals.goals)
  if #others > 0 then heading(view.goals.current and "Other goals" or "Goals") end
  for _, goal in ipairs(others) do renderRow("?" .. goal.id, goal, goal.range) end
  local metas = view.goals.metas or {}
  if #metas > 0 then heading("Unsolved metas") end
  for _, meta in ipairs(metas) do
    renderRow(meta.typed and meta.name or nil, meta, meta.range ~= vim.NIL and meta.range or nil)
  end
end

local function renderProblems()
  local seen = {}
  for _, problem in ipairs(view.goals.diagnostics or {}) do
    local range = problem.range ~= vim.NIL and problem.range or nil
    local key = vim.inspect({ problem.severity, problem.message, range })
    if not seen[key] then
      if next(seen) == nil then heading("Errors and warnings") else canvas:fresh() end
      seen[key] = true
      local highlight = problem.severity == "SevError" and "AgdaPanelError" or "AgdaPanelWarning"
      if range then
        canvas:write(("%d:%d"):format(range.start.line + 1, range.start.character + 1), highlight, { range = range }):write(" ")
      end
      canvas:linked(problem.message)
    end
  end
end

local function renderOutput()
  if not display or display.bufnr ~= view.bufnr or goalDisplay(display.shown) then return end
  local shown = display.shown
  if shown.kind == "Failure" then
    heading("Output")
    return canvas:write(shown.message, "AgdaPanelError")
  end
  local title = shown.command
  for _, response in ipairs(shown.responses) do
    if response.rendered then
      title = response.rendered.title
      break
    end
  end
  heading(title, tags(shown))
  if #shown.responses == 0 then canvas:write(shown.edited and "Done." or "Agda had nothing to show.", "AgdaPanelDim") end
  for _, response in ipairs(shown.responses) do renderResponse(response) end
end

local function renderRunning()
  local names = require("agda-lsp.commands").slow()
  if #names == 0 then return end
  heading("Running", ":Agda cancel stops it")
  for _, name in ipairs(names) do canvas:fresh():write(name, "AgdaPanelDim") end
end

local function status()
  local current = view.goals
  if current.checking then return "checking" end
  if current.unchecked then return "not checked" end
  if current.outdated then return "changed" end
  return current.loaded and "checked" or "has errors"
end

local function render()
  local win = windowIn()
  if not win then return end
  canvas = Canvas.new(vim.api.nvim_win_get_width(win))
  if view and vim.api.nvim_buf_is_valid(view.bufnr) then
    local state = status()
    canvas:write(vim.fs.basename(vim.api.nvim_buf_get_name(view.bufnr)), "AgdaPanelFile")
    canvas:write("  " .. state, state == "has errors" and "AgdaPanelError" or "AgdaPanelDim")
    renderRunning()
    local running = progress[view.bufnr]
    if running and #running.lines > 0 then
      heading("Checking")
      canvas:write(table.concat(vim.list_slice(running.lines, math.max(#running.lines - 11, 1)), "\n"), "AgdaPanelDim")
    end
    renderGoal()
    renderLists()
    renderProblems()
    renderOutput()
  else
    canvas:write("No Agda file.", "AgdaPanelDim")
  end
  canvas:finish()
  vim.api.nvim_win_call(win, function()
    local saved = vim.fn.winsaveview()
    vim.bo[buffer].modifiable = true
    vim.api.nvim_buf_set_lines(buffer, 0, -1, false, canvas.lines)
    vim.bo[buffer].modifiable = false
    canvas:highlight(buffer, namespace)
    vim.fn.winrestview(saved)
  end)
end

M.redraw = render

local function sourceWindow()
  local win = vim.api.nvim_get_current_win()
  if config.isAgda(vim.api.nvim_win_get_buf(win)) and vim.api.nvim_win_get_config(win).relative == "" then
    source = win
  elseif not source or not vim.api.nvim_win_is_valid(source) or not config.isAgda(vim.api.nvim_win_get_buf(source)) then
    source = nil
    for _, other in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if config.isAgda(vim.api.nvim_win_get_buf(other)) then source = other end
    end
  end
  return source
end

function M.source()
  local win = sourceWindow()
  return win and vim.api.nvim_win_get_buf(win)
end

local generation = 0

local function refresh()
  if not windowIn() then return end
  local win = sourceWindow()
  if not win then return render() end
  local bufnr = vim.api.nvim_win_get_buf(win)
  local client = clients.get(bufnr)
  if not view or view.bufnr ~= bufnr then
    view = { bufnr = bufnr, goals = { goals = {}, checking = true, unchecked = true } }
    render()
  end
  if not client then return end
  generation = generation + 1
  local mine = generation
  async.run(function()
    local cursor = vim.api.nvim_win_get_cursor(win)
    local rewrite = config.forRoot(clients.rootOf(bufnr)).rewrite
    local position = clients.position(client, bufnr, cursor)
    local found = goals.request(client, bufnr, cursor, rewrite)
    if not found or mine ~= generation then return end
    local goal
    if found.current then
      local err
      err, goal = async.request(client, "agda/goal", { textDocument = clients.textDocument(bufnr), position = position, rewrite = rewrite }, bufnr)
      if err or mine ~= generation then return end
    end
    view = { bufnr = bufnr, goals = found, goal = goal }
    local asked = display and goalDisplay(display.shown)
    if asked and (display.bufnr ~= bufnr or not goal or goal.goal ~= asked.goal) then display = nil end
    if display and display.bufnr == bufnr and isError(display.shown) and goalOf(display.shown) ~= found.current then display = nil end
    render()
  end)
end

local timer = assert(vim.uv.new_timer())

function M.refreshSoon()
  timer:start(100, 0, vim.schedule_wrap(refresh))
end

function M.settingsChanged()
  if display and goalDisplay(display.shown) then display = nil end
  M.refreshSoon()
end

local function act()
  local at = vim.api.nvim_win_get_cursor(0)
  local action = canvas and (canvas:actionAt(at[1] - 1, at[2]) or canvas:lineAction(at[1] - 1))
  local win = sourceWindow()
  if not action or not win or not view then return end
  local client, bufnr = clients.get(view.bufnr), view.bufnr
  if not client then return end
  vim.api.nvim_set_current_win(win)
  if action.definition then
    navigate.definition(client, bufnr, action.definition)
  elseif action.place then
    navigate.place(action.place)
  elseif action.range then
    navigate.show(client, { uri = vim.uri_from_bufnr(bufnr), range = action.range })
  end
end

local function describe()
  local at = vim.api.nvim_win_get_cursor(0)
  local action = canvas and canvas:actionAt(at[1] - 1, at[2])
  local client = view and clients.get(view.bufnr)
  if action and action.definition and client then navigate.describe(client, view.bufnr, action.definition) end
end

local function dismiss()
  display = nil
  render()
end

function M.dismissError()
  if display and isError(display.shown) then dismiss() end
end

local followed = {}

local function edited(_, bufnr)
  if not display or display.bufnr ~= bufnr or display.outdated then return end
  if isError(display.shown) then display = nil else display.outdated = true end
  vim.schedule(render)
end

local function followEdits(bufnr)
  if followed[bufnr] then return end
  followed[bufnr] = vim.api.nvim_buf_attach(bufnr, false, {
    on_lines = edited,
    on_reload = edited,
    on_detach = function() followed[bufnr] = nil end,
  })
end

local function createBuffer()
  buffer = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buffer, "agda://goals")
  vim.bo[buffer].buftype = "nofile"
  vim.bo[buffer].bufhidden = "hide"
  vim.bo[buffer].swapfile = false
  vim.bo[buffer].modifiable = false
  vim.bo[buffer].filetype = "agda-goals"
  local function map(keys, run, desc)
    for _, lhs in ipairs(keys) do vim.keymap.set("n", lhs, run, { buffer = buffer, nowait = true, desc = "Agda: " .. desc }) end
  end
  map({ "<CR>", "gd", "<2-LeftMouse>" }, act, "go to the item under the cursor")
  map({ "K", "gh" }, describe, "type of the name under the cursor")
  map({ "s" }, function() require("agda-lsp.commands").run("settings") end, "display settings")
  map({ "x" }, dismiss, "dismiss the output")
  map({ "q" }, M.close, "close the goals panel")
end

local function onTheRight()
  return config.options().panel.position ~= "bottom"
end

local function screen()
  return onTheRight() and vim.o.columns or vim.o.lines
end

local function extentOf(win)
  return onTheRight() and vim.api.nvim_win_get_width(win) or vim.api.nvim_win_get_height(win)
end

local function extentFor(size)
  if size < 1 then return math.max(1, math.floor(screen() * size + 0.5)) end
  return math.min(size, math.floor(screen() / 2))
end

local function sizeOfTab()
  return vim.t.agdaPanel and vim.t.agdaPanel.size or config.options().panel.size
end

local function rememberSize(win, size)
  local known = { size = size, extent = extentOf(win), screen = screen() }
  vim.t.agdaPanel = known
  return known
end

local function followScreen()
  local win = windowIn()
  if not win then return end
  local known, size = vim.t.agdaPanel, sizeOfTab()
  if not known then
    rememberSize(win, size)
    return
  end
  if known.screen == screen() then return end
  if onTheRight() then
    vim.api.nvim_win_set_width(win, extentFor(size))
  else
    vim.api.nvim_win_set_height(win, extentFor(size))
  end
  rememberSize(win, size)
end

local function onResized()
  local win = windowIn()
  if not win or not vim.list_contains(vim.v.event.windows, win) then return end
  local known, extent = vim.t.agdaPanel or rememberSize(win, sizeOfTab()), extentOf(win)
  local alone = vim.fn.winlayout()[1] == "leaf"
  if known.screen == screen() and known.extent ~= extent and not alone then
    rememberSize(win, known.size < 1 and extent / screen() or extent)
  end
  render()
end

function M.open()
  local tab = vim.api.nvim_get_current_tabpage()
  closedByUser[tab] = nil
  if windowIn() then return end
  if not buffer or not vim.api.nvim_buf_is_valid(buffer) then createBuffer() end
  local right = onTheRight()
  local size = sizeOfTab()
  local extent = extentFor(size)
  local win = vim.api.nvim_open_win(buffer, false, {
    split = right and "right" or "below",
    win = -1,
    width = right and extent or nil,
    height = not right and extent or nil,
  })
  for name, value in pairs({
    number = false,
    relativenumber = false,
    signcolumn = "no",
    foldcolumn = "0",
    foldenable = false,
    spell = false,
    list = false,
    wrap = true,
    linebreak = true,
    breakindent = true,
    breakindentopt = "shift:2",
    winfixwidth = right,
    winfixheight = not right,
    winfixbuf = true,
  }) do
    vim.api.nvim_set_option_value(name, value, { win = win, scope = "local" })
  end
  rememberSize(win, size)
  render()
  M.refreshSoon()
end

function M.close()
  local win = windowIn()
  if not win then return end
  closedByUser[vim.api.nvim_get_current_tabpage()] = true
  if #vim.api.nvim_tabpage_list_wins(0) > 1 then vim.api.nvim_win_close(win, true) end
end

function M.toggle()
  if windowIn() then M.close() else M.open() end
end

local function followWindows()
  if not config.options().panel.auto then return end
  local shown = false
  local others = 0
  local win = windowIn()
  for _, other in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if other ~= win and vim.api.nvim_win_get_config(other).relative == "" then
      others = others + 1
      shown = shown or config.isAgda(vim.api.nvim_win_get_buf(other))
    end
  end
  if shown and not win and not closedByUser[vim.api.nvim_get_current_tabpage()] then
    M.open()
  elseif win and not shown and others > 0 then
    vim.api.nvim_win_close(win, true)
  end
end

local function quitWithLastWindow()
  local win = windowIn()
  local current = vim.api.nvim_get_current_win()
  if not win or win == current or vim.api.nvim_win_get_config(current).relative ~= "" then return end
  for _, other in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if other ~= win and other ~= current and vim.api.nvim_win_get_config(other).relative == "" then return end
  end
  vim.api.nvim_win_close(win, true)
end

local function copyHelper(shown)
  if shown.name ~= "helperFunction" then return end
  for _, response in ipairs(shown.responses or {}) do
    if response.rendered then
      local text = table.concat(vim.tbl_map(function(segment) return segment.text end, response.rendered.segments))
      vim.fn.setreg('"', vim.trim(text))
      pcall(vim.fn.setreg, "+", vim.trim(text))
      return vim.notify("The helper function's type is in the clipboard and the unnamed register.")
    end
  end
end

local function showDisplay(params, bufnr)
  local shown = params.display
  copyHelper(shown)
  if shown.kind == "Loaded" then
    display = nil
  elseif shown.kind == "Responses" and shown.edited then
    shown.responses = vim.tbl_filter(function(response) return not isGoalList(response) end, shown.responses)
    display = #shown.responses > 0 and { bufnr = bufnr, shown = shown } or nil
  else
    local outdated = shown.kind == "Responses" and (vim.lsp.util.buf_versions[bufnr] or 0) > shown.version
    display = { bufnr = bufnr, shown = shown, outdated = outdated }
  end
  render()
end

local function onChecked(_, bufnr)
  if display and display.bufnr == bufnr then
    local shown = display.shown
    local goalList = shown.kind == "Responses" and #shown.responses > 0 and vim.iter(shown.responses):all(isGoalList)
    if goalList or goalDisplay(shown) then display = nil end
  end
  if bufnr == M.source() then M.refreshSoon() end
end

local function onProgress(params, bufnr)
  local running = progress[bufnr]
  if params.done then
    if running and running.version ~= params.version then return end
    progress[bufnr] = nil
  elseif params.message then
    if not running or running.version ~= params.version then
      running = { version = params.version, lines = {} }
      progress[bufnr] = running
    end
    table.insert(running.lines, params.message)
    if #running.lines > 200 then table.remove(running.lines, 1) end
  end
  if view and view.bufnr == bufnr then render() end
end

function M.start()
  clients.on("checked", onChecked)
  clients.on("progress", onProgress)
  clients.on("display", showDisplay)
  clients.on("attached", M.refreshSoon)
  clients.on("attached", followEdits)
  local group = vim.api.nvim_create_augroup("agda-lsp.panel", { clear = true })
  vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI" }, {
    group = group,
    callback = function(event)
      if config.isAgda(event.buf) then M.refreshSoon() end
    end,
  })
  vim.api.nvim_create_autocmd({ "BufWinEnter", "WinEnter", "TabEnter", "WinClosed", "FileType" }, {
    group = group,
    callback = function(event)
      if event.buf == buffer then return end
      vim.schedule(followWindows)
      if config.isAgda(event.buf) then M.refreshSoon() end
    end,
  })
  vim.api.nvim_create_autocmd("QuitPre", { group = group, callback = quitWithLastWindow })
  vim.api.nvim_create_autocmd({ "VimResized", "TabEnter" }, { group = group, callback = followScreen })
  vim.api.nvim_create_autocmd("WinResized", { group = group, callback = onResized })
end

return M
