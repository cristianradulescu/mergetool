--- The interactive entry point (M7) for resolving a conflict already
--- recorded in the git index: reads the path's merge stages from there
--- (never from the worktree's conflict-marker text), opens the three-pane
--- view with a real, editable center buffer, and stages the file
--- (`git add`) after each save. See `driver.lua` for the `git mergetool`
--- file-based entry point instead.

local gitutil = require("mergetool.git")
local view = require("mergetool.view")
local interactive = require("mergetool.interactive")

local M = {}

--- Opens the interactive resolve view for `path` (relative to `cwd`,
--- default the current working directory).
function M.resolve(path, cwd)
	cwd = cwd or vim.fn.getcwd()
	local stages = gitutil.read_conflict_stages(path, cwd)
	local abs_path = path:match("^/") and path or (cwd .. "/" .. path)

	local state = view.open_resolve(stages.base, stages.ours, stages.theirs, abs_path)
	state.cwd = cwd
	state.path = path

	interactive.setup(state, {
		on_write = function()
			gitutil.add(path, cwd)
			vim.notify("mergetool: staged " .. path, vim.log.levels.INFO)
		end,
	})

	return state
end

return M
