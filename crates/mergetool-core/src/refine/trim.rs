//! Zealous trimming: a `Conflict` region often has leading or trailing
//! lines that `ours` and `theirs` agree on even though neither matches
//! `base` (e.g. both branches independently touched a function but left its
//! closing brace alone). Peeling those off shrinks the reported conflict to
//! the part that's actually in dispute — the same idea as diff3's "zealous"
//! merge mode.
//!
//! Operates generically over whatever per-line representation the caller
//! has on hand (`u32` ids for an exact trim, raw `&[u8]` line bytes with
//! `indent::indent_insensitive_eq` for a more aggressive one) with a
//! caller-supplied equality predicate, since `Region` ranges are plain
//! positions valid against any of a document's parallel arrays.

use crate::three_way::{Region, RegionKind};

/// Peels a common prefix/suffix (per `eq`) off every `Conflict` region,
/// splitting it into an optional leading `BothEqual`, a middle `Conflict`
/// (always emitted — a `Conflict` only reaches this pass because `ours` and
/// `theirs` differ somewhere, so the middle can never be empty on both
/// sides), and an optional trailing `BothEqual`.
///
/// The trimmed-off pieces have no clean `base` counterpart (that's the
/// point of zealous trimming — the split doesn't line up with `base` in
/// general), so they get an empty `base` range at the conflict's edge; the
/// middle keeps the full original `base` range. This preserves every
/// region-list invariant (contiguous, non-overlapping, full coverage) on
/// all three sides.
pub fn zealous_trim<T>(
    ours: &[T],
    theirs: &[T],
    regions: Vec<Region>,
    eq: impl Fn(&T, &T) -> bool,
) -> Vec<Region> {
    let mut out = Vec::with_capacity(regions.len());
    for r in regions {
        if r.kind != RegionKind::Conflict {
            out.push(r);
            continue;
        }

        let o = &ours[r.ours.clone()];
        let t = &theirs[r.theirs.clone()];

        let mut cp = 0;
        while cp < o.len() && cp < t.len() && eq(&o[cp], &t[cp]) {
            cp += 1;
        }
        let max_suffix = (o.len() - cp).min(t.len() - cp);
        let mut cs = 0;
        while cs < max_suffix && eq(&o[o.len() - 1 - cs], &t[t.len() - 1 - cs]) {
            cs += 1;
        }

        if cp == 0 && cs == 0 {
            out.push(r);
            continue;
        }

        if cp > 0 {
            out.push(Region {
                kind: RegionKind::BothEqual,
                base: r.base.start..r.base.start,
                ours: r.ours.start..r.ours.start + cp,
                theirs: r.theirs.start..r.theirs.start + cp,
            });
        }

        // A Conflict only ever reaches this pass because the full ours/theirs
        // slices differ (see three_way::coalesce), so trimming a common
        // prefix and suffix can never consume both sides entirely — the
        // middle below is never empty on both sides at once.
        out.push(Region {
            kind: RegionKind::Conflict,
            base: r.base.clone(),
            ours: r.ours.start + cp..r.ours.end - cs,
            theirs: r.theirs.start + cp..r.theirs.end - cs,
        });

        if cs > 0 {
            out.push(Region {
                kind: RegionKind::BothEqual,
                base: r.base.end..r.base.end,
                ours: r.ours.end - cs..r.ours.end,
                theirs: r.theirs.end - cs..r.theirs.end,
            });
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::merge;

    #[test]
    fn trims_common_prefix_and_suffix() {
        // base:    fn f() { A }
        // ours:    fn f() { A X SHARED }
        // theirs:  fn f() { A Y SHARED }
        //
        // Both branches independently added the same trailing "SHARED" line
        // before the closing brace. The two-way diffs can't tell that "X
        // SHARED" and "Y SHARED" aren't one indivisible insertion, so the
        // raw merge lumps them into a single conflict; zealous trimming is
        // what notices the shared suffix and shrinks the conflict to just
        // "X" vs "Y".
        let base = [100, 1, 102]; // open, A, close
        let ours = [100, 1, 2, 3, 102]; // open, A, X, SHARED, close
        let theirs = [100, 1, 4, 3, 102]; // open, A, Y, SHARED, close

        let regions = merge(&base, &ours, &theirs);
        let conflict = regions
            .iter()
            .find(|r| r.kind == RegionKind::Conflict)
            .unwrap();
        assert_eq!(&ours[conflict.ours.clone()], &[2, 3]);
        assert_eq!(&theirs[conflict.theirs.clone()], &[4, 3]);

        let trimmed = zealous_trim(&ours, &theirs, regions, |a, b| a == b);
        let kinds: Vec<_> = trimmed.iter().map(|r| r.kind).collect();
        assert_eq!(
            kinds,
            vec![
                RegionKind::Same,
                RegionKind::Conflict,
                RegionKind::BothEqual,
                RegionKind::Same,
            ]
        );
        let conflict = trimmed
            .iter()
            .find(|r| r.kind == RegionKind::Conflict)
            .unwrap();
        assert_eq!(&ours[conflict.ours.clone()], &[2]);
        assert_eq!(&theirs[conflict.theirs.clone()], &[4]);
    }

    #[test]
    fn no_common_prefix_or_suffix_is_unchanged() {
        let base = [1];
        let ours = [2];
        let theirs = [3];
        let regions = merge(&base, &ours, &theirs);
        let before = regions.clone();
        let trimmed = zealous_trim(&ours, &theirs, regions, |a, b| a == b);
        assert_eq!(trimmed, before);
    }

    #[test]
    fn region_ranges_still_cover_each_side_after_trim() {
        let base = [10, 1, 11];
        let ours = [10, 1, 2, 11];
        let theirs = [10, 1, 3, 11];
        let regions = merge(&base, &ours, &theirs);
        let trimmed = zealous_trim(&ours, &theirs, regions, |a, b| a == b);

        let mut pos = 0;
        for r in &trimmed {
            assert_eq!(r.ours.start, pos);
            pos = r.ours.end;
        }
        assert_eq!(pos, ours.len());

        let mut pos = 0;
        for r in &trimmed {
            assert_eq!(r.theirs.start, pos);
            pos = r.theirs.end;
        }
        assert_eq!(pos, theirs.len());
    }
}
