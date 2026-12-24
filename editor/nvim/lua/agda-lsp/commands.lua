local async = require("agda-lsp.async")
local clients = require("agda-lsp.client")
local config = require("agda-lsp.config")
local goals = require("agda-lsp.goals")

local M = {}

-- agda-mode shows the results of these commands as they are when no prefix is given (agda2-mode.el, agda2-maybe-normalised-asis).
local asIsWithoutPrefix = { helperFunction = true, autoOne = true, autoAll = true, metas = true, solveAll = true }

local backends = { "GHC", "GHCNoMain", "JS", "LaTeX", "QuickLaTeX", "HTML" }

local movesToNewHole = {
  give = true,
  refineOrIntro = true,
  elaborateGive = true,
  intro = true,
  autoOne = true,
  makeCase = true,
}

local clientNames = { autoOne = "auto", solveOne = "solve", refineOrIntro = "refine" }

local slowAfter = 1000
local running = {}

local function finish(command, outcome)
  for i, other in ipairs(running) do
    if other == command then
      table.remove(running, i)
      command.timer:close()
      if command.slow then require("agda-lsp.panel").redraw() end
      return command.done(outcome)
    end
  end
end

local function send(at, params)
  return async.await(function(done)
    local command = { name = at.name, client = at.client, bufnr = at.bufnr, done = done, timer = assert(vim.uv.new_timer()) }
    table.insert(running, command)
    local sent, id = at.client:request("workspace/executeCommand", params, function(err, result)
      finish(command, { err = err and (err.message or tostring(err)), result = result ~= vim.NIL and result or nil })
    end, at.bufnr)
    if not sent then return finish(command, { err = "the server is not running" }) end
    command.id = id
    command.timer:start(slowAfter, 0, vim.schedule_wrap(function()
      if not vim.list_contains(running, command) then return end
      command.slow = true
      vim.notify(("Agda: running %s; :Agda cancel stops it"):format(command.name))
      require("agda-lsp.panel").dismissError()
      require("agda-lsp.panel").redraw()
    end))
  end)
end

-- Neovim does not call a request's handler when the server answers that the request was cancelled (vim.lsp.rpc, handle_body), but it reports that it was answered, before it calls the handler of any other answer.
clients.on("answered", function(client, id)
  for _, command in ipairs(running) do
    if command.client.id == client and command.id == id then
      return vim.schedule(function() finish(command, { cancelled = true }) end)
    end
  end
end)

clients.on("detached", function(bufnr, client)
  for _, command in ipairs(vim.list_slice(running)) do
    if command.client.id == client and command.bufnr == bufnr then
      command.client:cancel_request(command.id)
      finish(command, { err = command.name .. " did not finish, because the file was closed or the server stopped" })
    end
  end
end)

function M.slow()
  return vim.iter(running):filter(function(command) return command.slow end):map(function(command) return command.name end):totable()
end

function M.cancel()
  if #running == 0 then return vim.notify("No Agda command is running.") end
  for _, command in ipairs(running) do command.client:cancel_request(command.id) end
end

local function place()
  local win, bufnr = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
  if not config.isAgda(bufnr) then
    vim.notify("Run this in an Agda file.", vim.log.levels.WARN)
    return nil
  end
  local client = clients.get(bufnr)
  if not client then
    vim.notify("agda-lsp is not running for this file.", vim.log.levels.WARN)
    return nil
  end
  return { win = win, bufnr = bufnr, client = client, cursor = vim.api.nvim_win_get_cursor(win) }
end

local function run(at, command, args)
  local settings = config.forRoot(clients.rootOf(at.bufnr))
  require("agda-lsp.panel").open()
  local edited = movesToNewHole[command] and goals.expectNewHole(at.bufnr, at.win)
  local outcome = send(at, {
    command = "agda.run",
    arguments = {
      {
        uri = vim.uri_from_bufnr(at.bufnr),
        position = clients.position(at.client, at.bufnr, at.cursor),
        command = command,
        rewrite = args.rewrite or (asIsWithoutPrefix[command] and "AsIs") or settings.rewrite,
        computeMode = args.computeMode or settings.computeMode,
        expr = args.expr,
        backend = args.backend,
        flag = args.flag or false,
      },
    },
  })
  if outcome.err then vim.notify("agda-lsp: " .. outcome.err, vim.log.levels.ERROR) end
  if outcome.cancelled then
    vim.notify(("Agda: %s cancelled"):format(at.name))
    require("agda-lsp.panel").dismissError()
    require("agda-lsp.panel").refreshSoon()
  end
  if edited then edited(outcome.result ~= nil and outcome.result.edited == true) end
end

local function plain(command)
  return function(at, args) run(at, command, args) end
end

local function goalCommand(command, prompt)
  return function(at, args)
    if not args.expr and prompt and goals.holeText(at.client, at.bufnr, at.cursor) == "" then
      args.expr = async.input(prompt)
      if not args.expr then return end
    end
    run(at, command, args)
  end
end

local function goalOrTopLevel(inGoal, topLevel, prompt, emptyGoalPrompt)
  return function(at, args)
    local inside = goals.holeText(at.client, at.bufnr, at.cursor)
    if not args.expr and (inside == nil or (inside == "" and emptyGoalPrompt)) then
      args.expr = async.input(prompt)
      if not args.expr then return end
    end
    run(at, inside and inGoal or topLevel, args)
  end
end

local function inGoal(at)
  return goals.holeText(at.client, at.bufnr, at.cursor) ~= nil
end

local function setPrinting(option, value)
  return function(at) M.setPrinting(clients.rootOf(at.bufnr), option, value) end
end

local withClient = {
  load = plain("load"),
  metas = plain("metas"),
  constraints = plain("constraints"),
  version = plain("version"),
  solve = function(at, args)
    local here = inGoal(at)
    if args.prefix then
      args.rewrite = (here and { "Instantiated", "Normalised", "HeadNormal" } or { "Simplified", "Normalised", "HeadNormal" })[args.prefix]
    end
    run(at, here and "solveOne" or "solveAll", args)
  end,
  auto = function(at, args) run(at, inGoal(at) and "autoOne" or "autoAll", args) end,
  infer = goalOrTopLevel("infer", "inferToplevel", "Expression to infer the type of", true),
  compute = goalOrTopLevel("compute", "computeToplevel", "Expression to normalise", true),
  moduleContents = goalOrTopLevel("moduleContents", "moduleContentsToplevel", "Module name (empty for the current module)", false),
  whyInScope = goalOrTopLevel("whyInScope", "whyInScopeToplevel", "Name", true),
  searchAbout = function(at, args)
    args.expr = args.expr or async.input("Names and substrings to search for")
    if args.expr then run(at, "searchAbout", args) end
  end,
  compile = function(at, args)
    local default = config.forRoot(clients.rootOf(at.bufnr)).backend
    local others = vim.tbl_filter(function(backend) return backend ~= default end, backends)
    args.backend = args.expr or async.select({ default, unpack(others) }, { prompt = "Backend" })
    if not args.backend then return end
    args.expr = nil
    if vim.bo[at.bufnr].modified then
      vim.api.nvim_buf_call(at.bufnr, function() vim.cmd("silent write") end)
    end
    run(at, "compile", args)
  end,
  give = goalCommand("give", "Expression to give"),
  refine = goalCommand("refineOrIntro"),
  intro = goalCommand("intro"),
  elaborateGive = goalCommand("elaborateGive", "Expression to elaborate and give"),
  makeCase = goalCommand("makeCase", "Variables to split on (empty: introduce the arguments)"),
  helperFunction = goalCommand("helperFunction", "Application to make a helper function of"),
  goalType = goalCommand("goalType"),
  context = goalCommand("context"),
  goalTypeContext = goalCommand("goalTypeContext"),
  goalTypeContextInfer = goalCommand("goalTypeContextInfer", "Expression to infer the type of"),
  goalTypeContextCheck = goalCommand("goalTypeContextCheck", "Expression to check against the goal"),
  toggleImplicit = setPrinting("show-implicit"),
  toggleIrrelevant = setPrinting("show-irrelevant"),
  showImplicit = setPrinting("show-implicit", true),
  hideImplicit = setPrinting("show-implicit", false),
  showIrrelevant = setPrinting("show-irrelevant", true),
  hideIrrelevant = setPrinting("show-irrelevant", false),
  abort = function(at) async.request(at.client, "agda/abort", vim.empty_dict(), at.bufnr) end,
  checkProject = function(at)
    local err, result = async.request(at.client, "workspace/executeCommand", {
      command = "agda.checkProject",
      arguments = { { uri = vim.uri_from_bufnr(at.bufnr) } },
    }, at.bufnr)
    if err then return vim.notify("agda-lsp: " .. err, vim.log.levels.ERROR) end
    if not result then return end
    vim.notify(("Checked %d modules that are not open; %s"):format(
      result.modules,
      result.withProblems > 0 and result.withProblems .. " have errors or warnings (see vim.diagnostic.setqflist())." or "none has errors or warnings."
    ))
  end,
}

local function root()
  return clients.rootOf(require("agda-lsp.panel").source() or vim.api.nvim_get_current_buf())
end

local anywhere = {
  cancel = M.cancel,
  nextGoal = function() goals.jump(1) end,
  previousGoal = function() goals.jump(-1) end,
  restart = function() clients.restart() end,
  panel = function() require("agda-lsp.panel").toggle() end,
  hover = function() require("agda-lsp.hover").show() end,
  settings = function() async.run(M.settings, root()) end,
  setRewrite = function() async.run(M.chooseMode, root(), "rewrite", config.rewrites, "Normalisation for goals, contexts and types") end,
  setComputeMode = function() async.run(M.chooseMode, root(), "computeMode", config.computeModes, "Compute mode") end,
  chooseAgda = function() async.run(require("agda-lsp.choose").run, root()) end,
}

function M.names()
  local names = vim.list_extend(vim.tbl_keys(withClient), vim.tbl_keys(anywhere))
  table.sort(names)
  return names
end

function M.run(name, args)
  if anywhere[name] then return anywhere[name]() end
  if not withClient[name] then return vim.notify("agda-lsp: unknown command " .. name, vim.log.levels.ERROR) end
  local at = place()
  if not at then return end
  at.name = name
  async.run(withClient[name], at, vim.deepcopy(args or {}))
end

function M.fromCodeAction(argument, bufnr)
  if bufnr and bufnr ~= 0 and vim.api.nvim_get_current_buf() ~= bufnr then return end
  M.run(clientNames[argument.command] or argument.command)
end

function M.chooseMode(root, key, choices, prompt)
  local store = require("agda-lsp.store")
  local current = config.forRoot(root)[key]
  local pick = async.select(choices, {
    prompt = prompt,
    format_item = function(choice) return config.modeLabels[choice] .. (choice == current and " (current)" or "") end,
  })
  if not pick then return end
  store.set(root, key, pick)
  require("agda-lsp.panel").settingsChanged()
end

function M.setPrinting(root, option, value)
  local settings = config.forRoot(root)
  local printing = settings.chosenPrinting
  if value == nil then value = not settings.printing[option] end
  printing[option] = value
  require("agda-lsp.store").set(root, "printing", printing)
  clients.sendSettings(root)
  require("agda-lsp.panel").settingsChanged()
end

function M.settings(root)
  local settings = config.forRoot(root)
  local items = {
    { label = "Normalisation: " .. config.modeLabels[settings.rewrite], run = function() M.chooseMode(root, "rewrite", config.rewrites, "Normalisation") end },
    { label = "Compute mode: " .. config.modeLabels[settings.computeMode], run = function() M.chooseMode(root, "computeMode", config.computeModes, "Compute mode") end },
  }
  for _, option in ipairs(config.printingOptions) do
    table.insert(items, {
      label = ("[%s] %s"):format(settings.printing[option.name] and "x" or " ", option.label),
      run = function() M.setPrinting(root, option.name) end,
    })
  end
  local pick = async.select(items, { prompt = "Agda display settings", format_item = function(item) return item.label end })
  if pick then pick.run() end
end

return M
