//! Turn an EasyList-style filter file into WKContentRuleList JSON.
//!
//! Usage: compile_blocklist <filters.txt> <output.json>
//!
//! The refresh script compresses this JSON into the bundled DEFLATE file.

use std::env;
use std::fs;
use std::process::ExitCode;

use blowtorch_core::compile_fast;

fn main() -> ExitCode {
    let mut args = env::args().skip(1);
    let Some(input) = args.next() else {
        eprintln!("usage: compile_blocklist <filters.txt> <output.json>");
        return ExitCode::from(2);
    };
    let Some(output) = args.next() else {
        eprintln!("usage: compile_blocklist <filters.txt> <output.json>");
        return ExitCode::from(2);
    };

    let text = match fs::read_to_string(&input) {
        Ok(text) => text,
        Err(error) => {
            eprintln!("failed to read {input}: {error}");
            return ExitCode::from(1);
        }
    };

    let compiled = compile_fast(&text);
    if let Err(error) = fs::write(&output, &compiled.json) {
        eprintln!("failed to write {output}: {error}");
        return ExitCode::from(1);
    }

    eprintln!(
        "wrote {} block rules, {} exceptions, {} bytes{}",
        compiled.block_rules,
        compiled.exception_rules,
        compiled.json.len(),
        if compiled.truncated { " (truncated)" } else { "" }
    );
    ExitCode::SUCCESS
}
