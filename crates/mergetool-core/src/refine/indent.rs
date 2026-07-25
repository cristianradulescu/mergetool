//! Indent-insensitive line comparison. `Doc`'s `nid`s already fold out
//! trailing whitespace and CRLF-vs-LF; leading whitespace (indentation) is
//! deliberately left out of that normalization, since indent often carries
//! real meaning (Python) or reflects a reformat that a diff shouldn't
//! silently launder. Here it's an opt-in heuristic instead: callers that
//! want to treat a pure reindent as "no change" — e.g. `zealous_trim`
//! deciding whether two lines are equal enough to pull out of a conflict —
//! ask for it explicitly via `indent_insensitive_eq`, operating on raw line
//! bytes rather than a third interned id space.

/// Strips leading spaces and tabs.
pub fn strip_leading_ws(line: &[u8]) -> &[u8] {
    let mut start = 0;
    while start < line.len() && (line[start] == b' ' || line[start] == b'\t') {
        start += 1;
    }
    &line[start..]
}

/// Two lines are equal ignoring their indentation (and, transitively via
/// `strip_leading_ws` running after `Doc`'s own normalization concerns,
/// trailing whitespace is irrelevant here — this only strips the front).
pub fn indent_insensitive_eq(a: &[u8], b: &[u8]) -> bool {
    strip_leading_ws(a) == strip_leading_ws(b)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn strips_spaces_and_tabs() {
        assert_eq!(strip_leading_ws(b"   foo"), b"foo");
        assert_eq!(strip_leading_ws(b"\t\tfoo"), b"foo");
        assert_eq!(strip_leading_ws(b" \t foo"), b"foo");
    }

    #[test]
    fn leaves_non_whitespace_alone() {
        assert_eq!(strip_leading_ws(b"foo   "), b"foo   ");
        assert_eq!(strip_leading_ws(b""), b"");
    }

    #[test]
    fn eq_ignores_indent_but_not_content() {
        assert!(indent_insensitive_eq(b"    foo();", b"foo();"));
        assert!(indent_insensitive_eq(b"\tfoo();", b"  foo();"));
        assert!(!indent_insensitive_eq(b"  foo();", b"  bar();"));
    }

    #[test]
    fn trailing_whitespace_still_matters_here() {
        // This helper only strips the front; trailing-whitespace
        // insensitivity is Doc::nids's job, not this heuristic's.
        assert!(!indent_insensitive_eq(b"foo();", b"foo(); "));
    }
}
