local store = require("agda-lsp.store")

local M = {}

M.rewrites = { "AsIs", "Instantiated", "HeadNormal", "Simplified", "Normalised" }
M.computeModes = { "DefaultCompute", "HeadCompute", "IgnoreAbstract", "UseShowInstance" }

M.modeLabels = {
  AsIs = "as is",
  Instantiated = "instantiated",
  HeadNormal = "head normal",
  Simplified = "simplified",
  Normalised = "normalised",
  DefaultCompute = "default",
  HeadCompute = "head normal",
  IgnoreAbstract = "ignoring abstract",
  UseShowInstance = "with show instances",
}

M.printingOptions = {
  { name = "show-implicit", label = "Implicit arguments", default = false },
  { name = "show-irrelevant", label = "Irrelevant arguments", default = false },
  { name = "show-identity-substitutions", label = "All arguments of metavariables", default = false },
  { name = "print-pattern-synonyms", label = "Pattern synonyms, unexpanded", default = true },
  { name = "postfix-projections", label = "Projections after their argument", default = true },
}

M.agdaFiletypes = {
  agda = true,
  ["lagda-md"] = true,
  ["lagda-tex"] = true,
  ["lagda-rst"] = true,
  ["lagda-org"] = true,
  ["lagda-typ"] = true,
  ["lagda-tree"] = true,
}

local defaults = {
  server = { path = "agda-lsp", env = {}, maxHeap = "" },
  agda = "",
  agdaVersion = "",
  agdaArgs = {},
  checkOn = "edit",
  debounce = 300,
  checkWhileTyping = true,
  rewrite = "Simplified",
  computeMode = "DefaultCompute",
  backend = "GHC",
  keybindings = true,
  prefixKey = "<leader>u",
  goalNumbers = true,
  decorations = { hidden = {} },
  panel = { auto = true, position = "right", size = 0.3 },
  sourceDirectory = "",
  projectSettings = nil,
}

local options = vim.deepcopy(defaults)

function M.setup(given)
  options = vim.tbl_deep_extend("force", vim.deepcopy(defaults), given or {})
end

function M.options()
  return options
end

function M.isAgda(bufnr)
  return vim.api.nvim_buf_is_valid(bufnr) and M.agdaFiletypes[vim.bo[bufnr].filetype] == true
end

function M.root(bufnr)
  local file = vim.api.nvim_buf_get_name(bufnr)
  return vim.fs.root(file, { ".agda-version", ".git" })
    or vim.fs.root(file, function(name) return name:match("%.agda%-lib$") ~= nil end)
    or vim.fs.dirname(file)
end

local projects = {}

local function project(root)
  if not projects[root] then projects[root] = options.projectSettings and options.projectSettings(root) or {} end
  return projects[root]
end

function M.forget()
  projects = {}
end

function M.forRoot(root)
  local own = project(root)
  local chosen = store.get(root)
  local settings = vim.tbl_deep_extend("force", options, own)
  local pinned = own.agda ~= nil or own.agdaVersion ~= nil or chosen.agda ~= nil or chosen.agdaVersion ~= nil
  settings.agdaVersion = chosen.agdaVersion or (not chosen.agda and own.agdaVersion) or (not chosen.agda and options.agdaVersion) or ""
  settings.agda = chosen.agda or own.agda or options.agda
  if (chosen.agdaVersion and not chosen.agda) or (own.agdaVersion and not own.agda and not chosen.agda) then settings.agda = "" end
  settings.setInProject = pinned
  settings.rewrite = chosen.rewrite or settings.rewrite
  settings.computeMode = chosen.computeMode or settings.computeMode
  settings.chosenPrinting = chosen.printing or {}
  settings.printing = {}
  for _, option in ipairs(M.printingOptions) do
    local value = settings.chosenPrinting[option.name]
    if value == nil then value = option.default end
    settings.printing[option.name] = value
  end
  return settings
end

function M.serverSettings(root)
  local settings = M.forRoot(root)
  local printing = settings.chosenPrinting
  return {
    ["agda-lsp"] = {
      debounce = settings.debounce,
      checkWhileTyping = settings.checkWhileTyping,
      agdaArgs = settings.agdaArgs,
      checkOn = settings.checkOn,
      printing = next(printing) and printing or vim.empty_dict(),
    },
  }
end

return M
