-- Shared navigator-write path corpus: one project, one Claude config dir, one
-- fake filesystem, and every path the write branch has to tell apart.
--
-- A plain module, not a _spec: requiring it registers no describe block.
-- hook_decision_spec draws its bijection paths from here, and the prompt
-- context spec checks that every path decide() allows here is rendered.

local M = {}

M.ROOT = "/repo"
M.CONFIG = "/home/u/.claude"
M.PROJECTS = M.CONFIG .. "/projects"
M.SLUG_DIR = M.PROJECTS .. "/-repo"
M.TRANSCRIPT = M.SLUG_DIR .. "/abc.jsonl"
M.MEMORY = M.SLUG_DIR .. "/memory"
M.WRITE_ALLOW = { "notes" }
-- The message inbox of the folder the session's Neovim serves (session().project_dir).
M.INBOX = M.ROOT .. "/.codriver_messages"

-- The fake filesystem's symlinks: a path maps to its realpath answer, false
-- for a dangling link. Every other path does not exist (nil), so it resolves
-- lexically, as a file the Write tool would create.
M.LINKS = {
  [M.ROOT .. "/notes/link"] = "/elsewhere",
  [M.ROOT .. "/notes/dangling"] = false,
  [M.MEMORY .. "/link"] = M.ROOT,
  [M.INBOX .. "/link"] = "/elsewhere",
}

---@param p string
---@return string|false|nil
function M.realpath(p)
  return M.LINKS[p]
end

function M.session()
  return { live = true, role = "navigator", write_allow = { "notes" }, project_dir = M.ROOT }
end

function M.ctx()
  return { project_root = M.ROOT, cwd = M.ROOT, transcript_path = M.TRANSCRIPT, realpath = M.realpath }
end

-- { path, allow, why }: path as the write tool sends it (relative ones are
-- taken from ctx.cwd), allow the navigator verdict under session() + ctx().
M.paths = {
  { M.MEMORY .. "/x.md", true, "this project's memory directory" },
  { M.MEMORY .. "/sub/deep.md", true, "a new subdirectory of memory/" },
  { M.ROOT .. "/.dross/phases/p/spec.toml", true, ".dross/ planning file" },
  { ".dross/handoff.md", true, ".dross/ relative" },
  { "notes", true, "the write_allow entry itself" },
  { "notes/todo.md", true, "under write_allow, relative" },
  { M.ROOT .. "/notes/todo.md", true, "under write_allow, absolute" },
  { "notes/sub/x.md", true, "nested under write_allow" },
  { M.INBOX .. "/20261204T101500-0001.md", true, "a message in the inbox, absolute" },
  { ".codriver_messages/20261204T101500-0001.md", true, "a message in the inbox, relative" },
  { M.INBOX .. "/replies/x.md.reply.md", true, "a reply file in the inbox's replies/" },

  { M.MEMORY .. "/../abc.jsonl", false, "the transcript beside memory/" },
  { M.PROJECTS .. "/-other/memory/x.md", false, "another project's memory directory" },
  { M.SLUG_DIR .. "/memoryx/y", false, "segment boundary on memory/" },
  { M.MEMORY .. "/../../settings.json", false, ".. out of the projects dir" },
  { M.CONFIG .. "/settings.json", false, "Claude settings" },
  { M.CONFIG .. "/projects/-repo", false, "the slug dir itself" },
  { M.MEMORY, false, "memory/ itself is a directory, not a write target" },
  { M.MEMORY .. "/link/x", false, "symlink under memory/ into the repo" },
  { "lua/x.lua", false, "project code, relative" },
  { M.ROOT .. "/lua/x.lua", false, "project code, absolute" },
  { "notes/../lua/x.lua", false, ".. out of write_allow" },
  { "notes/link/x", false, "symlink under write_allow pointing elsewhere" },
  { "notes/dangling/x", false, "dangling symlink under write_allow" },
  { "notes-leak/x", false, "segment boundary on write_allow" },
  { ".dross", false, ".dross itself" },
  { ".dross/gate/green.json", false, "gate results" },
  { ".dross/GATE/green.json", false, "gate results, other case" },
  { ".dross/local.toml", false, "consent grants" },
  { ".dross/LOCAL.TOML", false, "consent grants, other case" },
  { ".dross/../lua/x.lua", false, ".. out of .dross/" },
  { M.INBOX, false, "the inbox folder itself" },
  { ".codriver_messages/../src/a.lua", false, ".. out of the inbox" },
  { ".codriver_messages/link/x", false, "symlink under the inbox pointing elsewhere" },
  { M.ROOT .. "/.codriver_messages-evil/x.md", false, "segment boundary on the inbox" },
}

return M
