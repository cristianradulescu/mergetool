use std::env;
use std::fs;
use std::io::Write;
use std::process::ExitCode;

fn main() -> ExitCode {
    let args: Vec<String> = env::args().collect();

    match args.get(1).map(String::as_str) {
        Some("tokens") => tokens_cmd(&args[2..]),
        Some("diff") => diff_cmd(&args[2..]),
        Some("merge") => merge_cmd(&args[2..]),
        _ => {
            eprintln!("usage: mergetool tokens <file> --json");
            eprintln!("       mergetool diff <file_a> <file_b> --json");
            eprintln!(
                "       mergetool merge <base> <ours> <theirs> --json [--decide N=ours|theirs]..."
            );
            ExitCode::FAILURE
        }
    }
}

fn merge_cmd(args: &[String]) -> ExitCode {
    let mut paths: Vec<&str> = Vec::new();
    let mut json = false;
    let mut decisions: Vec<(usize, &str)> = Vec::new();
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--json" => json = true,
            "--decide" => {
                i += 1;
                let Some(spec) = args.get(i) else {
                    eprintln!("mergetool merge: --decide requires N=ours|theirs");
                    return ExitCode::FAILURE;
                };
                let Some((idx, side)) = spec.split_once('=') else {
                    eprintln!("mergetool merge: invalid --decide {spec}, expected N=ours|theirs");
                    return ExitCode::FAILURE;
                };
                let Ok(idx) = idx.parse::<usize>() else {
                    eprintln!("mergetool merge: invalid region index in --decide {spec}");
                    return ExitCode::FAILURE;
                };
                decisions.push((idx, side));
            }
            other => paths.push(other),
        }
        i += 1;
    }

    let [base_path, ours_path, theirs_path] = paths[..] else {
        eprintln!(
            "usage: mergetool merge <base> <ours> <theirs> --json [--decide N=ours|theirs]..."
        );
        return ExitCode::FAILURE;
    };
    if !json {
        eprintln!("mergetool merge: only --json output is supported");
        return ExitCode::FAILURE;
    }

    let read = |path: &str| -> Result<Vec<u8>, ExitCode> {
        fs::read(path).map_err(|e| {
            eprintln!("mergetool merge: {path}: {e}");
            ExitCode::FAILURE
        })
    };
    let (base, ours, theirs) = match (read(base_path), read(ours_path), read(theirs_path)) {
        (Ok(a), Ok(b), Ok(c)) => (a, b, c),
        (Err(e), ..) | (_, Err(e), _) | (.., Err(e)) => return e,
    };

    write_json(
        &mergetool_cli::merge_json(&base, &ours, &theirs, &decisions),
        "mergetool merge",
    )
}

fn diff_cmd(args: &[String]) -> ExitCode {
    let mut paths: Vec<&str> = Vec::new();
    let mut json = false;
    for arg in args {
        match arg.as_str() {
            "--json" => json = true,
            other => paths.push(other),
        }
    }

    let [path_a, path_b] = paths[..] else {
        eprintln!("usage: mergetool diff <file_a> <file_b> --json");
        return ExitCode::FAILURE;
    };
    if !json {
        eprintln!("mergetool diff: only --json output is supported");
        return ExitCode::FAILURE;
    }

    let a = match fs::read(path_a) {
        Ok(b) => b,
        Err(e) => {
            eprintln!("mergetool diff: {path_a}: {e}");
            return ExitCode::FAILURE;
        }
    };
    let b = match fs::read(path_b) {
        Ok(b) => b,
        Err(e) => {
            eprintln!("mergetool diff: {path_b}: {e}");
            return ExitCode::FAILURE;
        }
    };

    write_json(&mergetool_cli::diff_json(&a, &b), "mergetool diff")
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

    write_json(&mergetool_cli::tokens_json(&bytes), "mergetool tokens")
}

fn write_json(value: &serde_json::Value, prog: &str) -> ExitCode {
    let rendered = match serde_json::to_vec(value) {
        Ok(v) => v,
        Err(e) => {
            eprintln!("{prog}: failed to serialize output: {e}");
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
        eprintln!("{prog}: failed to write output");
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}
