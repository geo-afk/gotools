-- lua/gotools/ui/terminal.lua
-- Dedicated terminal system. No external terminal plugin dependency.
local chrome = require("gotools.ui.chrome")
local glyphs = require("gotools.ui.glyphs")
local state  = require("gotools.state")
local win    = require("gotools.ui.window")
local M = {}

---@class TermOpts
---@field title?     string
---@field direction? "float"|"split"|"vsplit"
---@field height?    integer
---@field width?     integer
---@field persist?   boolean   reuse if same key
---@field key?       string    identity key for persistent reuse
---@field cwd?       string
---@field shell?     boolean   cmd is a long-lived shell that accepts input
---@field on_exit?   fun(code: integer)

local function default_direction()
  local cfg = state.get("config") or {}
  return (cfg.terminal and cfg.terminal.direction) or "float"
end

---Title parts: name, then how the command is doing.
local function status_title(term)
  local name = term.opts.title or "terminal"
  if term.opts.shell then return { name } end
  if not term.exited then
    return { name, { glyphs.get("running") .. " running", "GotoolsInfo" } }
  end
  local ok = term.code == 0
  return {
    name,
    ok and { glyphs.get("ok") .. " done", "GotoolsOk" }
      or { ("%s exit %s"):format(glyphs.get("error"), term.code or "?"), "GotoolsError" },
    term.elapsed and ("%.1fs"):format(term.elapsed / 1000) or "",
  }
end

---Show the status in the float's border, or in a split's window bar.
local function refresh(term)
  local w = term.win
  if not (w and vim.api.nvim_win_is_valid(w) and vim.api.nvim_win_get_buf(w) == term.buf) then return end
  if vim.api.nvim_win_get_config(w).relative ~= "" then
    win.update(w, { title = status_title(term), keys = term.keys() })
    return
  end
  local bar = {}
  for _, chunk in ipairs(chrome.title(status_title(term), vim.api.nvim_win_get_width(w))) do
    bar[#bar + 1] = ("%%#%s#%s"):format(chunk[2] or "Normal", (chunk[1]:gsub("%%", "%%%%")))
  end
  vim.api.nvim_set_option_value("winbar", table.concat(bar), { win = w, scope = "local" })
end

---Open (or re-open) a window showing the terminal in the configured direction.
local function open_term_win(term)
  local opts = term.opts
  local dir = opts.direction or default_direction()
  if dir == "split" or dir == "vsplit" then
    local size = dir == "split" and (opts.height or 15) or (opts.width or 80)
    vim.cmd(("botright %d%s"):format(size, dir == "split" and "split" or "vsplit"))
    term.win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(term.win, term.buf)
  else
    term.win = win.open_float(term.buf, {
      title   = status_title(term),
      keys    = term.keys(),
      close   = term.close,
      height  = opts.height,
      width   = opts.width,
      w_ratio = 0.85,
      h_ratio = 0.75,
    })
  end
  for name, value in pairs({ number = false, relativenumber = false, signcolumn = "no", wrap = false }) do
    vim.api.nvim_set_option_value(name, value, { win = term.win, scope = "local" })
  end
  refresh(term)
end

---Internal: create a fresh terminal buffer running `cmd`
---@param cmd string|string[]  shell string, or argv list (no shell quoting issues)
---@param opts TermOpts
---@return table term
local function _make_term(cmd, opts)
  local buf  = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = opts.persist and "hide" or "wipe"
  vim.bo[buf].buflisted = false

  local term = { buf = buf, opts = opts, cmd = cmd, exited = false }

  function term.close()
    for _, w in ipairs(vim.fn.win_findbuf(buf)) do
      pcall(vim.api.nvim_win_close, w, true)
    end
  end
  function term.rerun()
    if not term.exited then return end
    term.close()
    M.run_in_term(cmd, opts.title, opts)
  end
  function term.keys()
    if opts.shell or not term.exited then
      return { { "<C-\\><C-n>", nil, "normal mode" } }
    end
    return { { "r", term.rerun, "run again" } }
  end

  open_term_win(term)

  local function finished(code)
    term.exited, term.code = true, code
    term.elapsed = vim.uv.now() - term.started
    if not vim.api.nvim_buf_is_valid(buf) then return end
    if not opts.shell then
      vim.keymap.set("n", "r", term.rerun, { buffer = buf, nowait = true, desc = "run again" })
      if #vim.fn.win_findbuf(buf) == 0 then
        -- The window was closed while the command kept running.
        local notify = require("gotools.ui.notify")
        if code == 0 then
          notify.info(opts.title .. ": done")
        else
          notify.error(("%s: failed (exit %d)"):format(opts.title, code))
        end
      end
    end
    -- Leave terminal mode, so the output can be scrolled and q closes it.
    if vim.api.nvim_get_current_buf() == buf and vim.api.nvim_get_mode().mode == "t" then
      vim.cmd("stopinsert")
    end
    refresh(term)
  end

  -- `jobstart(..., { term = true })` replaces the deprecated termopen().
  term.started = vim.uv.now()
  local ok, chan = pcall(vim.api.nvim_buf_call, buf, function()
    return vim.fn.jobstart(cmd, {
      term = true,
      cwd  = opts.cwd or vim.uv.cwd(),
      on_exit = function(_, code, _)
        if term.replaced then return end
        vim.schedule(function() finished(code) end)
        if opts.on_exit then opts.on_exit(code) end
      end,
    })
  end)
  if not ok or chan <= 0 then
    require("gotools.ui.notify").error("failed to start terminal: " .. tostring(chan))
    term.exited = true
    refresh(term)
    chan = nil
  end
  term.chan = chan

  vim.keymap.set("n", "q",     term.close, { buffer = buf, nowait = true, desc = "close" })
  vim.keymap.set("n", "<Esc>", term.close, { buffer = buf, nowait = true, desc = "close" })

  if chan and vim.api.nvim_get_current_win() == term.win then
    vim.cmd("startinsert")
  end
  return term
end

---Run a command in a terminal window.
---If `key` is given and `persist=true`, the terminal is reused: a live shell
---receives the command as input; a finished one-shot terminal is replaced.
---@param cmd string|string[]
---@param title? string
---@param opts? TermOpts
function M.run_in_term(cmd, title, opts)
  opts       = opts or {}
  opts.title = title or opts.title or "gotools"
  if opts.persist == nil then
    local cfg = state.get("config") or {}
    opts.persist = not (cfg.terminal and cfg.terminal.persist == false)
  end

  local key = opts.key or (title and title:gsub("%s+", "_"):lower())
  local existing = key and opts.persist and state.get_terminal(key)
  if existing and vim.api.nvim_buf_is_valid(existing.buf) then
    if existing.opts.shell and not existing.exited then
      -- Long-lived shell: show it and type the command into it.
      if not (existing.win and vim.api.nvim_win_is_valid(existing.win)) then
        open_term_win(existing)
      end
      vim.api.nvim_set_current_win(existing.win)
      if cmd ~= existing.cmd then
        local line = type(cmd) == "table" and table.concat(vim.tbl_map(vim.fn.shellescape, cmd), " ") or cmd
        vim.fn.chansend(existing.chan, line .. "\r")
      end
      vim.cmd("startinsert")
      return existing
    end
    -- One-shot terminal (e.g. `go build`): a finished job can't take input,
    -- so start a fresh one; a still-running one is stopped first.
    existing.replaced = true
    if not existing.exited and existing.chan then
      pcall(vim.fn.jobstop, existing.chan)
    end
    for _, w in ipairs(vim.fn.win_findbuf(existing.buf)) do
      pcall(vim.api.nvim_win_close, w, true)
    end
    pcall(vim.api.nvim_buf_delete, existing.buf, { force = true })
  end

  local term = _make_term(cmd, opts)
  if key then
    state.set_terminal(key, term)
  end
  return term
end

---Open a persistent REPL-like terminal for Go commands.
function M.open_go_repl()
  return M.run_in_term(vim.o.shell, "go terminal", {
    key     = "go_repl",
    persist = true,
    shell   = true,
  })
end

---Show a read-only output window (not a real terminal, just buffer).
---@param lines string[]
---@param title? string|(string|table)[]
---@param ft?    string
function M.show_output(lines, title, ft)
  local buf  = win.scratch_buf(ft or "gotools_output", false)
  win.set_lines(buf, #lines > 0 and lines or { "(no output)" })
  local w = win.open_float(buf, {
    title   = title or "output",
    w_ratio = 0.75,
    h_ratio = 0.7,
    zindex  = 60,
  })
  return buf, w
end

return M
