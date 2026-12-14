import AppKit
import BlowtorchProtocol
import CryptoKit
import Darwin
import Foundation
import WebKit

/// Optional local-only site memory. Learning is explicit; reads are validation
/// first, so a stale remembered structure is never acted on blindly.
extension Daemon {
    func memoryCommand(_ request: WireRequest) async -> JSONObject {
        let action = request.arguments.first ?? "list"
        switch action {
        case "list":
            let pruned = memory.prune()
            let domains = memory.list()
            let entries = domains.reduce(0) { $0 + $1.entries.count }
            return Wire.success([
                "domains": .array(domains.map { .object(domainSummary($0)) }),
                "domain_count": .int(domains.count),
                "entry_count": .int(entries),
                "bytes": .int(memory.totalBytes),
                "pruned": .int(pruned),
                "enabled": .bool(configStore.config.memoryEnabled),
                "path": .string(paths.memoryDirectory.path),
            ])
        case "show":
            guard let host = request.arguments.dropFirst().first ?? request.options["domain"]?.stringValue,
                  !host.isEmpty
            else {
                return Wire.failure(.badArguments, message: "memory show needs a host", hint: "bt memory list")
            }
            guard let domain = memory.load(host: host) else {
                return Wire.failure(.memoryNotFound, message: "no memory for \(host)", hint: "bt memory list")
            }
            return Wire.success([
                "domain": .object(domainSummary(domain)),
                "entries": .array(domain.entries.map { .object($0.jsonObject) }),
                "enabled": .bool(configStore.config.memoryEnabled),
            ])
        case "learn":
            guard configStore.config.memoryEnabled else {
                return Wire.failure(
                    .policyRefused,
                    message: "site memory is disabled",
                    hint: "bt tune set memory_enabled true"
                )
            }
            guard let sessionID = request.arguments.dropFirst().first ?? request.options["session"]?.stringValue else {
                return Wire.failure(.badArguments, message: "memory learn needs a session id", hint: "bt ps")
            }
            guard let session = sessions.session(id: sessionID) else {
                return Wire.failure(.notFound, message: "no session \(sessionID)", hint: "bt ps")
            }
            guard let host = session.webView.url?.host, !host.isEmpty else {
                return Wire.failure(.pageFailure, message: "the session has no host to key memory by")
            }
            let document = await session.extractBeam()
            let added = memory.learn(host: host, blocks: document.blocks, forms: document.forms)
            let domain = memory.load(host: host)
            ash.append([
                "event": .string("memory"),
                "verb": .string("learn"),
                "session": .string(session.id),
                "host": .string(host),
                "added": .int(added),
            ])
            return Wire.success([
                "session": .string(session.id),
                "host": .string(host),
                "added": .int(added),
                "entries": .int(domain?.entries.count ?? 0),
                "enabled": .bool(true),
            ])
        case "forget":
            let all = request.options["all"]?.boolValue ?? false
            let dry = request.options["dry"]?.boolValue ?? false
            if all {
                let count = memory.count
                if dry {
                    return Wire.success([
                        "applied": .bool(false),
                        "domains": .int(count),
                        "removed": .int(0),
                    ])
                }
                guard request.options["yes"]?.boolValue == true else {
                    return Wire.failure(
                        .policyRefused,
                        message: "forgetting every site memory domain needs --yes",
                        hint: "bt memory forget --all --yes"
                    )
                }
                let removed = memory.forgetAll()
                return Wire.success([
                    "applied": .bool(true),
                    "domains": .int(removed),
                    "removed": .int(removed),
                ])
            }
            guard let host = request.arguments.dropFirst().first ?? request.options["domain"]?.stringValue,
                  !host.isEmpty
            else {
                return Wire.failure(.badArguments, message: "memory forget needs a host or --all", hint: "bt memory list")
            }
            if let key = request.options["key"]?.stringValue, !key.isEmpty {
                if dry {
                    let exists = memory.load(host: host)?.entries.contains { $0.key == key } ?? false
                    return Wire.success([
                        "applied": .bool(false),
                        "host": .string(host),
                        "key": .string(key),
                        "exists": .bool(exists),
                    ])
                }
                return Wire.success([
                    "applied": .bool(true),
                    "host": .string(host),
                    "key": .string(key),
                    "removed": .bool(memory.forget(host: host, key: key)),
                ])
            }
            if dry {
                return Wire.success([
                    "applied": .bool(false),
                    "host": .string(host),
                    "exists": .bool(memory.load(host: host) != nil),
                ])
            }
            return Wire.success([
                "applied": .bool(true),
                "host": .string(host),
                "removed": .bool(memory.forget(host: host)),
            ])
        case "stats":
            let domains = memory.list()
            return Wire.success([
                "domain_count": .int(domains.count),
                "entry_count": .int(domains.reduce(0) { $0 + $1.entries.count }),
                "bytes": .int(memory.totalBytes),
                "max_entries": .int(memory.maxEntriesPerDomain),
                "max_bytes": .int(memory.maxBytes),
                "ttl_seconds": .double(memory.ttlSeconds),
                "enabled": .bool(configStore.config.memoryEnabled),
                "path": .string(paths.memoryDirectory.path),
            ])
        default:
            return Wire.failure(
                .badArguments,
                message: "unknown memory action '\(action)'",
                hint: "bt memory list|show|learn|forget|stats"
            )
        }
    }

    func domainSummary(_ domain: SiteMemoryDomain) -> JSONObject {
        [
            "host": .string(domain.host),
            "entries": .int(domain.entries.count),
            "updated_at": .double(domain.updatedAt.timeIntervalSince1970),
        ]
    }
}
