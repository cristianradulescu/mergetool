--- The interactive entry point (M7): reads a conflicted path's merge
--- stages from the git index, opens the three-pane view with a real,
--- editable center buffer, wires up decisions/navigation keymaps and the
--- `on_lines` delta feed, and stages the file (`git add`) after each save.

local gitutil = require("mergetool.git")
local view = require("mergetool.view")
local navigate = require("mergetool.navigate")
local keymaps = require("mergetool.keymaps")

local M = {}

local sign_ns = vim.api.nvim_create_namespace("mergetool_signs")

local function side_lines(state, region, side)
	local doc_lines = side == "ours" and state.session:ours_lines() or state.session:theirs_lines()
	local doc_range = side == "ours" and region.ours or region.theirs
	local out = {}
	for i = doc_range.start, doc_range["end"] - 1 do
		out[#out + 1] = view._strip_eol(doc_lines[i + 1])
	end
	return out
end

--- Places (or clears) one gutter sign for region `idx`: "!" for an
--- unresolved conflict, "M" for a region the user has hand-edited since it
--- was last decided, nothing otherwise. `state.unresolved_set` must be
--- refreshed by the caller first.
local function set_sign(state, idx)
	local center = state.buffers.center
	if state.sign_marks[idx] then
		pcall(vim.api.nvim_buf_del_extmark, center, sign_ns, state.sign_marks[idx])
		state.sign_marks[idx] = nil
	end

	local region = state.regions[idx]
	local text, hl
	if state.unresolved_set[idx] then
		text, hl = "!", "ErrorMsg"
	elseif region.kind == "conflict" and state.session:is_dirty(idx) then
		text, hl = "M", "WarningMsg"
	end
	if not text then
		return
	end

	local range = state.session:result_range(idx)
	local line_count = vim.api.nvim_buf_line_count(center)
	local line = math.min(range.start, math.max(line_count - 1, 0))
	local ok, id = pcall(vim.api.nvim_buf_set_extmark, center, sign_ns, line, 0, {
		sign_text = text,
		sign_hl_group = hl,
	})
	if ok then
		state.sign_marks[idx] = id
	end
end

--- Refreshes signs for `indices` (default: every region). Kept cheap and
--- called with just the touched region(s) from the on_lines path, per the
--- "never redo everything on a keystroke" rule — it's only the initial
--- setup and post-decide refreshes that touch every region.
local function refresh_signs(state, indices)
	local unresolved = {}
	for _, idx in ipairs(state.session:unresolved_conflicts()) do
		unresolved[idx] = true
	end
	state.unresolved_set = unresolved

	if not indices then
		indices = {}
		for i = 1, #state.regions do
			indices[i] = i
		end
	end
	for _, idx in ipairs(indices) do
		set_sign(state, idx)
	end
end

local function region_at_result_line(state, line0)
	for idx = 1, #state.regions do
		local r = state.session:result_range(idx)
		if (line0 >= r.start and line0 < r["end"]) or (r.start == r["end"] and line0 == r.start) then
			return idx
		end
	end
	return nil
end

local function current_conflict_region(state)
	local cursor = vim.api.nvim_win_get_cursor(state.windows.center)
	local idx = region_at_result_line(state, cursor[1] - 1)
	if idx and state.regions[idx].kind == "conflict" then
		return idx
	end
	return nil
end

local function apply_decision(state, region_idx, side)
	local region = state.regions[region_idx]
	if region.kind ~= "conflict" then
		return false
	end

	-- Capture the OLD range before deciding: `decide` mutates the session's
	-- bookkeeping and returns a redraw hint (the old/new span *unioned*),
	-- not necessarily the exact old extent — using that union as the
	-- nvim_buf_set_lines delete-range would eat an extra real line
	-- whenever the region grows (old_range.end < new_end).
	local old_range = state.session:result_range(region_idx)
	state.session:decide(region_idx, side)
	local new_lines = side_lines(state, region, side)

	state.suppress_on_lines = true
	local ok, err =
		pcall(vim.api.nvim_buf_set_lines, state.buffers.center, old_range.start, old_range["end"], false, new_lines)
	state.suppress_on_lines = false
	if not ok then
		error(err)
	end

	if not state.any_dirty then
		view.refresh_center_fillers(state)
	end
	refresh_signs(state, { region_idx })
	return true
end

--- Opens the interactive resolve view for `path` (relative to `cwd`,
--- default the current working directory). `path`'s base/ours/theirs
--- content comes straight from the git index's merge stages — never from
--- the worktree's conflict-marker text.
function M.resolve(path, cwd)
	cwd = cwd or vim.fn.getcwd()
	local stages = gitutil.read_conflict_stages(path, cwd)
	local abs_path = path:match("^/") and path or (cwd .. "/" .. path)

	local state = view.open_resolve(stages.base, stages.ours, stages.theirs, abs_path)
	state.sign_marks = {}
	state.cwd = cwd
	state.path = path

	refresh_signs(state)

	vim.api.nvim_buf_attach(state.buffers.center, false, {
		on_lines = function(_, _, _, firstline, lastline, new_lastline)
			if state.suppress_on_lines then
				return
			end
			local touched = state.session:update(firstline, lastline, new_lastline)
			if #touched > 0 then
				state.any_dirty = true
			end
			refresh_signs(state, touched)
		end,
	})

	vim.api.nvim_create_autocmd("BufWritePost", {
		group = vim.api.nvim_create_augroup("mergetool_resolve_" .. state.buffers.center, { clear = true }),
		buffer = state.buffers.center,
		callback = function()
			gitutil.add(path, cwd)
			vim.notify("mergetool: staged " .. path, vim.log.levels.INFO)
		end,
	})

	keymaps.setup(state, {
		next_conflict = function()
			navigate.next_conflict(state)
		end,
		prev_conflict = function()
			navigate.prev_conflict(state)
		end,
		accept_ours = function()
			local idx = current_conflict_region(state)
			if idx then
				apply_decision(state, idx, "ours")
			else
				vim.notify("mergetool: no conflict at the cursor", vim.log.levels.WARN)
			end
		end,
		accept_theirs = function()
			local idx = current_conflict_region(state)
			if idx then
				apply_decision(state, idx, "theirs")
			else
				vim.notify("mergetool: no conflict at the cursor", vim.log.levels.WARN)
			end
		end,
	})

	return state
end

M._apply_decision = apply_decision
M._region_at_result_line = region_at_result_line

return M
