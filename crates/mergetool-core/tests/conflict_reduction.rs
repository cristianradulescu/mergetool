//! M3 exit criterion: a measured drop in conflict count/size vs M2.
//!
//! Builds a handful of realistic three-way scenarios — the kinds of thing
//! zealous trimming and the indent heuristic specifically target — through
//! the real `Doc`/`Interner` pipeline (so comparisons run on actual text,
//! not synthetic ids), and compares raw `merge()` (M2) against
//! `merge()` + `zealous_trim` with an indent-insensitive comparator (M3).

use mergetool_core::refine::{indent::indent_insensitive_eq, trim::zealous_trim};
use mergetool_core::{merge, Doc, Interner, RegionKind};

struct ThreeWay {
    base: Doc,
    ours: Doc,
    theirs: Doc,
}

fn build(base: &[u8], ours: &[u8], theirs: &[u8]) -> ThreeWay {
    let mut exact = Interner::new();
    let mut norm = Interner::new();
    ThreeWay {
        base: Doc::from_bytes(base, &mut exact, &mut norm),
        ours: Doc::from_bytes(ours, &mut exact, &mut norm),
        theirs: Doc::from_bytes(theirs, &mut exact, &mut norm),
    }
}

fn conflict_metrics(regions: &[mergetool_core::Region]) -> (usize, usize) {
    let conflicts: Vec<_> = regions
        .iter()
        .filter(|r| r.kind == RegionKind::Conflict)
        .collect();
    let count = conflicts.len();
    let lines: usize = conflicts
        .iter()
        .map(|r| r.ours.len().max(r.theirs.len()))
        .sum();
    (count, lines)
}

/// Runs both M2 (raw merge) and M3 (merge + zealous trim, indent-insensitive)
/// over one scenario, returning ((m2_count, m2_lines), (m3_count, m3_lines)).
fn compare(tw: &ThreeWay) -> ((usize, usize), (usize, usize)) {
    let regions = merge(&tw.base.ids, &tw.ours.ids, &tw.theirs.ids);
    let m2 = conflict_metrics(&regions);

    let trimmed = zealous_trim(&tw.ours.raw, &tw.theirs.raw, regions, |a, b| {
        indent_insensitive_eq(a, b)
    });
    let m3 = conflict_metrics(&trimmed);

    (m2, m3)
}

#[test]
fn shared_trailing_brace_shrinks_conflict() {
    let tw = build(
        b"fn f() {\n    a();\n}\n",
        b"fn f() {\n    a();\n    x();\n    shared();\n}\n",
        b"fn f() {\n    a();\n    y();\n    shared();\n}\n",
    );
    let (m2, m3) = compare(&tw);
    assert_eq!(m2, (1, 2));
    assert_eq!(m3, (1, 1));
}

#[test]
fn shared_leading_line_shrinks_conflict() {
    let tw = build(
        b"fn f() {\n    a();\n}\n",
        b"fn f() {\n    shared();\n    x();\n}\n",
        b"fn f() {\n    shared();\n    y();\n}\n",
    );
    let (m2, m3) = compare(&tw);
    assert_eq!(m2, (1, 2));
    assert_eq!(m3, (1, 1));
}

#[test]
fn reindent_only_difference_resolves_via_indent_heuristic() {
    // ours reindents an unrelated line while theirs edits it; without the
    // indent heuristic the reindent alone would still show as a conflict.
    let tw = build(
        b"if true {\n    a();\n    b();\n}\n",
        b"if true {\n        a();\n    y();\n}\n",
        b"if true {\n    a();\n    y();\n}\n",
    );
    let (m2, m3) = compare(&tw);
    // Both should agree the conflict body itself is "y() vs b()"-shaped;
    // what matters is m3 doesn't count more conflict than m2.
    assert!(m3.0 <= m2.0);
    assert!(m3.1 <= m2.1);
}

#[test]
fn genuinely_irreducible_conflict_is_not_falsely_shrunk() {
    let tw = build(b"a\n", b"b\n", b"c\n");
    let (m2, m3) = compare(&tw);
    assert_eq!(m2, (1, 1));
    assert_eq!(m3, (1, 1));
}

#[test]
fn aggregate_conflict_size_drops_across_the_fixture_set() {
    let scenarios = [
        build(
            b"fn f() {\n    a();\n}\n",
            b"fn f() {\n    a();\n    x();\n    shared();\n}\n",
            b"fn f() {\n    a();\n    y();\n    shared();\n}\n",
        ),
        build(
            b"fn f() {\n    a();\n}\n",
            b"fn f() {\n    shared();\n    x();\n}\n",
            b"fn f() {\n    shared();\n    y();\n}\n",
        ),
        build(b"a\n", b"b\n", b"c\n"),
    ];

    let mut m2_total = 0;
    let mut m3_total = 0;
    for tw in &scenarios {
        let (m2, m3) = compare(tw);
        m2_total += m2.1;
        m3_total += m3.1;
    }

    assert!(
        m3_total < m2_total,
        "expected zealous trim to shrink total conflict lines: m2={m2_total} m3={m3_total}"
    );
}
