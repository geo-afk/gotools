-- lua/gotools/adapters/gotests.lua
local job     = require("gotools.async.job")
local detect  = require("gotools.utils.detect")
local tools   = require("gotools.tools")
local diff_ui = require("gotools.ui.diff")
local spinner = require("gotools.ui.spinner")
local notify  = require("gotools.ui.notify")
local M = {}

---@class GotestsOpts
---@field funcs?      string[]  function names to generate tests for
---@field all?        boolean   generate tests for all functions
---@field parallel?   boolean
---@field named?      boolean
---@field template_dir? string
---@field subtests?   boolean
---@field write?      boolean   write directly without preview

local function escape_re(s)
  return (s:gsub("[%^%$%(%)%.%[%]%*%+%-%?%{%}|\\]", "\\%0"))
end

local function build_cmd(file, opts)
  local state = require("gotools.state").get("config")
  local cfg = state.gotests or {}
  local cmd = { state.tools.gotests.bin }

  if opts.funcs and #opts.funcs > 0 then
    -- gotests filters with -only <regexp> (there is no -run flag).
    local names = vim.tbl_map(escape_re, opts.funcs)
    vim.list_extend(cmd, { "-only", "^(" .. table.concat(names, "|") .. ")$" })
  else
    table.insert(cmd, "-all")
  end

  if opts.parallel or cfg.parallel then
    table.insert(cmd, "-parallel")
  end

  if opts.named or cfg.named_return then
    table.insert(cmd, "-named")
  end

  local subtests = opts.subtests
  if subtests == nil then subtests = cfg.subtests end
  if subtests == false then
    table.insert(cmd, "-nosubtests")
  end

  local tdir = opts.template_dir or cfg.template_dir
  if tdir then
    vim.list_extend(cmd, { "-template_dir", vim.fn.expand(tdir) })
  end

  if opts.write then
    table.insert(cmd, "-w")
  end

  table.insert(cmd, file)
  return cmd
end

---gotests prints "Generated TestX" status lines before the code.
---Its code output is the *complete* test file (existing tests + new ones).
local function strip_status(lines)
  local out, in_code = {}, false
  for _, l in ipairs(lines) do
    if not in_code and l:match("^Generated %S+$") then
      -- skip
    else
      in_code = true
      table.insert(out, l)
    end
  end
  while #out > 0 and out[#out] == "" do table.remove(out) end
  return out
end

---Reload a buffer showing `path` (if any) after the file changed on disk.
local function open_test_file(path)
  local bufnr = vim.fn.bufnr(path)
  if bufnr ~= -1 and vim.api.nvim_buf_is_loaded(bufnr) then
    vim.api.nvim_buf_call(bufnr, function() vim.cmd("checktime") end)
  end
  vim.cmd("edit " .. vim.fn.fnameescape(path))
end

---@param bufnr integer
---@param opts GotestsOpts
local function generate(bufnr, opts)
  local file = vim.api.nvim_buf_get_name(bufnr)
  if file == "" or not file:match("%.go$") then
    notify.error("gotests: current buffer is not a Go file")
    return
  end
  if file:match("_test%.go$") then
    notify.warn("gotests: already in a test file")
    return
  end
  if vim.bo[bufnr].modified then
    -- gotests reads the file from disk.
    vim.api.nvim_buf_call(bufnr, function() vim.cmd("silent update") end)
  end

  local test_file = (file:gsub("%.go$", "_test.go"))
  local test_buf = vim.fn.bufnr(test_file)
  if test_buf ~= -1 and vim.bo[test_buf].modified then
    notify.warn("gotests: save " .. vim.fn.fnamemodify(test_file, ":t") .. " first (it has unsaved changes)")
    return
  end

  local cmd = build_cmd(file, opts)
  local sid = spinner.start("gotests: generating")

  job.run({
    cmd     = cmd,
    cwd     = vim.fn.fnamemodify(file, ":h"),
    on_exit = function(code, stdout, stderr)
      spinner.stop(sid)
      if code ~= 0 then
        notify.error("gotests failed: " .. (stderr ~= "" and stderr or stdout))
        return
      end

      if opts.write then
        if stdout:match("Generated %S+") then
          notify.info("gotests: " .. vim.trim(stdout):gsub("\n", ", "))
          open_test_file(test_file)
        else
          notify.warn("gotests: nothing generated (functions may already have tests)")
        end
        return
      end

      local generated = strip_status(vim.split(stdout, "\n", { plain = true }))
      local has_pkg = false
      for _, l in ipairs(generated) do
        if l:match("^package%s") then has_pkg = true break end
      end
      if not has_pkg then
        -- e.g. "No tests generated for x.go" (exit code is still 0). This also
        -- happens when gotests was built with an older Go than the one that
        -- compiled your dependencies: reinstall it with your current Go.
        local msg = vim.trim(stdout ~= "" and stdout or stderr)
        notify.warn("gotests: " .. (msg ~= "" and msg or "nothing generated")
          .. " (if the functions have no tests yet, update gotests: `u` in :GotoolsStatus)")
        return
      end

      local existing = vim.fn.filereadable(test_file) == 1 and vim.fn.readfile(test_file) or {}

      local shown = diff_ui.show(
        existing,
        generated,
        "gotests",
        function(lines)
          -- gotests already merged the existing file, so write it whole.
          if vim.fn.writefile(lines, test_file) ~= 0 then
            notify.error("gotests: failed to write " .. test_file)
            return
          end
          notify.info("gotests: written to " .. vim.fn.fnamemodify(test_file, ":t"))
          open_test_file(test_file)
        end,
        { left_label = vim.fn.fnamemodify(test_file, ":t") .. (#existing > 0 and "" or " (new file)") }
      )
      if not shown then
        notify.info("gotests: nothing to add, the functions already have tests")
      end
    end,
  })
end

---Generate test file and show diff preview.
---@param bufnr? integer
---@param opts? GotestsOpts
function M.run(bufnr, opts)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  tools.ensure("gotests", function() generate(bufnr, opts or {}) end)
end

---Interactive: pick function under cursor.
function M.run_for_func()
  local bufnr = vim.api.nvim_get_current_buf()
  local row   = vim.api.nvim_win_get_cursor(0)[1]
  local func_name = detect.detect_any_func(bufnr, row)

  if not func_name then
    notify.warn("gotests: could not detect function at cursor")
    return
  end

  M.run(bufnr, { funcs = { func_name } })
end

---Generate for whole file
function M.run_for_package()
  local bufnr = vim.api.nvim_get_current_buf()
  M.run(bufnr, { all = true })
end

return M
