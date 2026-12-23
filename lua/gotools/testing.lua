-- lua/gotools/testing.lua
-- Test running on top of neotest + neotest-golang.
--
-- neotest does discovery, execution, signs, diagnostics, summary and output.
-- This module sets it up when the user hasn't, makes sure the CLIs exist, and
-- maps the :GoTest* commands to neotest positions.
local detect = require("gotools.utils.detect")
local notify = require("gotools.ui.notify")
local state = require("gotools.state")
local tools = require("gotools.tools")
local M = {}

local ADAPTER = "neotest-golang"

M.plugins = {
	{ module = "nio", repo = "nvim-neotest/nvim-nio" },
	{ module = "plenary", repo = "nvim-lua/plenary.nvim" },
	{ module = "neotest", repo = "nvim-neotest/neotest" },
	{ module = ADAPTER, repo = "fredrikaverpil/neotest-golang" },
}

---Repos of required plugins that can't be loaded.
---@return string[]
function M.missing_plugins()
	local out = {}
	for _, p in ipairs(M.plugins) do
		if not pcall(require, p.module) then
			table.insert(out, p.repo)
		end
	end
	return out
end

---Is there a Go parser recent enough for neotest-golang? Older ones have no
---`statement_list` node: its queries fail and neotest just finds no tests.
function M.has_go_parser()
	return (pcall(vim.treesitter.query.parse, "go", "(statement_list) @x"))
end

-- ─── Setup ───────────────────────────────────────────────────────────────────

---neotest compares paths as strings and expects `\` on Windows, but Neovim
---0.13 returns `/` from fnamemodify(":p"), as older versions do with
---'shellslash'. Tests are then not found, or listed twice. Convert paths where
---they enter neotest. Remove once nvim-neotest/neotest#613 is released.
local function fix_windows_paths()
	if vim.fn.has("win32") == 0 then
		return
	end
	local function native(id)
		if type(id) ~= "string" then
			return id
		end
		-- Position ids are "path::Test::sub/test": leave the names alone.
		local sep = id:find("::", 1, true) or #id + 1
		return (id:sub(1, sep - 1):gsub("/", "\\")) .. id:sub(sep)
	end

	local path = require("neotest.lib").files.path
	local real = path.real
	path.real = function(p)
		local res, exists = real(p)
		return native(res), exists
	end
	-- The client class isn't exported, only reachable through an instance.
	local class = getmetatable(require("neotest.client")({}))
	for _, name in ipairs({ "get_position", "_get_adapter", "_update_positions", "_set_focused_file" }) do
		local method = class[name]
		if method then
			class[name] = function(self, id, ...)
				return method(self, native(id), ...)
			end
		end
	end
end

local failed = {} -- { [position id] = true }, from the latest result of each test

---Remember failures for :GoTestFailed. neotest has no "rerun failed" and only
---gives its client to consumers registered in setup(), which may be the user's.
local function track_failures(adapter)
	local results_fn = adapter.results
	adapter.results = function(spec, result, tree)
		local results = results_fn(spec, result, tree)
		local root = (results or {})[tree:data().id]
		local root_failed = root ~= nil and root.status == "failed"
		for _, pos in tree:iter() do
			if pos.type == "test" then
				local res = (results or {})[pos.id]
				-- No result of its own (e.g. the package didn't compile): neotest
				-- gives such tests the status of the position that was run.
				local bad = root_failed
				if res then
					bad = res.status == "failed"
				end
				failed[pos.id] = bad or nil
			end
		end
		return results
	end
end

local function adapter_opts(cfg)
	return vim.tbl_extend("force", {
		runner = cfg.runner,
		go_test_args = cfg.go_test_args,
		filter_dir_patterns = { "**/vendor", "**/testdata" },
	}, cfg.adapter or {})
end

local neotest
---Load neotest with the Go adapter registered. An existing neotest setup is
---kept: the adapter is only added if it isn't configured there.
---@return table|nil
local function load()
	if neotest then
		return neotest
	end
	local missing = M.missing_plugins()
	if #missing > 0 then
		notify.error("tests need these plugins: " .. table.concat(missing, ", ") .. " (see the gotools README)")
		return nil
	end
	if not M.has_go_parser() then
		notify.error("tests need an up-to-date Go treesitter parser: run :TSInstall! go (nvim-treesitter, `main` branch)")
		return nil
	end

	local cfg = state.get("config").testing
	local nt = require("neotest")
	local adapter = require(ADAPTER)
	fix_windows_paths()
	if nt.run == nil then
		-- neotest's consumers only exist after its setup().
		nt.setup(vim.tbl_deep_extend("force", {
			adapters = { adapter(adapter_opts(cfg)) },
		}, cfg.neotest or {}))
	else
		local adapters = require("neotest.config").adapters
		local present = vim.iter(adapters):any(function(a)
			return a.name == ADAPTER
		end)
		if not present then
			table.insert(adapters, adapter(adapter_opts(cfg)))
		end
	end
	track_failures(adapter)
	neotest = nt
	return neotest
end

---Load neotest and check the CLIs, then call `fn(neotest)`.
---@param fn fun(nt: table)
---@param opts? { tools?: string[], at_cursor?: boolean }
local function with_neotest(fn, opts)
	opts = opts or {}
	local nt = load()
	if not nt then
		return
	end
	local required = vim.list_extend({ "go" }, opts.tools or {})
	tools.ensure(required, function()
		local options = require("neotest-golang.options")
		if options.get().runner ~= "gotestsum" then
			return fn(nt)
		end
		tools.ensure("gotestsum", function()
			fn(nt)
		end, {
			optional = true,
			at_cursor = opts.at_cursor,
			on_decline = function()
				options.set({ runner = "go" })
				notify.info("running tests with `go test` instead of gotestsum")
				fn(nt)
			end,
		})
	end, { at_cursor = opts.at_cursor })
end

-- ─── Running ─────────────────────────────────────────────────────────────────

local function module_root()
	local file = vim.api.nvim_buf_get_name(0)
	-- Special buffers (summary, output panel) have no usable path.
	local root = vim.bo.buftype == "" and detect.find_module_root(file) or detect.find_module_root(vim.uv.cwd())
	if not root then
		notify.error("not inside a Go module (no go.mod found)")
	end
	return root
end

---Directory for a package argument: "./x", "./x/...", "x" or an import path.
local function resolve_dir(root, pkg)
	pkg = pkg:gsub("/?%.%.%.$", "")
	if pkg == "" or pkg == "." then
		return root
	end
	local mod = detect.module_name(root)
	if mod and (pkg == mod or vim.startswith(pkg, mod .. "/")) then
		return detect.package_dir(root, pkg)
	end
	return vim.fs.normalize(vim.fs.joinpath(root, pkg))
end

---Run a package directory and everything below it (default: the whole module).
---@param pkg? string
function M.run_package(pkg)
	local root = module_root()
	if not root then
		return
	end
	local dir = resolve_dir(root, pkg or "./...")
	if vim.fn.isdirectory(dir) == 0 then
		notify.error("no such package: " .. pkg)
		return
	end
	with_neotest(function(nt)
		nt.run.run({ dir })
		if state.get("config").testing.summary then
			nt.summary.open()
		end
	end)
end

local function in_test_file()
	if vim.api.nvim_buf_get_name(0):match("_test%.go$") then
		return true
	end
	notify.warn("not a Go test file")
	return false
end

function M.run_file()
	if not in_test_file() then
		return
	end
	local file = vim.api.nvim_buf_get_name(0)
	with_neotest(function(nt)
		nt.run.run({ file })
	end)
end

---Run the test (or subtest) at the cursor. Benchmarks and fuzz tests are not
---discovered by neotest-golang, so they run in a terminal.
function M.run_nearest()
	if not in_test_file() then
		return
	end
	local name = detect.detect_test_func(0, vim.api.nvim_win_get_cursor(0)[1])
	if name and (name:match("^Benchmark") or name:match("^Fuzz")) then
		require("gotools.adapters.toolchain").test_func()
		return
	end
	with_neotest(function(nt)
		nt.run.run()
	end, { at_cursor = true })
end

function M.debug_nearest()
	if not in_test_file() then
		return
	end
	if not (pcall(require, "dap") and pcall(require, "dap-go")) then
		notify.error("debugging needs these plugins: mfussenegger/nvim-dap, leoluz/nvim-dap-go")
		return
	end
	with_neotest(function(nt)
		nt.run.run({ strategy = "dap" })
	end, { at_cursor = true, tools = { "dlv" } })
end

function M.run_last()
	with_neotest(function(nt)
		nt.run.run_last()
	end)
end

---"path::TestX::sub" -> "path::TestX"
local function top_level(id)
	local _, e = id:find("::", 1, true)
	local next_sep = e and id:find("::", e + 1, true)
	return next_sep and id:sub(1, next_sep - 1) or id
end

function M.failed_tests()
	local set = {}
	for id in pairs(failed) do
		set[top_level(id)] = true
	end
	local ids = vim.tbl_keys(set)
	table.sort(ids)
	return ids
end

---Rerun the top-level tests that failed the last time they ran.
function M.run_failed()
	local ids = M.failed_tests()
	if #ids == 0 then
		notify.info("no failed tests")
		return
	end
	with_neotest(function(nt)
		for _, id in ipairs(ids) do
			nt.run.run({ id })
		end
	end)
end

---@param pick? boolean choose among the running tests instead of the last run
function M.stop(pick)
	local nt = load()
	if not nt then
		return
	end
	local last = nt.run.get_last_run()
	if pick or not last then
		nt.run.stop({ interactive = true })
	else
		nt.run.stop(last)
	end
end

-- ─── Views ───────────────────────────────────────────────────────────────────

function M.summary()
	local nt = load()
	if nt then
		nt.summary.toggle()
	end
end

---Output of the test at the cursor, or of the last run outside test files.
function M.output()
	local nt = load()
	if nt then
		local here = vim.api.nvim_buf_get_name(0):match("_test%.go$") ~= nil
		nt.output.open({ enter = true, last_run = not here })
	end
end

function M.output_panel()
	local nt = load()
	if nt then
		nt.output_panel.toggle()
	end
end

---Rerun the current file's tests when it or code it uses is saved (needs gopls).
function M.watch()
	if not in_test_file() then
		return
	end
	local file = vim.api.nvim_buf_get_name(0)
	with_neotest(function(nt)
		nt.watch.toggle({ file })
	end)
end

return M
