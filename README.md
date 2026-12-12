# nvim-gotools

A production-quality Golang tooling suite for Neovim 0.12+ that unifies the Go development ecosystem into a single, modern, async-first plugin.

## Features

| Tool           | Integration                                    |
| -------------- | ---------------------------------------------- |
| `gotests`      | Generate tests with preview/diff UI            |
| `gotestsum`    | Live-streaming test runner with tree view      |
| `gomodifytags` | Interactive struct tag editor                  |
| `iferr`        | Smart `if err != nil` insertion                |
| `fillstruct`   | Fill struct literals with zero values          |
| `fillswitch`   | Fill switch statements with all cases          |
| `govulncheck`  | Vulnerability scanning panel                   |
| Go toolchain   | build, run, test, fmt, mod, doc, vet, generate |

## Requirements

- Neovim 0.12+
- Go toolchain (`go` in PATH)
- Optional external tools (auto-detected; `:GotoolsInstall` installs missing ones)
- Recommended: `gopls` attached to Go buffers (used for `:GoFillStruct`,
  `:GoFillSwitch` and `:GoImports`; the standalone CLIs are used as a fallback)

Run `:checkhealth gotools` to verify your setup.

## Installation

### lazy.nvim

```lua
{
  "https://github.com/geo-afk/gotools",
  ft = "go",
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
    blend        = 10,          -- winblend 0-100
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
  notify_missing = true,   -- warn once when configured tools are missing
})
```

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

### Test Running (gotestsum)

| Command          | Description                              |
| ---------------- | ---------------------------------------- |
| `:GoTest [pkg]`  | Run tests with live UI (default `./...`) |
| `:GoTestFunc`    | Run test/benchmark under cursor (exact match) |
| `:GoTestAll`     | Run all tests                            |
| `:GoTestHistory` | View past test run history               |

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
| `R`           | Re-run / Re-scan                |

Each panel shows its keys in the bottom border.

### Test Panel

| Key     | Action                                        |
| ------- | --------------------------------------------- |
| `<CR>`  | Show output of the test / package under cursor |
| `r`     | Rerun                                         |
| `f`     | Rerun only failed tests                       |
| `o`     | Send failure locations to quickfix            |
| `<C-c>` | Stop the running tests                        |

Failures are also written to the quickfix list (`:copen`) when a run fails.

### Test History (`:GoTestHistory`)

| Key         | Action                                  |
| ----------- | --------------------------------------- |
| `<CR>`      | Show output of a run or test            |
| `r`         | Rerun the run (or the test) under cursor |
| `f`         | Rerun that run's failed tests           |
| `]]` / `[[` | Next / previous run                     |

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
├── async/
│   └── job.lua           # vim.system wrapper (non-blocking)
├── utils/
│   ├── detect.lua        # tool/module detection, location parsing
│   └── buf.lua           # offsets, overlays, minimal buffer updates
├── adapters/
│   ├── gotests.lua       # gotests integration
│   ├── gotestsum.lua     # streaming `go test -json` runner
│   ├── gomodifytags.lua  # Interactive tag editor
│   ├── iferr.lua         # Error handling insertion
│   ├── fill.lua          # fillstruct/fillswitch (gopls, CLI fallback)
│   ├── fillstruct.lua    # Struct literal filler
│   ├── fillswitch.lua    # Switch case filler
│   ├── govulncheck.lua   # Vulnerability scanner
│   └── toolchain.lua     # Standard go commands
└── ui/
    ├── window.lua        # Float/split window factory
    ├── highlights.lua    # Highlight group definitions
    ├── notify.lua        # Notifications & install prompts
    ├── terminal.lua      # Dedicated terminal manager
    ├── diff.lua          # Diff preview UI
    └── spinner.lua       # Async progress indicators
```

## License

MIT
