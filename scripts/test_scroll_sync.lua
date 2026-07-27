-- Scroll sync: keeps the left/right panes aligned to the same grid row as
-- the center window while scrolling a large file, instead of drifting the
-- way plain 'scrollbind' would (proportional topline ratio, not this
-- tool's actual alignment).
--
-- `WinScrolled` itself only fires once a UI has redrawn the screen (see
-- `:help WinScrolled`), which never happens in headless test runs, so this
-- only exercises the pure lookup (`_lower_bound`) and the row-application
-- logic (`_sync_from_center`) directly, not the autocmd trigger itself.
--
-- Run with: nvim --headless -u NONE -l scripts/test_scroll_sync.lua

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
package.cpath = root .. "/target/debug/lib?.so;" .. root .. "/target/release/lib?.so;" .. package.cpath

local view = require("mergetool.view")

local failures = 0
local function check(cond, msg)
	if not cond then
		failures = failures + 1
		io.stderr:write("FAIL: " .. msg .. "\n")
	end
end

-- 1. _lower_bound: smallest index whose value is >= target, over a
-- monotonic non-decreasing array (as build_effective produces).
local eff = { 0, 0, 1, 3, 3, 5 }
check(view._lower_bound(eff, 0) == 1, "lower_bound(0) should be 1, got " .. view._lower_bound(eff, 0))
check(view._lower_bound(eff, 1) == 3, "lower_bound(1) should be 3, got " .. view._lower_bound(eff, 1))
check(
	view._lower_bound(eff, 2) == 4,
	"lower_bound(2) should be 4 (first value >= 2), got " .. view._lower_bound(eff, 2)
)
check(view._lower_bound(eff, 5) == 6, "lower_bound(5) should be 6, got " .. view._lower_bound(eff, 5))
check(
	view._lower_bound(eff, 100) == 6,
	"lower_bound past the end should clamp to the last index, got " .. view._lower_bound(eff, 100)
)
check(view._lower_bound({}, 3) == 1, "lower_bound on an empty array should return 1, got " .. view._lower_bound({}, 3))

-- 2. _sync_from_center: a large file with one conflict roughly in the
-- middle so ours/theirs diverge in real line count around it, then scroll
-- the center window and check left/right follow the same grid row rather
-- than a proportional ratio (which would misalign here, since the two
-- sides have different lengths on either side of the split).
local function n_lines(prefix, count)
	local out = {}
	for i = 1, count do
		out[i] = prefix .. i
	end
	return table.concat(out, "\n") .. "\n"
end

local base = n_lines("base", 100) .. "CONFLICT\n" .. n_lines("base", 100)
local ours = n_lines("base", 100) .. "OURS\n" .. n_lines("base", 100)
local theirs = n_lines("base", 100) .. "THEIRS\nEXTRA1\nEXTRA2\n" .. n_lines("base", 100)

local work = vim.fn.tempname()
vim.fn.mkdir(work, "p")
local merged = work .. "/f.txt"
local f = io.open(merged, "wb")
f:write("placeholder\n")
f:close()

local state = view.open_resolve(base, ours, theirs, merged)

-- Scroll the center window well past the conflict, into the second half.
local target_center_line = 150 -- 0-based
vim.api.nvim_win_call(state.windows.center, function()
	vim.fn.winrestview({ topline = target_center_line + 1 })
end)
view._sync_from_center(state)

local left_topline = vim.fn.getwininfo(state.windows.left)[1].topline - 1
local right_topline = vim.fn.getwininfo(state.windows.right)[1].topline - 1

local row = view._lower_bound(state.eff_c, target_center_line)
local expected_left = state.eff_l[row]
local expected_right = state.eff_r[row]

check(
	left_topline == expected_left,
	"left pane should follow the grid row's own line (" .. expected_left .. "), got " .. left_topline
)
check(
	right_topline == expected_right,
	"right pane should follow the grid row's own line (" .. expected_right .. "), got " .. right_topline
)

-- With ours/theirs differing in length around the conflict (theirs has 2
-- extra lines), a naive proportional-ratio sync (plain 'scrollbind'
-- without 'diff') would put left and right at different distances from
-- the conflict than the grid actually calls for - assert they match the
-- grid, not a ratio of each side's own total line count.
local center_total = #vim.api.nvim_buf_get_lines(state.buffers.center, 0, -1, false)
local left_total = #vim.api.nvim_buf_get_lines(state.buffers.left, 0, -1, false)
local right_total = #vim.api.nvim_buf_get_lines(state.buffers.right, 0, -1, false)
local ratio_left = math.floor(target_center_line * left_total / center_total)
local ratio_right = math.floor(target_center_line * right_total / center_total)
check(
	left_topline ~= ratio_left or right_topline ~= ratio_right,
	"expected grid-based sync to differ from naive proportional-ratio sync in this asymmetric fixture"
)

if failures == 0 then
	print("OK: scroll sync follows the alignment grid, not a proportional ratio")
	os.exit(0)
else
	io.stderr:write(failures .. " check(s) failed\n")
	os.exit(1)
end
