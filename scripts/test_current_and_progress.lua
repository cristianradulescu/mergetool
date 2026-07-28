-- Two small orientation improvements for large files with many conflicts:
--   1. view.highlight_current spotlights whichever conflict ]c/[c last
--      landed on with a brighter highlight than the rest, on top of the
--      static per-conflict background every conflict already gets.
--   2. navigate.notify_progress reports "conflict N/total (M unresolved)"
--      on every jump and every decide.
--
-- Run with: nvim --headless -u NONE -l scripts/test_current_and_progress.lua

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
package.cpath = root .. "/target/debug/lib?.so;" .. root .. "/target/release/lib?.so;" .. package.cpath

local view = require("mergetool.view")
local navigate = require("mergetool.navigate")
local interactive = require("mergetool.interactive")

local failures = 0
local function check(cond, msg)
	if not cond then
		failures = failures + 1
		io.stderr:write("FAIL: " .. msg .. "\n")
	end
end

local function get_current_marks(buf)
	return vim.api.nvim_buf_get_extmarks(buf, view.current_ns, 0, -1, { details = true })
end

-- Two conflicts, so we can check the spotlight moves and the progress
-- count reflects both position and remaining-unresolved separately.
local base = "top\nA\nsame1\nsame2\nB\nbottom\n"
local ours = "top\nOURS_A\nsame1\nsame2\nOURS_B\nbottom\n"
local theirs = "top\nTHEIRS_A\nsame1\nsame2\nTHEIRS_B\nbottom\n"

local work = vim.fn.tempname()
vim.fn.mkdir(work, "p")
local merged = work .. "/f.txt"
local f = assert(io.open(merged, "wb"))
f:write("placeholder\n")
f:close()

local state = view.open_resolve(base, ours, theirs, merged)
interactive.setup(state)

-- Capture notify calls instead of the real handler.
local notifications = {}
local orig_notify = vim.notify
vim.notify = function(msg, level)
	table.insert(notifications, msg)
	orig_notify(msg, level)
end

-- 1. Nothing spotlighted before navigating anywhere.
check(#get_current_marks(state.buffers.left) == 0, "no spotlight before navigating")

-- 2. next_conflict spotlights the first conflict and reports progress.
check(navigate.next_conflict(state), "should find the first conflict")
local first_conflict_region = state.grid[state.current_row].region
check(#get_current_marks(state.buffers.left) == 1, "expected 1 spotlight mark on the first conflict")
check(#get_current_marks(state.buffers.right) == 1, "expected 1 spotlight mark on the first conflict (theirs side)")
check(
	notifications[#notifications] == "mergetool: conflict 1/2 (2 unresolved)",
	"expected progress notification for the first conflict, got " .. tostring(notifications[#notifications])
)

if #get_current_marks(state.buffers.left) == 1 then
	check(
		get_current_marks(state.buffers.left)[1][4].hl_group == view.HL_CURRENT,
		"spotlight mark should use HL_CURRENT"
	)
end

-- 3. Moving to the second conflict clears the first's spotlight and moves
-- it there instead - only one conflict is ever spotlighted at a time.
check(navigate.next_conflict(state), "should find the second conflict")
local second_conflict_region = state.grid[state.current_row].region
check(second_conflict_region ~= first_conflict_region, "should be a different region")
check(
	#get_current_marks(state.buffers.left) == 1,
	"expected exactly 1 spotlight mark after moving (first's cleared), got " .. #get_current_marks(state.buffers.left)
)
check(
	notifications[#notifications] == "mergetool: conflict 2/2 (2 unresolved)",
	"expected progress notification for the second conflict, got " .. tostring(notifications[#notifications])
)

-- 4. Deciding a conflict reports updated progress via the same mechanism.
interactive._apply_decision(state, first_conflict_region, "ours")
check(
	notifications[#notifications] == "mergetool: conflict 1/2 (1 unresolved)",
	"expected progress notification after deciding, got " .. tostring(notifications[#notifications])
)

interactive._apply_decision(state, second_conflict_region, "theirs")
check(
	notifications[#notifications] == "mergetool: conflict 2/2 (all resolved)",
	"expected an 'all resolved' notification once everything is decided, got "
		.. tostring(notifications[#notifications])
)

vim.notify = orig_notify

if failures == 0 then
	print("OK: current-conflict spotlight and progress notifications behave correctly")
	os.exit(0)
else
	io.stderr:write(failures .. " check(s) failed\n")
	os.exit(1)
end
