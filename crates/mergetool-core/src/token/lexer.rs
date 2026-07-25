//! From-scratch, language-agnostic tokenizer for a single line. Not
//! treesitter-aware (that's M9+) — just enough structure for token- and
//! subword-level intra-line diffing: group each maximal run of the same
//! character class into one token.
//!
//! Byte fidelity applies here too: invalid UTF-8 must never panic. Valid
//! runs are tokenized character-by-character (via `str::char_indices`, so
//! every token boundary lands on a UTF-8 char boundary); invalid bytes
//! within a line become one single-byte `Other` token each, which are
//! trivially valid boundaries individually even though they aren't part of
//! any real character.

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TokenClass {
    /// Unicode alphanumeric or underscore — identifiers, numbers.
    Word,
    /// Unicode whitespace.
    Space,
    /// Everything else: punctuation, operators, invalid UTF-8 bytes.
    Other,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Token {
    pub start: usize,
    pub end: usize,
    pub class: TokenClass,
}

fn classify(ch: char) -> TokenClass {
    if ch.is_whitespace() {
        TokenClass::Space
    } else if ch.is_alphanumeric() || ch == '_' {
        TokenClass::Word
    } else {
        TokenClass::Other
    }
}

/// Tokenizes one line's raw bytes into maximal same-class runs.
pub fn tokenize(line: &[u8]) -> Vec<Token> {
    let mut tokens = Vec::new();
    let mut base = 0;

    for chunk in line.utf8_chunks() {
        let valid = chunk.valid();
        let mut run_start: Option<(usize, TokenClass)> = None;

        for (ci, ch) in valid.char_indices() {
            let abs = base + ci;
            let class = classify(ch);
            match run_start {
                Some((_, c)) if c == class => {}
                Some((s, c)) => {
                    tokens.push(Token {
                        start: s,
                        end: abs,
                        class: c,
                    });
                    run_start = Some((abs, class));
                }
                None => run_start = Some((abs, class)),
            }
        }
        if let Some((s, c)) = run_start {
            tokens.push(Token {
                start: s,
                end: base + valid.len(),
                class: c,
            });
        }
        base += valid.len();

        let invalid = chunk.invalid();
        for i in 0..invalid.len() {
            tokens.push(Token {
                start: base + i,
                end: base + i + 1,
                class: TokenClass::Other,
            });
        }
        base += invalid.len();
    }

    tokens
}

#[cfg(test)]
mod tests {
    use super::*;

    fn spans(line: &[u8]) -> Vec<(usize, usize, TokenClass)> {
        tokenize(line)
            .into_iter()
            .map(|t| (t.start, t.end, t.class))
            .collect()
    }

    #[test]
    fn empty_line_has_no_tokens() {
        assert_eq!(tokenize(b""), vec![]);
    }

    #[test]
    fn splits_word_space_other_runs() {
        assert_eq!(
            spans(b"foo bar()"),
            vec![
                (0, 3, TokenClass::Word),
                (3, 4, TokenClass::Space),
                (4, 7, TokenClass::Word),
                (7, 9, TokenClass::Other),
            ]
        );
    }

    #[test]
    fn groups_repeated_punctuation() {
        assert_eq!(
            spans(b"a == b"),
            vec![
                (0, 1, TokenClass::Word),
                (1, 2, TokenClass::Space),
                (2, 4, TokenClass::Other),
                (4, 5, TokenClass::Space),
                (5, 6, TokenClass::Word),
            ]
        );
    }

    #[test]
    fn underscore_joins_word_run() {
        assert_eq!(spans(b"foo_bar"), vec![(0, 7, TokenClass::Word)]);
    }

    #[test]
    fn multibyte_utf8_tokenizes_on_char_boundaries() {
        let line = "café 日本語".as_bytes();
        let tokens = tokenize(line);
        for t in &tokens {
            assert!(std::str::from_utf8(&line[t.start..t.end]).is_ok());
        }
        // "café" (word) + " " (space) + "日本語" (word, all alphanumeric)
        assert_eq!(tokens.len(), 3);
        assert_eq!(tokens[0].class, TokenClass::Word);
        assert_eq!(tokens[1].class, TokenClass::Space);
        assert_eq!(tokens[2].class, TokenClass::Word);
    }

    #[test]
    fn invalid_utf8_becomes_single_byte_other_tokens_without_panicking() {
        let line = [b'a', 0xFF, 0xFE, b'b'];
        let tokens = tokenize(&line);
        assert_eq!(
            tokens,
            vec![
                Token {
                    start: 0,
                    end: 1,
                    class: TokenClass::Word
                },
                Token {
                    start: 1,
                    end: 2,
                    class: TokenClass::Other
                },
                Token {
                    start: 2,
                    end: 3,
                    class: TokenClass::Other
                },
                Token {
                    start: 3,
                    end: 4,
                    class: TokenClass::Word
                },
            ]
        );
    }

    #[test]
    fn tokens_cover_the_whole_line_contiguously() {
        for line in [
            &b""[..],
            b"foo bar()",
            b"   ",
            &[b'x', 0xFF, b'y', 0x80, 0x80],
        ] {
            let tokens = tokenize(line);
            let mut pos = 0;
            for t in &tokens {
                assert_eq!(t.start, pos);
                pos = t.end;
            }
            assert_eq!(pos, line.len());
        }
    }
}
