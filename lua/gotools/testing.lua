-- lua/gotools/testing.lua
-- Test running on top of neotest + neotest-golang.
--
-- neotest does discovery, execution, signs, diagnostics, summary and output.
-- This module sets it up when the user hasn't, makes sure the CLIs exist, and
-- maps the :GoTest* commands to neotest positions.
local coverage = require("gotools.cover")
local job = require("gotools.async.job")
local detect = require("gotools.utils.detect")
local notify = require("gotools.ui.notify")
local glyphs = require("gotools.ui.glyphs")
local quickfix = require("gotools.ui.quickfix")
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

local function config()
	return (state.get("config") or {}).testing or require("gotools").config.testing
end

local hooked = {}
---Let the user's plugin manager load a plugin that is about to be needed.
---@param name "neotest"|"dap"
local function before_load(name)
	local hook = config().on_load
	if hook and not hooked[name] then
		hooked[name] = true
		local ok, err = pcall(hook, name)
		if not ok then
			notify.error(("testing.on_load(%q) failed: %s"):format(name, err))
		end
	end
end

---Repos of required plugins that can't be loaded.
---@return string[]
function M.missing_plugins()
	before_load("neotest")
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
		vim.schedule(coverage.finish)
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

local flags -- { race: boolean, tags: string[] }, changed by :GoTestRace and :GoTestTags
local base -- the adapter's options before our flags

local function resolve(value)
	if type(value) == "function" then
		value = value()
	end
	return vim.deepcopy(value or {})
end

local function tag_args()
	return #flags.tags > 0 and { "-tags=" .. table.concat(flags.tags, ",") } or {}
end

---Arguments for `go test`, with the current flags.
local function go_test_args()
	local args = resolve(base.go_test_args)
	if flags.race and not vim.list_contains(args, "-race") then
		table.insert(args, "-race")
	end
	return vim.list_extend(args, tag_args())
end

---Hand the flags to the adapter. Tags matter to `go list` and the debugger too,
---or files behind them don't exist for those.
local function apply_flags()
	local options = require("neotest-golang.options")
	if not base then
		local now = options.get()
		base = { go_test_args = now.go_test_args, go_list_args = now.go_list_args, dap_go_opts = now.dap_go_opts }
	end
	local set = {
		go_test_args = go_test_args,
		go_list_args = function()
			return vim.list_extend(resolve(base.go_list_args), tag_args())
		end,
	}
	if #flags.tags > 0 then
		local dap = resolve(base.dap_go_opts)
		dap.delve = dap.delve or {}
		local build = dap.delve.build_flags or {}
		build = type(build) == "table" and build or (build ~= "" and { build } or {})
		dap.delve.build_flags = vim.list_extend(build, tag_args())
		set.dap_go_opts = dap
	else
		set.dap_go_opts = base.dap_go_opts
	end
	options.set(set)
end

local prepared = false
---Everything the adapter needs once, whoever calls neotest.setup().
local function prepare()
	if prepared then
		return
	end
	prepared = true
	fix_windows_paths()
	track_failures(require(ADAPTER))
	flags = { race = config().race == true, tags = resolve(config().tags) }
	apply_flags()
end

---The Go adapter with the options from gotools' setup(), for people who call
---neotest.setup() themselves:
---  adapters = { require("gotools.testing").adapter() }
---@return table
function M.adapter()
	local adapter = require(ADAPTER)(adapter_opts(config()))
	prepare()
	return adapter
end

---neotest.setup() options that go with the rest of gotools' UI.
local function neotest_defaults()
	local border = ((state.get("config") or {}).ui or {}).border
	return {
		icons = {
			passed = glyphs.get("ok"),
			failed = glyphs.get("error"),
			running = glyphs.get("running"),
			skipped = glyphs.get("half"),
			unknown = glyphs.get("pending"),
			running_animated = glyphs.frames(),
		},
		floating = { border = border },
		output = { open_on_run = false },
	}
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

	local cfg = config()
	local nt = require("neotest")
	if nt.run == nil then
		-- neotest's consumers only exist after its setup().
		nt.setup(vim.tbl_deep_extend("force", neotest_defaults(), {
			adapters = { M.adapter() },
		}, cfg.neotest or {}))
	else
		local adapters = require("neotest.config").adapters
		local present = vim.iter(adapters):any(function(a)
			return a.name == ADAPTER
		end)
		if not present then
			table.insert(adapters, M.adapter())
		end
	end
	prepare()
	neotest = nt
	return neotest
end

---Call `fn` if Go can load packages in and below `dir`. neotest-golang builds
---its command from `go list`, and crashes when that prints nothing: one file
---without a package clause is enough. Say what is wrong instead.
---@param dir string
---@param fn fun()
local function check_packages(dir, fn)
	job.run({
		cmd = vim.list_extend({ "go", "list" }, vim.list_extend(tag_args(), { "./..." })),
		cwd = dir,
		on_exit = function(code, stdout, stderr)
			if vim.trim(stdout) ~= "" then
				quickfix.clear("go list")
				return fn()
			end
			local items = code ~= 0 and detect.parse_locs(stderr, dir, "E") or {}
			if #items > 0 then
				quickfix.open("go list", items)
				local first = items[1]
				notify.error(("tests not run: %s:%d: %s"):format(vim.fs.basename(first.filename), first.lnum, first.text))
			elseif code ~= 0 then
				notify.error("tests not run: " .. vim.trim(stderr))
			else
				notify.warn("no Go packages in " .. vim.fn.fnamemodify(dir, ":~:."))
			end
		end,
	})
end

---Load neotest and check the CLIs, then call `fn(neotest)`.
---@param fn fun(nt: table)
---@param opts? { tools?: string[], at_cursor?: boolean, dir?: string }
---  dir: also check that Go can load the packages there
local function with_neotest(fn, opts)
	opts = opts or {}
	local nt = load()
	if not nt then
		return
	end
	if opts.dir then
		local run = fn
		fn = function()
			local buf = vim.api.nvim_get_current_buf()
			check_packages(opts.dir, function()
				if opts.at_cursor and vim.api.nvim_get_current_buf() ~= buf then
					notify.info("you switched buffers: run the command again")
					return
				end
				run(nt)
			end)
		end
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
		notify.error("no such package: " .. (pkg or dir))
		return
	end
	with_neotest(function(nt)
		nt.run.run({ dir })
		if state.get("config").testing.summary then
			nt.summary.open()
		end
	end, { dir = dir })
end

local function file_dir()
	return vim.fs.dirname(vim.api.nvim_buf_get_name(0))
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
	end, { dir = file_dir() })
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
	end, { at_cursor = true, dir = file_dir() })
end

function M.debug_nearest()
	if not in_test_file() then
		return
	end
	before_load("dap")
	if not (pcall(require, "dap") and pcall(require, "dap-go")) then
		notify.error("debugging needs these plugins: mfussenegger/nvim-dap, leoluz/nvim-dap-go")
		return
	end
	with_neotest(function(nt)
		nt.run.run({ strategy = "dap" })
	end, { at_cursor = true, tools = { "dlv" }, dir = file_dir() })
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

---Show the output of a running test as it is written.
function M.attach()
	local nt = load()
	if nt then
		nt.run.attach({ interactive = true })
	end
end

---Go to the next (1) or previous (-1) failed test in this file.
---@param direction 1|-1
function M.jump_failed(direction)
	if not in_test_file() then
		return
	end
	local nt = load()
	if nt then
		nt.jump[direction == 1 and "next" or "prev"]({ status = "failed" })
	end
end

-- ─── Coverage ────────────────────────────────────────────────────────────────

---Run a package and everything below it (default: the current file's package)
---and show which lines the tests reach.
---@param pkg? string
function M.cover(pkg)
	local root = module_root()
	if not root then
		return
	end
	local dir = pkg and resolve_dir(root, pkg) or (vim.bo.buftype == "" and file_dir() or root)
	if vim.fn.isdirectory(dir) == 0 then
		notify.error("no such package: " .. (pkg or dir))
		return
	end
	with_neotest(function(nt)
		local args = go_test_args()
		table.insert(args, "-coverprofile=" .. coverage.start(root))
		nt.run.run({ dir, extra_args = { go_test_args = args } })
	end, { dir = dir })
end

-- ─── Flags ───────────────────────────────────────────────────────────────────

---Toggle the race detector for the following runs.
function M.toggle_race()
	if not load() then
		return
	end
	if flags.race then
		flags.race = false
		notify.info("race detector off")
		return
	end
	-- Without cgo every run would fail.
	job.run({
		cmd = { "go", "env", "CGO_ENABLED", "CC" },
		on_exit = function(_, stdout)
			local cgo, cc = unpack(vim.split(stdout, "\n"))
			cc = vim.split(cc or "", " ")[1]
			if cgo ~= "1" or vim.fn.executable(cc) ~= 1 then
				notify.error("the race detector needs cgo and a C compiler (gcc or clang)")
				return
			end
			flags.race = true
			notify.info("race detector on (the first run is slow)")
		end,
	})
end

---Set the build tags for the following runs. No tags clears them.
---@param tags string[]
function M.set_tags(tags)
	if not load() then
		return
	end
	flags.tags = tags
	apply_flags()
	notify.info(#tags > 0 and "test build tags: " .. table.concat(tags, ", ") or "test build tags cleared")
end

-- ─── Watch ───────────────────────────────────────────────────────────────────

local watched = {} -- { [file] = autocmd id }

---Rerun the current file's tests when a file of a package they depend on is
---saved. neotest's own watcher needs an LSP client, and compares paths in a way
---that doesn't work on Windows; `go list` knows the dependencies exactly.
function M.watch()
	if not in_test_file() then
		return
	end
	local file = vim.api.nvim_buf_get_name(0)
	local name = vim.fs.basename(file)
	if watched[file] then
		vim.api.nvim_del_autocmd(watched[file])
		watched[file] = nil
		notify.info("stopped watching " .. name)
		return
	end

	local dir = file_dir()
	with_neotest(function(nt)
		local function run()
			nt.run.run({ file })
		end
		watched[file] = vim.api.nvim_create_autocmd("BufWritePost", {
			group = vim.api.nvim_create_augroup("GotoolsWatch", { clear = false }),
			pattern = "*.go",
			callback = function(args)
				local saved = vim.fs.dirname(vim.fs.normalize(vim.api.nvim_buf_get_name(args.buf)))
				local cmd = vim.list_extend({ "go", "list", "-deps", "-test", "-f", "{{if not .Standard}}{{.Dir}}{{end}}" }, tag_args())
				job.run({
					cmd = cmd,
					cwd = dir,
					on_exit = function(code, stdout, stderr)
						if not watched[file] then
							return
						end
						if code ~= 0 then
							notify.warn(("%s not run: %s"):format(name, vim.split(vim.trim(stderr), "\n")[1]))
							return
						end
						for _, dep in ipairs(vim.split(stdout, "\n", { trimempty = true })) do
							if vim.fs.normalize(dep):lower() == saved:lower() then
								return run()
							end
						end
					end,
				})
			end,
		})
		notify.info("watching " .. name)
		run()
	end, { dir = dir })
end

return M
