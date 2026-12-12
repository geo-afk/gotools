-- lua/gotools/utils/detect.lua
local job = require("gotools.async.job")
local state = require("gotools.state")
local notify = require("gotools.ui.notify")
local M = {}

local IS_WIN = vim.uv.os_uname().sysname:find("Windows") ~= nil

---Check if an executable exists in PATH
---@param bin string
---@return boolean
function M.has_bin(bin)
	return vim.fn.executable(bin) == 1
end

---Read a Go binary's module version from its embedded build info
---(`go version -m`), which works for every `go install`ed tool.
---@param bin string
---@param callback fun(version: string|nil)
function M.get_version_async(bin, callback)
	local path = vim.fn.exepath(bin)
	if path == "" then
		callback(nil)
		return
	end
	job.run({
		cmd = { "go", "version", "-m", path },
		on_exit = function(code, stdout, _)
			if code ~= 0 then
				callback(nil)
				return
			end
			local ver = stdout:match("\n%s*mod%s+%S+%s+(%S+)")
			if ver == "(devel)" then
				ver = nil
			end
			callback(ver and ver:gsub("^v", "") or nil)
		end,
	})
end

---Validate all configured tools and update state. Cheap: only PATH lookups,
---no processes are spawned. Missing tools are reported with one notification
---(see `:GotoolsInstall`) instead of a focus-stealing popup.
---@param tools_cfg table
---@param opts? { quiet?: boolean }
---@return { name: string, cfg: table }[] missing
function M.validate_all(tools_cfg, opts)
	opts = opts or {}
	local missing = {}
	for name, cfg in pairs(tools_cfg) do
		if M.has_bin(cfg.bin) then
			if not state.tool_ok(name) then
				state.set_tool_status(name, "ok")
			end
		else
			state.set_tool_status(name, "missing")
			table.insert(missing, { name = name, cfg = cfg })
		end
	end
	table.sort(missing, function(a, b)
		return a.name < b.name
	end)

	local config = state.get("config") or {}
	if #missing > 0 and not opts.quiet and config.notify_missing ~= false then
		local names = vim.tbl_map(function(m)
			return m.name
		end, missing)
		notify.warn(("missing tools: %s — run :GotoolsInstall"):format(table.concat(names, ", ")))
	end
	return missing
end

---Fetch versions for every available tool (used by the status dashboard).
---@param tools_cfg table
---@param on_done fun()
function M.fetch_versions(tools_cfg, on_done)
	local pending = 0
	for name, cfg in pairs(tools_cfg) do
		if M.has_bin(cfg.bin) and not state.tool_version(name) then
			pending = pending + 1
			M.get_version_async(cfg.bin, function(ver)
				state.set_tool_status(name, "ok", ver)
				pending = pending - 1
				if pending == 0 then
					on_done()
				end
			end)
		end
	end
	if pending == 0 then
		on_done()
	end
end

---Validate single tool; return boolean
function M.require_tool(name)
	if state.tool_ok(name) then
		return true
	end
	local cfg = require("gotools.state").get("config").tools[name]
	if not cfg then
		notify.error("Unknown tool: " .. name)
		return false
	end
	if not M.has_bin(cfg.bin) then
		notify.missing_tools({ { name = name, cfg = cfg } })
		return false
	end
	state.set_tool_status(name, "ok")
	return true
end

---Detect Go module root from given path
---@param path string  file or dir path
---@return string|nil  module root dir
function M.find_module_root(path)
	if not path or path == "" then
		path = vim.uv.cwd()
	end
	local dir = vim.fn.isdirectory(path) == 1 and path or vim.fn.fnamemodify(path, ":h")
	local result = vim.fs.find("go.mod", { upward = true, path = dir })
	if result and #result > 0 then
		return vim.fs.normalize(vim.fn.fnamemodify(result[1], ":h"))
	end
	return nil
end

---Detect relative package path for testing/running from module root or cwd
---@param bufnr integer?
---@return string  e.g. "." or "./pkg/auth"
function M.package_rel(bufnr)
	local file = vim.api.nvim_buf_get_name(bufnr or 0)
	if not file or file == "" then
		return "."
	end
	local root = M.find_module_root(file) or vim.uv.cwd()
	local file_dir = vim.fs.normalize(vim.fn.fnamemodify(file, ":h"))
	local root_norm = vim.fs.normalize(root)
	if file_dir == root_norm or file_dir:sub(1, #root_norm) ~= root_norm then
		return "."
	end
	local rel = file_dir:sub(#root_norm + 2)
	return (rel == "" or rel == ".") and "." or "./" .. rel
end

---Detect current package import path
---@param bufnr integer
---@return string  e.g. "github.com/foo/bar/pkg" or "."
function M.package_of(bufnr)
	local file = vim.api.nvim_buf_get_name(bufnr or 0)
	local root = M.find_module_root(file)
	if not root then
		return "."
	end
	local file_dir = vim.fs.normalize(vim.fn.fnamemodify(file, ":h"))
	local root_norm = vim.fs.normalize(root)
	local rel = ""
	if file_dir ~= root_norm and file_dir:sub(1, #root_norm) == root_norm then
		rel = file_dir:sub(#root_norm + 2)
	end
	local mod_name = M.module_name(root_norm)
	if not mod_name or mod_name == "main" then
		return rel == "" and "." or "./" .. rel
	end
	return mod_name .. (rel ~= "" and "/" .. rel or "")
end

---Read the module path from go.mod at a given root
---@param root string
---@return string|nil
function M.module_name(root)
	local f = io.open(vim.fs.joinpath(root, "go.mod"), "r")
	if not f then
		return nil
	end
	for line in f:lines() do
		local name = line:match("^%s*module%s+\"?([^%s\"]+)")
		if name then
			f:close()
			return name
		end
	end
	f:close()
	return nil
end

---Directory of a package given its import path (as reported by `go test -json`).
---@param root string module root
---@param import_path string|nil
---@return string
function M.package_dir(root, import_path)
	if not import_path or import_path == "" or import_path == "." then
		return root
	end
	import_path = import_path:gsub("%s*%[.*%]$", "") -- "pkg [pkg.test]" -> "pkg"
	local mod = M.module_name(root)
	if mod and import_path == mod then
		return root
	end
	if mod and import_path:sub(1, #mod + 1) == mod .. "/" then
		return vim.fs.joinpath(root, import_path:sub(#mod + 2))
	end
	if import_path:match("^%./") then
		return vim.fs.joinpath(root, import_path:sub(3))
	end
	return root
end

local function is_abs(path)
	return path:match("^%a:[\\/]") ~= nil or path:match("^[\\/]") ~= nil
end

---Parse a compiler / vet / test location such as
---  "./pkg/a.go:12:5: undefined: x", "    a_test.go:6: boom", "C:\\x\\a.go:3: msg"
---@param line string
---@param base string directory relative paths are resolved against
---@return { filename: string, lnum: integer, col: integer|nil, text: string }|nil
function M.parse_loc(line, base)
	local path, lnum, rest = line:match("^%s*(%a:[\\/][^:]-%.go):(%d+):?(.*)$")
	if not path then
		path, lnum, rest = line:match("^%s*([^:%s][^:]-%.go):(%d+):?(.*)$")
	end
	if not path then
		return nil
	end
	local col, msg = rest:match("^(%d+):%s*(.*)$")
	if not col then
		msg = rest:gsub("^%s*", "")
	end
	if not is_abs(path) then
		path = vim.fs.joinpath(base, (path:gsub("^%.[\\/]", "")))
	end
	return { filename = vim.fs.normalize(path), lnum = tonumber(lnum), col = tonumber(col), text = msg }
end

---Return OS-aware install command string
---@param cfg table  tool config entry
---@return string
function M.install_cmd(cfg)
	return cfg.install
end

function M.is_windows()
	return IS_WIN
end

---WSL detection
---@return boolean
function M.is_wsl()
	if not IS_WIN then
		local uname = vim.uv.os_uname()
		return uname.release:lower():find("microsoft") ~= nil
	end
	return false
end

local function is_test_name(name)
	if not name or name == "" then
		return false
	end
	return name:match("^Test[%w_]*$") ~= nil
		or name:match("^Benchmark[%w_]*$") ~= nil
		or name:match("^Example[%w_]*$") ~= nil
		or name:match("^Fuzz[%w_]*$") ~= nil
end

local function check_test_line(line)
	if not line then
		return nil
	end
	return line:match("^%s*func%s+(Test[%w_]*)")
		or line:match("^%s*func%s+(Benchmark[%w_]*)")
		or line:match("^%s*func%s+(Example[%w_]*)")
		or line:match("^%s*func%s+(Fuzz[%w_]*)")
		or line:match("^%s*func%s*%b()%s*(Test[%w_]*)")
		or line:match("^%s*func%s*%b()%s*(Benchmark[%w_]*)")
		or line:match("^%s*func%s*%b()%s*(Example[%w_]*)")
		or line:match("^%s*func%s*%b()%s*(Fuzz[%w_]*)")
end

---Detect the name of the test function at or above the cursor
---@param bufnr integer?
---@param row integer?  1-indexed row
---@return string|nil
function M.detect_test_func(bufnr, row)
	local win = vim.api.nvim_get_current_win()
	local cursor = vim.api.nvim_win_get_cursor(win)
	bufnr = bufnr or vim.api.nvim_win_get_buf(win)
	row = row or cursor[1]
	local col = cursor[2] or 0

	-- Try treesitter first (Neovim 0.12 native)
	local ok_ts, ts = pcall(require, "vim.treesitter")
	if ok_ts and ts.get_node then
		local ok_node, node = pcall(ts.get_node, { bufnr = bufnr, pos = { row - 1, col } })
		if not (ok_node and node) then
			ok_node, node = pcall(ts.get_node)
		end
		if ok_node and node then
			local curr = node
			while curr do
				local ntype = curr:type()
				if ntype == "function_declaration" or ntype == "method_declaration" then
					local name_nodes = curr:field("name")
					if name_nodes and #name_nodes > 0 then
						local name = vim.treesitter.get_node_text(name_nodes[1], bufnr)
						if is_test_name(name) then
							return name
						end
					end
					for child in curr:iter_children() do
						local ctype = child:type()
						if ctype == "identifier" or ctype == "field_identifier" then
							local name = vim.treesitter.get_node_text(child, bufnr)
							if is_test_name(name) then
								return name
							end
						end
					end
				end
				curr = curr:parent()
			end
		end
	end

	-- Fallback to line scanning
	local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)

	-- 1. Scan upwards from current row:
	-- If we hit '}' at column 0 first, we exited a previous function, so stop upwards scan
	for i = row, 1, -1 do
		local line = lines[i]
		if line then
			local m = check_test_line(line)
			if m then
				return m
			end
			if line:match("^%s*func%s+") or line:match("^%s*func%s*%b()") then
				break
			end
			if i < row and line:match("^}") then
				break
			end
		end
	end

	-- 2. Scan downwards if cursor is on comment or blank lines right above a test
	for i = row + 1, math.min(row + 20, #lines) do
		local line = lines[i]
		if line then
			local m = check_test_line(line)
			if m then
				return m
			end
			if line:match("^%s*func%s+") or line:match("^%s*func%s*%b()") then
				break
			end
		end
	end

	return nil
end

---Detect the name of any function at or above the cursor
---@param bufnr integer?
---@param row integer?  1-indexed row
---@return string|nil
function M.detect_any_func(bufnr, row)
	local win = vim.api.nvim_get_current_win()
	local cursor = vim.api.nvim_win_get_cursor(win)
	bufnr = bufnr or vim.api.nvim_win_get_buf(win)
	row = row or cursor[1]
	local col = cursor[2] or 0

	-- Try treesitter first (Neovim 0.12 native)
	local ok_ts, ts = pcall(require, "vim.treesitter")
	if ok_ts and ts.get_node then
		local ok_node, node = pcall(ts.get_node, { bufnr = bufnr, pos = { row - 1, col } })
		if not (ok_node and node) then
			ok_node, node = pcall(ts.get_node)
		end
		if ok_node and node then
			local curr = node
			while curr do
				local ntype = curr:type()
				if ntype == "function_declaration" or ntype == "method_declaration" then
					local name_nodes = curr:field("name")
					if name_nodes and #name_nodes > 0 then
						local name = vim.treesitter.get_node_text(name_nodes[1], bufnr)
						if name and name ~= "" then
							return name
						end
					end
					for child in curr:iter_children() do
						local ctype = child:type()
						if ctype == "identifier" or ctype == "field_identifier" then
							local name = vim.treesitter.get_node_text(child, bufnr)
							if name and name ~= "" then
								return name
							end
						end
					end
				end
				curr = curr:parent()
			end
		end
	end

	local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
	for i = math.min(row, #lines), 1, -1 do
		local line = lines[i]
		if line then
			-- Method with receiver: func (recv Type) MethodName(
			local m = line:match("^%s*func%s+%b()%s+([%w_]+)%s*%(")
			if m then return m end
			-- Plain function: func FuncName(
			m = line:match("^%s*func%s+([%w_]+)%s*%(")
			if m then return m end
			if i < row and line:match("^}") then
				break
			end
		end
	end

	for i = row + 1, math.min(row + 20, #lines) do
		local line = lines[i]
		if line then
			local m = line:match("^%s*func%s+%b()%s+([%w_]+)%s*%(")
				or line:match("^%s*func%s+([%w_]+)%s*%(")
			if m then return m end
		end
	end

	return nil
end

return M
