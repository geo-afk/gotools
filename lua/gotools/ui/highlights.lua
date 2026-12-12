-- lua/gotools/ui/highlights.lua
-- Every group links to a standard highlight group so the UI follows the
-- active colorscheme, and is defined with `default = true` so users (or
-- colorschemes) can override any Gotools* group.
local M = {}

local groups = {
  GotoolsTitle         = { link = "Title" },
  GotoolsBorder        = { link = "FloatBorder" },
  GotoolsHeader        = { link = "Function" },
  GotoolsSubHeader     = { link = "Type" },
  GotoolsOk            = { link = "DiagnosticOk" },
  GotoolsWarn          = { link = "DiagnosticWarn" },
  GotoolsError         = { link = "DiagnosticError" },
  GotoolsInfo          = { link = "DiagnosticInfo" },
  GotoolsDim           = { link = "Comment" },
  GotoolsSelected      = { link = "CursorLine" },
  GotoolsTestPass      = { link = "DiagnosticOk" },
  GotoolsTestFail      = { link = "DiagnosticError" },
  GotoolsTestSkip      = { link = "DiagnosticWarn" },
  GotoolsTestRun       = { link = "DiagnosticInfo" },
  GotoolsVulnCritical  = { link = "ErrorMsg" },
  GotoolsVulnHigh      = { link = "DiagnosticError" },
  GotoolsVulnMedium    = { link = "DiagnosticWarn" },
  GotoolsVulnLow       = { link = "DiagnosticHint" },
  GotoolsDiffAdd       = { link = "DiffAdd" },
  GotoolsDiffDel       = { link = "DiffDelete" },
  GotoolsDiffChange    = { link = "DiffChange" },
  GotoolsStatusOk      = { link = "DiagnosticOk" },
  GotoolsStatusMissing = { link = "DiagnosticError" },
  GotoolsKey           = { link = "Special" },
  GotoolsValue         = { link = "String" },
  GotoolsPrefix        = { link = "Identifier" },
  GotoolsSpinner       = { link = "DiagnosticInfo" },
}

local function apply()
  for name, opts in pairs(groups) do
    vim.api.nvim_set_hl(0, name, vim.tbl_extend("force", opts, { default = true }))
  end
end

function M.setup()
  apply()
  -- `:colorscheme` runs `:hi clear`, which drops our default links.
  vim.api.nvim_create_autocmd("ColorScheme", {
    group    = vim.api.nvim_create_augroup("GotoolsHL", { clear = true }),
    callback = apply,
  })
end

return M
