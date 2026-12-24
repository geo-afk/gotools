-- lua/gotools/ui/glyphs.lua
-- Every icon the plugin draws, by name, with a fallback for fonts and
-- terminals that can't draw the richer version.
--
--   nerd     needs a patched font
--   unicode  needs a UTF-8 terminal
--   ascii    needs nothing
--
-- `ui.icons` picks the tier; "auto" uses nerd when vim.g.have_nerd_font is set.
local M = {}

local TIERS = { "nerd", "unicode", "ascii" }

-- A mark only names the tiers where its drawing differs.
local MARKS = {
	ok = { nerd = "\u{f058}", unicode = "✓", ascii = "v" },
	error = { nerd = "\u{f057}", unicode = "✗", ascii = "x" },
	warn = { nerd = "\u{f071}", unicode = "▲", ascii = "!" },
	info = { nerd = "\u{f05a}", unicode = "●", ascii = "i" },
	hint = { nerd = "\u{f0335}", unicode = "◆", ascii = "?" },
	running = { nerd = "\u{f04b}", unicode = "▸", ascii = ">" },
	pending = { nerd = "\u{f10c}", unicode = "○", ascii = "o" },
	add = { nerd = "\u{f0fe}", unicode = "+", ascii = "+" },
	remove = { nerd = "\u{f146}", unicode = "−", ascii = "-" },
	full = { unicode = "●", ascii = "*" },
	half = { unicode = "◐", ascii = "o" },
	empty = { unicode = "○", ascii = "." },
	arrow = { unicode = "→", ascii = ">" },
	dot = { unicode = "·", ascii = "." },
	ellipsis = { unicode = "…", ascii = "~" },
	edge = { unicode = "▎", ascii = "|" },
	corner = { unicode = "╰", ascii = "\\" },
	gauge_done = { unicode = "━", ascii = "=" },
	gauge_todo = { unicode = "┄", ascii = "-" },
}

local FRAMES = {
	unicode = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" },
	ascii = { "|", "/", "-", "\\" },
}

---@return "nerd"|"unicode"|"ascii"
function M.tier()
	local want = ((require("gotools.state").get("config") or {}).ui or {}).icons
	if vim.list_contains(TIERS, want) then
		return want
	end
	if vim.o.encoding ~= "utf-8" then
		return "ascii"
	end
	return (vim.g.have_nerd_font == true or vim.g.have_nerd_font == 1) and "nerd" or "unicode"
end

---@param name string
---@return string
function M.get(name)
	local mark = MARKS[name]
	local tier = M.tier()
	return tier == "nerd" and mark.nerd or tier ~= "ascii" and mark.unicode or mark.ascii
end

---@return string[]
function M.frames()
	return M.tier() == "ascii" and FRAMES.ascii or FRAMES.unicode
end

---A progress gauge as builder chunks.
---@param done integer
---@param total integer
---@param width integer cells
---@return table[]
function M.gauge(done, total, width)
	local filled = total > 0 and math.floor(done / total * width) or 0
	if done > 0 then
		filled = math.max(filled, 1)
	end
	return {
		{ M.get("gauge_done"):rep(filled), done == total and "GotoolsOk" or "GotoolsKey" },
		{ M.get("gauge_todo"):rep(width - filled), "GotoolsFaint" },
	}
end

return M
