-- Defines :Mergetool only; everything else loads on first use, so this
-- costs nothing at startup (the native module isn't touched until then).
if vim.g.loaded_mergetool then
	return
end
vim.g.loaded_mergetool = true

vim.api.nvim_create_user_command("Mergetool", function(cmd)
	require("mergetool.resolve").command(cmd.args)
end, {
	nargs = "?",
	complete = "file",
	desc = "mergetool: resolve the current (or given) conflicted file",
})
