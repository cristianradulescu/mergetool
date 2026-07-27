-- Regression test for an add/add conflict: both branches create the same
-- path independently, so there's no stage-1 (base) blob in the index at
-- all. Covers two bugs found against a real repo:
--   1. git.lua used to hard-error on a missing base stage instead of
--      treating it as an empty ancestor (which is what git itself does).
--   2. When the whole file starts as a single undecided conflict (result()
--      is entirely empty before any decision), Neovim's inability to show
--      a truly empty buffer left an orphan blank line behind after `co`/
--      `ct`, since Rust's `[0, 0)` range never accounted for it.
--
-- Run with: nvim --headless -u NONE -l scripts/test_addadd_conflict.lua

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

-- 1. Build a repo with a real add/add conflict: two branches, no shared
-- ancestor commit for this path at all.
local repo = vim.fn.tempname()
vim.fn.mkdir(repo, "p")
git({ "init", "-q" }, repo)
git({ "config", "user.email", "test@test.com" }, repo)
git({ "config", "user.name", "Test" }, repo)
git({ "symbolic-ref", "HEAD", "refs/heads/base" }, repo)

write_file(repo .. "/root.txt", "unrelated\n")
git({ "add", "root.txt" }, repo)
git({ "commit", "-q", "-m", "base" }, repo)

git({ "checkout", "-q", "-b", "ours" }, repo)
write_file(repo .. "/new.txt", "ours content\n")
git({ "add", "new.txt" }, repo)
git({ "commit", "-q", "-am", "ours adds new.txt" }, repo)

git({ "checkout", "-q", "base" }, repo)
git({ "checkout", "-q", "-b", "theirs" }, repo)
write_file(repo .. "/new.txt", "theirs content\n")
git({ "add", "new.txt" }, repo)
git({ "commit", "-q", "-am", "theirs adds new.txt" }, repo)

git({ "checkout", "-q", "ours" }, repo)
local merge_ok = pcall(git, { "merge", "-q", "theirs" }, repo)
check(not merge_ok, "git merge should fail with an add/add conflict")
check(git({ "status", "--short" }, repo):match("AA new%.txt"), "new.txt should show as an add/add conflict")

-- 2. Opening it should not error (git.lua treating the missing base stage
-- as empty rather than refusing to open the conflict at all).
local resolve = require("mergetool.resolve")
local ok, state = pcall(resolve.resolve, "new.txt", repo)
check(ok, "resolve() should succeed on an add/add conflict, got: " .. tostring(state))

if ok then
	check(#state.session:unresolved_conflicts() == 1, "expected exactly 1 unresolved conflict")

	local idx
	for i, region in ipairs(state.regions) do
		if region.kind == "conflict" then
			idx = i
		end
	end
	check(idx ~= nil, "expected a conflict region")

	-- 3. Accept "theirs" and save — the whole file was one undecided
	-- conflict, so the center buffer started as Neovim's unavoidable
	-- single blank line; that placeholder must not survive as an orphan
	-- extra line in the saved file.
	require("mergetool.interactive")._apply_decision(state, idx, "theirs")
	vim.api.nvim_buf_call(state.buffers.center, function()
		vim.cmd("write")
	end)

	local expected = "theirs content\n"
	local f = assert(io.open(repo .. "/new.txt", "rb"))
	local on_disk = f:read("a")
	f:close()
	check(
		on_disk == expected,
		"on-disk file mismatch (orphan blank line?)\n  expected: "
			.. vim.inspect(expected)
			.. "\n  got:      "
			.. vim.inspect(on_disk)
	)

	local unmerged = git({ "ls-files", "-u" }, repo)
	check(unmerged == "", "git should report no more unmerged stages, got: " .. unmerged)
end

if failures == 0 then
	print("OK: add/add conflict (missing base stage) resolves without an orphan blank line")
	os.exit(0)
else
	io.stderr:write(failures .. " check(s) failed\n")
	os.exit(1)
end
