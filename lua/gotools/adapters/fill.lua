-- lua/gotools/adapters/fill.lua
-- Shared implementation for fillstruct / fillswitch.
--
-- Preferred backend: gopls code actions (refactor.rewrite.fillStruct /
-- refactor.rewrite.fillSwitch) — maintained, module-aware, and they respect
-- the LSP position encoding.
-- Fallback: the reftools CLIs (`fillstruct` / `fillswitch`), which print a
-- JSON list of { start, end, code } byte-offset edits.
local job     = require("gotools.async.job")
local tools   = require("gotools.tools")
local bufutil = require("gotools.utils.buf")
local notify  = require("gotools.ui.notify")
local spinner = require("gotools.ui.spinner")
local M = {}

local KINDS = {
  fillstruct = "refactor.rewrite.fillStruct",
  fillswitch = "refactor.rewrite.fillSwitch",
}

---Request and apply the gopls code action. Calls `on_none` if gopls offered
---nothing at the cursor.
local function via_gopls(tool, bufnr, client, on_none)
  local win = vim.api.nvim_get_current_win()
  local params = vim.lsp.util.make_range_params(win, client.offset_encoding)
  params.context = { only = { KINDS[tool] }, diagnostics = {}, triggerKind = 1 }

  client:request("textDocument/codeAction", params, function(err, actions)
    if err then
      notify.error(tool .. " (gopls): " .. (err.message or vim.inspect(err)))
      return
    end
    actions = vim.tbl_filter(function(a)
      return a.kind == nil or vim.startswith(a.kind, KINDS[tool])
    end, actions or {})
    if #actions == 0 then
      on_none()
      return
    end

    local function apply(action)
      local function exec(a)
        if a.edit then
          vim.lsp.util.apply_workspace_edit(a.edit, client.offset_encoding)
        end
        local command = a.command
        if type(command) == "table" then
          client:exec_cmd(command, { bufnr = bufnr })
        end
      end
      if not action.edit and not action.command and client:supports_method("codeAction/resolve") then
        client:request("codeAction/resolve", action, function(rerr, resolved)
          if rerr then
            notify.error(tool .. " (gopls): " .. (rerr.message or "resolve failed"))
            return
          end
          exec(resolved)
        end, bufnr)
      else
        exec(action)
      end
    end

    if #actions == 1 then
      apply(actions[1])
    else
      vim.ui.select(actions, {
        prompt = tool .. ":",
        format_item = function(a) return a.title end,
      }, function(choice)
        if choice then apply(choice) end
      end)
    end
  end, bufnr)
end

---Run the reftools CLI against the (possibly unsaved) buffer.
local function via_cli(tool, bufnr, file)
  local cfg = require("gotools.state").get("config").tools[tool]
  local row, col = unpack(vim.api.nvim_win_get_cursor(0))
  local text   = bufutil.text(bufnr)
  local offset = bufutil.byte_offset(bufnr, row, col)
  local valid  = bufutil.guard(bufnr)
  local sid    = spinner.start(tool .. ": filling…")

  job.run({
    cmd   = { cfg.bin, "-modified", "-file", file, "-offset", tostring(offset) },
    cwd   = vim.fn.fnamemodify(file, ":h"),
    stdin = bufutil.archive(file, text),
    on_exit = function(code, stdout, stderr)
      spinner.stop(sid)
      if code ~= 0 then
        notify.error(tool .. ": " .. vim.trim(stderr ~= "" and stderr or stdout))
        return
      end
      local ok, edits = pcall(vim.json.decode, stdout)
      if not ok or type(edits) ~= "table" or #edits == 0 then
        notify.warn(tool .. ": nothing to fill at cursor")
        return
      end
      if not valid() then
        notify.warn(tool .. ": buffer changed while running, not applied")
        return
      end
      -- Apply from the end so earlier offsets stay valid.
      table.sort(edits, function(a, b) return a.start > b.start end)
      local lines = vim.split(text, "\n", { plain = true })
      for _, e in ipairs(edits) do
        local sr, sc = bufutil.offset_to_pos(lines, e.start)
        local er, ec = bufutil.offset_to_pos(lines, e["end"])
        vim.api.nvim_buf_set_text(bufnr, sr, sc, er, ec, vim.split(e.code, "\n", { plain = true }))
      end
      notify.info(tool .. ": done (u to undo)")
    end,
  })
end

---@param tool "fillstruct"|"fillswitch"
function M.run(tool)
  local bufnr = vim.api.nvim_get_current_buf()
  local file  = bufutil.go_file(bufnr)
  if not file then
    notify.error(tool .. ": not a Go file")
    return
  end

  local function cli()
    via_cli(tool, bufnr, file)
  end

  local client = vim.lsp.get_clients({ bufnr = bufnr, name = "gopls" })[1]
  if client then
    via_gopls(tool, bufnr, client, function()
      -- gopls is the better backend: if it has nothing to offer, use the CLI
      -- when it's there but don't ask to install it.
      if #tools.missing({ tool }) == 0 then
        cli()
      else
        notify.warn(tool .. ": nothing to fill at cursor")
      end
    end)
  else
    tools.ensure(tool, cli, { at_cursor = true })
  end
end

return M
