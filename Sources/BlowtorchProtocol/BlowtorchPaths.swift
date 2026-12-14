import Foundation

/// Every file the daemon and CLI share lives under one root. `BLOWTORCH_HOME`
/// overrides it, which is what the tests and CI use.
public struct BlowtorchPaths: Equatable, Sendable {
    public static let environmentKey = "BLOWTORCH_HOME"

    public let root: URL

    public init(root: URL) {
        self.root = root.standardizedFileURL
    }

    public static func standard(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> BlowtorchPaths {
        if let override = environment[environmentKey], !override.isEmpty {
            return BlowtorchPaths(root: URL(fileURLWithPath: override, isDirectory: true))
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        return BlowtorchPaths(root: home.appendingPathComponent(".blowtorch", isDirectory: true))
    }

    public var runDirectory: URL {
        root.appendingPathComponent("run", isDirectory: true)
    }

    public var socket: URL {
        runDirectory.appendingPathComponent("torch.sock")
    }

    public var lock: URL {
        runDirectory.appendingPathComponent("torch.lock")
    }

    public var config: URL {
        root.appendingPathComponent("config.json")
    }

    public var log: URL {
        root.appendingPathComponent("blowtorchd.log")
    }

    public var cacheDirectory: URL {
        root.appendingPathComponent("cache", isDirectory: true)
    }

    public var emberDirectory: URL {
        root.appendingPathComponent("ember", isDirectory: true)
    }

    public var looksDirectory: URL {
        root.appendingPathComponent("looks", isDirectory: true)
    }

    public var nozzlesDirectory: URL {
        root.appendingPathComponent("nozzles", isDirectory: true)
    }

    public var bundlesDirectory: URL {
        root.appendingPathComponent("bundles", isDirectory: true)
    }

    public var quenchedDirectory: URL {
        root.appendingPathComponent("quenched", isDirectory: true)
    }

    /// Human-in-the-loop approval records, one JSON file per request.
    public var approvalsDirectory: URL {
        root.appendingPathComponent("approvals", isDirectory: true)
    }

    /// Optional local-only site knowledge, one JSON file per host.
    public var memoryDirectory: URL {
        root.appendingPathComponent("memory", isDirectory: true)
    }

    public var downloadsDirectory: URL {
        root.appendingPathComponent("downloads", isDirectory: true)
    }

    public var keysDirectory: URL {
        root.appendingPathComponent("keys", isDirectory: true)
    }

    /// The audit trail every spark and (from Phase 5) navigation appends to.
    public var ashLog: URL {
        root.appendingPathComponent("ash.jsonl")
    }

    public func nozzleDirectory(_ name: String) -> URL {
        nozzlesDirectory.appendingPathComponent(name, isDirectory: true)
    }

    public func createDirectories() throws {
        let manager = FileManager.default
        for directory in [
            root, runDirectory, cacheDirectory, emberDirectory, looksDirectory,
            nozzlesDirectory, bundlesDirectory, keysDirectory, quenchedDirectory,
            downloadsDirectory, approvalsDirectory, memoryDirectory,
        ] {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        }
    }
}
