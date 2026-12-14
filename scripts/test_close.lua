-- Closing the merge view from inside a long-lived nvim session (the
-- fugitive workflow): the user already has other files open in their own
-- tab, opens mergetool on a conflicted file, resolves, and closes. Only
-- the mergetool tab may go. The center buffer is the user's real file
-- buffer and stays open, so everything the session hung on it has to come
-- off, and any buffer-local mapping it shadowed has to come back.
--
-- Three passes over the same conflict:
--   1. plain `:tabclose` (not our command)  -> teardown still happens
--   2. :MergetoolClose with conflicts left  -> refused; :MergetoolClose! -> closes, nothing staged
--   3. resolve, then :MergetoolClose        -> writes, stages, closes
--
-- Run with: nvim --headless -u NONE -l scripts/test_close.lua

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

-- A repo with a real two-conflict merge, plus an unrelated file.
local repo = vim.fn.tempname()
vim.fn.mkdir(repo, "p")
git({ "init", "-q" }, repo)
git({ "config", "user.email", "test@test.com" }, repo)
git({ "config", "user.name", "Test" }, repo)
git({ "symbolic-ref", "HEAD", "refs/heads/base" }, repo)
write_file(repo .. "/f.txt", "top\nA\nmid1\nmid2\nB\nbottom\n")
write_file(repo .. "/other.txt", "unrelated\n")
git({ "add", "." }, repo)
git({ "commit", "-q", "-m", "base" }, repo)
git({ "checkout", "-q", "-b", "ours" }, repo)
write_file(repo .. "/f.txt", "top\nOURS_A\nmid1\nmid2\nOURS_B\nbottom\n")
git({ "commit", "-q", "-am", "ours" }, repo)
git({ "checkout", "-q", "base" }, repo)
git({ "checkout", "-q", "-b", "theirs" }, repo)
write_file(repo .. "/f.txt", "top\nTHEIRS_A\nmid1\nmid2\nTHEIRS_B\nbottom\n")
git({ "commit", "-q", "-am", "theirs" }, repo)
git({ "checkout", "-q", "ours" }, repo)
pcall(git, { "merge", "-q", "theirs" }, repo)

-- The user's own session: other.txt and the conflicted f.txt (as fugitive
-- would open it) side by side in tab 1, plus a buffer-local ]c of their
-- own on f.txt (the way gitsigns maps one).
vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/other.txt"))
local other_buf = vim.api.nvim_get_current_buf()
vim.cmd("vsplit " .. vim.fn.fnameescape(repo .. "/f.txt"))
local file_buf = vim.api.nvim_get_current_buf()
local user_tab = vim.api.nvim_get_current_tabpage()
local user_wins = vim.api.nvim_tabpage_list_wins(user_tab)
vim.keymap.set("n", "]c", "<cmd>let g:user_next_hunk = 1<CR>", { buffer = file_buf, desc = "user's own ]c" })

local resolve = require("mergetool.resolve")

local function open()
	local state = resolve.resolve("f.txt", repo)
	check(state.buffers.center == file_buf, "center pane should reuse the user's already-open f.txt buffer")
	check(#vim.api.nvim_list_tabpages() == 2, "mergetool should open in a second tab")
	return state
end

local function count_extmarks(buf)
	local n = 0
	for _, ns in pairs(vim.api.nvim_get_namespaces()) do
		n = n + #vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {})
	end
	return n
end

local function group_exists(name)
	return (pcall(vim.api.nvim_get_autocmds, { group = name }))
end

-- Everything that must hold after any kind of close.
local function check_closed(state, label)
	check(state.closed, label .. ": state should be marked closed")
	check(#vim.api.nvim_list_tabpages() == 1, label .. ": only the user's tab should remain")
	check(vim.api.nvim_get_current_tabpage() == user_tab, label .. ": should be back in the user's tab")
	check(
		vim.deep_equal(vim.api.nvim_tabpage_list_wins(user_tab), user_wins),
		label .. ": the user's own windows should be untouched"
	)
	check(vim.api.nvim_buf_is_loaded(other_buf), label .. ": other.txt should still be open")
	check(vim.api.nvim_buf_is_valid(file_buf), label .. ": f.txt's buffer should still be open")
	check(not vim.api.nvim_buf_is_valid(state.buffers.left), label .. ": ours scratch buffer should be wiped")
	check(not vim.api.nvim_buf_is_valid(state.buffers.right), label .. ": theirs scratch buffer should be wiped")

	check(count_extmarks(file_buf) == 0, label .. ": no signs/highlights/fillers should be left on f.txt")
	for _, prefix in ipairs({ "mergetool_scrollsync_", "mergetool_interactive_", "mergetool_close_" }) do
		check(not group_exists(prefix .. file_buf), label .. ": augroup " .. prefix .. file_buf .. " should be gone")
	end
	check(
		vim.fn.exists(":MergetoolClose") == 0 or vim.api.nvim_buf_get_commands(file_buf, {}).MergetoolClose == nil,
		label .. ": :MergetoolClose should no longer be defined on f.txt"
	)

	local next_map = vim.api.nvim_buf_call(file_buf, function()
		return vim.fn.maparg("]c", "n", false, true)
	end)
	check(next_map.desc == "user's own ]c", label .. ": the user's own buffer-local ]c should be restored")
	for _, lhs in ipairs({ "[c", "co", "ct" }) do
		local m = vim.api.nvim_buf_call(file_buf, function()
			return vim.fn.maparg(lhs, "n", false, true)
		end)
		check(m.buffer ~= 1, label .. ": mergetool's buffer-local " .. lhs .. " should be removed")
	end

	local qf = vim.fn.getqflist({ nr = "$", title = 0, size = 0 })
	check(qf.size == 0, label .. ": the mergetool quickfix list should be emptied")

	-- Edits after close must not reach the dead session (on_lines detached).
	local before = #state.session:unresolved_conflicts()
	vim.api.nvim_buf_set_lines(file_buf, 0, -1, false, { "post-close edit" })
	check(
		#state.session:unresolved_conflicts() == before,
		label .. ": edits after close should no longer reach the session"
	)
end

-- 1. Plain :tabclose, the user's own way out.
do
	local state = open()
	vim.cmd("tabclose!")
	check_closed(state, "plain :tabclose")
end

-- 2. Refused while unresolved, then forced.
do
	local state = open()
	vim.api.nvim_set_current_win(state.windows.center)
	vim.cmd("MergetoolClose")
	check(not state.closed, "MergetoolClose should refuse while conflicts are unresolved")
	check(#vim.api.nvim_list_tabpages() == 2, "the refused close should leave the merge tab open")

	vim.cmd("MergetoolClose!")
	check_closed(state, "forced close")
	check(git({ "status", "--short" }, repo):match("UU f%.txt"), "a forced close must not stage f.txt")
end

-- 3. Resolve everything, close from a side pane: writes and stages.
do
	local state = open()
	vim.api.nvim_set_current_win(state.windows.center)
	for idx, region in ipairs(state.regions) do
		if region.kind == "conflict" then
			local range = state.session:result_range(idx)
			vim.api.nvim_win_set_cursor(state.windows.center, { range.start + 1, 0 })
			vim.cmd("normal co")
		end
	end
	check(#state.session:unresolved_conflicts() == 0, "both conflicts should be resolved via co")

	local close_map = vim.api.nvim_buf_call(state.buffers.left, function()
		return vim.fn.maparg("<leader>mq", "n", false, true)
	end)
	check(close_map.buffer == 1, "<leader>mq should be mapped in the side panes too")

	vim.api.nvim_set_current_win(state.windows.left)
	vim.cmd("MergetoolClose")

	local f = assert(io.open(repo .. "/f.txt", "rb"))
	local on_disk = f:read("a")
	f:close()
	check(on_disk == "top\nOURS_A\nmid1\nmid2\nOURS_B\nbottom\n", "close should have written f.txt: " .. on_disk)
	check(not vim.bo[file_buf].modified, "f.txt's buffer should be saved, not left modified")
	check(git({ "ls-files", "-u" }, repo) == "", "close should have staged f.txt (no unmerged stages)")
	check_closed(state, "resolved close")
end

if failures == 0 then
	print("OK: merge view closes cleanly (tabclose, refused/forced, resolved) and leaves the user's session intact")
	os.exit(0)
else
	io.stderr:write(failures .. " check(s) failed\n")
	os.exit(1)
end
