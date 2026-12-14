import BlowtorchProtocol
import Darwin
import Foundation

/// Per-session resource ceilings. Empty means "unbounded"; the daemon only
/// enforces what the operator asked for, so defaults never fail a command.
public struct TemperCeilings: Equatable, Sendable {
    public var rssBytes: Int?
    public var cpuPercent: Double?
    public var wallSeconds: Double?

    public init(rssBytes: Int? = nil, cpuPercent: Double? = nil, wallSeconds: Double? = nil) {
        self.rssBytes = rssBytes
        self.cpuPercent = cpuPercent
        self.wallSeconds = wallSeconds
    }

    public var isEmpty: Bool { rssBytes == nil && cpuPercent == nil && wallSeconds == nil }

    public var jsonObject: JSONObject {
        [
            "rss_bytes": rssBytes.map(JSONValue.int) ?? .null,
            "cpu_percent": cpuPercent.map(JSONValue.double) ?? .null,
            "wall_seconds": wallSeconds.map(JSONValue.double) ?? .null,
        ]
    }

    /// Read `--rss`, `--cpu`, and `--wall` options (already normalized by the
    /// CLI to bytes, percent, and seconds).
    public static func from(options: JSONObject) -> TemperCeilings {
        TemperCeilings(
            rssBytes: options["rss_bytes"]?.intValue,
            cpuPercent: options["cpu_percent"]?.doubleValue,
            wallSeconds: options["wall_seconds"]?.doubleValue
        )
    }
}

public struct TemperBreach: Equatable, Sendable {
    public var metric: String
    public var value: Double
    public var ceiling: Double

    public init(metric: String, value: Double, ceiling: Double) {
        self.metric = metric
        self.value = value
        self.ceiling = ceiling
    }

    public var message: String {
        switch metric {
        case "rss":
            return "session RSS \(Temper.formatBytes(Int(value))) exceeds its \(Temper.formatBytes(Int(ceiling))) ceiling"
        case "cpu":
            return String(format: "session CPU %.0f%% exceeds its %.0f%% ceiling", value, ceiling)
        case "wall":
            return String(format: "command took %.1fs, over its %.1fs ceiling", value, ceiling)
        default:
            return "session exceeded its \(metric) ceiling"
        }
    }

    public var jsonObject: JSONObject {
        [
            "metric": .string(metric),
            "value": .double(value),
            "ceiling": .double(ceiling),
        ]
    }
}

public enum Temper {
    /// Check the ceilings against a measurement. Order is rss, cpu, then wall so
    /// the most concrete resource is reported first.
    public static func breach(
        _ ceilings: TemperCeilings,
        rssBytes: Int?,
        cpuPercent: Double,
        wallSeconds: Double
    ) -> TemperBreach? {
        if let rss = ceilings.rssBytes, let rssBytes, rssBytes > rss {
            return TemperBreach(metric: "rss", value: Double(rssBytes), ceiling: Double(rss))
        }
        if let cpu = ceilings.cpuPercent, cpuPercent > cpu {
            return TemperBreach(metric: "cpu", value: cpuPercent, ceiling: cpu)
        }
        if let wall = ceilings.wallSeconds, wallSeconds > wall {
            return TemperBreach(metric: "wall", value: wallSeconds, ceiling: wall)
        }
        return nil
    }

    public static func formatBytes(_ bytes: Int) -> String {
        let mb = Double(bytes) / (1024 * 1024)
        if mb >= 1 { return String(format: "%.1f MB", mb) }
        return String(format: "%.0f KB", Double(bytes) / 1024)
    }
}

/// Monotonic-ish CPU accounting for temper's best-effort CPU ceiling. WebKit
/// runs pages in child processes, so this is the daemon process's own usage.
public enum CPUTime {
    public static func seconds() -> Double {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000
        let system = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000
        return user + system
    }

    /// CPU percent consumed between two samples over `wall` seconds.
    public static func percent(since start: Double, wall: Double) -> Double {
        guard wall > 0 else { return 0 }
        return max(0, (seconds() - start) / wall * 100)
    }
}
