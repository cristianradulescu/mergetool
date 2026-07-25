//! diff3-style classification: diff `base` against `ours` and `theirs`
//! independently, then walk both change lists together, coalescing any
//! changes that touch overlapping `base` ranges into a single region. A
//! region only becomes a `Conflict` if both sides changed the same base
//! lines to *different* content; identical concurrent edits (`BothEqual`)
//! auto-resolve, and edits confined to one side (`Ours`/`Theirs`) are what
//! "apply all non-conflicting changes" applies.

use crate::diff::diff;
use std::ops::Range;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Side {
    Ours,
    Theirs,
}

/// A base-anchored edit: `base[bstart..bstart+blen)` was replaced by `lines`
/// on `side`. Produced by diffing `base` against one side.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Change {
    pub bstart: usize,
    pub blen: usize,
    pub lines: Vec<u32>,
    pub side: Side,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RegionKind {
    /// Unchanged on both sides.
    Same,
    /// Changed on `ours` only.
    Ours,
    /// Changed on `theirs` only.
    Theirs,
    /// Changed on both sides, to identical content.
    BothEqual,
    /// Changed on both sides, to different content.
    Conflict,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Region {
    pub kind: RegionKind,
    pub base: Range<usize>,
    pub ours: Range<usize>,
    pub theirs: Range<usize>,
}

/// Diffs `base` against `ids`, producing base-anchored changes tagged with
/// `side`.
pub fn changes_from_diff(base: &[u32], ids: &[u32], side: Side) -> Vec<Change> {
    diff(base, ids)
        .into_iter()
        .map(|h| Change {
            bstart: h.a_start,
            blen: h.a_end - h.a_start,
            lines: ids[h.b_start..h.b_end].to_vec(),
            side,
        })
        .collect()
}

/// Full three-way classification: diffs `base` against `ours` and `theirs`,
/// then coalesces into a region list covering `base` (and, by construction,
/// `ours` and `theirs`) contiguously from start to end.
pub fn merge(base: &[u32], ours: &[u32], theirs: &[u32]) -> Vec<Region> {
    let ours_changes = changes_from_diff(base, ours, Side::Ours);
    let theirs_changes = changes_from_diff(base, theirs, Side::Theirs);
    coalesce(base, &ours_changes, &theirs_changes)
}

/// Reconstructs one side's content over `[start, end)` of `base`, given the
/// (sorted, non-overlapping, already known to fall within this range)
/// changes for that side: changed sub-ranges use `change.lines`, gaps use
/// `base` verbatim since that side left them untouched.
fn build_side_lines(base: &[u32], start: usize, end: usize, changes: &[&Change]) -> Vec<u32> {
    let mut out = Vec::new();
    let mut pos = start;
    for change in changes {
        if change.bstart > pos {
            out.extend_from_slice(&base[pos..change.bstart]);
        }
        out.extend_from_slice(&change.lines);
        pos = change.bstart + change.blen;
    }
    if pos < end {
        out.extend_from_slice(&base[pos..end]);
    }
    out
}

fn coalesce(base: &[u32], ours_changes: &[Change], theirs_changes: &[Change]) -> Vec<Region> {
    let base_len = base.len();
    let mut regions = Vec::new();

    let mut base_pos = 0;
    let mut ours_pos = 0;
    let mut theirs_pos = 0;
    let mut oi = 0;
    let mut ti = 0;

    while base_pos < base_len || oi < ours_changes.len() || ti < theirs_changes.len() {
        let next_o = ours_changes.get(oi).map(|c| c.bstart);
        let next_t = theirs_changes.get(ti).map(|c| c.bstart);
        let next_change_start = match (next_o, next_t) {
            (Some(o), Some(t)) => o.min(t),
            (Some(o), None) => o,
            (None, Some(t)) => t,
            (None, None) => base_len,
        };

        if next_change_start > base_pos {
            let len = next_change_start - base_pos;
            regions.push(Region {
                kind: RegionKind::Same,
                base: base_pos..next_change_start,
                ours: ours_pos..ours_pos + len,
                theirs: theirs_pos..theirs_pos + len,
            });
            base_pos = next_change_start;
            ours_pos += len;
            theirs_pos += len;
            continue;
        }

        // At least one change starts exactly at base_pos. Absorb every
        // change on either side that starts at or before the merged range's
        // current end, growing the merged range until neither side has more
        // to add (transitive coalescing of touching/overlapping changes).
        let mut merged_end = base_pos;
        let (used_o_start, used_t_start) = (oi, ti);
        loop {
            let mut grew = false;
            while oi < ours_changes.len() && ours_changes[oi].bstart <= merged_end {
                merged_end = merged_end.max(ours_changes[oi].bstart + ours_changes[oi].blen);
                oi += 1;
                grew = true;
            }
            while ti < theirs_changes.len() && theirs_changes[ti].bstart <= merged_end {
                merged_end = merged_end.max(theirs_changes[ti].bstart + theirs_changes[ti].blen);
                ti += 1;
                grew = true;
            }
            if !grew {
                break;
            }
        }

        let used_o: Vec<&Change> = ours_changes[used_o_start..oi].iter().collect();
        let used_t: Vec<&Change> = theirs_changes[used_t_start..ti].iter().collect();

        let ours_lines = build_side_lines(base, base_pos, merged_end, &used_o);
        let theirs_lines = build_side_lines(base, base_pos, merged_end, &used_t);

        let kind = if used_o.is_empty() {
            RegionKind::Theirs
        } else if used_t.is_empty() {
            RegionKind::Ours
        } else if ours_lines == theirs_lines {
            RegionKind::BothEqual
        } else {
            RegionKind::Conflict
        };

        let (ours_len, theirs_len) = (ours_lines.len(), theirs_lines.len());
        regions.push(Region {
            kind,
            base: base_pos..merged_end,
            ours: ours_pos..ours_pos + ours_len,
            theirs: theirs_pos..theirs_pos + theirs_len,
        });
        base_pos = merged_end;
        ours_pos += ours_len;
        theirs_pos += theirs_len;
    }

    regions
}

#[cfg(test)]
mod tests {
    use super::*;

    fn concat_side(
        ids: &[u32],
        regions: &[Region],
        pick: impl Fn(&Region) -> Range<usize>,
    ) -> Vec<u32> {
        let mut out = Vec::new();
        for r in regions {
            out.extend_from_slice(&ids[pick(r)]);
        }
        out
    }

    #[test]
    fn all_same_is_one_region() {
        let base = [1, 2, 3];
        let regions = merge(&base, &base, &base);
        assert_eq!(regions.len(), 1);
        assert_eq!(regions[0].kind, RegionKind::Same);
    }

    #[test]
    fn ours_only_change() {
        let base = [1, 2, 3];
        let ours = [1, 9, 3];
        let theirs = [1, 2, 3];
        let regions = merge(&base, &ours, &theirs);
        assert_eq!(
            regions.iter().map(|r| r.kind).collect::<Vec<_>>(),
            vec![RegionKind::Same, RegionKind::Ours, RegionKind::Same]
        );
        assert_eq!(concat_side(&ours, &regions, |r| r.ours.clone()), ours);
    }

    #[test]
    fn theirs_only_change() {
        let base = [1, 2, 3];
        let ours = [1, 2, 3];
        let theirs = [1, 9, 3];
        let regions = merge(&base, &ours, &theirs);
        assert_eq!(
            regions.iter().map(|r| r.kind).collect::<Vec<_>>(),
            vec![RegionKind::Same, RegionKind::Theirs, RegionKind::Same]
        );
        assert_eq!(concat_side(&theirs, &regions, |r| r.theirs.clone()), theirs);
    }

    #[test]
    fn both_equal_auto_resolves() {
        let base = [1, 2, 3];
        let ours = [1, 9, 3];
        let theirs = [1, 9, 3];
        let regions = merge(&base, &ours, &theirs);
        assert_eq!(
            regions.iter().map(|r| r.kind).collect::<Vec<_>>(),
            vec![RegionKind::Same, RegionKind::BothEqual, RegionKind::Same]
        );
    }

    #[test]
    fn conflicting_edit_on_same_line() {
        let base = [1, 2, 3];
        let ours = [1, 8, 3];
        let theirs = [1, 9, 3];
        let regions = merge(&base, &ours, &theirs);
        assert_eq!(
            regions.iter().map(|r| r.kind).collect::<Vec<_>>(),
            vec![RegionKind::Same, RegionKind::Conflict, RegionKind::Same]
        );
    }

    #[test]
    fn adjacent_overlapping_changes_coalesce_into_one_region() {
        // ours changes base[1..2), theirs changes base[2..3): adjacent, not
        // overlapping, but with no unchanged base line between them they
        // must coalesce into a single (conflicting) region.
        let base = [1, 2, 3, 4];
        let ours = [1, 8, 3, 4];
        let theirs = [1, 2, 9, 4];
        let regions = merge(&base, &ours, &theirs);
        assert_eq!(
            regions.iter().map(|r| r.kind).collect::<Vec<_>>(),
            vec![RegionKind::Same, RegionKind::Conflict, RegionKind::Same]
        );
        assert_eq!(regions[1].base, 1..3);
    }

    #[test]
    fn insertion_only_region_has_empty_base_range() {
        let base = [1, 2];
        let ours = [1, 99, 2];
        let theirs = [1, 2];
        let regions = merge(&base, &ours, &theirs);
        let ours_region = regions.iter().find(|r| r.kind == RegionKind::Ours).unwrap();
        assert!(ours_region.base.is_empty());
        assert_eq!(ours[ours_region.ours.clone()], [99]);
    }
}
