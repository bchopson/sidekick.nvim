local Config = require("sidekick.config")
local Procs = require("sidekick.cli.procs")
local Util = require("sidekick.util")

---@class sidekick.cli.muxer.Rex: sidekick.cli.Session
---@field rex_block_id string
---@field rex_pid? integer
local M = {}
M.__index = M
M.priority = 10
M.external = true

-- Batch process lookups so discovery needs only one Rex CLI invocation.
local list = [[
local panes = {}
for _, block in ipairs(rex.call("session.list_blocks", { session_id = rex.session_id }).blocks or {}) do
  if block.creator_name == "com.superlogical.terminal" and block.block_id ~= rex.args.editor then
    local ok, proc = pcall(rex.block.call, block.creator_name, "process", { block_id = block.block_id })
    if ok and proc and proc.foreground then
      panes[#panes + 1] = { id = block.block_id, foreground = proc.foreground }
    end
  end
end
return panes
]]

function M.available()
  -- Nested multiplexers can inherit a REX_BLOCK that points at their server's original pane.
  return (vim.env.REX_BLOCK or "") ~= "" and not vim.env.TMUX and not vim.env.ZELLIJ and vim.fn.executable("rex") == 1
end

local function exec(args, opts)
  return Util.exec(vim.list_extend({ "rex", "--autostart=false", "-s", vim.env.REX_BLOCK }, args), opts)
end

local function json(args, opts)
  local lines, stdout = exec(args, opts)
  if lines and stdout then
    local ok, data = pcall(vim.json.decode, stdout, { luanil = { object = true } })
    if ok and type(data) == "table" then
      return data
    end
    if not opts or opts.notify ~= false then
      Util.error("Invalid JSON from Rex")
    end
  end
end

function M:start()
  local split = Config.cli.mux.create == "split"
  local cmd = { split and "split" or "run", "--focus=false", "--json", "-c", self.cwd, "--label", self.tool.name }
  if split then
    local opts = Config.cli.mux.split
    vim.list_extend(cmd, { "-b", vim.env.REX_BLOCK, opts.vertical and "--split=right" or "--split=below" })
    if opts.size <= 1 then
      local ratio = math.max(1, math.min(99, math.floor(opts.size * 100 + 0.5)))
      vim.list_extend(cmd, { "--ratio", tostring(ratio) })
    end
  end
  cmd[#cmd + 1] = "--"
  local env = self.tool.env or {}
  if next(env) then
    cmd[#cmd + 1] = "env"
    for key, value in pairs(env) do
      if value == false then
        vim.list_extend(cmd, { "-u", key })
      end
    end
    for key, value in pairs(env) do
      if value ~= false then
        cmd[#cmd + 1] = key .. "=" .. tostring(value)
      end
    end
  end
  vim.list_extend(cmd, self.tool.cmd)

  local result = json(cmd)
  if not result then
    return false
  end
  local block = type(result.block_ids) == "table" and result.block_ids[1]
  if type(block) ~= "string" then
    Util.error("Rex did not return a block ID for " .. self.tool.name)
    return false
  end
  self.id = "rex " .. block
  self.rex_block_id = block
  self.started = true
  Util.info(("Started **%s** in a new Rex %s"):format(self.tool.name, split and "split" or "tab"))
end

function M:is_running()
  if not self.rex_pid then
    local proc = json({ "block", "call", "-b", self.rex_block_id, "process" }, { notify = false })
    self.rex_pid = proc and proc.child and proc.child.pid
  end
  return self.rex_pid ~= nil and vim.api.nvim_get_proc(self.rex_pid) ~= nil
end

function M.sessions()
  local sessions = {} ---@type sidekick.cli.session.State[]
  local panes = json({ "do", "-e", list, "--args", vim.json.encode({ editor = vim.env.REX_BLOCK }), "--json" }, {
    notify = false,
  })
  if not panes or #panes == 0 then
    return sessions
  end
  local tools = Config.tools()
  local procs = Procs.new()
  for _, pane in ipairs(panes) do
    local fg = pane.foreground
    -- The pane's root process may be a root-owned login process on macOS.
    procs:walk(fg.pid, function(proc)
      for _, tool in pairs(tools) do
        if tool:is_proc(proc) then
          sessions[#sessions + 1] = {
            id = "rex " .. pane.id,
            tool = tool,
            cwd = proc.cwd or fg.cwd,
            rex_block_id = pane.id,
            rex_pid = proc.pid,
            pids = Procs.pids(fg.pid),
          }
          return true
        end
      end
    end)
  end
  return sessions
end

function M:send(text)
  local modes = json({ "block", "call", "-b", self.rex_block_id, "modes" })
  if not modes then
    return false
  end
  for _, mode in ipairs(modes.modes or {}) do
    if mode.name == "bracketed_paste" and mode.set then
      text = "\27[200~" .. text .. "\27[201~"
      break
    end
  end
  if self.tool.mux_focus then
    text = "\27[I" .. text
  end
  return exec({ "send", "-b", self.rex_block_id }, { stdin = text }) ~= nil
end

function M:submit()
  exec({ "send-key", "-b", self.rex_block_id, "enter" })
end

return M
