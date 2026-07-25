use base64::engine::general_purpose::STANDARD as B64;
use base64::Engine as _;
use mergetool_core::{Doc, Interner, Provenance, RegionKind, Session};
use serde_json::{json, Value};

/// Diffs the exact (non-normalized) lines of two byte buffers and returns the
/// hunks as JSON. Uses exact `ids`, not `nids`, because this is meant to
/// match plain `git diff --histogram`, which is not whitespace-insensitive.
pub fn diff_json(a: &[u8], b: &[u8]) -> Value {
    let mut exact = Interner::new();
    let mut norm = Interner::new();
    let doc_a = Doc::from_bytes(a, &mut exact, &mut norm);
    let doc_b = Doc::from_bytes(b, &mut exact, &mut norm);

    let hunks: Vec<Value> = mergetool_core::diff_ids(&doc_a.ids, &doc_b.ids)
        .into_iter()
        .map(|h| {
            json!({
                "a_start": h.a_start,
                "a_end": h.a_end,
                "b_start": h.b_start,
                "b_end": h.b_end,
            })
        })
        .collect();

    json!({ "hunks": hunks })
}

/// Builds the JSON representation of `bytes` as emitted by `mergetool tokens --json`.
/// Each line's raw bytes are base64-encoded so the output round-trips even for
/// invalid UTF-8 or arbitrary binary content.
pub fn tokens_json(bytes: &[u8]) -> Value {
    let mut exact = Interner::new();
    let mut norm = Interner::new();
    let doc = Doc::from_bytes(bytes, &mut exact, &mut norm);

    let lines: Vec<Value> = doc
        .raw
        .iter()
        .zip(doc.ids.iter())
        .zip(doc.nids.iter())
        .map(|((raw, id), nid)| {
            json!({
                "raw": B64.encode(raw),
                "id": id,
                "nid": nid,
            })
        })
        .collect();

    json!({ "lines": lines })
}

fn range_json(r: &std::ops::Range<usize>) -> Value {
    json!({ "start": r.start, "end": r.end })
}

fn region_kind_json(kind: RegionKind) -> &'static str {
    match kind {
        RegionKind::Same => "same",
        RegionKind::Ours => "ours",
        RegionKind::Theirs => "theirs",
        RegionKind::BothEqual => "both_equal",
        RegionKind::Conflict => "conflict",
    }
}

fn provenance_json(p: Provenance) -> &'static str {
    match p {
        Provenance::Unchanged => "unchanged",
        Provenance::Both => "both",
        Provenance::Ours => "ours",
        Provenance::Theirs => "theirs",
    }
}

/// Opens a session over `base`/`ours`/`theirs`, decides every `Conflict`
/// region per `decisions` (region index -> `"ours"` or `"theirs"`), and
/// renders `{ regions, grid, result }` as JSON. This is the M5 exit
/// criterion's artifact: a snapshot-stable JSON view of the whole
/// grid/decision/provenance model, ahead of any editor integration.
pub fn merge_json(base: &[u8], ours: &[u8], theirs: &[u8], decisions: &[(usize, &str)]) -> Value {
    let mut session = Session::open(base, ours, theirs);
    for &(idx, side) in decisions {
        let side = match side {
            "ours" => mergetool_core::Side::Ours,
            "theirs" => mergetool_core::Side::Theirs,
            other => panic!("unknown decision side: {other}"),
        };
        session.decide(idx, side);
    }

    let regions: Vec<Value> = session
        .regions()
        .iter()
        .map(|r| {
            json!({
                "kind": region_kind_json(r.kind),
                "base": range_json(&r.base),
                "ours": range_json(&r.ours),
                "theirs": range_json(&r.theirs),
            })
        })
        .collect();

    let grid: Vec<Value> = session
        .grid()
        .into_iter()
        .map(|row| {
            json!({
                "l": row.l,
                "c": row.c,
                "r": row.r,
                "region": row.region,
            })
        })
        .collect();

    let (lines, provenance) = session.result();
    let result = json!({
        "lines": lines.iter().map(|l| B64.encode(l)).collect::<Vec<_>>(),
        "provenance": provenance.into_iter().map(provenance_json).collect::<Vec<_>>(),
    });

    json!({ "regions": regions, "grid": grid, "result": result })
}

/// Inverse of `tokens_json`: concatenates the decoded raw line bytes back into
/// the original byte sequence.
pub fn reconstruct(value: &Value) -> Vec<u8> {
    let mut out = Vec::new();
    for line in value["lines"].as_array().expect("lines is an array") {
        let raw = line["raw"].as_str().expect("raw is a string");
        out.extend(B64.decode(raw).expect("raw is valid base64"));
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trips_arbitrary_bytes() {
        let bytes = [b'a', 0xFF, b'\n', b'b', b'\r', b'\n'];
        let json = tokens_json(&bytes);
        assert_eq!(reconstruct(&json), bytes);
    }
}
