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

---Show a floating panel listing missing tools with one-key install.
---@param missing string[]
function M.missing_tools(missing)
  if #missing == 0 then
    M.info("all tools are installed ✓")
    return
  end

  local win_mod = require("gotools.ui.window")
  local tools   = require("gotools.tools")
  local b = win_mod.builder()

  b:add("")
  for _, name in ipairs(missing) do
    b:add({
      { "  " }, { "✗", "GotoolsError" }, { "  " },
      { ("%-14s"):format(name), "GotoolsWarn" },
      { "  " }, { tools.install_cmd(tools.spec(name)), "GotoolsDim" },
    }, { name = name })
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

  local function install(names)
    win_mod.close(win)
    tools.install(names, function()
      -- Still something left: back to the list.
      local left = tools.missing(missing)
      if #left > 0 then M.missing_tools(left) end
    end)
  end

  win_mod.buf_map(buf, {
    ["<CR>"] = function()
      local a = b.meta[vim.api.nvim_win_get_cursor(win)[1]]
      if a then install({ a.name }) end
    end,
    ["I"] = function() install(missing) end,
    ["q"] = function() win_mod.close(win) end,
    ["<Esc>"] = function() win_mod.close(win) end,
  })
end

---Show tool status dashboard
function M.status_dashboard()
  local state   = require("gotools.state")
  local win_mod = require("gotools.ui.window")
  local detect  = require("gotools.utils.detect")
  local tools   = require("gotools.tools")
  local cfg     = state.get("config")

  local names = vim.tbl_keys(cfg.tools)
  table.sort(names)
  tools.missing(names)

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
      tools.missing(names)
      render()
      detect.fetch_versions(cfg.tools, render)
    end,
    ["I"] = function()
      win_mod.close(win)
      M.missing_tools(tools.missing(names))
    end,
    ["q"]     = function() win_mod.close(win) end,
    ["<Esc>"] = function() win_mod.close(win) end,
  })
end

return M
