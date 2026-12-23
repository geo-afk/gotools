-- lua/gotools/adapters/govulncheck.lua
-- Runs `govulncheck -format json` and shows findings grouped the way
-- govulncheck itself classifies them:
--   called   – your code reaches the vulnerable symbol (actionable)
--   imported – a vulnerable package is imported, symbol not called
--   required – a vulnerable module is required, package not imported
local job     = require("gotools.async.job")
local detect  = require("gotools.utils.detect")
local tools   = require("gotools.tools")
local win     = require("gotools.ui.window")
local spinner = require("gotools.ui.spinner")
local notify  = require("gotools.ui.notify")
local state   = require("gotools.state")
local M = {}

---Decode govulncheck's stream of JSON objects. It pretty-prints each object
---across many lines (top-level braces at column 0), so decode per object,
---not per line. Single-line (compact) objects are handled too.
---@param lines string[]
---@return table[]
function M.decode_stream(lines)
  local objs, acc = {}, nil
  local function push(str)
    local ok, obj = pcall(vim.json.decode, str)
    if ok and type(obj) == "table" then table.insert(objs, obj) end
  end
  for _, line in ipairs(lines) do
    if acc then
      table.insert(acc, line)
      if line == "}" then
        push(table.concat(acc, "\n"))
        acc = nil
      end
    elseif line == "{" then
      acc = { line }
    elseif line:match("^%s*{.*}%s*$") then
      push(line)
    end
  end
  return objs
end

local LEVELS = { "called", "imported", "required" }
local LEVEL_INFO = {
  called   = { title = "Called — your code reaches a vulnerable symbol", hl = "GotoolsVulnHigh", icon = "●" },
  imported = { title = "Imported — vulnerable package imported, symbol not called", hl = "GotoolsVulnMedium", icon = "◐" },
  required = { title = "Required — vulnerable module required, package not imported", hl = "GotoolsVulnLow", icon = "○" },
}

---Fold findings into one entry per OSV id at its most specific level.
---@param objs table[]
---@return table[] vulns sorted by level, then id
function M.build_report(objs)
  local osvs, by_id = {}, {}
  for _, o in ipairs(objs) do
    if o.osv then osvs[o.osv.id] = o.osv end
  end
  for _, o in ipairs(objs) do
    local f = o.finding
    if f and f.osv then
      local frame = (f.trace or {})[1] or {}
      local level = frame["function"] and "called" or frame.package and "imported" or "required"
      local v = by_id[f.osv]
      if not v then
        local osv = osvs[f.osv] or {}
        v = {
          id       = f.osv,
          level    = level,
          summary  = osv.summary or "",
          details  = osv.details or "",
          aliases  = osv.aliases or {},
          module   = frame.module or "?",
          version  = frame.version or "",
          fixed    = f.fixed_version,
          traces   = {},
        }
        by_id[f.osv] = v
      end
      local rank = { called = 1, imported = 2, required = 3 }
      if rank[level] < rank[v.level] then v.level = level end
      if level == "called" then table.insert(v.traces, f.trace) end
    end
  end
  local list = vim.tbl_values(by_id)
  local rank = { called = 1, imported = 2, required = 3 }
  table.sort(list, function(a, b)
    if a.level ~= b.level then return rank[a.level] < rank[b.level] end
    return a.id < b.id
  end)
  return list
end

---@param pkg string
local function scan(pkg)
  local bin = state.get("config").tools.govulncheck.bin
  local cwd = detect.find_module_root(vim.api.nvim_buf_get_name(0)) or vim.uv.cwd()
  local sid = spinner.start("govulncheck: scanning " .. pkg .. "…")

  job.run({
    cmd     = { bin, "-format", "json", pkg },
    cwd     = cwd,
    on_exit = function(code, stdout, stderr)
      local objs = M.decode_stream(vim.split(stdout, "\n", { plain = true }))
      if code ~= 0 and #objs == 0 then
        spinner.stop(sid)
        notify.error("govulncheck: " .. vim.trim(stderr ~= "" and stderr or stdout))
        return
      end
      local vulns = M.build_report(objs)
      local called = #vim.tbl_filter(function(v) return v.level == "called" end, vulns)
      spinner.stop(sid, called > 0 and ("govulncheck: %d vulnerabilities affect your code"):format(called)
        or "govulncheck: no called vulnerabilities ✓")
      state.set("vuln_cache", vulns)
      M._show_panel(vulns, pkg, cwd)
    end,
  })
end

---Run govulncheck and show results panel
---@param pkg? string  default "./..."
function M.run(pkg)
  tools.ensure({ "go", "govulncheck" }, function() scan(pkg or "./...") end)
end

local function trace_lines(trace, cwd)
  local out = {}
  -- trace[1] is the vulnerable symbol, the last frame is your entry point.
  for i = #trace, 1, -1 do
    local fr = trace[i]
    local name = (fr.package or fr.module or "?")
    if fr["function"] then
      name = name .. "." .. (fr.receiver and (fr.receiver .. ".") or "") .. fr["function"]
    end
    local pos = fr.position
    local loc = pos and pos.filename and ("%s:%d:%d"):format(pos.filename, pos.line or 0, pos.column or 0)
    table.insert(out, { text = name, loc = loc, pos = pos, cwd = cwd })
  end
  return out
end

local function show_details(v, cwd)
  local b = win.builder()
  local info = LEVEL_INFO[v.level]
  b:add({ { "  " }, { v.id, info.hl }, { #v.aliases > 0 and ("  (" .. table.concat(v.aliases, ", ") .. ")") or "", "GotoolsDim" } })
  b:add("")
  if v.summary ~= "" then b:add({ { "  " .. v.summary, "GotoolsHeader" } }) end
  b:add("")
  b:add({ { "  Module:   " }, { v.module .. (v.version ~= "" and ("@" .. v.version) or ""), "GotoolsValue" } })
  b:add({ { "  Fixed in: " }, { v.fixed or "no fix available", v.fixed and "GotoolsOk" or "GotoolsError" } })
  b:add({ { "  Status:   " }, { info.title, info.hl } })
  b:add({ { "  More:     " }, { "https://pkg.go.dev/vuln/" .. v.id, "Underlined" } }, { url = "https://pkg.go.dev/vuln/" .. v.id })
  if v.details ~= "" then
    b:add("")
    for _, l in ipairs(vim.split(v.details, "\n")) do b:add("  " .. l) end
  end
  if #v.traces > 0 then
    b:add("")
    b:add({ { "  Call paths (<CR> on a location to jump):", "GotoolsSubHeader" } })
    for _, tr in ipairs(v.traces) do
      for depth, fr in ipairs(trace_lines(tr, cwd)) do
        b:add({
          { "    " .. string.rep("  ", depth - 1) .. (depth > 1 and "→ " or "") },
          { fr.text },
          { fr.loc and ("  " .. fr.loc) or "", "GotoolsDim" },
        }, fr.pos and fr.pos.filename and fr or nil)
      end
      b:add("")
    end
  end

  local d_buf = win.scratch_buf("gotools_vuln_detail", false)
  win.set_lines(d_buf, b.lines, b.hls)
  local d_win = win.open_float(d_buf, {
    title   = " " .. v.id .. " ",
    footer  = " <CR> jump / open link · q close ",
    h_ratio = 0.6,
    w_ratio = 0.65,
    zindex  = 60,
  })

  local function close() win.close(d_win) end
  win.buf_map(d_buf, {
    ["q"]     = close,
    ["<Esc>"] = close,
    ["<CR>"]  = function()
      local m = b.meta[vim.api.nvim_win_get_cursor(d_win)[1]]
      if not m then return end
      if m.url then
        vim.ui.open(m.url)
        return
      end
      local fname = m.pos.filename
      if not fname:match("^%a:[\\/]") and not fname:match("^/") then
        fname = vim.fs.joinpath(m.cwd, fname)
      end
      close()
      vim.cmd("edit " .. vim.fn.fnameescape(fname))
      pcall(vim.api.nvim_win_set_cursor, 0, { m.pos.line or 1, math.max((m.pos.column or 1) - 1, 0) })
    end,
  })
end

function M._show_panel(vulns, pkg, cwd)
  local buf = win.scratch_buf("gotools_vulns", false)
  local b = win.builder()

  if #vulns == 0 then
    b:add("")
    b:add({ { "  ✓  No known vulnerabilities in " .. pkg, "GotoolsOk" } })
  else
    local grouped = { called = {}, imported = {}, required = {} }
    for _, v in ipairs(vulns) do table.insert(grouped[v.level], v) end
    for _, level in ipairs(LEVELS) do
      local group = grouped[level]
      if #group > 0 then
        local info = LEVEL_INFO[level]
        b:add("")
        b:add({ { "  " .. info.icon .. "  " .. info.title .. " (" .. #group .. ")", info.hl } })
        for _, v in ipairs(group) do
          b:add({
            { "    " }, { ("%-16s"):format(v.id), info.hl },
            { "  " }, { v.module .. (v.version ~= "" and ("@" .. v.version) or ""), "GotoolsValue" },
            { v.fixed and ("  → " .. v.fixed) or "  (no fix)", v.fixed and "GotoolsOk" or "GotoolsError" },
          }, v)
          if v.summary ~= "" then
            b:add({ { "      " .. v.summary, "GotoolsDim" } }, v)
          end
        end
      end
    end
  end

  win.set_lines(buf, b.lines, b.hls)
  local panel_win = win.open_float(buf, {
    title   = " govulncheck — " .. pkg .. " ",
    footer  = " <CR> details · Q quickfix (called) · r rescan · q close ",
    w_ratio = 0.75,
    h_ratio = 0.75,
  })

  win.buf_map(buf, {
    ["q"]     = function() win.close(panel_win) end,
    ["<Esc>"] = function() win.close(panel_win) end,
    ["<CR>"]  = function()
      local v = b.meta[vim.api.nvim_win_get_cursor(panel_win)[1]]
      if v then show_details(v, cwd) end
    end,
    ["Q"]     = function()
      local qf = {}
      for _, v in ipairs(vulns) do
        for _, tr in ipairs(v.traces) do
          -- Report the call site in your code (last frame with a position).
          for i = #tr, 1, -1 do
            local pos = tr[i].position
            if pos and pos.filename then
              local fname = pos.filename
              if not fname:match("^%a:[\\/]") and not fname:match("^/") then
                fname = vim.fs.joinpath(cwd, fname)
              end
              table.insert(qf, { filename = fname, lnum = pos.line, col = pos.column, type = "W",
                text = ("%s: %s (fixed in %s)"):format(v.id, v.summary, v.fixed or "n/a") })
              break
            end
          end
        end
      end
      if #qf == 0 then
        notify.info("govulncheck: no call sites to list")
        return
      end
      vim.fn.setqflist({}, " ", { title = "govulncheck " .. pkg, items = qf })
      win.close(panel_win)
      vim.cmd("copen")
    end,
    ["r"]     = function() win.close(panel_win); M.run(pkg) end,
  })
end

return M
