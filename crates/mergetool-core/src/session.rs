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

        Session {
            base: base_doc,
            ours: ours_doc,
            theirs: theirs_doc,
            regions,
            decisions,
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
    /// exactly what to re-render — never "recompute everything".
    ///
    /// Panics if `region_idx` isn't a `Conflict` region; deciding a region
    /// that was never in dispute isn't a valid frontend action.
    pub fn decide(&mut self, region_idx: usize, side: Side) -> Range<usize> {
        assert_eq!(
            self.regions[region_idx].kind,
            RegionKind::Conflict,
            "only Conflict regions can be decided"
        );

        let start: usize = self.regions[..region_idx]
            .iter()
            .enumerate()
            .map(|(i, r)| contributed_len(r, self.decisions[i]))
            .sum();
        let old_len = contributed_len(&self.regions[region_idx], self.decisions[region_idx]);
        let new_len = contributed_len(&self.regions[region_idx], Some(side));

        self.decisions[region_idx] = Some(side);

        start..start + old_len.max(new_len)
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
}
