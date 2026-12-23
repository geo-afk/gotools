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
	}) do
		eq(2, vim.fn.exists(":" .. name))
	end
end)

job.run = real_run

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
		require("neotest").setup({ adapters = {} })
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
