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
--- stages (1/2/3), via `git ls-files -u` + `git cat-file blob`. Errors if
--- the path doesn't have all three stages (i.e. isn't actually conflicted,
--- or is conflicted in a way with no common ancestor).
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

	if not (blobs[1] and blobs[2] and blobs[3]) then
		error(
			"mergetool: " .. path .. " doesn't have base/ours/theirs stages in the index (is it actually conflicted?)"
		)
	end

	local function cat(sha)
		local cok, content = run({ "cat-file", "blob", sha }, cwd)
		if not cok then
			error("mergetool: git cat-file blob " .. sha .. " failed: " .. content)
		end
		return content
	end

	return { base = cat(blobs[1]), ours = cat(blobs[2]), theirs = cat(blobs[3]) }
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
