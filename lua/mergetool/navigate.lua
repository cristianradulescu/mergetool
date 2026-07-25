--- Conflict navigation over a `view.open()` state table. Every jump moves
--- all three windows to the same grid row and pins it to the top of each
--- window — that's what "no desync" means here: the three panes always
--- agree on which row they're looking at, even though each side may have a
--- different number of real lines around it.

local M = {}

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
end

local function row_is_conflict(state, row)
	return state.regions[row.region].kind == "conflict"
end

--- Moves to the first grid row of the next Conflict region after the
--- current one. `state.current_row` starts at `0` (a "haven't navigated
--- yet" sentinel, distinct from row 1) precisely so the first call finds
--- the very first conflict even when it starts at row 1 — otherwise a
--- conflict already under the cursor would be mistaken for "the current
--- one" and skipped. Returns false (leaving the view where it was) if
--- there isn't a next conflict.
function M.next_conflict(state)
	local start_region = state.current_row > 0 and state.grid[state.current_row].region or nil
	for i = state.current_row + 1, #state.grid do
		local row = state.grid[i]
		if row.region ~= start_region and row_is_conflict(state, row) then
			goto_row(state, i)
			return true
		end
	end
	return false
end

--- Moves to the first grid row of the previous Conflict region before the
--- current one. Returns false if there isn't one (including when nothing
--- has been navigated to yet).
function M.prev_conflict(state)
	if state.current_row == 0 then
		return false
	end
	local start_region = state.grid[state.current_row].region
	for i = state.current_row - 1, 1, -1 do
		local row = state.grid[i]
		if row.region ~= start_region and row_is_conflict(state, row) then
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

return M
