-- lua/gotools/ui/highlights.lua
-- Every group follows the active colorscheme, and is defined with
-- `default = true` so users (or colorschemes) can override any Gotools* group.
local M = {}

local links = {
  GotoolsBorder        = "FloatBorder",
  GotoolsHeader        = "Function",
  GotoolsSubHeader     = "Type",
  GotoolsOk            = "DiagnosticOk",
  GotoolsWarn          = "DiagnosticWarn",
  GotoolsError         = "DiagnosticError",
  GotoolsInfo          = "DiagnosticInfo",
  GotoolsDim           = "Comment",
  GotoolsFaint         = "NonText",
  GotoolsVulnHigh      = "DiagnosticError",
  GotoolsVulnMedium    = "DiagnosticWarn",
  GotoolsVulnLow       = "DiagnosticHint",
  GotoolsCovered       = "DiagnosticOk",
  GotoolsUncovered     = "DiagnosticError",
  GotoolsPartial       = "DiagnosticWarn",
  GotoolsValue         = "String",
  GotoolsSpinner       = "DiagnosticInfo",
}

local function color(group, attr)
  return vim.api.nvim_get_hl(0, { name = group, link = false })[attr]
end

local function apply()
  local function set(name, def)
    def.default = true
    vim.api.nvim_set_hl(0, name, def)
  end
  for name, target in pairs(links) do
    set(name, { link = target })
  end

  local accent = color("Function", "fg") or color("Title", "fg")
  local normal = color("Normal", "bg")
  set("GotoolsTitle", { fg = accent, bold = true })
  set("GotoolsKey", { fg = color("Keyword", "fg") or accent, bold = true })
  if accent and normal then
    set("GotoolsActive", { fg = normal, bg = accent, bold = true })
  else
    set("GotoolsActive", { reverse = true, bold = true })
  end

  -- CursorLine is made for the editor's background; on a float it is often the
  -- float's own colour, and the selected row can't be seen.
  local float = color("NormalFloat", "bg") or normal
  local selected = color("CursorLine", "bg")
  if not selected or selected == float then
    selected = color("Visual", "bg")
  end
  set("GotoolsSelected", selected and { bg = selected, bold = true } or { link = "Visual" })
end

function M.setup()
  apply()
  -- `:colorscheme` runs `:hi clear`, which drops our definitions.
  vim.api.nvim_create_autocmd("ColorScheme", {
    group    = vim.api.nvim_create_augroup("GotoolsHL", { clear = true }),
    callback = apply,
  })
end

return M
