-- Quickfix list of all conflicts: an at-a-glance overview to complement
-- ]c/[c, especially on large files with many conflicts. Checks the list
-- has one entry per conflict region (marked "E"/unresolved or
-- "I"/resolved), that it's pushed as a *new* list rather than clobbering
-- whatever's already on the quickfix stack, and that deciding a conflict
-- updates that same list's entries in place.
--
-- Run with: nvim --headless -u NONE -l scripts/test_quickfix.lua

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

-- A pre-existing, unrelated quickfix list, standing in for whatever the
-- user already had open from fugitive/grep/etc.
vim.fn.setqflist({}, " ", { title = "unrelated list", items = { { text = "not ours" } } })
local unrelated_id = vim.fn.getqflist({ nr = "$", id = 0 }).id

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

-- 1. A new list was created (not overwriting the pre-existing one) with
-- one entry per conflict, both marked unresolved.
check(state.qf_id ~= nil and state.qf_id ~= unrelated_id, "expected a new quickfix list distinct from the existing one")

local unrelated_list = vim.fn.getqflist({ id = unrelated_id, items = 0 })
check(#unrelated_list.items == 1, "the pre-existing quickfix list should be untouched")

local list = vim.fn.getqflist({ id = state.qf_id, items = 0, title = 0 })
check(list.title == "mergetool conflicts", "expected the mergetool list's title, got " .. tostring(list.title))
check(#list.items == 2, "expected 2 quickfix entries (one per conflict), got " .. #list.items)
for _, item in ipairs(list.items) do
	check(item.type == "E", "expected an unresolved entry to be type E, got " .. tostring(item.type))
	check(item.bufnr == state.buffers.center, "expected the entry to point at the center buffer")
end

-- 2. Deciding a conflict flips its entry to resolved, in the same list.
local conflict_regions = {}
for idx, region in ipairs(state.regions) do
	if region.kind == "conflict" then
		table.insert(conflict_regions, idx)
	end
end
check(#conflict_regions == 2, "expected 2 conflict regions, got " .. #conflict_regions)

interactive._apply_decision(state, conflict_regions[1], "ours")

local after = vim.fn.getqflist({ id = state.qf_id, items = 0 })
local resolved_count, unresolved_count = 0, 0
for _, item in ipairs(after.items) do
	if item.type == "I" then
		resolved_count = resolved_count + 1
	else
		unresolved_count = unresolved_count + 1
	end
end
check(#after.items == 2, "expected the list to still have 2 entries after deciding one, got " .. #after.items)
check(resolved_count == 1, "expected exactly 1 resolved entry after deciding one conflict, got " .. resolved_count)
check(unresolved_count == 1, "expected exactly 1 unresolved entry remaining, got " .. unresolved_count)

if failures == 0 then
	print("OK: quickfix list mirrors conflict state without disturbing an existing list")
	os.exit(0)
else
	io.stderr:write(failures .. " check(s) failed\n")
	os.exit(1)
end
