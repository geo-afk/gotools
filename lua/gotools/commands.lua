-- lua/gotools/commands.lua
local M = {}

local function filter(list, lead)
	return vim.tbl_filter(function(s)
		return s:sub(1, #lead) == lead
	end, list)
end

local SKIP_DIRS = { vendor = true, testdata = true, node_modules = true }

---Package directories of the current module: ".", "./...", "./x", "./x/..."
---Scans the filesystem (bounded depth), skipping vendor/testdata/hidden dirs.
local function module_packages()
	local detect = require("gotools.utils.detect")
	local root = detect.find_module_root(vim.api.nvim_buf_get_name(0)) or vim.uv.cwd()
	local out = { "./...", "." }
	local seen = {}
	for name, typ in vim.fs.dir(root, {
		depth = 6,
		skip = function(dir)
			local base = vim.fs.basename(dir)
			return not (SKIP_DIRS[base] or base:sub(1, 1) == "." or base:sub(1, 1) == "_")
		end,
	}) do
		if typ == "file" and name:match("%.go$") then
			local dir = vim.fs.dirname(name)
			if dir ~= "." and not seen[dir] then
				seen[dir] = true
				local rel = "./" .. dir:gsub("\\", "/")
				table.insert(out, rel)
				table.insert(out, rel .. "/...")
			end
		end
	end
	table.sort(out)
	return out
end

local function complete_pkg(lead)
	return filter(module_packages(), lead)
end

local std_cache
local function complete_doc(lead)
	if not std_cache then
		local code, stdout = require("gotools.async.job").run_sync({ "go", "list", "std" })
		std_cache = code == 0 and vim.split(stdout, "\n", { trimempty = true }) or {}
		std_cache = vim.tbl_filter(function(p)
			return not p:match("internal") and not p:match("^vendor/")
		end, std_cache)
	end
	local list = vim.list_extend(vim.deepcopy(std_cache), module_packages())
	return filter(list, lead)
end

function M.setup()
	local function cmd(name, fn, desc, opts)
		vim.api.nvim_create_user_command(
			name,
			fn,
			vim.tbl_extend("force", {
				desc = desc,
				nargs = 0,
			}, opts or {})
		)
	end

	-- ── Status ──────────────────────────────────────────────────────────────────
	cmd("GotoolsStatus", function()
		require("gotools.ui.notify").status_dashboard()
	end, "Show gotools tool status")

	cmd("GotoolsInstall", function()
		local names = vim.tbl_keys(require("gotools.state").get("config").tools)
		table.sort(names)
		require("gotools.ui.notify").missing_tools(require("gotools.tools").missing(names))
	end, "Install missing Go tools")

	-- ── gotests ──────────────────────────────────────────────────────────────────
	cmd("GoTestGenFile", function()
		require("gotools.adapters.gotests").run_for_package()
	end, "Generate tests for current file (all functions)")

	cmd("GoTestGenFunc", function()
		require("gotools.adapters.gotests").run_for_func()
	end, "Generate test for function under cursor")

	cmd("GoTestGenWrite", function()
		require("gotools.adapters.gotests").run(nil, { all = true, write = true })
	end, "Generate and write tests immediately")

	-- ── Testing (neotest) ────────────────────────────────────────────────────────
	local function testing(fn)
		return function()
			require("gotools.testing")[fn]()
		end
	end

	cmd("GoTest", function(args)
		require("gotools.testing").run_package(args.args ~= "" and args.args or nil)
	end, "Run tests of a package and its subpackages", { nargs = "?", complete = complete_pkg })
	cmd("GoTestAll", testing("run_package"), "Run all tests in the module")
	cmd("GoTestFile", testing("run_file"), "Run tests in the current file")
	cmd("GoTestFunc", testing("run_nearest"), "Run the test at the cursor")
	cmd("GoTestLast", testing("run_last"), "Repeat the last test run")
	cmd("GoTestFailed", testing("run_failed"), "Rerun failed tests")
	cmd("GoTestDebug", testing("debug_nearest"), "Debug the test at the cursor")
	cmd("GoTestWatch", testing("watch"), "Toggle rerunning this file's tests on save")
	cmd("GoTestSummary", testing("summary"), "Toggle the test summary")
	cmd("GoTestOutput", testing("output"), "Show output of the test at the cursor")
	cmd("GoTestPanel", testing("output_panel"), "Toggle the test output panel")
	cmd("GoTestAttach", testing("attach"), "Follow the output of a running test")
	cmd("GoTestNextFailed", function()
		require("gotools.testing").jump_failed(1)
	end, "Go to the next failed test")
	cmd("GoTestPrevFailed", function()
		require("gotools.testing").jump_failed(-1)
	end, "Go to the previous failed test")
	cmd("GoTestCover", function(args)
		if args.bang then
			require("gotools.cover").clear()
		else
			require("gotools.testing").cover(args.args ~= "" and args.args or nil)
		end
	end, "Run tests and show coverage (! to clear)", { bang = true, nargs = "?", complete = complete_pkg })
	cmd("GoTestCoverSummary", function()
		require("gotools.cover").summary()
	end, "Show coverage per file")
	cmd("GoTestRace", testing("toggle_race"), "Toggle the race detector for tests")
	cmd("GoTestTags", function(args)
		require("gotools.testing").set_tags(vim.split(args.args, "[%s,]+", { trimempty = true }))
	end, "Set build tags for tests (none to clear)", { nargs = "*" })
	cmd("GoTestStop", function(args)
		require("gotools.testing").stop(args.bang)
	end, "Stop the last test run (! to choose)", { bang = true })

	-- ── gomodifytags ──────────────────────────────────────────────────────────────
	cmd("GoModifyTags", function()
		require("gotools.adapters.gomodifytags").edit_tags()
	end, "Open interactive tag editor")

	-- ── iferr ────────────────────────────────────────────────────────────────────
	cmd("GoIfErr", function()
		require("gotools.adapters.iferr").run()
	end, "Insert iferr error check at cursor")

	-- ── fillstruct / fillswitch ───────────────────────────────────────────────────
	cmd("GoFillStruct", function()
		require("gotools.adapters.fillstruct").run()
	end, "Fill struct with zero values")

	cmd("GoFillSwitch", function()
		require("gotools.adapters.fillswitch").run()
	end, "Fill switch with all cases")

	-- ── govulncheck ───────────────────────────────────────────────────────────────
	cmd("GoVulnCheck", function(args)
		local pkg = args.args ~= "" and args.args or "./..."
		require("gotools.adapters.govulncheck").run(pkg)
	end, "Run govulncheck vulnerability scan", { nargs = "?", complete = complete_pkg })

	-- ── Toolchain ─────────────────────────────────────────────────────────────────
	cmd("GoBuild", function(args)
		local tc = require("gotools.adapters.toolchain")
		tc.build(nil, args.args ~= "" and args.args or nil)
	end, "go build", { nargs = "?", complete = complete_pkg })

	cmd("GoRun", function(args)
		require("gotools.adapters.toolchain").run(nil, args.fargs)
	end, "go run current file [args]", { nargs = "*", complete = "file" })

	cmd("GoRunPkg", function(args)
		require("gotools.adapters.toolchain").run_pkg(nil, args.fargs)
	end, "go run current package [args]", { nargs = "*", complete = "file" })

	cmd("GoTestNative", function(args)
		local tc = require("gotools.adapters.toolchain")
		local pkg = args.args ~= "" and args.args or "./..."
		tc.test(nil, pkg)
	end, "go test (native terminal)", { nargs = "?", complete = complete_pkg })

	cmd("GoTestFuncNative", function()
		require("gotools.adapters.toolchain").test_func()
	end, "go test current function (native)")

	cmd("GoModTidy", function()
		require("gotools.adapters.toolchain").mod_tidy()
	end, "go mod tidy")

	cmd("GoModVendor", function()
		require("gotools.adapters.toolchain").mod_vendor()
	end, "go mod vendor")

	cmd("GoGenerate", function(args)
		local pkg = args.args ~= "" and args.args or "./..."
		require("gotools.adapters.toolchain").generate(nil, pkg)
	end, "go generate", { nargs = "?", complete = complete_pkg })

	cmd("GoFmt", function()
		require("gotools.adapters.toolchain").fmt()
	end, "gofmt current file")

	cmd("GoImports", function()
		require("gotools.adapters.toolchain").organize_imports()
	end, "Organize imports (gopls or goimports)")

	cmd("GoDoc", function(args)
		local pkg = args.args ~= "" and args.args or nil
		require("gotools.adapters.toolchain").doc(pkg)
	end, "go doc", { nargs = "?", complete = complete_doc })

	cmd("GoVet", function(args)
		local pkg = args.args ~= "" and args.args or "./..."
		require("gotools.adapters.toolchain").vet(nil, pkg)
	end, "go vet", { nargs = "?", complete = complete_pkg })

	-- ── Terminal ──────────────────────────────────────────────────────────────────
	cmd("GoTerminal", function()
		require("gotools.ui.terminal").open_go_repl()
	end, "Open persistent Go terminal")
end

return M
