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
            usage: "bt ignite <url> [--private] [--no-block] [--timeout 30s]",
            flags: [
                CommandFlag("--private", "use a non-persistent data store"),
                CommandFlag("--no-block", "disable the content-rule blocklist for this page"),
            ],
            example: "bt ignite https://example.com --json"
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
            usage: "bt read <id|url> [--max N] [--cursor bN] [--refresh]",
            flags: [
                CommandFlag("--max", value: "N", "blocks per response (default read_max_blocks)"),
                CommandFlag("--cursor", value: "bN", "resume after this block id"),
                CommandFlag("--refresh", "ignore an ember cache entry and fetch the page again"),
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
            usage: "bt click <id> <bN>",
            example: "bt click 4f2a b12"
        ),
        CommandSpec(
            name: "fill",
            summary: "Type into a text field addressed by block id",
            usage: "bt fill <id> <bN> <text...>",
            example: "bt fill 4f2a b3 jane@example.com"
        ),
        CommandSpec(
            name: "press",
            summary: "Press a key, optionally on a block",
            usage: "bt press <id> <key> [--on bN]",
            flags: [CommandFlag("--on", value: "bN", "focus this block before pressing")],
            example: "bt press 4f2a Enter"
        ),
        CommandSpec(
            name: "select",
            summary: "Choose an option in a select addressed by block id",
            usage: "bt select <id> <bN> <option>",
            example: "bt select 4f2a b6 Blue"
        ),
        CommandSpec(
            name: "upload",
            summary: "Attach local files to a file input addressed by block id",
            usage: "bt upload <id> <bN> <path>...",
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
            summary: "Report or set the idle window and memory floor",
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
            name: "up",
            summary: "Start the daemon if it is not already running",
            usage: "bt up",
            example: "bt up"
        ),
        CommandSpec(
            name: "down",
            summary: "Stop the daemon and quench its sessions",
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

    public static func spec(for name: String) -> CommandSpec? {
        verbs.first { $0.name == name }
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
