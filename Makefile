# Personal-use dev workflow. No CI - this is what you run by hand (or a
# git hook) before committing. See README.md for what each piece is.

.PHONY: build release test clippy fmt fmt-check lua-test fuzz-tokenizer fuzz-coalesce check clean

build:
	cargo build --workspace

release:
	cargo build --workspace --release

test:
	cargo test --workspace

clippy:
	cargo clippy --workspace --all-targets -- -D warnings

fmt:
	cargo fmt --all
	stylua lua/ scripts/

fmt-check:
	cargo fmt --all -- --check
	stylua --check lua/ scripts/

# Needs a build present (target/debug or target/release) for the plugin's
# loader to find the native module.
lua-test: build
	nvim --headless -u NONE -l scripts/test_headless.lua
	nvim --headless -u NONE -l scripts/test_e2e_resolve.lua
	nvim --headless -u NONE -l scripts/test_driver.lua
	nvim --headless -u NONE -l scripts/test_e2e_driver.lua
	nvim --headless -u NONE -l scripts/test_highlighting.lua
	nvim --headless -u NONE -l scripts/test_addadd_conflict.lua
	nvim --headless -u NONE -l scripts/test_scroll_sync.lua
	nvim --headless -u NONE -l scripts/test_navigate_after_manual_move.lua
	nvim --headless -u NONE -l scripts/test_intraline_highlight.lua
	nvim --headless -u NONE -l scripts/test_current_and_progress.lua
	nvim --headless -u NONE -l scripts/test_quickfix.lua
	nvim --headless -u NONE -l scripts/test_quickfix_jump.lua
	nvim --headless -u NONE -l scripts/test_close.lua
	nvim --headless -u NONE -l scripts/test_mergetool_command.lua

# Short local fuzz smoke tests (60s each), not full campaigns. Requires
# cargo-fuzz and a nightly toolchain; see CLAUDE.md's Testing section.
fuzz-tokenizer:
	cd fuzz && cargo +nightly fuzz run tokenizer -- -max_total_time=60

fuzz-coalesce:
	cd fuzz && cargo +nightly fuzz run coalesce -- -max_total_time=60

# The full pre-commit gate.
check: fmt-check clippy test lua-test

clean:
	cargo clean
