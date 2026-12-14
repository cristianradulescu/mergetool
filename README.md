# mergetool

A three-way git conflict resolution tool, modeled on JetBrains' merge UI,
built around one core idea: a conflict that `git` shows you as two opaque
blobs should instead show up as **aligned lines with intra-line
highlighting**, with everything git could resolve on its own already
applied.

```
git's view of a conflict:              mergetool's view of the same conflict:

<<<<<<< HEAD                           ours          │ result       │ theirs
    println!("Hello, world!");         println!("Hello, world!")│   ??? ???  │println!("Hi there");
=======                                                          │            │
    println!("Hi there");                   ^^^^^^^^^^^^^       │            │     ^^^^^^^^
>>>>>>> branch                              highlighted            undecided     highlighted
                                             sub-word diff          (pick one)    sub-word diff
```

The differentiator is the **alignment and refinement algorithm** in
`mergetool-core`, not the UI chrome. Everything — the diff, the tokenizer,
the three-way classification — is written from scratch (no `imara-diff`,
`similar`, `dissimilar`, or other diff crates); see `CLAUDE.md` for the
full architecture rationale if you're working on the code itself. This
document is for people who want to *use* the tool.

## Status

**Today you can run `git mergetool` in a conflicted repo and resolve it in
the three-pane view — by keymap or by hand-editing — and it stages the
result correctly when you're done.** You can also call `resolve()` directly
from Lua, or drive the whole algorithm from the command line as JSON.
Everything below documents what exists right now.

This is a Neovim-first tool by design — there's no standalone TUI and no
treesitter-aware refinement (snapping conflict boundaries to syntax nodes
instead of lines). Both were considered and dropped: real scope and
dependencies for reframing conflicts that are already detected correctly,
rather than fixing incorrect detection — not worth it for a personal-use
tool. See `CLAUDE.md`'s "Open questions" if either is ever reconsidered.

It's also a personal-use tool in general, at least for now: there's no CI,
no release packaging, and no prebuilt binaries — you build it yourself (see
"Building it" below) and point Neovim at your own build. `make check` (see
"Development") is the closest thing to CI: run it yourself before
committing.

## How it works, in one picture

```
 base ─┐
       │   ┌───────────────┐     ┌──────────────────┐     ┌───────────────┐
 ours ─┼──►│ histogram diff│────►│ three-way classify │───►│ zealous trim /│
       │   │ + Myers       │     │ (Same/Ours/Theirs/ │     │ indent        │
theirs─┘   │ fallback      │     │  BothEqual/Conflict)│    │ heuristic     │
           └───────────────┘     └──────────────────┘     └───────┬───────┘
                                                                    │
                              ┌─────────────────────────────────────┘
                              ▼
                     ┌──────────────────┐        ┌───────────────────────┐
                     │ display grid      │───────►│ frontends:            │
                     │ (row alignment,   │        │  • mergetool CLI      │
                     │  fuzzy line pair, │        │    (JSON, scriptable) │
                     │  decisions,       │        │  • Neovim plugin      │
                     │  provenance)      │        │    (3-pane view)      │
                     └──────────────────┘        └───────────────────────┘
```

Everything above the frontends layer lives in `mergetool-core`, a pure
Rust library with no editor or I/O knowledge. The CLI and the Neovim
plugin are both thin clients over the exact same `Session` API.

## Building it

You need a Rust toolchain (stable) and, for the Neovim plugin, Neovim
built with LuaJIT (the default for any recent Neovim).

```bash
git clone <this repo>
cd conflict-tool
cargo build --workspace --release
```

That produces:

- `target/release/mergetool` — the CLI.
- `target/release/libmergetool_core.so` (or `.dylib`/`.dll`) — the native
  module the Neovim plugin loads.

Run the test suite if you want to confirm everything works in your
environment:

```bash
cargo test --workspace
cargo clippy --workspace --all-targets -- -D warnings
```

## Using the CLI

The CLI is both a real tool and the test harness for the algorithm — every
subcommand just prints JSON, so you can pipe it into `jq`, a script, or
your own frontend.

### `mergetool tokens <file> --json`

Splits a file into lines the way the core interner sees them: exact bytes
(`raw`, base64-encoded so binary/invalid-UTF-8 content round-trips), an
exact-content id (`id`), and a whitespace/CRLF-normalized id (`nid`).
Mostly useful for debugging the algorithm itself.

```bash
$ printf 'a\nb\n' > x.txt
$ mergetool tokens x.txt --json
{"lines":[{"id":0,"nid":0,"raw":"YQo="},{"id":1,"nid":1,"raw":"Ygo="}]}
```

### `mergetool diff <file_a> <file_b> --json`

A plain two-way diff (histogram algorithm, the same one `git diff
--histogram` uses), independent of any merge. Output is a list of hunks,
each a half-open `[start, end)` range on each side — a hunk with
`a_start == a_end` is a pure insertion, `b_start == b_end` a pure deletion.

```bash
$ printf 'a\nb\nc\n' > old.txt
$ printf 'a\nX\nc\n' > new.txt
$ mergetool diff old.txt new.txt --json
{"hunks":[{"a_end":2,"a_start":1,"b_end":2,"b_start":1}]}
```

That says: lines `[1, 2)` of `old.txt` (0-indexed — the single line `b`)
were replaced by lines `[1, 2)` of `new.txt` (`X`); everything else is
unchanged.

### `mergetool merge <base> <ours> <theirs> --json [--decide N=ours|theirs]...`

The full three-way pipeline: diff, classify, trim, and build the display
grid. This is the one that actually resolves a conflict.

```bash
$ cat base.rs
fn greet() {
    println!("Hello");
}
$ cat ours.rs
fn greet() {
    println!("Hello, world!");
}
$ cat theirs.rs
fn greet() {
    println!("Hi there");
}
$ mergetool merge base.rs ours.rs theirs.rs --json
```

```json
{
  "regions": [
    { "kind": "same",     "base": {"start":0,"end":1}, "ours": {"start":0,"end":1}, "theirs": {"start":0,"end":1} },
    { "kind": "conflict", "base": {"start":1,"end":2}, "ours": {"start":1,"end":2}, "theirs": {"start":1,"end":2} },
    { "kind": "same",     "base": {"start":2,"end":3}, "ours": {"start":2,"end":3}, "theirs": {"start":2,"end":3} }
  ],
  "grid": [
    {"l":0,"c":0,"r":0,"region":0},
    {"l":1,"c":null,"r":1,"region":1},
    {"l":2,"c":1,"r":2,"region":2}
  ],
  "result": {
    "lines": ["Zm4gZ3JlZXQoKSB7Cg==", "fQo="],
    "provenance": ["unchanged", "unchanged"]
  }
}
```

Reading this:

- **`regions`** is the classification: line 0 (`fn greet() {`) and line 2
  (`}`) are unchanged on both sides (`same`); line 1 is a genuine
  `conflict` because both branches edited it differently.
- **`grid`** is one row per rendered line across three columns — `l`
  (ours), `c` (center/result), `r` (theirs). Row 1 has `c: null` because
  the conflict hasn't been resolved yet, so the result has nothing to show
  there — the center pane never gets synthetic filler content, only a gap.
- **`result`** is the file you'd get today: since the conflict is
  unresolved, it only contains the two unchanged lines (base64-encoded, so
  it's byte-exact even for binary content).

Resolve the conflict by deciding region `1` (regions are 0-indexed in the
CLI's JSON, matching the `regions` array — the Neovim binding uses 1-based
indices instead, matching Lua convention):

```bash
$ mergetool merge base.rs ours.rs theirs.rs --json --decide 1=ours
```

```json
{
  "result": {
    "lines": ["Zm4gZ3JlZXQoKSB7Cg==", "ICAgIHByaW50bG4hKCJIZWxsbywgd29ybGQhIik7Cg==", "fQo="],
    "provenance": ["unchanged", "ours", "unchanged"]
  }
}
```

(`grid` and `regions` omitted above for brevity — they're still in the
real output.) Now the result has all three lines, with the middle one
tagged `provenance: "ours"` so a UI can gutter-mark it.

### A note on region kinds

| kind | meaning |
|---|---|
| `same` | unchanged on both sides |
| `ours` | changed on your side only — auto-applied |
| `theirs` | changed on their side only — auto-applied |
| `both_equal` | both sides made the *same* edit independently — auto-applied |
| `conflict` | both sides changed it *differently* — needs `--decide` |

Only `conflict` regions ever need a decision. Everything else is already
resolved for you, which is the entire point: `git`'s conflict markers show
you the whole hunk regardless of how much of it is actually in dispute;
this tool narrows it down.

## Using the Neovim plugin

With [lazy.nvim](https://github.com/folke/lazy.nvim), point it at this repo
and let the `build` hook compile the native module for you:

```lua
{
  "cristianradulescu/mergetool",
  build = "cargo build --workspace --release",
  cmd = "Mergetool",
  keys = {
    {
      "<leader>gm",
      function()
        require("mergetool.resolve").resolve(vim.fn.expand("%:p"), vim.fn.expand("%:p:h"))
      end,
      desc = "Resolve merge conflict (mergetool)",
    },
  },
}
```

`build` runs `cargo build` inside lazy.nvim's own clone of the repo, so you
need a Rust toolchain installed but nothing else — the plugin's Lua loader
then finds `target/release` (or `target/debug`) inside that same install
directory automatically. Re-run it after pulling an update
(`:Lazy build mergetool`, or `:Lazy sync` picks it up too).

For local development against a checkout of this repo instead of the
published one, use `dir` in place of the `"user/repo"` string above (and
build it yourself with `make build`/`make release`, since lazy.nvim's
`build` hook only runs for plugins it manages the install of):

```lua
{
  dir = "/path/to/conflict-tool",
  name = "mergetool",
  cmd = "Mergetool",
  keys = { --[[ same as above ]] },
}
```

Or, without any plugin manager at all, just add the repo's `lua/` directory
to your `runtimepath`:

```lua
-- minimal manual setup, e.g. in an init.lua for trying it out
vim.opt.runtimepath:append("/path/to/conflict-tool")
```

After a `git merge` (or `rebase`/`cherry-pick`) leaves a file conflicted,
open it (from fugitive's status window, say) and run:

```vim
:Mergetool              " the current buffer's file
:Mergetool path/to/file " or any file
```

It works from a fugitive buffer too (`fugitive://…`, resolved to the
worktree file), and runs git from the file's own directory, so nvim's cwd
doesn't matter. Running it on a file that already has a merge view open
jumps back to that tab. From Lua:

```lua
local state = require("mergetool.resolve").resolve("path/to/conflicted_file.rs")
-- or, in a repo other than the current working directory:
-- require("mergetool.resolve").resolve("path/to/file.rs", "/path/to/repo")
```

This reads the file's base/ours/theirs content straight from the git
index (never from the `<<<<<<<` marker text sitting in the worktree),
opens a tab with three windows, and wires up keymaps, live editing, and
autosave-to-git:

```
┌─────────────── tab ────────────────────────────────────────────────┐
│   ours (left)     │   result (center) — real, editable │  theirs   │
│───────────────────┼─────────────────────────────────────┼──────────│
│ fn greet() {       │ fn greet() {                        │fn greet(│
│  println!(         │! ┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄│ println!│
│   "Hello, world!");│    (nothing here yet — conflict      │  "Hi th │
│ }                  │     unresolved, gutter marks it "!") │ }       │
│                    │ }                                    │        │
└─────────────────────────────────────────────────────────────────────┘
```

Left and right are always the real, read-only `ours`/`theirs` file
content. The **center pane is a real, normal buffer backed by the actual
file on disk** — you can navigate, type, delete, paste in it like any
other buffer, and `:w` saves it for real. Wherever a pane has no
corresponding line — like the conflict above, still undecided — the
plugin pads the *other* panes with `virt_lines` (virtual, non-editable)
instead of a blank real line, so scrolling stays in lock-step without
polluting anyone's actual buffer content.

Scrolling the center pane keeps `ours`/`theirs` aligned to the same row,
using the same grid this alignment is built from rather than each pane's
proportional position — the difference matters on large files, where a
few unevenly-distributed conflicts would otherwise make a naive
ratio-based sync (like plain `'scrollbind'`) drift out of alignment. The
center is the one that leads: it's the real, editable buffer, so scrolling
it programmatically in response to a side pane could jerk your cursor away
from whatever you're editing there.

Default keymaps, active in all three windows unless you remap them:

| Keys | Action |
|---|---|
| `]c` / `[c` | jump to the next / previous conflict, keeping all three panes aligned |
| `co` | accept **o**urs for the conflict under the cursor (center window only) |
| `ct` | accept **t**heirs for the conflict under the cursor (center window only) |
| `<leader>mq` | close the merge view (same as `:MergetoolClose`, see below) |

You can also just edit the center buffer directly instead of using `co`/
`ct` — type over a conflict, delete it, write something new. Either way
counts as resolving it. A gutter sign marks each region: `!` for a
conflict still awaiting a decision, `M` for one you've hand-edited. Every
conflict's lines also get a background highlight — the same color at the
same (already-aligned) rows across all three panes, so it's visually clear
which lines in `ours`/`theirs` a given conflict spans and, once decided,
which side the center pane's content came from (`MergetoolOurs`,
`MergetoolTheirs`, or `MergetoolDirty` for a hand-edited one), and a still-
undecided conflict's blank gap in the center pane gets its own background
(`MergetoolUnresolved`) so it doesn't just look empty — override any of
these highlight groups in your own config if you want different colors.

Jumping to a conflict (`]c`/`[c`) also highlights the exact word/token that
differs within each paired-up line in `ours`/`theirs` (`MergetoolIntraline`,
linked to `DiffText` by default) — computed lazily for whichever conflict
you're currently on, never for the whole file up front, so it stays fast
even with hundreds of conflicts.

That same jump also spotlights the current conflict's `ours`/`theirs`
lines (`MergetoolCurrent`: underline + bold, no color of its own, so it
layers on top of the syntax highlighting and intra-line diff already
there instead of covering them) — useful orientation in a file with many
— and reports where you are, e.g. `mergetool: conflict 3/7 (4
unresolved)`, in a `vim.notify` message on every jump and every
decision.

Opening a conflict also pushes a quickfix list titled "mergetool
conflicts" (`:copen` to see it) with one entry per conflict, marked `E`
(unresolved) or `I` (resolved) — an at-a-glance overview for a large file
with many conflicts, on top of `]c`/`[c`. It's a *new* list on the
quickfix stack, so it doesn't clobber whatever you already had open from
somewhere else (fugitive, grep, etc.) — `:colder`/`:cnewer` moves between
them. Deciding a conflict updates that same list's entries in place.
Selecting an entry (`<CR>` in the quickfix window) gets the same treatment
as `]c`/`[c` — left/right realign, the spotlight and intra-line
highlighting move there too — instead of just repositioning the center
cursor the way a plain quickfix jump would.

Once every conflict has a decision or a hand-edit, save normally:

```vim
:w
```

Saving writes the real file (this is a normal Neovim buffer, so any of
the usual ways to write it work) and then automatically runs `git add` on
it — that's the whole "resolve, save, stage" loop, no extra step needed.
If you `:w` while conflicts remain, the file still saves but is **not**
staged (a notification says so), since `git add` is what marks it resolved
for git. The save that resolves the last conflict stages it. Saving early
is never blocked; it's still your file.

When you're done, close the view from any of the three panes:

```vim
:MergetoolClose     " or <leader>mq
```

This closes **only the merge tab**: your other tabs, windows, and buffers
stay as they were. If every conflict is resolved, it saves the result
first (which stages it, as above). If any conflict is still unresolved, it
refuses and tells you how many are left. `:MergetoolClose!` closes anyway
without saving or staging. Your unsaved edits stay in the file's buffer,
and the file stays unmerged in git.

The center pane is your real file buffer, so it stays open after the tab
closes. Closing removes everything mergetool attached to it: gutter signs,
highlights, fillers, `]c`/`[c`/`co`/`ct`, and `:MergetoolClose` itself. Any
buffer-local mapping mergetool had shadowed comes back, such as gitsigns'
own `]c`. The "mergetool conflicts" quickfix list is emptied. The same
cleanup runs if you leave some other way instead (`:tabclose`, or `:q` in
each pane).

### Wiring up `git mergetool`

`resolve()` above needs a conflict already recorded in the git index —
fine when you call it yourself, but `git mergetool` invokes tools
differently: it hands your command four **files** (`$BASE`, `$LOCAL`,
`$REMOTE`, `$MERGED`), not an index path. `driver.lua` is the entry point
for that — it's the one place in this codebase that reads conflict content
from files instead of the index directly, because that's genuinely what
`git mergetool` gives you.

Register it once per repo (or globally with `git config --global`):

```bash
git config merge.tool mergetool
git config mergetool.mergetool.cmd 'nvim -u NONE --cmd "set rtp+=/path/to/conflict-tool" -c "lua require(\"mergetool.driver\").run([[$BASE]], [[$LOCAL]], [[$REMOTE]], [[$MERGED]])"'
git config mergetool.mergetool.trustExitCode true
git config mergetool.prompt false   # optional, skips the "hit return to start" prompt
```

Then, any time a merge/rebase/cherry-pick leaves conflicts:

```bash
git mergetool
```

This opens the same three-pane view as `resolve()`, with the same keymaps
and gutter signs. The one difference: **the center pane is `$MERGED`
itself**, and there's no automatic `git add` — instead, `trustExitCode`
means git looks at *this process's exit status* to decide whether to
stage `$MERGED`. Quit having decided (or hand-edited) every conflict and
it exits `0` and git stages the file; quit with anything still marked `!`
in the gutter and it exits nonzero (via `:cquit`) so git leaves the file
unmerged instead of silently trusting a half-resolved file. `:MergetoolClose`
(or `<leader>mq`) is a shortcut for exactly this: it saves and quits once
everything is resolved, refuses otherwise, and `:MergetoolClose!` quits
with the nonzero status. There's no
conflict-marker text for git to scan either way — `$MERGED` gets
overwritten with the auto-resolved result the moment the tool opens — so
`trustExitCode` isn't optional here, it's the only signal git has.

### The lower-level, read-only view

If you just want to look at a merge without touching git or the
worktree — e.g. reviewing three arbitrary files — `mergetool.view.open`
gives you the same three-pane layout read-only, center pane included,
with no git integration:

```lua
local view = require("mergetool.view")
local navigate = require("mergetool.navigate")

local state = view.open("base.rs", "ours.rs", "theirs.rs")
navigate.next_conflict(state)
navigate.prev_conflict(state)
```

`navigate.next_conflict`/`prev_conflict` jump all three windows to the
same aligned row and pin it to the top (`zt`), so you never end up with
one pane showing a different part of the file than the others — the "no
desync" guarantee both this view and `resolve()` are built around.

## Development

No CI — `make check` is what you run yourself before committing:

```bash
make build        # cargo build --workspace (debug)
make release       # cargo build --workspace --release
make test          # cargo test --workspace
make clippy        # cargo clippy --workspace --all-targets -- -D warnings
make fmt           # cargo fmt --all + stylua
make fmt-check     # both of the above, check-only
make lua-test      # builds, then runs the Neovim headless tests (view/navigate + full resolve e2e)
make check         # fmt-check + clippy + test + lua-test — the pre-commit gate
make fuzz-tokenizer   # short (60s) local fuzz run
make fuzz-coalesce    # short (60s) local fuzz run
make clean         # cargo clean
```

See `CLAUDE.md` for the full architecture and the non-negotiable design
decisions (byte fidelity, no unsafe in core, why there's no diff crate as a
dependency, etc.) if you're contributing to `mergetool-core` itself rather
than just using the tool.
