//! Emit Safari / WebKit Content Blocker JSON from parsed Adblock filters.
//!
//! Format reference:
//! https://developer.apple.com/documentation/safariservices/creating_a_content_blocker
//!
//! WebKit hard-caps compiled rule lists (~50k rules on recent macOS). We keep a
//! configurable budget and prefer network blocks over cosmetics when trimming.
//!
//! JSON is written straight into one buffer. The common EasyList shape
//! (`||host^` plus a few options) never builds an intermediate rule object.

use std::collections::{HashMap, HashSet};

use super::parser::{
    classify_line, parse_line, resolve_resource_types, selector_is_procedural, type_key, FilterKind,
    LineClass, ParsedFilter, TypeKey, TRAILING_SEPARATOR,
};

/// Default WebKit-friendly rule budget (network + cosmetic css rules).
pub const DEFAULT_RULE_BUDGET: usize = 45_000;

#[derive(Debug, Default)]
pub struct CompileStats {
    pub lines_seen: usize,
    pub network_rules: usize,
    pub cosmetic_rules: usize,
    pub skipped: usize,
    pub truncated: bool,
}

#[derive(Debug)]
pub struct ContentRuleCompiler {
    budget: usize,
    /// Blocks plus covering exceptions. WebKit has rejected longer lists, and
    /// the fallback list blocks less than a shorter one that still compiles.
    total_ceiling: usize,
}

/// JSON for `WKContentRuleList` plus generic cosmetic CSS, produced in one scan.
pub struct CompiledFilters {
    pub json: String,
    pub css: String,
}

impl Default for ContentRuleCompiler {
    fn default() -> Self {
        Self {
            budget: DEFAULT_RULE_BUDGET,
            total_ceiling: FAST_TOTAL_CEILING,
        }
    }
}

impl ContentRuleCompiler {
    pub fn new(budget: usize) -> Self {
        Self {
            budget,
            total_ceiling: FAST_TOTAL_CEILING,
        }
    }

    #[cfg(test)]
    fn with_limits(budget: usize, total_ceiling: usize) -> Self {
        Self {
            budget,
            total_ceiling,
        }
    }

    /// Compile filter list text into a JSON array string for `WKContentRuleListStore`.
    pub fn compile(&self, filter_text: &str) -> (String, CompileStats) {
        let (json, _, stats) = self.compile_pair(filter_text);
        (json, stats)
    }

    /// One pass over `filter_text`. Network rules are emitted as ordinary blocks,
    /// then `@@` exceptions, then `$important` blocks, then cosmetic
    /// `css-display-none`. `ignore-previous-rules` only clears earlier rules, so
    /// an exception that appears before a block in the source must still be
    /// written after it. Generic `##` CSS is only for selectors with no domain
    /// and no `#@#` exception.
    pub fn compile_pair(&self, filter_text: &str) -> (String, String, CompileStats) {
        let mut stats = CompileStats::default();
        let mut blocks = OutList::new();
        let mut allows = OutList::new();
        let mut importants = OutList::new();

        let mut generic: Vec<&str> = Vec::new();
        let mut seen_generic: HashSet<&str> = HashSet::new();
        // Byte spans of cosmetic lines, kept only while network rules still fit.
        let mut cosmetic_spans: Vec<(u32, u32)> = Vec::new();
        // `#@#` exceptions. `None` means the selector must not be hidden anywhere.
        let mut exceptions: HashMap<&str, Option<Vec<&str>>> = HashMap::new();

        let bytes = filter_text.as_bytes();
        let mut i = 0;
        while i < bytes.len() {
            let start = i;
            while i < bytes.len() && bytes[i] != b'\n' {
                i += 1;
            }
            let mut end = i;
            if end > start && bytes[end - 1] == b'\r' {
                end -= 1;
            }
            if i < bytes.len() {
                i += 1;
            }

            stats.lines_seen += 1;
            let line = filter_text[start..end].trim();
            if line.is_empty() {
                stats.skipped += 1;
                continue;
            }
            let lead = line.as_bytes()[0];
            if lead == b'!' || lead == b'[' {
                stats.skipped += 1;
                continue;
            }

            match classify_line(line) {
                LineClass::Cosmetic { domains, selector } => {
                    // Bare `##sel` only. `~host##sel` is a content rule, not global CSS.
                    if domains.is_empty() && seen_generic.insert(selector) {
                        generic.push(selector);
                    }
                    if stats.network_rules < self.budget && end <= u32::MAX as usize {
                        cosmetic_spans.push((start as u32, (end - start) as u32));
                    } else if stats.network_rules >= self.budget {
                        stats.truncated = true;
                    }
                    continue;
                }
                LineClass::CosmeticException { domains, selector } => {
                    note_exception(&mut exceptions, domains, selector);
                    continue;
                }
                LineClass::Unsupported => {
                    stats.skipped += 1;
                    continue;
                }
                LineClass::Network => {}
            }

            if stats.network_rules >= self.budget {
                stats.truncated = true;
                stats.skipped += 1;
                continue;
            }

            match write_simple_network(line, &mut blocks, &mut allows, &mut importants) {
                SimpleWrite::Written => {
                    stats.network_rules += 1;
                    continue;
                }
                SimpleWrite::Skipped => {
                    stats.skipped += 1;
                    continue;
                }
                SimpleWrite::NotSimple => {}
            }

            let Some(parsed) = parse_line(line) else {
                stats.skipped += 1;
                continue;
            };
            if parsed.kind != FilterKind::NetworkBlock && parsed.kind != FilterKind::NetworkAllow {
                stats.skipped += 1;
                continue;
            }
            if write_network_rule(&mut blocks, &mut allows, &mut importants, &parsed) {
                stats.network_rules += 1;
            } else {
                stats.skipped += 1;
            }
        }

        let generic: Vec<&str> = generic
            .into_iter()
            .filter(|sel| !exceptions.contains_key(sel))
            .collect();

        let mut cosmetics = OutList::new();
        if stats.network_rules < self.budget {
            for (span_start, span_len) in cosmetic_spans {
                if stats.network_rules + stats.cosmetic_rules >= self.budget {
                    stats.truncated = true;
                    break;
                }
                let start = span_start as usize;
                let end = start + span_len as usize;
                if end > filter_text.len() {
                    continue;
                }
                let Some(parsed) = parse_line(&filter_text[start..end]) else {
                    stats.skipped += 1;
                    continue;
                };
                if parsed.kind != FilterKind::ElementHide {
                    continue;
                }
                if write_cosmetic_rule(&mut cosmetics, &parsed, &exceptions) {
                    stats.cosmetic_rules += 1;
                } else {
                    stats.skipped += 1;
                }
            }
        }

        let mut json = String::with_capacity(
            filter_text
                .len()
                .min(self.budget.saturating_mul(160))
                .max(2),
        );
        json.push('[');
        let mut first = true;
        append_list(&mut json, &mut first, &blocks);
        append_list(&mut json, &mut first, &allows);
        append_list(&mut json, &mut first, &importants);
        append_list(&mut json, &mut first, &cosmetics);
        json.push(']');
        (json, build_generic_css(&generic), stats)
    }

    /// Host-anchored network rules only. Script and XHR rules survive first.
    /// A bare host block is emitted without `media`, so a video page's segment
    /// requests are not run through the list. Media-only rules lose the budget.
    pub fn compile_fast(&self, filter_text: &str) -> FastCompile {
        let mut blocks: Vec<FastRule> = Vec::new();
        let mut allows: Vec<FastRule> = Vec::new();
        let mut importants: Vec<FastRule> = Vec::new();
        let mut seen: HashSet<String> = HashSet::new();
        let mut index: u32 = 0;

        for line in filter_text.lines() {
            let line = line.trim();
            if line.is_empty() {
                continue;
            }
            let lead = line.as_bytes()[0];
            if lead == b'!' || lead == b'[' || line.contains("##") || line.contains("#@#") || line.contains("#?#")
            {
                continue;
            }
            let Ok(rule) = parse_simple_network(line) else {
                continue;
            };
            if !rule.host.contains('.') {
                continue;
            }
            let key = rule.dedup_key();
            if !seen.insert(key) {
                continue;
            }
            let fast = FastRule {
                index,
                score: rule.score(),
                host: rule.host.to_ascii_lowercase(),
                json: rule.to_json(),
            };
            index = index.saturating_add(1);
            if rule.allow {
                allows.push(fast);
            } else if rule.important {
                importants.push(fast);
            } else {
                blocks.push(fast);
            }
        }

        let input_count = blocks.len() + importants.len();
        let budget = self.budget;
        let ceiling = self.total_ceiling.max(1);
        // Important blocks override exceptions, so they take budget first.
        importants.sort_by(|a, b| a.index.cmp(&b.index));
        let important_take = importants.len().min(budget).min(ceiling);
        let kept_important: Vec<FastRule> = importants.into_iter().take(important_take).collect();

        let block_room = budget.saturating_sub(kept_important.len());
        blocks.sort_by(|a, b| b.score.cmp(&a.score).then(a.index.cmp(&b.index)));
        // Adding a block never removes an exception, so the longest high-score
        // prefix that fits the ceiling is the one to keep.
        let mut low = 0usize;
        let mut high = blocks.len().min(block_room);
        let mut best = 0usize;
        while low <= high {
            let mid = low + (high - low) / 2;
            let (exact, parents) = index_block_hosts(&blocks[..mid], &kept_important);
            let exceptions = allows
                .iter()
                .filter(|rule| exception_covers(&rule.host, &exact, &parents))
                .count();
            if mid + kept_important.len() + exceptions <= ceiling {
                best = mid;
                if mid == high {
                    break;
                }
                low = mid + 1;
            } else if mid == 0 {
                break;
            } else {
                high = mid - 1;
            }
        }

        let mut kept_blocks: Vec<FastRule> = blocks.into_iter().take(best).collect();
        kept_blocks.sort_by(|a, b| a.index.cmp(&b.index));
        let (exact, parents) = index_block_hosts(&kept_blocks, &kept_important);
        allows.retain(|rule| exception_covers(&rule.host, &exact, &parents));
        allows.sort_by(|a, b| a.index.cmp(&b.index));
        // Importants alone can still overflow a tiny ceiling. Drop the extra
        // exceptions rather than emit a list WebKit will reject.
        let mut dropped_exception = false;
        while kept_important.len() + kept_blocks.len() + allows.len() > ceiling && !allows.is_empty()
        {
            allows.pop();
            dropped_exception = true;
        }
        let truncated =
            kept_blocks.len() + kept_important.len() < input_count || dropped_exception;

        let mut json = String::with_capacity((kept_blocks.len() + allows.len() + kept_important.len()) * 160 + 2);
        json.push('[');
        let mut first = true;
        push_rules(&mut json, &mut first, &kept_blocks);
        push_rules(&mut json, &mut first, &allows);
        push_rules(&mut json, &mut first, &kept_important);
        json.push(']');

        FastCompile {
            json,
            block_rules: kept_blocks.len() + kept_important.len(),
            exception_rules: allows.len(),
            truncated,
        }
    }
}

/// Public helper used by FFI.
pub fn compile_content_rules(filter_text: &str) -> Result<String, String> {
    let (json, _) = ContentRuleCompiler::default().compile(filter_text);
    Ok(json)
}

/// Public helper used by FFI — generic cosmetic CSS for document-start injection.
/// Domain-scoped cosmetics are emitted as content-rule `css-display-none` instead.
pub fn compile_cosmetic_css(filter_text: &str) -> Result<String, String> {
    let (_, css, _) = ContentRuleCompiler::default().compile_pair(filter_text);
    Ok(css)
}

/// Single scan that returns both WKContentRuleList JSON and generic cosmetic CSS.
pub fn compile_filters(filter_text: &str) -> Result<CompiledFilters, String> {
    let (json, css, _) = ContentRuleCompiler::default().compile_pair(filter_text);
    Ok(CompiledFilters { json, css })
}

/// Network-only host rules shipped with the app. Cosmetic and regex filters are
/// dropped so WebKit is not asked to test an expensive pattern on every request.
/// High scores fill this first; [`FAST_TOTAL_CEILING`] then trims so the
/// exceptions that cover the kept hosts still fit in a list WebKit will compile.
pub const FAST_BLOCK_BUDGET: usize = 45_000;

/// Blocks plus covering exceptions. Above this, `WKContentRuleListStore` has
/// rejected the whole file and the app falls back to a handful of hosts.
pub const FAST_TOTAL_CEILING: usize = 50_000;

#[derive(Debug)]
pub struct FastCompile {
    pub json: String,
    pub block_rules: usize,
    pub exception_rules: usize,
    pub truncated: bool,
}

/// Compile a compact host blocklist. Block rules are capped at [`FAST_BLOCK_BUDGET`].
/// `@@||host^` exceptions that cover a kept block are emitted after those blocks.
pub fn compile_fast(filter_text: &str) -> FastCompile {
    ContentRuleCompiler::new(FAST_BLOCK_BUDGET).compile_fast(filter_text)
}

enum SimpleWrite {
    Written,
    /// Recognized as a rule we deliberately drop (unsupported option).
    Skipped,
    NotSimple,
}

struct OutList {
    buf: String,
    first: bool,
}

impl OutList {
    fn new() -> Self {
        Self {
            buf: String::new(),
            first: true,
        }
    }

    fn begin(&mut self) -> &mut String {
        if !self.first {
            self.buf.push(',');
        }
        self.first = false;
        &mut self.buf
    }
}

fn append_list(dst: &mut String, dst_first: &mut bool, src: &OutList) {
    if src.buf.is_empty() {
        return;
    }
    if !*dst_first {
        dst.push(',');
    }
    *dst_first = false;
    dst.push_str(&src.buf);
}

fn bucket<'a>(
    allow: bool,
    important: bool,
    blocks: &'a mut OutList,
    allows: &'a mut OutList,
    importants: &'a mut OutList,
) -> &'a mut OutList {
    if allow {
        allows
    } else if important {
        importants
    } else {
        blocks
    }
}

/// `||host^` / `@@||host^$script,third-party` — the bulk of EasyList network rules.
fn write_simple_network(
    line: &str,
    blocks: &mut OutList,
    allows: &mut OutList,
    importants: &mut OutList,
) -> SimpleWrite {
    let rule = match parse_simple_network(line) {
        Ok(rule) => rule,
        Err(kind) => return kind,
    };
    let list = bucket(rule.allow, rule.important, blocks, allows, importants);
    let out = list.begin();
    out.push_str(&rule.to_json());
    SimpleWrite::Written
}

struct SimpleNet {
    allow: bool,
    important: bool,
    match_case: bool,
    third_party: Option<bool>,
    resources: Vec<&'static str>,
    host: String,
    trailing_sep: bool,
}

impl SimpleNet {
    fn score(&self) -> i32 {
        if self.important {
            return 10_000;
        }
        // Script and XHR rules skip the work that keeps a tab hot. A bare
        // `||host^` is stored for every type except media. Media-only rules
        // match segment URLs on a video page, which is the wrong place to
        // spend the budget. Popup-only rules lose when the budget is full.
        let has_script = self.resources.iter().any(|kind| *kind == "script");
        let has_xhr = self.resources.iter().any(|kind| *kind == "raw");
        let has_media = self.resources.iter().any(|kind| *kind == "media");
        let has_image = self.resources.iter().any(|kind| *kind == "image");
        let mut score = if has_script || has_xhr {
            300
        } else if self.resources.is_empty() {
            240
        } else if has_image {
            180
        } else if self.resources == ["document"] {
            70
        } else if has_media {
            40
        } else if self.resources == ["popup"] {
            30
        } else {
            40
        };
        score += match self.third_party {
            Some(true) => 50,
            None => 25,
            Some(false) => 0,
        };
        if self.host.matches('.').count() == 1 {
            score += 15;
        }
        if is_heavy_ad_host(&self.host) {
            score += 500;
        }
        score
    }

    fn dedup_key(&self) -> String {
        let party = match self.third_party {
            Some(true) => "3",
            Some(false) => "1",
            None => "*",
        };
        let mut key = String::with_capacity(self.host.len() + self.resources.len() * 8 + 16);
        key.push_str(&self.host.to_ascii_lowercase());
        key.push('|');
        key.push(if self.allow { 'a' } else { 'b' });
        key.push(if self.important { 'i' } else { '-' });
        key.push_str(party);
        key.push(if self.trailing_sep { '^' } else { '-' });
        key.push(if self.match_case { 'c' } else { '-' });
        for kind in &self.resources {
            key.push(',');
            key.push_str(kind);
        }
        key
    }

    fn to_json(&self) -> String {
        let mut out = String::with_capacity(96 + self.host.len() * 2);
        out.push_str("{\"trigger\":{\"url-filter\":\"^https?://([a-zA-Z0-9-]+\\\\.)*");
        for b in self.host.bytes() {
            if b == b'.' {
                out.push_str("\\\\.");
            } else {
                out.push(b as char);
            }
        }
        if self.trailing_sep {
            out.push_str(TRAILING_SEPARATOR);
        }
        out.push('"');
        push_case(&mut out, self.match_case);
        if self.allow {
            push_resource_types(&mut out, &self.resources);
        } else {
            push_block_resource_types(&mut out, &self.resources);
        }
        push_load_type(&mut out, self.third_party);
        let action = if self.allow {
            "ignore-previous-rules"
        } else {
            "block"
        };
        out.push_str("},\"action\":{\"type\":\"");
        out.push_str(action);
        out.push_str("\"}}");
        out
    }
}

fn parse_simple_network(line: &str) -> Result<SimpleNet, SimpleWrite> {
    let bytes = line.as_bytes();
    let mut i = 0;
    let mut allow = false;
    if bytes.len() >= 2 && bytes[0] == b'@' && bytes[1] == b'@' {
        allow = true;
        i = 2;
    }
    if i + 2 > bytes.len() || bytes[i] != b'|' || bytes[i + 1] != b'|' {
        return Err(SimpleWrite::NotSimple);
    }
    i += 2;
    let host_start = i;
    while i < bytes.len() {
        match bytes[i] {
            b'a'..=b'z' | b'A'..=b'Z' | b'0'..=b'9' | b'.' | b'-' | b'_' | b'%' => i += 1,
            _ => break,
        }
    }
    if i == host_start {
        return Err(SimpleWrite::NotSimple);
    }
    let host = line[host_start..i].to_string();
    let trailing_sep = i < bytes.len() && bytes[i] == b'^';
    if trailing_sep {
        i += 1;
    }

    let options = if i == bytes.len() {
        ""
    } else if bytes[i] == b'$' {
        if i + 1 == bytes.len() {
            return Err(SimpleWrite::NotSimple);
        }
        &line[i + 1..]
    } else {
        return Err(SimpleWrite::NotSimple);
    };

    let mut third_party: Option<bool> = None;
    let mut positive: Vec<&'static str> = Vec::new();
    let mut negated: Vec<&'static str> = Vec::new();
    let mut saw_unmapped = false;
    let mut important = false;
    let mut match_case = false;
    let mut cosmetic_only = false;
    if !options.is_empty() {
        for opt in options.split(',') {
            let opt = opt.trim();
            if opt.is_empty() {
                continue;
            }
            if opt.as_bytes().contains(&b'=') {
                return Err(SimpleWrite::NotSimple);
            }
            let inverted = opt.as_bytes().first() == Some(&b'~');
            let key = opt.trim_start_matches('~');
            match key {
                "third-party" | "3p" => third_party = Some(!inverted),
                "first-party" | "1p" => third_party = Some(inverted),
                "important" => important = true,
                "match-case" => match_case = true,
                "elemhide" | "generichide" | "genericblock" | "badfilter" | "inline-script"
                | "inline-font" => cosmetic_only = true,
                other => match type_key(other) {
                    Some(TypeKey::WebKit(wk)) if !inverted => positive.push(wk),
                    Some(TypeKey::WebKit(wk)) => negated.push(wk),
                    Some(TypeKey::Unmapped) => saw_unmapped = true,
                    None => return Err(SimpleWrite::Skipped),
                },
            }
        }
    }

    let network = third_party.is_some()
        || important
        || match_case
        || !positive.is_empty()
        || !negated.is_empty()
        || saw_unmapped;
    if cosmetic_only && !network {
        return Err(SimpleWrite::Skipped);
    }
    let Some(resources) = resolve_resource_types(&positive, &negated, saw_unmapped) else {
        return Err(SimpleWrite::Skipped);
    };

    Ok(SimpleNet {
        allow,
        important,
        match_case,
        third_party,
        resources,
        host,
        trailing_sep,
    })
}

struct FastRule {
    index: u32,
    score: i32,
    host: String,
    json: String,
}

fn push_rules(dst: &mut String, first: &mut bool, rules: &[FastRule]) {
    for rule in rules {
        if !*first {
            dst.push(',');
        }
        *first = false;
        dst.push_str(&rule.json);
    }
}

fn index_block_hosts(blocks: &[FastRule], importants: &[FastRule]) -> (HashSet<String>, HashSet<String>) {
    let mut exact = HashSet::new();
    let mut parents = HashSet::new();
    for rule in blocks.iter().chain(importants.iter()) {
        exact.insert(rule.host.clone());
        let mut rest = rule.host.as_str();
        while let Some(dot) = rest.find('.') {
            rest = &rest[dot + 1..];
            if !rest.contains('.') {
                break;
            }
            parents.insert(rest.to_string());
        }
    }
    (exact, parents)
}

/// Hosts that carry most ad scripts and frames. EasyList lists them after a long
/// tail of one-off domains, so a flat budget would drop them.
fn is_heavy_ad_host(host: &str) -> bool {
    const SUFFIXES: &[&str] = &[
        "doubleclick.net",
        "googlesyndication.com",
        "googleadservices.com",
        "googletagservices.com",
        "googletagmanager.com",
        "2mdn.net",
        "adservice.google.com",
        "adnxs.com",
        "adsrvr.org",
        "amazon-adsystem.com",
        "taboola.com",
        "outbrain.com",
        "moatads.com",
        "scorecardresearch.com",
        "quantserve.com",
        "facebook.net",
        "rubiconproject.com",
        "pubmatic.com",
        "openx.net",
        "criteo.com",
        "criteo.net",
        "casalemedia.com",
        "serving-sys.com",
        "adsafeprotected.com",
        "media.net",
        "smartadserver.com",
        "contextweb.com",
        "yieldmo.com",
        "teads.tv",
        "3lift.com",
        "sharethrough.com",
    ];
    let lowered = host.to_ascii_lowercase();
    let host = lowered.as_bytes();
    SUFFIXES.iter().any(|suffix| {
        let suffix = suffix.as_bytes();
        if host == suffix {
            return true;
        }
        host.len() > suffix.len()
            && host.ends_with(suffix)
            && host[host.len() - suffix.len() - 1] == b'.'
    })
}

fn exception_covers(host: &str, exact: &HashSet<String>, parents: &HashSet<String>) -> bool {
    if exact.contains(host) || parents.contains(host) {
        return true;
    }
    let mut rest = host;
    while let Some(dot) = rest.find('.') {
        rest = &rest[dot + 1..];
        if !rest.contains('.') {
            break;
        }
        if exact.contains(rest) {
            return true;
        }
    }
    false
}

fn write_network_rule(
    blocks: &mut OutList,
    allows: &mut OutList,
    importants: &mut OutList,
    f: &ParsedFilter<'_>,
) -> bool {
    if f.url_pattern.is_empty() {
        return false;
    }
    let action = match f.kind {
        FilterKind::NetworkBlock => "block",
        FilterKind::NetworkAllow => "ignore-previous-rules",
        FilterKind::ElementHide | FilterKind::ElementHideException => return false,
    };
    let allow = f.kind == FilterKind::NetworkAllow;

    let list = bucket(allow, f.important, blocks, allows, importants);
    let out = list.begin();
    out.push_str("{\"trigger\":{\"url-filter\":\"");
    push_json_escaped(out, &f.url_pattern);
    out.push('"');
    push_case(out, f.match_case);
    if allow {
        push_resource_types(out, &f.resource_types);
    } else {
        push_block_resource_types(out, &f.resource_types);
    }
    push_load_type(out, f.load_type_third_party);
    push_domains(out, "if-domain", &f.if_domain);
    push_domains(out, "unless-domain", &f.unless_domain);
    out.push_str("},\"action\":{\"type\":\"");
    out.push_str(action);
    out.push_str("\"}}");
    true
}

fn write_cosmetic_rule(
    out: &mut OutList,
    f: &ParsedFilter<'_>,
    exceptions: &HashMap<&str, Option<Vec<&str>>>,
) -> bool {
    let Some(selector) = f.selector else {
        return false;
    };
    if selector.is_empty() || selector_is_procedural(selector) {
        return false;
    }

    let mut extra: &[&str] = &[];
    if f.if_domain.is_empty() {
        match exceptions.get(selector) {
            Some(None) => return false,
            Some(Some(domains)) => extra = domains.as_slice(),
            None => {}
        }
    }

    let buf = out.begin();
    buf.push_str("{\"trigger\":{\"url-filter\":\".*\"");
    push_domains(buf, "if-domain", &f.if_domain);
    if extra.is_empty() {
        push_domains(buf, "unless-domain", &f.unless_domain);
    } else if f.unless_domain.is_empty() {
        push_domains(buf, "unless-domain", extra);
    } else {
        let mut merged = f.unless_domain.clone();
        merged.extend_from_slice(extra);
        push_domains(buf, "unless-domain", &merged);
    }
    buf.push_str("},\"action\":{\"type\":\"css-display-none\",\"selector\":\"");
    push_json_escaped(buf, selector);
    buf.push_str("\"}}");
    true
}

fn note_exception<'a>(
    map: &mut HashMap<&'a str, Option<Vec<&'a str>>>,
    domains: &'a str,
    selector: &'a str,
) {
    if domains.is_empty() {
        map.insert(selector, None);
        return;
    }
    if matches!(map.get(selector), Some(None)) {
        return;
    }
    let mut hosts = Vec::new();
    for d in domains.split(',') {
        let d = d.trim();
        if d.is_empty() || d.starts_with('~') {
            continue;
        }
        hosts.push(d);
    }
    if hosts.is_empty() {
        return;
    }
    match map.get_mut(selector) {
        Some(Some(list)) => list.extend(hosts),
        Some(None) => {}
        None => {
            map.insert(selector, Some(hosts));
        }
    }
}

fn push_case(out: &mut String, match_case: bool) {
    if match_case {
        out.push_str(",\"url-filter-is-case-sensitive\":true");
    }
}

/// Untyped blocks match every request, including media segments. Video and
/// canvas pages issue those in a tight loop. Exceptions stay untyped so an
/// `@@||host^` still covers a media-specific block.
const SCOPED_BLOCK_TYPES: &[&str] = &[
    "document",
    "image",
    "style-sheet",
    "script",
    "font",
    "raw",
    "svg-document",
    "popup",
];

fn push_block_resource_types(out: &mut String, types: &[&str]) {
    if types.is_empty() {
        push_resource_types(out, SCOPED_BLOCK_TYPES);
        return;
    }
    push_resource_types(out, types);
}

fn push_resource_types(out: &mut String, types: &[&str]) {
    if types.is_empty() {
        return;
    }
    out.push_str(",\"resource-type\":[");
    for (i, t) in types.iter().enumerate() {
        if i > 0 {
            out.push(',');
        }
        out.push('"');
        out.push_str(t);
        out.push('"');
    }
    out.push(']');
}

fn push_load_type(out: &mut String, third_party: Option<bool>) {
    match third_party {
        Some(true) => out.push_str(",\"load-type\":[\"third-party\"]"),
        Some(false) => out.push_str(",\"load-type\":[\"first-party\"]"),
        None => {}
    }
}

fn push_domains(out: &mut String, key: &str, domains: &[&str]) {
    if domains.is_empty() {
        return;
    }
    out.push_str(",\"");
    out.push_str(key);
    out.push_str("\":[");
    for (i, d) in domains.iter().enumerate() {
        if i > 0 {
            out.push(',');
        }
        out.push('"');
        let trimmed = d.trim().trim_start_matches('.');
        if !trimmed.starts_with('*') {
            out.push('*');
        }
        push_json_escaped(out, trimmed);
        out.push('"');
    }
    out.push(']');
}

fn push_json_escaped(out: &mut String, s: &str) {
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => {
                const HEX: &[u8; 16] = b"0123456789abcdef";
                let n = c as u8;
                out.push_str("\\u00");
                out.push(HEX[(n >> 4) as usize] as char);
                out.push(HEX[(n & 0xf) as usize] as char);
            }
            c => out.push(c),
        }
    }
}

fn build_generic_css(selectors: &[&str]) -> String {
    if selectors.is_empty() {
        return String::from("/* blowtorch cosmetic filters */\n");
    }
    let bytes = selectors.iter().map(|s| s.len() + 2).sum::<usize>() + 64;
    let mut css = String::with_capacity(bytes);
    css.push_str("/* blowtorch cosmetic filters */\n");
    for chunk in selectors.chunks(50) {
        for (i, sel) in chunk.iter().enumerate() {
            if i > 0 {
                css.push_str(",\n");
            }
            css.push_str(sel);
        }
        css.push_str(" { display: none !important; }\n");
    }
    css
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value;

    #[test]
    fn compiles_basic_block() {
        let (json, stats) = ContentRuleCompiler::default().compile(
            "||ads.example.com^$third-party\n! comment\nexample.com##.ad\n",
        );
        assert!(stats.network_rules >= 1);
        assert!(stats.cosmetic_rules >= 1);
        let v: Value = serde_json::from_str(&json).unwrap();
        assert!(v.as_array().unwrap().len() >= 2);
        assert_eq!(v[0]["action"]["type"], "block");
        assert_eq!(v[1]["action"]["type"], "css-display-none");
        assert_eq!(v[1]["trigger"]["if-domain"][0], "*example.com");
    }

    #[test]
    fn simple_rule_matches_general_parser() {
        let line = "||ads.example.com^$third-party,script";
        let parsed = parse_line(line).unwrap();
        let (json, css, stats) = ContentRuleCompiler::default().compile_pair(line);
        assert_eq!(stats.network_rules, 1);
        assert!(css.contains("blowtorch cosmetic"));
        let v: Value = serde_json::from_str(&json).unwrap();
        assert_eq!(v[0]["trigger"]["url-filter"], parsed.url_pattern);
        assert_eq!(v[0]["trigger"]["load-type"][0], "third-party");
        assert_eq!(v[0]["trigger"]["resource-type"][0], "script");
        assert_eq!(v[0]["action"]["type"], "block");
    }

    #[test]
    fn allow_and_generic_css() {
        let (json, css, stats) = ContentRuleCompiler::default().compile_pair(
            "@@||cdn.jsdelivr.net^$script\n##.adsbygoogle\n##.adsbygoogle\nexample.com##.promo\n",
        );
        assert_eq!(stats.network_rules, 1);
        assert_eq!(stats.cosmetic_rules, 3);
        let v: Value = serde_json::from_str(&json).unwrap();
        assert_eq!(v[0]["action"]["type"], "ignore-previous-rules");
        assert_eq!(v[0]["trigger"]["resource-type"][0], "script");
        assert!(css.contains(".adsbygoogle"));
        // Duplicate generic selector is emitted once.
        assert_eq!(css.matches(".adsbygoogle").count(), 1);
        assert!(!css.contains(".promo"));
    }

    #[test]
    fn wildcard_rule_round_trips() {
        let line = "||adservice.google.*/";
        let parsed = parse_line(line).unwrap();
        let (json, _, _) = ContentRuleCompiler::default().compile_pair(line);
        let v: Value = serde_json::from_str(&json).unwrap();
        assert_eq!(v[0]["trigger"]["url-filter"], parsed.url_pattern);
    }

    #[test]
    fn escapes_selector_quotes() {
        let (json, css, _) = ContentRuleCompiler::default()
            .compile_pair("##[id^=\"google_ads_\"]\n");
        let v: Value = serde_json::from_str(&json).unwrap();
        assert_eq!(v[0]["action"]["selector"], "[id^=\"google_ads_\"]");
        assert!(css.contains("[id^=\"google_ads_\"]"));
    }

    #[test]
    fn respects_budget() {
        let mut text = String::new();
        for i in 0..10 {
            text.push_str(&format!("||ads{i}.example.com^\n"));
        }
        text.push_str("##.slot\n");
        let (_, _, stats) = ContentRuleCompiler::new(3).compile_pair(&text);
        assert_eq!(stats.network_rules, 3);
        assert_eq!(stats.cosmetic_rules, 0);
        assert!(stats.truncated);
    }

    #[test]
    fn compiles_thousands_of_rules() {
        let mut text = String::with_capacity(8_000 * 48);
        for i in 0..8_000 {
            text.push_str("||ads");
            text.push_str(&i.to_string());
            text.push_str(".example.com^$third-party,script\n");
        }
        for i in 0..2_000 {
            text.push_str("##.ad-slot-");
            text.push_str(&i.to_string());
            text.push('\n');
        }
        let start = std::time::Instant::now();
        let (json, css, stats) = ContentRuleCompiler::new(50_000).compile_pair(&text);
        let elapsed = start.elapsed();
        assert_eq!(stats.network_rules, 8_000);
        assert!(json.starts_with('['));
        assert!(json.ends_with(']'));
        assert!(css.contains(".ad-slot-0"));
        assert!(css.contains(".ad-slot-1999"));
        // Debug builds are looser; this still catches a quadratic regression.
        assert!(
            elapsed.as_millis() < 3_000,
            "compile took {elapsed:?} for 10k lines"
        );
        let v: Value = serde_json::from_str(&json).expect("json");
        assert_eq!(v.as_array().unwrap().len(), 10_000);
    }

    #[test]
    fn exceptions_are_emitted_after_blocks() {
        let (json, _, stats) = ContentRuleCompiler::default().compile_pair(
            "@@||cdn.example.com^$script\n||cdn.example.com^\n",
        );
        assert_eq!(stats.network_rules, 2);
        let v: Value = serde_json::from_str(&json).unwrap();
        assert_eq!(v[0]["action"]["type"], "block");
        assert_eq!(v[1]["action"]["type"], "ignore-previous-rules");
        let filter = v[0]["trigger"]["url-filter"].as_str().unwrap();
        assert!(filter.ends_with("([^a-zA-Z0-9_.%-].*)?$"), "{filter}");
    }

    #[test]
    fn important_blocks_follow_exceptions() {
        let (json, _, _) = ContentRuleCompiler::default().compile_pair(
            "||ads.example.com^$important\n@@||ads.example.com^$script\n",
        );
        let v: Value = serde_json::from_str(&json).unwrap();
        assert_eq!(v[0]["action"]["type"], "ignore-previous-rules");
        assert_eq!(v[1]["action"]["type"], "block");
    }

    #[test]
    fn generichide_is_not_a_network_whitelist() {
        let (_, _, stats) =
            ContentRuleCompiler::default().compile_pair("@@||google.com^$generichide\n");
        assert_eq!(stats.network_rules, 0);

        let (json, _, stats) = ContentRuleCompiler::default()
            .compile_pair("||cdn.example.com^$script,generichide\n");
        assert_eq!(stats.network_rules, 1);
        let v: Value = serde_json::from_str(&json).unwrap();
        assert_eq!(v[0]["action"]["type"], "block");
        assert_eq!(v[0]["trigger"]["resource-type"][0], "script");
    }

    #[test]
    fn negated_script_does_not_match_every_type() {
        let (json, _, stats) =
            ContentRuleCompiler::default().compile_pair("||cdn.example.com^$~script\n");
        assert_eq!(stats.network_rules, 1);
        let v: Value = serde_json::from_str(&json).unwrap();
        let types = v[0]["trigger"]["resource-type"].as_array().unwrap();
        assert_eq!(types.len(), 8);
        assert!(types.iter().all(|t| t != "script"));
    }

    #[test]
    fn hide_exception_leaves_the_global_stylesheet() {
        let (json, css, stats) = ContentRuleCompiler::default()
            .compile_pair("##.adsbygoogle\nexample.com#@#.adsbygoogle\n");
        assert!(!css.contains(".adsbygoogle"), "{css}");
        assert_eq!(stats.cosmetic_rules, 1);
        let v: Value = serde_json::from_str(&json).unwrap();
        assert_eq!(v[0]["action"]["type"], "css-display-none");
        assert_eq!(v[0]["trigger"]["unless-domain"][0], "*example.com");
    }

    #[test]
    fn negated_cosmetic_domain_is_not_global_css() {
        let (json, css, _) =
            ContentRuleCompiler::default().compile_pair("~github.com##.header\n");
        assert!(!css.contains(".header"), "{css}");
        let v: Value = serde_json::from_str(&json).unwrap();
        assert_eq!(v[0]["trigger"]["unless-domain"][0], "*github.com");
        assert!(v[0]["trigger"].get("if-domain").is_none());
    }

    #[test]
    fn procedural_selector_does_not_drop_its_neighbors() {
        let (json, css, stats) = ContentRuleCompiler::default().compile_pair(
            "##.keep-me\n##div:style(color: red)\n##.also-keep\n",
        );
        assert!(css.contains(".keep-me"), "{css}");
        assert!(css.contains(".also-keep"), "{css}");
        assert!(!css.contains(":style"), "{css}");
        assert_eq!(stats.cosmetic_rules, 2);
        let v: Value = serde_json::from_str(&json).unwrap();
        assert_eq!(v.as_array().unwrap().len(), 2);
    }

    #[test]
    fn unsafe_regex_and_unknown_options_are_skipped() {
        let (_, _, stats) = ContentRuleCompiler::default().compile_pair(
            "/foo|bar/\n||ads.example.com^\n||doubleclick.net^$denyallow=google.com\n",
        );
        assert_eq!(stats.network_rules, 1);
    }

    #[test]
    fn fast_compile_drops_cosmetics_and_regex_rules() {
        let compiled = compile_fast(
            "||ads.example.com^$third-party,script\n##.adsbygoogle\n/banner\\d+/\n||tracker.example.net^\n",
        );
        assert_eq!(compiled.block_rules, 2);
        assert_eq!(compiled.exception_rules, 0);
        assert!(!compiled.json.contains("css-display-none"));
        assert!(!compiled.json.contains("banner"));
        let v: Value = serde_json::from_str(&compiled.json).unwrap();
        assert_eq!(v.as_array().unwrap().len(), 2);
        assert_eq!(v[0]["action"]["type"], "block");
        assert_eq!(v[0]["trigger"]["resource-type"][0], "script");
    }

    #[test]
    fn fast_compile_keeps_covering_exceptions_after_blocks() {
        let compiled = compile_fast(
            "@@||pagead.doubleclick.net^$script\n||doubleclick.net^\n@@||unrelated.example^\n||ads.example.com^$script\n",
        );
        assert_eq!(compiled.block_rules, 2);
        assert_eq!(compiled.exception_rules, 1);
        let v: Value = serde_json::from_str(&compiled.json).unwrap();
        assert_eq!(v[0]["action"]["type"], "block");
        assert_eq!(v[1]["action"]["type"], "block");
        assert_eq!(v[2]["action"]["type"], "ignore-previous-rules");
        let allow = v[2]["trigger"]["url-filter"].as_str().unwrap();
        assert!(allow.contains("pagead"), "{allow}");
    }

    #[test]
    fn fast_compile_prefers_script_rules_when_over_budget() {
        let mut text = String::new();
        for i in 0..6 {
            text.push_str(&format!("||image{i}.example.net^$image\n"));
        }
        text.push_str("||heavy.example.net^$script,third-party\n");
        let compiled = ContentRuleCompiler::new(3).compile_fast(&text);
        assert_eq!(compiled.block_rules, 3);
        assert!(compiled.truncated);
        let v: Value = serde_json::from_str(&compiled.json).unwrap();
        let filters: Vec<&str> = v
            .as_array()
            .unwrap()
            .iter()
            .map(|rule| rule["trigger"]["url-filter"].as_str().unwrap())
            .collect();
        assert!(
            filters.iter().any(|filter| filter.contains("heavy")),
            "{filters:?}"
        );
    }

    #[test]
    fn fast_compile_keeps_host_blocks_ahead_of_popups() {
        let mut text = String::new();
        for i in 0..4 {
            text.push_str(&format!("||pop{i}.example.net^$popup\n"));
        }
        text.push_str("||ads.example.net^\n");
        let compiled = ContentRuleCompiler::new(1).compile_fast(&text);
        assert_eq!(compiled.block_rules, 1);
        let v: Value = serde_json::from_str(&compiled.json).unwrap();
        let filter = v[0]["trigger"]["url-filter"].as_str().unwrap();
        assert!(filter.contains("ads\\.example\\.net"), "{filter}");
        assert!(!filter.contains("pop0"), "{filter}");
    }

    #[test]
    fn fast_compile_keeps_major_ad_hosts_when_the_budget_is_full() {
        let mut text = String::new();
        for i in 0..6 {
            text.push_str(&format!("||filler{i}.example.net^\n"));
        }
        text.push_str("||ad.doubleclick.net^\n||pagead2.googlesyndication.com^\n");
        let compiled = ContentRuleCompiler::new(2).compile_fast(&text);
        assert_eq!(compiled.block_rules, 2);
        assert!(compiled.json.contains("doubleclick"));
        assert!(compiled.json.contains("googlesyndication"));
        assert!(!compiled.json.contains("filler0"));
    }

    #[test]
    fn fast_compile_prefers_images_over_popups() {
        let mut text = String::new();
        for i in 0..4 {
            text.push_str(&format!("||pop{i}.example.net^$popup\n"));
        }
        text.push_str("||banner.example.net^$image\n");
        let compiled = ContentRuleCompiler::new(1).compile_fast(&text);
        assert_eq!(compiled.block_rules, 1);
        assert!(compiled.json.contains("banner"), "{}", compiled.json);
        assert!(!compiled.json.contains("pop0"), "{}", compiled.json);
    }

    #[test]
    fn host_blocks_skip_media_segments() {
        let (json, _, _) = ContentRuleCompiler::default().compile_pair(
            "||ads.example.com^\n@@||cdn.example.com^\n||clip.example.com^$media\n",
        );
        let v: Value = serde_json::from_str(&json).unwrap();
        let rules = v.as_array().unwrap();
        let block = rules
            .iter()
            .find(|rule| {
                rule["trigger"]["url-filter"]
                    .as_str()
                    .unwrap()
                    .contains("ads")
            })
            .unwrap();
        let names: Vec<&str> = block["trigger"]["resource-type"]
            .as_array()
            .unwrap()
            .iter()
            .map(|kind| kind.as_str().unwrap())
            .collect();
        assert!(names.contains(&"script"), "{names:?}");
        assert!(names.contains(&"image"), "{names:?}");
        assert!(!names.contains(&"media"), "{names:?}");
        let allow = rules
            .iter()
            .find(|rule| {
                rule["action"]["type"] == "ignore-previous-rules"
                    && rule["trigger"]["url-filter"]
                        .as_str()
                        .unwrap()
                        .contains("cdn")
            })
            .unwrap();
        assert!(allow["trigger"].get("resource-type").is_none());
        let media = rules
            .iter()
            .find(|rule| {
                rule["trigger"]["url-filter"]
                    .as_str()
                    .unwrap()
                    .contains("clip")
            })
            .unwrap();
        assert_eq!(media["trigger"]["resource-type"][0], "media");
    }

    #[test]
    fn fast_compile_prefers_image_ads_over_media_segments() {
        let compiled = ContentRuleCompiler::new(1).compile_fast(
            "||clip.example.net^$media\n||pixel.example.net^$image\n",
        );
        assert_eq!(compiled.block_rules, 1);
        assert!(compiled.json.contains("pixel"), "{}", compiled.json);
        assert!(!compiled.json.contains("clip"), "{}", compiled.json);
    }

    #[test]
    fn fast_compile_keeps_total_rules_under_the_ceiling() {
        let mut text = String::new();
        for i in 0..6 {
            text.push_str(&format!("||ads{i}.example.net^\n"));
            text.push_str(&format!("@@||safe{i}.ads{i}.example.net^\n"));
        }
        let compiled = ContentRuleCompiler::with_limits(10, 4).compile_fast(&text);
        assert!(compiled.block_rules + compiled.exception_rules <= 4);
        let v: Value = serde_json::from_str(&compiled.json).unwrap();
        assert!(v.as_array().unwrap().len() <= 4);
        assert!(compiled.truncated);
    }
}
