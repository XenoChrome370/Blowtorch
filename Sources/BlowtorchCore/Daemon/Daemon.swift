import AppKit
import BlowtorchProtocol
import CryptoKit
import Darwin
import Foundation
import WebKit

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
    private let nozzles: NozzleStore
    private let ash: AshLog
    private let quench: QuenchStore
    private let requestQueue: RequestQueue
    private let hostLimiter: HostRateLimiter
    private let robots = RobotsCache.shared

    private var server: UnixSocketServer?
    private var idleTimer: Timer?
    private var signalSources: [DispatchSourceSignal] = []
    private var startedAt = Date()
    private var lastActivity = Date()
    private var isStopping = false
    private var lockFD: Int32 = -1

    public init(paths: BlowtorchPaths) {
        let logger = TorchLog(url: paths.log)
        let config = ConfigStore(paths: paths, log: logger)
        self.paths = paths
        self.log = logger
        self.configStore = config
        self.ember = EmberStore(directory: paths.emberDirectory)
        self.nozzles = NozzleStore(paths: paths)
        self.ash = AshLog(url: paths.ashLog)
        self.quench = QuenchStore(directory: paths.quenchedDirectory)
        self.requestQueue = RequestQueue(limit: config.config.maxConcurrency)
        self.hostLimiter = HostRateLimiter(intervalMs: config.config.hostRateMs)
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
        configStore.reloadIfChanged()
        requestQueue.setLimit(configStore.config.maxConcurrency)
        hostLimiter.intervalMs = configStore.config.hostRateMs

        await requestQueue.acquire()
        defer { requestQueue.release() }

        let request = WireRequest(object: object)
        let started = Date()
        let cpuStart = CPUTime.seconds()
        let response = await dispatch(object)
        return applyTemper(
            verb: request?.verb ?? "",
            request: request,
            response: response,
            started: started,
            cpuStart: cpuStart
        )
    }

    /// Verbs that keep a session alive for the next command are subject to that
    /// session's ceilings. Ignite and snuff are deliberately exempt.
    private static let temperedVerbs: Set<String> = [
        "read", "outline", "find", "click", "fill", "select", "press",
        "upload", "wait-for", "back", "forward", "reload", "goto", "look",
        "spark", "solder", "flicker", "flame", "cookies", "storage",
    ]

    private func applyTemper(
        verb: String,
        request: WireRequest?,
        response: JSONObject,
        started: Date,
        cpuStart: Double
    ) -> JSONObject {
        guard Wire.isOK(response), Self.temperedVerbs.contains(verb) else { return response }

        let requested = request?.arguments.first.flatMap { sessions.session(id: $0) != nil ? $0 : nil }
        let sessionID = requested ?? response["session"]?.stringValue
        guard let sessionID, let session = sessions.session(id: sessionID), !session.ceilings.isEmpty else {
            return response
        }

        let wall = Date().timeIntervalSince(started)
        let rss = SystemMetrics.residentBytes()
        let cpu = CPUTime.percent(since: cpuStart, wall: wall)
        guard let breach = Temper.breach(
            session.ceilings,
            rssBytes: rss,
            cpuPercent: cpu,
            wallSeconds: wall
        ) else { return response }

        ash.append([
            "event": .string("temper"),
            "session": .string(sessionID),
            "metric": .string(breach.metric),
            "value": .double(breach.value),
            "ceiling": .double(breach.ceiling),
        ])
        log.warn("temper: \(breach.message)")
        return Wire.failure(
            .temperCeiling,
            message: breach.message,
            hint: "raise the ceiling, or quench and thaw the session",
            fields: [
                "session": .string(sessionID),
                "temper": .object(breach.jsonObject),
            ]
        )
    }

    private func dispatch(_ object: JSONObject) async -> JSONObject {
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
        case "spark", "eval":
            return await spark(request)
        case "solder":
            return await solder(request)
        case "fume":
            return await fume(request)
        case "nozzle":
            return nozzleCommand(request)
        case "export-nozzle":
            return await exportNozzle(request)
        case "import-nozzle":
            return await importNozzle(request)
        case "cookies":
            return await cookies(request)
        case "storage":
            return await storageCommand(request)
        case "headers":
            return headersCommand(request)
        case "flicker":
            return await flicker(request)
        case "ash":
            return await ashCommand(request)
        case "quench":
            return await quenchCommand(request)
        case "thaw":
            return await thaw(request)
        case "gauge":
            return gauge()
        case "fetch":
            return await fetchCommand(request)
        case "flame":
            return await flame(request)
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

        let resolved: ResolvedNozzle
        do {
            resolved = try resolveNozzle(request, defaults: defaults)
        } catch {
            return Wire.failure(.badArguments, message: error.localizedDescription, hint: "bt nozzle list")
        }

        // Refractory: robots.txt, per-host politeness, and the download deny.
        let ignoreRobots = request.options["ignore_robots"]?.boolValue ?? false
        let allow = downloadAllow(request)
        if let failure = await refractoryFailure(
            url: url,
            userAgent: resolved.identity?.userAgent,
            allow: allow,
            ignoreRobots: ignoreRobots
        ) {
            return failure
        }

        let ceilings = TemperCeilings(
            rssBytes: request.options["rss_bytes"]?.intValue,
            cpuPercent: request.options["cpu_percent"]?.doubleValue,
            wallSeconds: request.options["wall_seconds"]?.doubleValue
        )
        let mock = mockHTML(for: url, request: request)

        await contentRules.prepare(blockAds: blockAds)
        let probeTask: Task<NetworkTiming?, Never>? = mock == nil
            ? Task { await TimingProbe.measure(url) }
            : nil
        let outcome = await sessions.ignite(
            url: url,
            privateBrowsing: privateBrowsing,
            blockAds: blockAds,
            contentRules: contentRules,
            preheat: configStore.config.preheat,
            timeout: timeoutSeconds,
            nozzle: resolved.identity,
            nozzleName: resolved.name,
            blue: resolved.blue,
            ceilings: ceilings,
            mockHTML: mock
        )
        let network = await probeTask?.value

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
            "nozzle": .string(resolved.name),
            "blue": .bool(resolved.blue),
            "mocked": .bool(mock != nil),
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

        let session = sessions.session(id: outcome.sessionID)
        if let session {
            await configureFlue(session, request: request, url: url)
            session.recordNetworkTiming(network)
            fields["timing"] = .object((session.lastTiming ?? outcome.timing).jsonObject)
            fields["flame"] = .object(session.flameTiming.jsonObject)
        }

        ash.append([
            "event": .string("navigate"),
            "verb": .string("ignite"),
            "session": .string(outcome.sessionID),
            "nozzle": .string(resolved.name),
            "url": .string(outcome.url),
            "status": outcome.status.map(JSONValue.int) ?? .null,
            "bytes": .int(session.map { responseBytes($0.lastResponseHeaders) } ?? 0),
            "text_ms": .int(outcome.timing.textMs),
        ])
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
            let document = filtered(await session.extractBeam(), grep: request.options["grep"]?.stringValue)
            let url = (session.webView.url ?? session.currentURL)?.absoluteString ?? ""
            ember.store(document, url: url, title: session.title, nozzle: session.nozzleName)
            var response = beamResponse(
                document: document,
                session: session.id,
                url: url,
                title: session.title,
                cursor: cursor,
                maxBlocks: maxBlocks,
                source: "network"
            )
            if let block = session.lastActionBlock { response["last_action_block"] = .string(block) }
            return response
        }

        guard let url = Self.normalizeURL(raw) else {
            return Wire.failure(.notFound, message: "no session \(raw)", hint: "bt ps, or pass a URL")
        }

        if !refresh, let cached = ember.entry(forURL: url.absoluteString) {
            return beamResponse(
                document: filtered(cached.document, grep: request.options["grep"]?.stringValue),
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
        let resolved: ResolvedNozzle
        do {
            resolved = try resolveNozzle(request, defaults: configStore.config.verbs["ignite"] ?? [:])
        } catch {
            return Wire.failure(.badArguments, message: error.localizedDescription, hint: "bt nozzle list")
        }
        await contentRules.prepare(blockAds: configStore.config.blockAds)
        let outcome = await sessions.ignite(
            url: url,
            privateBrowsing: false,
            blockAds: configStore.config.blockAds,
            contentRules: contentRules,
            preheat: configStore.config.preheat,
            timeout: 30,
            nozzle: resolved.identity,
            nozzleName: resolved.name,
            blue: resolved.blue
        )
        if let failure = outcome.failure {
            return failureResponse(failure, timeoutSeconds: 30)
        }
        guard let session = sessions.session(id: outcome.sessionID) else {
            return Wire.failure(.internalError, message: "new session \(outcome.sessionID) vanished")
        }
        let document = filtered(await session.extractBeam(), grep: request.options["grep"]?.stringValue)
        ember.store(document, url: outcome.url, title: outcome.title, nozzle: session.nozzleName)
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

    private func filtered(_ document: BeamDocument, grep: String?) -> BeamDocument {
        guard let grep, !grep.isEmpty else { return document }
        return BeamDocument(
            blocks: document.blocks.filter { matches($0, grep) },
            contentHash: document.contentHash,
            html: document.html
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
            let document = filtered(await session.extractBeam(), grep: request.options["grep"]?.stringValue)
            let url = (session.webView.url ?? session.currentURL)?.absoluteString ?? ""
            ember.store(document, url: url, title: session.title, nozzle: session.nozzleName)
            do {
                let window = try document.outlineWindow(cursor: cursor, maxBlocks: maxBlocks)
                var fields = window.jsonFields
                fields["session"] = .string(session.id)
                fields["url"] = .string(url)
                fields["title"] = .string(session.title)
                fields["source"] = .string("network")
                fields["text"] = .string(window.outline.joined(separator: "\n"))
                if let block = session.lastActionBlock { fields["last_action_block"] = .string(block) }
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
            session.recordAction(block)
            let response = actionResponse(sessionID: session.id, block: block, result: result)
            ash.append([
                "event": .string("action"),
                "verb": .string(verb),
                "session": .string(session.id),
                "block": .string(block),
                "navigated": .bool(result.navigated),
            ])
            return response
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
            session.recordAction(block)
            let response = actionResponse(sessionID: session.id, block: block, result: result)
            ash.append([
                "event": .string("action"),
                "verb": .string("fill"),
                "session": .string(session.id),
                "block": .string(block),
                "text": .string(text),
                "navigated": .bool(result.navigated),
            ])
            return response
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
            session.recordAction(block)
            let response = actionResponse(sessionID: session.id, block: block, result: result)
            ash.append([
                "event": .string("action"),
                "verb": .string("select"),
                "session": .string(session.id),
                "block": .string(block),
                "option": .string(request.arguments[2]),
                "navigated": .bool(result.navigated),
            ])
            return response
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
            session.recordAction(block)
            let response = actionResponse(sessionID: session.id, block: block, result: result)
            var fields: JSONObject = [
                "event": .string("action"),
                "verb": .string("press"),
                "session": .string(session.id),
                "key": .string(key),
                "navigated": .bool(result.navigated),
            ]
            if let block { fields["block"] = .string(block) }
            ash.append(fields)
            return response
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
            session.recordAction(block)
            let response = actionResponse(sessionID: session.id, block: block, result: result)
            ash.append([
                "event": .string("action"),
                "verb": .string("upload"),
                "session": .string(session.id),
                "block": .string(block),
                "files": .array(files.map { .string($0.path) }),
                "navigated": .bool(result.navigated),
            ])
            return response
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
                        title: session.title,
                        nozzle: session.nozzleName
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
            var target: URL?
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
                target = url
                direction = .goto(url)
            default:
                return Wire.failure(.badArguments, message: "unknown navigation verb \(verb)")
            }

            if let target {
                if let failure = await refractoryFailure(
                    url: target,
                    userAgent: session.userAgent,
                    allow: downloadAllow(request),
                    ignoreRobots: session.ignoreRobots
                ) {
                    return failure
                }
                if let mock = mockHTML(for: target, request: request, session: session) {
                    await session.loadHTML(mock, baseURL: target, timeout: timeout)
                    ember.drop(url: target.absoluteString)
                    ash.append([
                        "event": .string("navigate"),
                        "verb": .string("goto"),
                        "session": .string(session.id),
                        "url": .string(target.absoluteString),
                        "mocked": .bool(true),
                    ])
                    return Wire.success([
                        "session": .string(session.id),
                        "url": .string(target.absoluteString),
                        "title": .string(session.title),
                        "status": .null,
                        "timing": .object((session.lastTiming ?? NavigationTiming()).jsonObject),
                        "flame": .object(session.flameTiming.jsonObject),
                        "source": .string("mock"),
                        "mocked": .bool(true),
                    ])
                }
            }

            let probeURL = target ?? session.webView.url ?? session.currentURL
            let probe = probeURL.map { url in Task { await TimingProbe.measure(url) } }
            guard let outcome = await session.navigate(direction, timeout: timeout) else {
                _ = await probe?.value
                return Wire.failure(.notFound, message: "session \(session.id) has no \(verb) history", hint: "bt ps")
            }
            session.recordNetworkTiming(await probe?.value)
            if let failure = outcome.failure {
                return failureResponse(failure, timeoutSeconds: timeout)
            }
            ember.drop(url: outcome.url)
            ash.append([
                "event": .string("navigate"),
                "verb": .string(verb),
                "session": .string(session.id),
                "url": .string(outcome.url),
                "status": outcome.status.map(JSONValue.int) ?? .null,
                "bytes": .int(responseBytes(session.lastResponseHeaders)),
                "text_ms": .int(outcome.timing.textMs),
            ])
            return Wire.success([
                "session": .string(session.id),
                "url": .string(outcome.url),
                "title": .string(outcome.title),
                "status": outcome.status.map(JSONValue.int) ?? .null,
                "timing": .object((session.lastTiming ?? outcome.timing).jsonObject),
                "flame": .object(session.flameTiming.jsonObject),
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

    // MARK: - Spark

    private func spark(_ request: WireRequest) async -> JSONObject {
        switch requireSession(request, verb: "spark") {
        case .failure(let response):
            return response
        case .found(let session):
            let expression = request.arguments.dropFirst().joined(separator: " ")
            guard !expression.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return Wire.failure(
                    .badArguments,
                    message: "spark needs a JavaScript expression",
                    hint: "bt spark \(session.id) \"document.title\""
                )
            }
            let allowNet = request.options["allow_net"]?.boolValue ?? false
            let timeout = max(0.01, (request.options["timeout_ms"]?.doubleValue ?? 250) / 1000)
            let outcome = await session.spark(expression, allowNet: allowNet, timeout: timeout)

            ash.append([
                "event": .string("spark"),
                "session": .string(session.id),
                "nozzle": .string(session.nozzleName),
                "duration_ms": .int(outcome.durationMs),
                "allow_net": .bool(allowNet),
                "ok": .bool(!outcome.timedOut && outcome.type != "error"),
            ])

            var fields = outcome.jsonObject
            fields["session"] = .string(session.id)
            fields["source"] = .string("network")
            if outcome.timedOut {
                return Wire.failure(
                    .timeout,
                    message: outcome.error ?? "spark timed out",
                    hint: "raise --timeout or simplify the expression",
                    fields: fields
                )
            }
            if outcome.type == "error" {
                return Wire.failure(
                    .scriptError,
                    message: outcome.error ?? "the expression threw",
                    fields: fields
                )
            }
            return Wire.success(fields)
        }
    }

    // MARK: - Solder

    private func solder(_ request: WireRequest) async -> JSONObject {
        switch requireSession(request, verb: "solder") {
        case .failure(let response):
            return response
        case .found(let session):
            let html = await session.documentHTML()
            guard !html.isEmpty else {
                return Wire.failure(.pageFailure, message: "the page has no document to weld")
            }
            guard let base = session.webView.url ?? session.currentURL else {
                return Wire.failure(.pageFailure, message: "the session has no current URL")
            }

            let cookies = await session.allCookies()
            let userAgent = session.userAgent
            let extraHeaders = session.nozzle?.headers ?? [:]
            let urlSession: URLSession
            if let proxy = session.nozzle?.proxy,
               let proxyURL = URL(string: proxy),
               let host = proxyURL.host
            {
                let configuration = URLSessionConfiguration.ephemeral
                let port = proxyURL.port ?? 8080
                configuration.connectionProxyDictionary = [
                    "HTTPEnable": true,
                    "HTTPProxy": host,
                    "HTTPPort": port,
                    "HTTPSEnable": true,
                    "HTTPSProxy": host,
                    "HTTPSPort": port,
                ]
                urlSession = URLSession(configuration: configuration)
            } else {
                urlSession = .shared
            }
            let fetcher: Solder.Fetcher = { url in
                var urlRequest = URLRequest(url: url)
                urlRequest.timeoutInterval = 10
                if let userAgent {
                    urlRequest.setValue(userAgent, forHTTPHeaderField: "User-Agent")
                }
                if let header = CookieJar.cookieHeader(for: url, cookies: cookies) {
                    urlRequest.setValue(header, forHTTPHeaderField: "Cookie")
                }
                for (name, value) in extraHeaders where urlRequest.value(forHTTPHeaderField: name) == nil {
                    urlRequest.setValue(value, forHTTPHeaderField: name)
                }
                guard let (data, response) = try? await urlSession.data(for: urlRequest) else {
                    return nil
                }
                let contentType = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type")
                return SolderFetched(data: data, contentType: contentType)
            }

            let outcome = await Solder.bundle(
                html: html,
                baseURL: base,
                title: session.title,
                fetcher: fetcher
            )

            let target: URL
            if let raw = request.options["to"]?.stringValue, !raw.isEmpty {
                target = URL(fileURLWithPath: raw, isDirectory: true)
            } else {
                let suffix = String(outcome.manifest.sha256.prefix(12))
                target = paths.bundlesDirectory.appendingPathComponent("\(session.id)-\(suffix)", isDirectory: true)
            }
            let htmlURL = target.appendingPathComponent("index.html")
            let manifestURL = target.appendingPathComponent("manifest.json")

            do {
                let manager = FileManager.default
                try manager.createDirectory(at: target, withIntermediateDirectories: true)
                try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: target.path)
                try Data(outcome.html.utf8).write(to: htmlURL, options: .atomic)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                var manifest = try encoder.encode(outcome.manifest)
                manifest.append(0x0A)
                try manifest.write(to: manifestURL, options: .atomic)
                for file in [htmlURL, manifestURL] {
                    try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                }
            } catch {
                return Wire.failure(
                    .internalError,
                    message: "could not write \(target.path): \(error.localizedDescription)"
                )
            }

            let assets = outcome.manifest.assets
            ash.append([
                "event": .string("solder"),
                "session": .string(session.id),
                "nozzle": .string(session.nozzleName),
                "assets": .int(assets.count),
                "sha256": .string(outcome.manifest.sha256),
            ])
            return Wire.success([
                "session": .string(session.id),
                "path": .string(target.path),
                "html_path": .string(htmlURL.path),
                "manifest_path": .string(manifestURL.path),
                "url": .string(base.absoluteString),
                "title": .string(session.title),
                "sha256": .string(outcome.manifest.sha256),
                "bytes": .int(outcome.html.utf8.count),
                "assets": .int(assets.count),
                "inlined": .int(assets.filter { $0.status == "inlined" }.count),
                "external": .int(assets.filter { $0.status == "external" }.count),
                "failed": .int(assets.filter { $0.status == "failed" }.count),
            ])
        }
    }

    // MARK: - Fume

    private func fume(_ request: WireRequest) async -> JSONObject {
        let dry = request.options["dry"]?.boolValue ?? false
        let confirmed = request.options["yes"]?.boolValue ?? false
        let profile = request.options["profile"]?.boolValue
            ?? request.options["all"]?.boolValue
            ?? false
        let categories = fumeCategories(request)
        guard !categories.isEmpty else {
            return Wire.failure(.badArguments, message: "fume needs a category")
        }
        if !dry, !confirmed {
            return Wire.failure(
                .policyRefused,
                message: "fume is destructive and needs --yes (or --dry)",
                hint: "bt fume --dry, or bt fume --yes"
            )
        }

        let targetName: String?
        if profile {
            targetName = nil
        } else {
            targetName = request.arguments.first
                ?? request.options["nozzle"]?.stringValue
                ?? configStore.config.defaultNozzle
        }

        if let targetName,
           !NozzleIdentity.syntheticNames.contains(targetName),
           nozzles.load(targetName) == nil
        {
            return Wire.failure(.nozzleNotFound, message: "no nozzle '\(targetName)'", hint: "bt nozzle list")
        }

        var names: [String] = []
        if let targetName {
            names = [targetName]
        } else {
            names = ["default"] + nozzles.list().map(\.name)
        }

        var stores: [(name: String, store: WKWebsiteDataStore)] = []
        for name in names {
            let identity = nozzles.load(name)
            let blue = name == "none" || (identity?.blue ?? false)
            let store = PageConfiguration.dataStore(
                privateBrowsing: false,
                nozzle: identity,
                blue: blue
            )
            stores.append((name, store))
        }

        var cookieEntries: [JSONObject] = []
        if categories.contains("cookies") {
            for (name, store) in stores {
                for cookie in await CookieJar.all(in: store) {
                    var entry = CookieJar.json(cookie)
                    entry["nozzle"] = .string(name)
                    cookieEntries.append(entry)
                }
            }
        }

        var storageKeys: [String: [String]] = [:]
        if categories.contains("storage") {
            for name in names {
                guard let session = sessions.session(forNozzle: name) else { continue }
                let local = await session.storageList("local")
                let sessionStorage = await session.storageList("session")
                storageKeys[name] = local.keys.sorted() + sessionStorage.keys.sorted()
            }
        }

        var emberTargets: [String] = []
        if categories.contains("ember") {
            for summary in ember.list() {
                if let targetName {
                    if summary.nozzle == targetName { emberTargets.append(summary.url) }
                } else {
                    emberTargets.append(summary.url)
                }
            }
        }

        if !dry {
            let types = fumeTypes(categories)
            if !types.isEmpty {
                for (_, store) in stores {
                    await removeData(from: store, types: types)
                }
            }
            if categories.contains("storage") {
                for name in names {
                    guard let session = sessions.session(forNozzle: name) else { continue }
                    for key in await session.storageList("local").keys {
                        _ = await session.storageDelete("local", key: key)
                    }
                    for key in await session.storageList("session").keys {
                        _ = await session.storageDelete("session", key: key)
                    }
                }
            }
            if categories.contains("ember") {
                if targetName == nil {
                    ember.dropAll()
                } else {
                    for url in emberTargets { ember.drop(url: url) }
                }
            }
        }

        log.info("fume \(dry ? "preview" : "applied") for \(names.joined(separator: ","))")
        return Wire.success([
            "nozzle": targetName.map(JSONValue.string) ?? .null,
            "profile": .bool(profile),
            "applied": .bool(!dry),
            "dry": .bool(dry),
            "categories": .array(categories.sorted().map(JSONValue.string)),
            "targets": .array(names.map(JSONValue.string)),
            "cookies": .array(cookieEntries.map(JSONValue.object)),
            "cookie_count": .int(cookieEntries.count),
            "ember": .array(emberTargets.map(JSONValue.string)),
            "ember_count": .int(emberTargets.count),
            "storage": .object(storageKeys.mapValues { .array($0.map(JSONValue.string)) }),
        ])
    }

    private func fumeCategories(_ request: WireRequest) -> Set<String> {
        var categories = Set<String>()
        if request.options["cookies"]?.boolValue == true { categories.insert("cookies") }
        if request.options["storage"]?.boolValue == true { categories.insert("storage") }
        if request.options["cache"]?.boolValue == true { categories.insert("cache") }
        if request.options["ember"]?.boolValue == true { categories.insert("ember") }
        return categories.isEmpty ? ["cookies", "storage", "cache", "ember"] : categories
    }

    private func fumeTypes(_ categories: Set<String>) -> Set<String> {
        var types = Set<String>()
        if categories.contains("cookies") {
            types.insert(WKWebsiteDataTypeCookies)
        }
        if categories.contains("storage") {
            types.insert(WKWebsiteDataTypeLocalStorage)
            types.insert(WKWebsiteDataTypeSessionStorage)
            types.insert(WKWebsiteDataTypeIndexedDBDatabases)
            types.insert(WKWebsiteDataTypeWebSQLDatabases)
        }
        if categories.contains("cache") {
            types.insert(WKWebsiteDataTypeDiskCache)
            types.insert(WKWebsiteDataTypeMemoryCache)
        }
        return types
    }

    private func removeData(from store: WKWebsiteDataStore, types: Set<String>) async {
        await withCheckedContinuation { continuation in
            store.removeData(ofTypes: types, modifiedSince: .distantPast) {
                continuation.resume()
            }
        }
    }

    // MARK: - Cookies, storage, headers

    private func cookies(_ request: WireRequest) async -> JSONObject {
        switch requireSession(request, verb: "cookies") {
        case .failure(let response):
            return response
        case .found(let session):
            let action = request.arguments.count >= 2 ? request.arguments[1] : "list"
            let name = request.arguments.count >= 3 ? request.arguments[2] : nil
            let all = await session.allCookies()

            switch action {
            case "list":
                let listed = all.sorted {
                    ($0.domain, $0.name) < ($1.domain, $1.name)
                }
                return Wire.success([
                    "session": .string(session.id),
                    "nozzle": .string(session.nozzleName),
                    "cookies": .array(listed.map { .object(CookieJar.json($0)) }),
                    "count": .int(listed.count),
                ])
            case "get":
                guard let name else {
                    return Wire.failure(.badArguments, message: "cookies get needs a name", hint: "bt cookies \(session.id) list")
                }
                let matches = all.filter { $0.name == name }
                guard let first = matches.first else {
                    return Wire.failure(.notFound, message: "no cookie '\(name)'", hint: "bt cookies \(session.id) list")
                }
                return Wire.success([
                    "session": .string(session.id),
                    "nozzle": .string(session.nozzleName),
                    "cookie": .object(CookieJar.json(first)),
                    "count": .int(matches.count),
                ])
            case "set":
                guard let name, request.arguments.count >= 4 else {
                    return Wire.failure(
                        .badArguments,
                        message: "cookies set needs a name and value",
                        hint: "bt cookies \(session.id) set session abc123 --domain example.com"
                    )
                }
                let value = request.arguments[3]
                guard let host = request.options["domain"]?.stringValue
                    ?? (session.webView.url ?? session.currentURL)?.host
                else {
                    return Wire.failure(.badArguments, message: "no domain for the cookie")
                }
                var properties: [HTTPCookiePropertyKey: Any] = [
                    .name: name,
                    .value: value,
                    .domain: host,
                    .path: request.options["path"]?.stringValue ?? "/",
                ]
                if request.options["secure"]?.boolValue == true
                    || (session.webView.url ?? session.currentURL)?.scheme == "https"
                {
                    properties[.secure] = "TRUE"
                }
                if let expires = request.options["expires"]?.doubleValue {
                    properties[.expires] = Date(timeIntervalSince1970: expires)
                }
                guard let cookie = HTTPCookie(properties: properties) else {
                    return Wire.failure(.badArguments, message: "could not build a cookie for '\(name)'")
                }
                await session.setCookie(cookie)
                log.info("cookie set \(name) for \(session.nozzleName)")
                return Wire.success([
                    "session": .string(session.id),
                    "nozzle": .string(session.nozzleName),
                    "applied": .bool(true),
                    "cookie": .object(CookieJar.json(cookie)),
                ])
            case "delete":
                guard let name else {
                    return Wire.failure(.badArguments, message: "cookies delete needs a name", hint: "bt cookies \(session.id) list")
                }
                let matches = all.filter { $0.name == name }
                guard !matches.isEmpty else {
                    return Wire.failure(.notFound, message: "no cookie '\(name)'")
                }
                for cookie in matches { await session.deleteCookie(cookie) }
                log.info("cookie delete \(name) for \(session.nozzleName)")
                return Wire.success([
                    "session": .string(session.id),
                    "nozzle": .string(session.nozzleName),
                    "applied": .bool(true),
                    "deleted": .int(matches.count),
                ])
            default:
                return Wire.failure(.badArguments, message: "unknown cookies action '\(action)'", hint: "bt cookies <id> list|get|set|delete")
            }
        }
    }

    private func storageCommand(_ request: WireRequest) async -> JSONObject {
        switch requireSession(request, verb: "storage") {
        case .failure(let response):
            return response
        case .found(let session):
            let action = request.arguments.count >= 2 ? request.arguments[1] : "list"
            let area = request.options["area"]?.stringValue ?? "local"
            guard area == "local" || area == "session" else {
                return Wire.failure(.badArguments, message: "--area must be local or session")
            }

            switch action {
            case "list":
                let local = await session.storageList("local")
                let sessionStorage = await session.storageList("session")
                return Wire.success([
                    "session": .string(session.id),
                    "nozzle": .string(session.nozzleName),
                    "local": .object(local.mapValues(JSONValue.string)),
                    "session_storage": .object(sessionStorage.mapValues(JSONValue.string)),
                    "count": .int(local.count + sessionStorage.count),
                ])
            case "get":
                guard request.arguments.count >= 3 else {
                    return Wire.failure(.badArguments, message: "storage get needs a key", hint: "bt storage \(session.id) list")
                }
                let key = request.arguments[2]
                let result = await session.storageGet(area, key: key)
                guard result.found else {
                    return Wire.failure(.notFound, message: "no \(area) storage key '\(key)'")
                }
                return Wire.success([
                    "session": .string(session.id),
                    "nozzle": .string(session.nozzleName),
                    "area": .string(area),
                    "key": .string(key),
                    "value": result.value.map(JSONValue.string) ?? .null,
                ])
            case "set":
                guard request.arguments.count >= 4 else {
                    return Wire.failure(.badArguments, message: "storage set needs a key and value", hint: "bt storage \(session.id) set token abc --area local")
                }
                let key = request.arguments[2]
                let value = request.arguments[3]
                guard await session.storageSet(area, key: key, value: value) else {
                    return Wire.failure(.scriptError, message: "the page rejected the storage write")
                }
                return Wire.success([
                    "session": .string(session.id),
                    "nozzle": .string(session.nozzleName),
                    "area": .string(area),
                    "key": .string(key),
                    "applied": .bool(true),
                ])
            case "delete":
                guard request.arguments.count >= 3 else {
                    return Wire.failure(.badArguments, message: "storage delete needs a key")
                }
                let key = request.arguments[2]
                let result = await session.storageDelete(area, key: key)
                switch result {
                case "ok":
                    return Wire.success([
                        "session": .string(session.id),
                        "nozzle": .string(session.nozzleName),
                        "area": .string(area),
                        "key": .string(key),
                        "applied": .bool(true),
                    ])
                case "missing":
                    return Wire.failure(.notFound, message: "no \(area) storage key '\(key)'")
                default:
                    return Wire.failure(.scriptError, message: "the page rejected the storage delete")
                }
            default:
                return Wire.failure(.badArguments, message: "unknown storage action '\(action)'", hint: "bt storage <id> list|get|set|delete")
            }
        }
    }

    private func headersCommand(_ request: WireRequest) -> JSONObject {
        switch requireSession(request, verb: "headers") {
        case .failure(let response):
            return response
        case .found(let session):
            let reveal = request.options["reveal"]?.boolValue ?? false
            let revealRequested = request.options["reveal_requested"]?.boolValue ?? false

            var requestHeaders = session.lastRequestHeaders
            if requestHeaders["User-Agent"] == nil, let userAgent = session.userAgent {
                requestHeaders["User-Agent"] = userAgent
            }
            let requestRedacted = redactHeaders(requestHeaders, reveal: reveal)
            let responseRedacted = redactHeaders(session.lastResponseHeaders, reveal: reveal)

            var fields: JSONObject = [
                "session": .string(session.id),
                "nozzle": .string(session.nozzleName),
                "url": .string((session.webView.url ?? session.currentURL)?.absoluteString ?? ""),
                "status": session.status.map(JSONValue.int) ?? .null,
                "revealed": .bool(reveal),
                "request": .object(requestRedacted.map.mapValues(JSONValue.string)),
                "response": .object(responseRedacted.map.mapValues(JSONValue.string)),
                "redacted": .array((requestRedacted.redacted + responseRedacted.redacted).map(JSONValue.string)),
            ]
            if revealRequested, !reveal {
                fields["reveal_refused"] = .bool(true)
                fields["hint"] = .string("pass --yes or run on a TTY to reveal sensitive headers")
            }
            return Wire.success(fields)
        }
    }

    private func redactHeaders(
        _ headers: [String: String],
        reveal: Bool
    ) -> (map: [String: String], redacted: [String]) {
        guard !reveal else { return (headers, []) }
        let sensitive: Set<String> = ["authorization", "cookie", "set-cookie", "proxy-authorization"]
        var map = headers
        var redacted: [String] = []
        for key in headers.keys where sensitive.contains(key.lowercased()) {
            map[key] = "<redacted>"
            redacted.append(key)
        }
        return (map, redacted.sorted())
    }

    // MARK: - Nozzles

    private func nozzleCommand(_ request: WireRequest) -> JSONObject {
        let action = request.arguments.first ?? "list"
        switch action {
        case "list":
            let stored = nozzles.list()
            return Wire.success([
                "nozzles": .array(stored.map { .object(nozzleJSON($0)) }),
                "count": .int(stored.count),
                "default": .string(configStore.config.defaultNozzle),
                "synthetic": .array([
                    .object(nozzleJSON(nil, name: "default")),
                    .object(nozzleJSON(nil, name: "none")),
                ]),
            ])
        case "create":
            guard request.arguments.count >= 2 else {
                return Wire.failure(.badArguments, message: "nozzle create needs a name", hint: "bt nozzle create research")
            }
            let name = request.arguments[1]
            var headers: [String: String] = [:]
            if let raw = request.options["header"]?.stringValue, let parsed = parseHeader(raw) {
                headers[parsed.name] = parsed.value
            }
            do {
                let identity = try nozzles.create(
                    name: name,
                    blue: request.options["blue"]?.boolValue ?? false,
                    userAgent: request.options["user_agent"]?.stringValue,
                    proxy: request.options["proxy"]?.stringValue,
                    headers: headers
                )
                log.info("nozzle created \(name)")
                return Wire.success([
                    "applied": .bool(true),
                    "nozzle": .object(nozzleJSON(identity)),
                ])
            } catch {
                return Wire.failure(.badArguments, message: error.localizedDescription)
            }
        case "rm", "remove":
            guard request.arguments.count >= 2 else {
                return Wire.failure(.badArguments, message: "nozzle rm needs a name")
            }
            let name = request.arguments[1]
            if request.options["dry"]?.boolValue == true {
                return Wire.success([
                    "applied": .bool(false),
                    "nozzle": .string(name),
                    "exists": .bool(nozzles.exists(name)),
                ])
            }
            guard request.options["yes"]?.boolValue == true else {
                return Wire.failure(
                    .policyRefused,
                    message: "nozzle rm is destructive and needs --yes",
                    hint: "bt nozzle rm \(name) --yes"
                )
            }
            guard nozzles.remove(name) else {
                return Wire.failure(.nozzleNotFound, message: "no nozzle '\(name)'")
            }
            log.info("nozzle removed \(name)")
            return Wire.success([
                "applied": .bool(true),
                "nozzle": .string(name),
                "removed": .bool(true),
            ])
        case "info":
            guard request.arguments.count >= 2 else {
                return Wire.failure(.badArguments, message: "nozzle info needs a name")
            }
            let name = request.arguments[1]
            if let identity = nozzles.load(name) {
                return Wire.success(["nozzle": .object(nozzleJSON(identity))])
            }
            guard NozzleIdentity.syntheticNames.contains(name) else {
                return Wire.failure(.nozzleNotFound, message: "no nozzle '\(name)'", hint: "bt nozzle list")
            }
            return Wire.success(["nozzle": .object(nozzleJSON(nil, name: name))])
        default:
            return Wire.failure(.badArguments, message: "unknown nozzle action '\(action)'", hint: "bt nozzle list|create|rm|info")
        }
    }

    private func nozzleJSON(_ identity: NozzleIdentity?, name: String? = nil) -> JSONObject {
        if let identity {
            var object = identity.jsonObject
            object["path"] = .string(paths.nozzleDirectory(identity.name).path)
            return object
        }
        let synthetic = name ?? "default"
        return [
            "name": .string(synthetic),
            "created_at": .null,
            "updated_at": .null,
            "user_agent": .null,
            "proxy": .null,
            "headers": .object([:]),
            "blue": .bool(synthetic == "none"),
            "identifier": .null,
            "path": .null,
            "synthetic": .bool(true),
        ]
    }

    // MARK: - Nozzle handoff

    private func exportNozzle(_ request: WireRequest) async -> JSONObject {
        guard let name = request.arguments.first ?? request.options["nozzle"]?.stringValue else {
            return Wire.failure(.badArguments, message: "export-nozzle needs a nozzle", hint: "bt export-nozzle research --to research.btnozzle")
        }
        guard let destination = request.options["to"]?.stringValue, !destination.isEmpty else {
            return Wire.failure(.badArguments, message: "export-nozzle needs --to <path>")
        }

        let identity: NozzleIdentity
        if let stored = nozzles.load(name) {
            identity = stored
        } else if name == configStore.config.defaultNozzle || name == "default" {
            identity = NozzleIdentity(name: name)
        } else if name == "none" {
            return Wire.failure(.badArguments, message: "the none nozzle has nothing to export")
        } else {
            return Wire.failure(.nozzleNotFound, message: "no nozzle '\(name)'", hint: "bt nozzle list")
        }

        let store = PageConfiguration.dataStore(
            privateBrowsing: false,
            nozzle: nozzles.load(name),
            blue: false
        )
        let cookies = await CookieJar.all(in: store)

        var localStorage: [String: String] = [:]
        var sessionStorage: [String: String] = [:]
        var storageApplied = false
        if let session = sessions.session(forNozzle: name) {
            localStorage = await session.storageList("local")
            sessionStorage = await session.storageList("session")
            storageApplied = true
        }

        let payload: JSONObject = [
            "format": .string("blowtorch-nozzle"),
            "version": .int(1),
            "nozzle": .object(identity.jsonObject),
            "cookies": .array(cookies.map { .object(CookieJar.json($0)) }),
            "storage": .object([
                "local": .object(localStorage.mapValues(JSONValue.string)),
                "session": .object(sessionStorage.mapValues(JSONValue.string)),
            ]),
            "storage_live": .bool(storageApplied),
        ]

        do {
            let payloadData = try encodeJSON(.object(payload))
            let key = signingKey()
            let signature = try key.signature(for: payloadData)
            let archive: JSONObject = [
                "format": .string("blowtorch-nozzle-archive"),
                "version": .int(1),
                "algorithm": .string("ed25519"),
                "public_key": .string(key.publicKey.rawRepresentation.base64EncodedString()),
                "signature": .string(signature.base64EncodedString()),
                "payload": .string(payloadData.base64EncodedString()),
            ]
            let data = try encodeJSON(.object(archive))
            let url = URL(fileURLWithPath: destination)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            log.info("exported nozzle \(name) to \(url.path)")
            return Wire.success([
                "nozzle": .string(name),
                "path": .string(url.path),
                "bytes": .int(data.count),
                "cookies": .int(cookies.count),
                "storage_live": .bool(storageApplied),
                "fingerprint": .string(ContentHash.hex(key.publicKey.rawRepresentation)),
            ])
        } catch {
            return Wire.failure(.internalError, message: "could not export: \(error.localizedDescription)")
        }
    }

    private func importNozzle(_ request: WireRequest) async -> JSONObject {
        guard let raw = request.arguments.first ?? request.options["from"]?.stringValue else {
            return Wire.failure(.badArguments, message: "import-nozzle needs an archive path", hint: "bt import-nozzle research.btnozzle")
        }
        let url = URL(fileURLWithPath: raw)
        guard let data = try? Data(contentsOf: url) else {
            return Wire.failure(.notFound, message: "no archive at \(raw)")
        }

        do {
            let archive = try JSONDecoder().decode(JSONValue.self, from: data).objectValue ?? [:]
            guard archive["format"]?.stringValue == "blowtorch-nozzle-archive",
                  let publicKeyB64 = archive["public_key"]?.stringValue,
                  let signatureB64 = archive["signature"]?.stringValue,
                  let payloadB64 = archive["payload"]?.stringValue,
                  let publicKeyData = Data(base64Encoded: publicKeyB64),
                  let signature = Data(base64Encoded: signatureB64),
                  let payloadData = Data(base64Encoded: payloadB64)
            else {
                return Wire.failure(.archiveInvalid, message: "not a Blowtorch nozzle archive")
            }

            let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: publicKeyData)
            guard publicKey.isValidSignature(signature, for: payloadData) else {
                return Wire.failure(.archiveInvalid, message: "the archive signature does not verify")
            }

            let payload = try JSONDecoder().decode(JSONValue.self, from: payloadData).objectValue ?? [:]
            guard let nozzleObject = payload["nozzle"]?.objectValue else {
                return Wire.failure(.archiveInvalid, message: "the archive has no nozzle")
            }

            let requestedName = request.options["as"]?.stringValue
                ?? nozzleObject["name"]?.stringValue
                ?? "imported"
            guard !NozzleIdentity.syntheticNames.contains(requestedName) else {
                return Wire.failure(
                    .badArguments,
                    message: "import needs --as <name>; '\(requestedName)' is a reserved nozzle",
                    hint: "bt import-nozzle \(raw) --as research"
                )
            }
            let existing = nozzles.load(requestedName)
            let identifier = existing?.identifier
                ?? nozzleObject["identifier"]?.stringValue
                ?? UUID().uuidString
            let identity = NozzleIdentity(
                name: requestedName,
                userAgent: nozzleObject["user_agent"]?.stringValue,
                proxy: nozzleObject["proxy"]?.stringValue,
                headers: (nozzleObject["headers"]?.objectValue ?? [:]).compactMapValues(\.stringValue),
                blue: nozzleObject["blue"]?.boolValue ?? false,
                identifier: identifier
            )
            do {
                try nozzles.save(identity)
            } catch {
                return Wire.failure(.badArguments, message: error.localizedDescription)
            }

            let store = PageConfiguration.dataStore(
                privateBrowsing: false,
                nozzle: identity,
                blue: identity.blue
            )
            var importedCookies = 0
            for value in payload["cookies"]?.arrayValue ?? [] {
                guard let object = value.objectValue, let cookie = makeCookie(from: object) else { continue }
                await CookieJar.set(cookie, in: store)
                importedCookies += 1
            }

            var storageApplied = false
            if let session = sessions.session(forNozzle: requestedName) {
                let storage = payload["storage"]?.objectValue ?? [:]
                for (key, value) in storage["local"]?.objectValue ?? [:] {
                    if let text = value.stringValue {
                        _ = await session.storageSet("local", key: key, value: text)
                    }
                }
                for (key, value) in storage["session"]?.objectValue ?? [:] {
                    if let text = value.stringValue {
                        _ = await session.storageSet("session", key: key, value: text)
                    }
                }
                storageApplied = true
            }

            log.info("imported nozzle \(requestedName) (\(importedCookies) cookies)")
            return Wire.success([
                "applied": .bool(true),
                "nozzle": .object(nozzleJSON(identity)),
                "cookies_imported": .int(importedCookies),
                "storage_applied": .bool(storageApplied),
                "fingerprint": .string(ContentHash.hex(publicKeyData)),
            ])
        } catch {
            return Wire.failure(.archiveInvalid, message: "could not read the archive: \(error.localizedDescription)")
        }
    }

    private func makeCookie(from object: JSONObject) -> HTTPCookie? {
        guard let name = object["name"]?.stringValue,
              let value = object["value"]?.stringValue,
              let domain = object["domain"]?.stringValue
        else { return nil }
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: name,
            .value: value,
            .domain: domain,
            .path: object["path"]?.stringValue ?? "/",
        ]
        if object["secure"]?.boolValue == true { properties[.secure] = "TRUE" }
        if let expires = object["expires_at"]?.doubleValue {
            properties[.expires] = Date(timeIntervalSince1970: expires)
        }
        return HTTPCookie(properties: properties)
    }

    private func encodeJSON(_ value: JSONValue) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(value)
        data.append(0x0A)
        return data
    }

    private func signingKey() -> Curve25519.Signing.PrivateKey {
        let file = paths.keysDirectory.appendingPathComponent("id_ed25519")
        if let data = try? Data(contentsOf: file),
           let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: data)
        {
            return key
        }
        let key = Curve25519.Signing.PrivateKey()
        try? paths.createDirectories()
        try? key.rawRepresentation.write(to: file, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return key
    }

    private func parseHeader(_ raw: String) -> (name: String, value: String)? {
        guard let colon = raw.firstIndex(of: ":") else { return nil }
        let name = raw[..<colon].trimmingCharacters(in: .whitespacesAndNewlines)
        let value = raw[raw.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        return (name, value)
    }

    // MARK: - Flicker

    private func flicker(_ request: WireRequest) async -> JSONObject {
        switch requireSession(request, verb: "flicker") {
        case .failure(let response):
            return response
        case .found(let session):
            guard let url = session.webView.url ?? session.currentURL else {
                return Wire.failure(.pageFailure, message: "the session has no current URL")
            }
            let timeout = max(1, (request.options["timeout_ms"]?.doubleValue ?? 30_000) / 1000)
            let since = request.options["since"]?.stringValue
            let entry = ember.entry(forURL: url.absoluteString)

            var baseBlocks: [BeamBlock] = []
            var baseHash: String?
            var haveBase = false
            if let since {
                if let entry, entry.contentHash.hasPrefix(since) {
                    baseBlocks = entry.blocks
                    baseHash = entry.contentHash
                    haveBase = true
                } else {
                    baseHash = since
                }
            } else if let entry {
                baseBlocks = entry.blocks
                baseHash = entry.contentHash
                haveBase = true
            }

            let check = await ConditionalProbe.check(url: url, validators: session.validators)
            if case .unchanged(let kind) = check, haveBase {
                ash.append([
                    "event": .string("flicker"),
                    "session": .string(session.id),
                    "changed": .bool(false),
                    "checked": .string(kind),
                ])
                var fields = ChangeSet(
                    changes: [],
                    added: 0,
                    removed: 0,
                    changed: 0,
                    unchanged: baseBlocks.count
                ).jsonFields
                fields["session"] = .string(session.id)
                fields["url"] = .string(url.absoluteString)
                fields["changed"] = .bool(false)
                fields["since"] = baseHash.map(JSONValue.string) ?? .null
                fields["content_hash"] = .string(baseHash ?? "")
                fields["checked"] = .string(kind)
                fields["extracted"] = .bool(false)
                return Wire.success(fields)
            }

            let probe = Task { await TimingProbe.measure(url) }
            let outcome = await session.navigate(.reload, timeout: timeout)
            session.recordNetworkTiming(await probe.value)
            if let outcome, let failure = outcome.failure {
                return failureResponse(failure, timeoutSeconds: timeout)
            }
            let document = await session.extractBeam()
            let finalURL = (session.webView.url ?? url).absoluteString
            ember.store(document, url: finalURL, title: session.title, nozzle: session.nozzleName)
            let changes = Flicker.diff(old: baseBlocks, new: document.blocks)
            var fields = changes.jsonFields
            fields["session"] = .string(session.id)
            fields["url"] = .string(finalURL)
            fields["changed"] = .bool(!changes.isEmpty)
            fields["since"] = baseHash.map(JSONValue.string) ?? .null
            fields["content_hash"] = .string(document.contentHash)
            fields["checked"] = .string(check.state)
            fields["extracted"] = .bool(true)
            if !haveBase {
                fields["note"] = .string("no base snapshot for this hash; the whole beam is returned as additions")
            }
            ash.append([
                "event": .string("flicker"),
                "session": .string(session.id),
                "changed": .bool(!changes.isEmpty),
                "added": .int(changes.added),
                "removed": .int(changes.removed),
                "modified": .int(changes.changed),
            ])
            return Wire.success(fields)
        }
    }

    // MARK: - Ash

    private func ashCommand(_ request: WireRequest) async -> JSONObject {
        let action = request.arguments.first ?? "tail"
        switch action {
        case "tail":
            ash.flush()
            let limit = max(0, request.options["lines"]?.intValue ?? 50)
            let session = request.options["session"]?.stringValue
            let events = AshReader.events(in: paths.ashLog, session: session)
            let window = Array(events.suffix(limit))
            return Wire.success([
                "events": .array(window.map(JSONValue.object)),
                "count": .int(window.count),
                "total": .int(events.count),
                "path": .string(paths.ashLog.path),
            ])
        case "stats":
            ash.flush()
            let events = AshReader.events(in: paths.ashLog, session: request.options["session"]?.stringValue)
            return Wire.success([
                "stats": .object(AshReader.stats(events).jsonObject),
                "path": .string(paths.ashLog.path),
            ])
        case "replay":
            return await ashReplay(request)
        default:
            return Wire.failure(.badArguments, message: "unknown ash action '\(action)'", hint: "bt ash tail|stats|replay")
        }
    }

    private func ashReplay(_ request: WireRequest) async -> JSONObject {
        guard let sessionID = request.arguments.dropFirst().first ?? request.options["session"]?.stringValue else {
            return Wire.failure(.badArguments, message: "ash replay needs a session id", hint: "bt ash tail")
        }
        ash.flush()
        let events = AshReader.events(in: paths.ashLog, session: sessionID)
        guard !events.isEmpty else {
            return Wire.failure(.notFound, message: "no ash events for session \(sessionID)", hint: "bt ash tail")
        }
        let plan = AshReader.replayPlan(events: events, session: sessionID)
        guard !plan.isEmpty else {
            return Wire.failure(.notFound, message: "session \(sessionID) has nothing replayable")
        }
        if request.options["dry"]?.boolValue == true {
            return Wire.success([
                "applied": .bool(false),
                "source_session": .string(sessionID),
                "steps": .array(plan.map { .object($0.jsonObject) }),
            ])
        }

        var current: String?
        var executed = 0
        for step in plan {
            var options = step.options
            if let nozzle = request.options["nozzle"]?.stringValue {
                options["nozzle"] = .string(nozzle)
            }
            var arguments = step.arguments
            if step.verb == "ignite" {
                let response = await ignite(WireRequest(verb: "ignite", arguments: arguments, options: options))
                guard Wire.isOK(response), let id = response["session"]?.stringValue else {
                    return replayFailure(response, session: sessionID, step: executed + 1, verb: step.verb)
                }
                current = id
            } else {
                guard let current else {
                    return Wire.failure(.internalError, message: "replay lost its session")
                }
                arguments.insert(current, at: 0)
                let response = await dispatch(WireRequest(verb: step.verb, arguments: arguments, options: options).object)
                guard Wire.isOK(response) else {
                    return replayFailure(response, session: sessionID, step: executed + 1, verb: step.verb)
                }
            }
            executed += 1
        }

        if let current {
            _ = snuff(WireRequest(verb: "snuff", arguments: [current]))
        }
        log.info("ash replay \(sessionID): \(executed) step(s)")
        return Wire.success([
            "applied": .bool(true),
            "source_session": .string(sessionID),
            "session": current.map(JSONValue.string) ?? .null,
            "replayed": .int(executed),
            "steps": .array(plan.map { .object($0.jsonObject) }),
        ])
    }

    private func replayFailure(_ response: JSONObject, session: String, step: Int, verb: String) -> JSONObject {
        let fields: JSONObject = [
            "source_session": .string(session),
            "replay_step": .int(step),
            "replay_verb": .string(verb),
        ]
        if let error = Wire.error(from: response) {
            return Wire.failure(error, fields: fields)
        }
        return Wire.failure(.internalError, message: "replay step failed without an error", fields: fields)
    }

    // MARK: - Quench / Thaw

    private func quenchCommand(_ request: WireRequest) async -> JSONObject {
        let action = request.arguments.first ?? ""
        if action == "list" {
            let summaries = quench.list()
            return Wire.success([
                "quenched": .array(summaries.map { .object($0.jsonObject) }),
                "count": .int(summaries.count),
                "path": .string(paths.quenchedDirectory.path),
            ])
        }
        if action == "drop" || request.options["drop"]?.boolValue == true {
            let name = request.arguments.count >= 2
                ? request.arguments[1]
                : (request.options["name"]?.stringValue ?? "")
            guard !name.isEmpty else {
                return Wire.failure(.badArguments, message: "quench drop needs a name", hint: "bt quench list")
            }
            let dry = request.options["dry"]?.boolValue ?? false
            if !dry, request.options["yes"]?.boolValue != true {
                return Wire.failure(
                    .policyRefused,
                    message: "quench drop is destructive and needs --yes",
                    hint: "bt quench drop \(name) --yes"
                )
            }
            let exists = quench.exists(name)
            if !dry { _ = quench.drop(name) }
            return Wire.success([
                "applied": .bool(!dry),
                "name": .string(name),
                "removed": .bool(exists),
                "dry": .bool(dry),
            ])
        }

        switch requireSession(request, verb: "quench") {
        case .failure(let response):
            return response
        case .found(let session):
            guard !session.blue else {
                return Wire.failure(
                    .policyRefused,
                    message: "a blue-flame session cannot be quenched",
                    hint: "blue flame leaves no trace by design"
                )
            }
            let name = request.options["as"]?.stringValue ?? session.id
            let capture = await session.captureQuench()
            let history = session.historySnapshot()
            let snapshot = QuenchSnapshot(
                name: name,
                session: session.id,
                url: (session.webView.url ?? session.currentURL)?.absoluteString ?? "",
                title: session.title,
                html: capture.html,
                controls: capture.controls,
                scrollX: capture.scrollX,
                scrollY: capture.scrollY,
                history: history.urls,
                historyIndex: history.index,
                nozzle: session.nozzleName,
                blue: session.blue
            )
            do {
                let file = try quench.save(snapshot)
                let keep = request.options["keep"]?.boolValue ?? false
                if !keep { _ = sessions.snuff(id: session.id) }
                ash.append([
                    "event": .string("quench"),
                    "session": .string(session.id),
                    "name": .string(name),
                    "url": .string(snapshot.url),
                ])
                return Wire.success([
                    "applied": .bool(true),
                    "name": .string(name),
                    "session": .string(session.id),
                    "path": .string(file.path),
                    "url": .string(snapshot.url),
                    "title": .string(snapshot.title),
                    "controls": .int(snapshot.controls.count),
                    "history": .int(snapshot.history.count),
                    "kept": .bool(keep),
                ])
            } catch {
                return Wire.failure(.internalError, message: error.localizedDescription)
            }
        }
    }

    private func thaw(_ request: WireRequest) async -> JSONObject {
        guard let name = request.arguments.first ?? request.options["name"]?.stringValue else {
            return Wire.failure(.badArguments, message: "thaw needs a quench name", hint: "bt quench list")
        }
        guard let snapshot = quench.load(name) else {
            return Wire.failure(.notFound, message: "no quench named '\(name)'", hint: "bt quench list")
        }
        guard !snapshot.blue else {
            return Wire.failure(.policyRefused, message: "a blue-flame snapshot cannot be thawed")
        }
        guard let url = Self.normalizeURL(snapshot.url) else {
            return Wire.failure(.quenchInvalid, message: "the snapshot has no usable URL")
        }

        let nozzleName = request.options["nozzle"]?.stringValue ?? snapshot.nozzle
        let resolved: ResolvedNozzle
        do {
            resolved = try resolveNozzle(
                WireRequest(verb: "thaw", arguments: [], options: ["nozzle": .string(nozzleName)]),
                defaults: [:]
            )
        } catch {
            return Wire.failure(.badArguments, message: error.localizedDescription)
        }

        // A thaw restores from disk; it never touches the network.
        let network: NetworkTiming? = nil
        await contentRules.prepare(blockAds: configStore.config.blockAds)
        let outcome = await sessions.ignite(
            url: url,
            privateBrowsing: false,
            blockAds: configStore.config.blockAds,
            contentRules: contentRules,
            preheat: false,
            timeout: 20,
            nozzle: resolved.identity,
            nozzleName: resolved.name,
            blue: false,
            ceilings: TemperCeilings(),
            mockHTML: snapshot.html.isEmpty ? nil : snapshot.html
        )
        if let failure = outcome.failure {
            _ = sessions.snuff(id: outcome.sessionID)
            return failureResponse(failure, timeoutSeconds: 20)
        }
        guard let session = sessions.session(id: outcome.sessionID) else {
            return Wire.failure(.internalError, message: "the thawed session vanished")
        }
        session.recordNetworkTiming(network)
        await session.applyQuenchState(snapshot)
        ash.append([
            "event": .string("thaw"),
            "session": .string(session.id),
            "name": .string(name),
            "url": .string(snapshot.url),
        ])
        return Wire.success([
            "session": .string(session.id),
            "name": .string(name),
            "url": .string(snapshot.url),
            "title": .string(session.title),
            "controls": .int(snapshot.controls.count),
            "history": .int(snapshot.history.count),
            "nozzle": .string(resolved.name),
        ])
    }

    // MARK: - Gauge / Fetch / Flame

    private func gauge() -> JSONObject {
        let summaries = sessions.summaries()
        let rss = SystemMetrics.residentBytes()
        var wouldRefuse: [JSONObject] = []
        for session in sessions.allSessions where !session.ceilings.isEmpty {
            if let ceiling = session.ceilings.rssBytes, rss > ceiling {
                wouldRefuse.append([
                    "session": .string(session.id),
                    "metric": .string("rss"),
                    "value": .int(rss),
                    "ceiling": .int(ceiling),
                ])
            }
        }
        return Wire.success([
            "sessions": .array(summaries.map { .object($0) }),
            "session_count": .int(sessions.count),
            "queue": .object([
                "active": .int(requestQueue.activeCount),
                "depth": .int(requestQueue.depth),
                "limit": .int(requestQueue.limit),
            ]),
            "rss_bytes": .int(rss),
            "ember_bytes": .int(ember.totalBytes),
            "ember_entries": .int(ember.count),
            "host_rate_ms": .double(configStore.config.hostRateMs),
            "max_concurrency": .int(configStore.config.maxConcurrency),
            "quenched": .int(quench.list().count),
            "temper": .object([
                "defaults": .object([
                    "rss_bytes": .int(configStore.config.temperRssBytes),
                    "cpu_percent": .double(configStore.config.temperCpuPercent),
                    "wall_seconds": .double(configStore.config.temperWallSeconds),
                ]),
                "would_refuse": .array(wouldRefuse.map { .object($0) }),
            ]),
        ])
    }

    private func fetchCommand(_ request: WireRequest) async -> JSONObject {
        guard let raw = request.arguments.first ?? request.options["url"]?.stringValue else {
            return Wire.failure(
                .badArguments,
                message: "fetch needs a URL",
                hint: "bt fetch https://example.com/file.zip --to ./file.zip"
            )
        }
        guard let url = Self.normalizeURL(raw) else {
            return Wire.failure(.badArguments, message: "not an http(s) URL: \(raw)")
        }
        guard let destination = request.options["to"]?.stringValue, !destination.isEmpty else {
            return Wire.failure(.badArguments, message: "fetch needs --to <path>")
        }
        let target = URL(fileURLWithPath: destination)
        let force = request.options["force"]?.boolValue ?? false
        if FileManager.default.fileExists(atPath: target.path), !force {
            return Wire.failure(.policyRefused, message: "refusing to overwrite \(target.path)", hint: "pass --force")
        }

        let resolved: ResolvedNozzle
        do {
            resolved = try resolveNozzle(request, defaults: configStore.config.verbs["fetch"] ?? [:])
        } catch {
            return Wire.failure(.badArguments, message: error.localizedDescription)
        }

        let store = PageConfiguration.dataStore(
            privateBrowsing: false,
            nozzle: resolved.identity,
            blue: resolved.blue
        )
        let cookies = await CookieJar.all(in: store)
        var urlRequest = URLRequest(url: url)
        urlRequest.timeoutInterval = max(1, (request.options["timeout_ms"]?.doubleValue ?? 30_000) / 1000)
        if let agent = resolved.identity?.userAgent {
            urlRequest.setValue(agent, forHTTPHeaderField: "User-Agent")
        }
        if let header = CookieJar.cookieHeader(for: url, cookies: cookies) {
            urlRequest.setValue(header, forHTTPHeaderField: "Cookie")
        }
        for (name, value) in flueHeaders(request) {
            urlRequest.setValue(value, forHTTPHeaderField: name)
        }

        do {
            let (data, response) = try await URLSession.shared.data(for: urlRequest)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            try FileManager.default.createDirectory(
                at: target.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: target, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
            let sha = ContentHash.hex(data)
            ash.append([
                "event": .string("fetch"),
                "nozzle": .string(resolved.name),
                "url": .string(url.absoluteString),
                "path": .string(target.path),
                "sha256": .string(sha),
                "bytes": .int(data.count),
                "status": .int(status),
            ])
            log.info("fetch \(url.absoluteString) -> \(target.path) (\(data.count) bytes)")
            return Wire.success([
                "url": .string(url.absoluteString),
                "path": .string(target.path),
                "bytes": .int(data.count),
                "sha256": .string(sha),
                "status": .int(status),
                "nozzle": .string(resolved.name),
            ])
        } catch {
            return Wire.failure(.pageFailure, message: "fetch failed: \(error.localizedDescription)")
        }
    }

    private func flame(_ request: WireRequest) async -> JSONObject {
        switch requireSession(request, verb: "flame") {
        case .failure(let response):
            return response
        case .found(let session):
            if request.options["recheck"]?.boolValue == true,
               let url = session.webView.url ?? session.currentURL
            {
                session.recordNetworkTiming(await TimingProbe.measure(url))
            }
            return Wire.success([
                "session": .string(session.id),
                "url": .string((session.webView.url ?? session.currentURL)?.absoluteString ?? ""),
                "title": .string(session.title),
                "timing": .object(session.flameTiming.jsonObject),
            ])
        }
    }

    // MARK: - Refractory / Flue helpers

    private func refractoryFailure(
        url: URL,
        userAgent: String?,
        allow: Set<String>,
        ignoreRobots: Bool
    ) async -> JSONObject? {
        if DownloadPolicy.denied(url: url, contentType: nil, allow: allow) {
            let ext = url.pathExtension.lowercased()
            return Wire.failure(
                .downloadDenied,
                message: "refusing to download \(url.lastPathComponent)",
                hint: "pass --allow-download \(ext.isEmpty ? "<ext>" : ext) or use bt fetch"
            )
        }
        if !ignoreRobots, configStore.config.respectRobots {
            if await robots.allows(url, userAgent: userAgent) == false {
                return Wire.failure(
                    .robotsDisallowed,
                    message: "robots.txt disallows \(url.path.isEmpty ? "/" : url.path)",
                    hint: "pass --ignore-robots for a page you own"
                )
            }
        }
        if let host = url.host {
            await hostLimiter.wait(host: host)
        }
        return nil
    }

    private func downloadAllow(_ request: WireRequest) -> Set<String> {
        var allow = Set(configStore.config.downloadAllow.map { DownloadPolicy.normalizeExtension($0) })
        for value in request.options["allow_download"]?.arrayValue ?? [] {
            if let text = value.stringValue {
                allow.insert(DownloadPolicy.normalizeExtension(text))
            }
        }
        return allow
    }

    private func flueMocks(_ request: WireRequest) -> [FlueMock] {
        (request.options["mocks"]?.arrayValue ?? []).compactMap { value in
            guard let object = value.objectValue,
                  let pattern = object["pattern"]?.stringValue,
                  let path = object["path"]?.stringValue
            else { return nil }
            return FlueMock(pattern: pattern, path: path)
        }
    }

    private func flueBlocks(_ request: WireRequest) -> [String] {
        if let list = request.options["block"]?.arrayValue {
            return list.compactMap(\.stringValue)
        }
        if let single = request.options["block"]?.stringValue {
            return [single]
        }
        return []
    }

    private func flueHeaders(_ request: WireRequest) -> [String: String] {
        (request.options["headers"]?.objectValue ?? [:]).compactMapValues(\.stringValue)
    }

    private func mockHTML(for url: URL, request: WireRequest, session: TorchSession? = nil) -> String? {
        var mocks = flueMocks(request)
        if let session { mocks.append(contentsOf: session.flueMocks) }
        for mock in mocks where Flue.matches(url, pattern: mock.pattern) {
            if let text = try? String(contentsOfFile: mock.path, encoding: .utf8) {
                return text
            }
        }
        return nil
    }

    private func configureFlue(_ session: TorchSession, request: WireRequest, url: URL) async {
        session.flueMocks = flueMocks(request)
        session.flueHeaders = flueHeaders(request)
        session.downloadAllow = downloadAllow(request)
        session.ignoreRobots = request.options["ignore_robots"]?.boolValue ?? false
        for pattern in flueBlocks(request) {
            let json = Flue.blockRuleJSON(pattern: pattern)
            if await session.applyBlockRule(json) == false {
                log.warn("flue: could not compile block rule '\(pattern)'")
            }
        }
    }

    private func responseBytes(_ headers: [String: String]) -> Int {
        for (key, value) in headers where key.lowercased() == "content-length" {
            return Int(value) ?? 0
        }
        return 0
    }

    // MARK: - Helpers

    private enum SessionLookup {
        case found(TorchSession)
        case failure(JSONObject)
    }

    private struct ResolvedNozzle {
        var identity: NozzleIdentity?
        var name: String
        var blue: Bool
    }

    /// Resolve the nozzle an ignite or URL-read burns through. Named nozzles are
    /// created on first use; `default` and `none` are synthetic.
    private func resolveNozzle(_ request: WireRequest, defaults: JSONObject) throws -> ResolvedNozzle {
        let requested = request.options["nozzle"]?.stringValue
            ?? defaults["nozzle"]?.stringValue
            ?? configStore.config.defaultNozzle
        let requestedBlue = request.options["blue"]?.boolValue ?? defaults["blue"]?.boolValue

        if NozzleIdentity.syntheticNames.contains(requested) {
            return ResolvedNozzle(
                identity: nil,
                name: requested,
                blue: requestedBlue ?? (requested == "none")
            )
        }
        guard let identity = try nozzles.resolve(requested) else {
            return ResolvedNozzle(identity: nil, name: requested, blue: requestedBlue ?? false)
        }
        return ResolvedNozzle(
            identity: identity,
            name: requested,
            blue: requestedBlue ?? identity.blue
        )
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
