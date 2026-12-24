# nvim-gotools

A production-quality Golang tooling suite for Neovim 0.12+ that unifies the Go development ecosystem into a single, modern, async-first plugin.

## Features

| Tool           | Integration                                    |
| -------------- | ---------------------------------------------- |
| `gotests`      | Generate tests with preview/diff UI            |
| `neotest`      | Run, debug and watch tests (via neotest-golang and `gotestsum`) |
| `gomodifytags` | Interactive struct tag editor                  |
| `iferr`        | Smart `if err != nil` insertion                |
| `fillstruct`   | Fill struct literals with zero values          |
| `fillswitch`   | Fill switch statements with all cases          |
| `govulncheck`  | Vulnerability scanning panel                   |
| Go toolchain   | build, run, test, fmt, mod, doc, vet, generate |

## Requirements

- Neovim 0.12+
- Go toolchain (`go` in PATH)
- External CLIs are installed for you: when a command needs one that is missing,
  gotools asks and then runs its install command
- For testing: [neotest](https://github.com/nvim-neotest/neotest),
  [neotest-golang](https://github.com/fredrikaverpil/neotest-golang) and an
  up-to-date Go treesitter parser (`:TSInstall go` from the `main` branch of
  nvim-treesitter)
- For debugging tests: nvim-dap and nvim-dap-go
- Recommended: `gopls` attached to Go buffers (used for `:GoFillStruct`,
  `:GoFillSwitch` and `:GoImports`; the standalone CLIs are used as a fallback)

Run `:checkhealth gotools` to verify your setup.

## Installation

### lazy.nvim

```lua
{
  "https://github.com/geo-afk/gotools",
  ft = "go",
  dependencies = {
    "nvim-neotest/neotest",
    "nvim-neotest/nvim-nio",
    "nvim-lua/plenary.nvim",
    "fredrikaverpil/neotest-golang",
    { "nvim-treesitter/nvim-treesitter", branch = "main", build = ":TSUpdate go" },
    -- Only for :GoTestDebug
    -- "mfussenegger/nvim-dap", "leoluz/nvim-dap-go",
  },
  config = function()
    require("gotools").setup({
      -- all fields are optional
    })
  end,
}
```

## Configuration

```lua
require("gotools").setup({
  tools = {
    -- Override binary names or install commands per tool
    gotests = { bin = "gotests", install = "go install github.com/cweill/gotests/gotests@latest" },
  },
  ui = {
    border       = "rounded",   -- any nvim border style
    blend        = 0,           -- winblend 0-100
    icons        = "auto",      -- "nerd", "unicode" or "ascii"; auto uses nerd
                                -- icons when vim.g.have_nerd_font is set
    width_ratio  = 0.6,         -- default float size (panels may override)
    height_ratio = 0.6,
  },
  gotests = {
    template_dir = nil,   -- custom gotests template directory
    named_return = false,
    parallel     = false,
    subtests     = true,  -- false passes -nosubtests
  },
  gomodifytags = {
    transform       = "snakecase",  -- tag naming transform
    skip_unexported = false,
  },
  terminal = {
    direction = "float",   -- "float"|"split"|"vsplit"
    persist   = true,      -- reuse one terminal per command
  },
  testing = {
    runner       = "gotestsum",            -- or "go"
    go_test_args = { "-v", "-count=1" },   -- add "-race" if you have a C compiler
    summary      = true,   -- open the summary for :GoTest and :GoTestAll
    race         = false,  -- race detector (needs cgo and a C compiler)
    tags         = {},     -- build tags, for running and debugging
    on_load      = nil,    -- fun("neotest"|"dap"), see "Your own neotest setup"
    adapter      = {},     -- more neotest-golang options
    neotest      = {},     -- neotest.setup() options (icons, mappings, ...)
  },
  check_on_start = "ask",  -- missing tools on the first Go buffer: "ask" to
                           -- install them, "notify", or false
})
```

### Your own neotest setup

If you call `require("neotest").setup()` yourself, for example because you test
other languages too, take the Go adapter from gotools. It has the options above:

```lua
require("neotest").setup({
  adapters = {
    require("gotools.testing").adapter(),
    -- other languages
  },
})
```

gotools keeps your setup: `testing.neotest` is unused then. If you leave the Go
adapter out, gotools adds it with the first test command. If you configure
neotest-golang yourself, your options are kept, and race detector and build tags
are added to them.

If you load neotest or nvim-dap lazily, use `testing.on_load` to load them. It
is called once with `"neotest"` before the first test command, and with `"dap"`
before the first `:GoTestDebug`.

neotest-golang's testify suite support is off by default: suites run as a whole
through their `TestXxx` function. `adapter = { testify_enabled = true }` lists
their methods one by one, but it only understands `s := &MySuite{}` followed by
`suite.Run(t, s)`. In files that pass `new(MySuite)` directly, no tests are found.

### Missing tools

A command that needs a missing CLI asks first, installs it with the command
shown, and then continues. If you move to another buffer meanwhile, it asks you
to run the command again instead.

- `gotestsum` and `goimports` have fallbacks (`go test`, `gofmt`). Say no and
  you aren't asked again in that session.
- `go` itself is installed with winget or Homebrew. On other systems gotools
  points to the download page.
- Tools in Go's bin directory are found even if it isn't on your `PATH`.
- neotest-golang always runs `gotestsum` by that name, so
  `tools.gotestsum.bin` has no effect on tests.

## Commands

### Status & Setup

| Command          | Description                      |
| ---------------- | -------------------------------- |
| `:GotoolsStatus` | Show tool availability dashboard |
| `:GotoolsInstall` | Install missing tools           |
| `:checkhealth gotools` | Full setup report          |

### Test Generation (gotests)

| Command           | Description                              |
| ----------------- | ---------------------------------------- |
| `:GoTestGenFunc`  | Generate test for function under cursor  |
| `:GoTestGenFile`  | Generate tests for all functions in file |
| `:GoTestGenWrite` | Generate and write tests without preview |

### Test Running (neotest)

| Command          | Description                                              |
| ---------------- | -------------------------------------------------------- |
| `:GoTest [pkg]`  | Test a package and everything below it (default: module) |
| `:GoTestAll`     | Test the whole module                                    |
| `:GoTestFile`    | Test the current file                                    |
| `:GoTestFunc`    | Run the test or subtest at the cursor                    |
| `:GoTestLast`    | Repeat the last run                                      |
| `:GoTestFailed`  | Rerun the tests that failed                              |
| `:GoTestDebug`   | Debug the test at the cursor                             |
| `:GoTestWatch`   | Toggle rerunning this file's tests when it, or a package it depends on, is saved |
| `:GoTestCover[!] [pkg]` | Run tests and mark covered lines (default: this file's package; `!` clears) |
| `:GoTestCoverSummary` | Coverage of each file, lowest first                 |
| `:GoTestRace`    | Toggle the race detector                                 |
| `:GoTestTags [tags]` | Set build tags; without tags, clear them             |
| `:GoTestNextFailed` / `:GoTestPrevFailed` | Jump between failed tests       |
| `:GoTestAttach`  | Follow the output of a running test                      |
| `:GoTestStop[!]` | Stop the last run (`!`: choose which)                    |
| `:GoTestSummary` | Toggle the test tree                                     |
| `:GoTestOutput`  | Output of the test at the cursor                         |
| `:GoTestPanel`   | Toggle the panel with all test output                    |

neotest-golang doesn't discover benchmarks and fuzz tests. `:GoTestFunc` runs
those in a terminal.

### Struct Tools

| Command         | Description                          |
| --------------- | ------------------------------------ |
| `:GoFillStruct` | Fill struct literal with zero values |
| `:GoFillSwitch` | Fill switch with all enum cases      |
| `:GoModifyTags` | Open interactive tag editor          |
| `:GoIfErr`      | Insert `if err != nil` at cursor     |

### Go Toolchain

| Command               | Description                           |
| --------------------- | ------------------------------------- |
| `:GoBuild [pkg]`      | `go build`                            |
| `:GoRun [args]`       | `go run` current file                 |
| `:GoRunPkg [args]`    | `go run` current package              |
| `:GoTestNative [pkg]` | `go test` in terminal                 |
| `:GoTestFuncNative`   | `go test -run FuncName`               |
| `:GoModTidy`          | `go mod tidy`                         |
| `:GoModVendor`        | `go mod vendor`                       |
| `:GoGenerate [pkg]`   | `go generate`                         |
| `:GoFmt`              | `gofmt` current buffer (unsaved edits are kept) |
| `:GoImports`          | Organize imports (gopls or goimports) |
| `:GoDoc [pkg]`        | `go doc`                              |
| `:GoVet [pkg]`        | `go vet`                              |

### Security

| Command              | Description              |
| -------------------- | ------------------------ |
| `:GoVulnCheck [pkg]` | Vulnerability scan panel |

### Terminal

| Command       | Description              |
| ------------- | ------------------------ |
| `:GoTerminal` | Open persistent Go shell |

## UI Navigation

Most panels share these keys:

| Key           | Action                          |
| ------------- | ------------------------------- |
| `q` / `<Esc>` | Close panel                     |
| `<CR>`        | Confirm / show details          |
| `<Tab>`       | Switch pane (in split views)    |
| `a` / `r`     | Accept / Reject (in diff views) |
| `j` / `k`     | Next / previous entry in lists  |

Each panel shows its keys in the bottom border. Running commands are listed in
the bottom right corner.

Colors come from your colorscheme. Override any `Gotools*` highlight group to
change them (see `lua/gotools/ui/highlights.lua`).

### Terminal

The border shows whether the command is running, done, or failed, and how long
it took. When it has finished, `r` runs it again and `q` closes it.

### Quickfix

`:GoVet` and the vulnerability panel list problems in the quickfix window. Your
`'quickfixtextfunc'` draws the list if you have one; otherwise, or if it raises
an error, gotools draws it in columns.

### Status Dashboard (`:GotoolsStatus`)

| Key          | Action                                |
| ------------ | ------------------------------------- |
| `<CR>` / `u` | Install or update the selected tool   |
| `I`          | List missing tools                    |
| `R`          | Check again                           |

### Test Summary (`:GoTestSummary`)

These are neotest's defaults. Press `?` there for the full list.

| Key       | Action                      |
| --------- | --------------------------- |
| `r`       | Run                         |
| `d`       | Debug                       |
| `u`       | Stop                        |
| `o`       | Show output                 |
| `i`       | Jump to the test            |
| `J` / `K` | Next / previous failed test |
| `m` / `R` | Mark / run marked           |

If Go can't load a package (for example, a `.go` file is empty), the tests are
not run and the problem is listed in the quickfix window.

Failures also show as diagnostics and in the quickfix list (`:copen`).

### Vulnerability Panel

Findings are grouped the way govulncheck classifies them: **called** (your
code reaches the vulnerable symbol), **imported**, and **required**.

| Key    | Action                                              |
| ------ | --------------------------------------------------- |
| `<CR>` | Details: summary, fixed version, call paths (jump)  |
| `Q`    | Send call sites to quickfix                         |
| `r`    | Rescan                                              |

### Tag Editor

| Key       | Action                     |
| --------- | -------------------------- |
| `a`       | Mark tag as "add"          |
| `d` / `x` | Mark tag as "remove"       |
| `n`       | Clear tag selection        |
| `<Space>` | Cycle: none → add → remove |
| `h` / `l` | Change transform style     |
| `<CR>`    | Preview & apply (adds the tag under cursor if none marked) |

The struct under the cursor is used (nested and generic structs work), and
unsaved buffer changes are respected.

### Install Panel

| Key    | Action                    |
| ------ | ------------------------- |
| `<CR>` | Install selected tool     |
| `I`    | Install all missing tools |

## Architecture

```
lua/gotools/
├── init.lua              # Setup & public API
├── state.lua             # Centralized state store
├── commands.lua          # User command registration
├── health.lua            # :checkhealth gotools
├── tools.lua             # CLI checks, install prompts, installs
├── testing.lua           # neotest setup and :GoTest* commands
├── cover.lua             # Cover profiles: signs and summary panel
├── async/
│   └── job.lua           # vim.system wrapper (non-blocking)
├── utils/
│   ├── detect.lua        # tool/module detection, location parsing
│   └── buf.lua           # offsets, overlays, minimal buffer updates
├── adapters/
│   ├── gotests.lua       # gotests integration
│   ├── gomodifytags.lua  # Interactive tag editor
│   ├── iferr.lua         # Error handling insertion
│   ├── fill.lua          # fillstruct/fillswitch (gopls, CLI fallback)
│   ├── fillstruct.lua    # Struct literal filler
│   ├── fillswitch.lua    # Switch case filler
│   ├── govulncheck.lua   # Vulnerability scanner
│   └── toolchain.lua     # Standard go commands
└── ui/
    ├── window.lua        # Float/split window factory
    ├── chrome.lua        # Panel titles and key hints
    ├── glyphs.lua        # Icons, with unicode and ascii fallbacks
    ├── quickfix.lua      # Quickfix list
    ├── highlights.lua    # Highlight group definitions
    ├── notify.lua        # Notifications & install prompts
    ├── terminal.lua      # Dedicated terminal manager
    ├── diff.lua          # Diff preview UI
    └── spinner.lua       # Async progress indicators
```

## Development

```sh
nvim --headless -u NONE -l tests/run.lua
```

Set `GOTOOLS_TEST_PACK` to a directory with clones of neotest, nvim-nio,
plenary.nvim, neotest-golang and a Go parser to include the neotest tests.

## License

MIT
