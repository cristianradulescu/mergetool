use base64::engine::general_purpose::STANDARD as B64;
use base64::Engine as _;
use mergetool_core::{Doc, Interner};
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
