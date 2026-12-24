-- lua/gotools/init.lua
local M = {}

M.config = {
	tools = {
		gotests = { bin = "gotests", install = "go install github.com/cweill/gotests/gotests@latest" },
		gomodifytags = { bin = "gomodifytags", install = "go install github.com/fatih/gomodifytags@latest" },
		iferr = { bin = "iferr", install = "go install github.com/koron/iferr@latest" },
		gopls = { bin = "gopls", install = "go install golang.org/x/tools/gopls@latest" },
		goimports = { bin = "goimports", install = "go install golang.org/x/tools/cmd/goimports@latest" },
		dlv = { bin = "dlv", install = "go install github.com/go-delve/delve/cmd/dlv@latest" },
		gotestsum = { bin = "gotestsum", install = "go install gotest.tools/gotestsum@latest" },
		fillstruct = {
			bin = "fillstruct",
			install = "go install github.com/davidrjenni/reftools/cmd/fillstruct@latest",
		},
		fillswitch = {
			bin = "fillswitch",
			install = "go install github.com/davidrjenni/reftools/cmd/fillswitch@latest",
		},
		govulncheck = { bin = "govulncheck", install = "go install golang.org/x/vuln/cmd/govulncheck@latest" },
	},
	ui = {
		border = "rounded",
		blend = 0,
		icons = "auto", -- "nerd"|"unicode"|"ascii"; auto: nerd if vim.g.have_nerd_font
		width_ratio = 0.6,
		height_ratio = 0.6,
	},
	gotests = {
		template_dir = nil,
		named_return = false,
		parallel = false,
		subtests = true,
	},
	testing = {
		runner = "gotestsum", -- or "go"
		go_test_args = { "-v", "-count=1" },
		race = false, -- run with the race detector (needs a C compiler)
		tags = {}, -- build tags for running and debugging tests
		on_load = nil, -- fun("neotest"|"dap"): load those plugins if you do so lazily
		summary = true, -- open the neotest summary for :GoTest and :GoTestAll
		adapter = {}, -- more neotest-golang options
		neotest = {}, -- neotest.setup() options, unused if you set up neotest yourself
	},
	gomodifytags = {
		transform = "snakecase",
		skip_unexported = false,
	},
	terminal = {
		direction = "float",
		persist = true,
	},
	-- Missing tools on the first Go buffer: "ask" to install, "notify", or false.
	-- Commands always ask when a tool they need is missing.
	check_on_start = "ask",
}

local detected = false
local function detect_once()
	if detected then
		return
	end
	detected = true
	local function check()
		vim.schedule(require("gotools.tools").startup_check)
	end
	if vim.v.vim_did_enter == 1 then
		check()
	else
		vim.api.nvim_create_autocmd("VimEnter", { once = true, callback = check })
	end
end

function M.setup(opts)
	M.config = vim.tbl_deep_extend("force", M.config, opts or {})

	-- Bootstrap submodules
	require("gotools.state").init(M.config)
	require("gotools.ui.highlights").setup()
	require("gotools.commands").setup()

	-- Lazy tool detection on first Go buffer
	local group = vim.api.nvim_create_augroup("GotoolsDetect", { clear = true })
	if vim.bo.filetype == "go" then
		-- Loaded lazily from a Go buffer (e.g. lazy.nvim `ft = "go"`): the
		-- FileType event already fired, so check now.
		vim.schedule(detect_once)
		return
	end
	vim.api.nvim_create_autocmd("FileType", {
		group = group,
		pattern = "go",
		once = true,
		callback = function()
			detect_once()
		end,
	})
end

-- Public API passthrough
function M.run(tool, ...)
	return require("gotools.adapters." .. tool).run(...)
end

return M
