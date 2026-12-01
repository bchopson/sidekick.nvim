---@module 'luassert'

local Config = require("sidekick.config")
local Procs = require("sidekick.cli.procs")
local Rex = require("sidekick.cli.session.rex")
local Session = require("sidekick.cli.session")
local Util = require("sidekick.util")

describe("Rex CLI backend", function()
  local restore, calls, response, errors
  local tool = { name = "test", cmd = { "test-cli", "arg with spaces" } }
  local prefix = { "rex", "--autostart=false", "-s", "block:editor" }

  before_each(function()
    local env = { REX_BLOCK = vim.env.REX_BLOCK, TMUX = vim.env.TMUX, ZELLIJ = vim.env.ZELLIJ }
    local mux = Config.cli.mux
    local exec, info, err = Util.exec, Util.info, Util.error
    local tools, procs, pids = Config.tools, Procs.new, Procs.pids
    local backends, did_setup = Session.backends, Session.did_setup
    local executable = vim.fn.executable
    restore = function()
      vim.env.REX_BLOCK, vim.env.TMUX, vim.env.ZELLIJ = env.REX_BLOCK, env.TMUX, env.ZELLIJ
      Config.cli.mux = mux
      Util.exec, Util.info, Util.error = exec, info, err
      Config.tools, Procs.new, Procs.pids = tools, procs, pids
      Session.backends, Session.did_setup = backends, did_setup
      vim.fn.executable = executable
    end
    vim.env.REX_BLOCK, vim.env.TMUX, vim.env.ZELLIJ = "block:editor", nil, nil
    Config.cli.mux = { enabled = true, backend = "rex", create = "split", split = { vertical = true, size = 0.4 } }
    Session.backends, Session.did_setup = {}, false
    vim.fn.executable = function(name)
      return name == "rex" and 1 or 0
    end
    calls, errors, response = {}, {}, nil
    Util.exec = function(cmd, opts)
      assert.are.same(prefix, vim.list_slice(cmd, 1, #prefix))
      calls[#calls + 1] = { args = vim.list_slice(cmd, #prefix + 1), stdin = opts and opts.stdin }
      local result = response
      if type(response) == "function" then
        result = response()
      end
      if result then
        return {}, vim.json.encode(result)
      end
    end
    Util.info = function() end
    Util.error = function(msg)
      errors[#errors + 1] = msg
    end
  end)

  after_each(function()
    restore()
  end)

  for _, case in ipairs({
    { create = "split", vertical = true, args = { "-b", "block:editor", "--split=right", "--ratio", "40" } },
    { create = "split", vertical = false, args = { "-b", "block:editor", "--split=below", "--ratio", "40" } },
    { create = "window", args = {} },
  }) do
    it("starts in a background Rex " .. (case.args[3] or "tab"), function()
      Config.cli.mux.create = case.create
      Config.cli.mux.split.vertical = case.vertical
      response = { block_ids = { "block:tool" } }
      Session.setup()
      local t = vim.tbl_extend("force", tool, { env = { TEST_SET = "a b", TEST_UNSET = false } })
      local session = Session.new({ tool = t })
      session:start()
      local expected = {
        case.create == "split" and "split" or "run",
        "--focus=false",
        "--json",
        "-c",
        session.cwd,
        "--label",
        "test",
      }
      vim.list_extend(expected, case.args)
      vim.list_extend(expected, { "--", "env", "-u", "TEST_UNSET", "TEST_SET=a b", "test-cli", "arg with spaces" })
      assert.are.same({ { args = expected } }, calls)
      assert.are.equal("rex block:tool", session.id)
      assert.is_true(session.started)
    end)
  end

  for _, reason in ipairs({ "outside Rex", "nested tmux", "nested Zellij", "no rex executable", "create=terminal" }) do
    it("uses the Neovim terminal: " .. reason, function()
      if reason == "outside Rex" then
        vim.env.REX_BLOCK = nil
      elseif reason == "nested tmux" then
        vim.env.TMUX = "nested"
      elseif reason == "nested Zellij" then
        vim.env.ZELLIJ = "nested"
      elseif reason == "no rex executable" then
        vim.fn.executable = function()
          return 0
        end
      else
        Config.cli.mux.create = "terminal"
      end
      Session.setup()
      assert.are.equal("terminal", Session.new({ tool = tool, id = "rex-test" }).backend)
      assert.are.same({}, calls)
    end)
  end

  it("does not attach if Rex returns no block ID", function()
    response = {}
    Session.setup()
    local session = Session.attach(Session.new({ tool = tool }))
    assert.is_false(session:is_attached())
    assert.matches("Rex did not return a block ID", errors[1])
  end)

  it("discovers matching foreground tools and associates their PIDs", function()
    local matched = { pid = 21, cwd = "/tool", cmd = "test-cli" }
    local matcher = {
      is_proc = function(_, proc)
        return proc.cmd == "test-cli"
      end,
    }
    Config.tools = function()
      return { matcher }
    end
    Procs.new = function()
      return {
        walk = function(_, pid, cb)
          cb(pid == 20 and matched or { cmd = "sh" })
        end,
      }
    end
    Procs.pids = function(pid)
      return { pid, matched.pid }
    end
    response = {
      { id = "block:tool", foreground = { pid = 20, cwd = "/pane" } },
      { id = "block:shell", foreground = { pid = 30, cwd = "/other" } },
    }
    assert.are.same({
      {
        id = "rex block:tool",
        cwd = "/tool",
        tool = matcher,
        rex_block_id = "block:tool",
        rex_pid = 21,
        pids = { 20, 21 },
      },
    }, Rex.sessions())
    assert.are.equal("do", calls[1].args[1])
    assert.are.same({ editor = "block:editor" }, vim.json.decode(calls[1].args[5]))
  end)

  it("reports a failed send without passing prompt text as an argument", function()
    response = function()
      if #calls == 1 then
        return { modes = {} }
      end
    end
    local session = setmetatable({ rex_block_id = "block:tool", tool = tool }, Rex)
    assert.is_false(session:send("-one\ntwo\n"))
    assert.are.same({ args = { "send", "-b", "block:tool" }, stdin = "-one\ntwo\n" }, calls[2])
  end)

  it("sends multiline text as a bracketed paste and submits separately", function()
    response = { modes = { { name = "bracketed_paste", set = true } } }
    local session = setmetatable({ rex_block_id = "block:tool", tool = { mux_focus = true } }, Rex)
    assert.is_true(session:send("-one\ntwo\n"))
    session:submit()
    assert.are.same({
      { args = { "block", "call", "-b", "block:tool", "modes" } },
      { args = { "send", "-b", "block:tool" }, stdin = "\27[I\27[200~-one\ntwo\n\27[201~" },
      { args = { "send-key", "-b", "block:tool", "enter" } },
    }, calls)
  end)
end)
