--- Three-pane conflict view. Left = ours, center = result, right = theirs.
--- The side panes are always real content from `ours`/`theirs`, read-only,
--- with `virt_lines` extmarks padding the gaps so all three windows scroll
--- in visual lockstep (see CLAUDE.md's ownership-split rule: never
--- synthetic filler *lines*, only virtual ones).
---
--- The center pane has two modes: a read-only scratch buffer (`M.open`,
--- the M6 preview) or a real, editable buffer backed by an actual file on
--- disk (`M.open_resolve`, M7) — the one the user edits and `:w`s.

local mergetool = require("mergetool")

local ns = vim.api.nvim_create_namespace("mergetool_fillers")
local conflict_hl_ns = vim.api.nvim_create_namespace("mergetool_conflict_hl")
local intraline_ns = vim.api.nvim_create_namespace("mergetool_intraline")
local current_ns = vim.api.nvim_create_namespace("mergetool_current")

local M = {}

-- Background highlight groups for conflict blocks, shared across all three
-- panes: since matching rows are already vertically aligned (that's the
-- whole point of the grid), painting a conflict's lines the same color in
-- ours/result/theirs *is* the "these belong together" signal — no literal
-- connector lines needed, unlike JetBrains' merge view. `default = true`
-- means a colorscheme (or the user's own config) can override these
-- without a plugin reload clobbering that override.
M.HL_OURS = "MergetoolOurs"
M.HL_THEIRS = "MergetoolTheirs"
M.HL_DIRTY = "MergetoolDirty"
M.HL_UNRESOLVED = "MergetoolUnresolved"
-- The exact differing sub-word span within a paired-up ours/theirs line —
-- layered on top of HL_OURS/HL_THEIRS's whole-line background. DiffText is
-- the standard vim/neovim group for precisely this ("the changed text
-- within a changed line" in diff mode), so it's the natural default here.
M.HL_INTRALINE = "MergetoolIntraline"
-- Spotlights whichever conflict `]c`/`[c` last landed on, distinguishing
-- it from every other conflict's same static HL_OURS/HL_THEIRS color.
-- Deliberately *not* linked to a group like CurSearch: those set an
-- opaque fg+bg, which as the highest-priority extmark on the line would
-- blot out both syntax highlighting and the intraline highlight sitting
-- underneath it. underline+bold set no colors at all, so it only adds
-- emphasis on top of whatever's already there instead of replacing it.
M.HL_CURRENT = "MergetoolCurrent"
vim.api.nvim_set_hl(0, M.HL_OURS, { link = "DiffChange", default = true })
vim.api.nvim_set_hl(0, M.HL_THEIRS, { link = "DiffAdd", default = true })
vim.api.nvim_set_hl(0, M.HL_DIRTY, { link = "DiffText", default = true })
vim.api.nvim_set_hl(0, M.HL_UNRESOLVED, { link = "DiffDelete", default = true })
vim.api.nvim_set_hl(0, M.HL_INTRALINE, { link = "DiffText", default = true })
vim.api.nvim_set_hl(0, M.HL_CURRENT, { underline = true, bold = true, default = true })

-- Wide enough to paint the full row for any reasonable window width — virt
-- lines have no `hl_eol`-style "extend to end of line" option, so this is
-- the usual workaround (padding text the highlight actually covers).
local UNRESOLVED_FILLER_TEXT = string.rep(" ", 200)

local function read_file(path)
	local f = assert(io.open(path, "rb"))
	local content = f:read("a")
	f:close()
	return content
end

local function strip_eol(line)
	return (line:gsub("\r?\n$", ""))
end

local function to_display_lines(raw_lines)
	local display = {}
	for i, l in ipairs(raw_lines) do
		display[i] = strip_eol(l)
	end
	if #display == 0 then
		display = { "" }
	end
	return display
end

local function set_buf_lines(bufnr, raw_lines)
	local modifiable_before = vim.bo[bufnr].modifiable
	vim.bo[bufnr].modifiable = true
	vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, to_display_lines(raw_lines))
	vim.bo[bufnr].modifiable = modifiable_before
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

--- Smallest index in a monotonic non-decreasing `eff` array (from
--- build_effective) whose value is >= target — i.e. the first grid row
--- that shows real line `target` for this pane. Clamped to the last index
--- when `target` exceeds every entry (scrolled past this pane's last real
--- line, into trailing filler).
local function lower_bound(eff, target)
	local lo, hi = 1, #eff
	if hi == 0 then
		return 1
	end
	while lo < hi do
		local mid = math.floor((lo + hi) / 2)
		if eff[mid] < target then
			lo = mid + 1
		else
			hi = mid
		end
	end
	return lo
end

--- Scrolls left/right to whatever row the center window's current topline
--- maps to. Split out from `setup_scroll_sync` so it's callable directly —
--- `WinScrolled` only fires once a UI has actually redrawn the screen
--- (see `:help WinScrolled`), which headless test runs never do, so this
--- is the part of the sync that can actually be exercised without one.
local function sync_from_center(state)
	if not vim.api.nvim_win_is_valid(state.windows.center) then
		return
	end
	local topline = vim.fn.getwininfo(state.windows.center)[1].topline - 1
	local row = lower_bound(state.eff_c, topline)

	for side, win in pairs({ l = state.windows.left, r = state.windows.right }) do
		if vim.api.nvim_win_is_valid(win) then
			local eff = side == "l" and state.eff_l or state.eff_r
			local target = eff[row] or 0
			vim.api.nvim_win_call(win, function()
				vim.fn.winrestview({ topline = target + 1 })
			end)
		end
	end
end

--- Keeps the read-only left/right panes scrolled to the same grid row as
--- the center window, so browsing a large file stays exactly aligned
--- instead of drifting the way plain 'scrollbind' would (it syncs by
--- proportional topline ratio, not by this tool's actual alignment).
--- Center is the sole leader: it's the real, editable buffer, and
--- programmatically scrolling it in response to a side pane's own scroll
--- could jerk the user's cursor away from whatever they're editing — see
--- CLAUDE.md's "center scrolls authoritatively" rule. Left/right are
--- read-only, so following silently is safe.
local function setup_scroll_sync(state)
	local group = vim.api.nvim_create_augroup("mergetool_scrollsync_" .. state.buffers.center, { clear = true })
	vim.api.nvim_create_autocmd("WinScrolled", {
		group = group,
		pattern = tostring(state.windows.center),
		callback = function()
			sync_from_center(state)
		end,
	})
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

--- `hl_group`, if given, paints every filler row (used for the center pane:
--- a gap there only ever means an undecided conflict, per the "center pane
--- never gets synthetic filler content" rule — every c=nil grid row
--- belongs to one. Left/right fillers are plain alignment padding and
--- pass no highlight.
local function apply_fillers(bufnr, fillers, hl_group)
	vim.api.nvim_buf_clear_namespace(bufnr, ns, 0, -1)
	for _, f in ipairs(fillers) do
		local virt_lines = {}
		for i = 1, f.count do
			virt_lines[i] = hl_group and { { UNRESOLVED_FILLER_TEXT, hl_group } } or { { "" } }
		end
		vim.api.nvim_buf_set_extmark(bufnr, ns, f.line or 0, 0, {
			virt_lines = virt_lines,
			virt_lines_above = f.above,
		})
	end
end

--- Paints `buf`'s lines `[start_line, end_line)` with `hl_group`'s
--- background, returning the extmark id (or `nil` for an empty range —
--- e.g. an undecided conflict's center range, which has no lines yet —
--- since there's nothing to track for later removal). `priority`, if
--- given, lets a caller guarantee this wins over another highlight
--- already covering the same lines (e.g. the current-conflict spotlight
--- over the static per-conflict background).
local function highlight_range(buf, ns2, start_line, end_line, hl_group, priority)
	if start_line >= end_line then
		return nil
	end
	return vim.api.nvim_buf_set_extmark(buf, ns2, start_line, 0, {
		end_row = end_line,
		hl_group = hl_group,
		hl_eol = true,
		priority = priority,
	})
end

--- Highlights every conflict region's `ours`/`theirs` line ranges. Static —
--- unlike the center pane's range, these never change after `open`, so this
--- runs once and is never refreshed.
local function highlight_conflicts(left_buf, right_buf, regions)
	for _, region in ipairs(regions) do
		if region.kind == "conflict" then
			highlight_range(left_buf, conflict_hl_ns, region.ours.start, region.ours["end"], M.HL_OURS)
			highlight_range(right_buf, conflict_hl_ns, region.theirs.start, region.theirs["end"], M.HL_THEIRS)
		end
	end
end

-- Comfortably above the default extmark highlight priority so the
-- spotlight always wins over the static per-conflict background it sits
-- on top of, regardless of insertion order.
local CURRENT_PRIORITY = 5000

--- Spotlights `region_idx`'s ours/theirs lines with a brighter highlight
--- than the rest, distinguishing whichever conflict `]c`/`[c` currently
--- has you on from every other conflict's identical static color — useful
--- orientation in a file with many. Only one conflict is ever spotlighted
--- at a time; clears the previous one first. A non-conflict (or missing)
--- `region_idx` just clears and stops there, same as `highlight_intraline`.
function M.highlight_current(state, region_idx)
	local left_buf, right_buf = state.buffers.left, state.buffers.right
	vim.api.nvim_buf_clear_namespace(left_buf, current_ns, 0, -1)
	vim.api.nvim_buf_clear_namespace(right_buf, current_ns, 0, -1)

	local region = state.regions[region_idx]
	if not region or region.kind ~= "conflict" then
		return
	end

	highlight_range(left_buf, current_ns, region.ours.start, region.ours["end"], M.HL_CURRENT, CURRENT_PRIORITY)
	highlight_range(right_buf, current_ns, region.theirs.start, region.theirs["end"], M.HL_CURRENT, CURRENT_PRIORITY)
end

--- Paints the exact differing sub-word spans between `region_idx`'s
--- paired-up ours/theirs lines — the sub-word diff `mergetool-core`
--- computes but that, until now, nothing in this plugin ever rendered.
--- Computed lazily, on demand, for whichever single conflict is currently
--- in view (never for every conflict up front — see CLAUDE.md's "Lazy
--- intra-line" rule: on a file with 200 conflicts that's the difference
--- between instant and a hang). Always clears the previous highlighting
--- first, since only one conflict's spans are ever shown at a time; a
--- non-conflict (or missing) `region_idx` just clears and stops there.
function M.highlight_intraline(state, region_idx)
	local left_buf, right_buf = state.buffers.left, state.buffers.right
	vim.api.nvim_buf_clear_namespace(left_buf, intraline_ns, 0, -1)
	vim.api.nvim_buf_clear_namespace(right_buf, intraline_ns, 0, -1)

	local region = state.regions[region_idx]
	if not region or region.kind ~= "conflict" then
		return
	end

	-- Clamp to the buffer's actual (EOL-stripped) line length: spans come
	-- from the raw, byte-exact line the tokenizer saw, which may run up to
	-- (or past, for a trailing empty match) the terminator bytes that
	-- never made it into the displayed line.
	local function paint(buf, line0, spans)
		local text = vim.api.nvim_buf_get_lines(buf, line0, line0 + 1, false)[1]
		if not text then
			return
		end
		for _, span in ipairs(spans) do
			local start_col = math.min(span.start, #text)
			local end_col = math.min(span["end"], #text)
			if end_col > start_col then
				vim.api.nvim_buf_set_extmark(buf, intraline_ns, line0, start_col, {
					end_col = end_col,
					hl_group = M.HL_INTRALINE,
				})
			end
		end
	end

	for _, pair in ipairs(state.session:intraline(region_idx)) do
		paint(left_buf, pair.ours_line - 1, pair.ours_spans)
		paint(right_buf, pair.theirs_line - 1, pair.theirs_spans)
	end
end

--- Renames `buf` to `name`, first wiping out any stale buffer already
--- holding that name (bufhidden=wipe means that's only ever a leftover
--- from an earlier resolve of the same file that didn't get cleaned up —
--- nothing else uses these fake URI-style names) so nvim_buf_set_name
--- doesn't fail with "buffer already exists".
local function set_buf_name(buf, name)
	local existing = vim.fn.bufnr(name)
	if existing ~= -1 and existing ~= buf then
		pcall(vim.api.nvim_buf_delete, existing, { force = true })
	end
	pcall(vim.api.nvim_buf_set_name, buf, name)
end

local function new_scratch_buf(name)
	local buf = vim.api.nvim_create_buf(false, true)
	vim.bo[buf].buftype = "nofile"
	vim.bo[buf].swapfile = false
	vim.bo[buf].bufhidden = "wipe"
	if name then
		set_buf_name(buf, name)
	end
	return buf
end

--- Shared setup for both `M.open` (scratch center) and `M.open_resolve`
--- (real center buffer at `center_path`). `filetype_hint` is a filename
--- (not necessarily any actual buffer's own name) used purely to detect
--- what filetype the left/right scratch buffers should have — they're
--- anonymous (`buftype=nofile`, no name), so nvim's own filetype detection
--- never fires for them and they'd otherwise get no syntax/treesitter
--- highlighting at all, unlike the center buffer (a real named file).
local function open_common(base_bytes, ours_bytes, theirs_bytes, center_path, filetype_hint)
	local core = mergetool.core()
	local session = core.open({ base = base_bytes, ours = ours_bytes, theirs = theirs_bytes })

	local grid = session:grid()
	local regions = session:regions()
	local filetype = vim.filetype.match({ filename = filetype_hint })
	local basename = vim.fn.fnamemodify(filetype_hint or "conflict", ":t")

	vim.cmd("tabnew")
	local center_win = vim.api.nvim_get_current_win()
	-- `:tabnew` creates its own throwaway empty buffer for the new window;
	-- once we swap in the real one below, that throwaway buffer is still a
	-- real, listed, unnamed buffer nobody's displaying — left alone, it
	-- shows up as a stray "[No Name]" entry in any bufferline/tabline.
	local tabnew_scratch_buf = vim.api.nvim_win_get_buf(center_win)
	local center_buf
	if center_path then
		center_buf = vim.fn.bufadd(center_path)
		vim.fn.bufload(center_buf)
		vim.bo[center_buf].swapfile = false
	else
		center_buf = new_scratch_buf("result://" .. basename)
	end
	vim.api.nvim_win_set_buf(center_win, center_buf)
	if tabnew_scratch_buf ~= center_buf then
		pcall(vim.api.nvim_buf_delete, tabnew_scratch_buf, { force = true })
	end

	vim.api.nvim_set_current_win(center_win)
	vim.cmd("leftabove vsplit")
	local left_win = vim.api.nvim_get_current_win()
	local left_buf = new_scratch_buf("ours://" .. basename)
	vim.api.nvim_win_set_buf(left_win, left_buf)

	vim.api.nvim_set_current_win(center_win)
	vim.cmd("rightbelow vsplit")
	local right_win = vim.api.nvim_get_current_win()
	local right_buf = new_scratch_buf("theirs://" .. basename)
	vim.api.nvim_win_set_buf(right_win, right_buf)

	if filetype then
		-- The center buffer is real and named, so nvim already detects its
		-- filetype on its own; set it explicitly anyway so all three panes
		-- agree even if that detection ever disagreed with filetype_hint.
		vim.bo[left_buf].filetype = filetype
		vim.bo[center_buf].filetype = filetype
		vim.bo[right_buf].filetype = filetype
	end

	set_buf_lines(left_buf, session:ours_lines())
	set_buf_lines(right_buf, session:theirs_lines())
	highlight_conflicts(left_buf, right_buf, regions)

	vim.bo[center_buf].modifiable = true
	set_buf_lines(center_buf, session:result().lines)
	if not center_path then
		vim.bo[center_buf].modifiable = false
	end

	apply_fillers(left_buf, compute_fillers(grid, "l"))
	apply_fillers(center_buf, compute_fillers(grid, "c"), M.HL_UNRESOLVED)
	apply_fillers(right_buf, compute_fillers(grid, "r"))

	vim.api.nvim_set_current_win(center_win)

	local state = {
		session = session,
		grid = grid,
		regions = regions,
		-- The tab `:tabnew` just created, so closing can target exactly this
		-- one even if the user has since switched to (or opened) others.
		tabpage = vim.api.nvim_get_current_tabpage(),
		windows = { left = left_win, center = center_win, right = right_win },
		buffers = { left = left_buf, center = center_buf, right = right_buf },
		eff_l = build_effective(grid, "l"),
		eff_c = build_effective(grid, "c"),
		eff_r = build_effective(grid, "r"),
		-- Sentinel meaning "haven't navigated yet" — see navigate.next_conflict
		-- for why this must be distinct from a real row index.
		current_row = 0,
		-- Set by resolve.lua while applying a decision or otherwise
		-- programmatically editing the center buffer, so its own on_lines
		-- listener doesn't mistake that for a manual edit.
		suppress_on_lines = false,
		-- Once any region has been manually edited, Rust's region line
		-- numbers for it are advisory only (ownership-split rule) — a
		-- fresh grid() could misattribute lines around it, so callers must
		-- stop calling refresh_center_fillers once this is true.
		any_dirty = false,
	}

	setup_scroll_sync(state)

	return state
end

--- Read-only three-pane preview from three file paths (M6).
function M.open(base_path, ours_path, theirs_path)
	return open_common(read_file(base_path), read_file(ours_path), read_file(theirs_path), nil, ours_path)
end

--- Three-pane resolve view (M7): a real, editable center buffer backed by
--- `center_path`, with `base_bytes`/`ours_bytes`/`theirs_bytes` already
--- read from wherever the caller got them (e.g. the git index).
function M.open_resolve(base_bytes, ours_bytes, theirs_bytes, center_path)
	return open_common(base_bytes, ours_bytes, theirs_bytes, center_path, center_path)
end

--- Recomputes and reapplies just the center pane's virt_lines fillers from
--- a fresh grid(). Only correct while `state.any_dirty` is false — see
--- that field's doc comment.
function M.refresh_center_fillers(state)
	state.grid = state.session:grid()
	apply_fillers(state.buffers.center, compute_fillers(state.grid, "c"), M.HL_UNRESOLVED)
	state.eff_c = build_effective(state.grid, "c")
end

-- Exposed so interactive.lua can paint the center pane's range with the
-- same namespace/helper — its range is dynamic (depends on decisions),
-- unlike ours/theirs, so it can't just be set once here at open time.
M.filler_ns = ns
M.conflict_hl_ns = conflict_hl_ns
M.highlight_range = highlight_range
M.intraline_ns = intraline_ns
M.current_ns = current_ns

M._strip_eol = strip_eol
M._compute_fillers = compute_fillers
M._build_effective = build_effective
M._apply_fillers = apply_fillers
M._lower_bound = lower_bound
M._sync_from_center = sync_from_center

return M
