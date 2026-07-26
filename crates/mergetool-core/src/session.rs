//! Session: the stateful handle a frontend actually talks to. Owns the
//! three documents, the (trimmed) region list, and per-conflict decisions;
//! derives the grid, the materialized result, and per-line provenance from
//! that state on demand.
//!
//! This is the M5 API-freeze point: `mergetool-lua` (M6) is meant to be a
//! thin `catch_unwind` wrapper over exactly these methods, not a place that
//! grows its own logic.

use crate::grid::{build_grid, Row};
use crate::intern::{Doc, Interner};
use crate::refine::indent::indent_insensitive_eq;
use crate::refine::pair::{fuzzy_pair, Pair};
use crate::refine::trim::zealous_trim;
use crate::three_way::{merge, Region, RegionKind};
use crate::token::intraline::{diff_bytes, IntralineDiff};
use crate::Side;
use std::ops::Range;

/// Where a result line (or a whole result region) came from.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Provenance {
    /// Unchanged on both sides (`RegionKind::Same`).
    Unchanged,
    /// Both sides independently made the same edit (`RegionKind::BothEqual`).
    Both,
    Ours,
    Theirs,
}

/// One line-pair's intra-line diff, from `Session::intraline`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LineIntraline {
    pub ours_line: usize,
    pub theirs_line: usize,
    pub diff: IntralineDiff,
}

pub struct Session {
    pub base: Doc,
    pub ours: Doc,
    pub theirs: Doc,
    regions: Vec<Region>,
    /// Decision per region, indexed identically to `regions`. Only
    /// meaningful where `regions[i].kind == Conflict`; `None` there means
    /// undecided.
    decisions: Vec<Option<Side>>,
    /// Current center/result-line range per region. Starts as the
    /// auto-resolved layout computed at `open`; `decide` updates the
    /// deciding region's range (and shifts every region after it); `update`
    /// — the `on_lines` delta from the real editable center buffer — marks
    /// whatever region(s) it overlaps `dirty` and shifts ranges after the
    /// edit. This is bookkeeping only: the bytes themselves live in the
    /// editor buffer, per the ownership-split rule.
    result_ranges: Vec<Range<usize>>,
    /// Per-region: true once the user has manually edited its result
    /// content. Rust then stops asserting anything about that region's
    /// bytes — `result_ranges[i]` becomes advisory position bookkeeping
    /// only, re-derived from further `update` calls, not from `decisions`.
    dirty: Vec<bool>,
}

impl Session {
    pub fn open(base: &[u8], ours: &[u8], theirs: &[u8]) -> Self {
        let mut exact = Interner::new();
        let mut norm = Interner::new();
        let base_doc = Doc::from_bytes(base, &mut exact, &mut norm);
        let ours_doc = Doc::from_bytes(ours, &mut exact, &mut norm);
        let theirs_doc = Doc::from_bytes(theirs, &mut exact, &mut norm);

        let regions = merge(&base_doc.ids, &ours_doc.ids, &theirs_doc.ids);
        let regions = zealous_trim(&ours_doc.raw, &theirs_doc.raw, regions, |a, b| {
            indent_insensitive_eq(a, b)
        });
        let decisions = vec![None; regions.len()];
        let result_ranges = initial_ranges(&regions, &decisions);
        let dirty = vec![false; regions.len()];

        Session {
            base: base_doc,
            ours: ours_doc,
            theirs: theirs_doc,
            regions,
            decisions,
            result_ranges,
            dirty,
        }
    }

    pub fn regions(&self) -> &[Region] {
        &self.regions
    }

    pub fn grid(&self) -> Vec<Row> {
        build_grid(
            &self.regions,
            &self.decisions,
            &self.ours.raw,
            &self.theirs.raw,
        )
    }

    /// Per-line intra-line diff for one region's paired-up lines, computed
    /// on demand — never precomputed for every region up front.
    pub fn intraline(&self, region_idx: usize) -> Vec<LineIntraline> {
        let region = &self.regions[region_idx];
        let ours_slice: Vec<&[u8]> = self.ours.raw[region.ours.clone()]
            .iter()
            .map(Vec::as_slice)
            .collect();
        let theirs_slice: Vec<&[u8]> = self.theirs.raw[region.theirs.clone()]
            .iter()
            .map(Vec::as_slice)
            .collect();

        fuzzy_pair(&ours_slice, &theirs_slice)
            .into_iter()
            .filter_map(|p| match p {
                Pair::Matched { ours, theirs } => {
                    let ours_line = region.ours.start + ours;
                    let theirs_line = region.theirs.start + theirs;
                    let diff = diff_bytes(&self.ours.raw[ours_line], &self.theirs.raw[theirs_line]);
                    Some(LineIntraline {
                        ours_line,
                        theirs_line,
                        diff,
                    })
                }
                _ => None,
            })
            .collect()
    }

    /// Resolves a `Conflict` region to one side. Returns the result-line
    /// range (old and new span, unioned) that changed, so callers know
    /// exactly what to re-render — never "recompute everything". Clears
    /// `dirty` for this region: re-deciding a manually-edited conflict
    /// discards the manual edit and goes back to tracked content.
    ///
    /// Panics if `region_idx` isn't a `Conflict` region; deciding a region
    /// that was never in dispute isn't a valid frontend action.
    pub fn decide(&mut self, region_idx: usize, side: Side) -> Range<usize> {
        assert_eq!(
            self.regions[region_idx].kind,
            RegionKind::Conflict,
            "only Conflict regions can be decided"
        );

        let old_range = self.result_ranges[region_idx].clone();
        let new_len = contributed_len(&self.regions[region_idx], Some(side));
        let new_end = old_range.start + new_len;
        let delta = new_end as isize - old_range.end as isize;

        self.decisions[region_idx] = Some(side);
        self.dirty[region_idx] = false;
        self.result_ranges[region_idx] = old_range.start..new_end;

        if delta != 0 {
            for r in &mut self.result_ranges[region_idx + 1..] {
                r.start = (r.start as isize + delta) as usize;
                r.end = (r.end as isize + delta) as usize;
            }
        }

        old_range.start..old_range.end.max(new_end)
    }

    /// Feeds an `on_lines`-style delta from the real center buffer into the
    /// session: `[first, last_old)` (result-line coordinates) was replaced
    /// by `last_new - first` new lines. Only position bookkeeping is
    /// tracked here — the content itself is never passed in, since Lua
    /// owns those bytes (see the module docs); Rust only needs to know
    /// *where* regions now are and *whether* they still match a known
    /// side.
    ///
    /// Marks every region whose current range overlaps the edit `dirty`
    /// and shifts every region after the edit by the length delta. Returns
    /// the indices of regions marked dirty by this call.
    pub fn update(&mut self, first: usize, last_old: usize, last_new: usize) -> Vec<usize> {
        let delta = last_new as isize - last_old as isize;
        let mut touched = Vec::new();

        for i in 0..self.regions.len() {
            let r = self.result_ranges[i].clone();
            let overlaps = (r.start < last_old && r.end > first)
                || (r.start == r.end && r.start >= first && r.start <= last_old);
            if overlaps {
                self.dirty[i] = true;
                touched.push(i);
            } else if r.start >= last_old {
                let start = (r.start as isize + delta) as usize;
                let end = (r.end as isize + delta) as usize;
                self.result_ranges[i] = start..end;
            }
        }

        if let Some(&first_touched) = touched.first() {
            // The edit may span several regions at once (e.g. a selection
            // replace crossing a region boundary); there's no principled
            // way to re-split it without re-running the diff, so the whole
            // edited span is attributed to the first touched region and
            // the rest collapse to empty at the edit's new end.
            self.result_ranges[first_touched] = first..last_new;
            for &i in &touched[1..] {
                self.result_ranges[i] = last_new..last_new;
            }
        }

        touched
    }

    /// Whether `region_idx` has been manually edited since it was last
    /// `decide`d (or, for non-`Conflict` regions, since `open`).
    pub fn is_dirty(&self, region_idx: usize) -> bool {
        self.dirty[region_idx]
    }

    /// `region_idx`'s current range in result-line coordinates.
    pub fn result_range(&self, region_idx: usize) -> Range<usize> {
        self.result_ranges[region_idx].clone()
    }

    /// The side `region_idx` was last decided to, if any. Always `None` for
    /// non-`Conflict` regions (they're never decided) and for an undecided
    /// `Conflict` — including one that's `dirty` from a manual edit without
    /// ever calling `decide`, since that never set a side.
    pub fn decision(&self, region_idx: usize) -> Option<Side> {
        self.decisions[region_idx]
    }

    /// Indices of `Conflict` regions with no decision yet *and* no manual
    /// edit — a region the user hand-edited without ever calling `decide`
    /// still counts as resolved: they clearly handled it, just not through
    /// that action.
    pub fn unresolved_conflicts(&self) -> Vec<usize> {
        self.regions
            .iter()
            .enumerate()
            .filter(|(i, r)| {
                r.kind == RegionKind::Conflict && self.decisions[*i].is_none() && !self.dirty[*i]
            })
            .map(|(i, _)| i)
            .collect()
    }

    /// Materializes the current result: lines plus per-line provenance.
    /// Undecided `Conflict` regions contribute nothing (per the ownership
    /// split, the center pane never gets synthetic filler content).
    pub fn result(&self) -> (Vec<Vec<u8>>, Vec<Provenance>) {
        let mut lines = Vec::new();
        let mut prov = Vec::new();

        for (ridx, region) in self.regions.iter().enumerate() {
            let Some(p) = provenance(region.kind, self.decisions[ridx]) else {
                continue;
            };
            let (doc, range) = match content_side(region.kind, self.decisions[ridx]) {
                Some(Side::Ours) => (&self.ours, region.ours.clone()),
                Some(Side::Theirs) => (&self.theirs, region.theirs.clone()),
                None => unreachable!("provenance implies a content side"),
            };
            for line in &doc.raw[range] {
                lines.push(line.clone());
                prov.push(p);
            }
        }

        (lines, prov)
    }
}

fn content_side(kind: RegionKind, decision: Option<Side>) -> Option<Side> {
    crate::grid::content_side(kind, decision)
}

fn provenance(kind: RegionKind, decision: Option<Side>) -> Option<Provenance> {
    match kind {
        RegionKind::Same => Some(Provenance::Unchanged),
        RegionKind::BothEqual => Some(Provenance::Both),
        RegionKind::Ours => Some(Provenance::Ours),
        RegionKind::Theirs => Some(Provenance::Theirs),
        RegionKind::Conflict => match decision {
            Some(Side::Ours) => Some(Provenance::Ours),
            Some(Side::Theirs) => Some(Provenance::Theirs),
            None => None,
        },
    }
}

fn contributed_len(region: &Region, decision: Option<Side>) -> usize {
    match provenance(region.kind, decision) {
        None => 0,
        Some(Provenance::Theirs) => region.theirs.len(),
        Some(_) => region.ours.len(),
    }
}

fn initial_ranges(regions: &[Region], decisions: &[Option<Side>]) -> Vec<Range<usize>> {
    let mut ranges = Vec::with_capacity(regions.len());
    let mut pos = 0;
    for (i, r) in regions.iter().enumerate() {
        let len = contributed_len(r, decisions[i]);
        ranges.push(pos..pos + len);
        pos += len;
    }
    ranges
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn open_classifies_and_defaults_conflicts_unresolved() {
        let s = Session::open(b"a\n", b"b\n", b"c\n");
        assert_eq!(s.regions().len(), 1);
        assert_eq!(s.regions()[0].kind, RegionKind::Conflict);
        let (lines, prov) = s.result();
        assert!(lines.is_empty());
        assert!(prov.is_empty());
    }

    #[test]
    fn deciding_ours_populates_result() {
        let mut s = Session::open(b"a\n", b"b\n", b"c\n");
        let range = s.decide(0, Side::Ours);
        assert_eq!(range, 0..1);
        let (lines, prov) = s.result();
        assert_eq!(lines, vec![b"b\n".to_vec()]);
        assert_eq!(prov, vec![Provenance::Ours]);
    }

    #[test]
    fn switching_decision_updates_result() {
        let mut s = Session::open(b"a\n", b"b\n", b"c\n");
        s.decide(0, Side::Ours);
        let range = s.decide(0, Side::Theirs);
        assert_eq!(range, 0..1);
        let (lines, prov) = s.result();
        assert_eq!(lines, vec![b"c\n".to_vec()]);
        assert_eq!(prov, vec![Provenance::Theirs]);
    }

    #[test]
    fn same_and_both_equal_are_auto_resolved_without_decide() {
        let s = Session::open(b"same\n", b"same\n", b"same\n");
        let (lines, prov) = s.result();
        assert_eq!(lines, vec![b"same\n".to_vec()]);
        assert_eq!(prov, vec![Provenance::Unchanged]);
    }

    #[test]
    fn decide_panics_on_non_conflict_region() {
        let mut s = Session::open(b"same\n", b"same\n", b"same\n");
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            s.decide(0, Side::Ours);
        }));
        assert!(result.is_err());
    }

    #[test]
    fn intraline_is_empty_when_no_lines_pair_up() {
        let s = Session::open(b"a\n", b"b\n", b"c\n");
        // "b" and "c" are single dissimilar lines, below the pairing
        // similarity threshold, so nothing pairs up.
        assert!(s.intraline(0).is_empty());
    }

    #[test]
    fn intraline_pairs_similar_lines_within_a_conflict() {
        let s = Session::open(b"let x = 1;\n", b"let x = 2;\n", b"let x = 3;\n");
        let pairs = s.intraline(0);
        assert_eq!(pairs.len(), 1);
        assert_eq!(pairs[0].ours_line, 0);
        assert_eq!(pairs[0].theirs_line, 0);
    }

    fn two_conflicts_session() -> Session {
        // regions: 0=conflict(a), 1=same(same1,b,same2), 2=conflict(c)
        Session::open(
            b"a\nsame1\nb\nsame2\nc\n",
            b"OURS_A\nsame1\nb\nsame2\nOURS_C\n",
            b"THEIRS_A\nsame1\nb\nsame2\nTHEIRS_C\n",
        )
    }

    #[test]
    fn unresolved_conflicts_lists_undecided_regions_only() {
        let s = two_conflicts_session();
        assert_eq!(s.unresolved_conflicts(), vec![0, 2]);
    }

    #[test]
    fn deciding_shrinks_unresolved_conflicts() {
        let mut s = two_conflicts_session();
        s.decide(0, Side::Ours);
        assert_eq!(s.unresolved_conflicts(), vec![2]);
        s.decide(2, Side::Theirs);
        assert!(s.unresolved_conflicts().is_empty());
    }

    #[test]
    fn manually_editing_an_undecided_conflict_counts_as_resolved() {
        let mut s = two_conflicts_session();
        // Region 0's undecided range is 0..0 (a conflict contributes no
        // result lines until decided); typing right at that position is
        // exactly what a real on_lines insert at line 0 reports.
        assert_eq!(s.result_range(0), 0..0);
        let touched = s.update(0, 0, 1);
        assert_eq!(touched, vec![0]);
        assert!(s.is_dirty(0));
        assert_eq!(s.unresolved_conflicts(), vec![2]);
    }

    #[test]
    fn update_marks_touched_region_dirty_and_shifts_others() {
        let mut s = two_conflicts_session();
        s.decide(0, Side::Ours);
        s.decide(2, Side::Ours);
        assert_eq!(s.result_range(0), 0..1);
        assert_eq!(s.result_range(1), 1..4);
        assert_eq!(s.result_range(2), 4..5);
        assert!(!s.is_dirty(0) && !s.is_dirty(1) && !s.is_dirty(2));

        // Simulate an on_lines edit that replaces result line 0 with two
        // lines (e.g. the user typed a newline into "OURS_A").
        let touched = s.update(0, 1, 2);

        assert_eq!(touched, vec![0]);
        assert!(s.is_dirty(0));
        assert!(!s.is_dirty(1));
        assert!(!s.is_dirty(2));
        assert_eq!(s.result_range(0), 0..2);
        assert_eq!(s.result_range(1), 2..5);
        assert_eq!(s.result_range(2), 5..6);
    }

    #[test]
    fn update_with_shrinking_edit_shifts_others_backward() {
        let mut s = two_conflicts_session();
        s.decide(0, Side::Ours);
        s.decide(2, Side::Ours);

        // Replace 1 line (result line 0) with 0 lines (a pure deletion).
        let touched = s.update(0, 1, 0);

        assert_eq!(touched, vec![0]);
        assert_eq!(s.result_range(0), 0..0);
        assert_eq!(s.result_range(1), 0..3);
        assert_eq!(s.result_range(2), 3..4);
    }

    #[test]
    fn redeciding_a_dirty_region_clears_dirty_and_recomputes_range() {
        let mut s = Session::open(b"a\n", b"b\n", b"c\n");
        s.decide(0, Side::Ours);
        s.update(0, 1, 2);
        assert!(s.is_dirty(0));

        s.decide(0, Side::Theirs);
        assert!(!s.is_dirty(0));
        assert_eq!(s.result_range(0), 0..1);
        let (lines, prov) = s.result();
        assert_eq!(lines, vec![b"c\n".to_vec()]);
        assert_eq!(prov, vec![Provenance::Theirs]);
    }

    #[test]
    fn update_outside_any_region_only_shifts() {
        let mut s = two_conflicts_session();
        s.decide(0, Side::Ours);
        s.decide(2, Side::Ours);
        // Insert a line at the very end (result has 5 lines, 0..5).
        let touched = s.update(5, 5, 6);
        assert!(touched.is_empty());
        // Existing regions are untouched (nothing after position 5 to shift).
        assert_eq!(s.result_range(0), 0..1);
        assert_eq!(s.result_range(2), 4..5);
    }

    #[test]
    fn decision_reflects_current_state() {
        let mut s = two_conflicts_session();
        assert_eq!(s.decision(0), None);

        s.decide(0, Side::Ours);
        assert_eq!(s.decision(0), Some(Side::Ours));

        s.decide(0, Side::Theirs);
        assert_eq!(s.decision(0), Some(Side::Theirs));

        // Same region: same1/b/same2 is Same, never decidable.
        assert_eq!(s.decision(1), None);
    }

    #[test]
    fn decision_stays_none_for_a_dirty_but_never_decided_region() {
        let mut s = two_conflicts_session();
        s.update(0, 0, 1);
        assert!(s.is_dirty(0));
        assert_eq!(s.decision(0), None);
    }
}
