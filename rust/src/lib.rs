//! Blowtorch Core — build-time EasyList compiler for the macOS browser shell.
//!
//! The app does not link this crate. `compile_blocklist` writes a
//! `WKContentRuleList` JSON file that WebKit installs directly.

mod filter;

pub use filter::{
    compile_content_rules, compile_cosmetic_css, compile_fast, compile_filters, ContentRuleCompiler,
    FastCompile, FAST_BLOCK_BUDGET,
};
