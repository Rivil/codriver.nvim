require("tests.busted_setup")

local bash = require("codriver.hook.bash")

-- The matcher is pure string work with no vim.* surface, which is why it lives
-- in the busted lane rather than tests/nvim/. If it ever reaches for a vim API
-- the fix is to stop reaching, not to grow the stub.
--
-- Everything here rests on the `bash_policy` lock: c-2's byte-identity guarantee
-- cannot be delivered by out-parsing a shell, so this is an allowlist and the
-- default is refusal. Most of the deny assertions below therefore pass "for
-- free" — `eval` is refused because it was never listed, not because a rule
-- names it. They are still asserted one by one, because their value is catching
-- a future allowlist entry that quietly readmits them.
--
-- The refusal assertions are deliberately `is_falsy` rather than `is_false`: a
-- security matcher should not be failed over returning nil instead of false.
-- The positive assertions are what stop an empty stub passing this file.

local TEST_COMMAND = "mise run test"

---Every command in the list must be refused, asserted individually.
---@param commands string[]
---@param why string
local function all_refused(commands, why)
  for _, command in ipairs(commands) do
    assert.is_falsy(bash.allows(command, TEST_COMMAND), ("%q must be refused — %s"):format(command, why))
  end
end

---Every command in the list must be allowed, asserted individually.
---@param commands string[]
---@param why string
local function all_allowed(commands, why)
  for _, command in ipairs(commands) do
    assert.is_truthy(bash.allows(command, TEST_COMMAND), ("%q must be allowed — %s"):format(command, why))
  end
end

describe("codriver.hook.bash", function()
  describe("allows", function()
    it("refuses redirection even when the head token is allowlisted", function()
      -- A redirection turns a read into a write without changing the command
      -- that is being run, so inspecting the head token cannot catch it.
      all_refused({
        "echo hi > f",
        "grep x lua/ >> out",
        "cmd 2>f",
        "rg -n pat lua/ > out",
        "git status | tee status.txt",
        "tee f",
      }, "it redirects output, which writes regardless of what the head token is")
    end)

    it("refuses a chain unless every segment independently matches", function()
      all_refused({
        "git status && rm -rf lua",
        "git log; rm x",
        "rg -n pat lua/ | xargs rm",
      }, "a later segment writes, so matching only the head token would let it through")
    end)

    it("still allows a pipeline whose every segment matches", function()
      -- The inverse half, and the reason segmenting is not just a blanket
      -- refusal of every metacharacter: piping into a pager or a counter is
      -- ordinary read-only work and c-5 depends on it surviving.
      all_allowed({
        "git log | head -20",
        "rg -n pat lua/ | head",
        "git status --short | wc -l",
      }, "every segment is independently allowlisted")
    end)

    it("refuses command substitution regardless of head token", function()
      -- The substituted command runs. Whatever the outer command is, it is not
      -- the only thing being executed.
      all_refused({
        'grep "$(rm -f x)" .',
        "grep `rm -f x` .",
        "diff <(rm x) y",
        "ls $(rm x)",
      }, "the substituted command runs, so the outer head token is not what executes")
    end)

    it("refuses interpreters and write-forms individually", function()
      -- None of these are allowlisted, so each is refused by default. Asserted
      -- one at a time so that adding any of them later fails loudly here.
      all_refused({
        "eval rm x",
        'sh -c "rm x"',
        'bash -c "rm x"',
        "xargs rm",
        "env A=1 rm x",
        "nohup rm x",
        "python3 -c \"open('f','w')\"",
        "find . -delete",
        "find . -exec rm {} +",
        "sed -i s/a/b/ f",
        "perl -i -pe s/a/b/ f",
      }, "it can execute or rewrite something the head token does not name")
    end)

    it("matches git by subcommand rather than by head token", function()
      -- `git` is the one head token where the argument decides whether the
      -- command writes, so the head alone is not enough information.
      all_refused({
        "git commit -m x",
        "git checkout .",
        "git restore .",
        "git apply p.patch",
        "git stash",
        "git clean -fd",
        "git config --global user.name x",
      }, "the git subcommand writes to the tree, the index or the config")

      all_allowed({
        "git status",
        "git log",
        "git diff",
        "git show HEAD",
        "git blame lua/codriver/init.lua",
        "git ls-files",
        "git rev-parse HEAD",
      }, "the git subcommand only reads")
    end)

    it("allows the read-only working set", function()
      -- Asserted positively, not just as the complement of the deny set: a
      -- matcher that refuses everything satisfies every deny assertion above
      -- while making c-5's read-only work impossible.
      all_allowed({
        "rg -n pat lua/",
        "git status --short",
        "git log --oneline -5",
        "ls tests",
        "cat README.md",
      }, "this is the ordinary read-only work navigator mode has to keep")
    end)

    it("matches the configured test command whole, never as a prefix", function()
      -- The test command is a deliberate write-capable hole in an otherwise
      -- read-only allowlist. Prefix matching would widen it to anything sharing
      -- those leading tokens.
      assert.is_truthy(bash.allows("mise run test", TEST_COMMAND), "the configured test command must run")

      all_refused({
        "mise run format",
        "mise run test; rm x",
        "mise run test && rm x",
        "mise run testing",
      }, "it is not the configured test command, it merely starts with it")
    end)

    it("refuses head-token bypasses", function()
      all_refused({
        "FOO=1 rm x",
        "/bin/rm -rf .",
        "rgx --write f",
      }, "leading assignments, an absolute path, and a longer name must not smuggle a head token past the list")
    end)

    it("refuses an empty or whitespace-only command", function()
      -- An empty command reaching a fall-through allow is the worst possible
      -- default: it is what a malformed payload degrades into.
      all_refused({ "", "   ", "\t", "\n" }, "an empty command must refuse rather than fall through to allow")
    end)

    it("takes the test command per call rather than as a module constant", function()
      -- Driven with two different values in one spec run, which a module-level
      -- constant makes impossible. t-5 threads the value it read from the
      -- session record through to here, so the value that governs must be the
      -- one passed in.
      assert.is_truthy(bash.allows("mise run test", "mise run test"), "the supplied test command must match")
      assert.is_falsy(bash.allows("mise run test", "just check"), "a different test command must not match")
      assert.is_truthy(bash.allows("just check", "just check"), "the supplied test command must match")
    end)

    it("disables the test-command allowance entirely when it is nil", function()
      -- Not "allows everything" and not "raises": a session with no configured
      -- test command simply has no test-command hole. Raising here would take
      -- down the hook, and a hook that crashes is treated as allow.
      assert.has_no.errors(function()
        bash.allows("mise run test", nil)
      end)

      assert.is_falsy(bash.allows("mise run test", nil), "a nil test command must not allow the test command")
      assert.is_truthy(
        bash.allows("rg -n pat lua/", nil),
        "a nil test command disables only its own allowance, not the rest of the allowlist"
      )
    end)

    describe("test_commands list", function()
      -- The session's test commands runnable in this project (plain entries
      -- and entries scoped here), alongside opts.test_command. Each is the
      -- same whole-command hole the single test command is.
      local TEST_COMMANDS = { "make check" }

      it("allows test_command and every test_commands entry, each matched whole and trimmed (c-2)", function()
        assert.is_truthy(bash.allows("mise run test", TEST_COMMAND, nil, TEST_COMMANDS))
        assert.is_truthy(bash.allows("make check", TEST_COMMAND, nil, TEST_COMMANDS))
        assert.is_truthy(bash.allows("  make check ", TEST_COMMAND, nil, { " make check\t" }))
        assert.is_falsy(bash.allows("make check", TEST_COMMAND), "without the list, make check is not allowed")
      end)

      it("never widens a test_commands entry to a chain or a prefix", function()
        for _, command in ipairs({ "make check; rm -rf x", "make check && rm x", "make check-all", "make" }) do
          assert.is_falsy(
            bash.allows(command, TEST_COMMAND, nil, TEST_COMMANDS),
            ("%q is not a test_commands entry"):format(command)
          )
        end
      end)

      it("ignores non-string entries and a non-table list rather than raising", function()
        assert.has_no.errors(function()
          bash.allows("make check", nil, nil, "make check")
          bash.allows("make check", nil, nil, { 42, false, "make check" })
        end)
        assert.is_falsy(bash.allows("make check", nil, nil, "make check"))
        assert.is_truthy(bash.allows("make check", nil, nil, { 42, false, "make check" }))
        assert.is_falsy(bash.allows("", nil, nil, { "" }), "an empty entry never makes an empty command runnable")
      end)
    end)

    describe("bash_allow additions", function()
      it("allows a command whose head is only present in bash_allow.heads", function()
        local bash_allow = { heads = { "jq" } }

        assert.is_falsy(bash.allows("jq .", TEST_COMMAND), "jq is not a hardcoded default")
        assert.is_truthy(bash.allows("jq .", TEST_COMMAND, bash_allow), "bash_allow.heads must extend the allowlist")
      end)

      it("allows 'git <subcommand>' when the subcommand is only present in bash_allow.git_subcommands", function()
        local bash_allow = { git_subcommands = { "stash" } }

        assert.is_falsy(bash.allows("git stash", TEST_COMMAND), "stash is not a hardcoded default")
        assert.is_truthy(
          bash.allows("git stash", TEST_COMMAND, bash_allow),
          "bash_allow.git_subcommands must extend the allowlist"
        )
      end)

      it("still allows a hardcoded default when bash_allow omits it (additive, never replacing)", function()
        local bash_allow = { heads = { "jq" } }

        assert.is_truthy(
          bash.allows("git status", TEST_COMMAND, bash_allow),
          "bash_allow must add to the defaults, never replace them"
        )
      end)
    end)
  end)

  describe("read-only heads and their write-capable options", function()
    it("refuses a newline anywhere, since it chains commands like ;", function()
      -- The segment splitter never split on newlines, so `git status\nrm x`
      -- used to read as one allowlisted `git status` segment.
      all_refused({ "git status\nrm -rf lua", "ls\r\nrm x", "rg x lua/\ntouch y" }, "a newline ends a command")
    end)

    it("allows grep and find, but not find's writing or executing actions", function()
      all_allowed({ "grep -rn pat lua/", "find . -name '*.lua'", "find .dross -type f" }, "read-only search")
      all_refused({
        "find . -delete",
        'find . "-delete"',
        "find . -exec rm {} +",
        "find . -execdir rm {} +",
        "find . -ok rm {} ;",
        "find . -fprint out",
        "find . -fls out",
      }, "the find action writes or runs a command")
    end)

    it("refuses rg --pre and git --output, which run a command or write a file", function()
      all_refused({
        "rg --pre rm x lua/",
        "rg --pre=rm x lua/",
        "git diff --output=x",
        "git log --output x",
      }, "the option runs a command or writes a file")
    end)

    it("allows git symbolic-ref only in its one-argument read form", function()
      all_allowed(
        { "git symbolic-ref HEAD", "git symbolic-ref --short HEAD", "git symbolic-ref -q HEAD" },
        "reads a ref"
      )
      all_refused({
        "git symbolic-ref HEAD refs/heads/x",
        "git symbolic-ref -d HEAD",
        "git symbolic-ref --delete HEAD",
        "git symbolic-ref -m msg HEAD refs/heads/x",
      }, "the form writes or deletes a ref")
    end)
  end)

  describe("evaluate", function()
    it("names the rule that refused the command", function()
      assert.are.equal("output redirection (>) writes a file", bash.evaluate("ls > x").rule)
      assert.are.equal("rm is not on the read-only shell allowlist", bash.evaluate("rm x").rule)
      assert.are.equal("git commit is not a read-only git subcommand", bash.evaluate("git commit -m x").rule)
      assert.are.equal("find -delete deletes files", bash.evaluate("find . -delete").rule)
      assert.are.equal("dross execute is driver-only", bash.evaluate("dross execute begin x").rule)
    end)

    it("refuses a non-string command rather than raising", function()
      assert.has_no.errors(function()
        bash.evaluate(nil, TEST_COMMAND)
      end)
      assert.is_false(bash.evaluate(nil, TEST_COMMAND).allow)
    end)

    it("sends dross to the dross policy even when bash_allow lists dross as a head", function()
      local bash_allow = { heads = { "dross" } }
      assert.is_falsy(bash.allows("dross execute begin x", TEST_COMMAND, bash_allow))
      assert.is_falsy(bash.allows("dross rule show; rm x", TEST_COMMAND, bash_allow))
    end)
  end)

  describe("effective_allowlist", function()
    it("returns defaults only when bash_allow is nil", function()
      local allowlist = bash.effective_allowlist(nil)

      assert.is_true(allowlist.heads.rg)
      assert.is_true(allowlist.git_subcommands.status)
      assert.is_nil(allowlist.heads.jq)
    end)

    it("merges hardcoded defaults with bash_allow additions", function()
      local allowlist = bash.effective_allowlist({ heads = { "jq" }, git_subcommands = { "stash" } })

      assert.is_true(allowlist.heads.rg, "hardcoded defaults survive the merge")
      assert.is_true(allowlist.heads.jq, "the addition is present")
      assert.is_true(allowlist.git_subcommands.status, "hardcoded defaults survive the merge")
      assert.is_true(allowlist.git_subcommands.stash, "the addition is present")
    end)
  end)

  -- Enumeration for the prompt context (t-2): listings built from the same
  -- tables the matchers read, so what Claude is told it may run is what the
  -- hook lets it run. Policy is unchanged; these only read it out.
  describe("enumeration", function()
    local dross_policy = require("codriver.hook.dross_policy")

    local function expand(calls)
      local out = {}
      for _, group in ipairs(calls.groups) do
        table.insert(out, "dross " .. group)
      end
      for group, verbs in pairs(calls.verbs) do
        for _, verb in ipairs(verbs) do
          table.insert(out, ("dross %s %s"):format(group, verb))
        end
      end
      return out
    end

    it("allowed_calls(): every whole group and per-verb call passes both matchers", function()
      local calls = expand(dross_policy.allowed_calls())
      assert.is_true(#calls > 20, "expected the full planning surface")
      for _, command in ipairs(calls) do
        assert.is_true(dross_policy.evaluate(command).allow, command .. " is listed but dross_policy refuses it")
        assert.is_true(bash.evaluate(command, TEST_COMMAND).allow, command .. " is listed but bash refuses it")
      end
    end)

    it("allowed_calls() contains no driver-only group or verb", function()
      local listed = {}
      for _, command in ipairs(expand(dross_policy.allowed_calls())) do
        listed[command] = true
      end
      for _, command in ipairs({
        "dross execute",
        "dross gate",
        "dross trust",
        "dross quick",
        "dross review",
        "dross task status",
        "dross task next",
        "dross changes record",
        "dross env set",
        "dross remote grant",
      }) do
        assert.is_nil(listed[command], command .. " must never be listed as runnable")
      end
      local driver_only = expand(dross_policy.driver_only())
      assert.is_true(#driver_only > 0)
      for _, command in ipairs(driver_only) do
        assert.is_nil(listed[command], command .. " is both driver-only and listed")
        assert.is_false(dross_policy.evaluate(command .. " x").allow, command .. " must be refused")
      end
    end)

    it("driver_only() names every refused group and deny verb", function()
      local driver_only = dross_policy.driver_only()
      for _, group in ipairs({ "execute", "gate", "trust", "quick", "review" }) do
        local found = false
        for _, g in ipairs(driver_only.groups) do
          found = found or g == group
        end
        assert.is_true(found, group)
      end
      assert.are.same({ "check", "dispatch", "next", "status" }, driver_only.verbs.task)
      assert.are.same({ "record" }, driver_only.verbs.changes)
      assert.is_nil(driver_only.verbs.phase, "phase has no deny verbs")
    end)

    it("no per-verb group appears as a whole group", function()
      local groups = {}
      for _, group in ipairs(dross_policy.allowed_calls().groups) do
        groups[group] = true
      end
      for _, group in ipairs({ "phase", "task", "changes", "stack", "env", "remote" }) do
        assert.is_nil(groups[group], group .. " is decided per verb and must not be listed bare")
        assert.is_table(dross_policy.allowed_calls().verbs[group], group .. " verbs must be listed")
      end
    end)

    it("runnable_examples(): never bare git, one git <sub> per allowed subcommand, each passing evaluate", function()
      local bash_allow = { git_subcommands = { "stash" } }
      local examples = bash.runnable_examples(TEST_COMMAND, bash_allow)
      local listed = {}
      for _, command in ipairs(examples) do
        assert.are_not.equal("git", command)
        assert.is_nil(listed[command], command .. " listed twice")
        listed[command] = true
        assert.is_true(bash.evaluate(command, TEST_COMMAND, bash_allow).allow, command)
      end
      for sub in pairs(bash.effective_allowlist(bash_allow).git_subcommands) do
        assert.is_true(listed["git " .. sub], "git " .. sub .. " missing")
      end
      for _, head in ipairs({ "rg", "grep", "find", "ls", "cat", "head", "wc" }) do
        assert.is_true(listed[head], head .. " missing")
      end
      assert.are.equal(TEST_COMMAND, examples[#examples], "the test command appears verbatim")
    end)

    it('runnable_examples(): bash_allow heads {"jq", "a;b"} lists jq but not a;b', function()
      local examples = bash.runnable_examples(nil, { heads = { "jq", "a;b" } })
      local listed = {}
      for _, command in ipairs(examples) do
        listed[command] = true
      end
      assert.is_true(listed.jq)
      assert.is_nil(listed["a;b"])
      assert.is_nil(listed.a)
    end)

    it("runnable_examples(): lists every test_commands entry once and never an elsewhere one", function()
      -- Shaped like a published session: test_commands already holds
      -- opts.test_command (merged in as a plain entry); elsewhere holds a
      -- command scoped only to other projects, which is never passed in.
      local session = {
        test_command = TEST_COMMAND,
        test_commands = { TEST_COMMAND, "make check", "just lint" },
        test_commands_elsewhere = { "cargo test" },
      }
      local examples = bash.runnable_examples(session.test_command, nil, session.test_commands)
      local listed = {}
      for _, command in ipairs(examples) do
        assert.is_nil(listed[command], command .. " listed twice")
        listed[command] = true
        assert.is_true(bash.evaluate(command, session.test_command, nil, session.test_commands).allow, command)
      end
      for _, command in ipairs(session.test_commands) do
        assert.is_true(listed[command], command .. " missing")
      end
      for _, command in ipairs(session.test_commands_elsewhere) do
        assert.is_nil(listed[command], command .. " is scoped elsewhere and must not be listed")
      end
    end)

    it("runnable_examples(): no test command listed when none is configured", function()
      for _, command in ipairs(bash.runnable_examples(nil, nil)) do
        assert.are_not.equal(TEST_COMMAND, command)
      end
    end)

    it("forbidden_options(head) is the matcher's table, and find -exec is still refused", function()
      assert.are.same({
        { "-delete", "find -delete deletes files" },
        { "-exec", "find -exec/-execdir runs a command per file" },
        { "-ok", "find -ok/-okdir runs a command per file" },
        { "-fprint", "find -fprint/-fprint0/-fprintf writes a file" },
        { "-fls", "find -fls writes a file" },
      }, bash.forbidden_options("find"))
      assert.are.same({ { "--pre", "rg --pre runs a command per file" } }, bash.forbidden_options("rg"))
      assert.are.same({ { "--output", "git --output writes a file" } }, bash.forbidden_options("git"))
      assert.is_nil(bash.forbidden_options("ls"))

      -- A copy: mutating it cannot loosen the matcher.
      bash.forbidden_options("find")[2][1] = "-nothing"
      assert.is_false(bash.evaluate("find . -exec rm {} \\;", TEST_COMMAND).allow)
      for _, entry in ipairs(bash.forbidden_options("find")) do
        assert.is_false(bash.evaluate("find . " .. entry[1] .. " x", TEST_COMMAND).allow, entry[1])
      end
    end)
  end)
end)
