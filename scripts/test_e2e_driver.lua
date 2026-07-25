-- Real `git mergetool` invocation, end to end: this builds an actual git
-- repo with a real conflict, configures `mergetool.mergetool.cmd` to run
-- an entry script through nvim's `-l` mode (args land in the global `arg`
-- table, same convention as a standalone `lua` interpreter) - not a direct
-- call into driver.lua - so the env-var substitution, trustExitCode
-- wiring, and git's own staging behavior are all exercised for real. The
-- entry script itself stands in for a human: one version resolves
-- everything and saves, the other just quits.
--
-- Run with: nvim --headless -u NONE -l scripts/test_e2e_driver.lua

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")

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

local function try_git(args, cwd)
	local cmd = { "git", "-C", cwd }
	vim.list_extend(cmd, args)
	-- A generous but bounded timeout: if the configured mergetool cmd ever
	-- hangs (e.g. a future change accidentally drops --headless and nvim
	-- blocks trying to attach a tty), fail loudly instead of hanging the
	-- whole test suite. wait() returns nil (not a result table) on timeout.
	return vim.system(cmd, { text = true }):wait(15000) or { code = -1, stderr = "timed out" }
end

local function write_file(path, content)
	local f = assert(io.open(path, "wb"))
	f:write(content)
	f:close()
end

local function read_file(path)
	local f = assert(io.open(path, "rb"))
	local content = f:read("a")
	f:close()
	return content
end

--- Builds a repo with a single conflicting file `f.txt` and leaves it
--- checked out on `ours` with the conflicting merge already attempted.
local function build_conflicted_repo()
	local repo = vim.fn.tempname()
	vim.fn.mkdir(repo, "p")
	git({ "init", "-q" }, repo)
	git({ "config", "user.email", "test@test.com" }, repo)
	git({ "config", "user.name", "Test" }, repo)
	git({ "symbolic-ref", "HEAD", "refs/heads/base" }, repo)

	write_file(repo .. "/f.txt", "top\nA\nbottom\n")
	git({ "add", "f.txt" }, repo)
	git({ "commit", "-q", "-m", "base" }, repo)

	git({ "checkout", "-q", "-b", "ours" }, repo)
	write_file(repo .. "/f.txt", "top\nOURS_A\nbottom\n")
	git({ "commit", "-q", "-am", "ours" }, repo)

	git({ "checkout", "-q", "base" }, repo)
	git({ "checkout", "-q", "-b", "theirs" }, repo)
	write_file(repo .. "/f.txt", "top\nTHEIRS_A\nbottom\n")
	git({ "commit", "-q", "-am", "theirs" }, repo)

	git({ "checkout", "-q", "ours" }, repo)
	try_git({ "merge", "-q", "theirs" }, repo)
	return repo
end

-- One persistent entry script per scenario (git needs $BASE/$LOCAL/
-- $REMOTE/$MERGED substituted at runtime, so these read them from nvim's
-- `-l`-mode `arg` table rather than having them baked in ahead of time).
local work = vim.fn.tempname()
vim.fn.mkdir(work, "p")

local function write_entry(name, body)
	local path = work .. "/entry_" .. name .. ".lua"
	write_file(
		path,
		string.format(
			[[
package.path = %q .. "/lua/?.lua;" .. %q .. "/lua/?/init.lua;" .. package.path
package.cpath = %q .. "/target/debug/lib?.so;" .. package.cpath
local state = require("mergetool.driver").run(arg[1], arg[2], arg[3], arg[4])
%s
]],
			root,
			root,
			root,
			body
		)
	)
	return path
end

local resolve_entry = write_entry(
	"resolve",
	[[
local interactive = require("mergetool.interactive")
for _, idx in ipairs(state.session:unresolved_conflicts()) do
	interactive._apply_decision(state, idx, "ours")
end
vim.api.nvim_buf_call(state.buffers.center, function()
	vim.cmd("write")
end)
vim.cmd("quitall")
]]
)

local quit_entry = write_entry("quit", [[vim.cmd("quitall")]])

--- Configures `mergetool.mergetool` in `repo` to run `entry_script` via
--- `nvim -l`, with git's own $BASE/$LOCAL/$REMOTE/$MERGED substitution
--- passed through as trailing arguments (no shell-quoting-inside-Lua-
--- inside-shell nesting to get wrong that way). --headless is test-only —
--- there's no human here to drive a real TUI, and plain `nvim` with no
--- controlling tty just hangs trying to attach one; README's real config
--- for interactive use omits it.
local function configure_mergetool(repo, entry_script)
	git({ "config", "merge.tool", "mergetool" }, repo)
	git({
		"config",
		"mergetool.mergetool.cmd",
		string.format('nvim --headless -u NONE -l %s "$BASE" "$LOCAL" "$REMOTE" "$MERGED"', entry_script),
	}, repo)
	git({ "config", "mergetool.mergetool.trustExitCode", "true" }, repo)
	git({ "config", "mergetool.prompt", "false" }, repo)
end

-- Case 1: the "user" resolves everything and saves. git mergetool should
-- consider f.txt resolved and stage it.
do
	local repo = build_conflicted_repo()
	configure_mergetool(repo, resolve_entry)

	local result = try_git({ "mergetool", "--no-prompt" }, repo)
	check(
		result.code == 0,
		"git mergetool should exit 0 when the conflict was resolved, stderr: " .. (result.stderr or "")
	)
	check(read_file(repo .. "/f.txt") == "top\nOURS_A\nbottom\n", "f.txt should contain the decided content")
	check(git({ "ls-files", "-u" }, repo) == "", "git should report no more unmerged stages")
	-- Not `git diff --cached` — here the decided resolution ("ours")
	-- legitimately equals HEAD (HEAD *is* the tip of the `ours` branch), so
	-- there'd be nothing to show staged-vs-HEAD even though f.txt is
	-- correctly resolved and staged at stage 0. `ls-files -s` checks the
	-- index directly instead.
	check(
		git({ "ls-files", "-s", "f.txt" }, repo):match("^100644 %x+ 0\t") ~= nil,
		"f.txt should be at stage 0 (resolved) in the index after a resolved git mergetool run"
	)
end

-- Case 2: the "user" quits without resolving anything. git mergetool
-- must NOT consider f.txt resolved (relies entirely on our exit code,
-- since trustExitCode=true and $MERGED never contains marker text).
do
	local repo = build_conflicted_repo()
	configure_mergetool(repo, quit_entry)

	local result = try_git({ "mergetool", "--no-prompt" }, repo)
	check(result.code ~= 0, "git mergetool should exit nonzero when nothing was resolved")
	check(git({ "ls-files", "-u" }, repo) ~= "", "f.txt should still be unmerged after an unresolved git mergetool run")
end

if failures == 0 then
	print("OK: real `git mergetool` invocation stages a resolved conflict and refuses an unresolved one")
	os.exit(0)
else
	io.stderr:write(failures .. " check(s) failed\n")
	os.exit(1)
end
