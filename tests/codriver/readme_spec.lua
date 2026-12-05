require("tests.busted_setup")

-- Pure string work over README.md, no vim.* surface — same lane as
-- hook_bash_spec.lua. This exists because /dross-verify found the Options
-- section's documentation criteria (c-2, c-4) had no test: nothing failed
-- when README.md drifted out of sync with the actual config surface.

---@return string
local function read_readme()
  local here = debug.getinfo(1, "S").source:sub(2) -- strip the leading "@"
  local root = here:match("(.*/)tests/codriver/readme_spec%.lua$") or "./"
  local path = root .. "README.md"
  local f = assert(io.open(path, "r"), "could not open " .. path)
  local content = f:read("*a")
  f:close()
  return content
end

---The ```lua example under "### Options", fence to fence, or nil.
---@param readme string
---@return string|nil
local function options_block(readme)
  local options_start = readme:find("### Options", 1, true)
  local fence_start = options_start and readme:find("```lua", options_start, true)
  local fence_end = fence_start and readme:find("```", fence_start + 6, true)
  return fence_end and readme:sub(fence_start, fence_end) or nil
end

describe("README Options section", function()
  local readme = read_readme()
  local lowered = readme:lower()

  -- Scoped to the example block: the test_commands.lua section further down
  -- also shows `projects = {`, which must not stand in for bash_allow's.
  it("shows tmux, the scoped bash_allow shape and :CodriverAttachCmd in the example block", function()
    local block = options_block(readme)
    assert.is_truthy(block, "README must have a ```lua example under Options")

    assert.is_truthy(block:find("tmux = ", 1, true), "the example block must show the tmux option")
    assert.is_truthy(block:find(":CodriverAttachCmd", 1, true), "the example block must name :CodriverAttachCmd")

    local bash_allow_at = block:find("bash_allow = {", 1, true)
    assert.is_truthy(bash_allow_at, "the example block must show bash_allow")
    local bash_allow = block:sub(bash_allow_at):match("^bash_allow = (%b{})")
    assert.is_truthy(bash_allow, "bash_allow's table in the example block must close")
    assert.is_truthy(bash_allow:find("head = ", 1, true), "bash_allow must show a scoped head entry")
    assert.is_truthy(bash_allow:find("subcommand = ", 1, true), "bash_allow must show a scoped subcommand entry")
    assert.is_truthy(bash_allow:find("projects = {", 1, true), "bash_allow must show the scoped entry's projects shape")
  end)

  it("documents bash_allow's shape and additive-only behaviour", function()
    assert.is_truthy(readme:find("bash_allow", 1, true), "README must mention bash_allow")
    assert.is_truthy(readme:find("heads = {", 1, true), "README must show the bash_allow.heads shape")
    assert.is_truthy(readme:find("git_subcommands", 1, true), "README must show bash_allow.git_subcommands")
    assert.is_truthy(lowered:find("additive", 1, true), "README must state bash_allow is additive-only")
  end)

  it("documents test_command's exact-match exemption from the Bash allowlist", function()
    assert.is_truthy(readme:find("test_command", 1, true), "README must mention test_command")
    assert.is_truthy(lowered:find("exact match", 1, true), "README must state test_command is matched exactly")
    assert.is_truthy(lowered:find("bash allowlist", 1, true), "README must tie test_command to the Bash allowlist")
  end)

  it("documents write_allow's shape, segment-boundary matching, and Bash exclusion", function()
    assert.is_truthy(readme:find("write_allow = {", 1, true), "README must show write_allow's flat string-list shape")
    assert.is_truthy(
      lowered:find("segment boundary", 1, true),
      "README must state write_allow is prefix-matched with a segment boundary"
    )
    assert.is_truthy(lowered:find("not glob", 1, true), "README must state write_allow does not support glob")
    assert.is_truthy(
      lowered:find("does not extend to bash", 1, true) or lowered:find("governed solely by `bash_allow`", 1, true),
      "README must state write_allow does not extend to Bash"
    )
  end)

  it("lists all four Options keys in one coherent example block, in order", function()
    local options_start = readme:find("### Options", 1, true)
    assert.is_truthy(options_start, "README must have an Options section")

    -- Scoped to the ```lua example itself, not the surrounding prose: prose
    -- ahead of the fence explains the claudecode nesting before the code
    -- ever mentions auto_start, which would otherwise trip the ordering
    -- check on wording that isn't the "one example block" the criterion means.
    local fence_start = readme:find("```lua", options_start, true)
    assert.is_truthy(fence_start, "README must have a ```lua example under Options")
    local fence_end = readme:find("```", fence_start + 6, true)
    assert.is_truthy(fence_end, "the ```lua example under Options must close")
    local block = readme:sub(fence_start, fence_end)

    local auto_start_pos = block:find("auto_start", 1, true)
    local claudecode_pos = block:find("claudecode", 1, true)
    local test_command_pos = block:find("test_command", 1, true)
    local bash_allow_pos = block:find("bash_allow", 1, true)

    assert.is_truthy(auto_start_pos, "the example block must mention auto_start")
    assert.is_truthy(claudecode_pos, "the example block must mention claudecode")
    assert.is_truthy(test_command_pos, "the example block must mention test_command")
    assert.is_truthy(bash_allow_pos, "the example block must mention bash_allow")

    assert.is_true(auto_start_pos < claudecode_pos, "auto_start must appear before claudecode")
    assert.is_true(claudecode_pos < test_command_pos, "claudecode must appear before test_command")
    assert.is_true(test_command_pos < bash_allow_pos, "test_command must appear before bash_allow")
  end)
end)

describe("README navigator writes and prompt context", function()
  -- Lua comment markers stripped and whitespace collapsed first, so a claim
  -- wrapped across lines of the Options example (or of a paragraph) is still
  -- found as one phrase.
  local flat = read_readme():gsub("\n%s*%-%-", " "):gsub("%s+", " "):lower()

  it("names Claude's memory directory as navigator-writable", function()
    assert.is_truthy(flat:find("claude's memory directory", 1, true), "README must name Claude's memory directory")
    assert.is_truthy(
      flat:find("writes only to", 1, true),
      "README must say where the navigator writes, the memory directory among them"
    )
  end)

  it("states write_allow matches the resolved target, naming .. and symlinks", function()
    assert.is_truthy(flat:find("resolved target", 1, true), "README must state write_allow matches the resolved target")
    assert.is_truthy(flat:find("`..`", 1, true), "README must name `..` as resolved before matching")
    assert.is_truthy(flat:find("symlink", 1, true), "README must name symlinks as resolved before matching")
  end)

  it("states every prompt in a live session carries the current role", function()
    assert.is_truthy(flat:find("every prompt", 1, true), "README must say every prompt carries codriver context")
    assert.is_truthy(flat:find("current role", 1, true), "README must say that context names the current role")
  end)

  it("drops the stale navigator-cannot-write claims", function()
    assert.is_nil(
      flat:find("nothing is writable while navigator", 1, true),
      "stale: nothing is writable while navigator"
    )
    assert.is_nil(flat:find("can read and advise but not write", 1, true), "stale: can read and advise but not write")
  end)
end)

describe("README test_commands.lua", function()
  -- Same flattening as above: comment markers stripped, whitespace collapsed.
  local readme = read_readme()
  local flat = readme:gsub("\n%s*%-%-", " "):gsub("%s+", " "):lower()

  it("documents the file, its scoped entry shape and plain strings applying everywhere", function()
    assert.is_truthy(readme:find("test_commands.lua", 1, true), "README must name test_commands.lua")
    assert.is_truthy(readme:find("projects = {", 1, true), "README must show the scoped entry's projects shape")
    assert.is_truthy(
      flat:find("plain string applies in every project", 1, true),
      "README must state a plain-string entry applies in every project"
    )
  end)

  it("documents the override, segment-boundary scoping, data-only loading and reload", function()
    assert.is_truthy(readme:find("test_commands_file", 1, true), "README must name the test_commands_file override")
    assert.is_truthy(flat:find("segment boundary", 1, true), "README must state projects match on a segment boundary")
    assert.is_truthy(flat:find("data only", 1, true), "README must state the file is loaded data-only")
    assert.is_truthy(
      flat:find("again at every `:codriverstart`", 1, true),
      "README must state the file is re-read at every :CodriverStart"
    )
  end)
end)

describe("README message inbox", function()
  local inbox = require("codriver.inbox")
  local readme = read_readme()

  ---The `### Message inbox` section, heading to the next heading, or nil.
  ---@return string|nil
  local function section()
    local start = readme:find("\n### Message inbox\n", 1, true)
    if not start then
      return nil
    end
    local stop = readme:find("\n#+ ", start + 1)
    return readme:sub(start, stop and stop - 1 or #readme)
  end

  ---The section's sentences, lowered, with whitespace collapsed.
  ---@return string[]
  local function sentences()
    local flat = (section() or ""):gsub("%s+", " "):lower()
    local out = {}
    for sentence in (flat .. " "):gmatch("(.-[%.:!?]) ") do
      out[#out + 1] = sentence
    end
    return out
  end

  it("names the folder from the module, drafts, replies, .gitignore and where the count shows", function()
    local text = section()
    assert.is_truthy(text, "README must have a ### Message inbox section")
    for _, needle in ipairs({
      inbox.DIR .. "/",
      inbox.DIR .. "/" .. inbox.REPLIES .. "/",
      ":CodriverSendText!",
      "draft",
      ":CodriverReplies",
      ":CodriverStatus",
      "winbar",
      ".gitignore",
    }) do
      assert.is_truthy(text:find(needle, 1, true), "the Message inbox section must mention " .. needle)
    end
  end)

  it("keeps the inbox to a Claude outside Neovim: tmux and the terminal queue nothing", function()
    local flat = (section() or ""):gsub("%s+", " "):lower()
    assert.is_truthy(
      flat:find("outside neovim", 1, true),
      "the section must say the inbox is for Claude outside Neovim"
    )

    local named = 0
    for _, sentence in ipairs(sentences()) do
      if sentence:find("tmux", 1, true) or sentence:find("in-editor terminal", 1, true) then
        named = named + 1
        assert.is_truthy(
          sentence:find("queues nothing", 1, true),
          "a sentence naming tmux or the in-editor terminal must say it queues nothing: " .. sentence
        )
      end
    end
    assert.is_true(named > 0, "the section must say what happens with tmux and the in-editor terminal (c-13)")
  end)

  it("says review-on-save answers also arrive in :CodriverReplies", function()
    local found = false
    for _, sentence in ipairs(sentences()) do
      if sentence:find("review-on-save", 1, true) and sentence:find(":codriverreplies", 1, true) then
        found = true
      end
    end
    assert.is_true(found, "one sentence must tie review-on-save answers to :CodriverReplies")
  end)

  it("lists :CodriverReplies in the Usage command table", function()
    local usage = readme:find("\n## Usage\n", 1, true)
    assert.is_truthy(usage, "README must have a Usage section")
    local after = readme:find("\n## ", usage + 1, true) or #readme
    local table_rows = readme:sub(usage, after)
    assert.is_truthy(
      table_rows:find("\n| `:CodriverReplies`", 1, true),
      "the Usage command table must have a :CodriverReplies row"
    )
  end)
end)
