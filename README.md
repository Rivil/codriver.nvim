# codriver.nvim

Claude Code as a **navigator**, not an author.

You keep writing the code and holding the mental model. Claude sits beside you,
watches every line, and advises — and only writes when you explicitly hand over
the keyboard.

> **Status: early.** Sessions work end to end — start one and Claude runs in a
> terminal already wired to your Neovim, reading your unsaved buffer and visual
> selection. The features codriver exists for — turn-taking enforcement, ambient
> review on save, dross task binding — are **not implemented yet**. Until they
> are, this is a `:Codriver*`-namespaced build of the vendored protocol layer.

## Why

Agent-first tooling hands you a wall of generated diff to review. That is a bad
trade: you end up owning code you did not write and do not have a model of.
Codriver inverts it — the review flows human → agent.

Three things it does that other Neovim AI plugins do not:

- **Turn-taking is first-class.** Explicit driver/navigator roles with a
  deliberate handoff, enforced rather than prompted. In navigator mode Claude's
  Edit/Write capability is withdrawn at the harness level, except for dross
  planning state, its memory directory and your `write_allow` entries, so the
  role cannot drift. Every competitor is stateless about who holds the keyboard.
- **dross-native task splitting.** The pairing session binds to a real dross
  phase and task graph; you and Claude split tracked work items and the plugin
  knows which are whose.
- **Ambient review on save.** Claude comments on what you just wrote as virtual
  text, without proposing edits.

## Non-goals

- Not an autonomous agent runner. No human at the keyboard, nothing happens.
- Not a Copilot-style inline completer.
- Neovim only — no portability abstraction layer.

## Requirements

- Neovim >= 0.11.0 (the plugin refuses to load below that; the pinned dev
  toolchain is 0.12.3)
- The [Claude Code CLI](https://docs.anthropic.com/en/docs/claude-code) on
  `$PATH` as `claude`, or pointed at by `claudecode.terminal_cmd`

## Install

With [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{
  "Rivil/codriver.nvim",
  opts = {},
}
```

`setup()` is what registers the commands — nothing is registered at load time.

### Options

Codriver's own options sit at the top level; the vendored layer's options are
nested under `claudecode`. An unknown top-level key is an error rather than a
silent no-op.

```lua
require("codriver").setup({
  -- Open a session when setup() runs. Off by default: codriver's premise is
  -- that nothing happens without a human at the keyboard, and auto-start would
  -- open a server and write a lockfile on every nvim launch.
  auto_start = false,

  -- Passed through to the vendored claudecode layer.
  claudecode = {
    terminal = { provider = "auto" },
    -- track_selection = true,  -- Claude reading your selection depends on this
  },

  -- Open Claude in a window of a tmux session instead of an in-editor pane,
  -- e.g. on another monitor. Off when unset or false. `true` uses a session
  -- named `codriver-<project dir basename>`, created detached if missing;
  -- `{ session = "work" }` names one (no `.` or `:` — tmux rewrites both).
  -- Replaces the terminal provider, so setting `terminal.provider` above as
  -- well is an error. To link a Claude you start yourself in any other
  -- terminal, run :CodriverAttachCmd and paste the command it copies.
  -- tmux = true,

  -- Exempted from the read-only Bash allowlist by exact match only — never as
  -- a prefix, and never by any of the shell-substring games that would let a
  -- prefix match slip something else through. Lets navigator mode run your
  -- own test suite without opening up the allowlist itself.
  test_command = "mise run test",

  -- Where per-project test commands are read from (see "Test commands per
  -- project" below). Defaults to $XDG_CONFIG_HOME/codriver/test_commands.lua,
  -- or ~/.config/codriver/test_commands.lua; must be absolute or start with ~/.
  -- test_commands_file = "~/dotfiles/codriver/test_commands.lua",

  -- Extends the read-only Bash allowlist beyond its hardcoded defaults
  -- (command heads like `rg`/`git`/`ls`, and git subcommands like `status`).
  -- Additive only — this can never shrink or replace the built-in floor, only
  -- add to it. A plain string applies in every project; a table is scoped to
  -- its `projects`, matched like a test_commands.lua entry's (see below), and
  -- `projects = {}` is malformed, never "everywhere". Checked at setup()
  -- time: a malformed value errors immediately naming the bad entry, rather
  -- than failing silently inside the PreToolUse hook.
  bash_allow = {
    heads = { "jq", { head = "make", projects = { "~/dev/codriver" } } },
    git_subcommands = { "stash", { subcommand = "push", projects = { "~/dev/dross" } } },
  },

  -- A flat list of path-prefix strings. While navigator, an Edit/Write/
  -- MultiEdit/NotebookEdit call whose target path matches one of these
  -- prefixes is allowed without a handover. Matched with a segment boundary,
  -- not glob and not a raw string prefix: the entry "notes" matches "notes"
  -- itself and anything under "notes/", but never "notes-leak/x".
  -- Matched against the resolved target: `..` is collapsed and symlinks are
  -- followed before matching, so "notes/../lua/x.lua", or a symlink under
  -- notes/ that points elsewhere, is refused.
  -- Does not extend to Bash — a shell write is still governed solely by
  -- `bash_allow`, even against a path this list covers. Omit it and the
  -- navigator writes only to .dross/ and Claude's memory directory.
  write_allow = { "notes" },

  -- Default keymaps for CodriverSend/CodriverSendText, reachable without
  -- typing the command. Rebind by overriding the lhs, or disable one by
  -- setting it to `false` — that leaves your own binding of the same lhs
  -- alone rather than clobbering it.
  keys = {
    send = "<leader>cs", -- normal: current buffer; visual: the selection
    send_text = "<leader>cS", -- prefills `:CodriverSendText `
  },
})
```

Run `:checkhealth codriver` to see the effective Bash allowlist — hardcoded
defaults plus any `bash_allow` additions.

#### Test commands per project

`test_command` is one command allowed everywhere. To let the navigator run
different test commands in different projects, list them in
`test_commands.lua`, read from `$XDG_CONFIG_HOME/codriver/test_commands.lua`
(`~/.config/codriver/test_commands.lua` when `XDG_CONFIG_HOME` is unset or
relative), whatever `NVIM_APPNAME` is, or from `test_commands_file`. It lives
outside every repository on purpose, so a cloned repo cannot allowlist its own
commands, and the navigator can never write it, even when a `write_allow`
entry covers its directory.

```lua
-- ~/.config/codriver/test_commands.lua
return {
  -- A plain string applies in every project.
  "make check",
  -- A table is scoped: allowed only inside the listed projects.
  { command = "mise run test", projects = { "~/dev/codriver", "~/dev/dross" } },
}
```

- **Project scoping.** A scoped entry is allowed only while the codriver
  session serves one of its `projects` or a directory inside one. Paths are
  matched with a segment boundary after `~` and symlinks are resolved:
  `~/dev/foo` covers `~/dev/foo/sub`, never `~/dev/foo-bar`. The project is
  the one `:CodriverStart` serves, so before `:CodriverStart` every scoped
  entry is refused. A refused scoped command is reported as scoped to other
  projects. `projects = {}` is malformed, never "everywhere".
- **Any entry wins.** A command listed in several entries is allowed when any
  one of them permits it in this project, whatever their order.
- **Data only.** The file is loaded with an empty environment: it must
  `return { ... }` of literals. Touching any global (`os`, `require`, `vim`)
  or calling a string method makes it malformed.
- **Errors.** A malformed file raises one ERROR naming the problem and none of
  its entries apply; `test_command` still does, and a missing file is not an
  error.
- **Reload on `:CodriverStart`.** The file is read at `setup()` and again at
  every `:CodriverStart`. An edit applies at the next `:CodriverStart`, not
  live.

The navigator's prompt context lists only the test commands runnable in this
project. `:checkhealth codriver` shows the file, each entry, and whether it
applies in the current project.

## Usage

Start a session with `:CodriverStart` — it brings the server up, then opens
Claude in a terminal already connected to this Neovim instance. You set no
environment variables, port, or lockfile path by hand.

| Command                                     | What it does                                            |
| ------------------------------------------- | ------------------------------------------------------- |
| `:CodriverStart` / `:CodriverStop`          | Open / tear down the session                            |
| `:CodriverAttachCmd`                        | Copy a shell command that starts a linked Claude        |
| `:CodriverStatus`                           | One line: listening, and whether Claude has connected   |
| `:Codriver` / `:CodriverFocus`              | Toggle / smart-focus the Claude terminal                |
| `:CodriverOpen` / `:CodriverClose`          | Show / hide the terminal window                         |
| `:CodriverSend` (`<leader>cs`)              | Send the buffer/visual selection as an at-mention       |
| `:CodriverAdd` / `:CodriverTreeAdd`         | Add a file or tree selection to context                 |
| `:CodriverSendText` (`<leader>cS`)          | Send text to the terminal and submit it                 |
| `:CodriverReplies`                          | Open Claude's replies to queued messages (read-only)    |
| `:CodriverDiffAccept` / `:CodriverDiffDeny` | Accept / reject the current proposed diff               |
| `:CodriverCloseAllDiffs`                    | Close pending diffs, leaving accepted ones              |
| `:CodriverSelectModel`                      | Pick a model and open the terminal with it              |
| `:CodriverHandover`                         | Toggle the keyboard: hand it to Claude, or take it back |
| `:CodriverTakeback`                         | Take the keyboard back (never hands it over)            |

Claude starts as the **navigator**: it reads and advises, and writes only to
dross planning state (`.dross/`, except `.dross/gate/` and `.dross/local.toml`),
Claude's memory directory for this project (the `memory/` beside its session
transcript) and your `write_allow` entries. Everything else, and every shell
command off the read-only allowlist, is refused by codriver's hook.
`:CodriverHandover` makes it the **driver**, so its edits go through, and
running it again hands the keyboard back to you. `:CodriverTakeback` only
goes one way, so it is safe to run when you don't know the current role. The
winbar shows which role Claude holds.

Every prompt you submit in a live session carries codriver context naming
Claude's current role, read at the moment you submit, so the first prompt
after a handover names the new one. While navigator, that context also lists
exactly where Claude may write and which shell and dross commands it may run:
the same lists the hook enforces. A Claude not started from `:CodriverStart`
gets the same context, plus a note on how to link it.

`:CodriverStatus` reports listening and connected as two distinguishable
states — a server that is up with nothing attached never reads as "Claude
attached". For the detailed view (port, lockfile path, connected client count,
toolchain) run `:checkhealth codriver`.

Running `:CodriverStart` again while a session is live reports the existing
session rather than erroring.

### Message inbox

When Claude runs outside Neovim, started from the command `:CodriverAttachCmd`
copies in a terminal codriver cannot type into, `:CodriverSendText` queues the
text as a message file instead of typing it. With Claude in codriver's
in-editor terminal or in tmux, it types into Claude's prompt as before and
queues nothing.

Messages go in `.codriver_messages/` at the root of the project the session
serves, one Markdown file per send, named so they sort in the order sent. Each
appears there only once it is fully written. The first send adds
`.codriver_messages/` to the project's `.gitignore` (creating the file if there
is none), so message files never show up in `git status`. With no Claude
connected yet the message is still queued, and the next linked Claude picks it
up. `:CodriverSendText!` queues a **draft** (`*.draft.md`) instead: Claude
shows it to you, deletes it and waits, never acting on it.

At session start a linked Claude is told to keep a watch on the folder running
in the background. For each message it reads it, answers it in its session,
writes its answer to `.codriver_messages/replies/<message>.reply.md`, deletes
the message and re-arms the watch. Even while navigator it may write inside the
folder and `rm` files in it, and nothing else that the role refuses.

Codriver picks each reply up within two seconds, says Claude replied without
moving your cursor, and appends it, headed by the message it answers, to a
read-only buffer that `:CodriverReplies` opens. Review-on-save prompts go
through the inbox too when it is in use, so their answers also arrive in
`:CodriverReplies`.

While messages wait unanswered, `:CodriverStatus` says how many and the winbar
shows the count. With none pending, neither mentions the inbox.

## Architecture

Feature-by-feature map with symbol links: [ARCHITECTURE.md](ARCHITECTURE.md).

The Claude Code IDE protocol (WebSocket server, lockfile discovery, MCP tools)
is **vendored** from [coder/claudecode.nvim](https://github.com/coder/claudecode.nvim)
(MIT) rather than depended on, because role switching needs to reach internals
that upstream does not expose.

Vendored code lives under `lua/codriver/vendor/claudecode/` and is upstream-identical
except that every Lua module path is re-rooted under `codriver.vendor.` — so
codriver can coexist on runtimepath with a real claudecode.nvim install. Codriver
exposes exactly one command namespace: the vendored `:ClaudeCode*` registrations
are intercepted and re-exported as `:Codriver*`, so an installed claudecode.nvim
keeps its own commands, shutdown augroup and health report untouched.

See [VENDOR.md](VENDOR.md). Never hand-edit anything under `vendor/`; re-sync with:

```sh
./scripts/vendor-sync.sh <upstream-sha>
```

## Development

The toolchain is provisioned by [mise](https://mise.jdx.dev), mirroring
upstream's pinned versions.

```sh
mise install       # provision luajit, neovim, stylua, treefmt, …
mise run setup     # build the Lua test rocks (busted/luacheck/luacov)
mise run all       # format + lint + typecheck + test
```

| Task                    | What it does                                                      |
| ----------------------- | ----------------------------------------------------------------- |
| `mise run test`         | busted units, then the headless-Neovim checks                     |
| `mise run test-nvim`    | every `tests/nvim/*_check.lua` in its own headless Neovim         |
| `mise run check`        | parses all Lua (vendor included), then luacheck (vendor excluded) |
| `mise run typecheck`    | lua-language-server over the wrapper modules (vendor excluded)    |
| `mise run format`       | treefmt — stylua, prettier, shfmt, shellcheck                     |
| `mise run format-check` | verify formatting without writing                                 |
| `mise run vendor-sync`  | re-vendor upstream at the pinned SHA                              |
| `mise run clean`        | remove generated coverage files                                   |

Tests are split deliberately: `tests/codriver/` are pure-Lua units run under
bare LuaJIT with a minimal `vim` stub, while anything needing a real Neovim API
goes in `tests/nvim/`. Each `*_check.lua` there runs in its own headless nvim
against the real server, with a sandboxed `CLAUDE_CONFIG_DIR` so no check can
touch a live session's lockfile. The stub in `tests/busted_setup.lua` is
intentionally tiny and must not grow into a general-purpose Neovim mock.

## Licence

MIT — see [LICENSE](LICENSE).

Vendored claudecode.nvim is MIT, © 2025 Coder Technologies Inc. Attribution and
the scope of the vendoring transform are in [NOTICE](NOTICE); upstream's licence
text is retained verbatim at `lua/codriver/vendor/LICENSE.claudecode`.
