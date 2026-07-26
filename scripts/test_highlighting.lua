-- Conflict background highlighting: every conflict's ours/theirs lines get
-- a matching-color background at open (static, view.lua), and the center
-- pane's range picks up the matching color once decided, or a distinct
-- color once hand-edited (dynamic, interactive.lua's set_sign). Same color
-- at the same (aligned) rows across all three panes is the "these lines
-- belong together" signal, standing in for JetBrains' literal connector
-- lines, which have no terminal equivalent.
--
-- Run with: nvim --headless -u NONE -l scripts/test_highlighting.lua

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

local function get_hl_extmarks(buf, ns)
	return vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
end

local function write_file(path, content)
	local f = assert(io.open(path, "wb"))
	f:write(content)
	f:close()
end

-- Two conflicts, single-line each, separated by an unchanged line.
local base = "top\nA\nmid\nB\nbottom\n"
local ours = "top\nOURS_A\nmid\nOURS_B\nbottom\n"
local theirs = "top\nTHEIRS_A\nmid\nTHEIRS_B\nbottom\n"

local work = vim.fn.tempname()
vim.fn.mkdir(work, "p")
local merged = work .. "/f.txt"
write_file(merged, "placeholder\n")

local state = view.open_resolve(base, ours, theirs, merged)
interactive.setup(state)

-- 1. Static ours/theirs highlighting is already present at open, one
-- extmark per conflict region.
local left_marks = get_hl_extmarks(state.buffers.left, view.conflict_hl_ns)
local right_marks = get_hl_extmarks(state.buffers.right, view.conflict_hl_ns)
check(#left_marks == 2, "expected 2 ours highlight marks, got " .. #left_marks)
check(#right_marks == 2, "expected 2 theirs highlight marks, got " .. #right_marks)
for _, m in ipairs(left_marks) do
	check(m[4].hl_group == view.HL_OURS, "left mark should use HL_OURS, got " .. tostring(m[4].hl_group))
end
for _, m in ipairs(right_marks) do
	check(m[4].hl_group == view.HL_THEIRS, "right mark should use HL_THEIRS, got " .. tostring(m[4].hl_group))
end

-- 2. No center highlight yet (both conflicts still unresolved).
local center_marks = get_hl_extmarks(state.buffers.center, view.conflict_hl_ns)
check(#center_marks == 0, "expected no center highlight before any decision, got " .. #center_marks)

-- 2b. Each still-unresolved conflict's blank gap is itself highlighted
-- (HL_UNRESOLVED), via a virt_lines filler on the center pane.
local filler_ns = vim.api.nvim_create_namespace("mergetool_fillers")
local filler_marks = get_hl_extmarks(state.buffers.center, filler_ns)
check(#filler_marks == 2, "expected 2 center filler marks (one per unresolved conflict), got " .. #filler_marks)
for _, m in ipairs(filler_marks) do
	local vl = m[4].virt_lines
	check(vl and #vl > 0, "expected a filler mark to carry virt_lines")
	if vl and #vl > 0 then
		check(
			vl[1][1][2] == view.HL_UNRESOLVED,
			"expected filler virt_lines highlighted with HL_UNRESOLVED, got " .. tostring(vl[1][1][2])
		)
	end
end

-- 3. Decide the first conflict "ours" -> center gets exactly one HL_OURS mark.
local conflict_regions = {}
for idx, region in ipairs(state.regions) do
	if region.kind == "conflict" then
		table.insert(conflict_regions, idx)
	end
end
check(#conflict_regions == 2, "expected 2 conflict regions, got " .. #conflict_regions)

if #conflict_regions == 2 then
	interactive._apply_decision(state, conflict_regions[1], "ours")
	center_marks = get_hl_extmarks(state.buffers.center, view.conflict_hl_ns)
	check(#center_marks == 1, "expected 1 center highlight mark after deciding, got " .. #center_marks)
	if #center_marks == 1 then
		check(center_marks[1][4].hl_group == view.HL_OURS, "center mark should use HL_OURS after accepting ours")
	end

	-- 3b. The first conflict's gap is resolved now, so only the second's
	-- filler highlight remains.
	filler_marks = get_hl_extmarks(state.buffers.center, filler_ns)
	check(#filler_marks == 1, "expected 1 remaining unresolved filler mark, got " .. #filler_marks)

	-- 4. Decide the second "theirs" -> two center marks, one of each group.
	interactive._apply_decision(state, conflict_regions[2], "theirs")
	center_marks = get_hl_extmarks(state.buffers.center, view.conflict_hl_ns)
	check(#center_marks == 2, "expected 2 center highlight marks, got " .. #center_marks)
	local groups = {}
	for _, m in ipairs(center_marks) do
		groups[m[4].hl_group] = true
	end
	check(groups[view.HL_OURS] and groups[view.HL_THEIRS], "expected both HL_OURS and HL_THEIRS present")

	-- 5. Manually edit the first (already-decided) conflict -> its center
	-- mark should switch to HL_DIRTY.
	local r = state.session:result_range(conflict_regions[1])
	vim.api.nvim_buf_set_lines(state.buffers.center, r.start, r["end"], false, { "MANUAL" })
	center_marks = get_hl_extmarks(state.buffers.center, view.conflict_hl_ns)
	local has_dirty = false
	for _, m in ipairs(center_marks) do
		if m[4].hl_group == view.HL_DIRTY then
			has_dirty = true
		end
	end
	check(has_dirty, "expected a HL_DIRTY mark after manually editing a decided conflict")
end

if failures == 0 then
	print("OK: conflict background highlighting behaves correctly across open/decide/manual-edit")
	os.exit(0)
else
	io.stderr:write(failures .. " check(s) failed\n")
	os.exit(1)
end
