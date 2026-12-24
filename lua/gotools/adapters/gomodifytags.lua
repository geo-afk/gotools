-- lua/gotools/adapters/gomodifytags.lua
local job     = require("gotools.async.job")
local tools   = require("gotools.tools")
local bufutil = require("gotools.utils.buf")
local diff_ui = require("gotools.ui.diff")
local glyphs  = require("gotools.ui.glyphs")
local win     = require("gotools.ui.window")
local notify  = require("gotools.ui.notify")
local M = {}

local SUPPORTED_TAGS = { "json", "yaml", "bson", "db", "validate", "xml", "toml", "form", "mapstructure" }
local TRANSFORMS = { "snakecase", "camelcase", "lispcase", "pascalcase", "titlecase", "keep" }
-- What each makes of a field named UserName.
local EXAMPLE = {
  snakecase = "user_name", camelcase = "userName", lispcase = "user-name",
  pascalcase = "UserName", titlecase = "User Name", keep = "UserName",
}

---Build gomodifytags command. Uses -offset (selects the struct around the
---cursor, including nested/generic structs) and -modified (operates on the
---unsaved buffer contents sent over stdin).
---@param file string
---@param offset integer  byte offset of the cursor
---@param opts table
local function build_cmd(file, offset, opts)
  local config = require("gotools.state").get("config")
  local cfg = config.gomodifytags or {}
  local cmd = { config.tools.gomodifytags.bin, "-file", file, "-modified", "-offset", tostring(offset) }

  if opts.add then
    vim.list_extend(cmd, { "-add-tags", table.concat(opts.add, ",") })
  end
  if opts.remove then
    vim.list_extend(cmd, { "-remove-tags", table.concat(opts.remove, ",") })
  end
  if opts.clear_options then
    table.insert(cmd, "-clear-options")
  end

  vim.list_extend(cmd, { "-transform", opts.transform or cfg.transform or "snakecase" })

  if opts.skip_unexported or cfg.skip_unexported then
    table.insert(cmd, "-skip-unexported")
  end

  vim.list_extend(cmd, { "-format", "json" })
  return cmd
end

local function edit_tags()
  local bufnr = vim.api.nvim_get_current_buf()
  local file  = bufutil.go_file(bufnr)
  if not file then
    notify.error("gomodifytags: not a Go file")
    return
  end

  local row, col = unpack(vim.api.nvim_win_get_cursor(0))
  local offset   = bufutil.byte_offset(bufnr, row, col)

  local panel_buf  = win.scratch_buf(nil, false)
  local tag_states = {}   -- { [tag] = "add"|"remove"|"none" }
  for _, t in ipairs(SUPPORTED_TAGS) do tag_states[t] = "none" end

  local cfg = require("gotools.state").get("config").gomodifytags or {}
  local t_idx = 1
  for i, t in ipairs(TRANSFORMS) do
    if t == cfg.transform then t_idx = i end
  end

  local tag_at = {}
  local panel_win

  local MARKS = {
    add    = { glyphs.get("add"), "GotoolsOk", "add" },
    remove = { glyphs.get("remove"), "GotoolsError", "remove" },
    none   = { glyphs.get("empty"), "GotoolsFaint", "" },
  }

  local function render_panel()
    local b = win.builder()
    b:add("")
    for _, tag in ipairs(SUPPORTED_TAGS) do
      local mark = MARKS[tag_states[tag]]
      b:add({
        { "  " }, { mark[1], mark[2] }, { "  " },
        { ("%-14s"):format(tag), tag_states[tag] ~= "none" and "GotoolsHeader" or nil },
        { mark[3], mark[2] },
      }, tag)
    end
    b:add("")
    b:add({ { "  Naming", "GotoolsSubHeader" }, { "  UserName ", "GotoolsDim" }, { glyphs.get("arrow"), "GotoolsFaint" },
      { " " .. EXAMPLE[TRANSFORMS[t_idx]], "GotoolsValue" } })
    local strip = { { " " } }
    for i, name in ipairs(TRANSFORMS) do
      strip[#strip + 1] = { " " .. name .. " ", i == t_idx and "GotoolsActive" or "GotoolsDim" }
    end
    b:add(strip)
    tag_at = b.meta
    win.set_lines(panel_buf, b.lines, b.hls)
  end

  local function tag_at_cursor()
    return tag_at[vim.api.nvim_win_get_cursor(panel_win)[1]]
  end

  local function set_state(state_name)
    return function()
      local t = tag_at_cursor()
      if not t then return end
      if state_name == "cycle" then
        local order = { none = "add", add = "remove", remove = "none" }
        tag_states[t] = order[tag_states[t]]
      else
        tag_states[t] = state_name
      end
      render_panel()
    end
  end

  local function cycle_transform(dir)
    return function()
      t_idx = ((t_idx - 1 + dir) % #TRANSFORMS) + 1
      render_panel()
    end
  end

  local function apply_tags()
    local add_tags, remove_tags = {}, {}
    for _, t in ipairs(SUPPORTED_TAGS) do
      if tag_states[t] == "add" then table.insert(add_tags, t) end
      if tag_states[t] == "remove" then table.insert(remove_tags, t) end
    end
    if #add_tags == 0 and #remove_tags == 0 then
      -- Convenience: <CR> on a tag line with nothing selected adds that tag.
      local t = tag_at_cursor()
      if not t then
        notify.warn("gomodifytags: no tags selected")
        return
      end
      add_tags = { t }
    end

    local valid = bufutil.guard(bufnr)
    local cmd = build_cmd(file, offset, {
      add       = #add_tags > 0 and add_tags or nil,
      remove    = #remove_tags > 0 and remove_tags or nil,
      transform = TRANSFORMS[t_idx],
    })

    job.run({
      cmd   = cmd,
      cwd   = vim.fn.fnamemodify(file, ":h"),
      stdin = bufutil.archive(file, bufutil.text(bufnr)),
      on_exit = function(code, stdout, stderr)
        if code ~= 0 then
          notify.error("gomodifytags: " .. vim.trim(stderr ~= "" and stderr or stdout))
          return
        end
        local ok, res = pcall(vim.json.decode, stdout)
        if not ok or type(res) ~= "table" or not res.lines then
          notify.error("gomodifytags: unexpected output")
          return
        end
        win.close(panel_win)

        local s, e = res.start, res["end"]
        local orig = vim.api.nvim_buf_get_lines(bufnr, s - 1, e, false)
        local shown = diff_ui.show(orig, res.lines, "struct tags", function(new_lines)
          if not valid() then
            notify.warn("gomodifytags: buffer changed since preview, not applied")
            return
          end
          vim.api.nvim_buf_set_lines(bufnr, s - 1, e, false, new_lines)
          notify.info("gomodifytags: tags updated")
        end, { left_label = ("%s:%d"):format(vim.fn.fnamemodify(file, ":t"), s) })
        if not shown then
          notify.info("gomodifytags: the struct already has these tags")
        end
      end,
    })
  end

  render_panel()
  panel_win = win.open_float(panel_buf, {
    title = { "struct tags", ("%s:%d"):format(vim.fn.fnamemodify(file, ":t"), row) },
    fit   = true,
    wrap  = false,
    keys  = {
      { "<CR>", apply_tags, "preview" },
      { "<Space>", set_state("cycle"), "cycle" },
      { "a", set_state("add"), "add" },
      { { "d", "x", "r" }, set_state("remove"), "remove" },
      { "n", set_state("none"), "clear" },
      { { "l", "<Right>" }, cycle_transform(1) },
      { { "h", "<Left>" }, cycle_transform(-1) },
      { "h/l", nil, "naming" },
    },
  })
  win.navigate(panel_win, panel_buf, function() return tag_at end)
end

---Show interactive tag editor UI
function M.edit_tags()
  tools.ensure("gomodifytags", edit_tags, { at_cursor = true })
end

return M
