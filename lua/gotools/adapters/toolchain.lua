-- lua/gotools/adapters/toolchain.lua
-- Standard `go` toolchain commands
local job    = require("gotools.async.job")
local term   = require("gotools.ui.terminal")
local detect = require("gotools.utils.detect")
local tools  = require("gotools.tools")
local notify = require("gotools.ui.notify")
local spinner= require("gotools.ui.spinner")
local quickfix = require("gotools.ui.quickfix")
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
    notify.warn("not inside a test function")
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

---List the locations in a failed command's output in the quickfix window.
---@return boolean listed false if the output has none
local function list_problems(title, output, base, severity)
  local items = detect.parse_locs(output, base, severity)
  if #items == 0 then return false end
  quickfix.open(title, items)
  notify.warn(("%s: %d problem%s"):format(title, #items, #items == 1 and "" or "s"))
  return true
end

---What to look up for the cursor: `fmt.Println` on either half of it, then the
---word alone (`x.Method` on a variable means nothing to `go doc`).
local function doc_candidates()
  local line = vim.api.nvim_get_current_line()
  local col = vim.api.nvim_win_get_cursor(0)[2] + 1
  local word = vim.fn.expand("<cword>")
  local from = 1
  while true do
    local s, e = line:find("[%a_][%w_]*%.[%a_][%w_]*", from)
    if not s then break end
    if s <= col and col <= e then return { line:sub(s, e), word } end
    from = e + 1
  end
  return word ~= "" and { word } or {}
end

local function show_doc(symbols)
  if #symbols == 0 then
    notify.warn("go doc: nothing to look up here, give it a package or symbol")
    return
  end
  -- From the file's own package, so its symbols and imports resolve. Relative
  -- paths come from command completion, which starts at the module root.
  local dir = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(0), ":p:h")
  if vim.bo.buftype ~= "" or vim.fn.isdirectory(dir) == 0 or vim.startswith(symbols[1], ".") then
    dir = cwd(0)
  end

  local first_error
  local function try(i)
    local symbol = symbols[i]
    local sid = spinner.start("go doc " .. symbol)
    job.run({
      cmd     = { "go", "doc", symbol },
      cwd     = dir,
      on_exit = function(code, stdout, stderr)
        spinner.stop(sid)
        if code == 0 then
          term.show_output(vim.split(vim.trim(stdout), "\n", { plain = true }), { "go doc", symbol }, "go")
          return
        end
        first_error = first_error or stderr
        if symbols[i + 1] then return try(i + 1) end
        -- A file in this package that doesn't parse, e.g. an empty one.
        if not list_problems("go doc " .. symbols[1], first_error, dir, "E") then
          notify.error("go doc: " .. vim.trim(first_error):gsub("^doc: ", ""))
        end
      end,
    })
  end
  try(1)
end

function M.doc(pkg)
  tools.ensure("go", function() show_doc(pkg and { pkg } or doc_candidates()) end, { at_cursor = pkg == nil })
end

-- ─── Vet ─────────────────────────────────────────────────────────────────────

local function vet(bufnr, pkg)
  local title = "go vet " .. pkg
  local sid = spinner.start(title)
  local root = cwd(bufnr)
  job.run({
    cmd     = { "go", "vet", pkg },
    cwd     = root,
    on_exit = function(code, stdout, stderr)
      spinner.stop(sid)
      if code == 0 then
        quickfix.clear(title)
        notify.info(title .. ": no problems")
        return
      end
      local output = vim.trim(stdout .. "\n" .. stderr)
      if not list_problems(title, output, root, "W") then
        term.show_output(vim.split(output, "\n"), { "go vet", pkg, { "failed", "GotoolsError" } })
      end
    end,
  })
end

function M.vet(bufnr, pkg)
  tools.ensure("go", function() vet(bufnr, pkg or "./...") end)
end

return M
