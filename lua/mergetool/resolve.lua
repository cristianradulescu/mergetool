--- The interactive entry point (M7) for resolving a conflict already
--- recorded in the git index: reads the path's merge stages from there
--- (never from the worktree's conflict-marker text), opens the three-pane
--- view with a real, editable center buffer, and stages the file
--- (`git add`) on save once every conflict is resolved. See `driver.lua`
--- for the `git mergetool` file-based entry point instead.

local gitutil = require("mergetool.git")
local view = require("mergetool.view")
local interactive = require("mergetool.interactive")

local M = {}

--- Open sessions by center buffer, so `:Mergetool` on a file that already
--- has one jumps back to it. Opening a second session on the same buffer
--- would reset the augroups keyed by that buffer and leave the first
--- session half-wired.
local active = {}

--- Opens the interactive resolve view for `path` (relative to `cwd`,
--- default the current working directory, or absolute).
function M.resolve(path, cwd)
	cwd = cwd or vim.fn.getcwd()
	local stages = gitutil.read_conflict_stages(path, cwd)
	local abs_path = path:match("^/") and path or (cwd .. "/" .. path)

	local state = view.open_resolve(stages.base, stages.ours, stages.theirs, abs_path)
	state.cwd = cwd
	state.path = path

	interactive.setup(state, {
		on_write = function()
			-- `git add` is what tells git the conflict is resolved, so a save
			-- partway through must not stage: it would mark the file merged
			-- with conflicts still undecided.
			local unresolved = #state.session:unresolved_conflicts()
			if unresolved > 0 then
				vim.notify(
					string.format("mergetool: saved %s, not staged (%d conflict(s) unresolved)", path, unresolved),
					vim.log.levels.WARN
				)
				return
			end
			gitutil.add(path, cwd)
			vim.notify("mergetool: staged " .. path, vim.log.levels.INFO)
		end,
	})

	active[state.buffers.center] = state
	return state
end

--- The file `bufnr` stands for: its own name for a normal file buffer, or
--- the worktree file behind a fugitive:// buffer (via fugitive's own
--- FugitiveReal, so its URL format isn't hard-coded here). nil if neither.
local function real_path(bufnr)
	local name = vim.api.nvim_buf_get_name(bufnr)
	if name:match("^fugitive://") then
		if vim.fn.exists("*FugitiveReal") == 1 then
			local real = vim.fn.FugitiveReal(name)
			if real ~= "" and not real:match("^fugitive://") then
				return real
			end
		end
		return nil
	end
	if name == "" or vim.bo[bufnr].buftype ~= "" then
		return nil
	end
	return name
end

--- `:Mergetool [file]`: opens the resolve view for `file`, or the current
--- buffer's file. Runs git from the file's own directory, so it works
--- whatever nvim's cwd is and in any repo. Errors (not a file, not
--- conflicted) are reported with vim.notify rather than a traceback.
function M.command(arg)
	local path
	if arg and arg ~= "" then
		path = vim.fn.fnamemodify(vim.fn.expand(arg), ":p")
	else
		path = real_path(vim.api.nvim_get_current_buf())
		if not path then
			vim.notify("mergetool: current buffer isn't a file; use :Mergetool <file>", vim.log.levels.ERROR)
			return nil
		end
	end
	path = vim.fn.fnamemodify(path, ":p")

	local existing_buf = vim.fn.bufnr(path)
	local existing = existing_buf ~= -1 and active[existing_buf]
	if existing and not existing.closed and vim.api.nvim_tabpage_is_valid(existing.tabpage) then
		vim.api.nvim_set_current_tabpage(existing.tabpage)
		return existing
	end

	local ok, result = pcall(M.resolve, path, vim.fn.fnamemodify(path, ":h"))
	if not ok then
		-- Strip the "file:line:" prefix error() adds; the message already says what's wrong.
		local msg = tostring(result):gsub("^.-mergetool:", "mergetool:")
		vim.notify(msg, vim.log.levels.ERROR)
		return nil
	end
	return result
end

return M
