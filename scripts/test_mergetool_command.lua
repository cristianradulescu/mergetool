-- :Mergetool and stage-only-when-resolved.
--
-- 1. A save with conflicts left writes the file but must NOT `git add` it
--    (that would tell git the file is merged); the save that resolves the
--    last conflict does.
-- 2. :Mergetool with no argument resolves the current buffer's file, with
--    nvim's cwd outside the repo; running it again jumps back to the open
--    session instead of stacking a second one on the same buffer.
-- 3. :Mergetool <file>, and from a fugitive:// buffer (via FugitiveReal).
-- 4. On a file that isn't conflicted it reports an error, opens nothing.
--
-- Run with: nvim --headless -u NONE -l scripts/test_mergetool_command.lua

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
vim.cmd.source(root .. "/plugin/mergetool.lua")

local failures = 0
local function check(cond, msg)
	if not cond then
		failures = failures + 1
		io.stderr:write("FAIL: " .. msg .. "\n")
	end
end

local notifications = {}
vim.notify = function(msg, level)
	table.insert(notifications, { msg = msg, level = level })
end

local function git(args, cwd)
	local cmd = { "git", "-C", cwd }
	vim.list_extend(cmd, args)
	local result = vim.system(cmd, { text = true }):wait()
	if result.code ~= 0 then
		error("git " .. table.concat(args, " ") .. " failed: " .. (result.stderr or ""))
	end
	return result.stdout or ""
end

local function write_file(path, content)
	local f = assert(io.open(path, "wb"))
	f:write(content)
	f:close()
end

-- A repo where f.txt and g.txt both have two conflicts; clean.txt doesn't.
local repo = vim.fn.tempname()
vim.fn.mkdir(repo, "p")
git({ "init", "-q" }, repo)
git({ "config", "user.email", "test@test.com" }, repo)
git({ "config", "user.name", "Test" }, repo)
git({ "symbolic-ref", "HEAD", "refs/heads/base" }, repo)
local files = { "f.txt", "g.txt" }
for _, name in ipairs(files) do
	write_file(repo .. "/" .. name, "top\nA\nmid1\nmid2\nB\nbottom\n")
end
write_file(repo .. "/clean.txt", "clean\n")
git({ "add", "." }, repo)
git({ "commit", "-q", "-m", "base" }, repo)
for _, side in ipairs({ "ours", "theirs" }) do
	git({ "checkout", "-q", "base" }, repo)
	git({ "checkout", "-q", "-b", side }, repo)
	local tag = side:upper()
	for _, name in ipairs(files) do
		write_file(repo .. "/" .. name, ("top\n%s_A\nmid1\nmid2\n%s_B\nbottom\n"):format(tag, tag))
	end
	git({ "commit", "-q", "-am", side }, repo)
end
git({ "checkout", "-q", "ours" }, repo)
pcall(git, { "merge", "-q", "theirs" }, repo)

local function unmerged(name)
	return git({ "ls-files", "-u", "--", name }, repo) ~= ""
end

local function accept_ours(state, idx)
	local range = state.session:result_range(idx)
	vim.api.nvim_set_current_win(state.windows.center)
	vim.api.nvim_win_set_cursor(state.windows.center, { range.start + 1, 0 })
	vim.cmd("normal co")
end

local function conflict_indices(state)
	local out = {}
	for idx, region in ipairs(state.regions) do
		if region.kind == "conflict" then
			table.insert(out, idx)
		end
	end
	return out
end

-- cwd deliberately outside the repo: the command must not depend on it.
vim.cmd("cd /")

-- 1 + 2: :Mergetool on the current buffer, partial save, rerun, full save.
vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/f.txt"))
local f_buf = vim.api.nvim_get_current_buf()
vim.cmd("Mergetool")
check(#vim.api.nvim_list_tabpages() == 2, ":Mergetool should open the merge view in a new tab")
local state = require("mergetool.resolve").command() -- already open: returns the existing session
check(state and state.buffers.center == f_buf, ":Mergetool should resolve the current buffer's file")
check(#vim.api.nvim_list_tabpages() == 2, "a second :Mergetool on the same file should not open another tab")

local conflicts = conflict_indices(state)
accept_ours(state, conflicts[1])
vim.cmd("write")
check(unmerged("f.txt"), "a save with a conflict left must not stage the file")
check(
	notifications[#notifications].msg:match("not staged") ~= nil,
	"a partial save should say it didn't stage: " .. tostring(notifications[#notifications].msg)
)

vim.cmd("tabfirst")
vim.cmd("Mergetool")
check(
	vim.api.nvim_get_current_tabpage() == state.tabpage,
	":Mergetool from the original tab should jump back to the open session"
)

accept_ours(state, conflicts[2])
vim.cmd("write")
check(not unmerged("f.txt"), "the save that resolves the last conflict should stage the file")
require("mergetool.interactive").close(state)

-- 3a: :Mergetool <file>, relative to the (outside) cwd via an absolute path.
vim.cmd("Mergetool " .. vim.fn.fnameescape(repo .. "/g.txt"))
check(#vim.api.nvim_list_tabpages() == 2, ":Mergetool <file> should open the merge view")
local g_state = require("mergetool.resolve").command(repo .. "/g.txt")
check(
	g_state and vim.api.nvim_buf_get_name(g_state.buffers.center) == repo .. "/g.txt",
	":Mergetool <file> should resolve that file"
)
require("mergetool.interactive").close(g_state, { force = true })

-- 3b: from a fugitive:// buffer, resolved via FugitiveReal (stubbed here,
-- the way fugitive defines it).
vim.cmd([[
function! FugitiveReal(url) abort
  return substitute(a:url, '^fugitive://\(.\{-}\)/\.git//\x*/', '\1/', '')
endfunction
]])
local fug = vim.api.nvim_create_buf(true, false)
vim.api.nvim_buf_set_name(fug, "fugitive://" .. repo .. "/.git//2/g.txt")
vim.api.nvim_set_current_buf(fug)
vim.cmd("Mergetool")
check(#vim.api.nvim_list_tabpages() == 2, ":Mergetool from a fugitive buffer should open the real file's merge view")
g_state = require("mergetool.resolve").command(repo .. "/g.txt")
check(
	g_state and vim.api.nvim_buf_get_name(g_state.buffers.center) == repo .. "/g.txt",
	"the fugitive buffer should resolve to the worktree file"
)
require("mergetool.interactive").close(g_state, { force = true })

-- 4: not conflicted.
local before = #notifications
vim.cmd("Mergetool " .. vim.fn.fnameescape(repo .. "/clean.txt"))
check(#vim.api.nvim_list_tabpages() == 1, ":Mergetool on a clean file should open nothing")
local last = notifications[#notifications]
check(
	#notifications > before and last.level == vim.log.levels.ERROR and last.msg:match("^mergetool:") ~= nil,
	"a clean file should get a mergetool: error notification, got: " .. vim.inspect(last)
)

if failures == 0 then
	print("OK: :Mergetool (current/arg/fugitive/reuse/clean) and staging only once every conflict is resolved")
	os.exit(0)
else
	io.stderr:write(failures .. " check(s) failed\n")
	os.exit(1)
end
