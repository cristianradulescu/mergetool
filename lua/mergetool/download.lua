--- First-load download of a prebuilt native module (M8). Neovim plugin
--- installers don't run `cargo build`, so if this repo's own `target/`
--- build isn't present, fetch the matching release asset instead — the
--- `blink.cmp` pattern CLAUDE.md's open questions section names, minus
--- the pure-Lua fallback (deferred, per that same note).
---
--- Split from platform.lua's pure naming logic so the network/filesystem
--- parts (`download_asset`, `install_archive`) can be exercised against a
--- local fake archive in tests without ever making a real request.

local platform = require("mergetool.platform")

local M = {}

M.default_repo = "cristianr/mergetool" -- placeholder until this is actually published; override via opts.repo

function M.cache_dir()
	return vim.fn.stdpath("data") .. "/mergetool"
end

--- Extracts `archive_path` (a `.tar.gz` or `.zip`, by extension) into
--- `dest_dir`, creating it if needed. Shells out to `tar`/`unzip` — this
--- runs at most once per version, not a hot path, so a real archive
--- reader dependency isn't worth it. Returns `true`, or `false, message`.
function M.install_archive(archive_path, dest_dir)
	vim.fn.mkdir(dest_dir, "p")

	local cmd
	if archive_path:match("%.zip$") then
		cmd = { "unzip", "-o", archive_path, "-d", dest_dir }
	else
		cmd = { "tar", "xzf", archive_path, "-C", dest_dir }
	end

	local result = vim.system(cmd, { text = true }):wait()
	if result.code ~= 0 then
		return false, (result.stderr or "") ~= "" and result.stderr or ("extraction failed: " .. cmd[1])
	end
	return true
end

--- Downloads `url` to `dest_path` via `curl` (present on every platform we
--- ship release assets for, including Windows since 10 1803). Returns
--- `true`, or `false, message`.
function M.download_asset(url, dest_path)
	local result = vim.system({ "curl", "-fsSL", "-o", dest_path, url }, { text = true }):wait()
	if result.code ~= 0 then
		return false, (result.stderr or "") ~= "" and result.stderr or "download failed"
	end
	return true
end

--- Ensures a native module is available, in order:
---   1. an in-repo dev build (`target/release`, `target/debug` — for
---      working on this repo itself, handled by init.lua before this is
---      ever called);
---   2. a previously downloaded copy in `cache_dir()`;
---   3. a fresh download of the matching release asset.
--- Returns the directory to add to `package.cpath`, or `nil, message`.
---
--- `opts.repo` (default `M.default_repo`) and `opts.version` (default
--- `"latest"`, meaning the release named by GitHub's `/releases/latest`
--- redirect) let a fork or a pinned install point elsewhere.
function M.ensure_native_module(opts)
	opts = opts or {}
	local repo = opts.repo or M.default_repo
	local version = opts.version or "latest"

	local triple, err = platform.target_triple()
	if not triple then
		return nil, err
	end

	local cache = M.cache_dir()
	local module_path = cache .. "/" .. platform.native_module_filename(triple)
	if vim.fn.filereadable(module_path) == 1 then
		return cache
	end

	local asset = platform.asset_name(triple)
	local url = version == "latest" and string.format("https://github.com/%s/releases/latest/download/%s", repo, asset)
		or string.format("https://github.com/%s/releases/download/%s/%s", repo, version, asset)

	local tmp_archive = vim.fn.tempname() .. "-" .. asset
	local dl_ok, dl_err = M.download_asset(url, tmp_archive)
	if not dl_ok then
		return nil, "failed to download " .. url .. ": " .. dl_err
	end

	local install_ok, install_err = M.install_archive(tmp_archive, cache)
	os.remove(tmp_archive)
	if not install_ok then
		return nil, "failed to extract " .. tmp_archive .. ": " .. install_err
	end

	if vim.fn.filereadable(module_path) == 0 then
		return nil, "downloaded archive from " .. url .. " didn't contain the expected native module"
	end

	return cache
end

return M
