//! Property tests for the diff algorithm (histogram + Myers fallback),
//! independent of the git oracle: these check invariants that must hold
//! regardless of what git's exact heuristics do.

use mergetool_core::{diff_ids, Hunk};
use proptest::prelude::*;

fn apply(a: &[u32], b: &[u32], hunks: &[Hunk]) -> Vec<u32> {
    let mut out = Vec::new();
    let mut cursor = 0;
    for h in hunks {
        out.extend_from_slice(&a[cursor..h.a_start]);
        out.extend_from_slice(&b[h.b_start..h.b_end]);
        cursor = h.a_end;
    }
    out.extend_from_slice(&a[cursor..]);
    out
}

fn assert_non_overlapping_and_ordered(hunks: &[Hunk]) {
    let mut prev_a_end = 0;
    let mut prev_b_end = 0;
    for h in hunks {
        assert!(h.a_start <= h.a_end);
        assert!(h.b_start <= h.b_end);
        assert!(h.a_start >= prev_a_end);
        assert!(h.b_start >= prev_b_end);
        prev_a_end = h.a_end;
        prev_b_end = h.b_end;
    }
}

// Small alphabet so duplicate lines are common, exercising the
// low-occurrence anchor search and the Myers fallback.
fn small_line_vec() -> impl Strategy<Value = Vec<u32>> {
    proptest::collection::vec(0u32..6, 0..40)
}

proptest! {
    #[test]
    fn hunks_reconstruct_b_from_a(a in small_line_vec(), b in small_line_vec()) {
        let hunks = diff_ids(&a, &b);
        prop_assert_eq!(apply(&a, &b, &hunks), b);
    }

    #[test]
    fn hunks_are_non_overlapping_and_ordered(a in small_line_vec(), b in small_line_vec()) {
        let hunks = diff_ids(&a, &b);
        assert_non_overlapping_and_ordered(&hunks);
    }

    #[test]
    fn accept_all_a_is_identity(a in small_line_vec()) {
        let hunks = diff_ids(&a, &a);
        prop_assert_eq!(hunks, Vec::<Hunk>::new());
    }
}
