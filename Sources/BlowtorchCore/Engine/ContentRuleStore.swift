import CryptoKit
import Foundation
import WebKit

/// Reads the bundled blocklist off the main thread. A matching size and mtime
/// means WebKit already compiled this file, so the JSON is never decoded.
///
/// The list ships as raw DEFLATE (RFC 1951) so the bundle stays small. The
/// content hash is taken over the decoded bytes, so the identifier WebKit caches
/// against is identical to the uncompressed list.
private enum RuleListFile {
    struct Stamp: Codable, Sendable {
        var byteCount: Int
        var modifiedMillis: Int64
        var identifier: String
    }

    enum Source: Sendable {
        case cached(String)
        case json(String, Stamp)
        case missing
    }

    /// Bumped when untyped host blocks are scoped off media. Old stamps name
    /// a list that still matches every video segment.
    private static let defaultsKey = "app.blowtorch.contentRuleStamp.2"

    static func bundledSource() -> Source {
        guard let url = bundledURL() else { return .missing }
        if let saved = loadStamp(),
           let meta = fileMeta(url),
           meta.byteCount == saved.byteCount,
           meta.modifiedMillis == saved.modifiedMillis
        {
            return .cached(saved.identifier)
        }
        guard let read = read(url) else { return .missing }
        return .json(read.json, read.stamp)
    }

    static func readBundled() -> (json: String, stamp: Stamp)? {
        guard let url = bundledURL() else { return nil }
        return read(url)
    }

    static func saveStamp(_ stamp: Stamp) {
        guard stamp.modifiedMillis >= 0, let data = try? JSONEncoder().encode(stamp) else { return }
        UserDefaults.standard.set(data, forKey: defaultsKey)
    }

    static func identifier(for data: Data) -> String {
        let digest = SHA256.hash(data: data)
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "app.blowtorch.blocking.\(hex)"
    }

    private static func bundledURL() -> URL? {
        // SwiftPM resource bundle first, then the accessory app's Resources.
        let candidates: [URL?] = [
            Bundle.module.url(forResource: "blocker", withExtension: "deflate", subdirectory: "Blocker"),
            Bundle.module.url(forResource: "blocker", withExtension: "deflate"),
            Bundle.main.url(forResource: "blocker", withExtension: "deflate", subdirectory: "Blocker"),
            Bundle.main.url(forResource: "blocker", withExtension: "deflate"),
        ]
        return candidates.compactMap { $0 }.first
    }

    private static func loadStamp() -> Stamp? {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey) else { return nil }
        return try? JSONDecoder().decode(Stamp.self, from: data)
    }

    private static func fileMeta(_ url: URL) -> (byteCount: Int, modifiedMillis: Int64)? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize,
              let date = values.contentModificationDate
        else { return nil }
        return (size, Int64((date.timeIntervalSince1970 * 1000).rounded()))
    }

    private static func read(_ url: URL) -> (json: String, stamp: Stamp)? {
        // The build-time compiler already scopes host rules. Hash the decoded
        // bytes and decode once for WebKit; don't construct another list.
        guard let stored = try? Data(contentsOf: url, options: .mappedIfSafe), !stored.isEmpty else {
            return nil
        }
        let data: Data
        if url.pathExtension.lowercased() == "deflate" {
            // WebKit needs the JSON string; the compressed form is only for disk.
            guard let inflated = try? (stored as NSData).decompressed(using: .zlib) as Data,
                  !inflated.isEmpty else { return nil }
            data = inflated
        } else {
            data = stored
        }
        guard let json = String(data: data, encoding: .utf8) else { return nil }
        // The stamp tracks the file on disk (compressed), while the identifier
        // hashes the JSON, so an unchanged list keeps its WebKit compile cache.
        let meta = fileMeta(url)
        let stamp = Stamp(
            byteCount: meta?.byteCount ?? stored.count,
            modifiedMillis: meta?.modifiedMillis ?? -1,
            identifier: identifier(for: data)
        )
        return (json, stamp)
    }
}

/// Installs a precompiled EasyList and EasyPrivacy host list as a native
/// `WKContentRuleList`. Blocking happens in WebKit's network stack, so pages
/// fetch fewer ad and tracker resources and do not run a blocker script.
@MainActor
public final class ContentRuleStore {
    public enum State: String, Sendable {
        case idle
        case disabled
        case cacheHit = "cache_hit"
        case cacheMiss = "cache_miss"
        case fallback
        case unavailable
    }

    public static let shared = ContentRuleStore()

    public private(set) var isReady = false
    public private(set) var lastError: String?
    public private(set) var ruleList: WKContentRuleList?
    public private(set) var state: State = .idle

    private let store = WKContentRuleListStore.default()
    private var prepareTask: Task<Void, Never>?
    private var installedIdentifier: String?

    private init() {}

    /// Load the bundled list and install it once. Later launches reuse WebKit's
    /// compiled cache.
    public func prepare(blockAds: Bool) async {
        guard blockAds else {
            state = .disabled
            isReady = true
            return
        }
        if ruleList != nil {
            isReady = true
            return
        }
        if let prepareTask {
            await prepareTask.value
            if ruleList != nil || !blockAds {
                if ruleList != nil { isReady = true }
                return
            }
        }
        let task = Task { @MainActor in
            await self.prepareUniquely()
        }
        prepareTask = task
        await task.value
        if prepareTask == task {
            prepareTask = nil
        }
    }

    /// Attach the compiled list to a new web view. No cosmetic user script.
    public func apply(to controller: WKUserContentController) {
        guard let ruleList else { return }
        controller.add(ruleList)
    }

    // MARK: - Internals

    private func prepareUniquely() async {
        let source = await Task.detached(priority: .userInitiated) {
            RuleListFile.bundledSource()
        }.value

        switch source {
        case .cached(let identifier):
            if await installCached(identifier: identifier, state: .cacheHit) {
                return
            }
            let reread = await Task.detached(priority: .userInitiated) {
                RuleListFile.readBundled()
            }.value
            if let reread, await install(json: reread.json, stamp: reread.stamp, state: .cacheMiss, note: nil) {
                return
            }
        case .json(let json, let stamp):
            if await install(json: json, stamp: stamp, state: .cacheMiss, note: nil) {
                return
            }
        case .missing:
            break
        }

        let note = "Bundled blocklist missing or rejected; using the short ad-host list"
        if await install(json: Self.embeddedFallbackJSON, stamp: nil, state: .fallback, note: note) {
            return
        }
        state = .unavailable
        isReady = false
    }

    private func installCached(identifier: String, state nextState: State) async -> Bool {
        if identifier == installedIdentifier, ruleList != nil {
            state = nextState
            isReady = true
            return true
        }
        guard let cached = await lookup(identifier) else { return false }
        adopt(list: cached, identifier: identifier, state: nextState, note: nil)
        return true
    }

    private func install(
        json: String,
        stamp: RuleListFile.Stamp?,
        state nextState: State,
        note: String?
    ) async -> Bool {
        let identifier = stamp?.identifier ?? RuleListFile.identifier(for: Data(json.utf8))
        if identifier == installedIdentifier, ruleList != nil {
            state = nextState
            return true
        }
        if let cached = await lookup(identifier) {
            adopt(list: cached, identifier: identifier, state: nextState, note: note)
            if let stamp { RuleListFile.saveStamp(stamp) }
            return true
        }
        do {
            let list = try await compile(json: json, identifier: identifier)
            adopt(list: list, identifier: identifier, state: nextState, note: note)
            if let stamp { RuleListFile.saveStamp(stamp) }
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    private func adopt(list: WKContentRuleList, identifier: String, state nextState: State, note: String?) {
        ruleList = list
        installedIdentifier = identifier
        lastError = note
        state = nextState
        isReady = true
    }

    private func lookup(_ identifier: String) async -> WKContentRuleList? {
        await withCheckedContinuation { continuation in
            guard let store else {
                continuation.resume(returning: nil)
                return
            }
            store.lookUpContentRuleList(forIdentifier: identifier) { list, _ in
                continuation.resume(returning: list)
            }
        }
    }

    private func compile(json: String, identifier: String) async throws -> WKContentRuleList {
        try await withCheckedThrowingContinuation { continuation in
            guard let store else {
                continuation.resume(throwing: ContentRuleError.storeUnavailable)
                return
            }
            store.compileContentRuleList(
                forIdentifier: identifier,
                encodedContentRuleList: json
            ) { list, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let list {
                    continuation.resume(returning: list)
                } else {
                    continuation.resume(throwing: ContentRuleError.compilationReturnedNil)
                }
            }
        }
    }

    /// Used only when the bundled list is missing or WebKit refuses it.
    public static let embeddedFallbackJSON: String = {
        let hosts: [(name: String, thirdPartyOnly: Bool)] = [
            ("doubleclick.net", true),
            ("googlesyndication.com", true),
            ("googleadservices.com", true),
            ("googletagmanager.com", true),
            ("googletagservices.com", true),
            ("adservice.google.com", false),
            ("facebook.net", true),
            ("scorecardresearch.com", false),
            ("quantserve.com", false),
            ("outbrain.com", true),
            ("taboola.com", true),
            ("adnxs.com", false),
            ("adsrvr.org", false),
            ("amazon-adsystem.com", false),
            ("moatads.com", false),
        ]
        let rules = hosts.map { host in
            let domain = host.name.replacingOccurrences(of: ".", with: #"\\."#)
            let party = host.thirdPartyOnly ? #","load-type":["third-party"]"# : ""
            return #"{"trigger":{"url-filter":"^https?://([a-zA-Z0-9-]+\\.)*\#(domain)([^a-zA-Z0-9_.%-].*)?$"\#(party),"resource-type":["document","image","style-sheet","script","font","raw","svg-document","popup"]},"action":{"type":"block"}}"#
        }
        return "[" + rules.joined(separator: ",") + "]"
    }()
}

public enum ContentRuleError: LocalizedError {
    case compilationReturnedNil
    case storeUnavailable

    public var errorDescription: String? {
        switch self {
        case .compilationReturnedNil:
            return "WKContentRuleListStore returned nil without an error"
        case .storeUnavailable:
            return "WKContentRuleListStore.default() is unavailable"
        }
    }
}
