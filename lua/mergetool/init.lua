--- Loader for the native mergetool_core module. No merge logic lives in
--- this plugin (per CLAUDE.md) — everything here is either FFI glue or
--- pure Neovim rendering.

local M = {}

--- Directory two levels up from this file (lua/mergetool/init.lua -> repo root).
local function plugin_root()
	local source = debug.getinfo(1, "S").source:sub(2)
	return vim.fn.fnamemodify(source, ":p:h:h:h")
end

local function ensure_cpath()
	local root = plugin_root()
	for _, dir in ipairs({ "release", "debug" }) do
		local pattern = root .. "/target/" .. dir .. "/lib?.so"
		if not package.cpath:find(pattern, 1, true) then
			package.cpath = pattern .. ";" .. package.cpath
		end
	end
end

local native

--- Returns the native `mergetool_core` module, loading it on first use.
function M.core()
	if not native then
		ensure_cpath()
		local ok, mod = pcall(require, "mergetool_core")
		if not ok then
			error("mergetool: failed to load native module: " .. tostring(mod))
		end
		native = mod
	end
	return native
end

return M
