-- Selecting a quickfix entry used to just reposition the center cursor
-- (quickfix's native <CR> behavior only knows about bufnr/lnum) - it
-- should instead behave exactly like ]c/[c: sync left/right to the same
-- row, spotlight the conflict, highlight its intraline spans, and report
-- progress. Since none of that depends on a real screen redraw (unlike
-- WinScrolled), this is fully testable headlessly.
--
-- Run with: nvim --headless -u NONE -l scripts/test_quickfix_jump.lua

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
package.cpath = root .. "/target/debug/lib?.so;" .. root .. "/target/release/lib?.so;" .. package.cpath

local view = require("mergetool.view")
local interactive = require("mergetool.interactive")

local failures = 0
local function check(cond, msg)
	if not cond then
		failures = failures + 1
		io.stderr:write("FAIL: " .. msg .. "\n")
	end
end

-- Two conflicts, far enough apart that the second one's ours/theirs lines
-- sit at different real positions than the first's - so getting the
-- *wrong* conflict's alignment/highlighting would be obviously wrong, not
-- coincidentally right.
local base = "top\nA\nsame1\nsame2\nsame3\nsame4\nB\nbottom\n"
local ours = "top\nOURS_A\nsame1\nsame2\nsame3\nsame4\nOURS_B\nbottom\n"
local theirs = "top\nTHEIRS_A\nsame1\nsame2\nsame3\nsame4\nTHEIRS_B\nbottom\n"

local work = vim.fn.tempname()
vim.fn.mkdir(work, "p")
local merged = work .. "/f.txt"
local f = assert(io.open(merged, "wb"))
f:write("placeholder\n")
f:close()

local state = view.open_resolve(base, ours, theirs, merged)
interactive.setup(state)

local conflict_regions = {}
for idx, region in ipairs(state.regions) do
	if region.kind == "conflict" then
		table.insert(conflict_regions, idx)
	end
end
check(#conflict_regions == 2, "expected 2 conflict regions, got " .. #conflict_regions)

-- Open the quickfix window for our list and move to the *second* entry.
vim.cmd("copen")
local qf_win = vim.fn.getqflist({ winid = 0 }).winid
check(qf_win ~= 0, "expected the quickfix window to be open")
vim.api.nvim_win_set_cursor(qf_win, { 2, 0 })

-- Simulate pressing <CR> on that entry via the mapping our FileType qf
-- autocmd installs, rather than actually feeding keys (headless has no
-- terminal to dispatch them through reliably).
vim.api.nvim_set_current_win(qf_win)
local keymap = vim.fn.maparg("<CR>", "n", false, true)
check(keymap.buffer == 1, "expected a buffer-local <CR> mapping in the quickfix window")
if keymap.callback then
	keymap.callback()
end

-- Should have landed in the center window, on the second conflict's row -
-- not just repositioned the cursor, but fully synced via goto_row.
check(vim.api.nvim_get_current_win() == state.windows.center, "expected focus to land in the center window")
check(
	state.grid[state.current_row].region == conflict_regions[2],
	"expected current_row to reflect the second conflict, not just a bare cursor move"
)

local left_marks = vim.api.nvim_buf_get_extmarks(state.buffers.left, view.current_ns, 0, -1, {})
check(#left_marks == 1, "expected the spotlight to have moved to the second conflict's ours line")

local intraline_marks = vim.api.nvim_buf_get_extmarks(state.buffers.left, view.intraline_ns, 0, -1, {})
check(#intraline_marks >= 1, "expected intraline highlighting for the second conflict")

if failures == 0 then
	print("OK: selecting a quickfix entry behaves like ]c/[c, not a bare cursor move")
	os.exit(0)
else
	io.stderr:write(failures .. " check(s) failed\n")
	os.exit(1)
end
