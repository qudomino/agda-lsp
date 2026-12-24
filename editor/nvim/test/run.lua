local here = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h")
package.path = here .. "/?.lua;" .. here .. "/../lua/?.lua;" .. here .. "/../lua/?/init.lua;" .. package.path

local Child = require("child")
local Canvas = require("agda-lsp.render")
local versions = require("agda-lsp.versions")

local failures = 0
local only = _G.arg and _G.arg[1]

local function test(name, body)
  if only and not name:find(only, 1, true) then return end
  local ok, err = xpcall(body, debug.traceback)
  print((ok and "ok   " or "FAIL ") .. name .. (ok and "" or "\n" .. tostring(err)))
  if not ok then failures = failures + 1 end
end

local function equal(expected, actual, message)
  if not vim.deep_equal(expected, actual) then
    error(("%s\nexpected: %s\nactual: %s"):format(message or "not equal", vim.inspect(expected), vim.inspect(actual)), 2)
  end
end

local function contains(text, part)
  if not text:find(part, 1, true) then error(("%q does not contain %q"):format(text, part), 2) end
end

local function withChild(options, body)
  local child = Child.start(Child.workspace(), options)
  local ok, err = xpcall(body, debug.traceback, child)
  child:stop()
  vim.fn.delete(child.root, "rf")
  if not ok then error(err, 0) end
end

local function readJson(path)
  return vim.json.decode(table.concat(vim.fn.readfile(here .. "/../../vscode/" .. path), "\n"))
end

test("keywords are those of the VS Code grammar", function()
  local expected = {}
  for _, rule in ipairs(readJson("syntaxes/agda.tmLanguage.json").patterns) do
    if rule.name == "keyword.other.agda" then expected = vim.split(rule.match:match("%)%(([%w|-]+)%)"), "|") end
  end
  local actual = {}
  for _, line in ipairs(vim.fn.readfile(here .. "/../syntax/agda.vim")) do
    local words = line:match("^syntax keyword agdaKeyword (.*)$")
    if words then actual = vim.split(words, " ") end
  end
  table.sort(expected)
  table.sort(actual)
  equal(expected, actual)
end)

test("a commit is taken from the version an agda reports", function()
  equal("bb9e13d", versions.idOf("2.9.0-bb9e13d"))
  equal("bb9e13d", versions.idOf("2.9.0-bb9e13d42-dirty"))
  equal("2.9.0", versions.idOf("2.9.0"))
end)

test("rows are aligned by display width, and their continuation lines indented", function()
  local cell = function(text) return { { text = text } } end
  local canvas = Canvas.new(80):segments({ { text = "", table = { { cell("𝔸"), cell(":"), cell("A →\nB") }, { cell("name"), cell(":"), cell("C") } } } }):finish()
  equal({ "𝔸    : A →", "       B", "name : C" }, canvas.lines)
end)

test("a location that Agda prints is a link", function()
  local canvas = Canvas.new(80):linked("at /a/B.lagda.md:3.4-7, here"):finish()
  equal({ "at /a/B.lagda.md:3.4-7, here" }, canvas.lines)
  local place = canvas:actionAt(0, 5).place
  equal({ "/a/B.lagda.md", 3, 4 }, { place.file, place.line, place.column })
  equal(nil, canvas:actionAt(0, 24))
end)

test("every chord of the VS Code extension runs the same command", function()
  withChild({ server = { path = "/bin/cat" } }, function(child)
    child:lua([[
      _G.ran = {}
      require("agda-lsp.commands").run = function(name, args) table.insert(_G.ran, { name, args or vim.empty_dict() }) end
      require("agda-lsp.client").attach = function() end
    ]])
    child:edit("Goals.agda")
    local special = { ["ctrl+shift+/"] = "<C-?>", ["ctrl+space"] = "<C-Space>" }
    local function vimKeys(key)
      return (key:gsub("%S+", function(part) return special[part] or "<C-" .. part:sub(6) .. ">" end):gsub(" ", ""))
    end
    local function ran(keys)
      child:lua("_G.ran = {}")
      child:keys(keys)
      return child:waitFor(keys, function()
        local got = child:lua("return _G.ran")
        return got[1]
      end, 2000)
    end
    local seen = 0
    for _, binding in ipairs(readJson("package.json").contributes.keybindings) do
      if not vim.startswith(binding.key, "ctrl+u") then
        seen = seen + 1
        local command = binding.command:match("^agda%-lsp%.(.*)$")
        equal({ command, vim.empty_dict() }, ran(vimKeys(binding.key)), binding.key)
        child:keys("i")
        equal({ command, vim.empty_dict() }, ran(vimKeys(binding.key)), "insert mode " .. binding.key)
        child:keys("<Esc>")
      end
    end
    assert(seen > 25)
    equal({ "goalTypeContext", { rewrite = "Instantiated" } }, ran(" u<C-c><C-,>"))
    equal({ "goalTypeContext", { rewrite = "Normalised" } }, ran(" u u<C-c><C-,>"))
    equal({ "goalTypeContext", { rewrite = "HeadNormal" } }, ran(" u u u<C-c><C-,>"))
    equal({ "goalTypeContext", vim.empty_dict() }, ran("<C-c><C-,>"), "a prefix applies to one command")
    equal({ "metas", { rewrite = "Simplified" } }, ran(" u<C-c><C-?>"))
    equal({ "compute", { computeMode = "UseShowInstance" } }, ran(" u u<C-c><C-n>"))
    equal({ "refine", { flag = true } }, ran(" u<C-c><C-r>"))
    child:keys(" u")
    vim.wait(100)
    child:keys("l")
    vim.wait(100)
    equal({ "goalTypeContext", vim.empty_dict() }, ran("<C-c><C-,>"), "another key cancels the prefix")
  end)
end)

test("K shows the coloured hover, unless the user mapped it or turned the keys off", function()
  local function mapping(options, before)
    local description
    withChild(options, function(child)
      child:lua([[require("agda-lsp.client").attach = function() end]])
      child:lua(before or "")
      child:edit("Goals.agda")
      description = child:lua([[return vim.fn.maparg("K", "n", false, true).desc or ""]])
    end)
    return description
  end
  equal("Agda: hover", mapping())
  equal("", mapping({ keybindings = false }))
  equal("mine", mapping(nil, [[vim.keymap.set("n", "K", "k", { desc = "mine" })]]))
  equal("mine", mapping(nil, [[
    vim.api.nvim_create_autocmd("FileType", {
      pattern = "agda",
      callback = function() vim.keymap.set("n", "K", "k", { buffer = 0, desc = "mine" }) end,
    })
  ]]))
  withChild(nil, function(child)
    child:edit("Goals.agda")
    child:waitPanel("?3 : ℕ")
    child:cursorOn("double n = {!")
    child:keys("K")
    child:waitFor("the coloured hover", function()
      return child:lua([[
        for _, win in ipairs(vim.api.nvim_list_wins()) do
          local buf = vim.api.nvim_win_get_buf(win)
          if vim.b[buf].agdaHover then return vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1]:find("ℕ → ℕ", 1, true) ~= nil end
        end
      ]])
    end)
  end)
end)

test("a question leaves the message line once it is answered", function()
  withChild(nil, function(child)
    local function messageLine()
      return vim.trim(child:lua([[
        vim.cmd.redraw()
        local cells = {}
        for column = 1, vim.o.columns do cells[column] = vim.fn.screenstring(vim.o.lines, column) end
        return table.concat(cells)
      ]]))
    end
    child:lua([[
      local async = require("agda-lsp.async")
      vim.schedule(function() async.run(function() _G.answer = async.input("Variables") end) end)
    ]])
    child:keys("n<CR>")
    child:waitFor("the answer", function() return child:lua("return _G.answer") == "n" end)
    equal("", messageLine())
  end)
end)

test("literate files and library files have their own filetypes and syntax", function()
  withChild({ server = { path = "/bin/cat" } }, function(child)
    child:lua([[require("agda-lsp.client").attach = function() end]])
    local files = {
      ["A.lagda.md"] = { "lagda-md", { "where", "```agda", "module A where", "```", "where" } },
      ["A.lagda"] = { "lagda-tex", { "where", "\\begin{code}", "module A where", "\\end{code}", "where" } },
      ["A.lagda.tex"] = { "lagda-tex", { "where", "\\begin{code}", "module A where", "\\end{code}", "where" } },
      ["A.lagda.typ"] = { "lagda-typ", { "where", "```agda", "module A where", "```", "where" } },
      ["A.lagda.org"] = { "lagda-org", { "where", "#+begin_src agda2", "module A where", "#+end_src", "where" } },
      ["A.lagda.rst"] = { "lagda-rst", { "where", "code::", "  module A where", "", "where" } },
      ["A.lagda.tree"] = { "lagda-tree", { "where", "\\agda{", "module A where", "}", "where" } },
    }
    for name, expected in pairs(files) do
      vim.fn.writefile(expected[2], child.root .. "/" .. name)
      child:edit(name)
      equal(expected[1], child:lua("return vim.bo.filetype"), name)
      local groups = child:lua([[
        local function at(line)
          local column = vim.fn.getline(line):find("where")
          return vim.fn.synIDattr(vim.fn.synID(line, column, 1), "name")
        end
        return { at(1), at(3), at(5) }
      ]])
      equal("agdaKeyword", groups[2], name)
      assert(groups[1] ~= "agdaKeyword" and groups[3] ~= "agdaKeyword", name .. " colours prose as code")
    end
    child:edit("fixtures.agda-lib")
    equal("agda-lib", child:lua("return vim.bo.filetype"))
  end)
end)

test("the panel follows the cursor and lists the goals", function()
  withChild(nil, function(child)
    child:edit("Goals.agda")
    contains(child:waitPanel("?3 : ℕ"), "The cursor is not in a goal.")
    child:cursorOn("{! m + zero", 4)
    local panel = child:waitPanel("Goal ?2")
    contains(panel, "m : ℕ")
    contains(panel, "Other goals")
    child:keys("<C-c><C-.>")
    child:waitPanel("Have: ℕ")
  end)
end)

test("the display settings change what the panel shows, and are kept", function()
  withChild(nil, function(child)
    child:edit("Norm.agda")
    child:cursorOn("{! !}", 3)
    child:waitPanel("Goal ?0  simplified")
    child:keys(" u<C-c><C-,>")
    child:waitPanel("Goal ?0  instantiated")
    child:lua([[vim.ui.select = function(items, _, done) done("AsIs") end]])
    child:keys("<C-c><C-x><C-n>")
    child:waitPanel("Goal ?0  as is\nT two")
    child:keys(" u u<C-c><C-,>")
    child:waitPanel("Goal ?0  normalised\nℕ")
    local root = child:lua([[return require("agda-lsp.client").rootOf(0)]])
    equal("AsIs", child:lua([[return require("agda-lsp.config").forRoot(...).rewrite]], root))
    child:keys("<C-c><C-x><C-h>")
    child:waitFor("implicit arguments", function()
      return child:lua([[return require("agda-lsp.config").forRoot(...).printing["show-implicit"] ]], root)
    end)
  end)
end)

test("case split moves into the first new hole, and the next command works there", function()
  withChild(nil, function(child)
    child:edit("Goals.agda")
    child:waitPanel("?3 : ℕ")
    child:cursorOn("double n = {!", 13)
    child:keys("<C-c><C-c>")
    child:waitFor("a prompt", function() return vim.rpcrequest(child.job, "nvim_get_mode").mode == "c" end)
    child:keys("n<CR>")
    child:waitFor("the clauses", function() return child:text():find("double (suc n) = {! !}", 1, true) end)
    child:waitFor("the cursor in the first hole", function()
      return vim.deep_equal({ 6, 17 }, child:lua("return vim.api.nvim_win_get_cursor(0)"))
    end)
    child:lua([[vim.ui.input = function(_, done) done("zero") end]])
    child:keys("<C-c><C-Space>")
    child:waitFor("the given term", function() return child:text():find("double zero = zero", 1, true) end)
  end)
end)

test("goal movement goes through the holes in order", function()
  withChild(nil, function(child)
    child:edit("Goals.agda")
    child:waitPanel("?3 : ℕ")
    child:waitFor("the hole for ?", function() return child:text():find("pred n = {! !}", 1, true) end)
    local function at(row, keys)
      child:keys(keys)
      child:waitFor("line " .. row, function() return child:lua("return vim.fn.line('.')") == row end)
    end
    at(6, "<C-c><C-f>")
    at(9, "<C-c><C-f>")
    at(6, "<C-c><C-b>")
    at(15, "<C-c><C-b>")
    at(6, "<C-c><C-f>")
  end)
end)

test("holes, problems and goal numbers are drawn, and names coloured", function()
  withChild(nil, function(child)
    child:edit("Problems.agda")
    child:waitPanel("Errors and warnings")
    child:waitFor("decorations", function()
      local groups = child:lua([[
        local groups = {}
        for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(0, -1, 0, -1, { details = true })) do
          groups[mark[4].hl_group or (mark[4].virt_text and mark[4].virt_text[1][1]) or ""] = true
        end
        return groups
      ]])
      return groups.AgdaHole and groups.AgdaTerminationProblem and groups["?0"]
    end)
    child:cursorOn("P : Set")
    child:waitFor("a semantic token", function()
      return vim.iter(child:lua("return vim.lsp.semantic_tokens.get_at_pos() or {}")):any(function(token)
        return token.type == "function" and token.modifiers.postulate
      end)
    end)
  end)
end)

test("the panel's items lead to their places", function()
  withChild(nil, function(child)
    child:edit("Goals.agda")
    child:cursorOn("{! m + zero", 4)
    child:waitPanel("Goal ?2")
    local function press(needle, extra, keys)
      child:lua([[
        for _, win in ipairs(vim.api.nvim_list_wins()) do
          if vim.bo[vim.api.nvim_win_get_buf(win)].filetype == "agda-goals" then vim.api.nvim_set_current_win(win) end
        end
      ]])
      child:cursorOn(needle, extra)
      child:keys(keys)
    end
    press("?3 :", 0, "<CR>")
    child:waitFor("goal 3", function() return child:lua("return { vim.fn.expand('%:t'), vim.fn.line('.') }")[2] == 15 end)
    child:cursorOn("{! m + zero", 4)
    child:waitPanel("Goal ?2")
    press("m : ℕ", 4, "K")
    child:waitFor("the description", function()
      return child:lua([[
        for _, win in ipairs(vim.api.nvim_list_wins()) do
          if vim.api.nvim_win_get_config(win).relative ~= "" then return vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, 1, false)[1] end
        end
      ]]) == "Nat.ℕ : Set"
    end)
    press("m : ℕ", 4, "<CR>")
    child:waitFor("the definition", function()
      return vim.deep_equal({ "Nat.agda", 3 }, child:lua("return { vim.fn.expand('%:t'), vim.fn.line('.') }"))
    end)
    equal(1, child:lua("return #vim.lsp.get_clients()"))
  end)
end)

test("a failed command is reported, and a code action asks for its input", function()
  withChild(nil, function(child)
    child:edit("Goals.agda")
    child:waitPanel("?3 : ℕ")
    child:keys("<C-c><C-t>")
    child:waitPanel("there is no goal here")
    child:cursorOn("double n = {!", 13)
    child:lua([[
      vim.ui.input = function(_, done) done("n") end
      vim.lsp.buf.code_action({ apply = true, filter = function(action) return action.title == "Case split" end })
    ]])
    child:waitFor("the clauses", function() return child:text():find("double (suc n) = {! !}", 1, true) end)
  end)
end)

local function notified(child, text)
  return child:waitFor("notification: " .. text, function()
    return vim.iter(child:lua("return _G.notifications")):any(function(notification) return notification:find(text, 1, true) ~= nil end)
  end)
end

test("a command that runs long is named with the way to cancel it, and cancelling it shows no error", function()
  withChild(nil, function(child)
    child:edit("Slow.agda")
    child:waitPanel("Slow.agda  checked")
    child:lua([[require("agda-lsp").run("compute", { expr = "fib 5" })]])
    child:waitPanel("Normal form")
    vim.wait(1200)
    equal({}, child:lua("return _G.notifications"), "a quick command is not announced")
    child:lua([[require("agda-lsp").run("compute", { expr = "fib 40" })]])
    notified(child, "running compute; :Agda cancel stops it")
    contains(child:panel(), "Running  :Agda cancel stops it\ncompute")
    child:lua([[require("agda-lsp").run("cancel")]])
    notified(child, "compute cancelled")
    child:waitFor("a panel without the command", function() return not child:panel():find("Running", 1, true) end)
    child:lua([[require("agda-lsp").run("infer", { expr = "fib" })]])
    child:waitPanel("Nat → Nat")
    child:lua([[
      _G.notifications = {}
      require("agda-lsp").run("compute", { expr = "fib 40" })
    ]])
    child:keys("<C-c><C-x><C-a>")
    notified(child, "compute cancelled")
    equal(nil, child:panel():find("aborted", 1, true))
  end)
end)

test("an error leaves the panel once it is out of date, and a result is then marked", function()
  withChild(nil, function(child)
    child:edit("Goals.agda")
    child:waitPanel("?3 : ℕ")
    local function fail()
      child:cursorOn("{! m + zero", 4)
      child:waitPanel("Goal ?2")
      child:lua([[require("agda-lsp").run("infer", { expr = "nothing" })]])
      child:waitPanel("Not in scope")
    end
    local function gone(what)
      child:waitFor("no error after " .. what, function() return not child:panel():find("Not in scope", 1, true) end)
    end
    fail()
    child:cursorOn("m + zero", 0)
    vim.wait(400)
    contains(child:panel(), "Not in scope")
    child:cursorOn("double n = {!", 13)
    gone("a move to another goal")
    fail()
    child:lua("vim.api.nvim_buf_set_lines(0, 1, 1, false, { '' })")
    vim.wait(50)
    equal(nil, child:panel():find("Not in scope", 1, true), "an edit removes the error at once")
    fail()
    child:lua([[require("agda-lsp").run("compute", { expr = "m" })]])
    gone("the next command")
    contains(child:waitPanel("Normal form"), "Normal form  default\nm")
    child:lua("vim.api.nvim_buf_set_lines(0, 1, 1, false, { '' })")
    contains(child:waitPanel("earlier text"), "Normal form  default  earlier text\nm")
    child:waitPanel("Goals.agda  checked")
    contains(child:panel(), "Normal form  default  earlier text\nm")
    child:lua([[require("agda-lsp").run("compute", { expr = "m" })]])
    child:waitPanel("Normal form  default\nm")
  end)
end)

test("compile lists the configured backend first", function()
  withChild({ backend = "LaTeX" }, function(child)
    child:edit("Nat.agda")
    child:waitPanel("Nat.agda  checked")
    child:lua([[
      vim.ui.select = function(items, _, done)
        _G.offered = items
        done(items[1])
      end
    ]])
    child:keys("<C-c><C-x><C-c>")
    child:waitFor("the compiled file", function() return vim.uv.fs_stat(child.root .. "/latex/Nat.tex") end)
    equal({ "LaTeX", "GHC", "GHCNoMain", "JS", "QuickLaTeX", "HTML" }, child:lua("return _G.offered"))
  end)
end)

test("a command ends when its server does", function()
  withChild(nil, function(child)
    child:edit("Slow.agda")
    child:waitPanel("Slow.agda  checked")
    child:lua([[require("agda-lsp").run("compute", { expr = "fib 40" })]])
    child:waitPanel("Running")
    child:lua([[vim.lsp.get_clients()[1]:stop(true)]])
    notified(child, "compute did not finish")
    equal({}, child:lua([[return require("agda-lsp.commands").slow()]]))
  end)
end)

test("with checkOn set to load, only Load checks", function()
  withChild({ checkOn = "load" }, function(child)
    child:edit("Goals.agda")
    child:waitPanel("Not checked yet")
    child:keys("<C-c><C-l>")
    child:waitPanel("?3 : ℕ")
    child:cursorOn("double n = {!", 13)
    child:lua([[vim.ui.input = function(_, done) done("n") end]])
    child:keys("<C-c><C-c>")
    child:waitFor("the cursor in the first hole", function()
      return vim.deep_equal({ 6, 17 }, child:lua("return vim.api.nvim_win_get_cursor(0)"))
    end)
  end)
end)

test("the panel closes with the last Agda window and returns, unless closed by hand", function()
  withChild(nil, function(child)
    child:edit("Goals.agda")
    child:waitPanel("?3 : ℕ")
    vim.fn.writefile({ "text" }, child.root .. "/notes.txt")
    child:edit("notes.txt")
    child:waitFor("no panel", function() return child:panel() == "" end)
    child:edit("Goals.agda")
    child:waitPanel("?3 : ℕ")
    child:lua([[require("agda-lsp").run("panel")]])
    child:waitFor("no panel", function() return child:panel() == "" end)
    child:edit("Nat.agda")
    vim.wait(300)
    equal("", child:panel())
    child:keys("<C-c><C-l>")
    child:waitPanel("Nat.agda")
    child:lua("vim.cmd('silent wall') vim.schedule(function() vim.cmd('quit') end)")
    equal(0, vim.fn.jobwait({ child.job }, 5000)[1], "quitting the last file quits Neovim")
  end)
end)

local function withPanel(panel, body)
  withChild({ panel = panel }, function(child)
    child:lua([[
      require("agda-lsp.client").attach = function() end
      vim.o.columns, vim.o.lines = 200, 50
    ]])
    child:edit("Goals.agda")
    child:waitFor("the panel", function() return child:panelSize() end)
    local function size(dimension, expected, what)
      child:waitFor(("%s: %d"):format(what, expected), function() return child:panelSize()[dimension] == expected end, 2000)
    end
    body(child, {
      width = function(expected, what) size(1, expected, what) end,
      height = function(expected, what) size(2, expected, what) end,
      screen = function(option, value) child:lua("vim.o[...] = select(2, ...)", option, value) end,
      byHand = function(command)
        child:lua([[
          local command = ...
          for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
            if vim.bo[vim.api.nvim_win_get_buf(win)].filetype == "agda-goals" then
              vim.api.nvim_win_call(win, function() vim.cmd(command) end)
            end
          end
        ]], command)
        child:keys("<Ignore>")
        vim.wait(100)
      end,
    })
  end)
end

test("the panel on the right keeps its fraction of the screen, or the one it is given by hand", function()
  withPanel({ size = 0.25 }, function(_, panel)
    panel.width(50, "at first")
    panel.screen("columns", 120)
    panel.width(30, "on a narrower screen")
    panel.screen("columns", 240)
    panel.width(60, "on a wider screen")
    panel.byHand("vertical resize 120")
    panel.screen("columns", 160)
    panel.width(80, "after a resize by hand")
    panel.screen("columns", 200)
    panel.width(100, "and another change of the screen")
  end)
end)

test("the panel at the bottom keeps its fraction of the screen, or the one it is given by hand", function()
  withPanel({ size = 0.4, position = "bottom" }, function(_, panel)
    panel.height(20, "at first")
    panel.screen("lines", 30)
    panel.height(12, "on a lower screen")
    panel.screen("lines", 60)
    panel.height(24, "on a higher screen")
    panel.byHand("resize 15")
    panel.screen("lines", 40)
    panel.height(10, "after a resize by hand")
  end)
end)

test("a panel of a number of columns keeps it, up to half of the screen", function()
  withPanel({ size = 70 }, function(_, panel)
    panel.width(70, "at first")
    panel.screen("columns", 160)
    panel.width(70, "on a narrower screen")
    panel.screen("columns", 100)
    panel.width(50, "on a screen of less than twice its width")
    panel.screen("columns", 200)
    panel.width(70, "on a wide screen again")
    panel.byHand("vertical resize 40")
    panel.screen("columns", 160)
    panel.width(40, "after a resize by hand")
  end)
end)

test("a panel that is opened again has the size that it had, for the screen as it is", function()
  withPanel({ size = 0.25 }, function(child, panel)
    local function toggle()
      local shown = child:panelSize() ~= nil
      child:lua([[require("agda-lsp").run("panel")]])
      child:waitFor("the panel to open or close", function() return (child:panelSize() ~= nil) ~= shown end)
    end
    toggle()
    panel.screen("columns", 120)
    toggle()
    panel.width(30, "opened again on a narrower screen")
    panel.byHand("vertical resize 60")
    toggle()
    toggle()
    panel.width(60, "opened again after a resize by hand")
    toggle()
    panel.screen("columns", 200)
    toggle()
    panel.width(100, "opened again after both")
  end)
end)

test("the panel of each tab page has a size of its own, which follows the screen", function()
  withPanel({ size = 0.25 }, function(child, panel)
    child:lua("vim.cmd('tab split')")
    child:waitFor("the panel of the second tab page", function() return child:panelSize() end)
    panel.width(50, "the second tab page at first")
    panel.screen("columns", 120)
    panel.width(30, "the second tab page on a narrower screen")
    child:lua("vim.cmd('tabprevious')")
    panel.width(30, "the first tab page on a narrower screen")
    panel.byHand("vertical resize 60")
    child:lua("vim.cmd('tabnext')")
    panel.width(30, "the second tab page after a resize of the first by hand")
    panel.screen("columns", 200)
    panel.width(50, "the second tab page on a wider screen")
    child:lua("vim.cmd('tabprevious')")
    panel.width(100, "the first tab page on a wider screen")
  end)
end)

test("a panel that is moved to a tab page of its own follows the screen", function()
  withPanel({ size = 0.25 }, function(child, panel)
    child:lua([[
      for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        if vim.wo[win].winfixwidth then vim.api.nvim_set_current_win(win) end
      end
      vim.cmd("wincmd T")
    ]])
    panel.width(200, "alone in its tab page")
    panel.screen("columns", 120)
    panel.width(120, "alone on a narrower screen")
  end)
end)

test("restarting the server attaches the open files again", function()
  withChild(nil, function(child)
    child:edit("Goals.agda")
    child:waitPanel("?3 : ℕ")
    local before = child:lua("return vim.lsp.get_clients()[1].id")
    child:keys("<C-c><C-x><C-r>")
    child:waitFor("a new server", function()
      local clients = child:lua("return vim.tbl_map(function(client) return client.id end, vim.lsp.get_clients({ bufnr = 0 }))")
      return #clients == 1 and clients[1] ~= before
    end)
    child:cursorOn("{! m + zero", 4)
    child:waitPanel("Goal ?2")
  end)
end)

test("a version file chooses the server, and changing it restarts", function()
  withChild(nil, function(child)
    local file = child.root .. "/.agda-version"
    vim.fn.writefile({ "", "0.0.0" }, file)
    child:lua([[
      _G.asked = nil
      vim.ui.select = function(_, options, done) _G.asked = options.prompt; done(nil) end
    ]])
    child:edit("Nat.agda")
    child:waitFor("the question", function()
      return child:lua("return _G.asked or ''"):find("no agda-lsp built for Agda 0.0.0", 1, true)
    end)
    vim.fn.writefile({ "2.9.0" }, file)
    child:lua([[require("agda-lsp").run("restart")]])
    child:waitFor("the server", function() return child:lua([[return require("agda-lsp").status()]]) == "Agda 2.9.0" end)
    vim.fn.writefile({ "2.8.0" }, file)
    child:waitFor("the other server", function() return child:lua([[return require("agda-lsp").status()]]) == "Agda 2.8.0" end)
  end)
end)

print(failures == 0 and "all passed" or failures .. " failed")
os.exit(failures == 0 and 0 or 1)
