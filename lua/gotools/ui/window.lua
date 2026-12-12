-- lua/gotools/ui/window.lua
-- Central floating window factory. No business logic.
local state = require("gotools.state")
local M = {}

local HL_NS = vim.api.nvim_create_namespace("gotools_win")

---@class WinSpec
---@field title?   string
---@field footer?  string    key hints shown in the bottom border
---@field width?   integer   absolute cols
---@field height?  integer   absolute rows
---@field w_ratio? number    0-1 fraction of &columns
---@field h_ratio? number    0-1 fraction of &lines
---@field row?     number    0-1 top offset fraction
---@field col?     number    0-1 left offset fraction
---@field border?  string|table
---@field blend?   integer   0-100
---@field zindex?  integer
---@field enter?   boolean

---Create a scratch buffer
---@param ft? string
---@param modifiable? boolean
---@return integer bufnr
function M.scratch_buf(ft, modifiable)
	local buf = vim.api.nvim_create_buf(false, true)
	vim.bo[buf].bufhidden = "wipe"
	vim.bo[buf].swapfile = false
	vim.bo[buf].buflisted = false
	if ft then
		vim.bo[buf].filetype = ft
	end
	if modifiable ~= nil then
		vim.bo[buf].modifiable = modifiable
	end
	return buf
end

local function clamp(v, lo, hi)
	return math.max(lo, math.min(hi, v))
end

---Usable editor area (excludes cmdline / statusline / tabline).
local function editor_size()
	local rows = vim.o.lines - vim.o.cmdheight - (vim.o.laststatus > 0 and 1 or 0)
	local tabline = (vim.o.showtabline == 2 or (vim.o.showtabline == 1 and #vim.api.nvim_list_tabpages() > 1)) and 1
		or 0
	return vim.o.columns, math.max(rows - tabline, 3)
end

local function border_of(spec, ui)
	return spec.border or ui.border or (vim.o.winborder ~= "" and vim.o.winborder) or "rounded"
end

---Open a floating window.
---@param buf integer
---@param spec WinSpec
---@return integer win_id
function M.open_float(buf, spec)
	spec = spec or {}
	local cfg = state.get("config") or {}
	local ui = cfg.ui or {}

	local function calc_dims()
		local cols, rows = editor_size()
		-- -2 leaves room for the border
		local w = spec.width or math.floor(cols * (spec.w_ratio or ui.width_ratio or 0.8))
		local h = spec.height or math.floor(rows * (spec.h_ratio or ui.height_ratio or 0.75))
		w = clamp(w, 10, cols - 2)
		h = clamp(h, 1, rows - 2)
		local r = spec.row and math.floor(rows * spec.row) or math.floor((rows - h) / 2) - 1
		local c = spec.col and math.floor(cols * spec.col) or math.floor((cols - w) / 2) - 1
		return { row = math.max(r, 0), col = math.max(c, 0), width = w, height = h }
	end

	local border = border_of(spec, ui)
	local has_border = border ~= "none" and border ~= ""
	local dims = calc_dims()
	local win_opts = {
		relative = "editor",
		row = dims.row,
		col = dims.col,
		width = dims.width,
		height = dims.height,
		style = "minimal",
		border = border,
		zindex = spec.zindex or 50,
	}
	-- Titles/footers require a border.
	if has_border and spec.title then
		win_opts.title = spec.title
		win_opts.title_pos = "center"
	end
	if has_border and spec.footer then
		win_opts.footer = spec.footer
		win_opts.footer_pos = "center"
	end

	local win = vim.api.nvim_open_win(buf, spec.enter ~= false, win_opts)

	vim.wo[win].winblend = spec.blend or ui.blend or 0
	vim.wo[win].wrap = true
	vim.wo[win].linebreak = true
	vim.wo[win].cursorline = true
	vim.wo[win].number = false
	vim.wo[win].signcolumn = "no"
	vim.wo[win].winhighlight = table.concat({
		"Normal:NormalFloat",
		"FloatBorder:GotoolsBorder",
		"FloatTitle:GotoolsTitle",
		"FloatFooter:GotoolsDim",
		"CursorLine:GotoolsSelected",
	}, ",")

	-- Re-center on resize
	local group = vim.api.nvim_create_augroup("GotoolsWinResize_" .. win, { clear = true })
	vim.api.nvim_create_autocmd("VimResized", {
		group = group,
		callback = function()
			if vim.api.nvim_win_is_valid(win) then
				local nd = calc_dims()
				vim.api.nvim_win_set_config(win, {
					relative = "editor",
					row = nd.row,
					col = nd.col,
					width = nd.width,
					height = nd.height,
				})
			else
				pcall(vim.api.nvim_del_augroup_by_id, group)
			end
		end,
	})

	state.push_win(win)

	vim.api.nvim_create_autocmd("WinClosed", {
		group = group,
		pattern = tostring(win),
		once = true,
		callback = function()
			state.remove_win(win)
			vim.schedule(function()
				pcall(vim.api.nvim_del_augroup_by_id, group)
			end)
		end,
	})

	return win
end

---Split an existing float into two panes: left content + right preview.
---Returns { cont_win, left_win, right_win, cont_buf, left_buf, right_buf }
function M.open_split_float(title, spec)
	spec = spec or {}
	local cfg = state.get("config") or {}
	local ui = cfg.ui or {}

	local function calc_dims()
		local cols, rows = editor_size()
		local w = spec.width or math.floor(cols * (spec.w_ratio or ui.width_ratio or 0.85))
		local h = spec.height or math.floor(rows * (spec.h_ratio or ui.height_ratio or 0.8))
		w = clamp(w, 20, cols - 2)
		h = clamp(h, 4, rows - 2)
		local r = math.max(math.floor((rows - h) / 2) - 1, 0)
		local c = math.max(math.floor((cols - w) / 2) - 1, 0)

		local ratio = spec.preview_ratio or 0.5
		local lw = math.floor(w * (1 - ratio)) - 1
		local rw = w - lw - 1
		return { row = r, col = c, width = w, height = h, lw = lw, rw = rw }
	end

	local d = calc_dims()
	local border = border_of(spec, ui)

	-- Container (provides border + title + footer)
	local cont_buf = M.scratch_buf()
	local cont_opts = {
		relative = "editor",
		row = d.row,
		col = d.col,
		width = d.width,
		height = d.height,
		style = "minimal",
		border = border,
		zindex = 48,
		focusable = false,
	}
	if border ~= "none" then
		cont_opts.title = title
		cont_opts.title_pos = "center"
		if spec.footer then
			cont_opts.footer = spec.footer
			cont_opts.footer_pos = "center"
		end
	end
	local cont_win = vim.api.nvim_open_win(cont_buf, false, cont_opts)
	vim.wo[cont_win].winhighlight =
		"Normal:NormalFloat,FloatBorder:GotoolsBorder,FloatTitle:GotoolsTitle,FloatFooter:GotoolsDim"

	local function pane_cfg(nd, side)
		return {
			relative = "editor",
			row = nd.row + 1,
			col = side == "left" and nd.col + 1 or nd.col + nd.lw + 2,
			width = side == "left" and nd.lw or nd.rw - 1,
			height = nd.height,
		}
	end

	local function open_pane(buf, side, enter)
		local o = pane_cfg(d, side)
		o.style = "minimal"
		o.border = "none"
		o.zindex = 50
		local w = vim.api.nvim_open_win(buf, enter, o)
		vim.wo[w].winhighlight = "Normal:NormalFloat,CursorLine:GotoolsSelected,WinBar:GotoolsHeader,WinBarNC:GotoolsDim"
		vim.wo[w].wrap = false
		vim.wo[w].number = false
		return w
	end

	local l_buf = M.scratch_buf(spec.left_ft, false)
	local r_buf = M.scratch_buf(spec.right_ft, false)
	local l_win = open_pane(l_buf, "left", true)
	local r_win = open_pane(r_buf, "right", false)
	vim.wo[l_win].cursorline = true

	-- Re-center handler
	local group = vim.api.nvim_create_augroup("GotoolsSplitResize_" .. cont_win, { clear = true })
	vim.api.nvim_create_autocmd("VimResized", {
		group = group,
		callback = function()
			if not vim.api.nvim_win_is_valid(cont_win) then
				return
			end
			local nd = calc_dims()
			vim.api.nvim_win_set_config(
				cont_win,
				{ relative = "editor", row = nd.row, col = nd.col, width = nd.width, height = nd.height }
			)
			if vim.api.nvim_win_is_valid(l_win) then
				vim.api.nvim_win_set_config(l_win, pane_cfg(nd, "left"))
			end
			if vim.api.nvim_win_is_valid(r_win) then
				vim.api.nvim_win_set_config(r_win, pane_cfg(nd, "right"))
			end
		end,
	})

	local closing = false
	local function close_panes()
		if closing then
			return
		end
		closing = true
		vim.schedule(function()
			pcall(vim.api.nvim_del_augroup_by_id, group)
			M.close(l_win)
			M.close(r_win)
			M.close(cont_win)
		end)
	end

	for _, w in ipairs({ cont_win, l_win, r_win }) do
		vim.api.nvim_create_autocmd("WinClosed", {
			group = group,
			pattern = tostring(w),
			once = true,
			callback = close_panes,
		})
	end

	-- Leaving both panes (e.g. <C-w>p, :wincmd) closes the whole view instead of
	-- leaving orphaned floats behind.
	vim.api.nvim_create_autocmd("WinEnter", {
		group = group,
		callback = function()
			local cur = vim.api.nvim_get_current_win()
			if cur ~= l_win and cur ~= r_win and vim.api.nvim_win_get_config(cur).relative == "" then
				close_panes()
			end
		end,
	})

	state.push_win(l_win)
	state.push_win(r_win)

	return {
		cont_win = cont_win,
		cont_buf = cont_buf,
		left_win = l_win,
		left_buf = l_buf,
		right_win = r_win,
		right_buf = r_buf,
	}
end

---Close a window safely and clean up state
---@param win integer
function M.close(win)
	if win and vim.api.nvim_win_is_valid(win) then
		pcall(vim.api.nvim_win_close, win, true)
	end
	state.remove_win(win)
end

---Highlight a byte range on one line. col_end = -1 means "to end of line".
---Out-of-range columns are clamped instead of raising errors.
---@param buf integer
---@param ns integer
---@param group string
---@param line integer 0-based
---@param col_start integer
---@param col_end integer
function M.hl(buf, ns, group, line, col_start, col_end)
	local opts = { hl_group = group, strict = false, priority = 150 }
	if col_end == -1 then
		opts.end_row = line + 1
		opts.end_col = 0
	else
		opts.end_row = line
		opts.end_col = col_end
	end
	pcall(vim.api.nvim_buf_set_extmark, buf, ns, line, col_start, opts)
end

---Set buffer lines with optional highlight groups per line.
---@param buf integer
---@param lines string[]
---@param hls? { line: integer, col_start: integer, col_end: integer, hl: string }[]
---@param ns? integer namespace (defaults to the shared gotools namespace)
function M.set_lines(buf, lines, hls, ns)
	if not vim.api.nvim_buf_is_valid(buf) then
		return
	end
	ns = ns or HL_NS
	vim.bo[buf].modifiable = true
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].modifiable = false
	vim.bo[buf].modified = false
	vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
	for _, h in ipairs(hls or {}) do
		M.hl(buf, ns, h.hl, h.line, h.col_start, h.col_end)
	end
end

---Line builder that computes highlight ranges in *bytes*, so multi-byte icons
---(✓ ✗ ⟳ 📦 …) never shift the highlights of the text that follows them.
---
---  local b = win.builder()
---  b:add({ { "  " }, { "✓", "GotoolsOk" }, { "  name" } }, { kind = "test" })
---  win.set_lines(buf, b.lines, b.hls)
---@return { lines: string[], hls: table[], meta: table<integer, any>, add: fun(self, chunks: string|table[], meta?: any): integer }
function M.builder()
	local b = { lines = {}, hls = {}, meta = {} }
	---@param chunks string|table[]  plain string, or list of { text, hl_group? }
	---@param meta? any  stored at b.meta[lnum] (1-based) for cursor lookups
	---@return integer lnum 1-based line number of the added line
	function b:add(chunks, meta)
		local row = #self.lines
		if type(chunks) == "string" then
			chunks = { { chunks } }
		end
		local parts, col = {}, 0
		for _, c in ipairs(chunks) do
			local text = c[1] or ""
			if c[2] and #text > 0 then
				table.insert(self.hls, { line = row, col_start = col, col_end = col + #text, hl = c[2] })
			end
			parts[#parts + 1] = text
			col = col + #text
		end
		self.lines[row + 1] = table.concat(parts)
		if meta ~= nil then
			self.meta[row + 1] = meta
		end
		return row + 1
	end
	return b
end

---Find the nearest metadata entry to `row` (exact match first, then the
---closest line above — i.e. the entry the cursor visually belongs to).
---@param meta table<integer, any>
---@param row integer 1-based
---@param max_up? integer
function M.meta_at(meta, row, max_up)
	for d = 0, max_up or 0 do
		if meta[row - d] then
			return meta[row - d]
		end
	end
	return nil
end

---Map keys inside a window/buffer
---@param buf integer
---@param maps table<string, function>
function M.buf_map(buf, maps)
	for lhs, rhs in pairs(maps) do
		vim.keymap.set("n", lhs, rhs, { buffer = buf, nowait = true, silent = true })
	end
end

return M
