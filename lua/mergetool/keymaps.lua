--- Default buffer-local keymaps for a `resolve.lua` session. Takes an
--- `actions` table of no-argument callbacks rather than requiring
--- `mergetool.resolve` directly, so there's no circular require between
--- this module and the one that sets it up.

local M = {}

M.CLOSE_LHS = "<leader>mq"

--- `actions`: `{ next_conflict, prev_conflict, accept_ours, accept_theirs, close }`.
function M.setup(state, actions)
	-- The center buffer is the user's real file buffer and outlives the
	-- session, so whatever buffer-local mapping we shadow there (gitsigns
	-- maps its own buffer-local ]c/[c, for one) has to come back on close.
	-- Left/right are wiped with their windows, so nothing to save there.
	state.saved_center_maps = {}

	local function map(buf, lhs, fn, desc)
		if buf == state.buffers.center and state.saved_center_maps[lhs] == nil then
			local prev = vim.api.nvim_buf_call(buf, function()
				return vim.fn.maparg(lhs, "n", false, true)
			end)
			state.saved_center_maps[lhs] = (prev.buffer == 1) and prev or false
		end
		vim.keymap.set("n", lhs, fn, { buffer = buf, desc = "mergetool: " .. desc, silent = true })
	end

	for _, buf in pairs(state.buffers) do
		map(buf, "]c", actions.next_conflict, "next conflict")
		map(buf, "[c", actions.prev_conflict, "previous conflict")
		map(buf, M.CLOSE_LHS, actions.close, "close the merge view (once every conflict is resolved)")
	end

	-- Accepting a side only makes sense from the center (result) buffer —
	-- that's the one actually being decided into.
	map(state.buffers.center, "co", actions.accept_ours, "accept ours for the conflict at the cursor")
	map(state.buffers.center, "ct", actions.accept_theirs, "accept theirs for the conflict at the cursor")
end

--- Removes this session's mappings from the center buffer and restores
--- whatever buffer-local mappings they had shadowed.
function M.teardown(state)
	local buf = state.buffers.center
	if not (state.saved_center_maps and vim.api.nvim_buf_is_valid(buf)) then
		return
	end
	for lhs, prev in pairs(state.saved_center_maps) do
		pcall(vim.keymap.del, "n", lhs, { buffer = buf })
		if prev then
			vim.api.nvim_buf_call(buf, function()
				vim.fn.mapset("n", false, prev)
			end)
		end
	end
	state.saved_center_maps = nil
end

return M
