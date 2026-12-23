-- lua/gotools/adapters/gomodifytags.lua
local job     = require("gotools.async.job")
local tools   = require("gotools.tools")
local bufutil = require("gotools.utils.buf")
local diff_ui = require("gotools.ui.diff")
local win     = require("gotools.ui.window")
local notify  = require("gotools.ui.notify")
local M = {}

local SUPPORTED_TAGS = { "json", "yaml", "bson", "db", "validate", "xml", "toml", "form", "mapstructure" }
local TRANSFORMS = { "snakecase", "camelcase", "lispcase", "pascalcase", "titlecase", "keep" }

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

  local first_tag_line
  local tag_at = {}

  local function render_panel()
    local b = win.builder()
    b:add({ { "  File: " .. vim.fn.fnamemodify(file, ":t") .. "  Line: " .. row, "GotoolsDim" } })
    b:add("")
    tag_at = {}
    for _, tag in ipairs(SUPPORTED_TAGS) do
      local s    = tag_states[tag]
      local icon = s == "add" and "+" or s == "remove" and "-" or " "
      local hl_g = s == "add" and "GotoolsOk" or s == "remove" and "GotoolsError" or "GotoolsDim"
      local l = b:add({
        { "  [" }, { icon, hl_g }, { "]  " },
        { tag, s ~= "none" and "GotoolsHeader" or nil },
      })
      tag_at[l] = tag
      first_tag_line = first_tag_line or l
    end
    b:add("")
    b:add({ { "  Transform:  " }, { "← " .. TRANSFORMS[t_idx] .. " →", "GotoolsValue" }, { "  (h/l)", "GotoolsDim" } })
    win.set_lines(panel_buf, b.lines, b.hls)
  end

  render_panel()
  local panel_win = win.open_float(panel_buf, {
    title   = " Struct Tags ",
    footer  = " a add · d/x remove · n none · <Space> cycle · <CR> preview · q cancel ",
    height  = #SUPPORTED_TAGS + 5,
    w_ratio = 0.45,
  })
  vim.api.nvim_win_set_cursor(panel_win, { first_tag_line, 0 })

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
        diff_ui.show(orig, res.lines, "gomodifytags preview", function(new_lines)
          if not valid() then
            notify.warn("gomodifytags: buffer changed since preview, not applied")
            return
          end
          vim.api.nvim_buf_set_lines(bufnr, s - 1, e, false, new_lines)
          notify.info("gomodifytags: tags updated")
        end)
      end,
    })
  end

  win.buf_map(panel_buf, {
    ["<CR>"]    = apply_tags,
    ["q"]       = function() win.close(panel_win) end,
    ["<Esc>"]   = function() win.close(panel_win) end,
    ["a"]       = set_state("add"),
    ["d"]       = set_state("remove"),
    ["x"]       = set_state("remove"),
    ["r"]       = set_state("remove"),
    ["n"]       = set_state("none"),
    ["<Space>"] = set_state("cycle"),
    ["<Right>"] = cycle_transform(1),
    ["l"]       = cycle_transform(1),
    ["<Left>"]  = cycle_transform(-1),
    ["h"]       = cycle_transform(-1),
  })
end

---Show interactive tag editor UI
function M.edit_tags()
  tools.ensure("gomodifytags", edit_tags, { at_cursor = true })
end

return M
