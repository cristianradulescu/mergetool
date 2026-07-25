//! Property tests for zealous_trim: regardless of what it trims, region
//! ranges must still cover each side contiguously, and re-flattening ours
//! (or theirs) through the trimmed region list must still reproduce that
//! side exactly — trimming reclassifies regions, it must never touch the
//! underlying content mapping.

use mergetool_core::refine::trim::zealous_trim;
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

fn assert_covers(regions: &[Region], len: usize, pick: impl Fn(&Region) -> Range<usize>) {
    let mut pos = 0;
    for r in regions {
        let range = pick(r);
        assert_eq!(range.start, pos);
        pos = range.end;
    }
    assert_eq!(pos, len);
}

proptest! {
    #[test]
    fn trim_preserves_side_reconstruction_and_coverage(
        base in small_line_vec(),
        ours in small_line_vec(),
        theirs in small_line_vec(),
    ) {
        let regions = merge(&base, &ours, &theirs);
        let trimmed = zealous_trim(&ours, &theirs, regions, |a, b| a == b);

        prop_assert_eq!(concat(&ours, &trimmed, |r| r.ours.clone()), ours.clone());
        prop_assert_eq!(concat(&theirs, &trimmed, |r| r.theirs.clone()), theirs.clone());
        assert_covers(&trimmed, base.len(), |r| r.base.clone());
        assert_covers(&trimmed, ours.len(), |r| r.ours.clone());
        assert_covers(&trimmed, theirs.len(), |r| r.theirs.clone());
    }
}
