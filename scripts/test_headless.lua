-- Self-contained headless Neovim test for the M6 three-pane view.
--
-- plenary.nvim isn't available in this environment, so this stands in for
-- a busted spec: run with
--   nvim --headless -u NONE -l scripts/test_headless.lua
-- It exits 0 on success, 1 (with a message) on the first failed assertion.
--
-- What it actually checks ("navigate a real conflict with no desync"):
--   1. each pane's real line count plus its virt_lines fillers add up to
--      exactly the grid's row count (the rendering didn't drop or double
--      any row);
--   2. after next_conflict()/prev_conflict(), every window's cursor sits
--      on a line that's genuinely traceable back to the grid row we jumped
--      to, with only nil (filler) rows in between - i.e. the three panes
--      never silently drift apart.

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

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

-- Mixed region-kind fixture: Same, Ours, Same, Theirs, Same, BothEqual
-- (inserted line), Conflict - the same shape M5's CLI snapshot tests use.
local base_path = write_tmp("base", "alpha\nbeta\nsep\ngamma\ndelta\nepsilon\n")
local ours_path = write_tmp("ours", "alpha\nBETA_OURS\nsep\ngamma\ndelta\nNEW_SHARED\nOURS_END\n")
local theirs_path = write_tmp("theirs", "alpha\nbeta\nsep\nGAMMA_THEIRS\ndelta\nNEW_SHARED\nTHEIRS_END\n")

local view = require("mergetool.view")
local navigate = require("mergetool.navigate")

local state = view.open(base_path, ours_path, theirs_path)

check(#state.grid > 0, "grid should not be empty")

local conflict_regions = 0
for _, r in ipairs(state.regions) do
	if r.kind == "conflict" then
		conflict_regions = conflict_regions + 1
	end
end
check(conflict_regions >= 1, "fixture should contain at least one conflict")

-- 1. Rendering completeness: real lines + virt_lines fillers == grid rows,
-- for every pane.
local function count_virt_lines(bufnr)
	local ns = vim.api.nvim_create_namespace("mergetool_fillers")
	local marks = vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, { details = true })
	local total = 0
	for _, m in ipairs(marks) do
		local details = m[4]
		if details.virt_lines then
			total = total + #details.virt_lines
		end
	end
	return total
end

for _, pane in ipairs({ "left", "center", "right" }) do
	local buf = state.buffers[pane]
	local real = vim.api.nvim_buf_line_count(buf)
	local virt = count_virt_lines(buf)
	check(
		real + virt == #state.grid,
		string.format("%s pane: real(%d) + virt(%d) ~= grid rows(%d)", pane, real, virt, #state.grid)
	)
end

-- 2. Navigation consistency: after jumping, each window's displayed line
-- must be traceable back to the target grid row via only-nil gaps.
local function verify_pane_consistency(state, row_idx, key, win)
	local cursor_line0 = vim.api.nvim_win_get_cursor(win)[1] - 1
	check(cursor_line0 == state["eff_" .. key][row_idx], key .. ": cursor doesn't match effective line")

	-- Find the row (<= row_idx) where this pane actually has cursor_line0,
	-- and confirm every row after it up to row_idx is nil for this pane. If
	-- this pane has no real line at all yet (e.g. an undecided conflict right
	-- at the start of the file, before any real center content exists), the
	-- "effective line" is just the buffer-start default (0) and there's
	-- nothing to trace back to - that's still correct, not a desync.
	local has_any_real_before = false
	for i = 1, row_idx do
		if state.grid[i][key] ~= vim.NIL and state.grid[i][key] ~= nil then
			has_any_real_before = true
			break
		end
	end

	local source_row = nil
	for i = row_idx, 1, -1 do
		if state.grid[i][key] == cursor_line0 then
			source_row = i
			break
		end
	end
	check(source_row ~= nil or not has_any_real_before, key .. ": couldn't find source row for displayed line")
	if source_row then
		for i = source_row + 1, row_idx do
			check(
				state.grid[i][key] == vim.NIL or state.grid[i][key] == nil,
				key .. ": expected filler (nil) between source row and target row"
			)
		end
	end
end

local moved = navigate.next_conflict(state)
check(moved, "next_conflict should find the conflict in the fixture")
check(
	state.regions[state.grid[state.current_row].region].kind == "conflict",
	"current row after next_conflict should belong to a conflict region"
)

for _, pane in ipairs({ { "l", state.windows.left }, { "c", state.windows.center }, { "r", state.windows.right } }) do
	verify_pane_consistency(state, state.current_row, pane[1], pane[2])
end

local moved_back = navigate.prev_conflict(state)
-- There's only one conflict in this fixture, so prev_conflict from it
-- should find nothing before it and leave the view where it was.
check(moved_back == false, "prev_conflict should report no earlier conflict in this fixture")

-- Second scenario: two separate conflicts, to exercise actually moving
-- between them (the single-conflict fixture above can only check the "no
-- more conflicts" edge).
local base2_path = write_tmp("base2", "a\nsame1\nb\nsame2\nc\n")
local ours2_path = write_tmp("ours2", "OURS_A\nsame1\nb\nsame2\nOURS_C\n")
local theirs2_path = write_tmp("theirs2", "THEIRS_A\nsame1\nb\nsame2\nTHEIRS_C\n")

local state2 = view.open(base2_path, ours2_path, theirs2_path)
local conflicts2 = 0
for _, r in ipairs(state2.regions) do
	if r.kind == "conflict" then
		conflicts2 = conflicts2 + 1
	end
end
check(conflicts2 == 2, "second fixture should have exactly two conflicts, got " .. conflicts2)

local moved_1 = navigate.next_conflict(state2)
check(moved_1, "should move to the first conflict")
local first_region = state2.grid[state2.current_row].region

local moved_2 = navigate.next_conflict(state2)
check(moved_2, "should move to the second conflict")
local second_region = state2.grid[state2.current_row].region
check(first_region ~= second_region, "second next_conflict should land on a different region than the first")

local moved_3 = navigate.next_conflict(state2)
check(moved_3 == false, "there should be no third conflict")

local back = navigate.prev_conflict(state2)
check(back, "prev_conflict should move back to the first conflict")
check(
	state2.grid[state2.current_row].region == first_region,
	"prev_conflict should land back on the first conflict's region"
)

for _, pane in ipairs({ { "l", state2.windows.left }, { "c", state2.windows.center }, { "r", state2.windows.right } }) do
	verify_pane_consistency(state2, state2.current_row, pane[1], pane[2])
end

if failures == 0 then
	print(
		"OK: "
			.. #state.grid
			.. " grid rows, "
			.. conflict_regions
			.. " conflict region(s); "
			.. conflicts2
			.. "-conflict fixture navigated cleanly; no desync"
	)
	os.exit(0)
else
	io.stderr:write(failures .. " check(s) failed\n")
	os.exit(1)
end
