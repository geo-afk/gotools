-- lua/gotools/adapters/toolchain.lua
-- Standard `go` toolchain commands
local job    = require("gotools.async.job")
local term   = require("gotools.ui.terminal")
local detect = require("gotools.utils.detect")
local tools  = require("gotools.tools")
local notify = require("gotools.ui.notify")
local spinner= require("gotools.ui.spinner")
local win    = require("gotools.ui.window")
local M = {}

---Resolve module root cwd
local function cwd(bufnr)
  local file = vim.api.nvim_buf_get_name(bufnr or 0)
  return detect.find_module_root(file) or vim.uv.cwd()
end

---Run a go command in the terminal (visible output)
---@param args string[]   e.g. {"build", "./..."}
---@param title? string
---@param bufnr? integer
function M.run_in_term(args, title, bufnr)
  local t = title or ("go " .. args[1])
  -- argv list: no shell, so paths with spaces / special chars just work.
  local cmd = vim.list_extend({ "go" }, args)
  -- Each command (build, run, test…) gets its own persistent terminal slot.
  local key = "go_tc_" .. t:gsub("%W", "_"):lower()
  local dir = cwd(bufnr)
  tools.ensure("go", function()
    term.run_in_term(cmd, t, {
      key     = key,
      persist = true,
      cwd     = dir,
    })
  end)
end

-- ─── Build ────────────────────────────────────────────────────────────────────

function M.build(bufnr, pkg)
  pkg = pkg or "./..."
  M.run_in_term({ "build", "-v", pkg }, "go build", bufnr)
end

-- ─── Run ─────────────────────────────────────────────────────────────────────

function M.run(bufnr, args)
  local file = vim.api.nvim_buf_get_name(bufnr or 0)
  if not file:match("%.go$") then
    notify.warn("go run: current buffer is not a Go file")
    return
  end
  local cmd = { "run", file }
  vim.list_extend(cmd, args or {})
  M.run_in_term(cmd, "go run", bufnr)
end

function M.run_pkg(bufnr, args)
  local cmd = { "run", detect.package_rel(bufnr or 0) }
  vim.list_extend(cmd, args or {})
  M.run_in_term(cmd, "go run pkg", bufnr)
end

-- ─── Test ─────────────────────────────────────────────────────────────────────

function M.test(bufnr, pkg, flags)
  pkg   = pkg or "./..."
  flags = flags or {}
  local cmd_args = vim.list_extend({ "test", "-v" }, flags)
  table.insert(cmd_args, pkg)
  M.run_in_term(cmd_args, "go test", bufnr)
end

function M.test_func()
  local bufnr = vim.api.nvim_get_current_buf()
  local row   = vim.api.nvim_win_get_cursor(0)[1]
  local func_name = detect.detect_test_func(bufnr, row)
  if not func_name then
    notify.warn("toolchain: not inside a Test function")
    return
  end
  local pkg = detect.package_rel(bufnr)
  local pattern = "^" .. func_name .. "$"
  local args = func_name:match("^Benchmark") and { "test", "-run", "^$", "-bench", pattern, "-benchmem", pkg }
    or { "test", "-v", "-run", pattern, pkg }
  M.run_in_term(args, "go test: " .. func_name, bufnr)
end

-- ─── Mod ─────────────────────────────────────────────────────────────────────

function M.mod_tidy(bufnr)
  M.run_in_term({ "mod", "tidy" }, "go mod tidy", bufnr)
end

function M.mod_vendor(bufnr)
  M.run_in_term({ "mod", "vendor" }, "go mod vendor", bufnr)
end

function M.mod_download(bufnr)
  M.run_in_term({ "mod", "download" }, "go mod download", bufnr)
end

-- ─── Generate ────────────────────────────────────────────────────────────────

function M.generate(bufnr, pkg)
  pkg = pkg or "./..."
  M.run_in_term({ "generate", pkg }, "go generate", bufnr)
end

-- ─── Fmt ─────────────────────────────────────────────────────────────────────

---Pipe the buffer through a formatter (stdin → stdout) and apply only the
---changed hunks. Works on unsaved buffers; never touches the file on disk.
---@param cmd string[]
---@param bufnr integer
---@param label string
local function format_buf(cmd, bufnr, label)
  local bufutil = require("gotools.utils.buf")
  local valid = bufutil.guard(bufnr)
  job.run({
    cmd   = cmd,
    cwd   = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(bufnr), ":h"),
    stdin = bufutil.text(bufnr),
    on_exit = function(code, stdout, stderr)
      if code ~= 0 then
        notify.error(label .. ": " .. vim.trim(stderr))
        return
      end
      if not valid() then
        notify.warn(label .. ": buffer changed while formatting, skipped")
        return
      end
      local lines = vim.split(stdout, "\n", { plain = true })
      if lines[#lines] == "" then table.remove(lines) end
      if #lines > 0 then
        bufutil.apply_lines(bufnr, lines)
      end
    end,
  })
end

function M.fmt(bufnr)
  bufnr = (bufnr == nil or bufnr == 0) and vim.api.nvim_get_current_buf() or bufnr
  if not vim.api.nvim_buf_get_name(bufnr):match("%.go$") then return end
  tools.ensure("go", function() format_buf({ "gofmt" }, bufnr, "gofmt") end)
end

-- ─── Imports ─────────────────────────────────────────────────────────────────

function M.organize_imports(bufnr)
  bufnr = (bufnr == nil or bufnr == 0) and vim.api.nvim_get_current_buf() or bufnr
  local client = vim.lsp.get_clients({ bufnr = bufnr, name = "gopls" })[1]
  if client then
    local win_id = vim.fn.bufwinid(bufnr)
    local params = vim.lsp.util.make_range_params(win_id ~= -1 and win_id or 0, client.offset_encoding)
    params.context = { only = { "source.organizeImports" }, diagnostics = {} }
    client:request("textDocument/codeAction", params, function(err, actions)
      if err then
        notify.error("organize imports: " .. (err.message or "gopls error"))
        return
      end
      for _, action in ipairs(actions or {}) do
        if action.edit then
          vim.lsp.util.apply_workspace_edit(action.edit, client.offset_encoding)
        elseif type(action.command) == "table" then
          client:exec_cmd(action.command, { bufnr = bufnr })
        end
      end
    end, bufnr)
    return
  end
  tools.ensure("goimports", function()
    local bin = tools.spec("goimports").bin
    format_buf({ bin, "-srcdir", vim.api.nvim_buf_get_name(bufnr) }, bufnr, "goimports")
  end, { optional = true, on_decline = function() M.fmt(bufnr) end })
end

-- ─── Doc ─────────────────────────────────────────────────────────────────────

local function show_doc(pkg)
  if not pkg then
    -- Use word under cursor
    pkg = vim.fn.expand("<cword>")
  end
  if pkg == "" then
    notify.warn("toolchain: provide a package name for go doc")
    return
  end

  local sid    = spinner.start("go doc: " .. pkg)
  job.run({
    cmd      = { "go", "doc", pkg },
    cwd      = cwd(0),
    on_exit  = function(code, stdout, stderr)
      spinner.stop(sid)
      if code ~= 0 then
        notify.error("go doc: " .. vim.trim(stderr))
        return
      end
      term.show_output(vim.split(stdout, "\n", { plain = true }), "go doc — " .. pkg, nil, "go")
    end,
  })
end

function M.doc(pkg)
  tools.ensure("go", function() show_doc(pkg) end, { at_cursor = pkg == nil })
end

-- ─── Vet ─────────────────────────────────────────────────────────────────────

local function vet(bufnr, pkg)
  local sid = spinner.start("go vet " .. pkg .. "…")
  local root = cwd(bufnr)
  job.run({
    cmd     = { "go", "vet", pkg },
    cwd     = root,
    on_exit = function(code, stdout, stderr)
      spinner.stop(sid)
      if code ~= 0 then
        local combined = (stdout ~= "" and stdout or "") .. (stderr ~= "" and "\n" .. stderr or "")
        local qf = {}
        for _, line in ipairs(vim.split(combined, "\n")) do
          local loc = detect.parse_loc(line, root)
          if loc then
            loc.type = "W"
            table.insert(qf, loc)
          end
        end

        if #qf > 0 then
          vim.fn.setqflist({}, " ", { title = "go vet " .. pkg, items = qf })
          notify.warn("go vet: issues found — :copen")
          vim.cmd("copen")
        else
          -- If not parsable as qf, show raw output in floating window
          local lines = vim.split(combined, "\n")
          term.show_output(lines, "go vet output")
        end
      else
        vim.fn.setqflist({}, " ", { title = "go vet " .. pkg, items = {} })
        notify.info("go vet: clean ✓")
      end
    end,
  })
end

function M.vet(bufnr, pkg)
  tools.ensure("go", function() vet(bufnr, pkg or "./...") end)
end

return M
