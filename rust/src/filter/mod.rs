//! EasyList → WebKit Content Rule List compiler.
//!
//! WebKit's `WKContentRuleList` accepts a JSON array of Safari content-blocker
//! rules. We parse Adblock Plus–style filters and emit that JSON so blocking
//! happens inside the WebKit network stack — no persistent JS extension.

mod compiler;
mod parser;

pub use compiler::{
    compile_content_rules, compile_cosmetic_css, compile_fast, compile_filters, ContentRuleCompiler,
    FastCompile, FAST_BLOCK_BUDGET,
};
#[allow(unused_imports)]
pub use parser::{FilterKind, ParsedFilter};
