//! M4 exit criterion, via proptest as a stand-in until cargo-fuzz has run
//! its own campaign (see fuzz/): the tokenizer and intraline diff must
//! never panic on arbitrary bytes — including invalid UTF-8 — and every
//! span they produce over valid UTF-8 input must land on a char boundary.

use mergetool_core::token::intraline::diff_bytes;
use mergetool_core::token::lexer::tokenize;
use proptest::prelude::*;

fn arbitrary_bytes() -> impl Strategy<Value = Vec<u8>> {
    proptest::collection::vec(any::<u8>(), 0..40)
}

proptest! {
    #[test]
    fn tokenize_never_panics_and_covers_the_line(line in arbitrary_bytes()) {
        let tokens = tokenize(&line);
        let mut pos = 0;
        for t in &tokens {
            prop_assert_eq!(t.start, pos);
            prop_assert!(t.end <= line.len());
            pos = t.end;
        }
        prop_assert_eq!(pos, line.len());
    }

    #[test]
    fn diff_bytes_never_panics(a in arbitrary_bytes(), b in arbitrary_bytes()) {
        let d = diff_bytes(&a, &b);
        for s in &d.a {
            prop_assert!(s.start <= s.end && s.end <= a.len());
        }
        for s in &d.b {
            prop_assert!(s.start <= s.end && s.end <= b.len());
        }
    }

    #[test]
    fn spans_land_on_char_boundaries_for_valid_utf8_input(a in "\\PC*", b in "\\PC*") {
        let a = a.into_bytes();
        let b = b.into_bytes();
        let d = diff_bytes(&a, &b);
        for s in &d.a {
            prop_assert!(std::str::from_utf8(&a[s.clone()]).is_ok());
        }
        for s in &d.b {
            prop_assert!(std::str::from_utf8(&b[s.clone()]).is_ok());
        }
    }
}
