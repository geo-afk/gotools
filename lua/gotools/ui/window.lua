-- lua/gotools/ui/window.lua
-- Central floating window factory. No business logic.
local chrome = require("gotools.ui.chrome")
local state = require("gotools.state")
local M = {}

local HL_NS = vim.api.nvim_create_namespace("gotools_win")

---@class WinSpec
---@field title?   string|(string|table)[]  name, then details (see ui/chrome.lua)
---@field keys?    { [1]: string|string[], [2]: function|nil, [3]: string|nil }[]
---                keys, action, hint. No hint: bound but not shown in the
---                footer. No action: shown only (Neovim's own keys).
---@field close?   fun()     what q / <Esc> do (default: close the window)
---@field fit?     boolean   size to the buffer's contents
---@field width?   integer   absolute cols
---@field height?  integer   absolute rows
---@field w_ratio? number    0-1 fraction of &columns
---@field h_ratio? number    0-1 fraction of &lines
---@field border?  string|table
---@field blend?   integer   0-100
---@field zindex?  integer
---@field enter?   boolean
---@field wrap?    boolean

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

---Area floats may cover: everything but the tabline, statusline and cmdline.
---@return { row: integer, cols: integer, rows: integer }
local function screen()
	local top = (vim.o.showtabline == 2 or (vim.o.showtabline == 1 and #vim.api.nvim_list_tabpages() > 1)) and 1 or 0
	local bottom = vim.o.cmdheight + (vim.o.laststatus > 0 and 1 or 0)
	return { row = top, cols = vim.o.columns, rows = math.max(vim.o.lines - top - bottom, 3) }
end

local function ui_config()
	return (state.get("config") or {}).ui or {}
end

local function border_of(spec)
	return spec.border or ui_config().border or (vim.o.winborder ~= "" and vim.o.winborder) or "rounded"
end

local function set_option(win, name, value)
	vim.api.nvim_set_option_value(name, value, { win = win, scope = "local" })
end

local function first_key(keys)
	return type(keys) == "table" and keys[1] or keys
end

local function hints_of(spec)
	local out = {}
	for _, key in ipairs(spec.keys or {}) do
		if key[3] then
			table.insert(out, { first_key(key[1]), key[3] })
		end
	end
	if spec.close ~= false then
		table.insert(out, { "q", "close" })
	end
	return out
end

local function bind(buf, spec, close)
	for _, key in ipairs(spec.keys or {}) do
		if key[2] then
			for _, lhs in ipairs(type(key[1]) == "table" and key[1] or { key[1] }) do
				vim.keymap.set("n", lhs, key[2], { buffer = buf, nowait = true, silent = true, desc = key[3] })
			end
		end
	end
	if spec.close ~= false then
		for _, lhs in ipairs({ "q", "<Esc>" }) do
			vim.keymap.set("n", lhs, close, { buffer = buf, nowait = true, silent = true, desc = "close" })
		end
	end
end

---Put the title and key hints into a window config, cut to its width.
local function decorate(config, title, hints, border)
	config.border = border
	if border == "none" or border == "" then
		return config -- titles and footers live in the border
	end
	if title then
		config.title = chrome.title(title, config.width)
		config.title_pos = "left"
	end
	if hints and #hints > 0 then
		config.footer = chrome.hints(hints, config.width)
		config.footer_pos = "right"
	end
	return config
end

---Width and height that show the whole buffer, its title and its key hints.
local function content_size(buf, spec)
	local wide = math.max(
		chrome.width(chrome.title(spec.title or "", 1000)),
		chrome.width(chrome.hints(hints_of(spec), 1000))
	)
	local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
	for _, line in ipairs(lines) do
		wide = math.max(wide, vim.api.nvim_strwidth(line) + 2)
	end
	return wide, #lines + 1
end

local function float_config(buf, spec)
	local ui, area, border = ui_config(), screen(), border_of(spec)
	local pad = (border == "none" or border == "") and 0 or 2
	local w = spec.width or math.floor(area.cols * (spec.w_ratio or ui.width_ratio or 0.8))
	local h = spec.height or math.floor(area.rows * (spec.h_ratio or ui.height_ratio or 0.75))
	if spec.fit then
		w, h = content_size(buf, spec)
	end
	w = clamp(w, 10, math.max(area.cols - pad, 10))
	h = clamp(h, 1, math.max(area.rows - pad, 1))
	return decorate({
		relative = "editor",
		row = area.row + math.max(math.floor((area.rows - h - pad) / 2), 0),
		col = math.max(math.floor((area.cols - w - pad) / 2), 0),
		width = w,
		height = h,
	}, spec.title, hints_of(spec), border)
end

local WINHL = table.concat({
	"Normal:NormalFloat",
	"FloatBorder:GotoolsBorder",
	"FloatTitle:GotoolsTitle",
	"FloatFooter:GotoolsDim",
	"CursorLine:GotoolsSelected",
}, ",")

---Run `layout` whenever the editor is resized, until `win` closes.
local function track(win, layout, on_close)
	local group = vim.api.nvim_create_augroup("GotoolsWin_" .. win, { clear = true })
	vim.api.nvim_create_autocmd("VimResized", { group = group, callback = layout })
	vim.api.nvim_create_autocmd("WinClosed", {
		group = group,
		pattern = tostring(win),
		once = true,
		callback = function()
			state.remove_win(win)
			vim.schedule(function()
				pcall(vim.api.nvim_del_augroup_by_id, group)
			end)
			if on_close then
				on_close()
			end
		end,
	})
	state.push_win(win)
	return group
end

local specs = {} -- { [win] = WinSpec } of open floats

---Lay a float out again, after its contents or parts of its spec changed.
---@param win integer
---@param changes? WinSpec
function M.update(win, changes)
	local spec = specs[win]
	if not spec or not vim.api.nvim_win_is_valid(win) then
		return
	end
	for k, v in pairs(changes or {}) do
		spec[k] = v
	end
	local buf = vim.api.nvim_win_get_buf(win)
	if changes and changes.keys then
		bind(buf, spec, spec.close or function()
			M.close(win)
		end)
	end
	vim.api.nvim_win_set_config(win, float_config(buf, spec))
end

---Open a floating window.
---@param buf integer
---@param spec WinSpec
---@return integer win_id
function M.open_float(buf, spec)
	spec = vim.tbl_extend("force", {}, spec or {})
	local config = float_config(buf, spec)
	config.style = "minimal"
	config.zindex = spec.zindex or 50
	local win = vim.api.nvim_open_win(buf, spec.enter ~= false, config)
	specs[win] = spec

	set_option(win, "winblend", spec.blend or ui_config().blend or 0)
	set_option(win, "wrap", spec.wrap ~= false)
	set_option(win, "linebreak", true)
	set_option(win, "breakindent", true)
	set_option(win, "cursorline", true)
	set_option(win, "winhighlight", WINHL)

	bind(buf, spec, spec.close or function()
		M.close(win)
	end)
	track(win, function()
		M.update(win)
	end, function()
		specs[win] = nil
	end)
	return win
end

---Two bordered panes side by side. They close together, and when the focus
---leaves both.
---@param spec { left: table, right: table, keys: table, ft: string, lines?: integer }
---  left / right: { title }. Keys are bound in both panes.
---@return { left_win: integer, left_buf: integer, right_win: integer, right_buf: integer, close: fun() }
function M.open_split(spec)
	local border = border_of(spec)
	local pad = (border == "none" or border == "") and 0 or 2

	local function pane_config(side)
		local area = screen()
		local w = clamp(math.floor(area.cols * 0.92), 24, math.max(area.cols, 24))
		local h = clamp(math.floor(area.rows * 0.85) - pad, 3, math.max(area.rows - pad, 3))
		h = math.min(h, math.max(spec.lines or h, 8))
		local left = math.max(math.floor((w - 2 * pad - (pad == 0 and 1 or 0)) / 2), 5)
		local right = math.max(w - 2 * pad - (pad == 0 and 1 or 0) - left, 5)
		local col = math.max(math.floor((area.cols - w) / 2), 0)
		local config = {
			relative = "editor",
			row = area.row + math.max(math.floor((area.rows - h - pad) / 2), 0),
			col = side == "left" and col or col + left + math.max(pad, 1),
			width = side == "left" and left or right,
			height = h,
		}
		return decorate(config, spec[side].title, side == "right" and hints_of(spec) or nil, border)
	end

	local wins, bufs = {}, {}
	local closing = false
	local function close()
		if closing then
			return
		end
		closing = true
		M.close(wins.left)
		M.close(wins.right)
	end

	for _, side in ipairs({ "left", "right" }) do
		bufs[side] = M.scratch_buf(spec.ft, false)
		local config = pane_config(side)
		config.style = "minimal"
		config.zindex = 50
		wins[side] = vim.api.nvim_open_win(bufs[side], side == "right", config)
		set_option(wins[side], "winhighlight", WINHL)
		set_option(wins[side], "winblend", ui_config().blend or 0)
		set_option(wins[side], "wrap", false)
		set_option(wins[side], "cursorline", true)
		bind(bufs[side], spec, close)
	end

	for _, side in ipairs({ "left", "right" }) do
		track(wins[side], function()
			if vim.api.nvim_win_is_valid(wins[side]) then
				vim.api.nvim_win_set_config(wins[side], pane_config(side))
			end
		end, function()
			vim.schedule(close)
		end)
	end
	vim.api.nvim_create_autocmd("WinEnter", {
		group = "GotoolsWin_" .. wins.right,
		callback = function()
			local cur = vim.api.nvim_get_current_win()
			if cur ~= wins.left and cur ~= wins.right and vim.api.nvim_win_get_config(cur).relative == "" then
				vim.schedule(close)
			end
		end,
	})

	return {
		left_win = wins.left,
		left_buf = bufs.left,
		right_win = wins.right,
		right_buf = bufs.right,
		close = close,
	}
end

---Make j/k move from entry to entry of a list, over headings and gaps, and put
---the cursor on the first one. Consecutive lines sharing a meta are one entry.
---@param win integer
---@param buf integer
---@param meta fun(): table<integer, any> current line metadata
function M.navigate(win, buf, meta)
	local function starts()
		local out, m = {}, meta()
		for row = 1, vim.api.nvim_buf_line_count(buf) do
			if m[row] and m[row] ~= m[row - 1] then
				table.insert(out, row)
			end
		end
		return out
	end
	local function go(pick)
		return function()
			local rows = starts()
			if #rows == 0 then
				return
			end
			local row, at = vim.api.nvim_win_get_cursor(win)[1], 1
			for i, r in ipairs(rows) do
				if r <= row then
					at = i
				end
			end
			local target = clamp(pick(at, #rows), 1, #rows)
			vim.api.nvim_win_set_cursor(win, { rows[target], 0 })
			if target == 1 then
				-- Show the heading above the first entry too.
				vim.api.nvim_win_call(win, function()
					vim.fn.winrestview({ topline = 1 })
				end)
			end
		end
	end
	local down = go(function(at)
		return at + vim.v.count1
	end)
	local up = go(function(at)
		return at - vim.v.count1
	end)
	for lhs, fn in pairs({
		j = down,
		["<Down>"] = down,
		k = up,
		["<Up>"] = up,
		gg = go(function()
			return 1
		end),
		G = go(function(_, last)
			return last
		end),
	}) do
		vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, silent = true })
	end
	go(function()
		return 1
	end)()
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
			-- A line break in tool output would make nvim_buf_set_lines fail.
			local text = (c[1] or ""):gsub("%s*[\r\n]+%s*", " ")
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

return M
