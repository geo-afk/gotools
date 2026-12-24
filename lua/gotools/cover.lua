-- lua/gotools/cover.lua
-- Reads a `go test -coverprofile` file and shows it: signs in the source, and a
-- panel with the coverage of each file.
local detect = require("gotools.utils.detect")
local glyphs = require("gotools.ui.glyphs")
local notify = require("gotools.ui.notify")
local win = require("gotools.ui.window")
local M = {}

local NS = vim.api.nvim_create_namespace("gotools_coverage")
local GROUP = "GotoolsCoverage"

local profile -- path the next profile is written to
local files -- { [path] = { covered, total, lines = { [lnum] = "covered"|"uncovered"|"partial" } } }

---Parse a cover profile. Blocks reported more than once (one test binary per
---package) count as covered if any of them ran.
---@param lines string[]
---@param root string module root
---@return table<string, table>
function M.parse(lines, root)
	local module = detect.module_name(root)
	local blocks = {}
	for _, line in ipairs(lines) do
		local name, l1, l2, c2, statements, count =
			line:match("^(.+):(%d+)%.%d+,(%d+)%.(%d+) (%d+) (%d+)%s*$")
		if name and module and vim.startswith(name, module .. "/") then
			local key = line:match("^(.+) %d+ %d+%s*$")
			local first, last = tonumber(l1), tonumber(l2)
			if tonumber(c2) <= 1 and last > first then
				last = last - 1 -- ends before the first character of the line
			end
			local block = blocks[key]
				or {
					path = vim.fs.normalize(vim.fs.joinpath(root, name:sub(#module + 2))),
					first = first,
					last = last,
					statements = tonumber(statements),
					hit = false,
				}
			block.hit = block.hit or tonumber(count) > 0
			blocks[key] = block
		end
	end

	local out = {}
	for _, b in pairs(blocks) do
		local file = out[b.path] or { covered = 0, total = 0, lines = {} }
		out[b.path] = file
		file.total = file.total + b.statements
		file.covered = file.covered + (b.hit and b.statements or 0)
		local status = b.hit and "covered" or "uncovered"
		for lnum = b.first, b.last do
			local before = file.lines[lnum]
			file.lines[lnum] = (before and before ~= status) and "partial" or status
		end
	end
	return out
end

local HL = { covered = "GotoolsCovered", uncovered = "GotoolsUncovered", partial = "GotoolsPartial" }

local function paint(buf)
	if not vim.api.nvim_buf_is_loaded(buf) then
		return
	end
	vim.api.nvim_buf_clear_namespace(buf, NS, 0, -1)
	local name = vim.api.nvim_buf_get_name(buf)
	local file = files and name ~= "" and files[vim.fs.normalize(name)]
	if not file then
		return
	end
	local count = vim.api.nvim_buf_line_count(buf)
	for lnum, status in pairs(file.lines) do
		if lnum <= count then
			vim.api.nvim_buf_set_extmark(buf, NS, lnum - 1, 0, {
				sign_text = glyphs.get("edge"),
				sign_hl_group = HL[status],
				priority = 5, -- below diagnostics, test results and git signs
			})
		end
	end
end

local function paint_all()
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		paint(buf)
	end
end

local function percent(covered, total)
	return total > 0 and covered / total * 100 or 100
end

local function totals()
	local covered, total = 0, 0
	for _, file in pairs(files) do
		covered, total = covered + file.covered, total + file.total
	end
	return covered, total
end

---Path for `-coverprofile`. The previous profile is dropped.
---@param root string module root of the run
---@return string
function M.start(root)
	local path = vim.fs.normalize(vim.fn.tempname()) .. ".out"
	profile = { path = path, root = root }
	return path
end

---Load the profile if the run that just finished wrote one.
function M.finish()
	local stat = profile and vim.uv.fs_stat(profile.path)
	-- Rerunning the last test writes the same file again.
	if not stat or stat.size == 0 or vim.deep_equal(profile.mtime, stat.mtime) then
		return
	end
	profile.mtime = stat.mtime
	files = M.parse(vim.fn.readfile(profile.path), profile.root)
	if next(files) == nil then
		notify.warn("coverage: no statements in the tested packages")
		return
	end
	vim.api.nvim_create_autocmd("BufReadPost", {
		group = vim.api.nvim_create_augroup(GROUP, { clear = true }),
		pattern = "*.go",
		callback = function(args)
			paint(args.buf)
		end,
	})
	paint_all()
	notify.info(("coverage: %.1f%% of statements"):format(percent(totals())))
end

---Remove the signs and forget the results.
function M.clear()
	files, profile = nil, nil
	pcall(vim.api.nvim_del_augroup_by_name, GROUP)
	paint_all()
end

---Panel listing files, least covered first.
function M.summary()
	if not files or next(files) == nil then
		notify.info("no coverage yet: run :GoTestCover")
		return
	end
	local root = profile and profile.root or ""
	local rows, name_width = {}, 0
	for path, file in pairs(files) do
		local name = vim.startswith(path, root .. "/") and path:sub(#root + 2) or path
		name_width = math.max(name_width, vim.api.nvim_strwidth(name))
		table.insert(rows, { name = name, path = path, file = file, pct = percent(file.covered, file.total) })
	end
	table.sort(rows, function(a, b)
		if a.pct ~= b.pct then
			return a.pct < b.pct
		end
		return a.name < b.name
	end)

	local b = win.builder()
	b:add("")
	for _, row in ipairs(rows) do
		local hl = row.pct >= 80 and "GotoolsOk" or row.pct >= 50 and "GotoolsWarn" or "GotoolsError"
		local gauge = glyphs.gauge(row.file.covered, row.file.total, 16)
		b:add({
			{ "  " .. row.name .. (" "):rep(name_width - vim.api.nvim_strwidth(row.name)), "GotoolsHeader" },
			{ ("  %5.1f%%  "):format(row.pct), hl },
			{ gauge[1][1], hl },
			gauge[2],
			{ ("  %d/%d"):format(row.file.covered, row.file.total), "GotoolsDim" },
		}, row)
	end

	local buf = win.scratch_buf("gotools_coverage", false)
	win.set_lines(buf, b.lines, b.hls)
	local panel
	panel = win.open_float(buf, {
		title = { "coverage", ("%.1f%%"):format(percent(totals())) },
		fit = true,
		wrap = false,
		keys = {
			{ "<CR>", function()
				local row = b.meta[vim.api.nvim_win_get_cursor(panel)[1]]
				if row then
					win.close(panel)
					vim.cmd.edit(vim.fn.fnameescape(row.path))
				end
			end, "open" },
			{ "c", function()
				win.close(panel)
				M.clear()
			end, "clear" },
		},
	})
	win.navigate(panel, buf, function()
		return b.meta
	end)
end

return M
