--- Git glue: reads a conflicted path's three merge stages straight from
--- the index (never from the worktree's conflict-marker text — see
--- CLAUDE.md's "input comes from the git index" rule) and stages the
--- resolved file afterward. No merge logic lives here, just process I/O.

local M = {}

--- Runs `git <args...>` (optionally in `cwd`), blocking. Returns
--- `ok, stdout_or_stderr` — raw bytes, never text-normalized, since blob
--- content must stay byte-exact.
local function run(args, cwd)
	local cmd = { "git" }
	if cwd then
		table.insert(cmd, "-C")
		table.insert(cmd, cwd)
	end
	vim.list_extend(cmd, args)
	local result = vim.system(cmd, { text = false }):wait()
	if result.code ~= 0 then
		return false, (result.stderr or "")
	end
	return true, result.stdout or ""
end

--- Reads `path`'s base/ours/theirs content from the git index's merge
--- stages (1/2/3), via `git ls-files -u` + `git cat-file blob`. Stage 1
--- (base) is genuinely absent for an add/add conflict — both sides created
--- the path independently, so there's no common ancestor to diff against —
--- git itself treats that case as an empty ancestor (e.g. `merge-recursive`
--- synthesizes an empty blob), so we do too. Stages 2 and 3 (ours/theirs)
--- are never optional: without both of those there's nothing to resolve,
--- so that's still an error (not actually conflicted, or already resolved).
function M.read_conflict_stages(path, cwd)
	local ok, out = run({ "ls-files", "-u", "--", path }, cwd)
	if not ok then
		error("mergetool: git ls-files -u failed: " .. out)
	end

	local blobs = {}
	for line in out:gmatch("[^\n]+") do
		-- "<mode> <sha> <stage>\t<path>"
		local sha, stage = line:match("^%d+ (%x+) (%d+)\t")
		if sha and stage then
			blobs[tonumber(stage)] = sha
		end
	end

	if not (blobs[2] and blobs[3]) then
		error("mergetool: " .. path .. " doesn't have ours/theirs stages in the index (is it actually conflicted?)")
	end

	local function cat(sha)
		local cok, content = run({ "cat-file", "blob", sha }, cwd)
		if not cok then
			error("mergetool: git cat-file blob " .. sha .. " failed: " .. content)
		end
		return content
	end

	return { base = blobs[1] and cat(blobs[1]) or "", ours = cat(blobs[2]), theirs = cat(blobs[3]) }
end

--- Stages `path` (`git add`) once the user has saved their resolution.
function M.add(path, cwd)
	local ok, out = run({ "add", "--", path }, cwd)
	if not ok then
		error("mergetool: git add failed: " .. out)
	end
end

M._run = run

return M
