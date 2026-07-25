--- Loader for the native mergetool_core module. No merge logic lives in
--- this plugin (per CLAUDE.md) — everything here is either FFI glue or
--- pure Neovim rendering.
---
--- Tries, in order: an in-repo dev build (`target/release`, `target/debug`
--- — for working on this repo itself), then a cached or freshly
--- downloaded release asset matching the running platform (see
--- download.lua) — the latter is what a real plugin install (with no
--- `cargo build` of its own) falls back to.

local platform = require("mergetool.platform")
local download = require("mergetool.download")

local M = {}

--- Directory two levels up from this file (lua/mergetool/init.lua -> repo root).
local function plugin_root()
	local source = debug.getinfo(1, "S").source:sub(2)
	return vim.fn.fnamemodify(source, ":p:h:h:h")
end

--- Adds `dir/filename` to package.cpath if it isn't already there. No `?`
--- wildcard needed: `require`'s symbol lookup (`luaopen_mergetool_core`)
--- is independent of how the file was found, so an exact literal path
--- works exactly as well as a templated one.
local function add_cpath(dir, filename)
	local entry = dir .. "/" .. filename
	if not package.cpath:find(entry, 1, true) then
		package.cpath = entry .. ";" .. package.cpath
	end
end

local native
M._opts = {}

--- Configures how a missing native module gets fetched — see
--- `download.ensure_native_module` for `opts.repo`/`opts.version`.
function M.setup(opts)
	M._opts = opts or {}
end

--- Returns the native `mergetool_core` module, loading (and, if needed,
--- downloading) it on first use.
function M.core()
	if native then
		return native
	end

	local triple, triple_err = platform.target_triple()
	if not triple then
		error("mergetool: " .. triple_err)
	end
	local filename = platform.native_module_filename(triple)

	local root = plugin_root()
	add_cpath(root .. "/target/release", filename)
	add_cpath(root .. "/target/debug", filename)

	local ok, mod = pcall(require, "mergetool_core")
	if not ok then
		local cache, download_err = download.ensure_native_module(M._opts)
		if not cache then
			error(
				"mergetool: no local build found ("
					.. tostring(mod)
					.. ") and couldn't download one: "
					.. tostring(download_err)
			)
		end
		add_cpath(cache, filename)
		local ok2, mod2 = pcall(require, "mergetool_core")
		if not ok2 then
			error("mergetool: downloaded native module failed to load: " .. tostring(mod2))
		end
		mod = mod2
	end

	native = mod
	return native
end

return M
