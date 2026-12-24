-- Headless tests:
--   nvim --headless -u NONE -l tests/run.lua
-- The neotest part runs when GOTOOLS_TEST_PACK is a directory containing
-- clones of nvim-nio, plenary.nvim, neotest and neotest-golang (needs Go and
-- the Go treesitter parser).
local root = vim.fs.dirname(vim.fs.dirname(vim.fs.abspath(debug.getinfo(1, "S").source:sub(2))))
vim.opt.rtp:prepend(root)

local failures = 0
local function test(name, fn)
	local ok, err = xpcall(fn, debug.traceback)
	print((ok and "ok    " or "FAIL  ") .. name .. (ok and "" or "\n" .. err))
	failures = failures + (ok and 0 or 1)
end
local function eq(want, got)
	if not vim.deep_equal(want, got) then
		error(("expected %s, got %s"):format(vim.inspect(want), vim.inspect(got)), 2)
	end
end

local messages = {}
vim.notify = function(msg)
	table.insert(messages, msg)
end

local answer, prompts
vim.ui.select = function(_, opts, cb)
	table.insert(prompts, opts.prompt)
	cb(answer)
end

local job = require("gotools.async.job")
local real_run = job.run
local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")
local is_win = vim.fn.has("win32") == 1

-- "Installs" any tool named in the command by creating an executable for it.
local installs
local function fake_install(opts)
	table.insert(installs, table.concat(opts.cmd, " "))
	local name = opts.cmd[#opts.cmd]:match("([%w_]+)@")
	if name ~= "broken" then
		local path = vim.fs.joinpath(tmp, name .. (is_win and ".bat" or ""))
		vim.fn.writefile({ is_win and "@exit 0" or "#!/bin/sh" }, path)
		vim.fn.setfperm(path, "rwxr-xr-x")
	end
	opts.on_exit(name == "broken" and 1 or 0, "", name == "broken" and "boom" or "")
end

local tools = require("gotools.tools")
local real_path = vim.env.PATH
vim.env.PATH = real_path .. (is_win and ";" or ":") .. tmp

local function reset(reply)
	answer, prompts, installs, messages = reply, {}, {}, {}
	job.run = fake_install
end

local function fake_tool(name)
	return { bin = name, install = "go install example.com/" .. name .. "@latest" }
end
require("gotools").setup({
	tools = {
		gt_one = fake_tool("gt_one"),
		gt_two = fake_tool("gt_two"),
		gt_no = fake_tool("gt_no"),
		gt_opt = fake_tool("gt_opt"),
		broken = fake_tool("broken"),
	},
})

test("ensure: asks, installs, then continues", function()
	reset("Install")
	local ran = 0
	tools.ensure("gt_one", function() ran = ran + 1 end)
	eq(1, #prompts)
	eq({ "go install example.com/gt_one@latest" }, installs)
	eq(1, ran)
	tools.ensure("gt_one", function() ran = ran + 1 end)
	eq(1, #prompts) -- installed now: no second question
	eq(2, ran)
end)

test("ensure: declining installs nothing and doesn't run", function()
	reset("Not now")
	local ran, declined = false, false
	tools.ensure("gt_no", function() ran = true end, { on_decline = function() declined = true end })
	eq({}, installs)
	eq({ false, true }, { ran, declined })
	tools.ensure("gt_no", function() end)
	eq(2, #prompts) -- required tools ask every time
end)

test("ensure: an optional tool is only asked for once", function()
	reset(nil)
	local fallbacks = 0
	local opts = { optional = true, on_decline = function() fallbacks = fallbacks + 1 end }
	tools.ensure("gt_opt", function() end, opts)
	tools.ensure("gt_opt", function() end, opts)
	eq({ 1, 2 }, { #prompts, fallbacks })
end)

test("ensure: a failed install is reported and doesn't run", function()
	reset("Install")
	local ran = false
	tools.ensure("broken", function() ran = true end)
	eq(false, ran)
	assert(messages[#messages]:find("broken: boom", 1, true), vim.inspect(messages))
end)

test("ensure: doesn't act on another buffer after installing", function()
	reset("Install")
	local ran = false
	job.run = function(opts)
		vim.cmd("new")
		fake_install(opts)
	end
	tools.ensure("gt_two", function() ran = true end)
	eq(false, ran)
	assert(messages[#messages]:find("run the command again", 1, true))
end)

test("commands: every command is registered", function()
	for _, name in ipairs({
		"GoTest", "GoTestAll", "GoTestFile", "GoTestFunc", "GoTestLast", "GoTestFailed", "GoTestDebug",
		"GoTestWatch", "GoTestSummary", "GoTestOutput", "GoTestPanel", "GoTestStop", "GotoolsInstall",
		"GoTestAttach", "GoTestNextFailed", "GoTestPrevFailed", "GoTestCover", "GoTestCoverSummary", "GoTestRace",
		"GoTestTags",
	}) do
		eq(2, vim.fn.exists(":" .. name))
	end
end)

job.run = real_run

-- ─── UI ──────────────────────────────────────────────────────────────────────

local detect = require("gotools.utils.detect")
local quickfix = require("gotools.ui.quickfix")
local window = require("gotools.ui.window")

local function text_of(chunks)
	return table.concat(vim.tbl_map(function(c) return c[1] end, chunks))
end
local function buf_text(buf)
	return table.concat(vim.api.nvim_buf_get_lines(buf or 0, 0, -1, false), "\n")
end
local function press(keys)
	vim.api.nvim_feedkeys(vim.keycode(keys), "xt", false)
end
local function close_floats()
	vim.cmd("silent! fclose!")
	vim.cmd("silent! only!")
end

local go_mod = vim.fs.joinpath(tmp, "ui")
vim.fn.mkdir(go_mod .. "/empty", "p")
vim.fn.writefile({ "module example.com/ui", "", "go 1.21" }, go_mod .. "/go.mod")
vim.fn.writefile({ "package ui", "", "func f() {}" }, go_mod .. "/a.go")
local a_go = vim.fs.normalize(go_mod .. "/a.go")

test("parse_loc: tool name prefixes", function()
	for _, line in ipairs({ "vet: ./a.go:3:5: boom", "vet.exe: .\\a.go:3:5: boom", "doc: a.go:3:5: boom", "a.go:3:5: boom" }) do
		local loc = assert(detect.parse_loc(line, go_mod), line)
		eq({ a_go, 3, 5, "boom" }, { loc.filename, loc.lnum, loc.col, loc.text })
	end
	eq(nil, detect.parse_loc("# example.com/ui", go_mod))
end)

for _, case in ipairs({ { "", "unset" }, { "v:lua.require'no_such_module'.text", "broken" } }) do
	test("quickfix: opens with 'quickfixtextfunc' " .. case[2], function()
		reset(nil)
		vim.o.quickfixtextfunc = case[1]
		local items = detect.parse_locs("a.go:3:5: one\na.go:10: two\na.go:3:5: one", go_mod, "W")
		eq(2, #items)
		for _ = 1, 2 do -- the second time the window is already open
			quickfix.open("demo", items)
			eq("quickfix", vim.bo.buftype)
			local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
			eq(2, #lines)
			assert(lines[1]:find("a.go  3:5  ", 1, true), lines[1])
			assert(not lines[2]:find("a.go", 1, true), lines[2])
		end
		vim.wait(20)
		quickfix.clear("something else")
		assert(vim.fn.getqflist({ winid = 1 }).winid ~= 0)
		quickfix.clear("demo")
		eq(0, vim.fn.getqflist({ winid = 1 }).winid)
		vim.o.quickfixtextfunc = ""
	end)
end

test("quickfix: a working 'quickfixtextfunc' of the user's is kept", function()
	_G.user_textfunc = function(info)
		return vim.tbl_map(function() return "mine" end, vim.fn.range(info.start_idx, info.end_idx))
	end
	vim.o.quickfixtextfunc = "v:lua.user_textfunc"
	quickfix.open("demo", { { filename = a_go, lnum = 1, text = "x" } })
	eq("mine", buf_text())
	vim.o.quickfixtextfunc = ""
	close_floats()
end)

test("coverage: parses a profile", function()
	local got = require("gotools.cover").parse({
		"mode: set",
		"example.com/ui/a.go:3.10,5.2 2 1",
		"example.com/ui/a.go:5.2,6.10 1 0",
		"example.com/ui/b.go:1.1,2.5 1 0",
		"example.com/ui/b.go:1.1,2.5 1 3", -- the same block, run by another package's tests
		"other.org/x/c.go:1.1,2.5 1 1",
	}, go_mod)
	eq(2, vim.tbl_count(got))
	eq({ covered = 2, total = 3, lines = { [3] = "covered", [4] = "covered", [5] = "partial", [6] = "uncovered" } }, got[a_go])
	eq(1, got[vim.fs.normalize(go_mod .. "/b.go")].covered)
end)

test("chrome: titles and hints fit their width", function()
	local chrome = require("gotools.ui.chrome")
	eq(" a · b ", text_of(chrome.title({ "a", "", "b" }, 40)))
	for max = 4, 60 do
		assert(chrome.width(chrome.title({ "a long name", "détail", "more" }, max)) <= max)
		local hints = text_of(chrome.hints({ { "<CR>", "install" }, { "I", "install all" }, { "q", "close" } }, max))
		assert(vim.api.nvim_strwidth(hints) <= max, hints)
		if max > 12 then
			assert(hints:find("q close", 1, true), hints)
		end
	end
end)

test("glyphs: the ascii tier is ascii", function()
	local config = require("gotools.state").get("config")
	config.ui.icons = "ascii"
	local glyphs = require("gotools.ui.glyphs")
	for _, name in ipairs({ "ok", "error", "add", "remove", "arrow", "dot", "ellipsis", "corner", "gauge_done" }) do
		assert(not glyphs.get(name):find("[\128-\255]"), name)
	end
	config.ui.icons = "auto"
end)

test("dashboard and install panel: open, move, close", function()
	reset(nil)
	job.run = real_run
	vim.cmd("GotoolsStatus")
	assert(buf_text():find("govulncheck", 1, true))
	local row = vim.api.nvim_win_get_cursor(0)[1]
	press("j")
	eq(row + 1, vim.api.nvim_win_get_cursor(0)[1])
	press("q")
	eq("", vim.api.nvim_win_get_config(0).relative)
	reset(nil)
	require("gotools.ui.notify").missing_tools({ "gt_no", "gt_opt" })
	press("G")
	press("<CR>")
	eq({ "go install example.com/gt_opt@latest" }, installs)
	close_floats()
end)

test("diff: accept, reject, and nothing to show", function()
	local diff = require("gotools.ui.diff")
	local got
	local function accept(lines) got = lines end
	eq(false, diff.show({ "a" }, { "a" }, "t", accept))
	eq(true, diff.show({ "a", "b" }, { "x", "b" }, "t", accept))
	eq(1, vim.api.nvim_win_get_cursor(0)[1])
	press("r")
	eq(nil, got)
	eq(1, #vim.api.nvim_list_wins())
	diff.show({}, { "x", "b" }, "t", accept)
	press("a")
	eq({ "x", "b" }, got)
	eq(1, #vim.api.nvim_list_wins())
end)

test("govulncheck: a call path opens the file in a normal window", function()
	local vulncheck = require("gotools.adapters.govulncheck")
	local function vulns(name)
		return vulncheck.build_report({
			{ osv = { id = "GO-1", summary = "Two\nlines", details = "More" } },
			{ finding = { osv = "GO-1", fixed_version = "v1.2.3", trace = {
				{ module = "m", version = "v1", package = "m/p", ["function"] = "Bad", position = { filename = "p/gone.go", line = 1 } },
				{ module = "example.com/ui", package = "example.com/ui", ["function"] = "f", position = { filename = name, line = 3, column = 1 } },
			} } },
		})
	end
	vulncheck._show_panel(vulns("a.go"), "./...", go_mod)
	press("<CR>")
	eq(3, #vim.api.nvim_list_wins())
	vim.fn.search("a.go:3")
	press("<CR>")
	eq(1, #vim.api.nvim_list_wins())
	eq(a_go, vim.fs.normalize(vim.api.nvim_buf_get_name(0)))
	eq(3, vim.api.nvim_win_get_cursor(0)[1])
	vulncheck._show_panel({}, "./...", go_mod)
	assert(buf_text():find("No known vulnerabilities", 1, true))
	press("q")
end)

test("terminal: status, rerun and persist = false", function()
	local terminal = require("gotools.ui.terminal")
	local cmd = { vim.v.progpath, "--version" }
	local function title()
		return text_of(vim.api.nvim_win_get_config(0).title)
	end
	local term = terminal.run_in_term(cmd, "demo")
	assert(title():find("running", 1, true), title())
	assert(vim.wait(5000, function() return term.elapsed ~= nil end))
	assert(title():find("done", 1, true), title())
	press("r")
	assert(not vim.api.nvim_buf_is_valid(term.buf))
	local config = require("gotools.state").get("config").terminal
	config.persist = false
	local second = terminal.run_in_term(cmd, "demo")
	eq("wipe", vim.bo[second.buf].bufhidden)
	config.persist = true
	assert(vim.wait(5000, function() return second.elapsed ~= nil end))
	close_floats()
end)

test("spinner: shows a float without taking focus", function()
	local spinner = require("gotools.ui.spinner")
	local before, win = #vim.api.nvim_list_wins(), vim.api.nvim_get_current_win()
	local one, two = spinner.start("one"), spinner.start("two")
	vim.wait(300)
	eq({ before + 1, win }, { #vim.api.nvim_list_wins(), vim.api.nvim_get_current_win() })
	spinner.stop(one)
	spinner.stop(two)
	eq(before, #vim.api.nvim_list_wins())
end)

test("output lines have no carriage returns", function()
	local out
	job.run = real_run
	job.run({ cmd = { vim.v.progpath, "--headless", "-u", "NONE", "--cmd", [[lua io.stdout:write("a\r\nb\r\n")]], "+q" },
		on_exit = function(_, stdout, stderr) out = stdout .. stderr end })
	assert(vim.wait(5000, function() return out ~= nil end))
	assert(not out:find("\r"), vim.inspect(out))
end)

if vim.fn.executable("go") == 1 then
	test("GoVet: lists type errors", function()
		reset(nil)
		job.run = real_run
		vim.fn.writefile({ "package ui", "", "func f() { undefined_name() }" }, a_go)
		vim.cmd.edit(a_go)
		vim.cmd("edit!")
		vim.cmd("GoVet")
		assert(vim.wait(60000, function() return vim.bo.buftype == "quickfix" end, 50), vim.inspect(messages))
		local list = vim.fn.getqflist()
		eq({ 1, 3 }, { #list, list[1].lnum })
		close_floats()
	end)

	test("GoDoc: a file that doesn't parse is listed", function()
		reset(nil)
		job.run = real_run
		vim.fn.writefile({}, a_go)
		vim.cmd.edit(a_go)
		vim.cmd("GoDoc f")
		assert(vim.wait(20000, function() return vim.bo.buftype == "quickfix" end, 50), vim.inspect(messages))
		eq(a_go, vim.fs.normalize(vim.api.nvim_buf_get_name(vim.fn.getqflist()[1].bufnr)))
		close_floats()
	end)
end

-- ─── neotest ─────────────────────────────────────────────────────────────────

local testing = require("gotools.testing")
local pack = vim.env.GOTOOLS_TEST_PACK
if not pack then
	test("testing: missing plugins are named", function()
		reset(nil)
		testing.summary()
		assert(messages[1]:find("nvim-neotest/neotest", 1, true), vim.inspect(messages))
	end)
	print("skip  neotest integration (GOTOOLS_TEST_PACK is not set)")
else
	for name in vim.fs.dir(pack) do
		vim.opt.rtp:append(vim.fs.joinpath(pack, name))
	end
	local mod = vim.fs.joinpath(tmp, "mod")
	vim.fn.mkdir(mod .. "/sub", "p")
	local function write(name, text)
		vim.fn.writefile(vim.split(text, "\n"), vim.fs.joinpath(mod, name))
	end
	write("go.mod", "module example.com/demo\n\ngo 1.21")
	write("a_test.go", [[
package demo

import "testing"

func TestPass(t *testing.T) {}

func TestTable(t *testing.T) {
	t.Run("good", func(t *testing.T) {})
	t.Run("bad", func(t *testing.T) { t.Fatal("nope") })
}

func BenchmarkX(b *testing.B) {}]])
	write("sub/b_test.go", 'package sub\n\nimport "testing"\n\nfunc TestSub(t *testing.T) {}')

	-- Status of every test by its Go name, from the adapter's results.
	local seen = {}
	local runs = 0
	local adapter = require("neotest-golang")
	local results_fn = adapter.results
	adapter.results = function(spec, result, tree)
		local res = results_fn(spec, result, tree)
		for id, r in pairs(res) do
			local name = id:match("::(.*)")
			if name then
				seen[name:gsub('"', "")] = r.status
			end
		end
		runs = runs + 1
		return res
	end
	local function run(fn, count)
		seen, runs = {}, 0
		fn()
		if not vim.wait(20000, function() return runs >= (count or 1) end, 50) then
			error("no results; messages: " .. vim.inspect(messages))
		end
		vim.wait(200)
		return seen
	end

	-- GOTOOLS_TEST_OWN=1: neotest was already set up, without the Go adapter.
	if vim.env.GOTOOLS_TEST_OWN then
		require("neotest").setup({ adapters = vim.env.GOTOOLS_TEST_OWN == "2" and { testing.adapter() } or {} })
	end
	reset("Not now")
	job.run = real_run
	vim.cmd.edit(vim.fs.joinpath(mod, "a_test.go"))
	vim.bo.filetype = "go"

	test("GoTestAll: runs the module, with subtests and subpackages", function()
		local got = run(function() vim.cmd("GoTestAll") end)
		eq({ TestPass = "passed", TestTable = "failed", ["TestTable::good"] = "passed",
			["TestTable::bad"] = "failed", TestSub = "passed" }, got)
		eq("gotestsum", require("neotest-golang.options").get().runner)
	end)

	test("GoTestFailed: reruns only the failed top-level test", function()
		local got = run(function() vim.cmd("GoTestFailed") end)
		eq(nil, got.TestPass)
		eq("failed", got.TestTable)
	end)

	test("GoTestFunc: runs the test at the cursor", function()
		vim.fn.search("func TestPass")
		eq({ TestPass = "passed" }, run(function() vim.cmd("GoTestFunc") end))
	end)

	test("GoTest <pkg>: relative and import paths", function()
		eq({ TestSub = "passed" }, run(function() vim.cmd("GoTest ./sub") end))
		eq({ TestSub = "passed" }, run(function() vim.cmd("GoTest example.com/demo/sub/...") end))
	end)

	test("GoTestFile and GoTestLast", function()
		vim.fn.win_gotoid(vim.fn.bufwinid("a_test.go"))
		eq("failed", run(function() vim.cmd("GoTestFile") end).TestTable)
		eq("failed", run(function() vim.cmd("GoTestLast") end).TestTable)
	end)

	test("GoTestCover: runs with a profile and marks lines", function()
		write("a.go", "package demo\n\nfunc Used() int {\n\treturn 1\n}\n\nfunc Unused() int {\n\treturn 2\n}")
		write("a_test.go", 'package demo\n\nimport "testing"\n\nfunc TestPass(t *testing.T) { Used() }')
		vim.cmd("edit!")
		run(function() vim.cmd("GoTestCover .") end)
		assert(vim.wait(5000, function()
			return messages[#messages] and messages[#messages]:find("coverage: 50.0%", 1, true)
		end), vim.inspect(messages))
		vim.cmd.edit(vim.fs.joinpath(mod, "a.go"))
		local ns = vim.api.nvim_get_namespaces().gotools_coverage
		local marks = vim.api.nvim_buf_get_extmarks(0, ns, 0, -1, { details = true })
		eq({ "GotoolsCovered", "GotoolsUncovered" }, { marks[1][4].sign_hl_group, marks[#marks][4].sign_hl_group })
		vim.cmd("GoTestCoverSummary")
		assert(buf_text():find("a.go   50.0%", 1, true), buf_text())
		press("c")
		eq(0, #vim.api.nvim_buf_get_extmarks(0, ns, 0, -1, {}))
	end)

	test("GoTestWatch: reruns when a dependency is saved, until toggled off", function()
		vim.cmd.edit(vim.fs.joinpath(mod, "a_test.go"))
		eq({ TestPass = "passed" }, run(function() vim.cmd("GoTestWatch") end))
		vim.cmd.edit(vim.fs.joinpath(mod, "a.go"))
		eq({ TestPass = "passed" }, run(function() vim.cmd("silent write") end))
		runs = 0
		vim.cmd.edit(vim.fs.joinpath(mod, "sub/b_test.go")) -- not a dependency
		vim.cmd("silent write")
		vim.wait(2500)
		eq(0, runs)
		vim.cmd.edit(vim.fs.joinpath(mod, "a_test.go"))
		vim.cmd("GoTestWatch")
		vim.cmd("silent write")
		vim.wait(1500)
		eq(0, runs)
	end)

	test("GoTestTags: files behind a build tag are tested", function()
		write("tag_test.go", '//go:build special\n\npackage demo\n\nimport "testing"\n\nfunc TestTagged(t *testing.T) {}')
		vim.cmd("GoTestTags special")
		eq({ "-tags=special" }, require("neotest-golang.options").get().dap_go_opts.delve.build_flags)
		vim.cmd.edit(vim.fs.joinpath(mod, "tag_test.go"))
		eq({ TestTagged = "passed" }, run(function() vim.cmd("GoTestFile") end))
		vim.cmd("GoTestTags")
		assert(not vim.list_contains(require("neotest-golang.options").get().go_test_args(), "-tags=special"))
		vim.cmd.edit(vim.fs.joinpath(mod, "a_test.go"))
	end)

	test("packages Go can't load are reported, not run", function()
		write("a_test.go", "")
		vim.cmd("edit!")
		reset(nil)
		job.run = real_run
		runs = 0
		vim.cmd("GoTestAll")
		assert(vim.wait(20000, function() return vim.bo.buftype == "quickfix" end, 50), vim.inspect(messages))
		eq(1, #messages)
		assert(messages[1]:find("tests not run", 1, true), messages[1])
		vim.wait(500)
		eq(0, runs)
		vim.cmd("cclose")
		vim.fn.win_gotoid(vim.fn.bufwinid("a_test.go"))
	end)

	test("compile errors count as failures; fixing clears them", function()
		write("a_test.go", 'package demo\n\nimport "testing"\n\nfunc TestPass(t *testing.T) { undefined() }')
		vim.cmd("edit!")
		run(function() vim.cmd("GoTestFile") end)
		assert(vim.iter(testing.failed_tests()):any(function(id) return id:find("TestPass", 1, true) end))
		write("a_test.go", 'package demo\n\nimport "testing"\n\nfunc TestPass(t *testing.T) {}')
		vim.cmd("edit!")
		run(function() vim.cmd("GoTestFile") end)
		assert(not vim.iter(testing.failed_tests()):any(function(id) return id:find("TestPass", 1, true) end))
	end)
end

print(failures == 0 and "all passed" or failures .. " failed")
os.exit(failures == 0 and 0 or 1)
