pub mod histogram;
pub mod myers;

/// A replace/insert/delete range, in the same convention as a unified-diff
/// hunk: `a_start..a_end` is the (possibly empty) span of `a` removed,
/// `b_start..b_end` is the (possibly empty) span of `b` inserted in its
/// place. Both ends are exclusive. Lines outside any hunk are identical
/// between `a` and `b`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Hunk {
    pub a_start: usize,
    pub a_end: usize,
    pub b_start: usize,
    pub b_end: usize,
}

/// Diffs two interned id arrays, histogram-first with a Myers fallback for
/// subranges where histogram degenerates (see `histogram::diff`).
pub fn diff(a: &[u32], b: &[u32]) -> Vec<Hunk> {
    histogram::diff(a, b)
}
