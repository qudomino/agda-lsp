vim.api.nvim_create_user_command("Agda", function(command)
  local name = command.fargs[1]
  local expr = vim.trim(command.args:sub(#name + 1))
  require("agda-lsp").run(name, { expr = expr ~= "" and expr or nil, flag = command.bang or nil })
end, {
  nargs = "+",
  bang = true,
  desc = "Run an Agda command",
  complete = function(lead, line)
    if line:match("^%S*Agda!?%s+%S+%s") then return {} end
    return vim.tbl_filter(function(name) return vim.startswith(name, lead) end, require("agda-lsp.commands").names())
  end,
})
