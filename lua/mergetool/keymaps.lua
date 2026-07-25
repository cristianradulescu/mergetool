--- Default buffer-local keymaps for a `resolve.lua` session. Takes an
--- `actions` table of no-argument callbacks rather than requiring
--- `mergetool.resolve` directly, so there's no circular require between
--- this module and the one that sets it up.

local M = {}

--- `actions`: `{ next_conflict, prev_conflict, accept_ours, accept_theirs }`.
function M.setup(state, actions)
	local function map(buf, lhs, fn, desc)
		vim.keymap.set("n", lhs, fn, { buffer = buf, desc = "mergetool: " .. desc, silent = true })
	end

	for _, buf in pairs(state.buffers) do
		map(buf, "]c", actions.next_conflict, "next conflict")
		map(buf, "[c", actions.prev_conflict, "previous conflict")
	end

	-- Accepting a side only makes sense from the center (result) buffer —
	-- that's the one actually being decided into.
	map(state.buffers.center, "co", actions.accept_ours, "accept ours for the conflict at the cursor")
	map(state.buffers.center, "ct", actions.accept_theirs, "accept theirs for the conflict at the cursor")
end

return M
