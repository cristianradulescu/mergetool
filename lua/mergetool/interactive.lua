--- Shared interactive machinery for a resolve view: gutter signs,
--- accept-ours/accept-theirs decision application, `on_lines` wiring, and
--- keymaps. Used by both `resolve.lua` (content from the git index) and
--- `driver.lua` (content from `git mergetool`'s $BASE/$LOCAL/$REMOTE
--- files) — the only difference between those two is where base/ours/
--- theirs content comes from and what (if anything) happens after a save.

local view = require("mergetool.view")
local navigate = require("mergetool.navigate")
local keymaps = require("mergetool.keymaps")

local M = {}

local sign_ns = vim.api.nvim_create_namespace("mergetool_signs")

local teardown

local function side_lines(state, region, side)
	local doc_lines = side == "ours" and state.session:ours_lines() or state.session:theirs_lines()
	local doc_range = side == "ours" and region.ours or region.theirs
	local out = {}
	for i = doc_range.start, doc_range["end"] - 1 do
		out[#out + 1] = view._strip_eol(doc_lines[i + 1])
	end
	return out
end

--- Places (or clears) one gutter sign plus one background highlight for
--- region `idx`: "!"/error for an unresolved conflict, "M"/warning for one
--- the user has hand-edited since it was last decided; the background
--- otherwise matches whichever side (view.HL_OURS/HL_THEIRS) the center
--- pane currently shows for this conflict, or view.HL_DIRTY once hand-
--- edited — the same color view.lua already paints the ours/theirs panes
--- with for this region, so the block reads as one color across all three
--- panes regardless of decision state. `state.unresolved_set` must be
--- refreshed by the caller first.
local function set_sign(state, idx)
	local center = state.buffers.center

	if state.sign_marks[idx] then
		pcall(vim.api.nvim_buf_del_extmark, center, sign_ns, state.sign_marks[idx])
		state.sign_marks[idx] = nil
	end
	if state.hl_marks[idx] then
		pcall(vim.api.nvim_buf_del_extmark, center, view.conflict_hl_ns, state.hl_marks[idx])
		state.hl_marks[idx] = nil
	end

	local region = state.regions[idx]
	if region.kind ~= "conflict" then
		return
	end

	local text, sign_hl
	local dirty = state.session:is_dirty(idx)
	if state.unresolved_set[idx] then
		text, sign_hl = "!", "ErrorMsg"
	elseif dirty then
		text, sign_hl = "M", "WarningMsg"
	end

	local range = state.session:result_range(idx)

	if text then
		local line_count = vim.api.nvim_buf_line_count(center)
		-- An undecided conflict contributes zero real lines (ownership-split
		-- rule: no synthetic filler content in the center buffer), so
		-- range.start is *not* "this conflict's line" — it's numerically
		-- identical to wherever the next real region happens to start.
		-- Anchoring there makes the sign look like it belongs to unrelated
		-- following content. Anchor to the preceding real line instead,
		-- which is also where `]c` navigation lands for this conflict.
		local line
		if range.start == range["end"] then
			line = math.max(range.start - 1, 0)
		else
			line = range.start
		end
		line = math.min(line, math.max(line_count - 1, 0))
		local ok, id = pcall(vim.api.nvim_buf_set_extmark, center, sign_ns, line, 0, {
			sign_text = text,
			sign_hl_group = sign_hl,
		})
		if ok then
			state.sign_marks[idx] = id
		end
	end

	local center_hl
	if dirty then
		center_hl = view.HL_DIRTY
	else
		local decision = state.session:decision(idx)
		if decision == "ours" then
			center_hl = view.HL_OURS
		elseif decision == "theirs" then
			center_hl = view.HL_THEIRS
		end
	end
	if center_hl then
		local ok, id = pcall(view.highlight_range, center, view.conflict_hl_ns, range.start, range["end"], center_hl)
		if ok and id then
			state.hl_marks[idx] = id
		end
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
	-- An undecided conflict contributes zero real lines (ownership-split
	-- rule), so its range is a single point equal to wherever the next
	-- real region starts — and its sign is anchored one line earlier, on
	-- the last real line *before* the gap (see set_sign). Check conflicts
	-- first so cursor on either the preceding or the following real line
	-- reaches it; otherwise the general scan below would always resolve
	-- to whichever real region already owns that line.
	for idx = 1, #state.regions do
		local region = state.regions[idx]
		if region.kind == "conflict" then
			local r = state.session:result_range(idx)
			if r.start == r["end"] and (line0 == r.start or line0 == r.start - 1) then
				return idx
			end
		end
	end
	for idx = 1, #state.regions do
		local r = state.session:result_range(idx)
		if line0 >= r.start and line0 < r["end"] then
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

	-- Neovim can never show a truly empty buffer (it always has at least
	-- one line, even a blank one), but Rust's model can: if nothing has
	-- ever been decided or edited and the whole document started with no
	-- resolvable content at all (e.g. an add/add conflict spanning the
	-- entire file), that first physical line is a placeholder blank line
	-- nvim supplied on its own — Rust never counted it, so its range for
	-- this region still starts at `[0, 0)`. Left alone, replacing that
	-- empty range would insert new content *before* the placeholder and
	-- leave it behind as an orphan blank line. Absorb it into this edit
	-- instead; once real content exists, the buffer and Rust's line
	-- counts agree again and this never triggers again.
	local center = state.buffers.center
	if
		old_range.start == 0
		and old_range["end"] == 0
		and vim.api.nvim_buf_line_count(center) == 1
		and vim.api.nvim_buf_get_lines(center, 0, 1, false)[1] == ""
	then
		old_range = { start = 0, ["end"] = 1 }
	end

	state.session:decide(region_idx, side)
	local new_lines = side_lines(state, region, side)

	state.suppress_on_lines = true
	local ok, err = pcall(vim.api.nvim_buf_set_lines, center, old_range.start, old_range["end"], false, new_lines)
	state.suppress_on_lines = false
	if not ok then
		error(err)
	end

	if not state.any_dirty then
		view.refresh_center_fillers(state)
	end
	refresh_signs(state, { region_idx })
	navigate.refresh_quickfix(state)
	navigate.notify_progress(state, region_idx)
	return true
end

--- Detaches the session from the center buffer, which is the user's real
--- file buffer and stays open after the view closes: its signs,
--- highlights, fillers, keymaps, command, autocmds, and quickfix list all
--- go. Left/right need nothing: they're bufhidden=wipe, so they vanish
--- with their windows. Idempotent; reached from M.close and from TabClosed.
teardown = function(state)
	if state.closed then
		return
	end
	state.closed = true
	local center = state.buffers.center

	for _, prefix in ipairs({ "mergetool_scrollsync_", "mergetool_interactive_", "mergetool_close_" }) do
		pcall(vim.api.nvim_del_augroup_by_name, prefix .. center)
	end

	if vim.api.nvim_buf_is_valid(center) then
		for _, ns in ipairs({ sign_ns, view.filler_ns, view.conflict_hl_ns, view.intraline_ns, view.current_ns }) do
			vim.api.nvim_buf_clear_namespace(center, ns, 0, -1)
		end
		keymaps.teardown(state)
		pcall(vim.api.nvim_buf_del_user_command, center, "MergetoolClose")
	end

	navigate.release_quickfix(state)
end

--- Wires signs, `on_lines` -> `session:update`, and the default keymaps
--- onto `state` (from `view.open` or `view.open_resolve`). `opts.on_write`,
--- if given, runs after each `BufWritePost` on the center buffer (e.g.
--- `resolve.lua`'s `git add`; `driver.lua` passes nothing, since `git
--- mergetool` stages $MERGED itself once this process exits).
function M.setup(state, opts)
	opts = opts or {}
	state.sign_marks = {}
	state.hl_marks = {}
	refresh_signs(state)
	navigate.populate_quickfix(state)

	vim.api.nvim_buf_attach(state.buffers.center, false, {
		on_lines = function(_, _, _, firstline, lastline, new_lastline)
			-- Returning true detaches: after close the center buffer is just
			-- the user's file again, and edits must stop reaching the session.
			if state.closed then
				return true
			end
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

	if opts.on_write then
		vim.api.nvim_create_autocmd("BufWritePost", {
			group = vim.api.nvim_create_augroup("mergetool_interactive_" .. state.buffers.center, { clear = true }),
			buffer = state.buffers.center,
			callback = opts.on_write,
		})
	end

	-- Catches every other way out of the tab (`:tabclose`, `:q` in each
	-- pane, ...) so it gets the same teardown as M.close.
	vim.api.nvim_create_autocmd("TabClosed", {
		group = vim.api.nvim_create_augroup("mergetool_close_" .. state.buffers.center, { clear = true }),
		callback = function()
			if not vim.api.nvim_tabpage_is_valid(state.tabpage) then
				teardown(state)
			end
		end,
	})

	for _, buf in pairs(state.buffers) do
		vim.api.nvim_buf_create_user_command(buf, "MergetoolClose", function(cmd)
			M.close(state, { force = cmd.bang })
		end, { bang = true, desc = "mergetool: close the merge view (! to close with conflicts unresolved)" })
	end

	keymaps.setup(state, {
		close = function()
			M.close(state)
		end,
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
end

--- Closes the merge view. Unless `opts.force`, refuses while any conflict
--- is unresolved. Once everything is resolved it writes the center buffer
--- first, which in resolve mode fires the usual BufWritePost `git add`.
--- What closing means is up to the entry point: `state.on_close` if set
--- (driver.lua quits nvim), otherwise close just this tab. Returns true
--- if the view was closed.
function M.close(state, opts)
	opts = opts or {}
	if state.closed then
		return true
	end
	local center = state.buffers.center
	local unresolved = #state.session:unresolved_conflicts()

	if unresolved > 0 and not opts.force then
		vim.notify(
			string.format(
				"mergetool: %d conflict(s) still unresolved — resolve them, or :MergetoolClose! to close anyway",
				unresolved
			),
			vim.log.levels.WARN
		)
		return false
	end

	if unresolved == 0 and vim.api.nvim_buf_is_valid(center) and vim.bo[center].modified then
		local ok, err = pcall(vim.api.nvim_buf_call, center, function()
			vim.cmd("write")
		end)
		if not ok then
			vim.notify("mergetool: not closing, write failed: " .. tostring(err), vim.log.levels.ERROR)
			return false
		end
	end

	if state.on_close then
		state.on_close(state, unresolved)
		return true
	end

	-- Teardown first, so the TabClosed handler finds nothing left to do.
	teardown(state)

	if vim.api.nvim_tabpage_is_valid(state.tabpage) then
		if #vim.api.nvim_list_tabpages() > 1 then
			-- `!` hides rather than refuses a still-modified center buffer
			-- (the force-close case): the buffer, unsaved edits included,
			-- stays in the buffer list exactly as the user left it.
			vim.cmd(vim.api.nvim_tabpage_get_number(state.tabpage) .. "tabclose!")
		else
			-- Can't close the last tab; drop the side panes and leave the
			-- result window as an ordinary window on the file.
			for _, win in ipairs({ state.windows.left, state.windows.right }) do
				if vim.api.nvim_win_is_valid(win) then
					pcall(vim.api.nvim_win_close, win, true)
				end
			end
		end
	end
	return true
end

M._apply_decision = apply_decision
M._region_at_result_line = region_at_result_line

return M
