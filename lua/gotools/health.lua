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
  local tools = require("gotools.tools")
  for _, name in ipairs(names) do
    local t = cfg.tools[name]
    if tools.available(t.bin) then
      h.ok(("%s: %s"):format(name, vim.fn.exepath(t.bin)))
    elseif tools.on_demand[name] then
      h.info(("%s: not installed (optional, offered when a command needs it)"):format(name))
    else
      h.warn(("%s: `%s` not found in PATH"):format(name, t.bin), { tools.install_cmd(t), "or run :GotoolsInstall" })
    end
  end

  h.start("gotools: testing (neotest)")
  local testing = require("gotools.testing")
  local missing = testing.missing_plugins()
  if #missing == 0 then
    h.ok("neotest and neotest-golang are installed")
  else
    h.warn("missing plugins: " .. table.concat(missing, ", "), { "See the installation section of the gotools README" })
  end
  if testing.has_go_parser() then
    h.ok("Go treesitter parser found")
  else
    h.warn("Go treesitter parser missing or too old for neotest-golang", { ":TSInstall! go (nvim-treesitter, `main` branch)" })
  end
end

return M
