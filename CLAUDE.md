# CLAUDE.md

Guidance for Claude Code working in this repository.

## What this is

A three-way git conflict resolution tool modeled on JetBrains' merge UI. The
differentiator is the **alignment and refinement algorithm**, not the UI: the
goal is that a conflict which git presents as two opaque blobs is presented here
as aligned lines with intra-line highlighting, with non-conflicting changes
already applied.

Two components:

- **`mergetool-core`** — a pure Rust crate. All algorithm, no I/O, no editor
  knowledge. This is the project.
- **Frontends** — a Neovim plugin and a `git mergetool` driver launching into
  it. Both thin, both over the same core. Neovim-first by design; no
  standalone TUI is planned.

Everything is written from scratch, including the tokenizer and the diff. Do not
add `imara-diff`, `similar`, `dissimilar`, or any other diff crate as a
dependency, even temporarily "to get unblocked". If a diff is needed before the
real one exists, the milestone is not ready.

## Non-negotiable architecture decisions

These were settled deliberately. Do not relitigate them in code without asking.

1. **Input comes from the git index, never from conflict markers.** `git ls-files -u`
   for stages, `git cat-file blob :N:path` for content. Markers in the worktree
   have already lost information. The mergetool driver path gets
   `$BASE $LOCAL $REMOTE $MERGED` as files and is the one exception.
2. **Diffing operates on interned integer arrays, never on strings.** Strings are
   for display only. Any hot-path function taking `&str` or `&[String]` is a bug.
3. **Two interned id arrays per document.** Match on normalized ids, display raw
   lines. This is what buys whitespace/CRLF-insensitive merging.
4. **Rust does not own the result text.** See "Ownership split" below.
5. **FFI is a `cdylib` via `mlua`** (luajit + module features), not msgpack-rpc,
   not per-invocation CLI. The CLI exists as a test harness and a thin alternate
   frontend, not as the integration mechanism.
6. **Byte fidelity is a hard requirement.** Line endings (mixed CRLF/LF within one
   file), presence or absence of a final newline, and invalid UTF-8 all survive a
   round trip. Prefer `[u8]` over `String` at the I/O boundary.

## Repository layout

```
crates/
  mergetool-core/      # algorithm. no I/O, no vim, no unsafe
    src/
      intern.rs        # Interner, Doc, normalization
      diff/
        histogram.rs   # primary line diff
        myers.rs       # fallback for pathological input
      three_way.rs     # Change extraction, diff3 classification, coalescing
      refine/
        trim.rs        # zealous trimming
        indent.rs      # indent heuristic
        pair.rs        # fuzzy Needleman-Wunsch line pairing
      token/
        lexer.rs       # from-scratch tokenizer
        intraline.rs   # token then subword diff -> byte spans
      grid.rs          # Row grid for aligned rendering
      session.rs       # session handle, decisions, provenance
  mergetool-cli/       # `mergetool` binary: JSON in/out test harness
  mergetool-lua/       # mlua cdylib. thin. no logic.
lua/mergetool/         # Neovim plugin
corpus/                # harvested real conflicts (gitignored, see scripts/)
scripts/harvest.sh     # replays historical merges to build the corpus
fuzz/                  # cargo-fuzz targets
```

## Core data model

```rust
struct Interner { /* normalized line -> u32 */ }

struct Doc {
    raw:  Vec<Vec<u8>>,  // verbatim, for display
    ids:  Vec<u32>,      // interned exact
    nids: Vec<u32>,      // interned normalized (trim trailing WS, CRLF, opt. indent)
}

/// Base-anchored edit, from diff(base, side)
struct Change { bstart: usize, blen: usize, lines: Vec<u32>, side: Side }

enum RegionKind { Same, Ours, Theirs, BothEqual, Conflict }

struct Region {
    kind: RegionKind,
    base: Range<usize>,
    ours: Range<usize>,
    theirs: Range<usize>,
}

/// Display grid: one row per rendered line, `None` where a pane needs filler
struct Row { l: Option<usize>, c: Option<usize>, r: Option<usize>, region: usize }
```

`BothEqual` auto-resolves. `Ours`/`Theirs` are what "apply all non-conflicting
changes" applies. Only overlapping-and-different becomes `Conflict`.

## Ownership split (the desync trap)

The Neovim center pane is the **user's real file buffer**, so their undo tree,
LSP, and treesitter keep working. The consequence is that the user can type
anything into the result at any moment, so:

- **Rust owns** regions, decisions, and provenance *intent*.
- **Lua owns** the actual result bytes.
- After a manual edit inside a region, that region is marked `dirty_manual` and
  Rust stops asserting anything about its content — it tracks an
  extmark-anchored range and nothing more.

Every region is anchored to an extmark on the Lua side. Rust line numbers are
**advisory** after the first manual edit. Getting this wrong produces gutter
markers that lie to the user, and the bugs are miserable to track down.

Corollary: the center pane cannot take real filler lines. Alignment there is
`virt_lines` only. The center scrolls authoritatively; side panes follow it.

## Session API shape

Stateful handle, not stateless functions:

```lua
local core = require("mergetool_core")
local s = core.open({ base = b, ours = o, theirs = t, opts = {...} })
s:regions()                     -- classified regions
s:grid()                        -- Row list for the side panes
s:intraline(region_idx)         -- byte spans, computed lazily on demand
s:decide(region_idx, "ours")    -- returns only the affected line range
s:update(first, last_old, last_new, lines)  -- on_lines delta
s:result()                      -- lines + per-line provenance
```

Two rules that make or break performance:

- **Lazy intra-line.** Never compute token diffs for all regions up front. On a
  file with 200 conflicts that is the difference between instant and a hang.
- **Delta updates.** `on_lines` feeds deltas into `update()`. Never resubmit all
  three buffers on a keystroke.

## Testing

Correctness here is scary — a wrong merge silently destroys someone's work. The
test rig is load-bearing, not an afterthought.

- **Differential oracle.** For two-way inputs, your histogram diff must agree
  hunk-for-hunk with `git diff --histogram --no-index`. Shell out to git in
  tests. This is the primary correctness harness; do not let it rot.
- **Corpus replay.** `scripts/harvest.sh` replays historical merges from large
  open-source repos via `git merge-tree` to collect real conflicts. Run the full
  pipeline over the corpus and assert no panics, plus track conflict count and
  total conflict size as metrics.
- **Property tests** (proptest): accept-all-ours reproduces ours byte-exactly;
  same for theirs; region ranges are non-overlapping and cover the input; grid
  rows are monotonic per pane.
- **Fuzzing** (`cargo fuzz`): the tokenizer and the diff3 coalescer. Both take
  adversarial input and both index arrays arithmetically.
- **Snapshot tests** on the JSON grid output (insta).
- **Benchmarks** (criterion) on 1k/10k/100k-line inputs. Regressions are bugs.

Commands:

```bash
cargo test --workspace
cargo clippy --workspace --all-targets -- -D warnings
cargo fmt --all
cargo bench -p mergetool-core
cargo fuzz run tokenizer -- -max_total_time=60
scripts/harvest.sh            # build/refresh corpus (slow, network)
cargo test --features corpus  # corpus replay, requires corpus/
```

Neovim side: busted via plenary, `nvim --headless -c "PlenaryBustedDirectory tests/"`.

## Conventions

- No `unwrap`/`expect`/`panic!` in `mergetool-core` outside of tests. Return
  `Result`. Indexing arithmetic is where the panics will come from, so prefer
  `get()` in the coalescing and pairing passes.
- Every `mergetool-lua` entry point wraps its body in `catch_unwind` and returns
  errors as values. A panic across the FFI boundary takes down the user's editor
  with unsaved work in it.
- No `unsafe` in core. `mergetool-lua` may need it at the boundary; justify it in
  a comment.
- `mergetool-lua` and `mergetool-cli` contain no algorithm. If logic is being
  added to a frontend, it belongs in core.
- Comments explain *why*, especially in the refinement layers where the code is
  heuristic and the reasoning is not recoverable from the source.
- Commit messages: imperative mood, scoped (`diff: fix hunk boundary off-by-one`).

## Milestones

Current state: **M0–M9a all done. First version is complete** — every
milestone in the original plan is finished, including the `git mergetool`
driver, and there is no M9b (see below). Remaining work from here is
maintenance/refinement (bug fixes, UX polish) rather than new milestones;
ask before adding scope beyond that.

- [x] **M0** Crate skeleton, interner, CLI harness. *Exit: `mergetool tokens file --json` round-trips byte-identically.*
- [x] **M1** Histogram diff + Myers fallback + oracle. *Exit: matches `git diff --histogram` hunk-for-hunk across the corpus.*
- [x] **M2** diff3 classification, region model, coalescing. *Exit: accept-all-ours reproduces ours byte-exactly under proptest.*
- [x] **M3** Zealous trim, indent heuristic, fuzzy NW pairing. *Exit: measured drop in conflict count/size vs M2.*
- [x] **M4** Tokenizer + token/subword intra-line diff. *Exit: fuzz-clean; spans land on valid UTF-8 boundaries.*
- [x] **M5** Display grid + decision state machine + provenance. *Exit: snapshot-stable JSON grid. **API freeze point.***
- [x] **M6** mlua binding + read-only three-pane Neovim view. *Exit: navigate a real conflict with no desync.*
- [x] **M7** Interaction: keymaps, decisions, `on_lines` deltas, write + `git add`. *Exit: resolve a real multi-conflict merge end to end.*
- [x] **M8** Personal-use dev workflow: a local `Makefile` (build/test/lint/lua-test/fuzz/check) as the pre-commit gate. No CI, no release packaging, no prebuilt binaries, no first-load download — this is a personal-use tool, at least for the first version.
- [x] **M9a** `git mergetool` driver. *Exit: real `git mergetool` run stages a resolved conflict and refuses an unresolved one (checked via exit code, since `$MERGED` never holds conflict-marker text for git to scan).*
- Considered and dropped: a standalone TUI, and treesitter-aware refinement (boundary snapping to syntax nodes). Both were judged not worth the added scope/dependencies for a personal-use, first-version tool — see "Open questions" below. M9a is the last milestone; there is no M9b.

Do not start M6 until the M5 API has stopped moving. A throwaway Lua spike during
M2 — hardcoded grid, no algorithm — is worth doing to confirm `virt_lines`
alignment on the center pane behaves as assumed before the grid is designed
around it.

## Open questions

- Distribution beyond "build it yourself" (prebuilt binaries, a pure-Lua fallback
  a la `blink.cmp`, CI) is out of scope for now — personal-use tool, first version.
  Revisit if/when this is ever meant for other users.
- Narrow-window layout modes (two-pane, unified). Deferred past M7.
- Crate/plugin name is provisional.
- Treesitter-aware boundary snapping (aligning conflict edges to syntax nodes
  instead of lines): doesn't fix incorrect conflict detection, only reframes
  already-correct conflicts; needs a C toolchain plus a grammar per language.
  Judged not worth it for a personal-use tool. If revisited, try git's cheaper
  real `--indent-heuristic` (shift ambiguous hunk boundaries toward
  blank-line/indent-change boundaries — a diff-algorithm-level tie-break, no
  parser needed) first; note this is distinct from `refine/indent.rs`'s
  `indent_insensitive_eq`, which is a line-equality comparator for
  `zealous_trim`, not a hunk-boundary shift.
