//! M0 exit criterion: `mergetool tokens file --json` round-trips byte-identically.

use std::io::Write;
use std::process::{Command, Stdio};

fn run_cli(path: &std::path::Path) -> Vec<u8> {
    let exe = env!("CARGO_BIN_EXE_mergetool");
    let output = Command::new(exe)
        .arg("tokens")
        .arg(path)
        .arg("--json")
        .stdout(Stdio::piped())
        .output()
        .expect("failed to run mergetool binary");
    assert!(
        output.status.success(),
        "mergetool exited non-zero: {:?}",
        output
    );
    output.stdout
}

fn assert_round_trips(bytes: &[u8]) {
    // Exercise the library path directly.
    let value = mergetool_cli::tokens_json(bytes);
    assert_eq!(
        mergetool_cli::reconstruct(&value),
        bytes,
        "library round trip mismatch"
    );

    // Exercise the actual CLI binary end to end.
    let mut file = tempfile();
    file.write_all(bytes).unwrap();
    let stdout = run_cli(file.path());
    let json: serde_json::Value = serde_json::from_slice(&stdout).expect("valid JSON on stdout");
    assert_eq!(
        mergetool_cli::reconstruct(&json),
        bytes,
        "CLI round trip mismatch"
    );
}

fn tempfile() -> NamedTempFile {
    NamedTempFile::new()
}

/// Minimal stand-in for a temp file so the test has no extra dependency.
struct NamedTempFile {
    path: std::path::PathBuf,
    file: std::fs::File,
}

impl NamedTempFile {
    fn new() -> Self {
        let mut path = std::env::temp_dir();
        let unique = format!(
            "mergetool-roundtrip-{}-{}.bin",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        );
        path.push(unique);
        let file = std::fs::File::create(&path).unwrap();
        NamedTempFile { path, file }
    }

    fn path(&self) -> &std::path::Path {
        &self.path
    }
}

impl Write for NamedTempFile {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.file.write(buf)
    }
    fn flush(&mut self) -> std::io::Result<()> {
        self.file.flush()
    }
}

impl Drop for NamedTempFile {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.path);
    }
}

#[test]
fn empty_file() {
    assert_round_trips(b"");
}

#[test]
fn no_trailing_newline() {
    assert_round_trips(b"line one\nline two");
}

#[test]
fn trailing_newline() {
    assert_round_trips(b"line one\nline two\n");
}

#[test]
fn mixed_crlf_lf() {
    assert_round_trips(b"a\r\nb\nc\r\n");
}

#[test]
fn invalid_utf8() {
    assert_round_trips(&[b'a', 0xFF, 0xFE, b'\n', b'b', 0x00, b'c']);
}

#[test]
fn trailing_whitespace_preserved_in_raw() {
    assert_round_trips(b"foo   \nbar\t\t\n");
}
