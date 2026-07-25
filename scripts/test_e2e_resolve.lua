-- M7 exit criterion: resolve a real multi-conflict merge end to end.
--
-- Builds an actual git repo with a real `git merge` conflict (two
-- separate, non-adjacent conflicting hunks), drives mergetool.resolve()
-- through it exactly the way a user would (keymap to accept one side,
-- a hand-edit for the other), saves, and checks the working tree and the
-- git index afterward.
--
-- Run with: nvim --headless -u NONE -l scripts/test_e2e_resolve.lua

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local failures = 0
local function check(cond, msg)
	if not cond then
		failures = failures + 1
		io.stderr:write("FAIL: " .. msg .. "\n")
	end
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

-- 1. Build a repo with a real, multi-conflict merge.
local repo = vim.fn.tempname()
vim.fn.mkdir(repo, "p")
git({ "init", "-q" }, repo)
git({ "config", "user.email", "test@test.com" }, repo)
git({ "config", "user.name", "Test" }, repo)
git({ "symbolic-ref", "HEAD", "refs/heads/base" }, repo)

local base_text = "top\nA\nmid1\nmid2\nB\nbottom\n"
write_file(repo .. "/f.txt", base_text)
git({ "add", "f.txt" }, repo)
git({ "commit", "-q", "-m", "base" }, repo)

git({ "checkout", "-q", "-b", "ours" }, repo)
write_file(repo .. "/f.txt", "top\nOURS_A\nmid1\nmid2\nOURS_B\nbottom\n")
git({ "commit", "-q", "-am", "ours" }, repo)

git({ "checkout", "-q", "base" }, repo)
git({ "checkout", "-q", "-b", "theirs" }, repo)
write_file(repo .. "/f.txt", "top\nTHEIRS_A\nmid1\nmid2\nTHEIRS_B\nbottom\n")
git({ "commit", "-q", "-am", "theirs" }, repo)

git({ "checkout", "-q", "ours" }, repo)
local merge_ok = pcall(git, { "merge", "-q", "theirs" }, repo)
check(not merge_ok, "git merge should fail with a conflict")
check(git({ "status", "--short" }, repo):match("^UU f%.txt"), "f.txt should be unmerged after the conflicting merge")

-- 2. Drive the plugin exactly as a user would.
local resolve = require("mergetool.resolve")
local state = resolve.resolve("f.txt", repo)

check(#state.session:unresolved_conflicts() == 2, "expected exactly 2 unresolved conflicts at open")

local conflict_regions = {}
for idx, region in ipairs(state.regions) do
	if region.kind == "conflict" then
		table.insert(conflict_regions, idx)
	end
end
check(#conflict_regions == 2, "expected exactly 2 conflict regions, got " .. #conflict_regions)

-- Accept "ours" for the first conflict via the real keymap, from the
-- center window, the way a user actually would.
local first_range = state.session:result_range(conflict_regions[1])
vim.api.nvim_set_current_win(state.windows.center)
vim.api.nvim_win_set_cursor(state.windows.center, { first_range.start + 1, 0 })
vim.cmd("normal co")

check(
	not vim.tbl_contains(state.session:unresolved_conflicts(), conflict_regions[1]),
	"first conflict should be resolved after the co keymap"
)
do
	local lines = vim.api.nvim_buf_get_lines(state.buffers.center, first_range.start, first_range.start + 1, false)
	check(lines[1] == "OURS_A", "first conflict's line should now read OURS_A, got " .. tostring(lines[1]))
end

-- Hand-edit the second conflict directly, the way a manual resolution
-- would happen, without ever calling decide().
local second_range = state.session:result_range(conflict_regions[2])
vim.api.nvim_buf_set_lines(state.buffers.center, second_range.start, second_range["end"], false, { "MANUAL_B" })

check(state.session:is_dirty(conflict_regions[2]), "second conflict should be marked dirty after a manual edit")
check(
	vim.tbl_isempty(state.session:unresolved_conflicts()),
	"no conflicts should remain unresolved after accept + manual edit"
)

-- 3. Save, and confirm the write + git add pipeline actually ran.
vim.api.nvim_buf_call(state.buffers.center, function()
	vim.cmd("write")
end)

local expected = "top\nOURS_A\nmid1\nmid2\nMANUAL_B\nbottom\n"
local f = assert(io.open(repo .. "/f.txt", "rb"))
local on_disk = f:read("a")
f:close()
check(
	on_disk == expected,
	"on-disk file mismatch\n  expected: " .. vim.inspect(expected) .. "\n  got:      " .. vim.inspect(on_disk)
)

local unmerged = git({ "ls-files", "-u" }, repo)
check(unmerged == "", "git should report no more unmerged stages, got: " .. unmerged)

local staged = git({ "diff", "--cached", "--name-only" }, repo)
check(staged:match("f%.txt"), "f.txt should be staged after save, `git diff --cached --name-only` gave: " .. staged)

local status = git({ "status", "--short" }, repo)
check(not status:match("^UU"), "git status should no longer show f.txt as unmerged: " .. status)

if failures == 0 then
	print("OK: resolved a real 2-conflict merge end to end (keymap decide + manual edit + write + git add)")
	os.exit(0)
else
	io.stderr:write(failures .. " check(s) failed\n")
	os.exit(1)
end
