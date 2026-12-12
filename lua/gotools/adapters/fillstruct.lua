-- lua/gotools/adapters/fillstruct.lua
-- Fill a struct literal with zero values (gopls, falling back to the CLI).
local M = {}

function M.run()
  require("gotools.adapters.fill").run("fillstruct")
end

return M
