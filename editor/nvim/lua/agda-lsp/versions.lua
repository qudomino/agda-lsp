local async = require("agda-lsp.async")

local M = {}

M.fileName = ".agda-version"

function M.idOf(version)
  local commit = version:gsub("%-dirty$", ""):match("%-(%x+)$")
  if commit and #commit >= 7 then return commit:sub(1, 7) end
  return version
end

function M.findVersionFile(dir)
  local file = vim.fs.find(M.fileName, { path = dir, upward = true, type = "file" })[1]
  if not file then return nil end
  for line in io.lines(file) do
    local version = vim.trim(line)
    if version ~= "" then return { file = file, id = M.idOf(version) } end
  end
  error(file .. " is empty; write an Agda version or commit in it, such as 2.9.0", 0)
end

local function onPath(command)
  local found = vim.fn.exepath(vim.fn.expand(command))
  return found ~= "" and found or nil
end

local function installed(serverPath)
  local dirs = { vim.fs.joinpath(vim.env.HOME, ".local", "bin") }
  local resolved = onPath(serverPath)
  if resolved then table.insert(dirs, 1, vim.fs.dirname(resolved)) end
  local found = {}
  for _, dir in ipairs(dirs) do
    for name in vim.fs.dir(dir) do
      local id = name:match("^agda%-lsp%-(.+)$")
      if id and not found[id] then found[id] = vim.fs.joinpath(dir, name) end
    end
  end
  return found
end

local function isRelease(id)
  return id:match("^%d+%.%d+") ~= nil
end

function M.servers(serverPath)
  local groups = {}
  for id, path in pairs(installed(serverPath)) do
    local real = vim.uv.fs_realpath(path) or path
    groups[real] = groups[real] or {}
    table.insert(groups[real], { id = id, path = path })
  end
  local servers = {}
  for _, group in pairs(groups) do
    table.sort(group, function(a, b)
      if isRelease(a.id) ~= isRelease(b.id) then return isRelease(a.id) end
      return a.id < b.id
    end)
    local aliases = vim.tbl_map(function(s) return s.id end, vim.list_slice(group, 2))
    table.insert(servers, { id = group[1].id, path = group[1].path, aliases = aliases })
  end
  table.sort(servers, function(a, b)
    if isRelease(a.id) ~= isRelease(b.id) then return isRelease(a.id) end
    if isRelease(a.id) then return vim.version.gt(a.id, b.id) end
    return a.id < b.id
  end)
  return servers
end

function M.reported(command)
  local text = async.output(command)
  return text and text:match("Agda version (%S+)")
end

local function describe(executable)
  local version = M.reported({ executable, "--version" })
  if not version then return nil end
  local dataDir = vim.trim(async.output({ executable, "--print-agda-data-dir" }) or "")
  return { id = M.idOf(version), label = version, dataDir = dataDir ~= "" and dataDir or nil }
end

local function server(settings, id, label, dataDir, versionFile)
  local command = installed(settings.server.path)[id]
  if not command then return { missing = id, label = label } end
  local env = vim.deepcopy(settings.server.env)
  if dataDir and not env.Agda_datadir then env.Agda_datadir = dataDir end
  return { command = command, env = env, label = label, versionFile = versionFile }
end

function M.resolve(settings, dir)
  local executable = settings.agda ~= "" and vim.fn.expand(settings.agda) or nil
  local pinned = not settings.setInProject and M.findVersionFile(dir) or nil
  if pinned then
    local agda = executable and describe(executable)
    if agda and agda.id == pinned.id then return server(settings, pinned.id, agda.label, agda.dataDir, pinned.file) end
    return server(settings, pinned.id, pinned.id, nil, pinned.file)
  end
  if executable then
    local agda = describe(executable)
    if not agda then error(executable .. " --version does not say which Agda it is", 0) end
    if settings.agdaVersion == "" then return server(settings, agda.id, agda.label, agda.dataDir) end
    local release = agda.label:match("^[%d.]+") or agda.label
    return server(settings, settings.agdaVersion, release .. "-" .. settings.agdaVersion, agda.dataDir)
  end
  if settings.agdaVersion ~= "" then return server(settings, settings.agdaVersion, settings.agdaVersion) end
  local command = onPath(settings.server.path)
  if not command then error(settings.server.path .. " is not on the PATH: set server.path to the agda-lsp executable", 0) end
  return {
    command = command,
    env = vim.deepcopy(settings.server.env),
    label = M.reported({ command, "--agda", "--version" }) or "",
  }
end

return M
