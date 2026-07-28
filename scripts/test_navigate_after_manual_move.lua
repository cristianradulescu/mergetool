-- Regression test: jumping to a conflict, then manually moving the cursor
-- away (without using ]c/[c), used to break subsequent navigation. The
-- old implementation always resumed searching from `state.current_row`,
-- a field only updated by `goto_row` itself - so moving the cursor
-- backward past an already-visited conflict made `]c` unable to re-find
-- it (it kept searching *after* the stale row), and moving forward could
-- skip conflicts the user had scrolled past without deciding.
--
-- Run with: nvim --headless -u NONE -l scripts/test_navigate_after_manual_move.lua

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

-- Two conflicts with plenty of unchanged content around and between them,
-- so there's real room to move the cursor away from either one.
local base = "top\nsame1\nsame2\nA\nsame3\nsame4\nB\nsame5\nsame6\nbottom\n"
local ours = "top\nsame1\nsame2\nOURS_A\nsame3\nsame4\nOURS_B\nsame5\nsame6\nbottom\n"
local theirs = "top\nsame1\nsame2\nTHEIRS_A\nsame3\nsame4\nTHEIRS_B\nsame5\nsame6\nbottom\n"

local base_path = write_tmp("base", base)
local ours_path = write_tmp("ours", ours)
local theirs_path = write_tmp("theirs", theirs)

local state = view.open(base_path, ours_path, theirs_path)

local moved_1 = navigate.next_conflict(state)
check(moved_1, "should move to the first conflict")
local first_region = state.grid[state.current_row].region

-- Manually move the center cursor a few lines *above* the conflict just
-- visited, without calling navigate - the bug scenario.
vim.api.nvim_win_set_cursor(state.windows.center, { 2, 0 })

local found_again = navigate.next_conflict(state)
check(found_again, "next_conflict should still find the first conflict after moving above it")
check(
	found_again and state.grid[state.current_row].region == first_region,
	"should land back on the same first conflict, not skip past it"
)

-- Now manually move a few lines *below* the conflict just visited (but
-- still before the second conflict), and confirm next_conflict finds the
-- second one rather than failing.
local first_range_end_line = vim.api.nvim_win_get_cursor(state.windows.center)[1]
vim.api.nvim_win_set_cursor(state.windows.center, { first_range_end_line + 2, 0 })

local moved_2 = navigate.next_conflict(state)
check(moved_2, "next_conflict should find the second conflict after moving a few lines past the first")
local second_region = moved_2 and state.grid[state.current_row].region
check(moved_2 and second_region ~= first_region, "should land on the second conflict's region, not the first again")

-- Manually move above the second conflict (but still after the first) and
-- confirm prev_conflict correctly re-finds the first one instead of
-- failing (the mirrored bug for [c).
vim.api.nvim_win_set_cursor(state.windows.center, { first_range_end_line + 1, 0 })
local back = navigate.prev_conflict(state)
check(back, "prev_conflict should find the first conflict again after moving above the second")
check(
	back and state.grid[state.current_row].region == first_region,
	"prev_conflict should land back on the first conflict's region"
)

if failures == 0 then
	print("OK: navigation stays correct after manual cursor movement away from a visited conflict")
	os.exit(0)
else
	io.stderr:write(failures .. " check(s) failed\n")
	os.exit(1)
end
