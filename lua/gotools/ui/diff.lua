-- lua/gotools/ui/diff.lua
-- Diff preview + accept/reject UI, using Neovim's native diff mode
-- (proper add/change/delete highlighting, folded context, synced scrolling).
local glyphs = require("gotools.ui.glyphs")
local win = require("gotools.ui.window")
local M = {}

local diff_fn = (vim.text and vim.text.diff) or vim.diff

local function joined(lines)
  return #lines > 0 and table.concat(lines, "\n") .. "\n" or ""
end

---Show the current text on the left and the proposed text on the right.
---on_accept receives the new_lines table. Returns false, without opening
---anything, if both are the same.
---@param original_lines string[]
---@param new_lines string[]
---@param title string
---@param on_accept fun(lines: string[])
---@param opts? { ft?: string, left_label?: string }
---@return boolean shown
function M.show(original_lines, new_lines, title, on_accept, opts)
  opts = opts or {}
  local hunks = diff_fn(joined(original_lines), joined(new_lines), { result_type = "indices" })
  if #hunks == 0 then
    return false
  end
  local added, removed = 0, 0
  for _, h in ipairs(hunks) do
    removed, added = removed + h[2], added + h[4]
  end

  local panes
  local function accept()
    panes.close()
    on_accept(new_lines)
  end
  panes = win.open_split({
    ft    = opts.ft or "go",
    lines = math.max(#original_lines, #new_lines) + removed + 1,
    left  = { title = { title, opts.left_label or "current" } },
    right = { title = {
      "proposed",
      { "+" .. added, "GotoolsOk" },
      { glyphs.tier() == "ascii" and "-" .. removed or "−" .. removed, "GotoolsError" },
    } },
    keys  = {
      { { "<CR>", "a" }, accept, "accept" },
      { "r", function() panes.close() end, "reject" },
      { "]c", nil, "next change" },
      { "[c", nil, "previous" },
      { "<Tab>", function()
        local cur = vim.api.nvim_get_current_win()
        vim.api.nvim_set_current_win(cur == panes.left_win and panes.right_win or panes.left_win)
      end, "switch pane" },
    },
  })

  win.set_lines(panes.left_buf, #original_lines > 0 and original_lines or { "" })
  win.set_lines(panes.right_buf, new_lines)
  for _, w in ipairs({ panes.left_win, panes.right_win }) do
    vim.api.nvim_win_call(w, function() vim.cmd("diffthis") end)
    vim.api.nvim_set_option_value("foldcolumn", "0", { win = w, scope = "local" })
  end

  -- `]c` from the top would skip a change that starts on the first line.
  local first = math.min(math.max(hunks[1][3], 1), #new_lines)
  pcall(vim.api.nvim_win_set_cursor, panes.right_win, { first, 0 })
  return true
end

return M
