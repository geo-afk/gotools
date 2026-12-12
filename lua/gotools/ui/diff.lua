-- lua/gotools/ui/diff.lua
-- Generic diff preview + accept/reject UI, using Neovim's native diff mode
-- (proper add/change/delete highlighting, folded context, synced scrolling).
local win = require("gotools.ui.window")
local M = {}

---Show a split float: left=current, right=proposed change.
---on_accept receives the new_lines table.
---@param original_lines string[]
---@param new_lines string[]
---@param title string
---@param on_accept fun(lines: string[])
---@param opts? { ft?: string, left_label?: string, right_label?: string }
function M.show(original_lines, new_lines, title, on_accept, opts)
  opts = opts or {}
  local ft = opts.ft or "go"
  local panes = win.open_split_float(" " .. title .. " ", {
    left_ft  = ft,
    right_ft = ft,
    w_ratio  = 0.9,
    h_ratio  = 0.8,
    footer   = " <CR>/a accept · r/q reject · <Tab> switch pane · ]c/[c next/prev change ",
  })

  win.set_lines(panes.left_buf, #original_lines > 0 and original_lines or { "" })
  win.set_lines(panes.right_buf, new_lines)

  vim.wo[panes.left_win].winbar  = " " .. (opts.left_label or "Original")
  vim.wo[panes.right_win].winbar = " " .. (opts.right_label or "Proposed")

  for _, w in ipairs({ panes.left_win, panes.right_win }) do
    vim.api.nvim_win_call(w, function() vim.cmd("diffthis") end)
    vim.wo[w].foldcolumn = "0"
    vim.wo[w].cursorline = true
  end
  -- Jump to the first change in the proposed pane.
  vim.api.nvim_win_call(panes.left_win, function()
    pcall(vim.cmd, "normal! gg]c")
  end)

  local closed = false
  local function close_all()
    if closed then return end
    closed = true
    for _, w in ipairs({ panes.left_win, panes.right_win }) do
      if vim.api.nvim_win_is_valid(w) then
        vim.api.nvim_win_call(w, function() pcall(vim.cmd, "diffoff") end)
      end
    end
    for _, w in ipairs({ panes.left_win, panes.right_win, panes.cont_win }) do
      win.close(w)
    end
  end

  local function accept()
    close_all()
    on_accept(new_lines)
  end

  for _, buf in ipairs({ panes.left_buf, panes.right_buf }) do
    win.buf_map(buf, {
      ["<CR>"] = accept,
      ["a"]    = accept,
      ["r"]    = close_all,
      ["q"]    = close_all,
      ["<Esc>"]= close_all,
      ["<Tab>"]= function()
        local cur = vim.api.nvim_get_current_win()
        vim.api.nvim_set_current_win(cur == panes.left_win and panes.right_win or panes.left_win)
      end,
    })
  end
end

---Apply lines to a buffer at a given range.
---@param bufnr integer
---@param lines string[]
---@param start_line integer  0-indexed
---@param end_line integer    0-indexed, exclusive
function M.apply_to_buf(bufnr, lines, start_line, end_line)
  vim.api.nvim_buf_set_lines(bufnr, start_line, end_line, false, lines)
end

return M
