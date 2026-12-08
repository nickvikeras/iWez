//! Writes the `PaneFrame` v3 golden vectors (DESIGN §5): `<NN-name>.bin` files plus
//! `expected.json` (shape documented in `iwez_proto::golden`).
//!
//! usage: iwez-golden <out_dir>
//!
//! Stale vectors, regular files named like one (`NN-name.bin`: two digits, a dash, lowercase
//! letters, digits and dashes) that this run did not write, are removed; every other file is
//! left alone. Output is deterministic, so running it twice produces byte-identical files.

use std::collections::BTreeSet;
use std::path::Path;
use std::process::ExitCode;

/// Whether `name` has the `NN-name.bin` shape of a golden vector file.
fn is_vector_name(name: &str) -> bool {
    let Some(stem) = name.strip_suffix(".bin") else {
        return false;
    };
    let bytes = stem.as_bytes();
    bytes.len() > 3
        && bytes[..2].iter().all(u8::is_ascii_digit)
        && bytes[2] == b'-'
        && bytes[3..]
            .iter()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || *b == b'-')
}

fn run(out: &Path) -> std::io::Result<usize> {
    std::fs::create_dir_all(out)?;
    let files = iwez_proto::golden::files();
    let written: BTreeSet<&str> = files.iter().map(|(name, _)| name.as_str()).collect();
    for entry in std::fs::read_dir(out)? {
        let entry = entry?;
        let name = entry.file_name();
        let stale = name
            .to_str()
            .is_some_and(|n| is_vector_name(n) && !written.contains(n));
        if stale && entry.file_type()?.is_file() {
            std::fs::remove_file(entry.path())?;
        }
    }
    for (name, bytes) in &files {
        std::fs::write(out.join(name), bytes)?;
    }
    Ok(files.len())
}

fn main() -> ExitCode {
    let mut args = std::env::args_os().skip(1);
    let (Some(out), None) = (args.next(), args.next()) else {
        eprintln!("usage: iwez-golden <out_dir>");
        return ExitCode::from(2);
    };
    let out = Path::new(&out);
    match run(out) {
        Ok(n) => {
            eprintln!("wrote {n} golden files to {}", out.display());
            ExitCode::SUCCESS
        }
        Err(e) => {
            eprintln!("iwez-golden: {}: {e}", out.display());
            ExitCode::FAILURE
        }
    }
}
