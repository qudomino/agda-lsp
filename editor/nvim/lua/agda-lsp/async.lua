local M = {}

local function step(co, ...)
  local ok, err = coroutine.resume(co, ...)
  if not ok then error(debug.traceback(co, err), 0) end
end

function M.run(f, ...)
  step(coroutine.create(f), ...)
end

function M.await(start)
  local co = assert(coroutine.running(), "await outside a coroutine")
  local early
  local waiting = false
  start(function(...)
    if waiting then
      step(co, ...)
    else
      early = { n = select("#", ...), ... }
    end
  end)
  if early then return unpack(early, 1, early.n) end
  waiting = true
  return coroutine.yield()
end

function M.input(prompt, completion)
  local answer = M.await(function(done) vim.ui.input({ prompt = prompt .. ": ", completion = completion }, done) end)
  vim.api.nvim_echo({ { "" } }, false, {})
  return answer
end

function M.select(items, opts)
  return M.await(function(done) vim.ui.select(items, opts, done) end)
end

function M.output(command)
  return M.await(function(done)
    local started = pcall(vim.system, command, { text = true, timeout = 60000 }, vim.schedule_wrap(function(result)
      done(result.code == 0 and result.stdout or nil)
    end))
    if not started then done(nil) end
  end)
end

function M.request(client, method, params, bufnr)
  return M.await(function(done)
    if not client or client:is_stopped() then return done("the server is not running", nil) end
    local sent = client:request(method, params, function(err, result)
      if result == vim.NIL then result = nil end
      done(err and (err.message or tostring(err)) or nil, result)
    end, bufnr)
    if not sent then done("the server is not running", nil) end
  end)
end

return M
