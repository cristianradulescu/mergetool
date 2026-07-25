--- Platform/target-triple detection, kept separate from download.lua so it
--- has no network or filesystem side effects and can be unit-tested in
--- isolation. Naming here must match the release workflow's build matrix
--- (.github/workflows/release.yml) exactly, since it's how the Lua side
--- picks which release asset to fetch.

local M = {}

local OS_MAP = {
	Linux = "unknown-linux-gnu",
	OSX = "apple-darwin",
	Windows = "pc-windows-msvc",
	BSD = "unknown-freebsd",
}

local ARCH_MAP = {
	x64 = "x86_64",
	arm64 = "aarch64",
	x86 = "i686",
}

--- Rust-style target triple for the running LuaJIT (`jit.os`/`jit.arch`),
--- e.g. `"x86_64-unknown-linux-gnu"`. Returns `nil, message` for a
--- platform/arch combination we don't build release assets for.
function M.target_triple()
	local os_part = OS_MAP[jit.os]
	local arch_part = ARCH_MAP[jit.arch]
	if not os_part or not arch_part then
		return nil, string.format("unsupported platform (jit.os=%s, jit.arch=%s)", jit.os, jit.arch)
	end
	return arch_part .. "-" .. os_part
end

--- The release archive filename for `triple`: a zip on Windows (so it
--- extracts without needing `tar`), a tarball everywhere else.
function M.asset_name(triple)
	if triple:find("windows", 1, true) then
		return "mergetool-" .. triple .. ".zip"
	end
	return "mergetool-" .. triple .. ".tar.gz"
end

--- The cdylib filename `package.cpath` needs to find for `triple`.
function M.native_module_filename(triple)
	if triple:find("windows", 1, true) then
		return "mergetool_core.dll"
	elseif triple:find("apple", 1, true) then
		return "libmergetool_core.dylib"
	end
	return "libmergetool_core.so"
end

--- The CLI binary filename for `triple`.
function M.cli_filename(triple)
	if triple:find("windows", 1, true) then
		return "mergetool.exe"
	end
	return "mergetool"
end

return M
