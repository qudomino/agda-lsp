local M = {}

local function path()
  return vim.fs.joinpath(vim.fn.stdpath("state"), "agda-lsp.json")
end

local function read()
  local file = io.open(path(), "r")
  if not file then return {} end
  local text = file:read("*a")
  file:close()
  local ok, decoded = pcall(vim.json.decode, text)
  return ok and type(decoded) == "table" and decoded or {}
end

function M.get(root)
  return read()[root] or {}
end

function M.set(root, key, value)
  local all = read()
  all[root] = all[root] or {}
  all[root][key] = value
  if next(all[root]) == nil then all[root] = nil end
  vim.fn.mkdir(vim.fs.dirname(path()), "p")
  local file = assert(io.open(path(), "w"))
  file:write(vim.json.encode(next(all) and all or vim.empty_dict()))
  file:close()
end

return M
