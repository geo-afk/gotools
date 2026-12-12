-- lua/gotools/adapters/fillswitch.lua
-- Fill a switch with all cases (gopls, falling back to the CLI).
local M = {}

function M.run()
  require("gotools.adapters.fill").run("fillswitch")
end

return M
