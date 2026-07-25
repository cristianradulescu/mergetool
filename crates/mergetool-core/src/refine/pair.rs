//! Fuzzy line pairing for the two sides of a conflict, via Needleman-Wunsch
//! global alignment scored by line *similarity* rather than plain
//! match/mismatch. This is what lets a conflict where every line changed
//! slightly still show up as "line 3 became line 3, here's what changed"
//! instead of "5 lines replaced by 5 different lines" — the pairing feeds
//! the (lazy, per-M5) intra-line diff, it doesn't decide conflict/no-conflict
//! by itself.
//!
//! Deliberately line-count-quadratic: conflict blocks are small (a handful
//! of lines), so an O(n*m) DP table is cheap, and the similarity score
//! itself is O(line length) rather than a full edit distance, since this
//! runs on every conflict, not just on demand.

/// One step of the alignment between an `ours` conflict block and a
/// `theirs` conflict block.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Pair {
    /// Lines similar enough to treat as "the same line, edited" — a
    /// candidate for intra-line highlighting.
    Matched {
        ours: usize,
        theirs: usize,
    },
    /// A line with no similar-enough counterpart on the other side.
    OursOnly(usize),
    TheirsOnly(usize),
}

/// Below this score two lines are treated as unrelated (aligned only
/// because the DP found it cheaper than two separate gaps, not because
/// they're actually "the same line edited").
const SIMILARITY_THRESHOLD: f64 = 0.5;

/// Cost of leaving a line unpaired (an insertion or deletion) in the
/// alignment. Similarity scores live in `[0, 1]`; this sits below the
/// threshold so two genuinely dissimilar lines are cheaper to leave
/// unpaired than to force together.
const GAP_COST: f64 = 0.3;

/// Strips a trailing line terminator. Real callers pass `Doc::raw` lines,
/// which keep their terminator — without stripping it here, two totally
/// unrelated one-character lines sharing the same `"\n"` would score a
/// spuriously high similarity (half the bytes "matching") just from the
/// terminator, independent of content.
fn strip_eol(line: &[u8]) -> &[u8] {
    let mut end = line.len();
    if end > 0 && line[end - 1] == b'\n' {
        end -= 1;
        if end > 0 && line[end - 1] == b'\r' {
            end -= 1;
        }
    }
    &line[..end]
}

/// Cheap line-similarity score in `[0, 1]`: proportion of each line covered
/// by a common prefix and suffix. Not a real edit distance — this only
/// needs to rank "obviously the same line, lightly edited" above
/// "unrelated", not measure exact similarity.
fn similarity(a: &[u8], b: &[u8]) -> f64 {
    let a = strip_eol(a);
    let b = strip_eol(b);

    if a.is_empty() && b.is_empty() {
        return 1.0;
    }
    if a.is_empty() || b.is_empty() {
        return 0.0;
    }
    if a == b {
        return 1.0;
    }
    let prefix = a.iter().zip(b.iter()).take_while(|(x, y)| x == y).count();
    let max_suffix = (a.len() - prefix).min(b.len() - prefix);
    let suffix = a
        .iter()
        .rev()
        .zip(b.iter().rev())
        .take(max_suffix)
        .take_while(|(x, y)| x == y)
        .count();
    let common = prefix + suffix;
    (2.0 * common as f64) / (a.len() + b.len()) as f64
}

/// Aligns `ours` against `theirs` (raw line bytes) via Needleman-Wunsch,
/// scored by `similarity`, then reinterprets any aligned pair scoring below
/// `SIMILARITY_THRESHOLD` as two independent unpaired lines rather than a
/// forced match.
pub fn fuzzy_pair(ours: &[&[u8]], theirs: &[&[u8]]) -> Vec<Pair> {
    let n = ours.len();
    let m = theirs.len();

    // score[i][j] = best alignment score for ours[..i] vs theirs[..j].
    let mut score = vec![vec![0.0f64; m + 1]; n + 1];
    for i in 1..=n {
        score[i][0] = score[i - 1][0] - GAP_COST;
    }
    for j in 1..=m {
        score[0][j] = score[0][j - 1] - GAP_COST;
    }
    for i in 1..=n {
        for j in 1..=m {
            let diag = score[i - 1][j - 1] + similarity(ours[i - 1], theirs[j - 1]);
            let up = score[i - 1][j] - GAP_COST;
            let left = score[i][j - 1] - GAP_COST;
            score[i][j] = diag.max(up).max(left);
        }
    }

    // Backtrack, preferring a diagonal step whenever it ties the best score
    // (matches the forward pass's `.max` chain, which favors diag first).
    let mut pairs = Vec::new();
    let (mut i, mut j) = (n, m);
    while i > 0 || j > 0 {
        if i > 0
            && j > 0
            && score[i][j] == score[i - 1][j - 1] + similarity(ours[i - 1], theirs[j - 1])
        {
            let sim = similarity(ours[i - 1], theirs[j - 1]);
            if sim >= SIMILARITY_THRESHOLD {
                pairs.push(Pair::Matched {
                    ours: i - 1,
                    theirs: j - 1,
                });
            } else {
                pairs.push(Pair::OursOnly(i - 1));
                pairs.push(Pair::TheirsOnly(j - 1));
            }
            i -= 1;
            j -= 1;
        } else if i > 0 && score[i][j] == score[i - 1][j] - GAP_COST {
            pairs.push(Pair::OursOnly(i - 1));
            i -= 1;
        } else {
            pairs.push(Pair::TheirsOnly(j - 1));
            j -= 1;
        }
    }
    pairs.reverse();
    pairs
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn identical_lines_all_match() {
        let a: Vec<&[u8]> = vec![b"foo", b"bar"];
        let b: Vec<&[u8]> = vec![b"foo", b"bar"];
        let pairs = fuzzy_pair(&a, &b);
        assert_eq!(
            pairs,
            vec![
                Pair::Matched { ours: 0, theirs: 0 },
                Pair::Matched { ours: 1, theirs: 1 },
            ]
        );
    }

    #[test]
    fn lightly_edited_line_pairs_up() {
        let a: Vec<&[u8]> = vec![b"let x = 1;"];
        let b: Vec<&[u8]> = vec![b"let x = 2;"];
        let pairs = fuzzy_pair(&a, &b);
        assert_eq!(pairs, vec![Pair::Matched { ours: 0, theirs: 0 }]);
    }

    #[test]
    fn unrelated_lines_are_not_forced_together() {
        let a: Vec<&[u8]> = vec![b"totally unrelated content here"];
        let b: Vec<&[u8]> = vec![b"xyz"];
        let pairs = fuzzy_pair(&a, &b);
        assert_eq!(pairs, vec![Pair::TheirsOnly(0), Pair::OursOnly(0)]);
    }

    #[test]
    fn pure_insertion_on_theirs_side() {
        let a: Vec<&[u8]> = vec![b"same"];
        let b: Vec<&[u8]> = vec![b"same", b"new line"];
        let pairs = fuzzy_pair(&a, &b);
        assert_eq!(
            pairs,
            vec![Pair::Matched { ours: 0, theirs: 0 }, Pair::TheirsOnly(1)]
        );
    }

    #[test]
    fn every_ours_and_theirs_index_appears_exactly_once() {
        let a: Vec<&[u8]> = vec![b"alpha", b"beta", b"gamma"];
        let b: Vec<&[u8]> = vec![b"alpha", b"gamma", b"delta"];
        let pairs = fuzzy_pair(&a, &b);

        let mut ours_seen = vec![false; a.len()];
        let mut theirs_seen = vec![false; b.len()];
        for p in &pairs {
            match *p {
                Pair::Matched { ours, theirs } => {
                    ours_seen[ours] = true;
                    theirs_seen[theirs] = true;
                }
                Pair::OursOnly(i) => ours_seen[i] = true,
                Pair::TheirsOnly(j) => theirs_seen[j] = true,
            }
        }
        assert!(ours_seen.iter().all(|&x| x));
        assert!(theirs_seen.iter().all(|&x| x));
    }
}
