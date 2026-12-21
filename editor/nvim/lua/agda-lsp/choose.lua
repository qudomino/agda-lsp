local async = require("agda-lsp.async")
local clients = require("agda-lsp.client")
local config = require("agda-lsp.config")
local store = require("agda-lsp.store")
local versions = require("agda-lsp.versions")

local M = {}

local function use(root, agdaVersion, agda)
  store.set(root, "agdaVersion", agdaVersion)
  store.set(root, "agda", agda)
end

local function write(file, id)
  vim.fn.writefile({ id }, file)
end

function M.run(root)
  local settings = config.forRoot(root)
  local bufnr = vim.iter(vim.api.nvim_list_bufs()):find(function(b) return clients.get(b) ~= nil and clients.rootOf(b) == root end)
  local current = bufnr and clients.server(bufnr) or nil
  local found, pinned = pcall(versions.findVersionFile, root)
  local versionFile = current and current.versionFile
    or (not settings.setInProject and found and pinned and pinned.file)
    or nil
  local items = {
    {
      label = "Match an agda executable…",
      run = function()
        local path = async.await(function(done) vim.ui.input({ prompt = "agda executable: ", completion = "file" }, done) end)
        if path and path ~= "" then use(root, nil, path) end
      end,
    },
  }
  for _, server in ipairs(versions.servers(settings.server.path)) do
    local release = not server.id:match("^%d+%.%d+") and versions.reported({ server.path, "--agda", "--version" })
    local label = release and ("Agda %s in development, commit %s"):format(release:match("^[%d.]+") or release, server.id) or "Agda " .. server.id
    if #server.aliases > 0 then label = label .. " (also commit " .. table.concat(server.aliases, ", ") .. ")" end
    table.insert(items, {
      label = label,
      run = function()
        if versionFile then write(versionFile, server.id) else use(root, server.id, nil) end
      end,
    })
  end
  table.insert(items, { label = "Default", run = function() use(root, nil, nil) end })
  if current and not versionFile and current.label ~= "" then
    local file = vim.fs.joinpath(root, versions.fileName)
    local id = versions.idOf(current.label)
    table.insert(items, {
      label = ("Pin Agda %s in %s"):format(id, vim.fn.fnamemodify(file, ":~")),
      run = function()
        write(file, id)
        use(root, nil, nil)
      end,
    })
  end
  local pick = async.select(items, {
    prompt = current and "Agda version (in use: " .. current.label .. ")" or "Agda version",
    format_item = function(item) return item.label end,
  })
  if not pick then return end
  pick.run()
  clients.restart()
end

return M
