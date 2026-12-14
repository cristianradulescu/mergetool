--- `git mergetool`'s file-based entry point: $BASE, $LOCAL, $REMOTE are
--- temp files git materializes from the index stages; $MERGED is the real
--- path in the worktree (currently holding conflict-marker text, which we
--- discard — the center buffer starts from the auto-resolved result
--- instead). This is the one place base/ours/theirs content comes from
--- files handed to us rather than the git index directly — CLAUDE.md's
--- non-negotiable architecture decision #1 names this as the sole
--- exception, and it's exactly what `git mergetool` itself hands over.
---
--- Unlike resolve.lua, this never runs `git add`: with `trustExitCode =
--- true` configured (see README), `git mergetool` stages $MERGED itself
--- once this process exits *with a zero status*. So the one thing this
--- adds over resolve.lua is making sure a plain quit-without-resolving
--- reports failure: a VimLeavePre hook force-quits with a nonzero exit
--- code (`cquit`) if any conflict is still undecided, so git never
--- mistakes "the user gave up" for "the user resolved it".

local view = require("mergetool.view")
local interactive = require("mergetool.interactive")

local M = {}

local function read_file(path)
	local f = assert(io.open(path, "rb"))
	local content = f:read("a")
	f:close()
	return content
end

--- Entry point for a `mergetool.<name>.cmd` git config pointing at this
--- tool — see README for the exact config line. `base_path`/`local_path`/
--- `remote_path`/`merged_path` are `$BASE`/`$LOCAL`/`$REMOTE`/`$MERGED` as
--- git substitutes them.
function M.run(base_path, local_path, remote_path, merged_path)
	local state = view.open_resolve(read_file(base_path), read_file(local_path), read_file(remote_path), merged_path)

	-- This nvim exists only for this one file, so closing the view means
	-- exiting. The exit code is git's only signal (trustExitCode): a forced
	-- close with conflicts left must look like "gave up", not "resolved".
	state.on_close = function(_, unresolved)
		vim.cmd(unresolved > 0 and "cquit 1" or "qall")
	end

	interactive.setup(state)

	vim.api.nvim_create_autocmd("VimLeavePre", {
		callback = function()
			if #state.session:unresolved_conflicts() > 0 then
				vim.cmd("cquit 1")
			end
		end,
	})

	return state
end

return M
