import Foundation

public struct CommandFlag: Equatable, Sendable {
    public let flag: String
    public let value: String?
    public let summary: String

    public init(_ flag: String, value: String? = nil, _ summary: String) {
        self.flag = flag
        self.value = value
        self.summary = summary
    }

    public var invocation: String {
        if let value { return "\(flag) <\(value)>" }
        return flag
    }
}

public struct CommandSpec: Equatable, Sendable, Identifiable {
    public let name: String
    public let summary: String
    public let usage: String
    public let flags: [CommandFlag]
    public let example: String
    public let exitCodes: String

    public var id: String { name }

    public init(
        name: String,
        summary: String,
        usage: String,
        flags: [CommandFlag] = [],
        example: String,
        exitCodes: String = "0 ok, 1 usage, 2 page failure, 3 not found, 4 ceiling, 5 policy, 6 daemon, 7 signal, 8 internal"
    ) {
        self.name = name
        self.summary = summary
        self.usage = usage
        self.flags = flags
        self.example = example
        self.exitCodes = exitCodes
    }
}

/// One command table feeds help, completions, and the parser. Docs cannot
/// drift from the binary because there is no second list.
public enum CommandTable {
    public static let globalFlags: [CommandFlag] = [
        CommandFlag("--json", "machine output even on a TTY"),
        CommandFlag("--format", value: "shape", "json, ndjson, markdown, text, outline, human"),
        CommandFlag("--quiet", "suppress progress and warnings"),
        CommandFlag("--no-color", "disable color (implied when not a TTY)"),
        CommandFlag("--timeout", value: "8s", "bound the whole command; timeout exits 2"),
        CommandFlag("--yes", "allow destructive verbs when stdin is not a TTY"),
        CommandFlag("--dry", "preview a destructive verb without applying it"),
    ]

    public static let verbs: [CommandSpec] = [
        CommandSpec(
            name: "ignite",
            summary: "Open a URL in a new off-screen session",
            usage: "bt ignite <url> [--nozzle <name>] [--blue] [--private] [--rss 64mb] [--cpu 10%] [--wall 8s] [--block p] [--mock p=file] [--timeout 30s]",
            flags: [
                CommandFlag("--nozzle", value: "name", "identity to burn through (default, none, or a nozzle)"),
                CommandFlag("--blue", "in-memory-only blue flame; nothing is persisted"),
                CommandFlag("--private", "use a non-persistent data store"),
                CommandFlag("--no-block", "disable the content-rule blocklist for this page"),
                CommandFlag("--rss", value: "64mb", "per-session RSS ceiling (temper)"),
                CommandFlag("--cpu", value: "10%", "per-session CPU ceiling (temper)"),
                CommandFlag("--wall", value: "8s", "per-session wall-clock ceiling (temper)"),
                CommandFlag("--block", value: "pattern", "block matching sub-resource requests (repeatable)"),
                CommandFlag("--mock", value: "pattern=path", "answer the main document from a local file"),
                CommandFlag("--header", value: "K: V", "extra header for daemon-side fetches (repeatable)"),
                CommandFlag("--ignore-robots", "skip robots.txt for a page you own"),
                CommandFlag("--allow-download", value: "ext", "permit this download extension (repeatable)"),
            ],
            example: "bt ignite https://example.com --nozzle research --rss 64mb --json"
        ),
        CommandSpec(
            name: "snuff",
            summary: "Tear down a session and report the memory it freed",
            usage: "bt snuff <id> | bt snuff --all [--yes] [--dry]",
            flags: [
                CommandFlag("--all", "snuff every session"),
                CommandFlag("--yes", "confirm a destructive snuff --all"),
                CommandFlag("--dry", "report what would be snuffed"),
            ],
            example: "bt snuff 4f2a"
        ),
        CommandSpec(
            name: "ps",
            summary: "List live sessions, age, last action, and RSS",
            usage: "bt ps",
            example: "bt ps --json"
        ),
        CommandSpec(
            name: "read",
            summary: "Read a page as markdown/text with stable block ids",
            usage: "bt read <id|url> [--max N] [--cursor bN] [--refresh] [--nozzle name]",
            flags: [
                CommandFlag("--max", value: "N", "blocks per response (default read_max_blocks)"),
                CommandFlag("--cursor", value: "bN", "resume after this block id"),
                CommandFlag("--refresh", "ignore an ember cache entry and fetch the page again"),
                CommandFlag("--nozzle", value: "name", "identity used when read opens a URL"),
                CommandFlag("--grep", value: "text", "keep only blocks containing text"),
            ],
            example: "bt read 4f2a --format markdown"
        ),
        CommandSpec(
            name: "outline",
            summary: "Print headings and interactive elements, one per line",
            usage: "bt outline <id> [--max N] [--cursor bN]",
            flags: [
                CommandFlag("--max", value: "N", "rows per response"),
                CommandFlag("--cursor", value: "bN", "resume after this block id"),
            ],
            example: "bt outline 4f2a"
        ),
        CommandSpec(
            name: "find",
            summary: "Find block ids matching text (literal by default)",
            usage: "bt find <id> <text> [--regex] [--max N] [--cursor bN]",
            flags: [
                CommandFlag("--regex", "treat the query as a case-insensitive regular expression"),
                CommandFlag("--max", value: "N", "matches per response"),
                CommandFlag("--cursor", value: "bN", "resume after this block id"),
            ],
            example: "bt find 4f2a refund"
        ),
        CommandSpec(
            name: "click",
            summary: "Click an element addressed by block id",
            usage: "bt click <id> <bN> [--approval id] [--require-approval] [--reason text]",
            flags: [
                CommandFlag("--approval", value: "id", "consume a human-approved action by id"),
                CommandFlag("--require-approval", "request approval before clicking"),
                CommandFlag("--reason", value: "text", "why this action needs approval"),
            ],
            example: "bt click 4f2a b12"
        ),
        CommandSpec(
            name: "locate",
            summary: "Resolve a semantic target (role + accessible name) to a block id",
            usage: "bt locate <id> --role button [--name \"Sign in\"] [--text t] [--href part] [--fuzzy] [--max N] [--nth N] [--memory]",
            flags: [
                CommandFlag("--role", value: "role", "accessibility or native role, e.g. button, link, textbox"),
                CommandFlag("--name", value: "text", "accessible name (exact by default)"),
                CommandFlag("--text", value: "text", "visible text to match"),
                CommandFlag("--href", value: "part", "link destination substring"),
                CommandFlag("--fuzzy", "allow explicit fuzzy matching; results are labelled"),
                CommandFlag("--max", value: "N", "candidates to return (default 20)"),
                CommandFlag("--nth", value: "N", "explicitly choose a zero-based candidate"),
                CommandFlag("--memory", "consult local site memory when no live match exists"),
            ],
            example: "bt locate 4f2a --role button --name \"Sign in\""
        ),
        CommandSpec(
            name: "act",
            summary: "Act on a semantic target without discovering a block id first",
            usage: "bt act <id> --role button --name \"Sign in\" --action click [--value v] [--key k] [--file p] [--fuzzy] [--nth N] [--memory] [--learn]",
            flags: [
                CommandFlag("--role", value: "role", "accessibility or native role"),
                CommandFlag("--name", value: "text", "accessible name (exact by default)"),
                CommandFlag("--text", value: "text", "visible text to match"),
                CommandFlag("--href", value: "part", "link destination substring"),
                CommandFlag("--action", value: "verb", "click (default), fill, select, press, or upload"),
                CommandFlag("--value", value: "text", "text for fill or option for select"),
                CommandFlag("--key", value: "key", "key for act --action press"),
                CommandFlag("--file", value: "path", "file for act --action upload (repeatable)"),
                CommandFlag("--fuzzy", "allow explicit fuzzy matching"),
                CommandFlag("--max", value: "N", "candidates considered before deciding ambiguity"),
                CommandFlag("--nth", value: "N", "explicitly choose a zero-based candidate"),
                CommandFlag("--memory", "consult local site memory after live validation"),
                CommandFlag("--learn", "remember the successful target when site memory is enabled"),
                CommandFlag("--approval", value: "id", "consume a human-approved action by id"),
                CommandFlag("--require-approval", "pause and create an approval before acting"),
                CommandFlag("--reason", value: "text", "why this action needs approval"),
            ],
            example: "bt act 4f2a --role button --name \"Sign in\" --action click"
        ),
        CommandSpec(
            name: "forms",
            summary: "Show form boundaries, fields, validation, and missing required values",
            usage: "bt forms <id> [--form <key|id|name>]",
            flags: [CommandFlag("--form", value: "key", "only this form")],
            example: "bt forms 4f2a"
        ),
        CommandSpec(
            name: "monitor",
            summary: "Wait for one bounded page condition; poll locally and return meaningful changes",
            usage: "bt monitor <id> (--until-text t | --until-gone t | --until-changed bN | --until-url u | --until-title t | --until-any-change) [--poll 500ms] [--max-polls N] [--timeout 30s]",
            flags: [
                CommandFlag("--until-text", value: "text", "stop when the text appears"),
                CommandFlag("--until-gone", value: "text", "stop when the text disappears"),
                CommandFlag("--until-changed", value: "bN", "stop when this block's text or state changes"),
                CommandFlag("--until-url", value: "url", "stop when the document URL equals this value"),
                CommandFlag("--until-title", value: "text", "stop when the title contains this text"),
                CommandFlag("--until-any-change", "stop on any beam content change"),
                CommandFlag("--poll", value: "500ms", "local DOM poll interval (100ms minimum)"),
                CommandFlag("--max-polls", value: "N", "hard cap on observations"),
            ],
            example: "bt monitor 4f2a --until-text \"Order confirmed\" --timeout 60s"
        ),
        CommandSpec(
            name: "collect",
            summary: "Research explicit URLs with controlled concurrency, provenance, and dedupe",
            usage: "bt collect <url>... [--from <file>] [--concurrency N] [--max-blocks N] [--max-chars N] [--keep] [--nozzle name] [--ignore-robots]",
            flags: [
                CommandFlag("--from", value: "file", "read one URL per line from a file"),
                CommandFlag("--concurrency", value: "N", "parallel pages (1-8, capped by max_concurrency)"),
                CommandFlag("--max-blocks", value: "N", "blocks retained per page (default 500)"),
                CommandFlag("--max-chars", value: "N", "text retained per page (default 200000)"),
                CommandFlag("--keep", "leave each session running instead of snuffing it"),
                CommandFlag("--nozzle", value: "name", "identity used for every page"),
                CommandFlag("--ignore-robots", "skip robots.txt for pages you own"),
            ],
            example: "bt collect https://a.example https://b.example --concurrency 2"
        ),
        CommandSpec(
            name: "diagnose",
            summary: "Explain a page with URL, status, DOM readiness, console, and resource timing",
            usage: "bt diagnose <id>",
            example: "bt diagnose 4f2a"
        ),
        CommandSpec(
            name: "approvals",
            summary: "List, inspect, approve, reject, or drop human approval requests",
            usage: "bt approvals list [--all] [--status pending] | show <id> | approve <id> [--note t] | reject <id> [--note t] | drop <id> --yes",
            flags: [
                CommandFlag("--all", "include expired records"),
                CommandFlag("--status", value: "state", "pending, approved, rejected, or consumed"),
                CommandFlag("--note", value: "text", "note recorded with the decision"),
                CommandFlag("--yes", "confirm dropping a record"),
            ],
            example: "bt approvals approve 5f3c9a2e7b1d4c60"
        ),
        CommandSpec(
            name: "memory",
            summary: "Inspect, learn, or delete optional local site memory",
            usage: "bt memory list | show <host> | learn <id> | forget <host> [--key k] | forget --all [--yes] | stats",
            flags: [
                CommandFlag("--domain", value: "host", "host for show or forget"),
                CommandFlag("--key", value: "key", "forget one remembered entry"),
                CommandFlag("--all", "forget every domain"),
                CommandFlag("--yes", "confirm forgetting every domain"),
                CommandFlag("--dry", "preview a forget"),
            ],
            example: "bt memory list"
        ),
        CommandSpec(
            name: "fill",
            summary: "Type into a text field addressed by block id (use bt find to locate one)",
            usage: "bt fill <id> <bN> <text...> [--approval id] [--require-approval]",
            flags: [
                CommandFlag("--approval", value: "id", "consume a human-approved action by id"),
                CommandFlag("--require-approval", "request approval before filling"),
                CommandFlag("--reason", value: "text", "why this action needs approval"),
            ],
            example: "bt fill 4f2a b3 jane@example.com"
        ),
        CommandSpec(
            name: "press",
            summary: "Press a key, optionally on a block",
            usage: "bt press <id> <key> [--on bN] [--approval id]",
            flags: [
                CommandFlag("--on", value: "bN", "focus this block before pressing"),
                CommandFlag("--approval", value: "id", "consume a human-approved action by id"),
                CommandFlag("--require-approval", "request approval before pressing"),
                CommandFlag("--reason", value: "text", "why this action needs approval"),
            ],
            example: "bt press 4f2a Enter"
        ),
        CommandSpec(
            name: "select",
            summary: "Choose an option in a select addressed by block id",
            usage: "bt select <id> <bN> <option> [--approval id]",
            flags: [
                CommandFlag("--approval", value: "id", "consume a human-approved action by id"),
                CommandFlag("--require-approval", "request approval before selecting"),
                CommandFlag("--reason", value: "text", "why this action needs approval"),
            ],
            example: "bt select 4f2a b6 Blue"
        ),
        CommandSpec(
            name: "upload",
            summary: "Attach local files to a file input addressed by block id",
            usage: "bt upload <id> <bN> <path>... [--approval id] [--require-approval]",
            flags: [
                CommandFlag("--approval", value: "id", "consume a human-approved action by id"),
                CommandFlag("--require-approval", "request approval before uploading"),
                CommandFlag("--reason", value: "text", "why this action needs approval"),
            ],
            example: "bt upload 4f2a b7 ./resume.pdf"
        ),
        CommandSpec(
            name: "wait-for",
            summary: "Poll a page until text appears",
            usage: "bt wait-for <id> <text> [--timeout 10s]",
            example: "bt wait-for 4f2a Results"
        ),
        CommandSpec(
            name: "back",
            summary: "Navigate an existing session back",
            usage: "bt back <id>",
            example: "bt back 4f2a"
        ),
        CommandSpec(
            name: "forward",
            summary: "Navigate an existing session forward",
            usage: "bt forward <id>",
            example: "bt forward 4f2a"
        ),
        CommandSpec(
            name: "reload",
            summary: "Reload an existing session",
            usage: "bt reload <id>",
            example: "bt reload 4f2a"
        ),
        CommandSpec(
            name: "goto",
            summary: "Navigate an existing session to a URL",
            usage: "bt goto <id> <url>",
            example: "bt goto 4f2a https://example.com"
        ),
        CommandSpec(
            name: "look",
            summary: "Capture a screenshot to a file and print its path",
            usage: "bt look <id> [--full]",
            flags: [CommandFlag("--full", "capture the document width, not just the viewport")],
            example: "bt look 4f2a"
        ),
        CommandSpec(
            name: "damper",
            summary: "Report or set the idle window and RSS ceiling",
            usage: "bt damper [--set <duration>]",
            flags: [CommandFlag("--set", value: "duration", "set damper_seconds, e.g. 15m")],
            example: "bt damper --set 15m"
        ),
        CommandSpec(
            name: "ember",
            summary: "List or drop the warm page cache",
            usage: "bt ember list | drop <url> | drop --all",
            flags: [CommandFlag("--all", "drop every ember entry")],
            example: "bt ember list"
        ),
        CommandSpec(
            name: "preheat",
            summary: "Resolve DNS for a URL the next navigation will use",
            usage: "bt preheat <url>",
            example: "bt preheat https://example.com"
        ),
        CommandSpec(
            name: "spark",
            summary: "Run one JavaScript expression in a live page",
            usage: "bt spark <id> <expression...> [--allow-net] [--timeout 250ms]",
            flags: [
                CommandFlag("--allow-net", "let the expression make network requests (default denies)"),
            ],
            example: "bt spark 4f2a \"document.title\""
        ),
        CommandSpec(
            name: "solder",
            summary: "Weld a live page into a self-contained offline bundle",
            usage: "bt solder <id> [--to <dir>]",
            flags: [
                CommandFlag("--to", value: "dir", "bundle directory (default under ~/.blowtorch/bundles)"),
            ],
            example: "bt solder 4f2a --to ./bundle"
        ),
        CommandSpec(
            name: "fume",
            summary: "Clear cookies, storage, cache, and ember for a nozzle or profile",
            usage: "bt fume [<nozzle>] [--profile] [--dry] [--yes] [--cookies|--storage|--cache|--ember]",
            flags: [
                CommandFlag("--profile", "clear every nozzle, not just one"),
                CommandFlag("--cookies", "clear cookies only"),
                CommandFlag("--storage", "clear local/session storage only"),
                CommandFlag("--cache", "clear disk and memory cache only"),
                CommandFlag("--ember", "clear ember entries only"),
            ],
            example: "bt fume --dry"
        ),
        CommandSpec(
            name: "nozzle",
            summary: "List, create, inspect, or remove identities",
            usage: "bt nozzle list | create <name> [flags] | info <name> | rm <name> [--yes]",
            flags: [
                CommandFlag("--blue", "create an in-memory-only blue-flame identity"),
                CommandFlag("--user-agent", value: "UA", "custom user-agent for the nozzle"),
                CommandFlag("--proxy", value: "URL", "proxy for daemon-side fetches"),
                CommandFlag("--header", value: "K: V", "hint header used by daemon-side fetches"),
            ],
            example: "bt nozzle create research --user-agent 'ExampleBot/1.0'"
        ),
        CommandSpec(
            name: "export-nozzle",
            summary: "Write a signed archive of a nozzle's identity",
            usage: "bt export-nozzle <name> --to <path>",
            flags: [CommandFlag("--to", value: "path", "archive destination")],
            example: "bt export-nozzle research --to research.btnozzle"
        ),
        CommandSpec(
            name: "import-nozzle",
            summary: "Verify and install a signed nozzle archive",
            usage: "bt import-nozzle <path> [--as <name>]",
            flags: [CommandFlag("--as", value: "name", "install under a different nozzle name")],
            example: "bt import-nozzle research.btnozzle --as research"
        ),
        CommandSpec(
            name: "cookies",
            summary: "List and repair a session's cookie jar",
            usage: "bt cookies <id> list | get <name> | set <name> <value> [flags] | delete <name>",
            flags: [
                CommandFlag("--domain", value: "host", "domain for a new cookie"),
                CommandFlag("--path", value: "path", "path for a new cookie"),
                CommandFlag("--secure", "mark a new cookie secure"),
            ],
            example: "bt cookies 4f2a list"
        ),
        CommandSpec(
            name: "storage",
            summary: "List and repair local/session storage",
            usage: "bt storage <id> list | get <key> | set <key> <value> | delete <key> [--area local|session]",
            flags: [CommandFlag("--area", value: "local|session", "storage area (default local)")],
            example: "bt storage 4f2a list"
        ),
        CommandSpec(
            name: "headers",
            summary: "Print the current document's request and response headers",
            usage: "bt headers <id> [--reveal]",
            flags: [CommandFlag("--reveal", "show Authorization and Cookie headers (needs a TTY or --yes)")],
            example: "bt headers 4f2a"
        ),
        CommandSpec(
            name: "flicker",
            summary: "Show only the blocks that changed since a previous read",
            usage: "bt flicker <id> [--since <hash>]",
            flags: [CommandFlag("--since", value: "hash", "compare against the page version with this content hash")],
            example: "bt flicker 4f2a"
        ),
        CommandSpec(
            name: "ash",
            summary: "Tail, summarize, or replay the audit trail",
            usage: "bt ash tail [--lines N] [--follow] [--session id] | bt ash stats [--session id] | bt ash replay <session> [--dry] [--nozzle name]",
            flags: [
                CommandFlag("--lines", value: "N", "events to print (default 50)"),
                CommandFlag("--follow", "keep printing new events"),
                CommandFlag("--session", value: "id", "filter to one session"),
                CommandFlag("--nozzle", value: "name", "nozzle a replay burns through"),
            ],
            example: "bt ash replay 4f2a --nozzle replay"
        ),
        CommandSpec(
            name: "quench",
            summary: "Freeze a session to disk, list quenches, or drop one",
            usage: "bt quench <id> [--as name] [--keep] | bt quench list | bt quench drop <name> [--yes]",
            flags: [
                CommandFlag("--as", value: "name", "name the quench (default: the session id)"),
                CommandFlag("--keep", "leave the source session running"),
                CommandFlag("--drop", "drop a stored quench by name"),
            ],
            example: "bt quench 4f2a --as checkout"
        ),
        CommandSpec(
            name: "thaw",
            summary: "Restore a quenched session",
            usage: "bt thaw <name> [--nozzle name]",
            flags: [CommandFlag("--nozzle", value: "name", "identity to thaw through (default: the snapshot's)")],
            example: "bt thaw checkout"
        ),
        CommandSpec(
            name: "gauge",
            summary: "Print the thermal state: sessions, queue, RSS, ember",
            usage: "bt gauge",
            example: "bt gauge --json"
        ),
        CommandSpec(
            name: "fetch",
            summary: "Download a URL to a named path and record its SHA-256",
            usage: "bt fetch <url> --to <path> [--force] [--nozzle name]",
            flags: [
                CommandFlag("--to", value: "path", "destination file"),
                CommandFlag("--force", "overwrite an existing file"),
                CommandFlag("--nozzle", value: "name", "identity whose cookies and user-agent are used"),
            ],
            example: "bt fetch https://example.com/data.csv --to ./data.csv"
        ),
        CommandSpec(
            name: "flame",
            summary: "Print phase timings for the last navigation",
            usage: "bt flame <id> [--recheck]",
            flags: [CommandFlag("--recheck", "re-probe DNS/connect/TLS/TTFB now")],
            example: "bt flame 4f2a --recheck"
        ),
        CommandSpec(
            name: "watch",
            summary: "Open a read-only terminal view, or with --until-* wait for one condition",
            usage: "bt watch <id> [--interval 2s] [--until-text t | --until-gone t | --until-changed bN | --until-url u | --until-title t | --until-any-change] [--poll 500ms]",
            flags: [
                CommandFlag("--interval", value: "2s", "viewer refresh interval"),
                CommandFlag("--until-text", value: "text", "wait until text appears"),
                CommandFlag("--until-gone", value: "text", "wait until text disappears"),
                CommandFlag("--until-changed", value: "bN", "wait until this block changes"),
                CommandFlag("--until-url", value: "url", "wait until the URL equals this value"),
                CommandFlag("--until-title", value: "text", "wait until the title contains this text"),
                CommandFlag("--until-any-change", "wait for any beam change"),
                CommandFlag("--poll", value: "500ms", "condition poll interval"),
                CommandFlag("--max-polls", value: "N", "hard cap on condition polls"),
            ],
            example: "bt watch 4f2a --until-text \"Order confirmed\""
        ),
        CommandSpec(
            name: "run",
            summary: "Run a .btl batch script, printing NDJSON per line",
            usage: "bt run <script.btl> [--dry]",
            flags: [],
            example: "bt run search.btl | jq ."
        ),
        CommandSpec(
            name: "mcp",
            summary: "Serve Model Context Protocol over stdio",
            usage: "bt mcp",
            example: "bt mcp"
        ),
        CommandSpec(
            name: "up",
            summary: "Start the daemon if it is not already running",
            usage: "bt up",
            example: "bt up"
        ),
        CommandSpec(
            name: "down",
            summary: "Stop the daemon and tear down its sessions",
            usage: "bt down",
            example: "bt down"
        ),
        CommandSpec(
            name: "restart",
            summary: "Stop the daemon if needed, then start it again",
            usage: "bt restart",
            example: "bt restart"
        ),
        CommandSpec(
            name: "ping",
            summary: "Check that the daemon answers and report its pid",
            usage: "bt ping",
            example: "bt ping --json"
        ),
        CommandSpec(
            name: "logs",
            summary: "Print the daemon log, optionally following it",
            usage: "bt logs [--lines 50] [--follow]",
            flags: [
                CommandFlag("--lines", value: "N", "number of lines to print (default 50)"),
                CommandFlag("--follow", "keep printing new lines"),
            ],
            example: "bt logs --follow"
        ),
        CommandSpec(
            name: "assay",
            summary: "One-screen health report; exits non-zero on a failed check",
            usage: "bt assay",
            example: "bt assay --json"
        ),
        CommandSpec(
            name: "tune",
            summary: "Read or write ~/.blowtorch/config.json",
            usage: "bt tune get <key> | set <key> <value> | list | reset",
            example: "bt tune set damper_seconds 900"
        ),
        CommandSpec(
            name: "calibrate",
            summary: "Measure the constraint table and print pass/fail",
            usage: "bt calibrate",
            example: "bt calibrate --json"
        ),
        CommandSpec(
            name: "completions",
            summary: "Print a shell completion script",
            usage: "bt completions bash|zsh|fish",
            example: "bt completions zsh > ~/.zfunc/_bt"
        ),
        CommandSpec(
            name: "help",
            summary: "Print help for every verb or one verb; works offline",
            usage: "bt help [verb]",
            example: "bt help ignite"
        ),
    ]

    public static var names: [String] { verbs.map(\.name) }

    /// Accepted alternate spellings. `eval` is the roadmap milestone name for
    /// Spark; both resolve to one spec.
    public static let aliases: [String: String] = ["eval": "spark"]

    public static func canonical(_ name: String) -> String {
        aliases[name] ?? name
    }

    public static func spec(for name: String) -> CommandSpec? {
        let canonicalName = canonical(name)
        return verbs.first { $0.name == canonicalName }
    }

    public static let allFlagNames: Set<String> = {
        var names = Set(globalFlags.map(\.flag))
        for verb in verbs {
            for flag in verb.flags { names.insert(flag.flag) }
        }
        names.insert("--help")
        names.insert("--version")
        return names
    }()

    public static let valueFlags: Set<String> = {
        var names = Set(globalFlags.compactMap { $0.value == nil ? nil : $0.flag })
        for verb in verbs {
            for flag in verb.flags where flag.value != nil {
                names.insert(flag.flag)
            }
        }
        return names
    }()
}

public enum Help {
    public static func overview() -> String {
        var lines: [String] = [
            "bt — headless WebKit control for agents",
            "usage: bt <verb> [arguments] [flags]",
            "",
            "verbs:",
        ]
        let width = CommandTable.verbs.map(\.name.count).max() ?? 12
        for verb in CommandTable.verbs {
            let padded = verb.name.padding(toLength: width, withPad: " ", startingAt: 0)
            lines.append("  \(padded)  \(verb.summary)")
        }
        lines.append("")
        lines.append("global flags:")
        for flag in CommandTable.globalFlags {
            lines.append("  \(flag.invocation.padding(toLength: 22, withPad: " ", startingAt: 0)) \(flag.summary)")
        }
        lines.append("")
        lines.append("exit codes: \(CommandTable.verbs.first?.exitCodes ?? "")")
        lines.append("")
        lines.append("examples:")
        lines.append("  bt ignite https://example.com --json")
        lines.append("  bt ps")
        lines.append("  bt snuff 4f2a")
        return lines.joined(separator: "\n")
    }

    public static func text(for verb: String?) -> String {
        guard let verb else { return overview() }
        guard let spec = CommandTable.spec(for: verb) else {
            return "unknown verb '\(verb)'\n\n" + overview()
        }
        var lines: [String] = [
            "bt \(spec.name) — \(spec.summary)",
            "usage: \(spec.usage)",
            "",
        ]
        if !spec.flags.isEmpty {
            lines.append("flags:")
            for flag in spec.flags {
                lines.append("  \(flag.invocation.padding(toLength: 22, withPad: " ", startingAt: 0)) \(flag.summary)")
            }
            lines.append("")
        }
        lines.append("global flags:")
        for flag in CommandTable.globalFlags {
            lines.append("  \(flag.invocation.padding(toLength: 22, withPad: " ", startingAt: 0)) \(flag.summary)")
        }
        lines.append("")
        lines.append("example:")
        lines.append("  \(spec.example)")
        lines.append("")
        lines.append("exit codes: \(spec.exitCodes)")
        return lines.joined(separator: "\n")
    }
}
