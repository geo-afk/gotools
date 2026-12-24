-- lua/gotools/ui/quickfix.lua
-- Fills and opens the quickfix list.
--
-- The list is drawn by the user's 'quickfixtextfunc' if there is one. If it is
-- unset, or raises an error (which makes :copen itself fail), gotools draws the
-- list in columns: path, position, severity, text.
local glyphs = require("gotools.ui.glyphs")
local M = {}

local NS = vim.api.nvim_create_namespace("gotools_quickfix")
local TEXTFUNC = "v:lua.require'gotools.ui.quickfix'.text"
local PATH_MAX = 40
local MAX_HEIGHT = 12

local SEVERITY = {
	E = { "error", "GotoolsError" },
	W = { "warn", "GotoolsWarn" },
	I = { "info", "GotoolsInfo" },
	N = { "hint", "GotoolsInfo" },
}

local function short_path(bufnr)
	local name = bufnr > 0 and vim.api.nvim_buf_get_name(bufnr) or ""
	if name == "" then
		return ""
	end
	name = vim.fn.fnamemodify(name, ":~:."):gsub("\\", "/")
	local chars = vim.fn.strchars(name)
	if chars > PATH_MAX then
		-- The end of a path says which file it is.
		name = glyphs.get("ellipsis") .. vim.fn.strcharpart(name, chars - PATH_MAX + 1)
	end
	return name
end

---Lay entries out in columns. A run of entries in one file names it once.
---@param items table[] as returned by getqflist()
---@return string[] lines
---@return table[][] spans { start, stop, group } per line, in bytes
function M.format(items)
	local paths, positions = {}, {}
	local path_width, pos_width = 0, 0
	for i, item in ipairs(items) do
		paths[i] = short_path(item.bufnr or 0)
		local lnum, col = item.lnum or 0, item.col or 0
		positions[i] = lnum > 0 and (col > 0 and ("%d:%d"):format(lnum, col) or tostring(lnum)) or ""
		path_width = math.max(path_width, vim.api.nvim_strwidth(paths[i]))
		pos_width = math.max(pos_width, #positions[i])
	end

	local lines, spans = {}, {}
	for i, item in ipairs(items) do
		local line, marks = " ", {}
		local function put(text, group)
			if group and text ~= "" then
				marks[#marks + 1] = { #line, #line + #text, group }
			end
			line = line .. text
		end
		local path = (i > 1 and item.bufnr == items[i - 1].bufnr) and "" or paths[i]
		put(path, "GotoolsHeader")
		put((" "):rep(path_width - vim.api.nvim_strwidth(path) + 2 + pos_width - #positions[i]))
		put(positions[i], "GotoolsDim")
		put("  ")
		local severity = SEVERITY[(item.type or ""):upper()]
		if severity then
			put(glyphs.get(severity[1]), severity[2])
			put(" ")
		end
		put((vim.trim(item.text or ""):gsub("%s*\n%s*", " ")))
		lines[i], spans[i] = line, marks
	end
	return lines, spans
end

---'quickfixtextfunc' for lists gotools draws itself.
function M.text(info)
	local list = vim.fn.getqflist({ id = info.id, items = 1, qfbufnr = 1 })
	local lines, spans = M.format(list.items)
	-- The lines are written to the buffer after this function returns.
	vim.schedule(function()
		local buf = list.qfbufnr
		if not buf or buf == 0 or not vim.api.nvim_buf_is_valid(buf) then
			return
		end
		vim.bo[buf].syntax = "OFF" -- the stock syntax expects `path|lnum|`
		vim.api.nvim_buf_clear_namespace(buf, NS, info.start_idx - 1, info.end_idx)
		for i = info.start_idx, info.end_idx do
			for _, s in ipairs(spans[i] or {}) do
				pcall(vim.api.nvim_buf_set_extmark, buf, NS, i - 1, s[1], { end_col = s[2], hl_group = s[3] })
			end
		end
	end)
	return vim.list_slice(lines, info.start_idx, info.end_idx)
end

local warned = false

---Set the quickfix list and open its window.
---@param title string
---@param items table[]
function M.open(title, items)
	local height = math.min(math.max(#items, 3), MAX_HEIGHT)
	local prev = vim.api.nvim_get_current_win()
	local typing = vim.api.nvim_get_mode().mode:sub(1, 1) ~= "n"

	local function show(action, textfunc)
		-- Neovim draws new items before it looks at a function passed with them.
		vim.fn.setqflist({}, action, { title = title, quickfixtextfunc = textfunc })
		vim.fn.setqflist({}, "r", { items = items })
		vim.cmd(("botright copen %d"):format(height))
	end

	if vim.o.quickfixtextfunc == "" then
		show(" ", TEXTFUNC)
	else
		local id = vim.fn.getqflist({ id = 0 }).id
		local ok, err = pcall(show, " ", "")
		if not ok then
			-- Reuse the list if the failed attempt got as far as creating it.
			show(vim.fn.getqflist({ id = 0 }).id ~= id and "r" or " ", TEXTFUNC)
			if not warned then
				warned = true
				-- Short enough not to raise a "Press ENTER" prompt.
				err = tostring(err)
				local reason = err:match("module '[^']*' not found") or err:match("[^\n]*")
				require("gotools.ui.notify").warn("your 'quickfixtextfunc' fails: " .. reason:sub(1, 60))
			end
		end
	end
	-- Results arrive late: don't take the cursor away from someone typing.
	if typing and vim.api.nvim_win_is_valid(prev) then
		vim.api.nvim_set_current_win(prev)
	end
end

---Empty and close the list if it is still the one a previous `open` with this
---title made. Anyone else's list is left alone.
---@param title string
function M.clear(title)
	if vim.fn.getqflist({ title = 1 }).title ~= title then
		return
	end
	vim.cmd("cclose")
	vim.fn.setqflist({}, "r", { title = title, items = {} })
end

return M
