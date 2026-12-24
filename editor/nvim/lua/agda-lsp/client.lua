local async = require("agda-lsp.async")
local config = require("agda-lsp.config")
local versions = require("agda-lsp.versions")

local M = {}

M.name = "agda_lsp"

local listeners = { checked = {}, progress = {}, display = {}, attached = {}, detached = {}, answered = {} }

function M.on(event, listener)
  table.insert(listeners[event], listener)
end

local function emit(event, ...)
  for _, listener in ipairs(listeners[event]) do listener(...) end
end

function M.get(bufnr)
  return vim.lsp.get_clients({ bufnr = bufnr, name = M.name })[1]
end

function M.all()
  return vim.lsp.get_clients({ name = M.name })
end

function M.server(bufnr)
  local client = M.get(bufnr)
  return client and client.config.agdaServer
end

function M.textDocument(bufnr)
  return { uri = vim.uri_from_bufnr(bufnr) }
end

function M.position(client, bufnr, cursor)
  local line = vim.api.nvim_buf_get_lines(bufnr, cursor[1] - 1, cursor[1], false)[1] or ""
  return { line = cursor[1] - 1, character = vim.str_utfindex(line, client.offset_encoding, math.min(cursor[2], #line), false) }
end

function M.bytes(client, bufnr, position)
  local line = vim.api.nvim_buf_get_lines(bufnr, position.line, position.line + 1, false)[1] or ""
  return position.line, vim.str_byteindex(line, client.offset_encoding, position.character, false)
end

function M.text(client, bufnr, range)
  local fromLine, fromCol = M.bytes(client, bufnr, range.start)
  local toLine, toCol = M.bytes(client, bufnr, range["end"])
  local ok, lines = pcall(vim.api.nvim_buf_get_text, bufnr, fromLine, fromCol, toLine, toCol, {})
  return ok and table.concat(lines, "\n") or ""
end

local function heapArguments(settings)
  local limit = vim.trim(settings.server.maxHeap)
  if limit == "0" then return {} end
  if not limit:match("^%d+[KMGkmg]?$") then
    limit = math.max(1, math.floor(vim.uv.get_total_memory() / 2 / 2 ^ 30)) .. "G"
  end
  return { "+RTS", "-M" .. limit, "-RTS" }
end

local editRegions = {}

function M.trackEdit(bufnr)
  local tracked = { ns = vim.api.nvim_create_namespace("agda-lsp.edit") }
  vim.api.nvim_buf_clear_namespace(bufnr, tracked.ns, 0, -1)
  editRegions[bufnr] = tracked
  return tracked
end

function M.trackedRegion(bufnr, tracked)
  if not tracked.mark then return nil end
  local mark = vim.api.nvim_buf_get_extmark_by_id(bufnr, tracked.ns, tracked.mark, { details = true })
  if #mark == 0 then return nil end
  return { mark[1], mark[2] }, { mark[3].end_row, mark[3].end_col }
end

function M.untrackEdit(bufnr, tracked)
  if vim.api.nvim_buf_is_valid(bufnr) then vim.api.nvim_buf_clear_namespace(bufnr, tracked.ns, 0, -1) end
  if editRegions[bufnr] == tracked then editRegions[bufnr] = nil end
end

local function before(a, b)
  return a[1] < b[1] or (a[1] == b[1] and a[2] < b[2])
end

local function markEdits(client, bufnr, edits)
  local tracked = editRegions[bufnr]
  if not tracked or tracked.mark then return end
  local from, to
  for _, edit in ipairs(edits) do
    local start = { M.bytes(client, bufnr, edit.range.start) }
    local finish = { M.bytes(client, bufnr, edit.range["end"]) }
    if not from or before(start, from) then from = start end
    if not to or before(to, finish) then to = finish end
  end
  if not from then return end
  tracked.mark = vim.api.nvim_buf_set_extmark(bufnr, tracked.ns, from[1], from[2], {
    end_row = to[1],
    end_col = to[2],
    right_gravity = false,
    end_right_gravity = true,
  })
end

-- Neovim sends the first of several edits at once and the others after a delay, unless a request follows them (Client:request).
local function sendPendingChanges(client, bufnr)
  client:request("agda/decorations", { textDocument = M.textDocument(bufnr) }, function() end, bufnr)
end

local function applyEdit(_, params, context)
  local client = assert(vim.lsp.get_client_by_id(context.client_id))
  local edited = {}
  for _, change in ipairs(params.edit.documentChanges or {}) do
    if change.textDocument then
      local bufnr = vim.uri_to_bufnr(change.textDocument.uri)
      local version = change.textDocument.version
      if type(version) == "number" and (vim.lsp.util.buf_versions[bufnr] or 0) > version then
        return { applied = false, failureReason = "the document has changed since" }
      end
      if vim.api.nvim_buf_is_loaded(bufnr) then markEdits(client, bufnr, change.edits) end
      table.insert(edited, bufnr)
    end
  end
  local ok, reason = pcall(vim.lsp.util.apply_workspace_edit, params.edit, client.offset_encoding)
  for _, bufnr in ipairs(edited) do sendPendingChanges(client, bufnr) end
  return { applied = ok, failureReason = not ok and tostring(reason) or nil }
end

local function filetypeOf(bufnr)
  local filetype = vim.bo[bufnr].filetype
  return filetype == "agda-lib" or config.agdaFiletypes[filetype] == true
end

local restarting = {}
local watchers = {}

local function modified(path)
  local stat = vim.uv.fs_stat(path)
  return stat and stat.size > 0 and stat.mtime.sec .. "." .. stat.mtime.nsec or nil
end

local function watch(path)
  if watchers[path] then return end
  local watcher = assert(vim.uv.new_fs_event())
  local timer = assert(vim.uv.new_timer())
  local last = modified(path)
  watchers[path] = watcher
  watcher:start(vim.fs.dirname(path), {}, function(_, name)
    if name and name ~= vim.fs.basename(path) then return end
    timer:start(1000, 0, vim.schedule_wrap(function()
      local now = modified(path)
      if now == last then return end
      last = now
      if now or vim.fs.basename(path) == versions.fileName then M.restart() end
    end))
  end)
end

local function outside(client, file)
  for _, folder in ipairs(client.workspace_folders or {}) do
    if vim.fs.relpath(vim.uri_to_fname(folder.uri), file) then return false end
  end
  return true
end

local function clientConfig(root, settings, server)
  local base = vim.lsp.config[M.name] or vim.lsp.config["*"] or {}
  return vim.tbl_deep_extend("force", base, {
    name = M.name,
    cmd = vim.list_extend({ server.command }, heapArguments(settings)),
    cmd_env = server.env,
    root_dir = root,
    agdaServer = server,
    settings = config.serverSettings(root),
    commands = {
      ["agda.run"] = function(command, context)
        require("agda-lsp.commands").fromCodeAction(command.arguments[1], context.bufnr)
      end,
    },
    handlers = {
      ["workspace/applyEdit"] = applyEdit,
      ["agda/checked"] = function(_, params) emit("checked", params, vim.uri_to_bufnr(params.uri)) end,
      ["agda/progress"] = function(_, params) emit("progress", params, vim.uri_to_bufnr(params.uri)) end,
      ["agda/display"] = function(_, params) emit("display", params, vim.uri_to_bufnr(params.uri)) end,
    },
  })
end

local function sameServer(client, server)
  local running = client.config.agdaServer
  return client.name == M.name
    and not client:is_stopped()
    and not restarting[client.id]
    and running ~= nil
    and running.command == server.command
    and vim.deep_equal(running.env, server.env)
end

local function reusable(root, file, server)
  local inWorkingDirectory = vim.fs.relpath(vim.fn.getcwd(), file) ~= nil
  return function(client)
    return sameServer(client, server) and (client.config.root_dir == root or not inWorkingDirectory)
  end
end

local offered = {}

local function offerMissing(missing, root)
  if offered[missing.missing] then return end
  offered[missing.missing] = true
  local answer = async.select({ "Build it", "Choose another" }, { prompt = "There is no agda-lsp built for Agda " .. missing.label })
  if answer == "Build it" then M.build(missing.missing) end
  if answer == "Choose another" then require("agda-lsp.choose").run(root) end
end

function M.attach(bufnr)
  local file = vim.api.nvim_buf_get_name(bufnr)
  if vim.bo[bufnr].buftype ~= "" or file == "" or file:match("^%a[%w+.-]*://") then return end
  async.run(function()
    local root = config.root(bufnr)
    local settings = config.forRoot(root)
    local ok, server = pcall(versions.resolve, settings, vim.fs.dirname(file))
    if not ok then return vim.notify("agda-lsp: " .. tostring(server), vim.log.levels.ERROR) end
    if server.missing then return offerMissing(server, root) end
    if not vim.api.nvim_buf_is_valid(bufnr) or not filetypeOf(bufnr) or M.get(bufnr) then return end
    watch(vim.uv.fs_realpath(server.command) or server.command)
    watch(server.versionFile or vim.fs.joinpath(root, versions.fileName))
    vim.lsp.start(clientConfig(root, settings, server), { bufnr = bufnr, reuse_client = reusable(root, file, server) })
  end)
end

local function attachAll()
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(bufnr) and filetypeOf(bufnr) then M.attach(bufnr) end
  end
end

function M.restart()
  config.forget()
  offered = {}
  local running = vim.tbl_filter(function(client) return not restarting[client.id] end, vim.lsp.get_clients({ name = M.name, _uninitialized = true }))
  if #running == 0 then
    if next(restarting) == nil then attachAll() end
    return
  end
  for _, client in ipairs(running) do
    restarting[client.id] = true
    client:stop()
    vim.defer_fn(function()
      if vim.lsp.get_client_by_id(client.id) then client:stop(true) end
    end, 3000)
  end
  local function wait()
    for id in pairs(restarting) do
      if vim.lsp.get_client_by_id(id) then return vim.defer_fn(wait, 50) end
    end
    restarting = {}
    attachAll()
  end
  wait()
end

function M.sendSettings(root)
  local settings = config.serverSettings(root)
  for _, client in ipairs(M.all()) do
    if client.config.root_dir == root then
      client.settings = settings
      client:notify("workspace/didChangeConfiguration", { settings = settings })
    end
  end
end

function M.rootOf(bufnr)
  local client = M.get(bufnr)
  return client and client.config.root_dir or config.root(bufnr)
end

function M.build(id)
  local source = config.options().sourceDirectory
  if source == "" then source = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h:h:h") end
  source = vim.fn.expand(source)
  local script = vim.fs.joinpath(source, "scripts", "install.sh")
  if vim.fn.executable(script) ~= 1 then
    return vim.notify("agda-lsp: set sourceDirectory to the agda-lsp repository, to build a server from it", vim.log.levels.ERROR)
  end
  vim.cmd("botright 12new")
  vim.fn.jobstart({ script, "--agda", id, "--no-extension" }, {
    cwd = source,
    term = true,
    on_exit = function(_, code)
      if code == 0 then return M.restart() end
      vim.notify(("agda-lsp: building the server for Agda %s failed; its output is in the terminal window"):format(id), vim.log.levels.ERROR)
    end,
  })
end

local group = vim.api.nvim_create_augroup("agda-lsp.client", { clear = true })

vim.api.nvim_create_autocmd("LspAttach", {
  group = group,
  callback = function(event)
    local client = vim.lsp.get_client_by_id(event.data.client_id)
    if client and client.name == M.name then emit("attached", event.buf) end
  end,
})

vim.api.nvim_create_autocmd("LspDetach", {
  group = group,
  callback = function(event) emit("detached", event.buf, event.data.client_id) end,
})

vim.api.nvim_create_autocmd("LspRequest", {
  group = group,
  callback = function(event)
    if event.data.request.type == "complete" then emit("answered", event.data.client_id, event.data.request_id) end
  end,
})

vim.api.nvim_create_autocmd("BufWritePost", {
  group = group,
  callback = function(event)
    local client = filetypeOf(event.buf) and M.get(event.buf)
    if not client or not outside(client, vim.api.nvim_buf_get_name(event.buf)) then return end
    client:notify("workspace/didChangeWatchedFiles", {
      changes = { { uri = vim.uri_from_bufnr(event.buf), type = vim.lsp.protocol.FileChangeType.Changed } },
    })
  end,
})

return M
