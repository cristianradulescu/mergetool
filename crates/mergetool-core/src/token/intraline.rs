//! Intra-line diff: tokenize both sides, diff the token sequence (reusing
//! the same histogram/Myers engine as the line-level diff, just over
//! interned token ids instead of interned lines), then — for a hunk that
//! replaces exactly one token with exactly one token — refine further by
//! trimming a common character prefix/suffix, so e.g. `foo_bar` vs
//! `foo_baz` highlights just `bar`/`baz` instead of the whole identifier.
//!
//! Every span this produces lands on a UTF-8 char boundary for valid UTF-8
//! input: token boundaries come from `lexer::tokenize` (already
//! char-boundary-safe) and the subword refinement only trims whole chars
//! via `char_indices`. Invalid UTF-8 skips subword refinement entirely and
//! falls back to whole-token spans, which are still valid (if not
//! necessarily meaningful) boundaries since `tokenize` emits single-byte
//! tokens for invalid bytes.

use super::lexer::{tokenize, Token};
use crate::diff::diff;
use std::collections::HashMap;
use std::ops::Range;

/// A byte range to highlight as changed within one side's line.
pub type ByteSpan = Range<usize>;

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct IntralineDiff {
    pub a: Vec<ByteSpan>,
    pub b: Vec<ByteSpan>,
}

/// Diffs two lines' raw bytes at token granularity, refined to subword
/// granularity where a single token was replaced by a single token.
pub fn diff_bytes(a: &[u8], b: &[u8]) -> IntralineDiff {
    let tokens_a = tokenize(a);
    let tokens_b = tokenize(b);

    let mut interner: HashMap<&[u8], u32> = HashMap::new();
    let ids_a = intern_tokens(a, &tokens_a, &mut interner);
    let ids_b = intern_tokens(b, &tokens_b, &mut interner);

    let mut out = IntralineDiff::default();
    for h in diff(&ids_a, &ids_b) {
        let a_range = token_byte_range(&tokens_a, h.a_start, h.a_end, a.len());
        let b_range = token_byte_range(&tokens_b, h.b_start, h.b_end, b.len());

        let refined = (h.a_end - h.a_start == 1 && h.b_end - h.b_start == 1)
            .then(|| refine_subword(a, &a_range, b, &b_range))
            .flatten();

        let (ra, rb) = refined.unwrap_or((a_range, b_range));
        out.a.push(ra);
        out.b.push(rb);
    }
    out
}

fn intern_tokens<'a>(
    doc: &'a [u8],
    tokens: &[Token],
    interner: &mut HashMap<&'a [u8], u32>,
) -> Vec<u32> {
    tokens
        .iter()
        .map(|t| {
            let bytes = &doc[t.start..t.end];
            let next_id = interner.len() as u32;
            *interner.entry(bytes).or_insert(next_id)
        })
        .collect()
}

fn token_byte_range(
    tokens: &[Token],
    start_idx: usize,
    end_idx: usize,
    doc_len: usize,
) -> ByteSpan {
    if start_idx == end_idx {
        let pos = tokens.get(start_idx).map_or(doc_len, |t| t.start);
        pos..pos
    } else {
        tokens[start_idx].start..tokens[end_idx - 1].end
    }
}

/// Trims a common leading/trailing character run off a single-token
/// replacement, shrinking the highlighted span to the part that actually
/// differs. Returns `None` (keep the whole-token span) if either side
/// isn't valid UTF-8.
fn refine_subword(
    a: &[u8],
    a_range: &ByteSpan,
    b: &[u8],
    b_range: &ByteSpan,
) -> Option<(ByteSpan, ByteSpan)> {
    let sa = std::str::from_utf8(&a[a_range.clone()]).ok()?;
    let sb = std::str::from_utf8(&b[b_range.clone()]).ok()?;

    let ca: Vec<(usize, char)> = sa.char_indices().collect();
    let cb: Vec<(usize, char)> = sb.char_indices().collect();

    let mut cp = 0;
    while cp < ca.len() && cp < cb.len() && ca[cp].1 == cb[cp].1 {
        cp += 1;
    }
    let max_suffix = (ca.len() - cp).min(cb.len() - cp);
    let mut cs = 0;
    while cs < max_suffix && ca[ca.len() - 1 - cs].1 == cb[cb.len() - 1 - cs].1 {
        cs += 1;
    }

    let a_start = ca.get(cp).map_or(sa.len(), |&(i, _)| i);
    let a_end = if cs > 0 {
        ca[ca.len() - cs].0
    } else {
        sa.len()
    };
    let b_start = cb.get(cp).map_or(sb.len(), |&(i, _)| i);
    let b_end = if cs > 0 {
        cb[cb.len() - cs].0
    } else {
        sb.len()
    };

    Some((
        a_range.start + a_start..a_range.start + a_end,
        b_range.start + b_start..b_range.start + b_end,
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn slice<'a>(doc: &'a [u8], spans: &[ByteSpan]) -> Vec<&'a [u8]> {
        spans.iter().map(|s| &doc[s.clone()]).collect()
    }

    #[test]
    fn identical_lines_produce_no_spans() {
        let d = diff_bytes(b"foo bar", b"foo bar");
        assert_eq!(d, IntralineDiff::default());
    }

    #[test]
    fn single_word_replacement_is_scoped_to_the_word() {
        let a = b"let x = foo;";
        let b = b"let x = bar;";
        let d = diff_bytes(a, b);
        assert_eq!(slice(a, &d.a), vec![b"foo".as_slice()]);
        assert_eq!(slice(b, &d.b), vec![b"bar".as_slice()]);
    }

    #[test]
    fn subword_refinement_shrinks_to_the_differing_suffix() {
        let a = b"foo_bar";
        let b = b"foo_baz";
        let d = diff_bytes(a, b);
        assert_eq!(slice(a, &d.a), vec![b"r".as_slice()]);
        assert_eq!(slice(b, &d.b), vec![b"z".as_slice()]);
    }

    #[test]
    fn pure_insertion_has_empty_span_at_insertion_point() {
        let a = b"foo";
        let b = b"foo bar";
        let d = diff_bytes(a, b);
        assert_eq!(d.a, vec![3..3]);
        assert_eq!(slice(b, &d.b), vec![b" bar".as_slice()]);
    }

    #[test]
    fn invalid_utf8_falls_back_to_whole_token_span_without_panicking() {
        let a = [b'x', 0xFF, b'y'];
        let b = [b'x', 0xFE, b'y'];
        let d = diff_bytes(&a, &b);
        // Both sides changed at the invalid byte; no panic, spans still valid.
        assert!(!d.a.is_empty());
        assert!(!d.b.is_empty());
    }

    #[test]
    fn spans_land_on_char_boundaries_for_valid_utf8() {
        let a = "café society".as_bytes();
        let b = "latte society".as_bytes();
        let d = diff_bytes(a, b);
        for s in &d.a {
            assert!(std::str::from_utf8(&a[s.clone()]).is_ok());
        }
        for s in &d.b {
            assert!(std::str::from_utf8(&b[s.clone()]).is_ok());
        }
    }
}
