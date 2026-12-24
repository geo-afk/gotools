-- lua/gotools/ui/notify.lua
-- Notifications, the install panel and the tool dashboard.
local glyphs = require("gotools.ui.glyphs")
local M = {}

---Notification plugins show the title we pass. Neovim's own vim.notify ignores
---it, so only then does the message itself say where it comes from.
local function send(msg, level)
  local source = debug.getinfo(vim.notify, "S").source
  if source:find("vim/_core/editor", 1, true) or source:find("vim/_editor", 1, true) then
    msg = "[gotools] " .. msg
  end
  vim.notify(msg, level, { title = "gotools" })
end

function M.info(msg) send(msg, vim.log.levels.INFO) end
function M.warn(msg) send(msg, vim.log.levels.WARN) end
function M.error(msg) send(msg, vim.log.levels.ERROR) end

---Show a floating panel listing missing tools with one-key install.
---@param missing string[]
function M.missing_tools(missing)
  if #missing == 0 then
    M.info("all tools are installed")
    return
  end

  local win_mod = require("gotools.ui.window")
  local tools   = require("gotools.tools")
  local b = win_mod.builder()

  b:add("")
  for _, name in ipairs(missing) do
    b:add({
      { "  " }, { glyphs.get("error"), "GotoolsError" }, { "  " },
      { ("%-14s"):format(name), "GotoolsHeader" },
      { ("%-26s"):format(tools.purpose[name] or "") },
      { tools.install_cmd(tools.spec(name)), "GotoolsDim" },
    }, { name = name })
  end

  local buf = win_mod.scratch_buf("gotools_install", false)
  win_mod.set_lines(buf, b.lines, b.hls)

  local win
  local function install(names)
    win_mod.close(win)
    tools.install(names, function()
      -- Still something left: back to the list.
      local left = tools.missing(missing)
      if #left > 0 then M.missing_tools(left) end
    end)
  end

  win = win_mod.open_float(buf, {
    title = { "install", ("%d missing"):format(#missing) },
    fit   = true,
    wrap  = false,
    keys  = {
      { "<CR>", function()
        local item = b.meta[vim.api.nvim_win_get_cursor(win)[1]]
        if item then install({ item.name }) end
      end, "install" },
      { "I", function() install(missing) end, "install all" },
    },
  })
  win_mod.navigate(win, buf, function() return b.meta end)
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

  local buf = win_mod.scratch_buf("gotools_status", false)
  local win, meta
  local go_version, checking

  local function title()
    return { "go tools", go_version or "" }
  end

  local function render()
    if not vim.api.nvim_buf_is_valid(buf) then return end
    local b = win_mod.builder()
    local installed = #vim.tbl_filter(state.tool_ok, names)
    local gauge = glyphs.gauge(installed, #names, 20)

    b:add("")
    b:add({ { "  " }, gauge[1], gauge[2], { ("  %d of %d installed"):format(installed, #names), "GotoolsDim" } })

    local function row(name, ok, optional, version)
      local icon, hl = "ok", "GotoolsOk"
      if not ok then
        icon, hl = optional and "pending" or "error", optional and "GotoolsDim" or "GotoolsError"
      end
      b:add({
        { "  " }, { glyphs.get(icon), hl },
        { "  " }, { ("%-14s"):format(name), ok and "GotoolsHeader" or hl },
        { ("%-26s"):format(tools.purpose[name] or "") },
        { version, ok and "GotoolsValue" or hl },
      }, { name = name })
    end

    local function section(label, optional)
      local shown = vim.tbl_filter(function(n) return (tools.on_demand[n] or false) == optional end, names)
      if #shown == 0 then return end
      b:add("")
      b:add({ { "  " .. label, "GotoolsSubHeader" } })
      if not optional then
        row("go", vim.fn.executable("go") == 1, false, go_version or (vim.fn.executable("go") == 1 and "" or "missing"))
      end
      for _, name in ipairs(shown) do
        local ok = state.tool_ok(name)
        local version = state.tool_version(name)
        row(name, ok, optional, ok and (version and "v" .. version or checking and glyphs.get("ellipsis") or "installed")
          or "missing")
      end
    end
    section("Tools", false)
    section("Optional", true)

    meta = b.meta
    win_mod.set_lines(buf, b.lines, b.hls)
    if win then win_mod.update(win, { title = title() }) end
  end

  local function check()
    for _, name in ipairs(names) do state.set_tool_status(name, nil) end
    tools.missing(names)
    checking = true
    render()
    detect.go_version(function(version)
      go_version = version
      render()
    end)
    detect.fetch_versions(cfg.tools, function()
      checking = false
      render()
    end)
  end
  check()

  local function install(list)
    win_mod.close(win)
    tools.install(list, function()
      for _, name in ipairs(list) do state.clear_tool_version(name) end
      M.status_dashboard()
    end)
  end

  win = win_mod.open_float(buf, {
    title = title(),
    fit   = true,
    wrap  = false,
    keys  = {
      { { "<CR>", "u" }, function()
        local item = meta[vim.api.nvim_win_get_cursor(win)[1]]
        if not item then return end
        if item.name == "go" and vim.fn.executable("go") == 1 then
          M.info("go is installed: update it with your package manager or from https://go.dev/dl/")
          return
        end
        install({ item.name })
      end, "install / update" },
      { "I", function()
        local missing = tools.missing(names)
        if #missing > 0 then win_mod.close(win) end
        M.missing_tools(missing)
      end, "missing" },
      { "R", function()
        state.clear_tool_versions()
        check()
      end, "refresh" },
    },
  })
  win_mod.navigate(win, buf, function() return meta end)
end

return M
