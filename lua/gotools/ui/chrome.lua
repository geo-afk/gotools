-- lua/gotools/ui/chrome.lua
-- What goes in a panel's border: its title and its key hints. Pure functions.
local glyphs = require("gotools.ui.glyphs")
local M = {}

local function width(chunks)
	local n = 0
	for _, c in ipairs(chunks) do
		n = n + vim.api.nvim_strwidth(c[1])
	end
	return n
end
M.width = width

---Cut chunks to `max` cells. Neovim cuts from the left, which loses the start.
---@param chunks table[]
---@param max integer
---@return table[]
function M.fit(chunks, max)
	if width(chunks) <= max then
		return chunks
	end
	local out, room = {}, max - 1
	for _, c in ipairs(chunks) do
		local kept = ""
		for _, char in ipairs(vim.fn.split(c[1], "\\zs")) do
			local cells = vim.api.nvim_strwidth(char)
			if cells > room then
				room = 0
				break
			end
			kept, room = kept .. char, room - cells
		end
		if kept ~= "" then
			out[#out + 1] = { kept, c[2] }
		end
		if room <= 0 then
			break
		end
	end
	out[#out + 1] = { glyphs.get("ellipsis"), "GotoolsDim" }
	return out
end

---` name · detail · detail `: the name stands out, what qualifies it doesn't.
---A part may be a string or a { text, hl } chunk; empty parts are skipped.
---@param parts string|(string|table)[]
---@param max integer
---@return table[]
function M.title(parts, max)
	local chunks = { { " " } }
	for _, part in ipairs(type(parts) == "table" and parts or { parts }) do
		local text, hl = part, nil
		if type(part) == "table" then
			text, hl = part[1], part[2]
		end
		if text and text ~= "" then
			if #chunks > 1 then
				chunks[#chunks + 1] = { " " .. glyphs.get("dot") .. " ", "GotoolsFaint" }
			end
			chunks[#chunks + 1] = { text, hl or (#chunks == 1 and "GotoolsTitle" or "GotoolsDim") }
		end
	end
	chunks[#chunks + 1] = { " " }
	return M.fit(chunks, max)
end

---Key hints for the footer. When they don't all fit, hints before the last
---one (how to leave) are dropped and an ellipsis says so.
---@param hints { [1]: string, [2]: string }[] key, description
---@param max integer
---@return table[]
function M.hints(hints, max)
	local function render(count)
		local chunks = { { " " } }
		local function add(hint)
			if #chunks > 1 then
				chunks[#chunks + 1] = { " " .. glyphs.get("dot") .. " ", "GotoolsFaint" }
			end
			chunks[#chunks + 1] = { hint[1], "GotoolsKey" }
			chunks[#chunks + 1] = { hint[2] and " " .. hint[2] or "", "GotoolsDim" }
		end
		for i = 1, count do
			add(hints[i])
		end
		if count < #hints - 1 then
			add({ glyphs.get("ellipsis") })
		end
		if #hints > 0 then
			add(hints[#hints])
		end
		chunks[#chunks + 1] = { " " }
		return chunks
	end
	for count = #hints - 1, 0, -1 do
		local chunks = render(count)
		if width(chunks) <= max then
			return chunks
		end
	end
	return M.fit(render(0), max)
end

return M
