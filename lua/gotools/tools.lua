-- lua/gotools/tools.lua
-- External CLI management: is a tool there, ask to install it, install it.
local job = require("gotools.async.job")
local notify = require("gotools.ui.notify")
local spinner = require("gotools.ui.spinner")
local state = require("gotools.state")
local M = {}

-- Only needed by some setups (gopls covers the first three, dlv is for
-- debugging), so these are offered when a command needs them, not on startup.
M.on_demand = { fillstruct = true, fillswitch = true, goimports = true, dlv = true }

-- What each tool is for, as shown in the panels.
M.purpose = {
	go = "toolchain (required)",
	gotests = "generate tests",
	gomodifytags = "edit struct tags",
	iferr = "insert error checks",
	gopls = "language server",
	goimports = "organize imports",
	dlv = "debug tests",
	gotestsum = "run tests",
	fillstruct = "fill structs",
	fillswitch = "fill switches",
	govulncheck = "scan for vulnerabilities",
}

local installing = {} -- { [name] = true }
local declined = {} -- optional tools the user said no to in this session

---The Go toolchain is not `go install`able, so it comes from the system
---package manager, in a terminal because that may ask for confirmation.
local function go_spec()
	local install
	if vim.fn.has("win32") == 1 and vim.fn.executable("winget") == 1 then
		install = { "winget", "install", "--id", "GoLang.Go", "-e" }
	elseif vim.fn.has("mac") == 1 and vim.fn.executable("brew") == 1 then
		install = { "brew", "install", "go" }
	end
	return { bin = "go", install = install, terminal = true, url = "https://go.dev/dl/" }
end

---@param name string
---@return { bin: string, install: string|string[]|nil, terminal?: boolean, url?: string }|nil
function M.spec(name)
	local tools = (state.get("config") or {}).tools or {}
	return tools[name] or (name == "go" and go_spec() or nil)
end

local go_bin
---Directory `go install` writes to. Often missing from PATH.
local function go_bin_dir()
	if go_bin or vim.fn.executable("go") ~= 1 then
		return go_bin
	end
	local code, out = job.run_sync({ "go", "env", "GOBIN", "GOPATH" })
	if code ~= 0 then
		return nil
	end
	local lines = vim.split(out, "\r?\n")
	if lines[1] ~= "" then
		go_bin = lines[1]
	elseif (lines[2] or "") ~= "" then
		local sep = vim.fn.has("win32") == 1 and ";" or ":"
		go_bin = vim.fs.joinpath(vim.split(lines[2], sep, { plain = true })[1], "bin")
	end
	return go_bin
end

local function add_to_path(dir)
	local sep = vim.fn.has("win32") == 1 and ";" or ":"
	vim.env.PATH = (vim.env.PATH or "") .. sep .. dir
end

---Is `bin` runnable? If it only exists in Go's bin directory, or in the default
---location of a Go install made during this session, that directory is added
---to Neovim's PATH, so other plugins (neotest) find it too.
---@param bin string
---@return boolean
function M.available(bin)
	if vim.fn.executable(bin) == 1 then
		return true
	end
	local dir
	if bin == "go" then
		dir = vim.fn.has("win32") == 1 and "C:/Program Files/Go/bin" or "/usr/local/go/bin"
	else
		dir = go_bin_dir()
	end
	if dir and vim.fn.executable(vim.fs.joinpath(dir, bin)) == 1 then
		add_to_path(dir)
		return vim.fn.executable(bin) == 1
	end
	return false
end

---@param install string|string[]
---@return string[]
local function to_argv(install)
	if type(install) == "table" then
		return install
	end
	if install:match("^go install ") then
		return vim.split(install, "%s+", { trimempty = true })
	end
	local argv = { vim.o.shell }
	vim.list_extend(argv, vim.split(vim.o.shellcmdflag, " ", { trimempty = true }))
	table.insert(argv, install)
	return argv
end

---Install command as shown to the user.
---@param spec table
---@return string
function M.install_cmd(spec)
	local install = spec.install
	return type(install) == "table" and table.concat(install, " ") or install or "(no install command)"
end

local function install_one(name, done)
	local spec = M.spec(name)
	local function finish(code, err)
		installing[name] = nil
		if code ~= 0 then
			done(false, vim.trim(err or "") ~= "" and vim.trim(err) or ("exit code " .. code))
		elseif not M.available(spec.bin) then
			done(false, ("installed, but `%s` is not on PATH"):format(spec.bin))
		else
			state.set_tool_status(name, "ok")
			done(true)
		end
	end

	installing[name] = true
	if spec.terminal then
		require("gotools.ui.terminal").run_in_term(spec.install, "Install: " .. name, {
			persist = false,
			on_exit = function(code)
				vim.schedule(function()
					finish(code)
				end)
			end,
		})
		return
	end
	local sid = spinner.start(("installing %s"):format(name))
	job.run({
		cmd = to_argv(spec.install),
		-- Outside the project: its go.work / GOFLAGS=-mod=vendor must not matter.
		cwd = vim.uv.os_homedir(),
		on_exit = function(code, stdout, stderr)
			spinner.stop(sid)
			finish(code, stderr ~= "" and stderr or stdout)
		end,
	})
end

---Install tools one after another, without asking.
---@param names string[]
---@param done? fun(ok: boolean)
function M.install(names, done)
	done = done or function() end
	local queue, needs_go = {}, false
	for _, name in ipairs(names) do
		local spec = M.spec(name)
		if not (spec and spec.install) then
			notify.error(("don't know how to install %s%s"):format(name, spec and spec.url and (": see " .. spec.url) or ""))
			return done(false)
		end
		if installing[name] then
			notify.info(name .. " is already being installed")
			return done(false)
		end
		needs_go = needs_go or to_argv(spec.install)[1] == "go"
		table.insert(queue, name)
	end

	local function run()
		local failed = {}
		local function step(i)
			local name = queue[i]
			if not name then
				if #failed > 0 then
					notify.error("install failed\n" .. table.concat(failed, "\n"))
				else
					notify.info("installed: " .. table.concat(queue, ", "))
				end
				return done(#failed == 0)
			end
			install_one(name, function(ok, err)
				if not ok then
					table.insert(failed, name .. ": " .. err)
				end
				step(i + 1)
			end)
		end
		step(1)
	end

	if needs_go and not vim.list_contains(names, "go") then
		M.ensure("go", run, { on_decline = function()
			done(false)
		end })
	else
		run()
	end
end

---@param names string[]
---@return string[]
function M.missing(names)
	return vim.tbl_filter(function(name)
		local spec = M.spec(name)
		local ok = spec ~= nil and M.available(spec.bin)
		state.set_tool_status(name, ok and "ok" or "missing")
		return not ok
	end, names)
end

---@class EnsureOpts
---@field optional? boolean       there is a fallback: a "no" is remembered for the session
---@field at_cursor? boolean      `cb` acts on the cursor position
---@field on_decline? fun()       called when the tools are still missing afterwards

---Run `cb` once every tool is available, asking to install the missing ones.
---When nothing is missing `cb` runs immediately.
---@param names string|string[]
---@param cb fun()
---@param opts? EnsureOpts
function M.ensure(names, cb, opts)
	opts = opts or {}
	local missing = M.missing(type(names) == "table" and names or { names })
	if #missing == 0 then
		return cb()
	end
	local decline = opts.on_decline or function() end
	if opts.optional and vim.iter(missing):any(function(n)
		return declined[n]
	end) then
		return decline()
	end
	for _, name in ipairs(missing) do
		local spec = M.spec(name)
		if not (spec and spec.install) then
			notify.error(("`%s` is required but not installed%s"):format(name, spec and spec.url and (": see " .. spec.url) or ""))
			return decline()
		end
	end

	local buf = vim.api.nvim_get_current_buf()
	local pos = vim.api.nvim_win_get_cursor(0)
	local prompt = #missing == 1
			and ("%s is not installed. Run `%s`?"):format(missing[1], M.install_cmd(M.spec(missing[1])))
		or ("Not installed: %s. Install them?"):format(table.concat(missing, ", "))

	vim.ui.select({ "Install", "Not now" }, { prompt = prompt }, function(choice)
		if choice ~= "Install" then
			for _, name in ipairs(missing) do
				declined[name] = true
			end
			return decline()
		end
		M.install(missing, function(ok)
			if not ok then
				return decline()
			end
			-- Installing takes a while. Don't act on whatever the user moved to.
			local moved = vim.api.nvim_get_current_buf() ~= buf
				or (opts.at_cursor and not vim.deep_equal(vim.api.nvim_win_get_cursor(0), pos))
			if moved then
				notify.info("you moved while installing: run the command again")
				return
			end
			cb()
		end)
	end)
end

---First Go buffer: report missing tools and offer to install them.
function M.startup_check()
	local config = state.get("config") or {}
	local mode = config.check_on_start
	if mode == false or config.notify_missing == false or #vim.api.nvim_list_uis() == 0 then
		return
	end
	local names = vim.tbl_filter(function(n)
		return not M.on_demand[n]
	end, vim.tbl_keys(config.tools))
	table.sort(names)
	if not M.available("go") then
		table.insert(names, 1, "go")
	end
	local missing = M.missing(names)
	if #missing == 0 then
		return
	end
	local list = table.concat(missing, ", ")
	if mode == "notify" then
		notify.warn(("missing tools: %s (run :GotoolsInstall)"):format(list))
		return
	end
	vim.ui.select({ "Install all", "Choose…", "Not now" }, {
		prompt = "Missing Go tools: " .. list,
	}, function(choice)
		if choice == "Install all" then
			M.install(missing)
		elseif choice == "Choose…" then
			notify.missing_tools(missing)
		end
	end)
end

return M
