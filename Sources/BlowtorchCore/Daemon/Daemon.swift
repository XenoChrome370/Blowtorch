import AppKit
import BlowtorchProtocol
import Darwin
import Foundation

/// The resident engine. One AppKit run loop, one WebKit process pool, and a
/// Unix socket at `~/.blowtorch/run/torch.sock` (0600).
@MainActor
public final class Daemon {
    public static func run() -> Never {
        let paths = BlowtorchPaths.standard()
        let daemon = Daemon(paths: paths)
        guard daemon.start() else {
            daemon.log.flush()
            exit(1)
        }
        NSApplication.shared.run()
        daemon.stop(reason: "run loop ended")
        daemon.log.flush()
        exit(0)
    }

    private let paths: BlowtorchPaths
    private let log: TorchLog
    private let configStore: ConfigStore
    private let contentRules = ContentRuleStore.shared
    private let sessions = SessionManager()
    private let ember: EmberStore

    private var server: UnixSocketServer?
    private var idleTimer: Timer?
    private var signalSources: [DispatchSourceSignal] = []
    private var startedAt = Date()
    private var lastActivity = Date()
    private var isStopping = false
    private var lockFD: Int32 = -1

    public init(paths: BlowtorchPaths) {
        let logger = TorchLog(url: paths.log)
        self.paths = paths
        self.log = logger
        self.configStore = ConfigStore(paths: paths, log: logger)
        self.ember = EmberStore(directory: paths.emberDirectory)
    }

    // MARK: - Lifecycle

    public func start() -> Bool {
        umask(0o077)
        do {
            try paths.createDirectories()
        } catch {
            log.error("could not create \(paths.root.path): \(error.localizedDescription)")
            return false
        }

        let fd = open(paths.lock.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else {
            log.error("could not open lock file: \(String(cString: strerror(errno)))")
            return false
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            // Another daemon for this uid owns the socket.
            log.warn("another blowtorchd holds \(paths.lock.path)")
            close(fd)
            return false
        }
        lockFD = fd

        NSApplication.shared.setActivationPolicy(.accessory)

        let socketServer = UnixSocketServer(path: paths.socket.path, log: log)
        socketServer.handler = { [weak self] request in
            guard let self else {
                return Wire.failure(.daemonUnavailable, message: "daemon is stopping")
            }
            return await self.handle(request)
        }
        do {
            try socketServer.start()
        } catch {
            log.error("could not start socket: \(error.localizedDescription)")
            return false
        }
        server = socketServer

        startedAt = Date()
        lastActivity = Date()
        log.info("blowtorchd \(BlowtorchVersion.current) listening on \(paths.socket.path) pid \(getpid())")
        log.info("webkit \(SystemMetrics.webKitVersion())")
        installSignals()
        installIdleTimer()
        return true
    }

    public func stop(reason: String) {
        guard !isStopping else { return }
        isStopping = true
        idleTimer?.invalidate()
        idleTimer = nil
        for source in signalSources { source.cancel() }
        signalSources.removeAll()

        let outcome = sessions.snuffAll()
        log.info("stopping (\(reason)); snuffed \(outcome.sessionIDs.count) session(s)")
        server?.stop()
        server = nil
        unlink(paths.socket.path)
        log.flush()

        if lockFD >= 0 {
            _ = flock(lockFD, LOCK_UN)
            close(lockFD)
            lockFD = -1
        }

        // Let the reply to `shutdown` drain from the socket before the process
        // disappears.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            exit(0)
        }
    }

    private func installIdleTimer() {
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkIdle() }
        }
        RunLoop.main.add(timer, forMode: .common)
        idleTimer = timer
    }

    private func checkIdle() {
        guard !isStopping else { return }
        configStore.reloadIfChanged()
        let idle = Date().timeIntervalSince(lastActivity)
        guard idle >= configStore.config.damperSeconds else { return }
        log.info("idle watchdog fired after \(Int(idle))s")
        stop(reason: "idle watchdog")
    }

    private func installSignals() {
        for number in [SIGTERM, SIGINT] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { [weak self] in
                Task { @MainActor in
                    self?.log.warn("interrupted by signal \(number)")
                    self?.stop(reason: "signal \(number)")
                }
            }
            source.resume()
            signalSources.append(source)
        }
    }

    // MARK: - Request dispatch

    private func handle(_ object: JSONObject) async -> JSONObject {
        let previousActivity = lastActivity
        lastActivity = Date()
        configStore.reloadIfChanged()
        ember.maxBytes = configStore.config.emberMaxBytes
        ember.maxCount = configStore.config.emberMaxCount

        guard let request = WireRequest(object: object) else {
            return Wire.failure(.badArguments, message: "request is missing a verb")
        }

        switch request.verb {
        case "ping":
            return ping()
        case "shutdown":
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                Task { @MainActor in self?.stop(reason: "bt down") }
            }
            return Wire.success(["stopping": .bool(true), "pid": .int(Int(getpid()))])
        case "ignite":
            return await ignite(request)
        case "snuff":
            return snuff(request)
        case "ps":
            return listSessions()
        case "assay":
            return await assay()
        case "calibrate":
            return await calibrate()
        case "tune":
            return tune(request)
        case "read":
            return await read(request)
        case "outline":
            return await outline(request)
        case "find":
            return await find(request)
        case "click":
            return await click(request)
        case "fill":
            return await fill(request)
        case "select":
            return await select(request)
        case "press":
            return await press(request)
        case "upload":
            return await upload(request)
        case "wait-for":
            return await waitFor(request)
        case "back", "forward", "reload", "goto":
            return await navigate(request, verb: request.verb)
        case "look":
            return await look(request)
        case "damper":
            return damper(request, idleSince: previousActivity)
        case "ember":
            return emberCommand(request)
        case "preheat":
            return preheat(request)
        default:
            return Wire.failure(
                .badArguments,
                message: "unknown verb '\(request.verb)'",
                hint: "run bt help"
            )
        }
    }

    private func ping() -> JSONObject {
        Wire.success([
            "pid": .int(Int(getpid())),
            "uptime_seconds": .double(max(0, Date().timeIntervalSince(startedAt))),
            "version": .string(BlowtorchVersion.current),
            "socket": .string(paths.socket.path),
            "sessions": .int(sessions.count),
        ])
    }

    // MARK: - Ignite / Snuff / Ps

    private func ignite(_ request: WireRequest) async -> JSONObject {
        guard let raw = request.arguments.first ?? request.options["url"]?.stringValue else {
            return Wire.failure(.badArguments, message: "ignite needs a URL", hint: "bt ignite https://example.com")
        }
        guard let url = Self.normalizeURL(raw) else {
            return Wire.failure(
                .badArguments,
                message: "not an http(s) URL: \(raw)",
                hint: "bt ignite https://example.com"
            )
        }

        let defaults = configStore.config.verbs["ignite"] ?? [:]
        let privateBrowsing = request.options["private"]?.boolValue
            ?? defaults["private"]?.boolValue
            ?? false
        let blockAds = request.options["block_ads"]?.boolValue
            ?? defaults["block_ads"]?.boolValue
            ?? configStore.config.blockAds
        let timeoutSeconds = max(
            1,
            (request.options["timeout_ms"]?.doubleValue ?? 30_000) / 1000
        )

        await contentRules.prepare(blockAds: blockAds)
        let outcome = await sessions.ignite(
            url: url,
            privateBrowsing: privateBrowsing,
            blockAds: blockAds,
            contentRules: contentRules,
            preheat: configStore.config.preheat,
            timeout: timeoutSeconds
        )

        var fields: JSONObject = [
            "session": .string(outcome.sessionID),
            "url": .string(outcome.url),
            "title": .string(outcome.title),
            "status": outcome.status.map(JSONValue.int) ?? .null,
            "engine": .string(SystemMetrics.webKitVersion()),
            "source": .string("network"),
            "truncated": .bool(false),
            "total_blocks": .int(0),
            "timing": .object(outcome.timing.jsonObject),
            "private": .bool(privateBrowsing),
        ]

        if let failure = outcome.failure {
            let described: (ErrorCode, String, String?)
            switch failure {
            case .timeout:
                described = (
                    .timeout,
                    "page timed out after \(Int(timeoutSeconds))s",
                    "retry with --timeout \(Int(timeoutSeconds) * 2)s or a lighter page"
                )
            case .transport(let message):
                described = (.pageFailure, message, nil)
            case .http(let status):
                described = (
                    .pageFailure,
                    "HTTP \(status)",
                    "the server answered with an error status"
                )
            }
            log.error("ignite \(url.absoluteString) failed: \(described.1)")
            fields["failure"] = .string(String(describing: failure))
            return Wire.failure(described.0, message: described.1, hint: described.2, fields: fields)
        }

        log.info("ignite \(url.absoluteString) -> \(outcome.sessionID) in \(outcome.timing.textMs)ms")
        return Wire.success(fields)
    }

    private func snuff(_ request: WireRequest) -> JSONObject {
        let dry = request.options["dry"]?.boolValue ?? false
        let all = request.options["all"]?.boolValue ?? false
        let confirmed = request.options["yes"]?.boolValue ?? false

        if all {
            if dry {
                return Wire.success([
                    "applied": .bool(false),
                    "snuffed": .array(sessions.sessionIDs().map(JSONValue.string)),
                    "rss_before": .int(SystemMetrics.residentBytes()),
                    "rss_after": .int(SystemMetrics.residentBytes()),
                    "pages_surviving": .int(sessions.count),
                ])
            }
            if !confirmed {
                return Wire.failure(
                    .policyRefused,
                    message: "snuff --all is destructive and needs --yes",
                    hint: "bt snuff --all --yes"
                )
            }
            let outcome = sessions.snuffAll()
            var fields = outcome.jsonObject
            fields["applied"] = .bool(true)
            log.info("snuffed all sessions: \(outcome.sessionIDs.count)")
            return Wire.success(fields)
        }

        guard let id = request.arguments.first ?? request.options["session"]?.stringValue else {
            return Wire.failure(.badArguments, message: "snuff needs a session id", hint: "bt ps")
        }
        if dry {
            guard sessions.sessionIDs().contains(id) else {
                return Wire.failure(
                    .notFound,
                    message: "no session \(id)",
                    hint: "bt ps"
                )
            }
            return Wire.success([
                "applied": .bool(false),
                "session": .string(id),
                "snuffed": .array([.string(id)]),
                "rss_before": .int(SystemMetrics.residentBytes()),
                "rss_after": .int(SystemMetrics.residentBytes()),
                "pages_surviving": .int(sessions.count),
            ])
        }
        guard let outcome = sessions.snuff(id: id) else {
            return Wire.failure(.notFound, message: "no session \(id)", hint: "bt ps")
        }
        var fields = outcome.jsonObject
        fields["applied"] = .bool(true)
        fields["session"] = .string(id)
        log.info("snuffed \(id); \(outcome.remaining) session(s) survive")
        return Wire.success(fields)
    }

    private func listSessions() -> JSONObject {
        Wire.success([
            "sessions": .array(sessions.summaries().map(JSONValue.object)),
            "count": .int(sessions.count),
            "rss_bytes": .int(SystemMetrics.residentBytes()),
        ])
    }

    // MARK: - Assay / Calibrate

    private func assay() async -> JSONObject {
        await contentRules.prepare(blockAds: configStore.config.blockAds)

        var checks: [JSONObject] = []

        let socket = socketFacts()
        checks.append(check(
            name: "socket",
            pass: (socket["exists"]?.boolValue ?? false)
                && (socket["permissions"]?.stringValue == "0600")
                && (socket["owner_ok"]?.boolValue ?? false),
            detail: "socket exists, owned by this uid, mode 0600",
            value: socket["permissions"]
        ))

        let configValid = !configStore.hasLoadError
        checks.append(check(
            name: "config",
            pass: configValid,
            detail: configStore.lastLoadError ?? "config parsed",
            value: .string(paths.config.path)
        ))

        let blocklistReady = contentRules.isReady && contentRules.state != .unavailable
        checks.append(check(
            name: "blocklist",
            pass: blocklistReady,
            detail: contentRules.lastError ?? contentRules.state.rawValue,
            value: .string(contentRules.state.rawValue)
        ))

        let engine = SystemMetrics.webKitVersion()
        checks.append(check(
            name: "engine",
            pass: engine != "WebKit unknown",
            detail: engine
        ))

        let healthy = checks.allSatisfy { $0["pass"]?.boolValue ?? false }

        var report: JSONObject = [
            "healthy": .bool(healthy),
            "daemon": .object([
                "state": .string("running"),
                "pid": .int(Int(getpid())),
                "uptime_seconds": .double(max(0, Date().timeIntervalSince(startedAt))),
                "rss_bytes": .int(SystemMetrics.residentBytes()),
                "version": .string(BlowtorchVersion.current),
            ]),
            "socket": .object(socket),
            "engine": .object(["webkit": .string(engine)]),
            "blocklist": .object([
                "state": .string(contentRules.state.rawValue),
                "ready": .bool(contentRules.isReady),
                "error": contentRules.lastError.map(JSONValue.string) ?? .null,
            ]),
            "config": .object([
                "path": .string(paths.config.path),
                "valid": .bool(configValid),
                "error": configStore.lastLoadError.map(JSONValue.string) ?? .null,
            ]),
            "sessions": .object([
                "count": .int(sessions.count),
                "ids": .array(sessions.sessionIDs().map(JSONValue.string)),
            ]),
            "errors": .array(log.recentErrors().map(JSONValue.string)),
            "checks": .array(checks.map(JSONValue.object)),
        ]

        if !healthy {
            report["hint"] = .string("bt assay --format human")
            return Wire.failure(
                .assayFailed,
                message: "assay found failing checks",
                hint: "inspect `checks` or run bt logs",
                fields: report
            )
        }
        return Wire.success(report)
    }

    private func calibrate() async -> JSONObject {
        await contentRules.prepare(blockAds: configStore.config.blockAds)
        let idleRSS = SystemMetrics.residentBytes()
        let resident = SystemMetrics.executableSizeBytes()
        let socket = socketFacts()

        var checks: [JSONObject] = []
        checks.append(check(
            name: "idle_rss",
            pass: idleRSS <= 20 * 1024 * 1024,
            detail: "idle daemon RSS must stay under 20 MB",
            value: .int(idleRSS),
            budget: .int(20 * 1024 * 1024)
        ))
        checks.append(check(
            name: "resident_binary",
            pass: resident <= 8 * 1024 * 1024,
            detail: "resident binary must stay under 8 MB",
            value: .int(resident),
            budget: .int(8 * 1024 * 1024)
        ))
        checks.append(check(
            name: "socket_permissions",
            pass: socket["permissions"]?.stringValue == "0600",
            detail: "socket mode must be 0600",
            value: socket["permissions"]
        ))
        checks.append(check(
            name: "blocklist",
            pass: contentRules.isReady && contentRules.state != .unavailable,
            detail: contentRules.state.rawValue,
            value: .string(contentRules.state.rawValue)
        ))

        var measured: JSONObject = [
            "idle_rss_bytes": .int(idleRSS),
            "resident_bytes": .int(resident),
            "socket_permissions": socket["permissions"] ?? .null,
            "blocklist": .string(contentRules.state.rawValue),
        ]
        if let warm = sessions.newestTextMs {
            measured["warm_open_ms"] = .int(warm)
            checks.append(check(
                name: "warm_open",
                pass: warm <= 400,
                detail: "warm page open must reach text in 400 ms",
                value: .int(warm),
                budget: .int(400)
            ))
        }

        let pass = checks.allSatisfy { $0["pass"]?.boolValue ?? false }
        return Wire.success([
            "pass": .bool(pass),
            "checks": .array(checks.map(JSONValue.object)),
            "measured": .object(measured),
        ])
    }

    // MARK: - Tune

    private func tune(_ request: WireRequest) -> JSONObject {
        guard let action = request.arguments.first else {
            return Wire.failure(
                .badArguments,
                message: "tune needs get, set, list, or reset",
                hint: "bt tune list"
            )
        }

        do {
            switch action {
            case "list":
                return Wire.success([
                    "path": .string(paths.config.path),
                    "config": .object(configStore.config.jsonObject),
                ])
            case "get":
                guard request.arguments.count >= 2 else {
                    return Wire.failure(.badArguments, message: "tune get needs a key", hint: "bt tune list")
                }
                let key = request.arguments[1]
                return Wire.success([
                    "key": .string(key),
                    "value": try configStore.config.value(for: key),
                ])
            case "set":
                guard request.arguments.count >= 3 || request.options["value"] != nil else {
                    return Wire.failure(
                        .badArguments,
                        message: "tune set needs a key and value",
                        hint: "bt tune set damper_seconds 900"
                    )
                }
                let key = request.arguments.count >= 2 ? request.arguments[1] : ""
                let raw: String
                if request.arguments.count >= 3 {
                    raw = request.arguments[2...].joined(separator: " ")
                } else {
                    raw = request.options["value"]?.stringValue ?? ""
                }
                let value = ConfigValueParser.parse(raw)
                let applied = try configStore.set(value, for: key)
                log.info("tune set \(key)")
                return Wire.success([
                    "applied": .bool(true),
                    "key": .string(key),
                    "value": applied,
                    "path": .string(paths.config.path),
                ])
            case "reset":
                try configStore.reset()
                log.info("tune reset")
                return Wire.success([
                    "applied": .bool(true),
                    "config": .object(configStore.config.jsonObject),
                    "path": .string(paths.config.path),
                ])
            default:
                return Wire.failure(
                    .badArguments,
                    message: "unknown tune action '\(action)'",
                    hint: "bt tune get|set|list|reset"
                )
            }
        } catch let error as ConfigError {
            return Wire.failure(
                .badArguments,
                message: error.localizedDescription,
                hint: "bt tune list"
            )
        } catch {
            return Wire.failure(.internalError, message: error.localizedDescription)
        }
    }

    // MARK: - Beam

    private func read(_ request: WireRequest) async -> JSONObject {
        let maxBlocks = request.options["max"]?.intValue ?? configStore.config.readMaxBlocks
        let cursor = request.options["cursor"]?.stringValue
        let refresh = request.options["refresh"]?.boolValue ?? false

        guard let raw = request.arguments.first ?? request.options["session"]?.stringValue else {
            return Wire.failure(.badArguments, message: "read needs a session id or URL", hint: "bt ps")
        }

        if let session = sessions.session(id: raw) {
            let document = await session.extractBeam()
            let url = (session.webView.url ?? session.currentURL)?.absoluteString ?? ""
            ember.store(document, url: url, title: session.title)
            return beamResponse(
                document: document,
                session: session.id,
                url: url,
                title: session.title,
                cursor: cursor,
                maxBlocks: maxBlocks,
                source: "network"
            )
        }

        guard let url = Self.normalizeURL(raw) else {
            return Wire.failure(.notFound, message: "no session \(raw)", hint: "bt ps, or pass a URL")
        }

        if !refresh, let cached = ember.entry(forURL: url.absoluteString) {
            return beamResponse(
                document: cached.document,
                session: nil,
                url: cached.url,
                title: cached.title,
                cursor: cursor,
                maxBlocks: maxBlocks,
                source: "ember"
            )
        }

        // A URL with no ember entry opens a session, reads it, and leaves it
        // alive so the agent can continue with actions.
        await contentRules.prepare(blockAds: configStore.config.blockAds)
        let outcome = await sessions.ignite(
            url: url,
            privateBrowsing: false,
            blockAds: configStore.config.blockAds,
            contentRules: contentRules,
            preheat: configStore.config.preheat,
            timeout: 30
        )
        if let failure = outcome.failure {
            return failureResponse(failure, timeoutSeconds: 30)
        }
        guard let session = sessions.session(id: outcome.sessionID) else {
            return Wire.failure(.internalError, message: "new session \(outcome.sessionID) vanished")
        }
        let document = await session.extractBeam()
        ember.store(document, url: outcome.url, title: outcome.title)
        return beamResponse(
            document: document,
            session: session.id,
            url: outcome.url,
            title: outcome.title,
            cursor: cursor,
            maxBlocks: maxBlocks,
            source: "network"
        )
    }

    private func beamResponse(
        document: BeamDocument,
        session: String?,
        url: String,
        title: String,
        cursor: String?,
        maxBlocks: Int,
        source: String
    ) -> JSONObject {
        do {
            let window = try document.window(cursor: cursor, maxBlocks: maxBlocks)
            var fields = window.jsonFields
            fields["session"] = session.map(JSONValue.string) ?? .null
            fields["url"] = .string(url)
            fields["title"] = .string(title)
            fields["source"] = .string(source)
            return Wire.success(fields)
        } catch BeamError.unknownCursor(let block) {
            return Wire.failure(.blockNotFound, message: "no block \(block)", hint: "omit --cursor to start over")
        } catch {
            return Wire.failure(.internalError, message: error.localizedDescription)
        }
    }

    private func outline(_ request: WireRequest) async -> JSONObject {
        let maxBlocks = request.options["max"]?.intValue ?? configStore.config.readMaxBlocks
        let cursor = request.options["cursor"]?.stringValue
        switch requireSession(request, verb: "outline") {
        case .failure(let response):
            return response
        case .found(let session):
            let document = await session.extractBeam()
            let url = (session.webView.url ?? session.currentURL)?.absoluteString ?? ""
            ember.store(document, url: url, title: session.title)
            do {
                let window = try document.outlineWindow(cursor: cursor, maxBlocks: maxBlocks)
                var fields = window.jsonFields
                fields["session"] = .string(session.id)
                fields["url"] = .string(url)
                fields["title"] = .string(session.title)
                fields["source"] = .string("network")
                fields["text"] = .string(window.outline.joined(separator: "\n"))
                return Wire.success(fields)
            } catch BeamError.unknownCursor(let block) {
                return Wire.failure(.blockNotFound, message: "no block \(block)", hint: "omit --cursor to start over")
            } catch {
                return Wire.failure(.internalError, message: error.localizedDescription)
            }
        }
    }

    private func find(_ request: WireRequest) async -> JSONObject {
        switch requireSession(request, verb: "find") {
        case .failure(let response):
            return response
        case .found(let session):
            let query = request.arguments.dropFirst().joined(separator: " ")
            guard !query.isEmpty else {
                return Wire.failure(.badArguments, message: "find needs text", hint: "bt find \(session.id) refund")
            }
            let regex = request.options["regex"]?.boolValue ?? false
            let maxMatches = request.options["max"]?.intValue ?? 50
            let cursor = request.options["cursor"]?.stringValue
            let document = await session.extractBeam()
            do {
                let result = try document.find(query: query, regex: regex, cursor: cursor, maxMatches: maxMatches)
                var fields = result.jsonFields
                fields["session"] = .string(session.id)
                fields["url"] = .string((session.webView.url ?? session.currentURL)?.absoluteString ?? "")
                fields["title"] = .string(session.title)
                fields["source"] = .string("network")
                return Wire.success(fields)
            } catch BeamError.badPattern(let pattern) {
                return Wire.failure(.badArguments, message: "invalid regular expression: \(pattern)", hint: "omit --regex for a literal match")
            } catch BeamError.unknownCursor(let block) {
                return Wire.failure(.blockNotFound, message: "no block \(block)", hint: "omit --cursor to start over")
            } catch {
                return Wire.failure(.internalError, message: error.localizedDescription)
            }
        }
    }

    // MARK: - Actions

    private func runAction(
        _ request: WireRequest,
        verb: String,
        action: (TorchSession, String) async -> TorchSession.PageActionResult
    ) async -> JSONObject {
        switch requireSession(request, verb: verb) {
        case .failure(let response):
            return response
        case .found(let session):
            guard request.arguments.count >= 2 else {
                return Wire.failure(.badArguments, message: "\(verb) needs a block id", hint: "bt outline \(session.id)")
            }
            let block = request.arguments[1]
            guard PageScript.isBlockID(block) else {
                return Wire.failure(.badArguments, message: "not a block id: \(block)", hint: "bt outline \(session.id)")
            }
            let result = await action(session, block)
            ember.drop(url: (session.webView.url ?? session.currentURL)?.absoluteString ?? "")
            return actionResponse(sessionID: session.id, block: block, result: result)
        }
    }

    private func click(_ request: WireRequest) async -> JSONObject {
        await runAction(request, verb: "click") { session, block in
            await session.click(block)
        }
    }

    private func fill(_ request: WireRequest) async -> JSONObject {
        switch requireSession(request, verb: "fill") {
        case .failure(let response):
            return response
        case .found(let session):
            guard request.arguments.count >= 3 else {
                return Wire.failure(.badArguments, message: "fill needs a block id and text", hint: "bt fill \(session.id) b3 hello")
            }
            let block = request.arguments[1]
            guard PageScript.isBlockID(block) else {
                return Wire.failure(.badArguments, message: "not a block id: \(block)", hint: "bt outline \(session.id)")
            }
            let text = request.arguments[2...].joined(separator: " ")
            let result = await session.fill(block, text: text)
            ember.drop(url: (session.webView.url ?? session.currentURL)?.absoluteString ?? "")
            return actionResponse(sessionID: session.id, block: block, result: result)
        }
    }

    private func select(_ request: WireRequest) async -> JSONObject {
        switch requireSession(request, verb: "select") {
        case .failure(let response):
            return response
        case .found(let session):
            guard request.arguments.count >= 3 else {
                return Wire.failure(.badArguments, message: "select needs a block id and option", hint: "bt select \(session.id) b4 Blue")
            }
            let block = request.arguments[1]
            guard PageScript.isBlockID(block) else {
                return Wire.failure(.badArguments, message: "not a block id: \(block)", hint: "bt outline \(session.id)")
            }
            let result = await session.select(block, option: request.arguments[2])
            ember.drop(url: (session.webView.url ?? session.currentURL)?.absoluteString ?? "")
            return actionResponse(sessionID: session.id, block: block, result: result)
        }
    }

    private func press(_ request: WireRequest) async -> JSONObject {
        switch requireSession(request, verb: "press") {
        case .failure(let response):
            return response
        case .found(let session):
            guard request.arguments.count >= 2 else {
                return Wire.failure(.badArguments, message: "press needs a key", hint: "bt press \(session.id) Enter")
            }
            guard let key = PageScript.canonicalKey(request.arguments[1]) else {
                return Wire.failure(.badArguments, message: "unknown key '\(request.arguments[1])'", hint: "Enter, Escape, Tab, Backspace, Space, Arrow*")
            }
            let block = request.options["on"]?.stringValue
            if let block, !PageScript.isBlockID(block) {
                return Wire.failure(.badArguments, message: "not a block id: \(block)", hint: "bt outline \(session.id)")
            }
            let result = await session.press(key, block: block)
            ember.drop(url: (session.webView.url ?? session.currentURL)?.absoluteString ?? "")
            return actionResponse(sessionID: session.id, block: block, result: result)
        }
    }

    private func upload(_ request: WireRequest) async -> JSONObject {
        switch requireSession(request, verb: "upload") {
        case .failure(let response):
            return response
        case .found(let session):
            guard request.arguments.count >= 3 else {
                return Wire.failure(.badArguments, message: "upload needs a block id and file paths", hint: "bt upload \(session.id) b7 ./resume.pdf")
            }
            let block = request.arguments[1]
            guard PageScript.isBlockID(block) else {
                return Wire.failure(.badArguments, message: "not a block id: \(block)", hint: "bt outline \(session.id)")
            }
            let files = request.arguments[2...].map { URL(fileURLWithPath: $0) }
            for file in files where !FileManager.default.fileExists(atPath: file.path) {
                return Wire.failure(.badArguments, message: "no such file: \(file.path)", hint: "pass local paths")
            }
            let result = await session.upload(block, files: files)
            ember.drop(url: (session.webView.url ?? session.currentURL)?.absoluteString ?? "")
            return actionResponse(sessionID: session.id, block: block, result: result)
        }
    }

    private func waitFor(_ request: WireRequest) async -> JSONObject {
        switch requireSession(request, verb: "wait-for") {
        case .failure(let response):
            return response
        case .found(let session):
            let text = request.arguments.dropFirst().joined(separator: " ")
            guard !text.isEmpty else {
                return Wire.failure(.badArguments, message: "wait-for needs text", hint: "bt wait-for \(session.id) Results")
            }
            let timeout = max(0.1, (request.options["timeout_ms"]?.doubleValue ?? 10_000) / 1000)
            let poll = max(0.05, (request.options["poll_ms"]?.doubleValue ?? 200) / 1000)
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                let document = await session.extractBeam()
                if let block = document.blocks.first(where: { matches($0, text) }) {
                    ember.store(
                        document,
                        url: (session.webView.url ?? session.currentURL)?.absoluteString ?? "",
                        title: session.title
                    )
                    return Wire.success([
                        "session": .string(session.id),
                        "block": .string(block.id),
                        "text": .string(block.text.isEmpty ? block.name : block.text),
                        "url": .string((session.webView.url ?? session.currentURL)?.absoluteString ?? ""),
                        "title": .string(session.title),
                    ])
                }
                try? await Task.sleep(nanoseconds: UInt64(poll * 1_000_000_000))
            }
            return Wire.failure(
                .timeout,
                message: "'\(text)' did not appear within \(Int(timeout))s",
                hint: "raise --timeout or check bt logs"
            )
        }
    }

    private func matches(_ block: BeamBlock, _ text: String) -> Bool {
        let haystack = [block.text, block.name, block.value ?? ""].joined(separator: "\n")
        return haystack.range(of: text, options: [.caseInsensitive]) != nil
    }

    // MARK: - Navigation

    private func navigate(_ request: WireRequest, verb: String) async -> JSONObject {
        switch requireSession(request, verb: verb) {
        case .failure(let response):
            return response
        case .found(let session):
            let timeout = max(1, (request.options["timeout_ms"]?.doubleValue ?? 30_000) / 1000)
            let direction: TorchSession.NavigationDirection
            switch verb {
            case "back":
                direction = .back
            case "forward":
                direction = .forward
            case "reload":
                direction = .reload
            case "goto":
                guard request.arguments.count >= 2, let url = Self.normalizeURL(request.arguments[1]) else {
                    return Wire.failure(.badArguments, message: "goto needs an http(s) URL", hint: "bt goto \(session.id) https://example.com")
                }
                direction = .goto(url)
            default:
                return Wire.failure(.badArguments, message: "unknown navigation verb \(verb)")
            }

            guard let outcome = await session.navigate(direction, timeout: timeout) else {
                return Wire.failure(.notFound, message: "session \(session.id) has no \(verb) history", hint: "bt ps")
            }
            if let failure = outcome.failure {
                return failureResponse(failure, timeoutSeconds: timeout)
            }
            ember.drop(url: outcome.url)
            return Wire.success([
                "session": .string(session.id),
                "url": .string(outcome.url),
                "title": .string(outcome.title),
                "status": outcome.status.map(JSONValue.int) ?? .null,
                "timing": .object(outcome.timing.jsonObject),
                "source": .string("network"),
            ])
        }
    }

    // MARK: - Look

    private func look(_ request: WireRequest) async -> JSONObject {
        switch requireSession(request, verb: "look") {
        case .failure(let response):
            return response
        case .found(let session):
            let full = request.options["full"]?.boolValue ?? false
            guard let shot = await session.snapshot(fullWidth: full) else {
                return Wire.failure(.pageFailure, message: "could not capture the page")
            }
            let stamp = Int(Date().timeIntervalSince1970 * 1000)
            let file = paths.looksDirectory.appendingPathComponent("\(session.id)-\(stamp).png")
            do {
                try shot.data.write(to: file, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            } catch {
                return Wire.failure(.internalError, message: "could not write \(file.path): \(error.localizedDescription)")
            }
            return Wire.success([
                "session": .string(session.id),
                "path": .string(file.path),
                "bytes": .int(shot.data.count),
                "width": .int(shot.width),
                "height": .int(shot.height),
                "url": .string((session.webView.url ?? session.currentURL)?.absoluteString ?? ""),
                "title": .string(session.title),
            ])
        }
    }

    // MARK: - Pilot light

    private func damper(_ request: WireRequest, idleSince: Date) -> JSONObject {
        var applied = false
        if let seconds = request.options["seconds"]?.doubleValue {
            guard seconds > 0 else {
                return Wire.failure(.badArguments, message: "damper needs a positive duration")
            }
            do {
                _ = try configStore.set(.double(seconds), for: "damper_seconds")
                applied = true
                log.info("damper set to \(Int(seconds))s")
            } catch {
                return Wire.failure(.badArguments, message: error.localizedDescription)
            }
        }

        let window = configStore.config.damperSeconds
        let idle = max(0, Date().timeIntervalSince(idleSince))
        var fields: JSONObject = [
            "damper_seconds": .double(window),
            "idle_seconds": .double(idle),
            "fires_in_seconds": .double(max(0, window - idle)),
            "memory_floor_bytes": .int(configStore.config.rssCeilingBytes),
            "idle_rss_bytes": .int(SystemMetrics.residentBytes()),
            "session_count": .int(sessions.count),
            "sessions": .array(sessions.summaries().map(JSONValue.object)),
            "would_drop": .array(sessions.sessionIDs().map(JSONValue.string)),
            "ember_entries": .int(ember.count),
            "ember_bytes": .int(ember.totalBytes),
            "ember_retained": .bool(true),
        ]
        if applied { fields["applied"] = .bool(true) }
        return Wire.success(fields)
    }

    private func emberCommand(_ request: WireRequest) -> JSONObject {
        let action = request.arguments.first ?? "list"
        switch action {
        case "list":
            let entries = ember.list()
            return Wire.success([
                "entries": .array(entries.map { .object($0.jsonObject) }),
                "count": .int(entries.count),
                "bytes": .int(ember.totalBytes),
                "max_bytes": .int(ember.maxBytes),
                "max_count": .int(ember.maxCount),
            ])
        case "drop":
            if request.options["all"]?.boolValue ?? false {
                let dropped = ember.dropAll()
                return Wire.success(["dropped": .int(dropped), "all": .bool(true)])
            }
            guard let raw = request.arguments.dropFirst().first else {
                return Wire.failure(.badArguments, message: "ember drop needs a URL or --all", hint: "bt ember drop https://example.com")
            }
            let key = Self.normalizeURL(raw)?.absoluteString ?? raw
            guard ember.drop(url: key) else {
                return Wire.failure(.notFound, message: "no ember entry for \(raw)")
            }
            return Wire.success(["dropped": .int(1), "url": .string(key), "all": .bool(false)])
        default:
            return Wire.failure(.badArguments, message: "unknown ember action '\(action)'", hint: "bt ember list|drop")
        }
    }

    private func preheat(_ request: WireRequest) -> JSONObject {
        guard let raw = request.arguments.first, let url = Self.normalizeURL(raw) else {
            return Wire.failure(.badArguments, message: "preheat needs an http(s) URL", hint: "bt preheat https://example.com")
        }
        let enabled = configStore.config.preheat
        NavigationPreheat.shared.expect(url, enabled: enabled)
        return Wire.success([
            "url": .string(url.absoluteString),
            "host": .string(url.host ?? ""),
            "enabled": .bool(enabled),
            "warmed": .bool(enabled),
        ])
    }

    // MARK: - Helpers

    private enum SessionLookup {
        case found(TorchSession)
        case failure(JSONObject)
    }

    private func requireSession(_ request: WireRequest, verb: String) -> SessionLookup {
        guard let id = request.arguments.first ?? request.options["session"]?.stringValue else {
            return .failure(Wire.failure(.badArguments, message: "\(verb) needs a session id", hint: "bt ps"))
        }
        guard let session = sessions.session(id: id) else {
            return .failure(Wire.failure(.notFound, message: "no session \(id)", hint: "bt ps"))
        }
        return .found(session)
    }

    private func actionResponse(
        sessionID: String,
        block: String?,
        result: TorchSession.PageActionResult
    ) -> JSONObject {
        var fields = result.jsonObject
        fields["session"] = .string(sessionID)
        if let block { fields["block"] = .string(block) }
        fields["source"] = .string("network")
        if let error = actionFailure(result.result, block: block) {
            return Wire.failure(error, fields: fields)
        }
        return Wire.success(fields)
    }

    private func actionFailure(_ result: String, block: String?) -> WireError? {
        switch result {
        case "ok":
            return nil
        case "missing":
            return WireError(.blockNotFound, "no block \(block ?? "?")", hint: "bt outline")
        case "not-field":
            return WireError(.badArguments, "block \(block ?? "?") is not a text field")
        case "not-select":
            return WireError(.badArguments, "block \(block ?? "?") is not a select")
        case "missing-option":
            return WireError(.badArguments, "the select has no such option")
        case "not-file":
            return WireError(.badArguments, "block \(block ?? "?") is not a file input")
        case "panel-timeout":
            return WireError(.pageFailure, "the file chooser did not open")
        case "error":
            return WireError(.pageFailure, "the page rejected the action")
        default:
            return WireError(.pageFailure, "action returned \(result)")
        }
    }

    private func failureResponse(_ failure: PageFailure, timeoutSeconds: TimeInterval) -> JSONObject {
        switch failure {
        case .timeout:
            return Wire.failure(
                .timeout,
                message: "page timed out after \(Int(timeoutSeconds))s",
                hint: "retry with --timeout \(Int(timeoutSeconds) * 2)s or a lighter page"
            )
        case .transport(let message):
            return Wire.failure(.pageFailure, message: message)
        case .http(let status):
            return Wire.failure(.pageFailure, message: "HTTP \(status)", hint: "the server answered with an error status")
        }
    }

    private func socketFacts() -> JSONObject {
        var info = stat()
        let exists = stat(paths.socket.path, &info) == 0
        guard exists else {
            return [
                "path": .string(paths.socket.path),
                "exists": .bool(false),
                "permissions": .null,
                "owner_ok": .bool(false),
            ]
        }
        let mode = info.st_mode & 0o777
        return [
            "path": .string(paths.socket.path),
            "exists": .bool(true),
            "permissions": .string(String(format: "0%03o", mode)),
            "owner_ok": .bool(info.st_uid == getuid()),
        ]
    }

    private func check(
        name: String,
        pass: Bool,
        detail: String,
        value: JSONValue? = nil,
        budget: JSONValue? = nil
    ) -> JSONObject {
        var object: JSONObject = [
            "name": .string(name),
            "pass": .bool(pass),
            "detail": .string(detail),
        ]
        if let value { object["value"] = value }
        if let budget { object["budget"] = budget }
        return object
    }

    public static func normalizeURL(_ raw: String) -> URL? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") {
            // A colon before the path is a scheme, not a port. `example.com:8080`
            // still gets https; `mailto:` and `file:` are rejected below.
            if let colon = text.firstIndex(of: ":") {
                let after = text.index(after: colon)
                let isPort = after < text.endIndex && text[after].isNumber
                if !isPort { return nil }
            }
            text = "https://" + text
        }
        guard let components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty,
              let url = components.url
        else { return nil }
        return url
    }
}
