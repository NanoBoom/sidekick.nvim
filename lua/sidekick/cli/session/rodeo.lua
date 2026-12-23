local Config = require("sidekick.config")
local Util = require("sidekick.util")

---@class sidekick.cli.muxer.Rodeo: sidekick.cli.Session
---@field rodeo_pane_id string
---@field rodeo_pid? integer
local M = {}
M.__index = M
M.priority = 10
M.external = true

---@class sidekick.rodeo.Pane
---@field pane_id string
---@field tab_id string
---@field terminal_id string
---@field cwd? string

--- Tools started by this Neovim instance, by pane id.
--- Needed until the shell of a new pane has been replaced by the tool.
M.spawned = {} ---@type table<string, string>

--- Run a rodeo command and return its result
---@param args string[]
---@param opts? {notify?:boolean}
---@return table? result
function M.rodeo(args, opts)
  local cmd = vim.list_extend({ "rodeo" }, args)
  local _, out = Util.exec(cmd, { notify = opts and opts.notify or false })
  local ok, ret = pcall(vim.json.decode, out or "", { luanil = { object = true, array = true } })
  return ok and type(ret) == "table" and ret.result or nil
end

---@param pane_id string
---@return integer?
function M.pid(pane_id)
  local ret = M.rodeo({ "pane", "process-info", "--pane", pane_id })
  return vim.tbl_get(ret or {}, "process_info", "shell_pid")
end

---@return sidekick.cli.terminal.Cmd?
function M:start()
  local current = vim.tbl_get(M.rodeo({ "pane", "current", "--current" }) or {}, "pane", "pane_id")
  if not current then
    Util.warn("Neovim is not running in a rodeo pane.\nUsing a Neovim terminal instead.")
    return { cmd = self.tool.cmd, env = self.tool.env }
  end

  local mux = Config.cli.mux
  local window = mux.create == "window"
  local cmd ---@type string[]
  if window then
    cmd = { "tab", "create", "--label", self.tool.name }
  else
    -- size is the size of the new pane, but ratio is what the current pane keeps
    local size = mux.split.size
    size = size <= 1 and size or size / (mux.split.vertical and vim.o.columns or vim.o.lines)
    local ratio = math.min(math.max(1 - size, 0.1), 0.9)
    cmd = { "pane", "split", current, "--direction", mux.split.vertical and "right" or "down" }
    vim.list_extend(cmd, { "--ratio", ("%.2f"):format(ratio) })
  end
  vim.list_extend(cmd, { "--cwd", self.cwd, "--no-focus" })

  local argv = vim.deepcopy(self.tool.cmd)
  local exe = vim.fn.exepath(argv[1]) -- the shell may have a different PATH
  argv[1] = exe ~= "" and exe or argv[1]
  local unset = {} ---@type string[]
  for k, v in pairs(self.tool.env or {}) do
    if v == false then
      vim.list_extend(unset, { "-u", k })
    else
      vim.list_extend(cmd, { "--env", ("%s=%s"):format(k, tostring(v)) })
    end
  end
  if #unset > 0 then
    argv = vim.list_extend(vim.list_extend({ "env" }, unset), argv)
  end

  local ret = M.rodeo(cmd, { notify = true }) or {}
  local pane = ret.pane or ret.root_pane ---@type sidekick.rodeo.Pane?
  if not pane then
    Util.error(("Failed to start `%s` with rodeo"):format(self.tool.name))
    return
  end

  -- new panes run a shell, so replace it with the tool
  local line = vim.tbl_map(function(arg)
    return "'" .. arg:gsub("'", "'\\''") .. "'"
  end, argv)
  Util.exec({ "rodeo", "pane", "run", pane.pane_id, " exec " .. table.concat(line, " ") })

  M.spawned[pane.pane_id] = self.tool.name
  self.id = "rodeo " .. pane.pane_id
  self.mux_session = pane.tab_id
  self.rodeo_pane_id = pane.pane_id
  self.rodeo_pid = M.pid(pane.pane_id)
  self.started = true
  Util.info(("Started **%s** in a new rodeo %s"):format(self.tool.name, window and "tab" or "split"))
end

function M:is_running()
  return self.rodeo_pid ~= nil and vim.api.nvim_get_proc(self.rodeo_pid) ~= nil
end

function M.sessions()
  local Procs = require("sidekick.cli.procs")
  local tools = Config.tools()
  local procs ---@type sidekick.cli.Procs?
  local ret = {} ---@type sidekick.cli.session.State[]

  local panes = (M.rodeo({ "pane", "list" }) or {}).panes or {} ---@type sidekick.rodeo.Pane[]
  for _, pane in ipairs(panes) do
    -- terminals on other machines have ids like `machine/t7`
    local is_remote = (pane.terminal_id or ""):find("/", 1, true) ~= nil
    local pid = not is_remote and M.pid(pane.pane_id) or nil
    if pid then
      local tool, cwd ---@type sidekick.cli.Tool?, string?
      procs = procs or Procs.new()
      procs:walk(pid, function(proc)
        for _, t in pairs(tools) do
          if t:is_proc(proc) then
            tool, cwd = t, proc.cwd or nil
            return true
          end
        end
      end)
      tool = tool or tools[M.spawned[pane.pane_id]]
      if tool then
        ret[#ret + 1] = {
          id = "rodeo " .. pane.pane_id,
          cwd = cwd or pane.cwd or "",
          tool = tool,
          mux_session = pane.tab_id,
          rodeo_pane_id = pane.pane_id,
          rodeo_pid = pid,
          pids = Procs.pids(pid),
        }
      end
    end
  end
  return ret
end

---Send text to a rodeo pane
---@param text string
function M:send(text)
  Util.exec({ "rodeo", "pane", "send-text", self.rodeo_pane_id, text })
end

---Submit the current input of a rodeo pane
function M:submit()
  Util.exec({ "rodeo", "pane", "send-keys", self.rodeo_pane_id, "enter" })
end

return M
