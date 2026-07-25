use std::collections::HashMap;

/// Interns byte strings to small integer ids. Two independent `Interner`s are
/// used per document: one over exact line bytes (`ids`), one over normalized
/// line bytes (`nids`). Both must be shared across every `Doc` built for a
/// single three-way merge, or ids from different documents will collide by
/// coincidence instead of by equality.
#[derive(Debug, Default)]
pub struct Interner {
    map: HashMap<Vec<u8>, u32>,
    values: Vec<Vec<u8>>,
}

impl Interner {
    pub fn new() -> Self {
        Self {
            map: HashMap::new(),
            values: Vec::new(),
        }
    }

    pub fn intern(&mut self, bytes: &[u8]) -> u32 {
        if let Some(&id) = self.map.get(bytes) {
            return id;
        }
        let id = self.values.len() as u32;
        self.values.push(bytes.to_vec());
        self.map.insert(bytes.to_vec(), id);
        id
    }

    pub fn resolve(&self, id: u32) -> &[u8] {
        &self.values[id as usize]
    }

    pub fn len(&self) -> usize {
        self.values.len()
    }

    pub fn is_empty(&self) -> bool {
        self.values.is_empty()
    }
}

/// A document split into lines, byte-faithful.
///
/// `raw` lines retain whatever line terminator (or none, on the final line)
/// they had in the source bytes, so `Doc::to_bytes` reconstructs the input
/// exactly — mixed CRLF/LF and a missing trailing newline both survive.
#[derive(Debug, Default)]
pub struct Doc {
    pub raw: Vec<Vec<u8>>,
    pub ids: Vec<u32>,
    pub nids: Vec<u32>,
}

impl Doc {
    pub fn from_bytes(bytes: &[u8], exact: &mut Interner, norm: &mut Interner) -> Self {
        let raw = split_lines(bytes);
        let mut ids = Vec::with_capacity(raw.len());
        let mut nids = Vec::with_capacity(raw.len());
        for line in &raw {
            ids.push(exact.intern(line));
            nids.push(norm.intern(&normalize(line)));
        }
        Doc {
            raw: raw.into_iter().map(|l| l.to_vec()).collect(),
            ids,
            nids,
        }
    }

    /// Reconstructs the exact original byte sequence.
    pub fn to_bytes(&self) -> Vec<u8> {
        self.raw.concat()
    }
}

/// Splits `bytes` into lines, each retaining its own terminator. The final
/// line has no terminator iff the input did not end in a newline.
fn split_lines(bytes: &[u8]) -> Vec<&[u8]> {
    let mut lines = Vec::new();
    let mut start = 0;
    for i in 0..bytes.len() {
        if bytes[i] == b'\n' {
            lines.push(&bytes[start..=i]);
            start = i + 1;
        }
    }
    if start < bytes.len() {
        lines.push(&bytes[start..]);
    }
    lines
}

/// Strips the line terminator and trailing horizontal whitespace so that
/// lines differing only in trailing whitespace or CRLF-vs-LF compare equal.
/// Leading whitespace (indent) is left alone here; indent-insensitivity is a
/// heuristic layered on top later, not baked into the base normalization.
fn normalize(line: &[u8]) -> Vec<u8> {
    let mut end = line.len();
    if end > 0 && line[end - 1] == b'\n' {
        end -= 1;
        if end > 0 && line[end - 1] == b'\r' {
            end -= 1;
        }
    }
    while end > 0 && (line[end - 1] == b' ' || line[end - 1] == b'\t') {
        end -= 1;
    }
    line[..end].to_vec()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn doc(bytes: &[u8]) -> Doc {
        let mut exact = Interner::new();
        let mut norm = Interner::new();
        Doc::from_bytes(bytes, &mut exact, &mut norm)
    }

    #[test]
    fn empty_file_round_trips() {
        let d = doc(b"");
        assert_eq!(d.raw.len(), 0);
        assert_eq!(d.to_bytes(), b"");
    }

    #[test]
    fn no_trailing_newline_round_trips() {
        let d = doc(b"a\nb");
        assert_eq!(d.raw, vec![b"a\n".to_vec(), b"b".to_vec()]);
        assert_eq!(d.to_bytes(), b"a\nb");
    }

    #[test]
    fn trailing_newline_round_trips() {
        let d = doc(b"a\nb\n");
        assert_eq!(d.raw, vec![b"a\n".to_vec(), b"b\n".to_vec()]);
        assert_eq!(d.to_bytes(), b"a\nb\n");
    }

    #[test]
    fn mixed_crlf_lf_round_trips() {
        let bytes = b"a\r\nb\nc";
        let d = doc(bytes);
        assert_eq!(
            d.raw,
            vec![b"a\r\n".to_vec(), b"b\n".to_vec(), b"c".to_vec()]
        );
        assert_eq!(d.to_bytes(), bytes);
    }

    #[test]
    fn invalid_utf8_round_trips() {
        let bytes = [b'a', 0xFF, 0xFE, b'\n', b'b'];
        let d = doc(&bytes);
        assert_eq!(d.to_bytes(), bytes);
    }

    #[test]
    fn normalization_ignores_trailing_whitespace_and_crlf() {
        let mut exact = Interner::new();
        let mut norm = Interner::new();
        let a = Doc::from_bytes(b"foo  \n", &mut exact, &mut norm);
        let b = Doc::from_bytes(b"foo\r\n", &mut exact, &mut norm);
        assert_eq!(a.nids[0], b.nids[0]);
        assert_ne!(a.ids[0], b.ids[0]);
    }

    #[test]
    fn identical_lines_share_ids() {
        let mut exact = Interner::new();
        let mut norm = Interner::new();
        let a = Doc::from_bytes(b"same\n", &mut exact, &mut norm);
        let b = Doc::from_bytes(b"same\n", &mut exact, &mut norm);
        assert_eq!(a.ids[0], b.ids[0]);
        assert_eq!(a.nids[0], b.nids[0]);
    }
}
