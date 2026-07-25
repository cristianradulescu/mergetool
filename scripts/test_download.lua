-- M8 exit check: platform detection and archive-install logic, exercised
-- without any real network access. The actual download path (a real
-- GitHub release asset over HTTPS) is intentionally NOT exercised here —
-- there's no published release to fetch from yet; see download.lua's
-- doc comment. This proves the parts that can be proven without one:
-- naming, extraction, and the "don't touch the network if already cached"
-- rule.
--
-- Run with: nvim --headless -u NONE -l scripts/test_download.lua

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local failures = 0
local function check(cond, msg)
	if not cond then
		failures = failures + 1
		io.stderr:write("FAIL: " .. msg .. "\n")
	end
end

local platform = require("mergetool.platform")
local download = require("mergetool.download")

-- 1. Platform detection matches the actual running LuaJIT.
local triple, err = platform.target_triple()
check(triple ~= nil, "target_triple() should succeed on this platform, got error: " .. tostring(err))
check(
	triple == "x86_64-unknown-linux-gnu",
	"expected x86_64-unknown-linux-gnu on this CI/dev box, got " .. tostring(triple)
)

-- 2. Pure naming logic, independent of the host platform.
check(
	platform.asset_name("x86_64-unknown-linux-gnu") == "mergetool-x86_64-unknown-linux-gnu.tar.gz",
	"linux asset name"
)
check(platform.asset_name("x86_64-pc-windows-msvc") == "mergetool-x86_64-pc-windows-msvc.zip", "windows asset name")
check(platform.native_module_filename("x86_64-unknown-linux-gnu") == "libmergetool_core.so", "linux module filename")
check(platform.native_module_filename("aarch64-apple-darwin") == "libmergetool_core.dylib", "macos module filename")
check(platform.native_module_filename("x86_64-pc-windows-msvc") == "mergetool_core.dll", "windows module filename")
check(platform.cli_filename("x86_64-unknown-linux-gnu") == "mergetool", "linux cli filename")
check(platform.cli_filename("x86_64-pc-windows-msvc") == "mergetool.exe", "windows cli filename")

-- 3. install_archive against a real local tarball (no network involved —
-- this is exactly the shape a downloaded release asset would have).
local work = vim.fn.tempname()
vim.fn.mkdir(work, "p")
local staging = work .. "/staging"
vim.fn.mkdir(staging, "p")
do
	local f = assert(io.open(staging .. "/libmergetool_core.so", "wb"))
	f:write("fake cdylib bytes")
	f:close()
	local f2 = assert(io.open(staging .. "/mergetool", "wb"))
	f2:write("fake cli bytes")
	f2:close()
end
local archive = work .. "/mergetool-x86_64-unknown-linux-gnu.tar.gz"
local tar_result = vim.system({ "tar", "czf", archive, "-C", staging, "." }, { text = true }):wait()
check(tar_result.code == 0, "building the fake test archive should succeed")

local dest = work .. "/installed"
local ok, install_err = download.install_archive(archive, dest)
check(ok, "install_archive should succeed, got: " .. tostring(install_err))

local installed = assert(io.open(dest .. "/libmergetool_core.so", "rb"))
local content = installed:read("a")
installed:close()
check(content == "fake cdylib bytes", "installed file content should match the archive's")

-- 4. A cache hit must never touch the network. Populate the real
-- cache_dir() with the expected module filename, monkey-patch
-- download_asset to blow up if called, and confirm ensure_native_module
-- returns immediately without ever reaching it.
local original_download_asset = download.download_asset
local real_cache = download.cache_dir()
vim.fn.mkdir(real_cache, "p")
do
	local f = assert(io.open(real_cache .. "/libmergetool_core.so", "wb"))
	f:write("fake cdylib bytes")
	f:close()
end
download.download_asset = function()
	error("download_asset should not be called when the cache already has the module")
end
local cache_hit_ok, cache_hit_result = pcall(download.ensure_native_module, {})
download.download_asset = original_download_asset
check(cache_hit_ok, "ensure_native_module should not error on a cache hit: " .. tostring(cache_hit_result))
check(cache_hit_result == real_cache, "ensure_native_module should return the cache dir on a hit")

-- clean up what this test created in the real cache dir so it doesn't
-- leak into other runs.
os.remove(real_cache .. "/libmergetool_core.so")

if failures == 0 then
	print("OK: platform naming + archive install + cache-hit-skips-network all check out")
	os.exit(0)
else
	io.stderr:write(failures .. " check(s) failed\n")
	os.exit(1)
end
