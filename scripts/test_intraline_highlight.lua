-- Intra-line (sub-word) highlighting: mergetool-core computes the exact
-- differing byte spans between paired-up ours/theirs lines
-- (session:intraline), but until now nothing in the plugin ever rendered
-- them - conflicts only got whole-line background color. This checks
-- view.highlight_intraline renders the right spans, clears the previous
-- conflict's spans when navigation moves elsewhere (only one conflict's
-- spans are ever shown at a time - see the "Lazy intra-line" rule), and
-- that ]c/[c trigger it automatically.
--
-- Run with: nvim --headless -u NONE -l scripts/test_intraline_highlight.lua

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
package.cpath = root .. "/target/debug/lib?.so;" .. root .. "/target/release/lib?.so;" .. package.cpath

local view = require("mergetool.view")
local navigate = require("mergetool.navigate")

local failures = 0
local function check(cond, msg)
	if not cond then
		failures = failures + 1
		io.stderr:write("FAIL: " .. msg .. "\n")
	end
end

local function write_tmp(name, content)
	local path = os.tmpname()
	os.remove(path)
	path = path .. "-" .. name
	local f = assert(io.open(path, "wb"))
	f:write(content)
	f:close()
	return path
end

local function get_marks(buf)
	return vim.api.nvim_buf_get_extmarks(buf, view.intraline_ns, 0, -1, { details = true })
end

-- A single conflict where ours/theirs pair up nicely (one differing
-- digit), matching mergetool-core's own intraline fixture in session.rs.
local base_path = write_tmp("base", "let x = 1;\ntop\nMID\nbottom\n")
local ours_path = write_tmp("ours", "let x = 2;\ntop\nMID\nbottom\n")
local theirs_path = write_tmp("theirs", "let x = 3;\ntop\nMID\nbottom\n")

local state = view.open(base_path, ours_path, theirs_path)

local conflict_idx
for idx, region in ipairs(state.regions) do
	if region.kind == "conflict" then
		conflict_idx = idx
	end
end
check(conflict_idx ~= nil, "fixture should contain a conflict")

-- 1. Nothing highlighted before navigating anywhere.
check(#get_marks(state.buffers.left) == 0, "no intraline marks before navigating")
check(#get_marks(state.buffers.right) == 0, "no intraline marks before navigating")

-- 2. next_conflict should trigger it automatically.
local moved = navigate.next_conflict(state)
check(moved, "should find the conflict")

local left_marks = get_marks(state.buffers.left)
local right_marks = get_marks(state.buffers.right)
check(#left_marks == 1, "expected exactly 1 intraline mark on the ours line, got " .. #left_marks)
check(#right_marks == 1, "expected exactly 1 intraline mark on the theirs line, got " .. #right_marks)

if #left_marks == 1 then
	local m = left_marks[1]
	check(m[4].hl_group == view.HL_INTRALINE, "left mark should use HL_INTRALINE, got " .. tostring(m[4].hl_group))
	-- "let x = 1;" vs "let x = 2;" - only the digit differs, at byte 8.
	local width = m[4].end_col - m[3]
	check(width <= 2, "expected a narrow span around just the differing digit, got width " .. width)
end

-- 3. Calling it directly for a non-conflict region is a safe no-op that
-- still clears whatever was there.
local non_conflict_idx
for idx, region in ipairs(state.regions) do
	if region.kind ~= "conflict" then
		non_conflict_idx = idx
	end
end
check(non_conflict_idx ~= nil, "fixture should also contain a non-conflict region")
view.highlight_intraline(state, non_conflict_idx)
check(#get_marks(state.buffers.left) == 0, "expected marks cleared for a non-conflict region")
check(#get_marks(state.buffers.right) == 0, "expected marks cleared for a non-conflict region")

-- 4. Re-computing for the conflict restores it (proves the clear in step
-- 3 wasn't accidentally permanent).
view.highlight_intraline(state, conflict_idx)
check(#get_marks(state.buffers.left) == 1, "expected intraline marks back after re-computing for the conflict")

-- 5. Two conflicts: navigating from the first to the second must clear
-- the first's spans, not accumulate both - only one conflict's spans are
-- ever shown at a time.
local base2_path = write_tmp("base2", "let x = 1;\nmid\nlet y = 1;\n")
local ours2_path = write_tmp("ours2", "let x = 2;\nmid\nlet y = 2;\n")
local theirs2_path = write_tmp("theirs2", "let x = 3;\nmid\nlet y = 3;\n")

local state2 = view.open(base2_path, ours2_path, theirs2_path)
check(navigate.next_conflict(state2), "should find the first of two conflicts")
check(#get_marks(state2.buffers.left) == 1, "expected marks for the first conflict")

check(navigate.next_conflict(state2), "should find the second of two conflicts")
local marks_after_second = get_marks(state2.buffers.left)
check(
	#marks_after_second == 1,
	"expected exactly 1 mark after moving to the second conflict (first's should be cleared), got "
		.. #marks_after_second
)

if failures == 0 then
	print("OK: intra-line sub-word highlighting renders on navigation and stays scoped to one conflict at a time")
	os.exit(0)
else
	io.stderr:write(failures .. " check(s) failed\n")
	os.exit(1)
end
