-- lua/gotools/ui/spinner.lua
-- What is running right now, one line per job, in a small float in the bottom
-- right corner. It never takes the focus and leaves the message area alone.
local glyphs = require("gotools.ui.glyphs")
local M = {}

local NS = vim.api.nvim_create_namespace("gotools_spinner")
local active = {} -- { { id, msg, started } }, oldest first
local seq = 0
local frame = 0
local timer, buf, win

local function close()
	if timer then
		timer:stop()
		timer:close()
		timer = nil
	end
	if win and vim.api.nvim_win_is_valid(win) then
		pcall(vim.api.nvim_win_close, win, true)
	end
	win, buf = nil, nil
end

local function draw()
	if #active == 0 then
		return close()
	end
	local frames = glyphs.frames()
	frame = frame % #frames + 1
	local lines, width = {}, 1
	for i, job in ipairs(active) do
		local seconds = math.floor((vim.uv.now() - job.started) / 1000)
		lines[i] = (" %s %s%s "):format(frames[frame], job.msg, seconds > 0 and ("  %ds"):format(seconds) or "")
		width = math.max(width, vim.api.nvim_strwidth(lines[i]))
	end

	if not (buf and vim.api.nvim_buf_is_valid(buf)) then
		buf = vim.api.nvim_create_buf(false, true)
		vim.bo[buf].bufhidden = "wipe"
	end
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	for i, job in ipairs(active) do
		local icon = 1 + #frames[frame]
		vim.api.nvim_buf_set_extmark(buf, NS, i - 1, 1, { end_col = icon, hl_group = "GotoolsSpinner" })
		local text_end = icon + 1 + #job.msg
		vim.api.nvim_buf_set_extmark(buf, NS, i - 1, text_end, { end_col = #lines[i], hl_group = "GotoolsDim" })
	end

	local config = {
		relative = "editor",
		anchor = "SE",
		row = vim.o.lines - vim.o.cmdheight - (vim.o.laststatus > 0 and 1 or 0),
		col = vim.o.columns,
		width = math.min(width, vim.o.columns),
		height = math.min(#lines, 5),
	}
	if win and vim.api.nvim_win_is_valid(win) then
		-- A float belongs to a tab page: follow the user to another one.
		if vim.api.nvim_win_get_tabpage(win) == vim.api.nvim_get_current_tabpage() then
			vim.api.nvim_win_set_config(win, config)
			return
		end
		vim.bo[buf].bufhidden = "hide"
		vim.api.nvim_win_close(win, true)
		vim.bo[buf].bufhidden = "wipe"
	end
	config.style = "minimal"
	config.border = "none"
	config.focusable = false
	config.zindex = 200
	config.noautocmd = true
	win = vim.api.nvim_open_win(buf, false, config)
	vim.api.nvim_set_option_value("winhighlight", "Normal:NormalFloat", { win = win, scope = "local" })
end

---Start a spinner. Returns an id to stop it.
---@param msg string
---@return integer spinner_id
function M.start(msg)
	seq = seq + 1
	table.insert(active, { id = seq, msg = (msg:gsub("%s*[\r\n]+%s*", " ")), started = vim.uv.now() })
	if not timer then
		timer = assert(vim.uv.new_timer())
		-- pcall: windows can't be opened everywhere (e.g. the command-line window).
		timer:start(0, 100, vim.schedule_wrap(function()
			if timer then
				pcall(draw)
			end
		end))
	end
	return seq
end

---Stop a spinner.
---@param id integer
function M.stop(id)
	for i, job in ipairs(active) do
		if job.id == id then
			table.remove(active, i)
			break
		end
	end
	if #active == 0 then
		close()
	end
end

return M
