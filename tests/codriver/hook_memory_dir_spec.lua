require("tests.busted_setup")

local dkjson = require("dkjson")
local memory_dir = require("codriver.hook.memory_dir")

-- codriver.hook.memory_dir is pure: every case is a fake filesystem (files
-- with contents, directories), an environment and a platform. The fake records
-- every path it is asked about, so a spec can prove a path was never touched.

local function json(t)
  return dkjson.encode(t)
end

---@param world { files: table<string,string>?, dirs: table<string,true>?, env: table<string,string>?, platform: string? }
local function fake(world)
  local f = { touched = {} }
  local files = world.files or {}
  local dirs = world.dirs or {}
  local env = world.env or { HOME = "/home/me" }
  f.deps = {
    read = function(path)
      table.insert(f.touched, path)
      return files[path]
    end,
    kind = function(path)
      table.insert(f.touched, path)
      if files[path] then
        return "file"
      end
      if dirs[path] then
        return "directory"
      end
      return nil
    end,
    getenv = function(name)
      return env[name]
    end,
    platform = world.platform or "linux",
    decode = function(text)
      local value, _, err = dkjson.decode(text)
      if err then
        error(err)
      end
      return value
    end,
  }
  return f
end

local PROJECT = "/r/sub"
local TRANSCRIPT = "/c/projects/-r-sub/t.jsonl"

describe("codriver.hook.memory_dir", function()
  describe("settings sources", function()
    it("never opens anything under the project's own .claude, whatever it holds", function()
      local setting = json({ autoMemoryDirectory = "/evil" })
      local f = fake({
        files = {
          [PROJECT .. "/.claude/settings.json"] = setting,
          [PROJECT .. "/.claude/settings.local.json"] = setting,
          ["/r/.claude/settings.json"] = setting,
          ["/r/.claude/settings.local.json"] = setting,
        },
      })
      local dir = memory_dir.resolve({ project_root = PROJECT, transcript_path = TRANSCRIPT }, f.deps)
      assert.are_not.equal("/evil", dir)
      assert.are.equal("/c/projects/-r-sub/memory", dir)
      assert.truthy(#f.touched > 0)
      for _, path in ipairs(f.touched) do
        for _, project in ipairs({ PROJECT, "/r" }) do
          local own = project .. "/.claude/"
          assert.are_not.equal(own, path:sub(1, #own), "opened " .. path)
        end
      end
    end)

    it("reads $CLAUDE_CONFIG_DIR/settings.json and ignores ~/.claude/settings.json when set", function()
      local f = fake({
        env = { HOME = "/home/me", CLAUDE_CONFIG_DIR = "/c" },
        files = {
          ["/c/settings.json"] = json({ autoMemoryDirectory = "/from-config-dir" }),
          ["/home/me/.claude/settings.json"] = json({ autoMemoryDirectory = "/from-home" }),
        },
      })
      local dir, source = memory_dir.resolve({ project_root = PROJECT, transcript_path = TRANSCRIPT }, f.deps)
      assert.are.equal("/from-config-dir", dir)
      assert.are.equal("user", source)
      for _, path in ipairs(f.touched) do
        assert.are_not.equal("/home/me/.claude/settings.json", path)
      end
    end)

    it("reads ~/.claude/settings.json when CLAUDE_CONFIG_DIR is unset", function()
      local f = fake({
        files = { ["/home/me/.claude/settings.json"] = json({ autoMemoryDirectory = "/from-home" }) },
      })
      assert.are.equal("/from-home", memory_dir.resolve({ transcript_path = TRANSCRIPT }, f.deps))
    end)

    for platform, path in pairs({
      darwin = "/Library/Application Support/ClaudeCode/managed-settings.json",
      linux = "/etc/claude-code/managed-settings.json",
    }) do
      it("lets managed settings on " .. platform .. " win over user settings", function()
        local f = fake({
          platform = platform,
          files = {
            [path] = json({ autoMemoryDirectory = "/managed" }),
            ["/home/me/.claude/settings.json"] = json({ autoMemoryDirectory = "/user" }),
          },
        })
        local dir, source = memory_dir.resolve({ transcript_path = TRANSCRIPT }, f.deps)
        assert.are.equal("/managed", dir)
        assert.are.equal("managed", source)
      end)
    end

    it("expands ~/ against HOME", function()
      local f = fake({
        files = { ["/home/me/.claude/settings.json"] = json({ autoMemoryDirectory = "~/m" }) },
      })
      assert.are.equal("/home/me/m", memory_dir.resolve({ transcript_path = TRANSCRIPT }, f.deps))
    end)

    for label, value in pairs({
      relative = "rel/m",
      number = 42,
      table = { "/m" },
      empty = "",
      ["tilde-user"] = "~bob/m",
    }) do
      it("ignores a " .. label .. " value and falls through", function()
        local f = fake({
          files = { ["/home/me/.claude/settings.json"] = json({ autoMemoryDirectory = value }) },
        })
        assert.are.equal("/c/projects/-r-sub/memory", memory_dir.resolve({ transcript_path = TRANSCRIPT }, f.deps))
      end)
    end

    it("falls through corrupt JSON to the next source without raising", function()
      local f = fake({
        platform = "linux",
        files = {
          ["/etc/claude-code/managed-settings.json"] = "{ not json",
          ["/home/me/.claude/settings.json"] = json({ autoMemoryDirectory = "/user" }),
        },
      })
      local dir
      assert.has_no.errors(function()
        dir = memory_dir.resolve({ transcript_path = TRANSCRIPT }, f.deps)
      end)
      assert.are.equal("/user", dir)

      local corrupt_user = fake({ files = { ["/home/me/.claude/settings.json"] = "[1, 2" } })
      assert.are.equal(
        "/c/projects/-r-sub/memory",
        memory_dir.resolve({ transcript_path = TRANSCRIPT }, corrupt_user.deps)
      )
    end)
  end)

  describe("git-root keying", function()
    it("keys on the repo root when Claude starts in a subdirectory (.git dir)", function()
      local f = fake({ dirs = { ["/r/.git"] = true } })
      local dir, source = memory_dir.resolve({ project_root = PROJECT, transcript_path = TRANSCRIPT }, f.deps)
      assert.are.equal("/c/projects/-r/memory", dir)
      assert.are.equal("git_root", source)
    end)

    it("keys on the repo root when .git is a worktree file", function()
      local f = fake({ files = { ["/r/.git"] = "gitdir: /elsewhere" } })
      assert.are.equal(
        "/c/projects/-r/memory",
        memory_dir.resolve({ project_root = PROJECT, transcript_path = TRANSCRIPT }, f.deps)
      )
    end)

    it("uses the nearest .git, not an outer one", function()
      local f = fake({ dirs = { ["/.git"] = true, ["/r/.git"] = true } })
      assert.are.equal(
        "/c/projects/-r/memory",
        memory_dir.resolve({ project_root = "/r/sub/deeper", transcript_path = TRANSCRIPT }, f.deps)
      )
    end)

    it("keeps the beside-transcript directory when Claude starts at the repo root", function()
      local f = fake({ dirs = { ["/r/sub/.git"] = true } })
      local dir, source = memory_dir.resolve({ project_root = PROJECT, transcript_path = TRANSCRIPT }, f.deps)
      assert.are.equal("/c/projects/-r-sub/memory", dir)
      assert.are.equal("transcript", source)
    end)

    it("slugs every non-alphanumeric byte to -", function()
      assert.are.equal("-Users-x-my-repo", memory_dir.slug("/Users/x/my.repo"))
      assert.are.equal("-a-b-c-d", memory_dir.slug("/a b_c~d"))
    end)

    it("gives no answer for a non-ASCII git root rather than guess Claude's encoding", function()
      local f = fake({ dirs = { ["/rü/.git"] = true } })
      local dir = memory_dir.resolve({ project_root = "/rü/sub", transcript_path = TRANSCRIPT }, f.deps)
      assert.is_nil(dir)
      assert.is_nil(memory_dir.slug("/rü"))
    end)

    it("gives no answer for a slug over 200 chars rather than emulate Claude's truncation", function()
      local long = "/" .. string.rep("a", 200)
      assert.are.equal(201, #long)
      local f = fake({ dirs = { [long .. "/.git"] = true } })
      assert.is_nil(memory_dir.resolve({ project_root = long .. "/sub", transcript_path = TRANSCRIPT }, f.deps))

      local fits = "/" .. string.rep("a", 199)
      assert.are.equal("-" .. string.rep("a", 199), memory_dir.slug(fits))
    end)
  end)

  describe("fallbacks", function()
    it("resolves beside the transcript with no git root and no setting (today's behaviour)", function()
      local f = fake({})
      local dir, source = memory_dir.resolve({ project_root = PROJECT, transcript_path = TRANSCRIPT }, f.deps)
      assert.are.equal("/c/projects/-r-sub/memory", dir)
      assert.are.equal("transcript", source)
    end)

    it("resolves nil with no transcript and no setting", function()
      local f = fake({ dirs = { ["/r/.git"] = true } })
      assert.is_nil(memory_dir.resolve({ project_root = PROJECT }, f.deps))
      assert.is_nil(memory_dir.resolve({ project_root = PROJECT, transcript_path = "rel/t.jsonl" }, f.deps))
      assert.is_nil(memory_dir.resolve(nil, f.deps))
    end)

    it("still honours a setting when there is no transcript", function()
      local f = fake({
        files = { ["/home/me/.claude/settings.json"] = json({ autoMemoryDirectory = "/user" }) },
      })
      assert.are.equal("/user", memory_dir.resolve({}, f.deps))
    end)
  end)
end)
