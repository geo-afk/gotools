-- lua/gotools/ui/terminal.lua
-- Dedicated terminal system. No external terminal plugin dependency.
local state = require("gotools.state")
local win   = require("gotools.ui.window")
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

---Open (or re-open) a window showing `buf` in the configured direction.
---@return integer win
local function open_term_win(buf, opts)
  local dir = opts.direction or default_direction()
  local w
  if dir == "split" or dir == "vsplit" then
    local size = dir == "split" and (opts.height or 15) or (opts.width or 80)
    vim.cmd(("botright %d%s"):format(size, dir == "split" and "split" or "vsplit"))
    w = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(w, buf)
  else
    w = win.open_float(buf, {
      title   = " " .. (opts.title or "Terminal") .. " ",
      footer  = " q close (after exit) · <C-\\><C-n> normal mode ",
      height  = opts.height,
      width   = opts.width,
      w_ratio = 0.85,
      h_ratio = 0.75,
      enter   = true,
    })
  end
  vim.wo[w].number     = false
  vim.wo[w].relativenumber = false
  vim.wo[w].signcolumn = "no"
  vim.wo[w].wrap       = false
  return w
end

---Internal: create a fresh terminal buffer running `cmd`
---@param cmd string|string[]  shell string, or argv list (no shell quoting issues)
---@param opts TermOpts
---@return table term
local function _make_term(cmd, opts)
  local buf  = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = opts.persist and "hide" or "wipe"
  vim.bo[buf].buflisted = false

  local term = { buf = buf, opts = opts, exited = false }
  term.win = open_term_win(buf, opts)

  local function close_term()
    for _, w in ipairs(vim.fn.win_findbuf(buf)) do
      pcall(vim.api.nvim_win_close, w, true)
    end
  end

  -- `jobstart(..., { term = true })` replaces the deprecated termopen().
  local ok, chan = pcall(vim.fn.jobstart, cmd, {
    term = true,
    cwd  = opts.cwd or vim.uv.cwd(),
    on_exit = function(_, code, _)
      term.exited = true
      if opts.on_exit then opts.on_exit(code) end
      vim.schedule(function()
        if vim.api.nvim_buf_is_valid(buf) then
          -- Once the process is done, q / <Esc> close the window from terminal mode too.
          vim.keymap.set("t", "q",     close_term, { buffer = buf, nowait = true })
          vim.keymap.set("t", "<Esc>", close_term, { buffer = buf, nowait = true })
        end
      end)
    end,
  })
  if not ok or chan <= 0 then
    require("gotools.ui.notify").error("failed to start terminal: " .. tostring(chan))
    term.exited = true
    chan = nil
  end
  term.chan = chan

  if vim.api.nvim_get_current_win() == term.win then
    vim.cmd("startinsert")
  end

  vim.keymap.set("n", "q",     close_term, { buffer = buf, nowait = true })
  vim.keymap.set("n", "<Esc>", close_term, { buffer = buf, nowait = true })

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
        existing.win = open_term_win(existing.buf, existing.opts)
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
    if not existing.exited and existing.chan then
      pcall(vim.fn.jobstop, existing.chan)
    end
    for _, w in ipairs(vim.fn.win_findbuf(existing.buf)) do
      pcall(vim.api.nvim_win_close, w, true)
    end
    pcall(vim.api.nvim_buf_delete, existing.buf, { force = true })
  end

  local term = _make_term(cmd, opts)
  term.cmd = cmd
  if key then
    state.set_terminal(key, term)
  end
  return term
end

---Open a persistent REPL-like terminal for Go commands.
function M.open_go_repl()
  return M.run_in_term(vim.o.shell, "Go Terminal", {
    key     = "go_repl",
    persist = true,
    shell   = true,
  })
end

---Show a read-only output window (not a real terminal, just buffer).
---@param lines string[]
---@param title? string
---@param hls?   table
---@param ft?    string
function M.show_output(lines, title, hls, ft)
  local buf  = win.scratch_buf(ft or "gotools_output", false)
  win.set_lines(buf, #lines > 0 and lines or { "(no output)" }, hls)
  local w = win.open_float(buf, {
    title   = title and (" " .. title .. " ") or " Output ",
    footer  = " q close ",
    w_ratio = 0.75,
    h_ratio = 0.7,
    zindex  = 60,
  })
  win.buf_map(buf, {
    ["q"]     = function() win.close(w) end,
    ["<Esc>"] = function() win.close(w) end,
  })
  return buf, w
end

return M
