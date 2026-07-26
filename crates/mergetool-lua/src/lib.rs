//! Thin mlua binding over `mergetool_core::Session`. No algorithm lives
//! here — every method just marshals Rust <-> Lua values and calls
//! straight into core. Region/grid indices are 1-based on the Lua side
//! (Lua convention) and converted at the boundary; byte offsets (spans,
//! line-range starts) stay 0-based since that's what Neovim's own API
//! (columns, extmarks) expects.
//!
//! Every exported function's body runs inside `guarded`, which
//! `catch_unwind`s and turns a panic into a Lua error instead of letting it
//! unwind across the FFI boundary — undefined behavior that would take the
//! user's editor down with unsaved work in it.

use mergetool_core::{Provenance, Region, RegionKind, Row, Session as CoreSession, Side};
use mlua::prelude::*;
use std::ops::Range;
use std::panic::AssertUnwindSafe;

/// Runs `f`, converting a caught panic into a Lua runtime error. Uses
/// `AssertUnwindSafe` because `f` typically closes over `&Session` or
/// `&mut Session`: our core has no interior mutability or invariants that a
/// panic mid-call could leave subtly broken (see CLAUDE.md's "no unwrap /
/// no panic outside tests" rule for `mergetool-core`) — the only panics
/// that can reach here are logic bugs (e.g. an out-of-range index), and
/// turning those into an error value is exactly the documented contract.
fn guarded<F, R>(f: F) -> LuaResult<R>
where
    F: FnOnce() -> LuaResult<R>,
{
    match std::panic::catch_unwind(AssertUnwindSafe(f)) {
        Ok(result) => result,
        Err(_) => Err(LuaError::RuntimeError(
            "panic in mergetool-core (see editor messages for details)".to_string(),
        )),
    }
}

fn region_kind_str(kind: RegionKind) -> &'static str {
    match kind {
        RegionKind::Same => "same",
        RegionKind::Ours => "ours",
        RegionKind::Theirs => "theirs",
        RegionKind::BothEqual => "both_equal",
        RegionKind::Conflict => "conflict",
    }
}

fn provenance_str(p: Provenance) -> &'static str {
    match p {
        Provenance::Unchanged => "unchanged",
        Provenance::Both => "both",
        Provenance::Ours => "ours",
        Provenance::Theirs => "theirs",
    }
}

fn side_str(side: Side) -> &'static str {
    match side {
        Side::Ours => "ours",
        Side::Theirs => "theirs",
    }
}

fn parse_side(s: &str) -> LuaResult<Side> {
    match s {
        "ours" => Ok(Side::Ours),
        "theirs" => Ok(Side::Theirs),
        other => Err(LuaError::RuntimeError(format!(
            "invalid side {other:?}, expected \"ours\" or \"theirs\""
        ))),
    }
}

/// A 0-based half-open range, as `{start, end}` — matches `mergetool diff`'s
/// and `mergetool merge`'s JSON so the CLI and the Lua binding agree on
/// coordinates.
fn range_table(lua: &Lua, r: &Range<usize>) -> LuaResult<LuaTable> {
    let t = lua.create_table()?;
    t.set("start", r.start)?;
    t.set("end", r.end)?;
    Ok(t)
}

fn region_table(lua: &Lua, r: &Region) -> LuaResult<LuaTable> {
    let t = lua.create_table()?;
    t.set("kind", region_kind_str(r.kind))?;
    t.set("base", range_table(lua, &r.base)?)?;
    t.set("ours", range_table(lua, &r.ours)?)?;
    t.set("theirs", range_table(lua, &r.theirs)?)?;
    Ok(t)
}

/// `l`/`c`/`r` are 0-based line indices into the respective document (or
/// `nil`, which `Option<usize>` converts to automatically); `region` is a
/// 1-based index into the `regions()` table.
fn row_table(lua: &Lua, row: &Row) -> LuaResult<LuaTable> {
    let t = lua.create_table()?;
    t.set("l", row.l)?;
    t.set("c", row.c)?;
    t.set("r", row.r)?;
    t.set("region", row.region + 1)?;
    Ok(t)
}

fn spans_table(lua: &Lua, spans: &[Range<usize>]) -> LuaResult<LuaTable> {
    let t = lua.create_table()?;
    for (i, s) in spans.iter().enumerate() {
        t.set(i + 1, range_table(lua, s)?)?;
    }
    Ok(t)
}

fn lines_table(lua: &Lua, lines: &[Vec<u8>]) -> LuaResult<LuaTable> {
    let t = lua.create_table()?;
    for (i, line) in lines.iter().enumerate() {
        t.set(i + 1, lua.create_string(line)?)?;
    }
    Ok(t)
}

struct LuaSession(CoreSession);

impl LuaUserData for LuaSession {
    fn add_methods<M: LuaUserDataMethods<Self>>(methods: &mut M) {
        methods.add_method("regions", |lua, this, ()| {
            guarded(|| {
                let t = lua.create_table()?;
                for (i, r) in this.0.regions().iter().enumerate() {
                    t.set(i + 1, region_table(lua, r)?)?;
                }
                Ok(t)
            })
        });

        methods.add_method("grid", |lua, this, ()| {
            guarded(|| {
                let t = lua.create_table()?;
                for (i, row) in this.0.grid().iter().enumerate() {
                    t.set(i + 1, row_table(lua, row)?)?;
                }
                Ok(t)
            })
        });

        // Full raw content for the side panes, one Lua string per line
        // (still including each line's terminator, for byte fidelity — the
        // Neovim side strips it before nvim_buf_set_lines).
        methods.add_method("ours_lines", |lua, this, ()| {
            guarded(|| lines_table(lua, &this.0.ours.raw))
        });
        methods.add_method("theirs_lines", |lua, this, ()| {
            guarded(|| lines_table(lua, &this.0.theirs.raw))
        });
        methods.add_method("base_lines", |lua, this, ()| {
            guarded(|| lines_table(lua, &this.0.base.raw))
        });

        methods.add_method("intraline", |lua, this, region_idx: usize| {
            guarded(|| {
                let idx = region_idx
                    .checked_sub(1)
                    .ok_or_else(|| LuaError::RuntimeError("region index is 1-based".into()))?;
                let t = lua.create_table()?;
                for (i, p) in this.0.intraline(idx).into_iter().enumerate() {
                    let pt = lua.create_table()?;
                    pt.set("ours_line", p.ours_line + 1)?;
                    pt.set("theirs_line", p.theirs_line + 1)?;
                    pt.set("ours_spans", spans_table(lua, &p.diff.a)?)?;
                    pt.set("theirs_spans", spans_table(lua, &p.diff.b)?)?;
                    t.set(i + 1, pt)?;
                }
                Ok(t)
            })
        });

        methods.add_method_mut(
            "decide",
            |lua, this, (region_idx, side): (usize, String)| {
                guarded(|| {
                    let idx = region_idx
                        .checked_sub(1)
                        .ok_or_else(|| LuaError::RuntimeError("region index is 1-based".into()))?;
                    let side = parse_side(&side)?;
                    let range = this.0.decide(idx, side);
                    range_table(lua, &range)
                })
            },
        );

        methods.add_method("result", |lua, this, ()| {
            guarded(|| {
                let (lines, provenance) = this.0.result();
                let out = lua.create_table()?;
                out.set("lines", lines_table(lua, &lines)?)?;
                let prov = lua.create_table()?;
                for (i, p) in provenance.into_iter().enumerate() {
                    prov.set(i + 1, provenance_str(p))?;
                }
                out.set("provenance", prov)?;
                Ok(out)
            })
        });

        // `first`/`last_old`/`last_new` are 0-based result-line coordinates,
        // passed through unmodified — this deliberately mirrors
        // `nvim_buf_attach`'s `on_lines` callback (`firstline`, `lastline`,
        // `new_lastline`) exactly, so the Lua side can forward its
        // arguments straight through with no index arithmetic of its own
        // to get wrong. Returns the (1-based) indices of regions marked
        // dirty by this edit.
        methods.add_method_mut(
            "update",
            |lua, this, (first, last_old, last_new): (usize, usize, usize)| {
                guarded(|| {
                    let touched = this.0.update(first, last_old, last_new);
                    let t = lua.create_table()?;
                    for (i, region_idx) in touched.into_iter().enumerate() {
                        t.set(i + 1, region_idx + 1)?;
                    }
                    Ok(t)
                })
            },
        );

        methods.add_method("is_dirty", |_, this, region_idx: usize| {
            guarded(|| {
                let idx = region_idx
                    .checked_sub(1)
                    .ok_or_else(|| LuaError::RuntimeError("region index is 1-based".into()))?;
                Ok(this.0.is_dirty(idx))
            })
        });

        methods.add_method("result_range", |lua, this, region_idx: usize| {
            guarded(|| {
                let idx = region_idx
                    .checked_sub(1)
                    .ok_or_else(|| LuaError::RuntimeError("region index is 1-based".into()))?;
                range_table(lua, &this.0.result_range(idx))
            })
        });

        methods.add_method("decision", |_, this, region_idx: usize| {
            guarded(|| {
                let idx = region_idx
                    .checked_sub(1)
                    .ok_or_else(|| LuaError::RuntimeError("region index is 1-based".into()))?;
                Ok(this.0.decision(idx).map(side_str))
            })
        });

        methods.add_method("unresolved_conflicts", |lua, this, ()| {
            guarded(|| {
                let t = lua.create_table()?;
                for (i, region_idx) in this.0.unresolved_conflicts().into_iter().enumerate() {
                    t.set(i + 1, region_idx + 1)?;
                }
                Ok(t)
            })
        });
    }
}

#[mlua::lua_module]
fn mergetool_core(lua: &Lua) -> LuaResult<LuaTable> {
    let exports = lua.create_table()?;
    exports.set(
        "open",
        lua.create_function(|_, params: LuaTable| {
            guarded(|| {
                let base: mlua::String = params.get("base")?;
                let ours: mlua::String = params.get("ours")?;
                let theirs: mlua::String = params.get("theirs")?;
                Ok(LuaSession(CoreSession::open(
                    &base.as_bytes(),
                    &ours.as_bytes(),
                    &theirs.as_bytes(),
                )))
            })
        })?,
    )?;
    Ok(exports)
}
