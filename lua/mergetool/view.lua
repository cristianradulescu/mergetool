--- Read-only three-pane conflict view (M6). Left = ours, center = result,
--- right = theirs. Populates each buffer with that side's real content
--- (never synthetic filler lines — see CLAUDE.md's ownership-split rule)
--- and pads the gaps with `virt_lines` extmarks so all three windows scroll
--- in visual lockstep.
---
--- M7 will make the center buffer the user's real, editable file; for now
--- (read-only view) it just shows the auto-resolved result.

local mergetool = require("mergetool")

local ns = vim.api.nvim_create_namespace("mergetool_fillers")

local M = {}

local function read_file(path)
	local f = assert(io.open(path, "rb"))
	local content = f:read("a")
	f:close()
	return content
end

local function strip_eol(line)
	return (line:gsub("\r?\n$", ""))
end

local function set_buf_lines(bufnr, raw_lines)
	local display = {}
	for i, l in ipairs(raw_lines) do
		display[i] = strip_eol(l)
	end
	if #display == 0 then
		display = { "" }
	end
	vim.bo[bufnr].modifiable = true
	vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, display)
	vim.bo[bufnr].modifiable = false
end

--- For each grid row, the pane's real (0-based) line at-or-before that
--- row — i.e. "which line should this window be showing if we're looking
--- at this row", forward-filled across the gaps where this pane is nil.
local function build_effective(grid, key)
	local eff = {}
	local last = 0
	for i, row in ipairs(grid) do
		if row[key] ~= nil then
			last = row[key]
		end
		eff[i] = last
	end
	return eff
end

--- Collects the runs of nil in `grid[i][key]` into virt_lines placements:
--- `{ line = <0-based real line to anchor on, or nil for "before the very
--- first real line">, count = <how many blank virtual lines>, above =
--- <anchor before line 0> }`.
local function compute_fillers(grid, key)
	local fillers = {}
	local pending = 0
	local last_real = nil
	for _, row in ipairs(grid) do
		local v = row[key]
		if v ~= nil then
			if pending > 0 then
				table.insert(fillers, { line = last_real, count = pending, above = last_real == nil })
				pending = 0
			end
			last_real = v
		else
			pending = pending + 1
		end
	end
	if pending > 0 then
		table.insert(fillers, { line = last_real, count = pending, above = last_real == nil })
	end
	return fillers
end

local function apply_fillers(bufnr, fillers)
	vim.api.nvim_buf_clear_namespace(bufnr, ns, 0, -1)
	for _, f in ipairs(fillers) do
		local virt_lines = {}
		for i = 1, f.count do
			virt_lines[i] = { { "" } }
		end
		vim.api.nvim_buf_set_extmark(bufnr, ns, f.line or 0, 0, {
			virt_lines = virt_lines,
			virt_lines_above = f.above,
		})
	end
end

local function new_scratch_buf()
	local buf = vim.api.nvim_create_buf(false, true)
	vim.bo[buf].buftype = "nofile"
	vim.bo[buf].swapfile = false
	vim.bo[buf].bufhidden = "wipe"
	return buf
end

--- Opens the three-pane view for `base`/`ours`/`theirs` file paths in a new
--- tab. Returns a state table used by `mergetool.navigate`.
function M.open(base_path, ours_path, theirs_path)
	local core = mergetool.core()
	local session = core.open({
		base = read_file(base_path),
		ours = read_file(ours_path),
		theirs = read_file(theirs_path),
	})

	local grid = session:grid()
	local regions = session:regions()

	vim.cmd("tabnew")
	local center_win = vim.api.nvim_get_current_win()
	local center_buf = new_scratch_buf()
	vim.api.nvim_win_set_buf(center_win, center_buf)

	vim.api.nvim_set_current_win(center_win)
	vim.cmd("leftabove vsplit")
	local left_win = vim.api.nvim_get_current_win()
	local left_buf = new_scratch_buf()
	vim.api.nvim_win_set_buf(left_win, left_buf)

	vim.api.nvim_set_current_win(center_win)
	vim.cmd("rightbelow vsplit")
	local right_win = vim.api.nvim_get_current_win()
	local right_buf = new_scratch_buf()
	vim.api.nvim_win_set_buf(right_win, right_buf)

	set_buf_lines(left_buf, session:ours_lines())
	set_buf_lines(right_buf, session:theirs_lines())
	set_buf_lines(center_buf, session:result().lines)

	apply_fillers(left_buf, compute_fillers(grid, "l"))
	apply_fillers(center_buf, compute_fillers(grid, "c"))
	apply_fillers(right_buf, compute_fillers(grid, "r"))

	vim.api.nvim_set_current_win(center_win)

	return {
		session = session,
		grid = grid,
		regions = regions,
		windows = { left = left_win, center = center_win, right = right_win },
		buffers = { left = left_buf, center = center_buf, right = right_buf },
		eff_l = build_effective(grid, "l"),
		eff_c = build_effective(grid, "c"),
		eff_r = build_effective(grid, "r"),
		-- Sentinel meaning "haven't navigated yet" — see navigate.next_conflict
		-- for why this must be distinct from a real row index.
		current_row = 0,
	}
end

M._strip_eol = strip_eol
M._compute_fillers = compute_fillers
M._build_effective = build_effective

return M
