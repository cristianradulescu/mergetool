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

This is under active, milestone-by-milestone development. As of this
writing:

| Piece | State |
|---|---|
| Line diff (histogram + Myers fallback) | ✅ done, matches `git diff --histogram` |
| Three-way classification & region model | ✅ done |
| Conflict shrinking (zealous trim, indent heuristic) | ✅ done |
| Intra-line / sub-word highlighting | ✅ done |
| Display grid + decision model | ✅ done |
| Neovim binding + three-pane view | ✅ done |
| Resolve conflicts interactively (keymaps, live edits, save + `git add`) | ✅ done |
| CI matrix, release build/packaging, first-load download | ✅ workflows + download logic written; **not yet published/run** — see note below |
| `git mergetool` driver, standalone TUI | 🚧 not yet built |

This repo hasn't been pushed to a real GitHub remote yet, so
`.github/workflows/ci.yml` and `release.yml` have never actually run, and
`lua/mergetool/download.lua`'s network path has never fetched a real
release asset — only the parts of it that don't require one (target-triple
detection, archive extraction, "skip the network on a cache hit") are
covered by `scripts/test_download.lua`. Both workflows do pass
[`actionlint`](https://github.com/rhysd/actionlint). Once this is pushed
and tagged, update `lua/mergetool/download.default_repo` to the real
`owner/repo`.

**In short: today you can open a real conflicted file from a git repo,
resolve it — by keymap or by hand-editing — and save it, which stages it
via `git add` automatically. You can also drive the whole algorithm from
the command line as JSON.** What's missing is convenience wiring: there's
no `git mergetool` driver yet (so `git mergetool` itself won't launch this
tool), no standalone TUI, and no prebuilt binaries — you invoke it
directly via Lua for now. Everything below documents what exists right
now.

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

Add this repo's `lua/` directory to your `runtimepath`, or symlink
`lua/mergetool` into your plugin manager's install path. The plugin finds
its own native module automatically (it looks in this repo's
`target/release` and `target/debug`), so nothing else needs configuring
for local development.

```lua
-- minimal manual setup, e.g. in an init.lua for trying it out
vim.opt.runtimepath:append("/path/to/conflict-tool")
```

There's no `git mergetool` driver or user command yet (that's a later
milestone), so for now you call into Lua directly. After a `git merge` (or
`rebase`/`cherry-pick`) leaves a file conflicted:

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

Default keymaps, active in all three windows unless you remap them:

| Keys | Action |
|---|---|
| `]c` / `[c` | jump to the next / previous conflict, keeping all three panes aligned |
| `co` | accept **o**urs for the conflict under the cursor (center window only) |
| `ct` | accept **t**heirs for the conflict under the cursor (center window only) |

You can also just edit the center buffer directly instead of using `co`/
`ct` — type over a conflict, delete it, write something new. Either way
counts as resolving it. A gutter sign marks each region: `!` for a
conflict still awaiting a decision, `M` for one you've hand-edited. Once
every conflict has a decision or a hand-edit, save normally:

```vim
:w
```

Saving writes the real file (this is a normal Neovim buffer, so any of
the usual ways to write it work) and then automatically runs `git add` on
it — that's the whole "resolve, save, stage" loop, no extra step needed.
If you `:w` while conflicts remain, the file still saves; git just won't
consider it resolved until every hunk has been decided one way or
another (there's no hard block on saving early — that's intentional, it's
still your file).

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

```bash
cargo test --workspace                                   # all unit/property/snapshot tests
cargo clippy --workspace --all-targets -- -D warnings     # lint
cargo fmt --all                                           # format Rust
stylua lua/ scripts/                                      # format Lua
nvim --headless -u NONE -l scripts/test_headless.lua      # Neovim-side smoke test (view/navigate)
nvim --headless -u NONE -l scripts/test_e2e_resolve.lua   # end-to-end: real repo, real conflict, resolve+save+git add
nvim --headless -u NONE -l scripts/test_download.lua      # platform detection + archive install (no network)
cargo fuzz run tokenizer -- -max_total_time=60             # fuzz the tokenizer
cargo fuzz run coalesce -- -max_total_time=60               # fuzz the three-way coalescer
actionlint .github/workflows/*.yml                         # lint the CI/release workflows
```

See `CLAUDE.md` for the full architecture, the milestone plan, and the
non-negotiable design decisions (byte fidelity, no unsafe in core, why
there's no diff crate as a dependency, etc.) if you're contributing to
`mergetool-core` itself rather than just using the tool.
