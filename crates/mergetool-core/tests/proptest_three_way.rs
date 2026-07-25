//! M2 exit criterion: accept-all-ours reproduces ours byte-exactly under
//! proptest (and, symmetrically, accept-all-theirs reproduces theirs).
//! Also checks the region-list invariants from CLAUDE.md's testing section:
//! ranges are non-overlapping and cover the input, per side.

use mergetool_core::{merge, Region};
use proptest::prelude::*;
use std::ops::Range;

fn small_line_vec() -> impl Strategy<Value = Vec<u32>> {
    proptest::collection::vec(0u32..6, 0..25)
}

fn concat(ids: &[u32], regions: &[Region], pick: impl Fn(&Region) -> Range<usize>) -> Vec<u32> {
    let mut out = Vec::new();
    for r in regions {
        out.extend_from_slice(&ids[pick(r)]);
    }
    out
}

/// Asserts a side's ranges across all regions are contiguous, non-overlapping,
/// and exactly cover `0..len`.
fn assert_covers(regions: &[Region], len: usize, pick: impl Fn(&Region) -> Range<usize>) {
    let mut pos = 0;
    for r in regions {
        let range = pick(r);
        assert_eq!(range.start, pos, "gap or overlap in region ranges");
        assert!(range.end >= range.start);
        pos = range.end;
    }
    assert_eq!(pos, len, "region ranges don't cover the full side");
}

proptest! {
    #[test]
    fn accept_all_ours_reproduces_ours_exactly(
        base in small_line_vec(),
        ours in small_line_vec(),
        theirs in small_line_vec(),
    ) {
        let regions = merge(&base, &ours, &theirs);
        prop_assert_eq!(concat(&ours, &regions, |r| r.ours.clone()), ours.clone());
    }

    #[test]
    fn accept_all_theirs_reproduces_theirs_exactly(
        base in small_line_vec(),
        ours in small_line_vec(),
        theirs in small_line_vec(),
    ) {
        let regions = merge(&base, &ours, &theirs);
        prop_assert_eq!(concat(&theirs, &regions, |r| r.theirs.clone()), theirs.clone());
    }

    #[test]
    fn region_ranges_cover_and_dont_overlap(
        base in small_line_vec(),
        ours in small_line_vec(),
        theirs in small_line_vec(),
    ) {
        let regions = merge(&base, &ours, &theirs);
        assert_covers(&regions, base.len(), |r| r.base.clone());
        assert_covers(&regions, ours.len(), |r| r.ours.clone());
        assert_covers(&regions, theirs.len(), |r| r.theirs.clone());
    }
}
