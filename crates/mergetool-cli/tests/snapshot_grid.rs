//! M5 exit criterion: snapshot-stable JSON grid. This is the API-freeze
//! point — these snapshots are a contract on `regions`/`grid`/`result`
//! shape that `mergetool-lua` (M6) will bind against directly.

// Region layout this produces (see mixed_region_kinds_undecided's snapshot):
// 0 Same(alpha), 1 Ours(beta), 2 Same(sep), 3 Theirs(gamma), 4 Same(delta),
// 5 BothEqual(insert NEW_SHARED), 6 Conflict(epsilon -> end lines).
const BASE: &[u8] = b"alpha\nbeta\nsep\ngamma\ndelta\nepsilon\n";
const OURS: &[u8] = b"alpha\nBETA_OURS\nsep\ngamma\ndelta\nNEW_SHARED\nOURS_END\n";
const THEIRS: &[u8] = b"alpha\nbeta\nsep\nGAMMA_THEIRS\ndelta\nNEW_SHARED\nTHEIRS_END\n";

#[test]
fn mixed_region_kinds_undecided() {
    let json = mergetool_cli::merge_json(BASE, OURS, THEIRS, &[]);
    insta::assert_json_snapshot!(json);
}

#[test]
fn mixed_region_kinds_conflict_decided_ours() {
    let json = mergetool_cli::merge_json(BASE, OURS, THEIRS, &[(6, "ours")]);
    insta::assert_json_snapshot!(json);
}

#[test]
fn mixed_region_kinds_conflict_decided_theirs() {
    let json = mergetool_cli::merge_json(BASE, OURS, THEIRS, &[(6, "theirs")]);
    insta::assert_json_snapshot!(json);
}

#[test]
fn zealous_trim_shrinks_conflict_in_grid() {
    let base = b"fn f() {\n    a();\n}\n";
    let ours = b"fn f() {\n    a();\n    x();\n    shared();\n}\n";
    let theirs = b"fn f() {\n    a();\n    y();\n    shared();\n}\n";
    let json = mergetool_cli::merge_json(base, ours, theirs, &[]);
    insta::assert_json_snapshot!(json);
}
