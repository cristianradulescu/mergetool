//! Classic O(ND) Myers diff. Used as the fallback when the histogram diff
//! can't find a usable anchor line in a subrange (every candidate line is
//! too common to trust) — see `diff::histogram`.

use super::Hunk;

enum Edit {
    Keep,
    Delete,
    Insert,
}

pub fn diff(a: &[u32], b: &[u32]) -> Vec<Hunk> {
    if a.is_empty() && b.is_empty() {
        return Vec::new();
    }
    if a.is_empty() {
        return vec![Hunk {
            a_start: 0,
            a_end: 0,
            b_start: 0,
            b_end: b.len(),
        }];
    }
    if b.is_empty() {
        return vec![Hunk {
            a_start: 0,
            a_end: a.len(),
            b_start: 0,
            b_end: 0,
        }];
    }

    let offset = a.len() + b.len();
    let trace = shortest_edit_trace(a, b, offset);
    let edits = backtrack(a, b, &trace, offset);
    edits_to_hunks(&edits)
}

/// Runs Myers' greedy algorithm, recording the full frontier `v` at each
/// edit distance `d` so `backtrack` can recover the path afterward.
fn shortest_edit_trace(a: &[u32], b: &[u32], offset: usize) -> Vec<Vec<isize>> {
    let n = a.len() as isize;
    let m = b.len() as isize;
    let max_d = n + m;
    let size = 2 * offset + 1;
    let mut v = vec![0isize; size];
    let mut trace = Vec::new();

    for d in 0..=max_d {
        trace.push(v.clone());
        let mut k = -d;
        while k <= d {
            let idx = |k: isize| (k + offset as isize) as usize;
            let mut x = if k == -d || (k != d && v[idx(k - 1)] < v[idx(k + 1)]) {
                v[idx(k + 1)]
            } else {
                v[idx(k - 1)] + 1
            };
            let mut y = x - k;
            while x < n && y < m && a[x as usize] == b[y as usize] {
                x += 1;
                y += 1;
            }
            v[idx(k)] = x;
            if x >= n && y >= m {
                return trace;
            }
            k += 2;
        }
    }
    trace
}

fn backtrack(a: &[u32], b: &[u32], trace: &[Vec<isize>], offset: usize) -> Vec<Edit> {
    let mut x = a.len() as isize;
    let mut y = b.len() as isize;
    let mut edits = Vec::new();

    for d in (0..trace.len()).rev() {
        let v = &trace[d];
        let d = d as isize;
        let k = x - y;
        let idx = |k: isize| (k + offset as isize) as usize;
        let prev_k = if k == -d || (k != d && v[idx(k - 1)] < v[idx(k + 1)]) {
            k + 1
        } else {
            k - 1
        };
        let prev_x = v[idx(prev_k)];
        let prev_y = prev_x - prev_k;

        while x > prev_x && y > prev_y {
            x -= 1;
            y -= 1;
            edits.push(Edit::Keep);
        }
        if d > 0 {
            if x == prev_x {
                edits.push(Edit::Insert);
            } else {
                edits.push(Edit::Delete);
            }
        }
        x = prev_x;
        y = prev_y;
    }
    edits.reverse();
    edits
}

fn edits_to_hunks(edits: &[Edit]) -> Vec<Hunk> {
    let mut hunks = Vec::new();
    let mut ca = 0usize;
    let mut cb = 0usize;
    let mut i = 0;
    while i < edits.len() {
        match edits[i] {
            Edit::Keep => {
                ca += 1;
                cb += 1;
                i += 1;
            }
            Edit::Delete | Edit::Insert => {
                let a_start = ca;
                let b_start = cb;
                while i < edits.len() {
                    match edits[i] {
                        Edit::Delete => {
                            ca += 1;
                            i += 1;
                        }
                        Edit::Insert => {
                            cb += 1;
                            i += 1;
                        }
                        Edit::Keep => break,
                    }
                }
                hunks.push(Hunk {
                    a_start,
                    a_end: ca,
                    b_start,
                    b_end: cb,
                });
            }
        }
    }
    hunks
}

#[cfg(test)]
mod tests {
    use super::*;

    fn apply(a: &[u32], b: &[u32], hunks: &[Hunk]) -> Vec<u32> {
        let mut out = Vec::new();
        let mut cursor = 0;
        for h in hunks {
            out.extend_from_slice(&a[cursor..h.a_start]);
            out.extend_from_slice(&b[h.b_start..h.b_end]);
            cursor = h.a_end;
        }
        out.extend_from_slice(&a[cursor..]);
        out
    }

    #[test]
    fn empty_both() {
        assert_eq!(diff(&[], &[]), vec![]);
    }

    #[test]
    fn pure_insert() {
        let hunks = diff(&[], &[1, 2, 3]);
        assert_eq!(apply(&[], &[1, 2, 3], &hunks), vec![1, 2, 3]);
    }

    #[test]
    fn pure_delete() {
        let hunks = diff(&[1, 2, 3], &[]);
        assert_eq!(apply(&[1, 2, 3], &[], &hunks), Vec::<u32>::new());
    }

    #[test]
    fn identical_produces_no_hunks() {
        assert_eq!(diff(&[1, 2, 3], &[1, 2, 3]), vec![]);
    }

    #[test]
    fn simple_replace() {
        let a = [1, 2, 3, 4];
        let b = [1, 9, 3, 4];
        let hunks = diff(&a, &b);
        assert_eq!(apply(&a, &b, &hunks), b);
    }

    #[test]
    fn classic_abcabba_cbabac() {
        let a = [1, 2, 3, 1, 2, 2, 1]; // "abcabba"
        let b = [3, 2, 1, 2, 1, 3]; // "cbabac"
        let hunks = diff(&a, &b);
        assert_eq!(apply(&a, &b, &hunks), b);
    }
}
