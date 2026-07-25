//! Display grid: one row per rendered line across the three panes
//! (`l` = ours, `c` = center/result, `r` = theirs), `None` wherever a pane
//! needs filler to keep the others aligned.
//!
//! `Same` and `BothEqual` regions are guaranteed equal-length on all three
//! sides by construction (`three_way::coalesce` only classifies them that
//! way when the content truly matches), so they get a trivial 1:1 row
//! mapping. Every other region kind reuses `refine::pair::fuzzy_pair` to
//! align `ours` against `theirs` by content similarity rather than raw
//! position — the same alignment that makes intra-line highlighting
//! useful also makes side-by-side conflict display useful.

use crate::refine::pair::{fuzzy_pair, Pair};
use crate::three_way::{Region, RegionKind};
use crate::Side;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Row {
    pub l: Option<usize>,
    pub c: Option<usize>,
    pub r: Option<usize>,
    pub region: usize,
}

/// Which side (if any) supplies `c` for a region, given its kind and — for
/// `Conflict` — its decision. `None` means the region contributes no result
/// lines at all (an undecided conflict): the center pane shows nothing
/// there yet, per the ownership-split rule that it never gets synthetic
/// filler content, only `virt_lines`.
pub(crate) fn content_side(kind: RegionKind, decision: Option<Side>) -> Option<Side> {
    match kind {
        RegionKind::Same | RegionKind::BothEqual | RegionKind::Ours => Some(Side::Ours),
        RegionKind::Theirs => Some(Side::Theirs),
        RegionKind::Conflict => decision,
    }
}

/// Builds the grid for the current region list and decisions. `decisions`
/// must be the same length as `regions`; entries are only consulted for
/// `Conflict` regions.
pub fn build_grid(
    regions: &[Region],
    decisions: &[Option<Side>],
    ours_raw: &[Vec<u8>],
    theirs_raw: &[Vec<u8>],
) -> Vec<Row> {
    let mut rows = Vec::new();
    let mut result_pos = 0usize;

    for (ridx, region) in regions.iter().enumerate() {
        let decision = decisions[ridx];
        let csrc = content_side(region.kind, decision);

        if matches!(region.kind, RegionKind::Same | RegionKind::BothEqual) {
            let len = region.ours.len();
            for i in 0..len {
                rows.push(Row {
                    l: Some(region.ours.start + i),
                    r: Some(region.theirs.start + i),
                    c: Some(result_pos),
                    region: ridx,
                });
                result_pos += 1;
            }
            continue;
        }

        let ours_slice: Vec<&[u8]> = ours_raw[region.ours.clone()]
            .iter()
            .map(Vec::as_slice)
            .collect();
        let theirs_slice: Vec<&[u8]> = theirs_raw[region.theirs.clone()]
            .iter()
            .map(Vec::as_slice)
            .collect();

        for p in fuzzy_pair(&ours_slice, &theirs_slice) {
            let (l, r) = match p {
                Pair::Matched { ours, theirs } => (
                    Some(region.ours.start + ours),
                    Some(region.theirs.start + theirs),
                ),
                Pair::OursOnly(o) => (Some(region.ours.start + o), None),
                Pair::TheirsOnly(t) => (None, Some(region.theirs.start + t)),
            };
            let c = match csrc {
                Some(Side::Ours) if l.is_some() => Some(result_pos),
                Some(Side::Theirs) if r.is_some() => Some(result_pos),
                _ => None,
            };
            if c.is_some() {
                result_pos += 1;
            }
            rows.push(Row {
                l,
                r,
                c,
                region: ridx,
            });
        }
    }

    rows
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::three_way::merge;
    use crate::Doc;
    use crate::Interner;

    fn doc(bytes: &[u8], exact: &mut Interner, norm: &mut Interner) -> Doc {
        Doc::from_bytes(bytes, exact, norm)
    }

    #[test]
    fn same_region_is_1to1() {
        let mut exact = Interner::new();
        let mut norm = Interner::new();
        let base = doc(b"a\nb\n", &mut exact, &mut norm);
        let ours = doc(b"a\nb\n", &mut exact, &mut norm);
        let theirs = doc(b"a\nb\n", &mut exact, &mut norm);
        let regions = merge(&base.ids, &ours.ids, &theirs.ids);
        let decisions = vec![None; regions.len()];
        let rows = build_grid(&regions, &decisions, &ours.raw, &theirs.raw);
        assert_eq!(rows.len(), 2);
        for (i, row) in rows.iter().enumerate() {
            assert_eq!(row.l, Some(i));
            assert_eq!(row.r, Some(i));
            assert_eq!(row.c, Some(i));
        }
    }

    #[test]
    fn unresolved_conflict_has_no_center_rows() {
        let mut exact = Interner::new();
        let mut norm = Interner::new();
        let base = doc(b"a\n", &mut exact, &mut norm);
        let ours = doc(b"b\n", &mut exact, &mut norm);
        let theirs = doc(b"c\n", &mut exact, &mut norm);
        let regions = merge(&base.ids, &ours.ids, &theirs.ids);
        let decisions = vec![None; regions.len()];
        let rows = build_grid(&regions, &decisions, &ours.raw, &theirs.raw);
        assert!(rows.iter().all(|r| r.c.is_none()));
        assert!(rows.iter().any(|r| r.l.is_some()));
        assert!(rows.iter().any(|r| r.r.is_some()));
    }

    #[test]
    fn deciding_ours_aligns_center_with_l() {
        let mut exact = Interner::new();
        let mut norm = Interner::new();
        let base = doc(b"a\n", &mut exact, &mut norm);
        let ours = doc(b"b\n", &mut exact, &mut norm);
        let theirs = doc(b"c\n", &mut exact, &mut norm);
        let regions = merge(&base.ids, &ours.ids, &theirs.ids);
        let decisions = vec![Some(Side::Ours); regions.len()];
        let rows = build_grid(&regions, &decisions, &ours.raw, &theirs.raw);
        for row in &rows {
            assert_eq!(row.c, row.l);
        }
    }

    #[test]
    fn ours_only_region_pairs_by_similarity_not_position() {
        // ours inserts a line before an unchanged (from base) line; theirs
        // matches base. The unchanged line should still pair up even though
        // its position shifted.
        let mut exact = Interner::new();
        let mut norm = Interner::new();
        let base = doc(b"shared\n", &mut exact, &mut norm);
        let ours = doc(b"new\nshared\n", &mut exact, &mut norm);
        let theirs = doc(b"shared\n", &mut exact, &mut norm);
        let regions = merge(&base.ids, &ours.ids, &theirs.ids);
        let decisions = vec![None; regions.len()];
        let rows = build_grid(&regions, &decisions, &ours.raw, &theirs.raw);

        let matched_shared = rows
            .iter()
            .find(|r| r.l == Some(1) && r.r == Some(0))
            .expect("shared line should be paired");
        assert_eq!(matched_shared.c, Some(1));

        let inserted = rows.iter().find(|r| r.l == Some(0)).unwrap();
        assert_eq!(inserted.r, None);
        assert_eq!(inserted.c, Some(0));
    }
}
