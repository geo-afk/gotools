-- lua/gotools/adapters/iferr.lua
local job    = require("gotools.async.job")
local tools  = require("gotools.tools")
local notify = require("gotools.ui.notify")
local M = {}

---Detect the cursor position offset within the file (byte offset for iferr)
---@param bufnr integer
---@param row integer  0-indexed
---@return integer  byte offset
local function byte_offset(bufnr, row)
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, row, false)
  local offset = 0
  for _, l in ipairs(lines) do
    offset = offset + #l + 1  -- +1 for newline
  end
  return offset
end

local function run()
  local bufnr  = vim.api.nvim_get_current_buf()
  local file   = vim.api.nvim_buf_get_name(bufnr)
  if not file:match("%.go$") then
    notify.error("iferr: not a Go file")
    return
  end

  local winid    = vim.api.nvim_get_current_win()
  local row, col = unpack(vim.api.nvim_win_get_cursor(winid))
  local offset   = byte_offset(bufnr, row - 1) + col
  local bufutil  = require("gotools.utils.buf")
  local valid    = bufutil.guard(bufnr)
  local bin      = require("gotools.state").get("config").tools.iferr.bin

  local content  = bufutil.text(bufnr)

  local snippet  = {}
  job.run({
    cmd      = { bin, "-pos", tostring(offset) },
    stdin    = content,
    on_stdout= function(line) table.insert(snippet, line) end,
    on_exit  = function(code, _, stderr)
      if code ~= 0 or #snippet == 0 then
        notify.error("iferr: " .. (stderr ~= "" and vim.trim(stderr) or "no output (is the cursor inside a function?)"))
        return
      end
      if not valid() then
        notify.warn("iferr: buffer changed while running, not inserted")
        return
      end

      -- Determine indentation from current line
      local cur_line = vim.api.nvim_buf_get_lines(bufnr, row - 1, row, false)[1] or ""
      local indent   = cur_line:match("^(%s*)") or ""

      -- Apply indentation to snippet lines
      local indented = vim.tbl_map(function(l)
        return l ~= "" and (indent .. l) or l
      end, snippet)

      -- Insert after current line
      vim.api.nvim_buf_set_lines(bufnr, row, row, false, indented)

      -- Move cursor to end of inserted block
      if vim.api.nvim_win_is_valid(winid) and vim.api.nvim_win_get_buf(winid) == bufnr then
        vim.api.nvim_win_set_cursor(winid, { row + #indented, #indent })
      end
    end,
  })
end

---Insert iferr snippet at cursor.
---`iferr` reads from stdin and outputs the snippet.
function M.run()
  tools.ensure("iferr", run, { at_cursor = true })
end

return M
