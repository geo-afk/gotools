-- lua/gotools/health.lua
-- :checkhealth gotools
local M = {}

function M.check()
  local h = vim.health
  h.start("gotools: core")

  if vim.fn.has("nvim-0.12") == 1 then
    h.ok("Neovim " .. tostring(vim.version()))
  else
    h.error("Neovim 0.12+ is required")
  end

  if vim.fn.executable("go") == 1 then
    local res = vim.system({ "go", "version" }, { text = true }):wait(5000)
    h.ok(vim.trim(res.stdout or "go found"))
  else
    h.error("`go` not found in PATH", { "Install Go from https://go.dev/dl/" })
  end

  local gopls = #vim.lsp.get_clients({ name = "gopls" }) > 0
  if gopls then
    h.ok("gopls is attached (used for :GoFillStruct, :GoFillSwitch, :GoImports)")
  elseif vim.fn.executable("gopls") == 1 then
    h.info("gopls is installed but not attached to any buffer right now")
  else
    h.warn("gopls not found; fill/imports fall back to the standalone CLIs",
      { "go install golang.org/x/tools/gopls@latest" })
  end

  h.start("gotools: external tools")
  local cfg = require("gotools.state").get("config") or require("gotools").config
  local names = vim.tbl_keys(cfg.tools or {})
  table.sort(names)
  local optional = { fillstruct = "gopls", fillswitch = "gopls" }
  for _, name in ipairs(names) do
    local t = cfg.tools[name]
    local path = vim.fn.exepath(t.bin)
    if path ~= "" then
      h.ok(("%s: %s"):format(name, path))
    elseif optional[name] then
      h.info(("%s: not installed (optional — %s is used instead)"):format(name, optional[name]))
    else
      h.warn(("%s: `%s` not found in PATH"):format(name, t.bin), { t.install, "or run :GotoolsInstall" })
    end
  end
end

return M
