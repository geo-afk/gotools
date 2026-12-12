-- lua/gotools/utils/buf.lua
-- Buffer helpers shared by the adapters: byte offsets, overlay archives for
-- tools that support `-modified`, and minimal (diff-based) buffer updates that
-- keep the cursor, marks and undo history intact.
local M = {}

---Full buffer text exactly as Go tools would see it on disk.
---@param bufnr integer
---@return string
function M.text(bufnr)
	local text = table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")
	if vim.bo[bufnr].eol or vim.bo[bufnr].fixeol then
		text = text .. "\n"
	end
	return text
end

---0-based byte offset of a (1-based row, 0-based byte col) position.
---Uses "\n" line endings, matching `M.text`.
---@param bufnr integer
---@param row integer 1-based
---@param col integer 0-based byte column
---@return integer
function M.byte_offset(bufnr, row, col)
	local offset = 0
	for _, l in ipairs(vim.api.nvim_buf_get_lines(bufnr, 0, row - 1, false)) do
		offset = offset + #l + 1
	end
	return offset + col
end

---Convert a 0-based byte offset into a 0-based { row, col } position.
---@param lines string[]
---@param offset integer
---@return integer row, integer col
function M.offset_to_pos(lines, offset)
	local pos = 0
	for i, l in ipairs(lines) do
		local next_pos = pos + #l + 1
		if offset < next_pos then
			return i - 1, offset - pos
		end
		pos = next_pos
	end
	return #lines - 1, #(lines[#lines] or "")
end

---Overlay archive for `-modified` (golang.org/x/tools/go/buildutil format),
---so tools operate on the unsaved buffer instead of the file on disk.
---@param file string
---@param text string
---@return string
function M.archive(file, text)
	return ("%s\n%d\n%s"):format(file, #text, text)
end

local diff_fn = (vim.text and vim.text.diff) or vim.diff

---Replace the buffer contents with `new_lines`, touching only the hunks that
---actually changed. Cursor, marks, folds and extmarks outside the changed
---regions are preserved, and the whole change is a single undo step.
---@param bufnr integer
---@param new_lines string[]
---@return boolean changed
function M.apply_lines(bufnr, new_lines)
	local old_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
	local a = table.concat(old_lines, "\n") .. "\n"
	local b = table.concat(new_lines, "\n") .. "\n"
	if a == b then
		return false
	end
	local hunks = diff_fn(a, b, { result_type = "indices", algorithm = "histogram" })
	---@cast hunks integer[][]
	for i = #hunks, 1, -1 do
		local sa, ca, sb, cb = unpack(hunks[i])
		local repl = vim.list_slice(new_lines, sb, sb + cb - 1)
		if ca == 0 then
			vim.api.nvim_buf_set_lines(bufnr, sa, sa, false, repl)
		else
			vim.api.nvim_buf_set_lines(bufnr, sa - 1, sa - 1 + ca, false, repl)
		end
	end
	return true
end

---Snapshot a buffer's change tick so async results can detect that the user
---edited the buffer while a tool was running.
---@param bufnr integer
---@return fun(): boolean still_valid
function M.guard(bufnr)
	local tick = vim.api.nvim_buf_get_changedtick(bufnr)
	return function()
		return vim.api.nvim_buf_is_valid(bufnr) and vim.api.nvim_buf_get_changedtick(bufnr) == tick
	end
end

local IS_WIN = vim.fn.has("win32") == 1

---Is the buffer a named .go file? Returns its path in native form: Go tools
---clean `-file` to backslashes on Windows but look up `-modified` archive
---entries verbatim, so both must use the same (native) spelling.
---@param bufnr integer
---@return string|nil file
function M.go_file(bufnr)
	local file = vim.api.nvim_buf_get_name(bufnr)
	if file == "" or not file:match("%.go$") then
		return nil
	end
	if IS_WIN then
		file = file:gsub("/", "\\")
	end
	return file
end

return M
