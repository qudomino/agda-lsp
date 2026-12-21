local M = {}

local washes = {
  AgdaHole = { 0x50C878, 0.16 },
  AgdaUnsolvedMeta = { 0xFFD700, 0.28 },
  AgdaUnsolvedConstraint = { 0xFFD700, 0.28 },
  AgdaTerminationProblem = { 0xFFA07A, 0.35 },
  AgdaPositivityProblem = { 0xCD853F, 0.35 },
  AgdaCoverageProblem = { 0xF5DEB3, 0.35 },
  AgdaMissingDefinition = { 0xFF8C00, 0.30 },
  AgdaConfluenceProblem = { 0xFF69B4, 0.30 },
  AgdaInstanceProblem = { 0xBA55D3, 0.30 },
  AgdaCatchallClause = { 0xA0A0A0, 0.07 },
}

local links = {
  AgdaDeadcode = "DiagnosticUnnecessary",
  AgdaShadowingInTelescope = "DiagnosticUnnecessary",
  AgdaGoalNumber = "DiagnosticWarn",
  AgdaPanelFile = "Title",
  AgdaPanelHeading = "Title",
  AgdaPanelDim = "Comment",
  AgdaPanelHole = "DiagnosticWarn",
  AgdaPanelError = "DiagnosticError",
  AgdaPanelWarning = "DiagnosticWarn",
  AgdaPanelLink = "Underlined",
  ["@lsp.typemod.function.postulate.agda"] = "@function.builtin",
  ["@lsp.typemod.function.primitive.agda"] = "@function.builtin",
  ["@lsp.typemod.type.primitive.agda"] = "@type.builtin",
  ["@lsp.typemod.variable.generalizable.agda"] = "@variable.parameter",
}

local function blend(colour, alpha, base)
  local mixed = 0
  for _, unit in ipairs({ 0x10000, 0x100, 1 }) do
    local over, under = math.floor(colour / unit) % 256, math.floor(base / unit) % 256
    mixed = mixed + math.floor(over * alpha + under * (1 - alpha) + 0.5) * unit
  end
  return mixed
end

function M.define()
  local base = vim.api.nvim_get_hl(0, { name = "Normal", link = false }).bg
    or (vim.o.background == "light" and 0xFFFFFF or 0x1E1E1E)
  for group, wash in pairs(washes) do
    vim.api.nvim_set_hl(0, group, { bg = blend(wash[1], wash[2], base), default = true })
  end
  vim.api.nvim_set_hl(0, "AgdaCosmeticProblem", { underdotted = true, sp = 0xA0A0A0, default = true })
  for group, target in pairs(links) do
    vim.api.nvim_set_hl(0, group, { link = target, default = true })
  end
end

return M
