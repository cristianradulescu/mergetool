--- Loader for the native mergetool_core module. No merge logic lives in
--- this plugin (per CLAUDE.md) — everything here is either FFI glue or
--- pure Neovim rendering.
---
--- Personal-use tool: the only supported install path is building this
--- repo yourself (`make build` or `make release`) and pointing Neovim at
--- it, so this just needs to find that local build — no release-asset
--- download fallback.

local M = {}

--- Directory two levels up from this file (lua/mergetool/init.lua -> repo root).
local function plugin_root()
	local source = debug.getinfo(1, "S").source:sub(2)
	return vim.fn.fnamemodify(source, ":p:h:h:h")
end

--- The cdylib filename `package.cpath` needs to find on this platform.
--- Cargo's own naming, not a release-asset naming scheme — there isn't
--- one of those here.
local function native_module_filename()
	if jit.os == "Windows" then
		return "mergetool_core.dll"
	elseif jit.os == "OSX" then
		return "libmergetool_core.dylib"
	end
	return "libmergetool_core.so"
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

--- Returns the native `mergetool_core` module, loading it on first use.
function M.core()
	if native then
		return native
	end

	local filename = native_module_filename()
	local root = plugin_root()
	add_cpath(root .. "/target/release", filename)
	add_cpath(root .. "/target/debug", filename)

	local ok, mod = pcall(require, "mergetool_core")
	if not ok then
		error(
			"mergetool: failed to load native module ("
				.. tostring(mod)
				.. "). Run `make build` (or `make release`) in "
				.. root
				.. " first."
		)
	end

	native = mod
	return native
end

return M
