---@module 'luassert'

local Config = require("sidekick.config")
local Procs = require("sidekick.cli.procs")
local Rodeo = require("sidekick.cli.session.rodeo")
local Session = require("sidekick.cli.session")
local Util = require("sidekick.util")

describe("rodeo session backend", function()
  local orig = {}
  local calls ---@type string[][]
  local execs ---@type string[][]
  local errors ---@type string[]
  local responses ---@type table<string, table?>
  local cmds ---@type table<integer, string>

  before_each(function()
    orig = {
      rodeo = Rodeo.rodeo,
      tools = Config.tools,
      pids = Procs.pids,
      new = Procs.new,
      exec = Util.exec,
      info = Util.info,
      warn = Util.warn,
      error = Util.error,
      backends = Session.backends,
      did_setup = Session.did_setup,
      executable = vim.fn.executable,
      exepath = vim.fn.exepath,
      mux = vim.deepcopy(Config.cli.mux),
    }
    calls, execs, errors, cmds = {}, {}, {}, {}
    local pane = { pane_id = "p2", tab_id = "tb1", terminal_id = "t7" }
    responses = {
      ["pane current"] = { pane = { pane_id = "p1" } },
      ["pane split"] = { pane = pane },
      ["tab create"] = { root_pane = pane },
      ["pane process-info"] = { process_info = { shell_pid = 42 } },
    }
    Rodeo.spawned = {}
    Rodeo.rodeo = function(args)
      calls[#calls + 1] = args
      return responses[args[1] .. " " .. args[2]]
    end
    Config.tools = function()
      return {
        claude = {
          name = "claude",
          is_proc = function(_, proc)
            return proc.cmd == "claude"
          end,
        },
      }
    end
    Procs.pids = function(pid)
      return { pid }
    end
    Procs.new = function()
      return {
        walk = function(_, pid, cb)
          cb({ pid = pid, ppid = 1, cmd = cmds[pid] or "bash", cwd = "/proc-cwd" })
        end,
      }
    end
    Util.exec = function(cmd)
      execs[#execs + 1] = cmd
      return {}, ""
    end
    Util.info = function() end
    Util.warn = function() end
    Util.error = function(msg)
      errors[#errors + 1] = msg
    end
    vim.fn.exepath = function(cmd)
      return cmd == "claude" and "/bin/claude" or ""
    end
  end)

  after_each(function()
    Rodeo.rodeo, Rodeo.spawned = orig.rodeo, {}
    Config.tools = orig.tools
    Procs.pids, Procs.new = orig.pids, orig.new
    Util.exec, Util.info, Util.warn, Util.error = orig.exec, orig.info, orig.warn, orig.error
    Session.backends, Session.did_setup = orig.backends, orig.did_setup
    vim.fn.executable, vim.fn.exepath = orig.executable, orig.exepath
    for k, v in pairs(orig.mux) do
      Config.cli.mux[k] = v
    end
  end)

  local function session(env)
    return setmetatable({
      sid = "claude abc",
      cwd = "/tmp",
      tool = { name = "claude", cmd = { "claude", "it's" }, env = env },
    }, Rodeo)
  end

  for _, case in ipairs({
    { name = "running a tool", cmd = "claude", cwd = "/proc-cwd" },
    { name = "just started by sidekick", spawned = true, cwd = "/tmp" },
    { name = "running something else" },
    { name = "on another machine", cmd = "claude", terminal_id = "vps/t1" },
    { name = "without a process", cmd = "claude", no_pid = true },
  }) do
    it("discovers panes: " .. case.name, function()
      cmds[42] = case.cmd
      Rodeo.spawned = case.spawned and { p5 = "claude" } or {}
      if case.no_pid then
        responses["pane process-info"] = nil
      end
      responses["pane list"] = {
        panes = { { pane_id = "p5", tab_id = "tb1", terminal_id = case.terminal_id or "t1", cwd = "/tmp" } },
      }
      local ret = Rodeo.sessions()
      assert.are.same(case.cwd and 1 or 0, #ret)
      if case.cwd then
        ret[1].tool = ret[1].tool.name
        assert.are.same({
          id = "rodeo p5",
          cwd = case.cwd,
          tool = "claude",
          mux_session = "tb1",
          rodeo_pane_id = "p5",
          rodeo_pid = 42,
          pids = { 42 },
        }, ret[1])
      end
    end)
  end

  it("returns no sessions when rodeo does not respond", function()
    assert.are.same({}, Rodeo.sessions())
  end)

  local right = { "pane", "split", "p1", "--direction", "right", "--ratio" }
  for _, case in ipairs({
    { create = "terminal", size = 0.5, cmd = vim.list_extend(vim.deepcopy(right), { "0.50" }) },
    { create = "split", size = 0.3, cmd = vim.list_extend(vim.deepcopy(right), { "0.70" }) },
    {
      create = "split",
      size = 0.5,
      horizontal = true,
      cmd = { "pane", "split", "p1", "--direction", "down", "--ratio", "0.50" },
    },
    { create = "window", size = 0.5, cmd = { "tab", "create", "--label", "claude" } },
  }) do
    it(("starts with create=%s size=%s"):format(case.create, case.size), function()
      Config.cli.mux.create = case.create
      Config.cli.mux.split = { vertical = not case.horizontal, size = case.size }
      local s = session({ FOO = "a b" })
      assert.is_nil(s:start())
      assert.are.same(
        vim.list_extend(vim.deepcopy(case.cmd), { "--cwd", "/tmp", "--no-focus", "--env", "FOO=a b" }),
        calls[2]
      )
      assert.are.same({ { "rodeo", "pane", "run", "p2", [[ exec '/bin/claude' 'it'\''s']] } }, execs)
      assert.are.same({ "rodeo p2", "tb1", "p2", 42 }, { s.id, s.mux_session, s.rodeo_pane_id, s.rodeo_pid })
      assert.is_true(s.started)
    end)
  end

  it("unsets env vars set to false", function()
    session({ BAR = false }):start()
    assert.are.same([[ exec 'env' '-u' 'BAR' '/bin/claude' 'it'\''s']], execs[1][5])
  end)

  it("uses a Neovim terminal outside of rodeo", function()
    responses["pane current"] = nil
    assert.are.same({ cmd = { "claude", "it's" }, env = { A = "b" } }, session({ A = "b" }):start())
    assert.are.same({}, execs)
  end)

  it("reports start failures", function()
    responses["pane split"] = nil
    local s = session()
    assert.is_nil(s:start())
    assert.is_nil(s.started)
    assert.are.same(1, #errors)
  end)

  it("sends without submitting", function()
    local s = session()
    s.rodeo_pane_id = "p2"
    s:send("a\nb")
    assert.are.same({ { "rodeo", "pane", "send-text", "p2", "a\nb" } }, execs)
    s:submit()
    assert.are.same({ "rodeo", "pane", "send-keys", "p2", "enter" }, execs[2])
  end)

  it("registers only when enabled and configured", function()
    for _, case in ipairs({
      { enabled = true, backend = "rodeo", installed = 1, registered = true },
      { enabled = false, backend = "rodeo", installed = 1, registered = false },
      { enabled = true, backend = "tmux", installed = 1, registered = false },
      { enabled = true, backend = "rodeo", installed = 0, registered = false },
    }) do
      Session.backends, Session.did_setup = {}, false
      Config.cli.mux.enabled, Config.cli.mux.backend = case.enabled, case.backend
      vim.fn.executable = function(cmd)
        return cmd == "rodeo" and case.installed or 0
      end
      Session.setup()
      assert.are.same(case.registered, Session.backends.rodeo ~= nil)
    end
  end)
end)
