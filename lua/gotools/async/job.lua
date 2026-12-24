-- lua/gotools/async/job.lua
-- Thin, non-blocking wrapper around vim.system (Neovim 0.10+)
local state = require("gotools.state")
local M = {}

---@class JobOpts
---@field cmd string[]
---@field cwd? string
---@field env? table<string,string>
---@field stdin? string
---@field on_stdout? fun(line: string)
---@field on_stderr? fun(line: string)
---@field on_exit? fun(code: integer, stdout: string, stderr: string)
---@field timeout? integer  milliseconds

---Build a line-splitting stream handler. Lines from one chunk are delivered in
---a single scheduled callback instead of one vim.schedule per line, which
---matters for chatty commands such as `go test -json`.
local function line_reader(buf, cb)
	local partial = ""
	local function feed(data)
		local lines = vim.split(partial .. data, "\n", { plain = true })
		partial = table.remove(lines)
		for i, line in ipairs(lines) do
			-- vim.system's `text` option doesn't apply to output callbacks.
			lines[i] = line:gsub("\r+$", "")
		end
		if #lines == 0 then
			return
		end
		vim.list_extend(buf, lines)
		if cb then
			vim.schedule(function()
				for _, line in ipairs(lines) do
					cb(line)
				end
			end)
		end
	end
	local function flush()
		if partial ~= "" then
			local last = partial:gsub("\r+$", "")
			partial = ""
			table.insert(buf, last)
			if cb then
				vim.schedule(function()
					cb(last)
				end)
			end
		end
	end
	return feed, flush
end

---Run a command asynchronously.
---Returns a job id that can be used to cancel, or nil if it failed to start
---(on_exit is still called, with code -1 and the error in stderr).
---@param opts JobOpts
---@return integer|nil job_id
function M.run(opts)
	local id = state.next_job_id()
	local stdout_buf = {}
	local stderr_buf = {}
	local feed_out, flush_out = line_reader(stdout_buf, opts.on_stdout)
	local feed_err, flush_err = line_reader(stderr_buf, opts.on_stderr)

	local sys_opts = {
		cwd = opts.cwd or vim.uv.cwd(),
		env = opts.env,
		text = true,
		stdin = opts.stdin or false,
		timeout = opts.timeout,
		stdout = function(_, data)
			if data then
				feed_out(data)
			end
		end,
		stderr = function(_, data)
			if data then
				feed_err(data)
			end
		end,
	}

	local ok, handle = pcall(vim.system, opts.cmd, sys_opts, function(result)
		flush_out()
		flush_err()
		state.remove_job(id)
		vim.schedule(function()
			if opts.on_exit then
				opts.on_exit(result.code, table.concat(stdout_buf, "\n"), table.concat(stderr_buf, "\n"))
			end
		end)
	end)

	if not ok then
		-- Typically ENOENT (binary not in PATH) or an invalid cwd.
		vim.schedule(function()
			if opts.on_exit then
				opts.on_exit(-1, "", ("failed to start `%s`: %s"):format(opts.cmd[1], tostring(handle)))
			end
		end)
		return nil
	end

	state.add_job(id, handle)
	return id
end

---Is the job still running?
---@param id integer|nil
---@return boolean
function M.is_running(id)
	return id ~= nil and state.get("jobs")[id] ~= nil
end

---Cancel a running job.
---@param id integer|nil
function M.cancel(id)
	if not id then
		return
	end
	local handle = state.get("jobs")[id]
	if handle then
		pcall(handle.kill, handle, 9)
		state.remove_job(id)
	end
end

---Run a command synchronously (blocking). Use only for quick tool checks.
---@param cmd string[]
---@param cwd? string
---@return integer code, string stdout, string stderr
function M.run_sync(cmd, cwd)
	local ok, obj = pcall(vim.system, cmd, {
		cwd = cwd or vim.uv.cwd(),
		text = true,
	})
	if not ok then
		return -1, "", tostring(obj)
	end
	local result = obj:wait(5000)
	return result.code, result.stdout or "", result.stderr or ""
end

return M
