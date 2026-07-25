#![no_main]

use libfuzzer_sys::fuzz_target;
use mergetool_core::token::intraline::diff_bytes;
use mergetool_core::token::lexer::{tokenize, Token};

fuzz_target!(|data: &[u8]| {
    let mid = data.len() / 2;
    let (a, b) = data.split_at(mid);

    check_covers(a, &tokenize(a));
    check_covers(b, &tokenize(b));

    let d = diff_bytes(a, b);
    check_spans(a, &d.a);
    check_spans(b, &d.b);
});

fn check_covers(line: &[u8], tokens: &[Token]) {
    let mut pos = 0;
    for t in tokens {
        assert_eq!(t.start, pos);
        assert!(t.end <= line.len());
        pos = t.end;
    }
    assert_eq!(pos, line.len());
}

fn check_spans(line: &[u8], spans: &[std::ops::Range<usize>]) {
    let whole_is_utf8 = std::str::from_utf8(line).is_ok();
    for s in spans {
        assert!(s.start <= s.end);
        assert!(s.end <= line.len());
        if whole_is_utf8 {
            assert!(std::str::from_utf8(&line[s.clone()]).is_ok());
        }
    }
}
