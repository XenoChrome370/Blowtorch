import Foundation

public enum ConfigError: Error, Equatable, Sendable {
    case unknownKey(String)
    case invalidValue(String, String)
}

extension ConfigError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .unknownKey(let key): return "unknown config key '\(key)'"
        case .invalidValue(let key, let reason): return "invalid value for '\(key)': \(reason)"
        }
    }
}

/// `~/.blowtorch/config.json`. The daemon reads it once, then reloads when the
/// file's modification time changes.
public struct TorchConfig: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    public var defaultFormat: String
    public var defaultNozzle: String
    public var damperSeconds: Double
    public var rssCeilingBytes: Int
    public var blockAds: Bool
    public var preheat: Bool
    public var emberMaxBytes: Int
    public var emberMaxCount: Int
    public var readMaxBlocks: Int
    public var temperRssBytes: Int
    public var temperCpuPercent: Double
    public var temperWallSeconds: Double
    public var maxConcurrency: Int
    public var hostRateMs: Double
    public var respectRobots: Bool
    public var downloadAllow: [String]
    /// Verbs that always need a human approval before they run.
    public var approvalActions: [String]
    /// Best-effort substrings matched against a target's accessible name.
    public var approvalKeywords: [String]
    /// How long a pending approval remains valid.
    public var approvalTTLSeconds: Double
    /// Optional, local-only site knowledge. Off by default.
    public var memoryEnabled: Bool
    public var memoryMaxEntries: Int
    public var memoryTTLSeconds: Double
    public var memoryMaxBytes: Int
    /// Capture console errors/warnings for `bt diagnose`. Set false to remove
    /// the small per-document instrumentation hook entirely.
    public var diagnosticsHook: Bool
    public var verbs: [String: JSONObject]

    public enum CodingKeys: String, CodingKey {
        case version
        case defaultFormat = "default_format"
        case defaultNozzle = "default_nozzle"
        case damperSeconds = "damper_seconds"
        case rssCeilingBytes = "rss_ceiling_bytes"
        case blockAds = "block_ads"
        case preheat
        case emberMaxBytes = "ember_max_bytes"
        case emberMaxCount = "ember_max_count"
        case readMaxBlocks = "read_max_blocks"
        case temperRssBytes = "temper_rss_bytes"
        case temperCpuPercent = "temper_cpu_percent"
        case temperWallSeconds = "temper_wall_seconds"
        case maxConcurrency = "max_concurrency"
        case hostRateMs = "host_rate_ms"
        case respectRobots = "respect_robots"
        case downloadAllow = "download_allow"
        case approvalActions = "approval_actions"
        case approvalKeywords = "approval_keywords"
        case approvalTTLSeconds = "approval_ttl_seconds"
        case memoryEnabled = "memory_enabled"
        case memoryMaxEntries = "memory_max_entries"
        case memoryTTLSeconds = "memory_ttl_seconds"
        case memoryMaxBytes = "memory_max_bytes"
        case diagnosticsHook = "diagnostics_hook"
        case verbs
    }

    public init(
        version: Int = TorchConfig.currentVersion,
        defaultFormat: String = "json",
        defaultNozzle: String = "default",
        damperSeconds: Double = 600,
        rssCeilingBytes: Int = 20 * 1024 * 1024,
        blockAds: Bool = true,
        preheat: Bool = true,
        emberMaxBytes: Int = 32 * 1024 * 1024,
        emberMaxCount: Int = 128,
        readMaxBlocks: Int = 80,
        temperRssBytes: Int = 256 * 1024 * 1024,
        temperCpuPercent: Double = 100,
        temperWallSeconds: Double = 30,
        maxConcurrency: Int = 4,
        hostRateMs: Double = 250,
        respectRobots: Bool = true,
        downloadAllow: [String] = [],
        approvalActions: [String] = [],
        approvalKeywords: [String] = [],
        approvalTTLSeconds: Double = 120,
        memoryEnabled: Bool = false,
        memoryMaxEntries: Int = 256,
        memoryTTLSeconds: Double = 30 * 24 * 60 * 60,
        memoryMaxBytes: Int = 4 * 1024 * 1024,
        diagnosticsHook: Bool = true,
        verbs: [String: JSONObject] = [:]
    ) {
        self.version = version
        self.defaultFormat = defaultFormat
        self.defaultNozzle = defaultNozzle
        self.damperSeconds = damperSeconds
        self.rssCeilingBytes = rssCeilingBytes
        self.blockAds = blockAds
        self.preheat = preheat
        self.emberMaxBytes = emberMaxBytes
        self.emberMaxCount = emberMaxCount
        self.readMaxBlocks = readMaxBlocks
        self.temperRssBytes = temperRssBytes
        self.temperCpuPercent = temperCpuPercent
        self.temperWallSeconds = temperWallSeconds
        self.maxConcurrency = maxConcurrency
        self.hostRateMs = hostRateMs
        self.respectRobots = respectRobots
        self.downloadAllow = downloadAllow
        self.approvalActions = approvalActions
        self.approvalKeywords = approvalKeywords
        self.approvalTTLSeconds = approvalTTLSeconds
        self.memoryEnabled = memoryEnabled
        self.memoryMaxEntries = memoryMaxEntries
        self.memoryTTLSeconds = memoryTTLSeconds
        self.memoryMaxBytes = memoryMaxBytes
        self.diagnosticsHook = diagnosticsHook
        self.verbs = verbs
    }

    public init(from decoder: Decoder) throws {
        let defaults = TorchConfig()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? defaults.version
        defaultFormat = try container.decodeIfPresent(String.self, forKey: .defaultFormat) ?? defaults.defaultFormat
        defaultNozzle = try container.decodeIfPresent(String.self, forKey: .defaultNozzle) ?? defaults.defaultNozzle
        damperSeconds = try container.decodeIfPresent(Double.self, forKey: .damperSeconds) ?? defaults.damperSeconds
        rssCeilingBytes = try container.decodeIfPresent(Int.self, forKey: .rssCeilingBytes) ?? defaults.rssCeilingBytes
        blockAds = try container.decodeIfPresent(Bool.self, forKey: .blockAds) ?? defaults.blockAds
        preheat = try container.decodeIfPresent(Bool.self, forKey: .preheat) ?? defaults.preheat
        emberMaxBytes = try container.decodeIfPresent(Int.self, forKey: .emberMaxBytes) ?? defaults.emberMaxBytes
        emberMaxCount = try container.decodeIfPresent(Int.self, forKey: .emberMaxCount) ?? defaults.emberMaxCount
        readMaxBlocks = try container.decodeIfPresent(Int.self, forKey: .readMaxBlocks) ?? defaults.readMaxBlocks
        temperRssBytes = try container.decodeIfPresent(Int.self, forKey: .temperRssBytes) ?? defaults.temperRssBytes
        temperCpuPercent = try container.decodeIfPresent(Double.self, forKey: .temperCpuPercent) ?? defaults.temperCpuPercent
        temperWallSeconds = try container.decodeIfPresent(Double.self, forKey: .temperWallSeconds) ?? defaults.temperWallSeconds
        maxConcurrency = try container.decodeIfPresent(Int.self, forKey: .maxConcurrency) ?? defaults.maxConcurrency
        hostRateMs = try container.decodeIfPresent(Double.self, forKey: .hostRateMs) ?? defaults.hostRateMs
        respectRobots = try container.decodeIfPresent(Bool.self, forKey: .respectRobots) ?? defaults.respectRobots
        downloadAllow = try container.decodeIfPresent([String].self, forKey: .downloadAllow) ?? defaults.downloadAllow
        approvalActions = try container.decodeIfPresent([String].self, forKey: .approvalActions) ?? defaults.approvalActions
        approvalKeywords = try container.decodeIfPresent([String].self, forKey: .approvalKeywords) ?? defaults.approvalKeywords
        approvalTTLSeconds = try container.decodeIfPresent(Double.self, forKey: .approvalTTLSeconds) ?? defaults.approvalTTLSeconds
        memoryEnabled = try container.decodeIfPresent(Bool.self, forKey: .memoryEnabled) ?? defaults.memoryEnabled
        memoryMaxEntries = try container.decodeIfPresent(Int.self, forKey: .memoryMaxEntries) ?? defaults.memoryMaxEntries
        memoryTTLSeconds = try container.decodeIfPresent(Double.self, forKey: .memoryTTLSeconds) ?? defaults.memoryTTLSeconds
        memoryMaxBytes = try container.decodeIfPresent(Int.self, forKey: .memoryMaxBytes) ?? defaults.memoryMaxBytes
        diagnosticsHook = try container.decodeIfPresent(Bool.self, forKey: .diagnosticsHook) ?? defaults.diagnosticsHook
        verbs = try container.decodeIfPresent([String: JSONObject].self, forKey: .verbs) ?? defaults.verbs
    }

    public static let allowedFormats: Set<String> = [
        "json", "ndjson", "markdown", "text", "outline", "human",
    ]

    public var jsonObject: JSONObject {
        [
            "version": .int(version),
            "default_format": .string(defaultFormat),
            "default_nozzle": .string(defaultNozzle),
            "damper_seconds": .double(damperSeconds),
            "rss_ceiling_bytes": .int(rssCeilingBytes),
            "block_ads": .bool(blockAds),
            "preheat": .bool(preheat),
            "ember_max_bytes": .int(emberMaxBytes),
            "ember_max_count": .int(emberMaxCount),
            "read_max_blocks": .int(readMaxBlocks),
            "temper_rss_bytes": .int(temperRssBytes),
            "temper_cpu_percent": .double(temperCpuPercent),
            "temper_wall_seconds": .double(temperWallSeconds),
            "max_concurrency": .int(maxConcurrency),
            "host_rate_ms": .double(hostRateMs),
            "respect_robots": .bool(respectRobots),
            "download_allow": .array(downloadAllow.map(JSONValue.string)),
            "approval_actions": .array(approvalActions.map(JSONValue.string)),
            "approval_keywords": .array(approvalKeywords.map(JSONValue.string)),
            "approval_ttl_seconds": .double(approvalTTLSeconds),
            "memory_enabled": .bool(memoryEnabled),
            "memory_max_entries": .int(memoryMaxEntries),
            "memory_ttl_seconds": .double(memoryTTLSeconds),
            "memory_max_bytes": .int(memoryMaxBytes),
            "diagnostics_hook": .bool(diagnosticsHook),
            "verbs": .object(verbs.mapValues(JSONValue.object)),
        ]
    }

    public func value(for key: String) throws -> JSONValue {
        switch key {
        case "version": return .int(version)
        case "default_format": return .string(defaultFormat)
        case "default_nozzle": return .string(defaultNozzle)
        case "damper_seconds": return .double(damperSeconds)
        case "rss_ceiling_bytes": return .int(rssCeilingBytes)
        case "block_ads": return .bool(blockAds)
        case "preheat": return .bool(preheat)
        case "ember_max_bytes": return .int(emberMaxBytes)
        case "ember_max_count": return .int(emberMaxCount)
        case "read_max_blocks": return .int(readMaxBlocks)
        case "temper_rss_bytes": return .int(temperRssBytes)
        case "temper_cpu_percent": return .double(temperCpuPercent)
        case "temper_wall_seconds": return .double(temperWallSeconds)
        case "max_concurrency": return .int(maxConcurrency)
        case "host_rate_ms": return .double(hostRateMs)
        case "respect_robots": return .bool(respectRobots)
        case "download_allow": return .array(downloadAllow.map(JSONValue.string))
        case "approval_actions": return .array(approvalActions.map(JSONValue.string))
        case "approval_keywords": return .array(approvalKeywords.map(JSONValue.string))
        case "approval_ttl_seconds": return .double(approvalTTLSeconds)
        case "memory_enabled": return .bool(memoryEnabled)
        case "memory_max_entries": return .int(memoryMaxEntries)
        case "memory_ttl_seconds": return .double(memoryTTLSeconds)
        case "memory_max_bytes": return .int(memoryMaxBytes)
        case "diagnostics_hook": return .bool(diagnosticsHook)
        case "verbs": return .object(verbs.mapValues(JSONValue.object))
        default:
            guard key.hasPrefix("verbs.") else { throw ConfigError.unknownKey(key) }
            let path = key.split(separator: ".").map(String.init)
            guard path.count >= 2, let verb = path.dropFirst().first,
                  let root = verbs[verb]
            else { throw ConfigError.unknownKey(key) }
            if path.count == 2 { return .object(root) }
            guard let value = Self.lookup(root, path: Array(path.dropFirst(2))) else {
                throw ConfigError.unknownKey(key)
            }
            return value
        }
    }

    public mutating func set(_ value: JSONValue, for key: String) throws {
        switch key {
        case "version":
            throw ConfigError.invalidValue(key, "read-only")
        case "default_format":
            guard let text = value.stringValue, Self.allowedFormats.contains(text) else {
                throw ConfigError.invalidValue(key, "expected one of \(Self.allowedFormats.sorted().joined(separator: ", "))")
            }
            defaultFormat = text
        case "default_nozzle":
            guard let text = value.stringValue, !text.isEmpty else {
                throw ConfigError.invalidValue(key, "expected a non-empty string")
            }
            defaultNozzle = text
        case "damper_seconds":
            guard let number = value.doubleValue, number > 0 else {
                throw ConfigError.invalidValue(key, "expected a positive number of seconds")
            }
            damperSeconds = number
        case "rss_ceiling_bytes":
            guard let number = value.intValue, number > 0 else {
                throw ConfigError.invalidValue(key, "expected a positive byte count")
            }
            rssCeilingBytes = number
        case "block_ads":
            guard let flag = value.boolValue else {
                throw ConfigError.invalidValue(key, "expected true or false")
            }
            blockAds = flag
        case "preheat":
            guard let flag = value.boolValue else {
                throw ConfigError.invalidValue(key, "expected true or false")
            }
            preheat = flag
        case "ember_max_bytes":
            guard let number = value.intValue, number > 0 else {
                throw ConfigError.invalidValue(key, "expected a positive byte count")
            }
            emberMaxBytes = number
        case "ember_max_count":
            guard let number = value.intValue, number > 0 else {
                throw ConfigError.invalidValue(key, "expected a positive count")
            }
            emberMaxCount = number
        case "read_max_blocks":
            guard let number = value.intValue, number > 0 else {
                throw ConfigError.invalidValue(key, "expected a positive block count")
            }
            readMaxBlocks = number
        case "temper_rss_bytes":
            guard let number = value.intValue, number > 0 else {
                throw ConfigError.invalidValue(key, "expected a positive byte count")
            }
            temperRssBytes = number
        case "temper_cpu_percent":
            guard let number = value.doubleValue, number > 0 else {
                throw ConfigError.invalidValue(key, "expected a positive percentage")
            }
            temperCpuPercent = number
        case "temper_wall_seconds":
            guard let number = value.doubleValue, number > 0 else {
                throw ConfigError.invalidValue(key, "expected a positive number of seconds")
            }
            temperWallSeconds = number
        case "max_concurrency":
            guard let number = value.intValue, number > 0 else {
                throw ConfigError.invalidValue(key, "expected a positive count")
            }
            maxConcurrency = number
        case "host_rate_ms":
            guard let number = value.doubleValue, number >= 0 else {
                throw ConfigError.invalidValue(key, "expected a non-negative millisecond delay")
            }
            hostRateMs = number
        case "respect_robots":
            guard let flag = value.boolValue else {
                throw ConfigError.invalidValue(key, "expected true or false")
            }
            respectRobots = flag
        case "download_allow":
            if let list = value.arrayValue {
                downloadAllow = list.compactMap(\.stringValue)
            } else if let text = value.stringValue {
                downloadAllow = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
            } else {
                throw ConfigError.invalidValue(key, "expected an array or comma-separated list")
            }
        case "verbs":
            guard let object = value.objectValue else {
                throw ConfigError.invalidValue(key, "expected an object")
            }
            verbs = object.compactMapValues(\.objectValue)
        case "approval_actions":
            guard let list = Self.stringList(value) else {
                throw ConfigError.invalidValue(key, "expected an array or comma-separated list")
            }
            approvalActions = list.map { $0.lowercased() }
        case "approval_keywords":
            guard let list = Self.stringList(value) else {
                throw ConfigError.invalidValue(key, "expected an array or comma-separated list")
            }
            approvalKeywords = list
        case "approval_ttl_seconds":
            guard let number = value.doubleValue, number > 0 else {
                throw ConfigError.invalidValue(key, "expected a positive number of seconds")
            }
            approvalTTLSeconds = number
        case "memory_enabled":
            guard let flag = value.boolValue else {
                throw ConfigError.invalidValue(key, "expected true or false")
            }
            memoryEnabled = flag
        case "memory_max_entries":
            guard let number = value.intValue, number > 0 else {
                throw ConfigError.invalidValue(key, "expected a positive count")
            }
            memoryMaxEntries = number
        case "memory_ttl_seconds":
            guard let number = value.doubleValue, number > 0 else {
                throw ConfigError.invalidValue(key, "expected a positive number of seconds")
            }
            memoryTTLSeconds = number
        case "memory_max_bytes":
            guard let number = value.intValue, number > 0 else {
                throw ConfigError.invalidValue(key, "expected a positive byte count")
            }
            memoryMaxBytes = number
        case "diagnostics_hook":
            guard let flag = value.boolValue else {
                throw ConfigError.invalidValue(key, "expected true or false")
            }
            diagnosticsHook = flag
        default:
            guard key.hasPrefix("verbs.") else { throw ConfigError.unknownKey(key) }
            let path = key.split(separator: ".").map(String.init)
            guard path.count >= 2 else { throw ConfigError.unknownKey(key) }
            let verb = path[1]
            if path.count == 2 {
                guard let object = value.objectValue else {
                    throw ConfigError.invalidValue(key, "expected an object")
                }
                verbs[verb] = object
            } else {
                var root = verbs[verb] ?? [:]
                Self.insert(value, into: &root, path: Array(path.dropFirst(2)))
                verbs[verb] = root
            }
        }
    }

    private static func lookup(_ object: JSONObject, path: [String]) -> JSONValue? {
        guard let head = path.first else { return .object(object) }
        guard let next = object[head] else { return nil }
        if path.count == 1 { return next }
        guard let child = next.objectValue else { return nil }
        return lookup(child, path: Array(path.dropFirst()))
    }

    private static func insert(_ value: JSONValue, into object: inout JSONObject, path: [String]) {
        guard let head = path.first else { return }
        if path.count == 1 {
            object[head] = value
            return
        }
        var child = object[head]?.objectValue ?? [:]
        insert(value, into: &child, path: Array(path.dropFirst()))
        object[head] = .object(child)
    }

    private static func stringList(_ value: JSONValue) -> [String]? {
        if let list = value.arrayValue {
            return list.compactMap(\.stringValue)
        }
        if let text = value.stringValue {
            return text.split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        }
        return nil
    }
}

public enum ConfigValueParser {
    /// `tune set` accepts JSON scalars, falling back to the raw string. So
    /// `true`, `600`, and `example.com` all do the obvious thing.
    public static func parse(_ text: String) -> JSONValue {
        if let data = text.data(using: .utf8),
           let value = try? JSONDecoder().decode(JSONValue.self, from: data)
        {
            switch value {
            case .null, .array, .object:
                return .string(text)
            default:
                return value
            }
        }
        return .string(text)
    }
}
