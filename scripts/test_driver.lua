-- git mergetool driver: content comes from files (never the git index),
-- and the process's exit code must faithfully report whether every
-- conflict got resolved, since `trustExitCode = true` makes git rely on
-- it entirely to decide whether to stage $MERGED.
--
-- Exit-code correctness can only be observed from a *separate* process
-- (the exit code of this outer script wouldn't reflect a child's outcome),
-- so this spawns two child `nvim --headless` processes and inspects their
-- real exit codes.
--
-- Run with: nvim --headless -u NONE -l scripts/test_driver.lua

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")

local failures = 0
local function check(cond, msg)
	if not cond then
		failures = failures + 1
		io.stderr:write("FAIL: " .. msg .. "\n")
	end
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

local work = vim.fn.tempname()
vim.fn.mkdir(work, "p")

local base_path = work .. "/base.txt"
local local_path = work .. "/local.txt"
local remote_path = work .. "/remote.txt"

write_file(base_path, "top\nA\nbottom\n")
write_file(local_path, "top\nOURS_A\nbottom\n")
write_file(remote_path, "top\nTHEIRS_A\nbottom\n")

local function run_child(name, body)
	local merged_path = work .. "/merged_" .. name .. ".txt"
	-- What git leaves in $MERGED before the tool runs doesn't matter — the
	-- driver discards it in favor of the auto-resolved result.
	write_file(merged_path, "<<<<<<< ours\nOURS_A\n=======\nTHEIRS_A\n>>>>>>> theirs\n")

	local child_script = work .. "/child_" .. name .. ".lua"
	write_file(
		child_script,
		string.format(
			[[
package.path = %q .. "/lua/?.lua;" .. %q .. "/lua/?/init.lua;" .. package.path
package.cpath = %q .. "/target/debug/lib?.so;" .. package.cpath
local driver = require("mergetool.driver")
local state = driver.run(%q, %q, %q, %q)
%s
]],
			root,
			root,
			root,
			base_path,
			local_path,
			remote_path,
			merged_path,
			body
		)
	)

	local result = vim.system({ "nvim", "--headless", "-u", "NONE", "-l", child_script }, { text = true }):wait()
	return result, merged_path
end

-- Case 1: quit without resolving anything. Exit code must be nonzero so
-- git never stages a still-conflicted file.
local unresolved_result = run_child("unresolved", 'vim.cmd("quitall")')
check(
	unresolved_result.code ~= 0,
	"quitting with an unresolved conflict should exit nonzero, got "
		.. unresolved_result.code
		.. "; stderr: "
		.. (unresolved_result.stderr or "")
)

-- Case 2: accept "ours" for the (only) conflict, save, quit. Exit code
-- must be zero, and the saved file must contain the decided content.
local resolved_result, resolved_merged_path = run_child(
	"resolved",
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
check(
	resolved_result.code == 0,
	"quitting after resolving every conflict should exit zero, got "
		.. resolved_result.code
		.. "; stderr: "
		.. (resolved_result.stderr or "")
)
check(
	read_file(resolved_merged_path) == "top\nOURS_A\nbottom\n",
	"merged file should contain the decided content, got " .. vim.inspect(read_file(resolved_merged_path))
)

if failures == 0 then
	print("OK: driver reads from files, and exit code reflects resolution state (unresolved -> nonzero, resolved -> 0)")
	os.exit(0)
else
	io.stderr:write(failures .. " check(s) failed\n")
	os.exit(1)
end
