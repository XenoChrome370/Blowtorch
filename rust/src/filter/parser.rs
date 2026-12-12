//! Lightweight Adblock Plus / uBlock Origin filter-line parser.
//!
//! Supports the subset that maps cleanly onto WebKit content blockers:
//! - Network block / allow (`||example.com^`, `@@||…`)
//! - Domain options (`$domain=a.com|~b.com`)
//! - Resource type options (`$script`, `$image`, `$stylesheet`, …)
//! - Third-party / first-party (`$third-party`, `$first-party`)
//! - Element hiding (`example.com##.ad`, `##.ad`) and exceptions (`#@#`)
//!
//! Unsupported advanced uBlock features (scriptlets, `:style()`, procedural
//! cosmetic filters, raw regexes WebKit cannot compile, unknown options) are
//! skipped rather than failing the whole list.
//!
//! Hot path is allocation-light: domain anchors and options borrow the source
//! line. Only the translated `url-filter` regex is owned, because it is not a
//! substring of the input.

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FilterKind {
    /// Block matching network requests.
    NetworkBlock,
    /// Allow / exception (`@@` prefix).
    NetworkAllow,
    /// Cosmetic element hiding (`##`).
    ElementHide,
    /// Cosmetic exception (`#@#`) — do not hide `selector` on these domains.
    ElementHideException,
}

#[derive(Debug, Clone)]
pub struct ParsedFilter<'a> {
    pub kind: FilterKind,
    /// Host for `||host^…` rules; empty for generic patterns.
    pub domain_anchor: Option<&'a str>,
    /// URL-filter pattern suitable for WebKit `url-filter` (after conversion).
    pub url_pattern: String,
    /// Domains the rule applies to (`domain=` option or cosmetic left-hand side).
    pub if_domain: Vec<&'a str>,
    /// Domains the rule must NOT apply to (`~domain`).
    pub unless_domain: Vec<&'a str>,
    /// WebKit resource-type strings. Empty = all types.
    pub resource_types: Vec<&'static str>,
    /// `Some(true)` = third-party only; `Some(false)` = first-party only.
    pub load_type_third_party: Option<bool>,
    /// CSS selector for element-hiding rules.
    pub selector: Option<&'a str>,
    pub is_regex: bool,
    /// `$important` — emitted after ordinary exceptions so they cannot clear it.
    pub important: bool,
    /// `$match-case` — WebKit `url-filter-is-case-sensitive`.
    pub match_case: bool,
}

/// A cosmetic `##` / `#@#` rule borrowed from the source line, or a construct we drop.
pub enum LineClass<'a> {
    Network,
    Cosmetic {
        domains: &'a str,
        selector: &'a str,
    },
    /// `#@#` exception. `domains` is empty when the exception is global.
    CosmeticException {
        domains: &'a str,
        selector: &'a str,
    },
    Unsupported,
}

enum HashSep {
    Hide,
    Exception,
    Procedural,
}

/// WebKit `resource-type` values we can name. Order is stable for tests.
pub(crate) const WEBKIT_RESOURCE_TYPES: [&str; 9] = [
    "document",
    "image",
    "style-sheet",
    "script",
    "font",
    "raw",
    "svg-document",
    "media",
    "popup",
];

/// Trailing ABP `^`: end of the URL, or one separator and then anything.
/// WebKit rejects `|`, so this is not `[^...].*|$`.
pub(crate) const TRAILING_SEPARATOR: &str = "([^a-zA-Z0-9_.%-].*)?$";

pub(crate) enum TypeKey {
    WebKit(&'static str),
    /// Recognized ABP type with no equivalent WebKit type we can name safely.
    Unmapped,
}

pub(crate) fn type_key(abp: &str) -> Option<TypeKey> {
    Some(match abp {
        "script" => TypeKey::WebKit("script"),
        "image" => TypeKey::WebKit("image"),
        "stylesheet" => TypeKey::WebKit("style-sheet"),
        "font" => TypeKey::WebKit("font"),
        "media" => TypeKey::WebKit("media"),
        "raw" | "xmlhttprequest" | "xhr" | "fetch" => TypeKey::WebKit("raw"),
        "document" => TypeKey::WebKit("document"),
        "popup" => TypeKey::WebKit("popup"),
        "svgdocument" => TypeKey::WebKit("svg-document"),
        "subdocument" | "object" | "websocket" | "other" | "ping" => TypeKey::Unmapped,
        _ => return None,
    })
}

/// `Some(empty)` means every type. `None` means the type set cannot be expressed.
pub(crate) fn resolve_resource_types(
    positive: &[&'static str],
    negated: &[&'static str],
    saw_unmapped: bool,
) -> Option<Vec<&'static str>> {
    if saw_unmapped && positive.is_empty() {
        return None;
    }
    if !positive.is_empty() {
        return Some(dedupe_types(positive));
    }
    if negated.is_empty() {
        return Some(Vec::new());
    }
    let resolved: Vec<&'static str> = WEBKIT_RESOURCE_TYPES
        .into_iter()
        .filter(|t| !negated.iter().any(|n| n == t))
        .collect();
    if resolved.is_empty() {
        None
    } else {
        Some(resolved)
    }
}

fn dedupe_types(types: &[&'static str]) -> Vec<&'static str> {
    let mut out: Vec<&'static str> = Vec::with_capacity(types.len());
    for t in types {
        if !out.contains(t) {
            out.push(*t);
        }
    }
    out
}

/// Classify a trimmed filter line. Network rules are the common case and return
/// after a single scan for `#`.
#[inline]
pub fn classify_line(line: &str) -> LineClass<'_> {
    let bytes = line.as_bytes();
    if !bytes.contains(&b'#') {
        return LineClass::Network;
    }
    let Some((idx, sep)) = find_hash_separator(bytes) else {
        return LineClass::Network;
    };
    if matches!(sep, HashSep::Procedural) {
        return LineClass::Unsupported;
    }
    let selector_at = match sep {
        HashSep::Hide => idx + 2,
        HashSep::Exception => idx + 3,
        HashSep::Procedural => return LineClass::Unsupported,
    };
    if selector_at > line.len() {
        return LineClass::Unsupported;
    }
    let selector = &line[selector_at..];
    if selector.is_empty() || selector.as_bytes()[0] == b'+' || selector_is_procedural(selector) {
        return LineClass::Unsupported;
    }
    let domains = &line[..idx];
    match sep {
        HashSep::Hide => LineClass::Cosmetic { domains, selector },
        HashSep::Exception => LineClass::CosmeticException { domains, selector },
        HashSep::Procedural => LineClass::Unsupported,
    }
}

/// Parse a single filter list line. Returns `None` for comments, empties, and
/// unsupported constructs.
pub fn parse_line(raw: &str) -> Option<ParsedFilter<'_>> {
    let line = raw.trim();
    if line.is_empty() {
        return None;
    }
    let first = line.as_bytes()[0];
    if first == b'!' || first == b'[' {
        return None;
    }

    match classify_line(line) {
        LineClass::Cosmetic { domains, selector } => {
            return Some(cosmetic_filter(FilterKind::ElementHide, domains, selector));
        }
        LineClass::CosmeticException { domains, selector } => {
            return Some(cosmetic_filter(
                FilterKind::ElementHideException,
                domains,
                selector,
            ));
        }
        LineClass::Unsupported => return None,
        LineClass::Network => {}
    }

    let (kind, body) = if let Some(rest) = line.strip_prefix("@@") {
        (FilterKind::NetworkAllow, rest)
    } else {
        (FilterKind::NetworkBlock, line)
    };

    let (pattern_part, options_part) = split_options(body);
    if pattern_part.is_empty() {
        return None;
    }

    let mut filter = ParsedFilter {
        kind,
        domain_anchor: None,
        url_pattern: String::new(),
        if_domain: Vec::new(),
        unless_domain: Vec::new(),
        resource_types: Vec::new(),
        load_type_third_party: None,
        selector: None,
        is_regex: false,
        important: false,
        match_case: false,
    };

    if is_raw_regex(pattern_part) {
        let inner = &pattern_part[1..pattern_part.len() - 1];
        if inner.is_empty() || regex_rejected(inner) {
            return None;
        }
        filter.is_regex = true;
        filter.url_pattern = inner.to_string();
    } else {
        filter.domain_anchor = domain_anchor(pattern_part);
        filter.url_pattern = abp_to_webkit_regex(pattern_part);
    }

    if filter.url_pattern.is_empty() {
        return None;
    }

    if let Some(opts) = options_part {
        apply_options(&mut filter, opts)?;
    }

    Some(filter)
}

fn cosmetic_filter<'a>(
    kind: FilterKind,
    domains_raw: &'a str,
    selector: &'a str,
) -> ParsedFilter<'a> {
    let mut if_domain = Vec::new();
    let mut unless_domain = Vec::new();
    if !domains_raw.is_empty() {
        for d in domains_raw.split(',') {
            let d = d.trim();
            if d.is_empty() {
                continue;
            }
            if let Some(stripped) = d.strip_prefix('~') {
                unless_domain.push(stripped);
            } else {
                if_domain.push(d);
            }
        }
    }

    ParsedFilter {
        kind,
        domain_anchor: None,
        url_pattern: ".*".to_string(),
        if_domain,
        unless_domain,
        resource_types: Vec::new(),
        load_type_third_party: None,
        selector: Some(selector),
        is_regex: true,
        important: false,
        match_case: false,
    }
}

fn is_known_option(key: &str) -> bool {
    matches!(
        key,
        "domain"
            | "from"
            | "third-party"
            | "3p"
            | "first-party"
            | "1p"
            | "important"
            | "match-case"
            | "elemhide"
            | "generichide"
            | "genericblock"
            | "badfilter"
            | "inline-script"
            | "inline-font"
    ) || type_key(key).is_some()
}

/// Options follow the last `$` that is not escaped, and never a `$` inside `/…/`.
fn split_options(body: &str) -> (&str, Option<&str>) {
    let bytes = body.as_bytes();
    let start = if bytes.first() == Some(&b'/') {
        match closing_regex_slash(bytes) {
            Some(end) => end + 1,
            None => 0,
        }
    } else {
        0
    };
    let Some(idx) = last_unescaped_dollar(bytes, start) else {
        return (body, None);
    };
    let options = &body[idx + 1..];
    if options.is_empty() {
        (body, None)
    } else {
        (&body[..idx], Some(options))
    }
}

fn closing_regex_slash(bytes: &[u8]) -> Option<usize> {
    let mut i = 1;
    while i < bytes.len() {
        if bytes[i] == b'\\' {
            i += 2;
            continue;
        }
        if bytes[i] == b'/' {
            return Some(i);
        }
        i += 1;
    }
    None
}

fn last_unescaped_dollar(bytes: &[u8], start: usize) -> Option<usize> {
    let mut i = start;
    let mut last = None;
    while i < bytes.len() {
        if bytes[i] == b'\\' {
            i += 2;
            continue;
        }
        if bytes[i] == b'$' {
            last = Some(i);
        }
        i += 1;
    }
    last
}

fn is_raw_regex(pattern: &str) -> bool {
    let b = pattern.as_bytes();
    b.len() > 2 && b[0] == b'/' && b[b.len() - 1] == b'/'
}

/// WebKit's URL-filter parser rejects disjunctions, lookaround, and backreferences.
fn regex_rejected(pattern: &str) -> bool {
    if pattern.contains('|') {
        return true;
    }
    if pattern.contains("(?=")
        || pattern.contains("(?!")
        || pattern.contains("(?<=")
        || pattern.contains("(?<!")
    {
        return true;
    }
    let b = pattern.as_bytes();
    let mut i = 0;
    while i + 1 < b.len() {
        if b[i] == b'\\' && (b'1'..=b'9').contains(&b[i + 1]) {
            return true;
        }
        i += 1;
    }
    false
}

/// Returns `None` when the option list cannot be represented as a network rule.
fn apply_options<'a>(filter: &mut ParsedFilter<'a>, options: &'a str) -> Option<()> {
    let mut cosmetic_only = false;
    let mut saw_network = false;
    let mut positive: Vec<&'static str> = Vec::new();
    let mut negated: Vec<&'static str> = Vec::new();
    let mut saw_unmapped = false;

    for opt in options.split(',') {
        let opt = opt.trim();
        if opt.is_empty() {
            continue;
        }
        let (key_raw, value) = match opt.split_once('=') {
            Some((k, v)) => (k.trim(), Some(v.trim())),
            None => (opt, None),
        };
        let inverted = key_raw.as_bytes().first() == Some(&b'~');
        let key = key_raw.trim_start_matches('~');
        if !is_known_option(key) {
            return None;
        }

        match key {
            "domain" | "from" => {
                saw_network = true;
                if let Some(v) = value {
                    for d in v.split('|') {
                        let d = d.trim();
                        if d.is_empty() {
                            continue;
                        }
                        if let Some(stripped) = d.strip_prefix('~') {
                            filter.unless_domain.push(stripped);
                        } else {
                            filter.if_domain.push(d);
                        }
                    }
                }
            }
            "third-party" | "3p" => {
                saw_network = true;
                filter.load_type_third_party = Some(!inverted);
            }
            "first-party" | "1p" => {
                saw_network = true;
                filter.load_type_third_party = Some(inverted);
            }
            "important" => {
                saw_network = true;
                filter.important = true;
            }
            "match-case" => {
                saw_network = true;
                filter.match_case = true;
            }
            "elemhide" | "generichide" | "genericblock" | "badfilter" | "inline-script"
            | "inline-font" => {
                cosmetic_only = true;
            }
            _ => match type_key(key) {
                Some(TypeKey::WebKit(name)) => {
                    saw_network = true;
                    if inverted {
                        negated.push(name);
                    } else {
                        positive.push(name);
                    }
                }
                Some(TypeKey::Unmapped) => {
                    saw_unmapped = true;
                }
                None => return None,
            },
        }
    }

    filter.resource_types = resolve_resource_types(&positive, &negated, saw_unmapped)?;
    if cosmetic_only && !saw_network {
        return None;
    }
    Some(())
}

fn domain_anchor(pattern: &str) -> Option<&str> {
    let b = pattern.as_bytes();
    if b.len() < 3 || b[0] != b'|' || b[1] != b'|' {
        return None;
    }
    let mut i = 2;
    while i < b.len() && b[i] != b'/' && b[i] != b'^' {
        // An IDN label is not an ASCII anchor. Leave it unset rather than
        // cutting the host at the first non-ASCII byte.
        if !b[i].is_ascii() {
            return None;
        }
        i += 1;
    }
    if i == 2 {
        None
    } else {
        Some(&pattern[2..i])
    }
}

/// Convert an Adblock Plus hostname/path pattern into a WebKit `url-filter` regex.
///
/// WebKit content blockers reject disjunctions (`|`), so patterns must stay in a
/// restricted regex subset (no alternation / lookaround / backreferences).
pub fn abp_to_webkit_regex(pattern: &str) -> String {
    let mut out = String::with_capacity(pattern.len().saturating_mul(2).saturating_add(32));
    write_abp_regex(pattern, &mut out);
    out
}

pub(crate) fn write_abp_regex(pattern: &str, out: &mut String) {
    let bytes = pattern.as_bytes();
    let mut i = 0;

    // Leading `||` → http(s) host anchor with optional subdomain prefix.
    // Avoid `|` alternation — WebKit throws "Disjunctions are not supported yet".
    if bytes.len() >= 2 && bytes[0] == b'|' && bytes[1] == b'|' {
        out.push_str("^https?://([a-zA-Z0-9-]+\\.)*");
        i = 2;
    } else if bytes.first() == Some(&b'|') {
        out.push('^');
        i = 1;
    }

    let end_anchor =
        bytes.last() == Some(&b'|') && !(bytes.len() >= 2 && bytes[bytes.len() - 2] == b'|');
    let end = if end_anchor { bytes.len() - 1 } else { bytes.len() };
    let mut emitted_trailing_sep = false;

    while i < end {
        let b = bytes[i];
        if b == b'\\' {
            i += 1;
            if i >= end {
                break;
            }
            let ch = pattern[i..end].chars().next().unwrap_or('\u{FFFD}');
            push_regex_literal(out, ch);
            i += ch.len_utf8();
            continue;
        }
        if !b.is_ascii() {
            let ch = pattern[i..end].chars().next().unwrap_or('\u{FFFD}');
            out.push(ch);
            i += ch.len_utf8();
            continue;
        }
        match b {
            b'*' => out.push_str(".*"),
            b'^' => {
                // ABP separator: end, or one char outside `[A-Za-z0-9_%.-]`.
                // A trailing `^` has to anchor the end; dropping it prefix-matches
                // `facebook.network` for `||facebook.net^`.
                if i + 1 >= end {
                    out.push_str(TRAILING_SEPARATOR);
                    emitted_trailing_sep = true;
                } else {
                    out.push_str("[^a-zA-Z0-9_.%-]");
                }
            }
            b'.' | b'+' | b'?' | b'(' | b')' | b'[' | b']' | b'{' | b'}' | b'|' | b'$' => {
                out.push('\\');
                out.push(b as char);
            }
            _ => out.push(b as char),
        }
        i += 1;
    }

    if end_anchor && !emitted_trailing_sep {
        out.push('$');
    }
}

fn push_regex_literal(out: &mut String, ch: char) {
    match ch {
        '.' | '+' | '?' | '(' | ')' | '[' | ']' | '{' | '}' | '|' | '\\' | '*' | '^' | '$' => {
            out.push('\\');
            out.push(ch);
        }
        _ => out.push(ch),
    }
}

fn find_hash_separator(bytes: &[u8]) -> Option<(usize, HashSep)> {
    let mut i = 0;
    while i + 1 < bytes.len() {
        if bytes[i] == b'#' {
            // `##` first so `###id` is an empty-domain hide of `#id`, not a domain of `#`.
            if bytes[i + 1] == b'#' {
                return Some((i, HashSep::Hide));
            }
            if i + 2 < bytes.len()
                && bytes[i + 2] == b'#'
                && matches!(bytes[i + 1], b'@' | b'$' | b'%' | b'?')
            {
                let sep = match bytes[i + 1] {
                    b'@' => HashSep::Exception,
                    _ => HashSep::Procedural,
                };
                return Some((i, sep));
            }
        }
        i += 1;
    }
    None
}

pub(crate) fn selector_is_procedural(selector: &str) -> bool {
    selector.contains(":style(")
        || selector.contains(":remove(")
        || selector.contains(":has-text(")
        || selector.contains(":-abp-")
        || selector.contains(":xpath(")
        || selector.contains(":upward(")
        || selector.contains('{')
        || selector.contains('}')
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_domain_block() {
        let f = parse_line("||ads.example.com^$third-party").unwrap();
        assert_eq!(f.kind, FilterKind::NetworkBlock);
        assert_eq!(f.domain_anchor, Some("ads.example.com"));
        assert_eq!(f.load_type_third_party, Some(true));
        assert_eq!(
            f.url_pattern,
            "^https?://([a-zA-Z0-9-]+\\.)*ads\\.example\\.com([^a-zA-Z0-9_.%-].*)?$"
        );
    }

    #[test]
    fn parses_exception() {
        let f = parse_line("@@||cdn.example.com^$script").unwrap();
        assert_eq!(f.kind, FilterKind::NetworkAllow);
        assert!(f.resource_types.contains(&"script"));
    }

    #[test]
    fn parses_cosmetic() {
        let f = parse_line("example.com##.sponsored").unwrap();
        assert_eq!(f.kind, FilterKind::ElementHide);
        assert_eq!(f.selector, Some(".sponsored"));
        assert_eq!(f.if_domain, vec!["example.com"]);
    }

    #[test]
    fn parses_cosmetic_exception_and_negated_domain() {
        let ex = parse_line("example.com#@#.adsbygoogle").unwrap();
        assert_eq!(ex.kind, FilterKind::ElementHideException);
        assert_eq!(ex.selector, Some(".adsbygoogle"));
        assert_eq!(ex.if_domain, vec!["example.com"]);

        let neg = parse_line("~github.com##.header").unwrap();
        assert_eq!(neg.kind, FilterKind::ElementHide);
        assert!(neg.if_domain.is_empty());
        assert_eq!(neg.unless_domain, vec!["github.com"]);
    }

    #[test]
    fn skips_comments_and_scriptlets() {
        assert!(parse_line("! Title: EasyList").is_none());
        assert!(parse_line("").is_none());
        assert!(parse_line("##+js(nobab)").is_none());
        assert!(parse_line("example.com#?#.ad:has(.x)").is_none());
        assert!(parse_line("example.com#$#hide-if-contains").is_none());
        assert!(parse_line("##div:style(color: red)").is_none());
        assert!(parse_line("##div:-abp-has(> .advert)").is_none());
    }

    #[test]
    fn wildcard_host_regex() {
        assert_eq!(
            abp_to_webkit_regex("||adservice.google.*/"),
            "^https?://([a-zA-Z0-9-]+\\.)*adservice\\.google\\..*/"
        );
    }

    #[test]
    fn trailing_separator_does_not_prefix_match() {
        let pat = abp_to_webkit_regex("||facebook.net^");
        let re = regex::Regex::new(&pat).unwrap();
        assert!(re.is_match("https://facebook.net"));
        assert!(re.is_match("https://facebook.net/"));
        assert!(re.is_match("https://facebook.net/path"));
        assert!(re.is_match("https://www.facebook.net/a"));
        assert!(re.is_match("http://facebook.net:443/"));
        assert!(!re.is_match("https://facebook.network/"));
        assert!(!re.is_match("https://facebook.net.evil/"));
        assert!(!re.is_match("https://notfacebook.net/"));
    }

    #[test]
    fn escaped_star_is_literal() {
        let pat = abp_to_webkit_regex(r"||example.com/ads\*banner^");
        assert!(pat.contains(r"ads\*banner"), "{pat}");
        assert!(!pat.contains(".*banner"), "{pat}");
        let re = regex::Regex::new(&pat).unwrap();
        assert!(re.is_match("https://example.com/ads*banner"));
        assert!(!re.is_match("https://example.com/ads/anythingbanner"));
    }

    #[test]
    fn unicode_host_is_not_split_into_latin1() {
        let pat = abp_to_webkit_regex("||münchen.de^");
        assert!(pat.contains("münchen"), "{pat}");
        assert!(pat.contains(r"\.de"), "{pat}");
        assert!(!pat.contains('Ã'), "{pat}");
    }

    #[test]
    fn raw_regex_with_disjunction_is_skipped() {
        assert!(parse_line(r"/https?:\/\/([^/]+\.)?(doubleclick|googleadservices)\.com\//").is_none());
        let safe = parse_line(r"/ads\.js/").unwrap();
        assert!(safe.is_regex);
        assert_eq!(safe.url_pattern, r"ads\.js");
    }

    #[test]
    fn dollar_inside_regex_is_not_an_option() {
        let f = parse_line(r"/ads\.js$/").unwrap();
        assert!(f.is_regex);
        assert_eq!(f.url_pattern, r"ads\.js$");
        assert!(f.resource_types.is_empty());

        let with_opt = parse_line(r"/ads\.js$/$script").unwrap();
        assert_eq!(with_opt.url_pattern, r"ads\.js$");
        assert_eq!(with_opt.resource_types, vec!["script"]);
    }

    #[test]
    fn escaped_dollar_stays_in_the_pattern() {
        let f = parse_line(r"||example.com/file\$name.js").unwrap();
        let pattern = f.url_pattern;
        assert!(pattern.contains(r"file\$name"), "{pattern}");
        assert!(pattern.contains(r"name\.js"), "{pattern}");
    }

    #[test]
    fn domain_option_containing_header_is_kept() {
        let f = parse_line("||tracker.example^$domain=subheader.example.com").unwrap();
        assert_eq!(f.if_domain, vec!["subheader.example.com"]);
    }

    #[test]
    fn unknown_option_skips_the_rule() {
        assert!(parse_line("||doubleclick.net^$denyallow=google.com").is_none());
        assert!(parse_line("||doubleclick.net^$redirect=noopjs").is_none());
        assert!(parse_line("||doubleclick.net^$method=get").is_none());
    }

    #[test]
    fn cosmetic_modifiers_are_not_network_actions() {
        assert!(parse_line("@@||google.com^$generichide").is_none());
        assert!(parse_line("@@||example.com^$elemhide").is_none());
        assert!(parse_line("||innocent.example^$badfilter").is_none());
        assert!(parse_line("||example.com^$inline-script").is_none());
        let mixed = parse_line("||cdn.example.com^$script,generichide").unwrap();
        assert_eq!(mixed.resource_types, vec!["script"]);
        assert_eq!(mixed.kind, FilterKind::NetworkBlock);
    }

    #[test]
    fn negated_types_expand_and_popup_is_popup() {
        let f = parse_line("||cdn.example.com^$~script").unwrap();
        assert!(!f.resource_types.contains(&"script"));
        assert_eq!(f.resource_types.len(), WEBKIT_RESOURCE_TYPES.len() - 1);
        assert!(f.resource_types.contains(&"image"));
        assert!(f.resource_types.contains(&"popup"));

        let popup = parse_line("||ads.example.com^$popup").unwrap();
        assert_eq!(popup.resource_types, vec!["popup"]);

        assert!(parse_line("||ads.example.com^$subdocument").is_none());
        assert!(parse_line("||ads.example.com^$object").is_none());
        assert!(parse_line("||ads.example.com^$websocket").is_none());
        let mixed = parse_line("||ads.example.com^$script,subdocument").unwrap();
        assert_eq!(mixed.resource_types, vec!["script"]);
    }

    #[test]
    fn important_and_match_case_flags() {
        let f = parse_line("||ads.example.com^$important,match-case").unwrap();
        assert!(f.important);
        assert!(f.match_case);
    }
}
