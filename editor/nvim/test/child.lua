local M = {}
M.__index = M

local here = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h")

function M.workspace()
  local root = vim.uv.fs_realpath(vim.fn.tempname():match("^(.*)/")) .. "/agda-nvim-" .. vim.uv.hrtime()
  vim.fn.mkdir(root, "p")
  for name in vim.fs.dir(here .. "/../../../test/fixtures") do
    if name:match("%.agda$") or name:match("%.agda%-lib$") then
      assert(vim.uv.fs_copyfile(here .. "/../../../test/fixtures/" .. name, root .. "/" .. name))
    end
  end
  return root
end

function M.start(root, options)
  local job = vim.fn.jobstart({ vim.v.progpath, "--embed", "--headless", "-u", "NONE", "-i", "NONE", "-n" }, {
    rpc = true,
    cwd = root,
    env = { XDG_STATE_HOME = root .. "/state" },
  })
  local child = setmetatable({ job = job, root = root }, M)
  child:lua([[
    local plugin, options = ...
    vim.g.mapleader = " "
    vim.o.columns, vim.o.lines = 160, 50
    vim.opt.rtp:prepend(plugin)
    vim.cmd("filetype plugin on | syntax on | runtime! plugin/agda-lsp.lua")
    _G.notifications = {}
    vim.notify = function(text) table.insert(_G.notifications, text) end
    require("agda-lsp").setup(options)
  ]], vim.fn.fnamemodify(here, ":h"), options or vim.empty_dict())
  return child
end

function M:lua(code, ...)
  return vim.rpcrequest(self.job, "nvim_exec_lua", code, { ... })
end

-- Neovim takes <C-c> as an interrupt, not as part of a mapping, unless it is waiting for a key (:h map-CTRL-C).
function M:keys(keys)
  vim.wait(30)
  vim.rpcrequest(self.job, "nvim_input", keys)
end

function M:edit(name)
  self:lua("vim.cmd.edit(...)", self.root .. "/" .. name)
end

function M:text()
  return self:lua("return table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\\n')")
end

function M:panel()
  return self:lua([[
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      local buf = vim.api.nvim_win_get_buf(win)
      if vim.bo[buf].filetype == "agda-goals" then return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n") end
    end
    return ""
  ]])
end

function M:panelSize()
  local size = self:lua([[
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if vim.bo[vim.api.nvim_win_get_buf(win)].filetype == "agda-goals" then
        return { vim.api.nvim_win_get_width(win), vim.api.nvim_win_get_height(win) }
      end
    end
  ]])
  return size ~= vim.NIL and size or nil
end

function M:cursorOn(needle, extra)
  self:lua([[
    local needle, extra = ...
    vim.fn.cursor(1, 1)
    assert(vim.fn.search("\\V" .. vim.fn.escape(needle, "\\"), "cW") > 0, needle)
    local at = vim.api.nvim_win_get_cursor(0)
    vim.api.nvim_win_set_cursor(0, { at[1], at[2] + extra })
    vim.api.nvim_exec_autocmds("CursorMoved", {})
  ]], needle, extra or 0)
end

function M:waitFor(what, condition, timeout)
  local value
  local ok = vim.wait(timeout or 30000, function()
    value = condition()
    return value and true or false
  end, 50)
  if not ok then
    error(("timed out waiting for %s\n--- buffer\n%s\n--- panel\n%s\n--- notifications\n%s"):format(
      what, self:text(), self:panel(), vim.inspect(self:lua("return _G.notifications"))), 2)
  end
  return value
end

function M:waitPanel(pattern, plain)
  return self:waitFor("panel: " .. pattern, function()
    local text = self:panel()
    return text:find(pattern, 1, plain ~= false) and text
  end)
end

function M:stop()
  pcall(vim.rpcrequest, self.job, "nvim_command", "qall!")
  vim.fn.jobwait({ self.job }, 5000)
end

return M
