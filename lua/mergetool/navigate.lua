--- Conflict navigation over a `view.open()` state table. Every jump moves
--- all three windows to the same grid row and pins it to the top of each
--- window — that's what "no desync" means here: the three panes always
--- agree on which row they're looking at, even though each side may have a
--- different number of real lines around it.

local view = require("mergetool.view")

local M = {}

-- qf list id -> state, so the quickfix <CR> handler (registered once,
-- globally, below) can find the right session dynamically at invocation
-- time instead of closing over one session's state - the special
-- quickfix buffer is shared and reused across `:copen` calls, so a
-- handler set up when it's first created must still work correctly for
-- whichever mergetool session's list happens to be displayed later.
local qf_states = {}
local qf_keymap_installed = false

--- Which pane key (`l`/`c`/`r`) `win` is, defaulting to the center pane for
--- anything else (there shouldn't be anything else, since the keymaps that
--- call into this module are only bound in the three tracked buffers).
local function pane_for_win(state, win)
	if win == state.windows.left then
		return "l"
	elseif win == state.windows.right then
		return "r"
	end
	return "c"
end

--- The grid row the focused window's cursor currently corresponds to.
--- Reverse-maps the real line back to a row via the same binary search
--- `view.lua`'s scroll sync uses — except when the cursor is still
--- exactly where the last jump left it, in which case `state.current_row`
--- is used directly instead of re-deriving it. That fast path matters: an
--- undecided conflict contributes zero real lines, so its row and the
--- real line immediately before (or after) it can report the *identical*
--- real line number, and the reverse lookup always resolves ties toward
--- the earliest grid row sharing that value — which is the conflict's own
--- row when the gap sits at the very start of the file, but the
--- *preceding* region's row otherwise. Trusting `state.current_row` when
--- nothing has moved sidesteps that ambiguity entirely.
local function current_effective_row(state, win)
	local pane = pane_for_win(state, win)
	local eff = state["eff_" .. pane]
	local line0 = vim.api.nvim_win_get_cursor(win)[1] - 1

	if state.current_row > 0 and eff[state.current_row] == line0 then
		return state.current_row
	end
	return view._lower_bound(eff, line0)
end

--- One quickfix entry per conflict region, anchored to the same real line
--- the gutter sign uses: the conflict's own start line once it has real
--- content, or the last real line before the gap while it's still
--- undecided (an unresolved conflict's range is empty until decided, per
--- the ownership-split rule — there's no line of its own to point at yet).
local function conflict_qf_items(state)
	local unresolved = {}
	for _, idx in ipairs(state.session:unresolved_conflicts()) do
		unresolved[idx] = true
	end

	local line_count = vim.api.nvim_buf_line_count(state.buffers.center)
	local items = {}
	for idx, region in ipairs(state.regions) do
		if region.kind == "conflict" then
			local range = state.session:result_range(idx)
			local line0 = range.start == range["end"] and math.max(range.start - 1, 0) or range.start
			line0 = math.min(line0, math.max(line_count - 1, 0))

			table.insert(items, {
				bufnr = state.buffers.center,
				lnum = line0 + 1,
				col = 1,
				type = unresolved[idx] and "E" or "I",
				text = unresolved[idx] and "unresolved conflict" or "resolved conflict",
				-- Carries the region index through to the <CR> handler
				-- below, so selecting an entry can jump to *this specific*
				-- region directly rather than re-deriving it from where
				-- the cursor landed - which is ambiguous for an undecided
				-- conflict, whose anchor line is shared with real content
				-- immediately before (or after) it.
				user_data = idx,
			})
		end
	end
	return items
end

--- Makes selecting a quickfix entry (from *any* mergetool session's list)
--- behave exactly like `]c`/`[c` instead of just repositioning the center
--- cursor: let the normal jump happen first (handles window/tab
--- switching, folds, etc. exactly like Vim's own quickfix ftplugin), then
--- - if it landed in a tracked center window - jump straight to the
--- entry's own region via `goto_region` (using the `user_data` each item
--- carries, not the cursor position `.cc` leaves behind: an undecided
--- conflict's anchor line is shared with real content immediately before
--- or after it, so re-deriving the region from the cursor afterward would
--- be ambiguous in exactly the cases that matter most). Registered once,
--- globally; `qf_states` (keyed by list id) is what lets one shared
--- handler serve every session correctly.
local function ensure_quickfix_keymap()
	if qf_keymap_installed then
		return
	end
	qf_keymap_installed = true
	vim.api.nvim_create_autocmd("FileType", {
		pattern = "qf",
		callback = function(args)
			vim.keymap.set("n", "<CR>", function()
				local qf_line = vim.fn.line(".")
				local list_id = vim.fn.getqflist({ id = 0 }).id
				local items = vim.fn.getqflist({ id = list_id, items = 0 }).items
				local region_idx = items[qf_line] and items[qf_line].user_data

				local ok = pcall(vim.cmd, qf_line .. "cc")
				if not ok then
					return
				end

				local state = qf_states[list_id]
				if state and region_idx and vim.api.nvim_get_current_win() == state.windows.center then
					M.goto_region(state, region_idx)
				end
			end, { buffer = args.buf, silent = true })
		end,
	})
end

--- Populates a *new* quickfix list (pushed onto the stack, not replacing
--- whatever the user already has open from something else - fugitive,
--- grep, etc.) with one entry per conflict, so there's an at-a-glance
--- overview of everything left to resolve on a large file, not just
--- ]c/[c one at a time. Stores the new list's id on `state` so
--- `refresh_quickfix` can update *this* list specifically later,
--- regardless of what else changes the quickfix stack in the meantime.
function M.populate_quickfix(state)
	vim.fn.setqflist({}, " ", { title = "mergetool conflicts", items = conflict_qf_items(state) })
	state.qf_id = vim.fn.getqflist({ nr = "$", id = 0 }).id
	qf_states[state.qf_id] = state
	ensure_quickfix_keymap()
end

--- Updates the list `populate_quickfix` created - a silent no-op if it's
--- since been closed or freed (`:colder`/`:chistory` past it, etc.).
--- Called after every decide so resolved entries flip from unresolved to
--- resolved without needing to re-open the list.
function M.refresh_quickfix(state)
	if not state.qf_id or state.qf_id == 0 then
		return
	end
	pcall(vim.fn.setqflist, {}, "r", { id = state.qf_id, items = conflict_qf_items(state) })
end

--- Empties the list `populate_quickfix` created once the session closes,
--- so a stray `:cnext` doesn't jump into the file using positions from
--- a session that no longer exists. Empties it rather than freeing it,
--- because freeing would mean `:chistory`/`:colder` past the user's own
--- lists. The list is renamed so it's clear why it's empty.
function M.release_quickfix(state)
	if not state.qf_id or state.qf_id == 0 then
		return
	end
	qf_states[state.qf_id] = nil
	pcall(vim.fn.setqflist, {}, "r", { id = state.qf_id, items = {}, title = "mergetool conflicts (closed)" })
	state.qf_id = nil
end

--- Reports progress as "conflict <ordinal>/<total> (<N> unresolved)" —
--- <ordinal> is `region_idx`'s position among every conflict-kind region in
--- document order, not just among unresolved ones, so it stays stable as
--- you resolve others. Orientation on a large file with many conflicts is
--- otherwise easy to lose track of.
function M.notify_progress(state, region_idx)
	local total, position = 0, 0
	for idx, region in ipairs(state.regions) do
		if region.kind == "conflict" then
			total = total + 1
			if idx == region_idx then
				position = total
			end
		end
	end
	local unresolved = #state.session:unresolved_conflicts()
	local suffix = unresolved == 0 and "all resolved" or (unresolved .. " unresolved")
	vim.notify(string.format("mergetool: conflict %d/%d (%s)", position, total, suffix), vim.log.levels.INFO)
end

local function goto_row(state, row_idx)
	row_idx = math.max(1, math.min(row_idx, #state.grid))
	local targets = {
		{ win = state.windows.left, line = state.eff_l[row_idx] },
		{ win = state.windows.center, line = state.eff_c[row_idx] },
		{ win = state.windows.right, line = state.eff_r[row_idx] },
	}
	for _, t in ipairs(targets) do
		if vim.api.nvim_win_is_valid(t.win) then
			vim.api.nvim_win_set_cursor(t.win, { t.line + 1, 0 })
			vim.api.nvim_win_call(t.win, function()
				vim.cmd("normal! zt")
			end)
		end
	end
	state.current_row = row_idx
	local region_idx = state.grid[row_idx].region
	view.highlight_intraline(state, region_idx)
	view.highlight_current(state, region_idx)
	M.notify_progress(state, region_idx)
end

--- Moves straight to `region_idx`'s own first grid row - unlike
--- `next_conflict`/`prev_conflict`, which search *relative to* the
--- cursor, this jumps to an already-known, specific region (e.g. one
--- carried through a quickfix entry's `user_data`), so there's nothing to
--- disambiguate: re-deriving a region from cursor position instead would
--- be ambiguous for an undecided conflict, whose anchor line is shared
--- with real content immediately before or after it. Returns false if
--- `region_idx` isn't in the grid at all.
function M.goto_region(state, region_idx)
	for i, row in ipairs(state.grid) do
		if row.region == region_idx then
			goto_row(state, i)
			return true
		end
	end
	return false
end

local function row_is_conflict(state, row)
	return state.regions[row.region].kind == "conflict"
end

--- Moves to the first grid row of the next Conflict region after wherever
--- the cursor currently is — not necessarily after `state.current_row`,
--- which only reflects the *last jump*: manually moving the cursor
--- (forward or backward) since then must still be accounted for, or a
--- second press resumes from the stale old position instead of the
--- current one. The one exception is before any jump has ever happened
--- (`state.current_row == 0`): the search is inclusive of the cursor's
--- own row then, so a conflict already sitting there (e.g. the file
--- starts with one) is still found on the very first press instead of
--- being mistaken for "the current one" and skipped. Returns false
--- (leaving the view where it was) if there isn't a next conflict.
function M.next_conflict(state)
	local win = vim.api.nvim_get_current_win()
	local eff_row = current_effective_row(state, win)
	local reference_row, exclude_region
	if state.current_row == 0 then
		reference_row = eff_row - 1
		exclude_region = nil
	else
		reference_row = eff_row
		exclude_region = state.grid[eff_row] and state.grid[eff_row].region or nil
	end

	for i = reference_row + 1, #state.grid do
		local row = state.grid[i]
		if row.region ~= exclude_region and row_is_conflict(state, row) then
			goto_row(state, i)
			return true
		end
	end
	return false
end

--- Moves to the first grid row of the previous Conflict region before
--- wherever the cursor currently is — the mirror of `next_conflict`,
--- including the inclusive-of-cursor search before any jump has happened.
--- Returns false if there isn't one.
function M.prev_conflict(state)
	local win = vim.api.nvim_get_current_win()
	local eff_row = current_effective_row(state, win)
	local reference_row, exclude_region
	if state.current_row == 0 then
		reference_row = eff_row + 1
		exclude_region = nil
	else
		reference_row = eff_row
		exclude_region = state.grid[eff_row] and state.grid[eff_row].region or nil
	end

	for i = reference_row - 1, 1, -1 do
		local row = state.grid[i]
		if row.region ~= exclude_region and row_is_conflict(state, row) then
			-- walk back to the first row of this region
			local first = i
			while first > 1 and state.grid[first - 1].region == row.region do
				first = first - 1
			end
			goto_row(state, first)
			return true
		end
	end
	return false
end

M._goto_row = goto_row
M._current_effective_row = current_effective_row

return M
