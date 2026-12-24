local config = require("agda-lsp.config")

local M = {}

M.chords = {
  { "<C-c><C-l>", "load" },
  { "<C-c><C-Space>", "give" },
  { "<C-c><C-r>", "refine" },
  { "<C-c><C-m>", "elaborateGive" },
  { "<C-c><CR>", "elaborateGive" },
  { "<C-c><C-c>", "makeCase" },
  { "<C-c><C-a>", "auto" },
  { "<C-c><C-s>", "solve" },
  { "<C-c><C-h>", "helperFunction" },
  { "<C-c><C-t>", "goalType" },
  { "<C-c><C-e>", "context" },
  { "<C-c><C-,>", "goalTypeContext" },
  { "<C-c><C-.>", "goalTypeContextInfer" },
  { "<C-c><C-;>", "goalTypeContextCheck" },
  { "<C-c><C-d>", "infer" },
  { "<C-c><C-n>", "compute" },
  { "<C-c><C-o>", "moduleContents" },
  { "<C-c><C-z>", "searchAbout" },
  { "<C-c><C-w>", "whyInScope" },
  { "<C-c><C-?>", "metas" },
  { "<C-c><C-S-/>", "metas" },
  { "<C-c><C-S-?>", "metas" },
  { "<C-c><C-=>", "constraints" },
  { "<C-c><C-f>", "nextGoal" },
  { "<C-c><C-b>", "previousGoal" },
  { "<C-c><C-x><C-c>", "compile" },
  { "<C-c><C-x><C-h>", "toggleImplicit" },
  { "<C-c><C-x><C-i>", "toggleIrrelevant" },
  { "<C-c><C-x><Tab>", "toggleIrrelevant" },
  { "<C-c><C-x><C-n>", "setRewrite" },
  { "<C-c><C-x><C-a>", "abort" },
  { "<C-c><C-x><C-r>", "restart" },
}

local function rewrites(...)
  return vim.tbl_map(function(rewrite) return { rewrite = rewrite } end, { ... })
end

local instantiatedFirst = rewrites("Instantiated", "Normalised", "HeadNormal")
local simplifiedFirst = rewrites("Simplified", "Normalised", "HeadNormal")
local forced = { { flag = true }, { flag = true }, { flag = true } }

M.prefixed = {
  constraints = instantiatedFirst,
  searchAbout = instantiatedFirst,
  elaborateGive = instantiatedFirst,
  goalType = instantiatedFirst,
  context = instantiatedFirst,
  infer = instantiatedFirst,
  goalTypeContext = instantiatedFirst,
  goalTypeContextInfer = instantiatedFirst,
  goalTypeContextCheck = instantiatedFirst,
  moduleContents = instantiatedFirst,
  metas = simplifiedFirst,
  auto = simplifiedFirst,
  helperFunction = simplifiedFirst,
  solve = { { prefix = 1 }, { prefix = 2 }, { prefix = 3 } },
  compute = { { computeMode = "IgnoreAbstract" }, { computeMode = "UseShowInstance" }, { computeMode = "HeadCompute" } },
  give = forced,
  refine = forced,
}

local count = 0

local function clear()
  if count == 0 then return end
  count = 0
  vim.api.nvim_echo({ { "" } }, false, {})
end

local listening = false

local function listen()
  if listening then return end
  listening = true
  local prefix = vim.keycode(config.options().prefixKey)
  local chord = vim.keycode("<C-c>")
  vim.on_key(function(_, typed)
    if count == 0 or not typed or typed == "" or typed == prefix or vim.startswith(typed, chord) then return end
    vim.schedule(clear)
  end, vim.api.nvim_create_namespace("agda-lsp.prefix"))
end

function M.map(bufnr)
  local options = config.options()
  if not options.keybindings then return end
  if vim.api.nvim_buf_call(bufnr, function() return vim.fn.maparg("K", "n") end) == "" then
    vim.keymap.set("n", "K", function() require("agda-lsp").hover() end, { buffer = bufnr, silent = true, desc = "Agda: hover" })
  end
  for _, chord in ipairs(M.chords) do
    local lhs, command = chord[1], chord[2]
    vim.keymap.set({ "n", "i" }, lhs, function()
      local variants = M.prefixed[command]
      local args = count > 0 and variants and variants[count] or nil
      clear()
      require("agda-lsp.commands").run(command, args)
    end, { buffer = bufnr, silent = true, desc = "Agda: " .. command })
  end
  if options.prefixKey and options.prefixKey ~= "" then
    listen()
    vim.keymap.set("n", options.prefixKey, function()
      count = math.min(count + 1, 3)
      vim.api.nvim_echo({ { ("C-u "):rep(count) } }, false, {})
    end, { buffer = bufnr, silent = true, desc = "Agda: C-u for the next command" })
  end
end

return M
