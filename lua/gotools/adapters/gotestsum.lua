-- lua/gotools/adapters/gotestsum.lua
local job = require("gotools.async.job")
local detect = require("gotools.utils.detect")
local win = require("gotools.ui.window")
local spinner = require("gotools.ui.spinner")
local notify = require("gotools.ui.notify")
local state = require("gotools.state")
local M = {}

-- Test status symbols
local ICONS = {
	run = "⟳",
	pass = "✓",
	fail = "✗",
	skip = "⊘",
	build = "⚙",
}

---@class TestResult
---@field name     string
---@field pkg      string
---@field status   "pass"|"fail"|"skip"|"run"
---@field duration number   seconds
---@field output   string[]

---Parse a single JSON event line from `go test -json`
---@param line string
---@return table|nil
local function parse_event(line)
	local ok, ev = pcall(vim.json.decode, line)
	if ok and ev and ev.Action then
		return ev
	end
	return nil
end

---@class RunTestOpts
---@field pkg?     string    go package or pattern (default "./...")
---@field run?     string    -run regexp
---@field verbose? boolean
---@field rerun?   boolean   rerun failed tests
---@field count?   integer   -count value
---@field cwd?     string    module root to run in (defaults to current buffer's)

---Check if `go` itself is available (the actual requirement)
---@return boolean
local function require_go()
	if vim.fn.executable("go") ~= 1 then
		notify.error("gotools: `go` not found in PATH")
		return false
	end
	return true
end

local STATUS_ORDER = { fail = 0, run = 1, skip = 2, pass = 3 }
local STATUS_HL = {
	pass = "GotoolsTestPass",
	fail = "GotoolsTestFail",
	skip = "GotoolsTestSkip",
	run = "GotoolsTestRun",
}

local function sort_tests(list)
	table.sort(list, function(a, b)
		local ao, bo = STATUS_ORDER[a.status] or 9, STATUS_ORDER[b.status] or 9
		if ao ~= bo then
			return ao < bo
		end
		return a.name < b.name
	end)
	return list
end

local function escape_re(name)
	return (name:gsub("[%^%$%(%)%.%[%]%*%+%-%?%{%}|\\]", "\\%0"))
end

---Anchored -run pattern for a set of top-level test names (subtests are
---collapsed onto their parent so the pattern stays valid for `go test`).
---@param names string[]
---@return string
local function run_pattern(names)
	local seen, top = {}, {}
	for _, n in ipairs(names) do
		local root = n:match("^[^/]+")
		if root and not seen[root] then
			seen[root] = true
			table.insert(top, escape_re(root))
		end
	end
	table.sort(top)
	if #top == 1 then
		return "^" .. top[1] .. "$"
	end
	return "^(" .. table.concat(top, "|") .. ")$"
end

---Strip " [pkg.test]" suffixes and normalize `package main` to ".".
local function norm_pkg(p)
	if not p then
		return nil
	end
	p = p:gsub("%s*%[.*%]$", "")
	if p == "main" then
		-- Go reports Package="main" for package main projects; it can't be
		-- imported, so show it as the current package.
		return "."
	end
	return p
end

---Collect quickfix items from test/package output.
local function collect_qf(tests, pkg_outputs, stderr_lines, cwd)
	local qf, seen = {}, {}
	local function add(line, base)
		local loc = detect.parse_loc(line, base)
		if loc then
			local k = loc.filename .. ":" .. loc.lnum .. ":" .. loc.text
			if not seen[k] then
				seen[k] = true
				loc.type = "E"
				table.insert(qf, loc)
			end
		end
	end
	for _, t in pairs(tests) do
		if t.status == "fail" then
			-- t.Errorf locations are relative to the package directory.
			local base = detect.package_dir(cwd, t.pkg)
			for _, l in ipairs(t.output or {}) do
				add(l, base)
			end
		end
	end
	-- Compiler errors are relative to the directory `go test` ran in.
	for _, outs in pairs(pkg_outputs) do
		for _, l in ipairs(outs) do
			add(l, cwd)
		end
	end
	for _, l in ipairs(stderr_lines) do
		add(l, cwd)
	end
	return qf
end

-- Only one live run at a time: starting a new run cancels the previous one.
---@type { cancel: fun() }|nil
local active_run = nil

---Open the test runner UI panel
---@param opts RunTestOpts
function M.run(opts)
	if not require_go() then
		return
	end
	opts = opts or {}
	if active_run then
		active_run.cancel()
	end

	local current_file = vim.api.nvim_buf_get_name(0)
	local cwd = opts.cwd or detect.find_module_root(current_file) or vim.uv.cwd()

	-- For `module main`, avoid ./... which can cause "cannot import main"
	-- errors with external test packages; default to the current package.
	local is_main_module = detect.module_name(cwd) == "main"

	local pkg = opts.pkg
	if not pkg or pkg == "" then
		if opts.run then
			pkg = detect.package_rel(0)
		elseif is_main_module then
			pkg = "."
		else
			pkg = "./..."
		end
	end

	-- A bare test name becomes an anchored pattern so `TestFoo` doesn't also
	-- run `TestFooBar`; benchmarks need -bench instead of -run.
	local run_pat, bench_pat, placeholder_name = opts.run, nil, nil
	if opts.run and opts.run:match("^[%w_]+$") then
		placeholder_name = opts.run
		if opts.run:match("^Benchmark") then
			bench_pat = "^" .. opts.run .. "$"
			run_pat = "^$"
		else
			run_pat = "^" .. opts.run .. "$"
		end
	end

	local title_str = opts.run and (" Go Test — " .. pkg .. " : " .. opts.run .. " ") or (" Go Test — " .. pkg .. " ")

	-- Build UI
	local buf = win.scratch_buf("gotools_tests", false)
	local panel_win = win.open_float(buf, {
		title = title_str,
		footer = " <CR> output · r rerun · f rerun failed · o quickfix · <C-c> stop · q close ",
		w_ratio = 0.8,
		h_ratio = 0.8,
	})

	local ns = vim.api.nvim_create_namespace("gotools_tests")
	local tests = {} -- { [pkg/name] = TestResult }
	local pkg_list = {} -- ordered unique pkgs
	local seen_pkg = {}
	local pkg_outputs = {} -- { [pkg] = string[] }
	local pkg_failed = {} -- { [pkg] = boolean }
	local stderr_lines = {}
	local by_pkg = {}
	local meta = {} -- line -> { type = "test"|"pkg", ... }
	local started = vim.uv.hrtime()
	local finished, exit_code = false, nil
	local closed = false
	local cancelled = false
	local placeholder_key = nil
	local job_id, sid

	local function add_pkg(p)
		if p and not seen_pkg[p] then
			seen_pkg[p] = true
			table.insert(pkg_list, p)
		end
	end

	-- Placeholder row so `:GoTestFunc` shows the test immediately; replaced by
	-- the real entry as soon as go test reports it.
	if placeholder_name then
		local init_pkg = (pkg ~= "./...") and pkg or detect.package_rel(0)
		placeholder_key = "\0placeholder/" .. placeholder_name
		tests[placeholder_key] = { name = placeholder_name, pkg = init_pkg, status = "run", output = {} }
		add_pkg(init_pkg)
	end

	local function drop_placeholder()
		if placeholder_key and tests[placeholder_key] then
			local p = tests[placeholder_key].pkg
			tests[placeholder_key] = nil
			placeholder_key = nil
			-- Remove its package row if nothing else uses it.
			local used = pkg_outputs[p] ~= nil
			for _, t in pairs(tests) do
				if t.pkg == p then
					used = true
				end
			end
			if not used then
				seen_pkg[p] = nil
				pkg_list = vim.tbl_filter(function(x)
					return x ~= p
				end, pkg_list)
			end
		end
	end

	local function do_render()
		if closed or not vim.api.nvim_buf_is_valid(buf) then
			return
		end
		local b = win.builder()

		-- Summary header
		local n = { pass = 0, fail = 0, skip = 0, run = 0 }
		for _, t in pairs(tests) do
			n[t.status] = (n[t.status] or 0) + 1
		end
		local elapsed = (vim.uv.hrtime() - started) / 1e9
		local state_chunk
		if not finished then
			state_chunk = { "⟳ running", "GotoolsTestRun" }
		elseif exit_code == 0 then
			state_chunk = { "✓ passed", "GotoolsTestPass" }
		elseif exit_code == nil then
			state_chunk = { "■ stopped", "GotoolsTestSkip" }
		else
			state_chunk = { "✗ failed", "GotoolsTestFail" }
		end
		b:add({
			{ "  " },
			state_chunk,
			{ "   " },
			{ n.pass .. " passed", "GotoolsTestPass" },
			{ "  " },
			{ n.fail .. " failed", n.fail > 0 and "GotoolsTestFail" or "GotoolsDim" },
			{ "  " },
			{ n.skip .. " skipped", n.skip > 0 and "GotoolsTestSkip" or "GotoolsDim" },
			{ ("   %.1fs"):format(elapsed), "GotoolsDim" },
		})
		b:add("")

		by_pkg = {}
		for _, t in pairs(tests) do
			by_pkg[t.pkg] = by_pkg[t.pkg] or {}
			table.insert(by_pkg[t.pkg], t)
		end
		table.sort(pkg_list)

		for _, p in ipairs(pkg_list) do
			local pkg_tests = sort_tests(by_pkg[p] or {})
			local np, nf = 0, 0
			for _, t in ipairs(pkg_tests) do
				if t.status == "pass" then
					np = np + 1
				elseif t.status == "fail" then
					nf = nf + 1
				end
			end
			local is_pkg_failed = nf > 0 or pkg_failed[p]
			local pkg_hl = is_pkg_failed and "GotoolsTestFail" or np > 0 and "GotoolsTestPass" or "GotoolsDim"
			b:add({
				{ "  " },
				{ is_pkg_failed and "✗" or (np > 0 and "✓" or "•"), pkg_hl },
				{ " " },
				{ p, "GotoolsHeader" },
				{ ("  %d/%d passed"):format(np, #pkg_tests), "GotoolsDim" },
			}, { type = "pkg", pkg = p })

			if #pkg_tests == 0 and pkg_failed[p] then
				b:add({
					{ "      " },
					{ ICONS.build, "GotoolsTestFail" },
					{ "  build failed — <CR> to view errors", "GotoolsTestFail" },
				}, { type = "pkg", pkg = p })
			end

			for _, t in ipairs(pkg_tests) do
				local depth = select(2, t.name:gsub("/", ""))
				local short = depth > 0 and t.name:match("[^/]+$") or t.name
				b:add({
					{ "    " .. string.rep("  ", depth + 1) },
					{ ICONS[t.status] or "?", STATUS_HL[t.status] or "GotoolsTestRun" },
					{ "  " },
					{ short },
					{ t.duration and ("  %.3fs"):format(t.duration) or "", "GotoolsDim" },
				}, { type = "test", test = t, pkg = p })
			end
			b:add("")
		end

		if #stderr_lines > 0 then
			b:add({ { "  ⚠ go test stderr (" .. #stderr_lines .. " lines) — <CR> to view", "GotoolsWarn" } }, { type = "stderr" })
		end

		meta = b.meta
		win.set_lines(buf, b.lines, b.hls, ns)
	end

	-- Debounced render: streaming events arrive in bursts.
	local render_timer = vim.uv.new_timer()
	local function render()
		if closed then
			return
		end
		render_timer:stop()
		render_timer:start(50, 0, vim.schedule_wrap(do_render))
	end

	local function show_test_output()
		local item = win.meta_at(meta, vim.api.nvim_win_get_cursor(panel_win)[1], 2)
		local term = require("gotools.ui.terminal")
		if item and item.type == "test" then
			local t = item.test
			local out = (t.output and #t.output > 0) and t.output or { "(no output recorded for " .. t.name .. ")" }
			term.show_output(out, "Test: " .. t.name .. " [" .. (t.status or "unknown") .. "]")
			return
		elseif item and item.type == "stderr" then
			term.show_output(stderr_lines, "go test stderr")
			return
		elseif item and item.type == "pkg" then
			local p = item.pkg
			local out = {}
			vim.list_extend(out, pkg_outputs[p] or {})
			for _, t in ipairs(by_pkg[p] or {}) do
				if not t.name:find("/") then
					if #out > 0 then
						table.insert(out, "")
					end
					vim.list_extend(out, t.output or {})
				end
			end
			if #out == 0 then
				table.insert(out, "(no output recorded for package " .. p .. ")")
			end
			term.show_output(out, "Package: " .. p)
			return
		end
		notify.info("Move the cursor to a package or test and press <CR>")
	end

	local function failed_names()
		local names = {}
		for _, t in pairs(tests) do
			if t.status == "fail" then
				table.insert(names, t.name)
			end
		end
		return names
	end

	local function on_close()
		if closed then
			return
		end
		closed = true
		render_timer:stop()
		if not render_timer:is_closing() then
			render_timer:close()
		end
	end

	win.buf_map(buf, {
		["q"] = function()
			win.close(panel_win)
		end,
		["<Esc>"] = function()
			win.close(panel_win)
		end,
		["<CR>"] = show_test_output,
		["<C-c>"] = function()
			if not finished and job.is_running(job_id) then
				cancelled, finished, exit_code = true, true, nil
				job.cancel(job_id)
				spinner.stop(sid, "go test: stopped")
				render()
			end
		end,
		["o"] = function()
			local qf = collect_qf(tests, pkg_outputs, stderr_lines, cwd)
			if #qf == 0 then
				notify.info("No failure locations found")
				return
			end
			vim.fn.setqflist({}, " ", { title = "go test " .. pkg, items = qf })
			win.close(panel_win)
			vim.cmd("copen")
		end,
		["r"] = function()
			win.close(panel_win)
			M.run(opts)
		end,
		["f"] = function()
			local names = failed_names()
			if #names == 0 then
				notify.info("No failed tests")
				return
			end
			win.close(panel_win)
			M.run(vim.tbl_extend("force", opts, { run = run_pattern(names) }))
		end,
	})

	vim.api.nvim_create_autocmd("BufWipeout", {
		buffer = buf,
		once = true,
		callback = on_close,
	})

	-- Launch tests; default to verbose (-v) streaming JSON
	local json_cmd = { "go", "test" }
	if opts.verbose ~= false then
		table.insert(json_cmd, "-v")
	end
	table.insert(json_cmd, "-json")
	if run_pat then
		vim.list_extend(json_cmd, { "-run", run_pat })
	end
	if bench_pat then
		vim.list_extend(json_cmd, { "-bench", bench_pat })
	end
	if opts.count then
		vim.list_extend(json_cmd, { "-count", tostring(opts.count) })
	end
	table.insert(json_cmd, pkg)

	do_render()
	sid = spinner.start("Running tests…")

	local this_run = {
		cancel = function()
			if not finished then
				cancelled, finished, exit_code = true, true, nil
				job.cancel(job_id)
				spinner.stop(sid)
			end
		end,
	}
	active_run = this_run

	job_id = job.run({
		cmd = json_cmd,
		cwd = cwd,
		on_stderr = function(line)
			if line ~= "" then
				table.insert(stderr_lines, line)
				render()
			end
		end,
		on_stdout = function(line)
			local ev = parse_event(line)
			if not ev then
				if line ~= "" then
					-- Non-JSON output (e.g. from older Go toolchains).
					table.insert(stderr_lines, line)
					render()
				end
				return
			end

			local action = ev.Action
			local clean_out = (ev.Output or ""):gsub("\r?\n$", "")

			-- Go 1.24+: compiler output arrives as build-output events keyed by
			-- ImportPath ("pkg [pkg.test]"), before the package's own events.
			if action == "build-output" or action == "build-fail" then
				local bp = norm_pkg(ev.ImportPath) or pkg
				add_pkg(bp)
				pkg_outputs[bp] = pkg_outputs[bp] or {}
				if action == "build-output" and clean_out ~= "" then
					table.insert(pkg_outputs[bp], clean_out)
				else
					pkg_failed[bp] = true
				end
				drop_placeholder()
				render()
				return
			end

			local ev_pkg = norm_pkg(ev.Package) or pkg
			local t_name = ev.Test
			if t_name and placeholder_key then
				drop_placeholder()
			end
			add_pkg(ev_pkg)

			if t_name then
				local key = ev_pkg .. "/" .. t_name
				local t = tests[key]
				if not t then
					t = { name = t_name, pkg = ev_pkg, status = "run", output = {} }
					tests[key] = t
				end
				if action == "run" then
					t.status = "run"
				elseif action == "output" then
					table.insert(t.output, clean_out)
				elseif action == "pass" or action == "fail" then
					t.status = action
					t.duration = ev.Elapsed
				elseif action == "skip" then
					t.status = "skip"
					t.duration = ev.Elapsed
				end
			else
				-- Package-level event (summary line, panic, build failure…)
				pkg_outputs[ev_pkg] = pkg_outputs[ev_pkg] or {}
				if action == "output" and clean_out ~= "" then
					table.insert(pkg_outputs[ev_pkg], clean_out)
				elseif action == "fail" then
					pkg_failed[ev_pkg] = true
				end
			end
			render()
		end,
		on_exit = function(code, _, stderr)
			if active_run == this_run then
				active_run = nil
			end
			if cancelled then
				return
			end
			if code == -1 then
				spinner.stop(sid)
				notify.error("go test: " .. stderr)
				return
			end
			finished, exit_code = true, code
			drop_placeholder()
			-- Tests still marked running never reported a result (panic/timeout).
			for _, t in pairs(tests) do
				if t.status == "run" and code ~= 0 then
					t.status = "fail"
				end
			end
			local nfail = #failed_names()
			spinner.stop(
				sid,
				code == 0 and "Tests passed ✓"
					or (nfail > 0 and ("Tests failed ✗ (%d)"):format(nfail) or "Tests failed ✗")
			)

			state.add_test_run({
				time = os.time(),
				pkg = pkg,
				run = opts.run,
				code = code,
				results = vim.deepcopy(tests),
				pkg_outputs = vim.deepcopy(pkg_outputs),
				stderr = vim.deepcopy(stderr_lines),
				cwd = cwd,
			})

			-- Quickfix: replace the list on every run so it never goes stale.
			local qf = code ~= 0 and collect_qf(tests, pkg_outputs, stderr_lines, cwd) or {}
			local qf_info = vim.fn.getqflist({ title = 0 })
			if #qf > 0 or (qf_info.title or ""):match("^go test") then
				vim.fn.setqflist({}, " ", { title = "go test " .. pkg, items = qf })
			end
			if #qf > 0 and closed then
				notify.warn(("go test: %d failure location(s) in quickfix (:copen)"):format(#qf))
			end

			do_render()
		end,
	})
end

---Show detailed, interactive test history panel
function M.history()
	local hist = state.get_test_history()
	if #hist == 0 then
		notify.info("No test history yet")
		return
	end

	local b = win.builder()
	for i, run in ipairs(hist) do
		local run_tests = vim.tbl_values(run.results or {})
		local np, nf, nsk = 0, 0, 0
		for _, x in ipairs(run_tests) do
			if x.status == "pass" then
				np = np + 1
			elseif x.status == "fail" then
				nf = nf + 1
			elseif x.status == "skip" then
				nsk = nsk + 1
			end
		end

		local target = run.pkg or "./..."
		if run.run and run.run ~= "" then
			target = target .. " : " .. run.run
		end
		local summary
		if #run_tests > 0 then
			summary = ("%d/%d passed%s"):format(np, #run_tests, nsk > 0 and (", " .. nsk .. " skipped") or "")
		elseif run.code ~= 0 then
			summary = "build failed"
		else
			summary = "no tests"
		end
		local ok = run.code == 0
		b:add("")
		b:add({
			{ ("  #%-3d "):format(i), "GotoolsDim" },
			{ ok and "✓" or "✗", ok and "GotoolsTestPass" or "GotoolsTestFail" },
			{ "  " .. os.date("%H:%M:%S", run.time), "GotoolsDim" },
			{ "  " .. target, "GotoolsHeader" },
			{ "  " .. summary, nf > 0 and "GotoolsTestFail" or "GotoolsDim" },
			{ run.cwd and ("  " .. vim.fn.fnamemodify(run.cwd, ":~")) or "", "GotoolsDim" },
		}, { type = "run", run = run })

		for _, t in ipairs(sort_tests(run_tests)) do
			b:add({
				{ "        " },
				{ ICONS[t.status] or "?", STATUS_HL[t.status] or "GotoolsTestRun" },
				{ "  " .. t.name },
				{ t.duration and ("  %.3fs"):format(t.duration) or "", "GotoolsDim" },
			}, { type = "test", test = t, run = run })
		end
		if #run_tests == 0 and run.code ~= 0 then
			b:add({ { "        " }, { ICONS.build .. "  build failed — <CR> to view errors", "GotoolsTestFail" } }, {
				type = "run",
				run = run,
			})
		end
	end

	local buf = win.scratch_buf("gotools_test_history", false)
	win.set_lines(buf, b.lines, b.hls)
	local w = win.open_float(buf, {
		title = (" Test History (%d %s) "):format(#hist, #hist == 1 and "run" or "runs"),
		footer = " <CR> output · r rerun · f rerun failed · ]] / [[ next/prev run · q close ",
		w_ratio = 0.85,
		h_ratio = 0.8,
	})

	local function item_at_cursor()
		return win.meta_at(b.meta, vim.api.nvim_win_get_cursor(w)[1], 1)
	end

	local function show_history_output()
		local item = item_at_cursor()
		if not item then
			notify.info("Move cursor to a test or run entry and press <CR>")
			return
		end
		local term = require("gotools.ui.terminal")
		if item.type == "test" then
			local t = item.test
			local out = (t.output and #t.output > 0) and t.output or { "(no output recorded for " .. t.name .. ")" }
			term.show_output(out, "Test: " .. t.name .. " [" .. (t.status or "unknown") .. "]")
			return
		end
		local r = item.run
		local out = {}
		for pkg_name, p_outs in pairs(r.pkg_outputs or {}) do
			if #p_outs > 0 then
				if #out > 0 then
					table.insert(out, "")
				end
				table.insert(out, "=== Package: " .. pkg_name .. " ===")
				vim.list_extend(out, p_outs)
			end
		end
		for _, t in ipairs(sort_tests(vim.tbl_values(r.results or {}))) do
			if not t.name:find("/") then
				if #out > 0 then
					table.insert(out, "")
				end
				vim.list_extend(out, t.output or {})
			end
		end
		if r.stderr and #r.stderr > 0 then
			table.insert(out, "")
			table.insert(out, "=== stderr ===")
			vim.list_extend(out, r.stderr)
		end
		local desc = r.pkg or "./..."
		if r.run and r.run ~= "" then
			desc = desc .. " : " .. r.run
		end
		term.show_output(out, "Run Output: " .. desc)
	end

	local function rerun_selected(only_fails)
		local item = item_at_cursor()
		if not item or not item.run then
			notify.warn("Select a run to rerun")
			return
		end
		local r = item.run
		local run_pat = r.run
		if item.type == "test" and not only_fails then
			run_pat = run_pattern({ item.test.name })
		elseif only_fails then
			local names = {}
			for _, x in pairs(r.results or {}) do
				if x.status == "fail" then
					table.insert(names, x.name)
				end
			end
			if #names == 0 then
				notify.info("No failed tests in this run")
				return
			end
			run_pat = run_pattern(names)
		end

		win.close(w)
		-- Re-run in the module the run came from, even if you've moved on.
		local cwd = r.cwd and vim.fn.isdirectory(r.cwd) == 1 and r.cwd or nil
		M.run({ pkg = r.pkg, run = run_pat, verbose = true, cwd = cwd })
	end

	local function jump_run(dir)
		return function()
			local row = vim.api.nvim_win_get_cursor(w)[1]
			local i = row + dir
			while i >= 1 and i <= #b.lines do
				local m = b.meta[i]
				if m and m.type == "run" and b.lines[i]:match("^  #") then
					vim.api.nvim_win_set_cursor(w, { i, 0 })
					return
				end
				i = i + dir
			end
		end
	end

	win.buf_map(buf, {
		["q"] = function()
			win.close(w)
		end,
		["<Esc>"] = function()
			win.close(w)
		end,
		["<CR>"] = show_history_output,
		["r"] = function()
			rerun_selected(false)
		end,
		["f"] = function()
			rerun_selected(true)
		end,
		["]]"] = jump_run(1),
		["[["] = jump_run(-1),
	})
	vim.api.nvim_win_set_cursor(w, { 2, 0 })
end

return M
