-- lua/gotools/adapters/govulncheck.lua
-- Runs `govulncheck -format json` and shows findings grouped the way
-- govulncheck itself classifies them:
--   called   – your code reaches the vulnerable symbol (actionable)
--   imported – a vulnerable package is imported, symbol not called
--   required – a vulnerable module is required, package not imported
local job     = require("gotools.async.job")
local detect  = require("gotools.utils.detect")
local tools   = require("gotools.tools")
local glyphs  = require("gotools.ui.glyphs")
local quickfix = require("gotools.ui.quickfix")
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
  called   = { name = "Called", about = "your code reaches a vulnerable symbol", hl = "GotoolsVulnHigh", icon = "full" },
  imported = { name = "Imported", about = "vulnerable package imported, symbol not called", hl = "GotoolsVulnMedium", icon = "half" },
  required = { name = "Required", about = "vulnerable module required, package not imported", hl = "GotoolsVulnLow", icon = "empty" },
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
  local sid = spinner.start("govulncheck " .. pkg)

  job.run({
    cmd     = { bin, "-format", "json", pkg },
    cwd     = cwd,
    on_exit = function(code, stdout, stderr)
      spinner.stop(sid)
      local objs = M.decode_stream(vim.split(stdout, "\n", { plain = true }))
      -- Any failure: a partial stream must not pass for "no vulnerabilities".
      if code ~= 0 then
        notify.error("govulncheck: " .. vim.trim(stderr ~= "" and stderr or stdout))
        return
      end
      local vulns = M.build_report(objs)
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

---Path of a trace position on disk, or nil. Positions in your module are
---relative to its root; those in dependencies are relative to *their* module,
---whose directory govulncheck doesn't tell.
local function local_file(pos, cwd)
  if not (pos and pos.filename) then return nil end
  local name = pos.filename
  if not name:match("^%a:[\\/]") and not name:match("^/") then
    name = vim.fs.joinpath(cwd, name)
  end
  return vim.fn.filereadable(name) == 1 and vim.fs.normalize(name) or nil
end

local function versioned(v)
  return v.module .. (v.version ~= "" and ("@" .. v.version) or "")
end

---@param close_list fun() closes the list the details were opened from
local function show_details(v, cwd, close_list)
  local b = win.builder()
  local info = LEVEL_INFO[v.level]
  local url = "https://pkg.go.dev/vuln/" .. v.id
  b:add("")
  if v.summary ~= "" then
    b:add({ { "  " .. v.summary, "GotoolsHeader" } })
    b:add("")
  end
  local function field(name, value, hl, meta)
    b:add({ { ("  %-10s"):format(name), "GotoolsDim" }, { value, hl } }, meta)
  end
  field("Status", info.name .. ": " .. info.about, info.hl)
  field("Module", versioned(v), "GotoolsValue")
  field("Fixed in", v.fixed or "no fix available", v.fixed and "GotoolsOk" or "GotoolsError")
  if #v.aliases > 0 then field("Aliases", table.concat(v.aliases, ", ")) end
  field("More", url, "Underlined", { url = url })

  if #v.traces > 0 then
    b:add("")
    b:add({ { "  Call paths", "GotoolsSubHeader" } })
    for n, trace in ipairs(v.traces) do
      if n > 1 then b:add("") end
      -- trace[1] is the vulnerable symbol, the last frame is your entry point.
      for i = #trace, 1, -1 do
        local fr = trace[i]
        local depth = #trace - i
        local name = fr.package or fr.module or "?"
        if fr["function"] then
          name = name .. "." .. (fr.receiver and (fr.receiver .. ".") or "") .. fr["function"]
        end
        local pos = fr.position
        local file = local_file(pos, cwd)
        b:add({
          { "  " .. ("  "):rep(depth) },
          { depth > 0 and glyphs.get("corner") .. " " or "", "GotoolsFaint" },
          { name, i == 1 and info.hl or nil },
          { pos and pos.filename and ("  %s:%d"):format(pos.filename, pos.line or 0) or "",
            file and "Underlined" or "GotoolsDim" },
        }, file and { file = file, line = pos.line, col = pos.column } or nil)
      end
    end
  end
  if v.details ~= "" then
    b:add("")
    b:add({ { "  Details", "GotoolsSubHeader" } })
    for _, l in ipairs(vim.split(vim.trim(v.details), "\n")) do b:add("  " .. l) end
  end

  local d_buf = win.scratch_buf("gotools_vuln_detail", false)
  win.set_lines(d_buf, b.lines, b.hls)
  local d_win
  d_win = win.open_float(d_buf, {
    title   = { v.id, { info.name:lower(), info.hl } },
    h_ratio = 0.6,
    w_ratio = 0.65,
    zindex  = 60,
    keys    = {
      { "<CR>", function()
        local m = b.meta[vim.api.nvim_win_get_cursor(d_win)[1]]
        if not m then return end
        if m.url then
          vim.ui.open(m.url)
          return
        end
        -- Both floats have to go, or the file would open inside the list.
        win.close(d_win)
        close_list()
        vim.cmd("edit " .. vim.fn.fnameescape(m.file))
        pcall(vim.api.nvim_win_set_cursor, 0, { m.line or 1, math.max((m.col or 1) - 1, 0) })
      end, "jump / open link" },
    },
  })
end

function M._show_panel(vulns, pkg, cwd)
  local buf = win.scratch_buf("gotools_vulns", false)
  local b = win.builder()
  local grouped = { called = {}, imported = {}, required = {} }
  for _, v in ipairs(vulns) do table.insert(grouped[v.level], v) end

  b:add("")
  if #vulns == 0 then
    b:add({ { "  " .. glyphs.get("ok"), "GotoolsOk" }, { "  No known vulnerabilities" } })
  end
  local title = { "govulncheck", pkg }
  for _, level in ipairs(LEVELS) do
    local group, info = grouped[level], LEVEL_INFO[level]
    if #group > 0 then
      table.insert(title, { ("%d %s"):format(#group, level), info.hl })
      if #b.lines > 1 then b:add("") end
      b:add({ { "  " .. glyphs.get(info.icon) .. "  " .. info.name, info.hl }, { "  " .. info.about, "GotoolsDim" } })
      for _, v in ipairs(group) do
        b:add({
          { "     " }, { ("%-14s"):format(v.id), "GotoolsHeader" },
          { "  " }, { versioned(v), "GotoolsValue" },
          { "  " .. glyphs.get("arrow") .. " ", "GotoolsFaint" },
          { v.fixed or "no fix", v.fixed and "GotoolsOk" or "GotoolsError" },
        }, v)
        if v.summary ~= "" then
          b:add({ { "     " .. v.summary, "GotoolsDim" } }, v)
        end
      end
    end
  end
  win.set_lines(buf, b.lines, b.hls)

  local panel_win
  local function close() win.close(panel_win) end

  local function to_quickfix()
    local items = {}
    for _, v in ipairs(vulns) do
      for _, tr in ipairs(v.traces) do
        -- The call site in your code: the last frame with a position.
        for i = #tr, 1, -1 do
          local pos = tr[i].position
          local file = local_file(pos, cwd)
          if file then
            table.insert(items, { filename = file, lnum = pos.line, col = pos.column, type = "W",
              text = ("%s: %s (fixed in %s)"):format(v.id, v.summary, v.fixed or "n/a") })
            break
          end
        end
      end
    end
    if #items == 0 then
      notify.info("govulncheck: no call sites to list")
      return
    end
    close()
    quickfix.open("govulncheck " .. pkg, items)
  end

  local keys = { { "r", function() close(); M.run(pkg) end, "rescan" } }
  if #vulns > 0 then
    table.insert(keys, 1, { "<CR>", function()
      local v = b.meta[vim.api.nvim_win_get_cursor(panel_win)[1]]
      if v then show_details(v, cwd, close) end
    end, "details" })
    table.insert(keys, 2, { "Q", to_quickfix, "quickfix" })
  end
  panel_win = win.open_float(buf, { title = title, fit = true, keys = keys })
  win.navigate(panel_win, buf, function() return b.meta end)
end

return M
