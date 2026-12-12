-- lua/gotools/ui/notify.lua
local M = {}

local PREFIX = "gotools"

local function fmt_msg(msg) return ("[%s] %s"):format(PREFIX, msg) end

function M.info(msg)
  vim.notify(fmt_msg(msg), vim.log.levels.INFO, { title = "gotools" })
end

function M.warn(msg)
  vim.notify(fmt_msg(msg), vim.log.levels.WARN, { title = "gotools" })
end

function M.error(msg)
  vim.notify(fmt_msg(msg), vim.log.levels.ERROR, { title = "gotools" })
end

---Show a floating panel listing missing tools with one-click install.
---@param missing { name: string, cfg: table }[]
function M.missing_tools(missing)
  if #missing == 0 then
    M.info("all tools are installed ✓")
    return
  end

  local win_mod = require("gotools.ui.window")
  local detect  = require("gotools.utils.detect")
  local b = win_mod.builder()

  b:add("")
  for _, t in ipairs(missing) do
    local cmd = detect.install_cmd(t.cfg)
    b:add({
      { "  " }, { "✗", "GotoolsError" }, { "  " },
      { ("%-14s"):format(t.name), "GotoolsWarn" },
      { "  " }, { cmd, "GotoolsDim" },
    }, { cmd = cmd, name = t.name })
  end

  local buf = win_mod.scratch_buf("gotools_install", false)
  win_mod.set_lines(buf, b.lines, b.hls)

  local win = win_mod.open_float(buf, {
    title   = " Missing Go Tools ",
    footer  = " <CR> install selected · I install all · q close ",
    height  = #b.lines + 1,
    w_ratio = 0.6,
  })
  pcall(vim.api.nvim_win_set_cursor, win, { 2, 0 })

  local function install_line(lnum)
    local a = b.meta[lnum]
    if not a then return end
    M.info("Installing " .. a.name .. "…")
    require("gotools.ui.terminal").run_in_term(a.cmd, "Install: " .. a.name, { persist = false })
  end

  local function install_all()
    local cmds = {}
    for _, a in pairs(b.meta) do table.insert(cmds, a.cmd) end
    -- `;` works in sh, cmd.exe and every PowerShell version; one failure
    -- doesn't stop the remaining installs.
    local sep = vim.o.shell:match("cmd") and " & " or "; "
    M.info("Installing all missing tools…")
    require("gotools.ui.terminal").run_in_term(table.concat(cmds, sep), "Install: all tools", { persist = false })
  end

  win_mod.buf_map(buf, {
    ["<CR>"] = function()
      install_line(vim.api.nvim_win_get_cursor(win)[1])
    end,
    ["I"] = install_all,
    ["q"] = function() win_mod.close(win) end,
    ["<Esc>"] = function() win_mod.close(win) end,
  })
end

function M.install_prompt(name, cfg)
  M.missing_tools({ { name = name, cfg = cfg } })
end

---Show tool status dashboard
function M.status_dashboard()
  local state   = require("gotools.state")
  local win_mod = require("gotools.ui.window")
  local detect  = require("gotools.utils.detect")
  local cfg     = state.get("config")

  detect.validate_all(cfg.tools, { quiet = true })

  local names = vim.tbl_keys(cfg.tools)
  table.sort(names)

  local buf = win_mod.scratch_buf("gotools_status", false)

  local function render()
    if not vim.api.nvim_buf_is_valid(buf) then return end
    local b = win_mod.builder()
    b:add("")
    local go_ok = vim.fn.executable("go") == 1
    b:add({
      { "  " }, { go_ok and "✓" or "✗", go_ok and "GotoolsStatusOk" or "GotoolsStatusMissing" },
      { "  " }, { ("%-14s"):format("go"), "GotoolsHeader" },
      { go_ok and "  (required)" or "  not found in PATH (required)", "GotoolsDim" },
    })
    for _, name in ipairs(names) do
      local status  = state.get("tool_status")[name] or "unknown"
      local ver     = state.tool_version(name)
      local ok      = status == "ok"
      b:add({
        { "  " }, { ok and "✓" or "✗", ok and "GotoolsStatusOk" or "GotoolsStatusMissing" },
        { "  " }, { ("%-14s"):format(name), "GotoolsHeader" },
        { ok and (ver and ("  v" .. ver) or "  …") or "  missing", "GotoolsDim" },
      })
    end
    win_mod.set_lines(buf, b.lines, b.hls)
  end

  render()
  local win = win_mod.open_float(buf, {
    title   = " Go Tools Status ",
    footer  = " I install missing · R re-check · q close ",
    height  = #names + 3,
    w_ratio = 0.45,
  })
  detect.fetch_versions(cfg.tools, render)

  win_mod.buf_map(buf, {
    ["R"] = function()
      for name in pairs(cfg.tools) do state.set_tool_status(name, nil) end
      state.clear_tool_versions()
      detect.validate_all(cfg.tools, { quiet = true })
      render()
      detect.fetch_versions(cfg.tools, render)
    end,
    ["I"] = function()
      win_mod.close(win)
      M.missing_tools(detect.validate_all(cfg.tools, { quiet = true }))
    end,
    ["q"]     = function() win_mod.close(win) end,
    ["<Esc>"] = function() win_mod.close(win) end,
  })
end

return M
