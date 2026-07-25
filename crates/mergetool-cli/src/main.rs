use std::env;
use std::fs;
use std::io::Write;
use std::process::ExitCode;

fn main() -> ExitCode {
    let args: Vec<String> = env::args().collect();

    match args.get(1).map(String::as_str) {
        Some("tokens") => tokens_cmd(&args[2..]),
        _ => {
            eprintln!("usage: mergetool tokens <file> --json");
            ExitCode::FAILURE
        }
    }
}

fn tokens_cmd(args: &[String]) -> ExitCode {
    let mut path: Option<&str> = None;
    let mut json = false;
    for arg in args {
        match arg.as_str() {
            "--json" => json = true,
            other => path = Some(other),
        }
    }

    let Some(path) = path else {
        eprintln!("usage: mergetool tokens <file> --json");
        return ExitCode::FAILURE;
    };
    if !json {
        eprintln!("mergetool tokens: only --json output is supported");
        return ExitCode::FAILURE;
    }

    let bytes = match fs::read(path) {
        Ok(b) => b,
        Err(e) => {
            eprintln!("mergetool tokens: {path}: {e}");
            return ExitCode::FAILURE;
        }
    };

    let value = mergetool_cli::tokens_json(&bytes);
    let rendered = match serde_json::to_vec(&value) {
        Ok(v) => v,
        Err(e) => {
            eprintln!("mergetool tokens: failed to serialize output: {e}");
            return ExitCode::FAILURE;
        }
    };
    let stdout = std::io::stdout();
    let mut lock = stdout.lock();
    if lock
        .write_all(&rendered)
        .and_then(|_| lock.write_all(b"\n"))
        .is_err()
    {
        eprintln!("mergetool tokens: failed to write output");
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}
