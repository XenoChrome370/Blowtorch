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

    let paths: BlowtorchPaths
    let log: TorchLog
    let configStore: ConfigStore
    lazy var contentRules = ContentRuleStore.shared
    let sessions = SessionManager()
    let ember: EmberStore
    let nozzles: NozzleStore
    let ash: AshLog
    let quench: QuenchStore
    let approvals: ApprovalStore
    let memory: SiteMemoryStore
    let requestQueue: RequestQueue
    let hostLimiter: HostRateLimiter
    let robots = RobotsCache.shared

    var server: UnixSocketServer?
    var idleTimer: Timer?
    var signalSources: [DispatchSourceSignal] = []
    var sessionGates: [String: SessionGate] = [:]
    var startedAt = Date()
    var lastActivity = Date()
    var isStopping = false
    var lockFD: Int32 = -1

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
        self.approvals = ApprovalStore(
            directory: paths.approvalsDirectory,
            ttlSeconds: config.config.approvalTTLSeconds
        )
        self.memory = SiteMemoryStore(
            directory: paths.memoryDirectory,
            maxEntriesPerDomain: config.config.memoryMaxEntries,
            maxBytes: config.config.memoryMaxBytes,
            ttlSeconds: config.config.memoryTTLSeconds
        )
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
        ash.flush()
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
        var heldGate: (id: String, gate: SessionGate)?
        if let request, let id = gatedSessionID(for: request) {
            let gate = sessionGates[id] ?? SessionGate()
            sessionGates[id] = gate
            await gate.acquire()
            heldGate = (id, gate)
        }
        defer {
            if let heldGate {
                heldGate.gate.release()
                if heldGate.gate.isIdle {
                    sessionGates.removeValue(forKey: heldGate.id)
                }
            }
        }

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

    /// The session a request mutates, if it names a live one. Read-only daemon
    /// verbs, session-creating verbs, and `snuff --all` do not take a gate.
    private func gatedSessionID(for request: WireRequest) -> String? {
        switch request.verb {
        case "ignite", "thaw", "collect", "ash", "fetch", "preheat",
             "ember", "damper", "tune", "ping", "ps", "assay", "calibrate", "gauge",
             "fume", "nozzle", "export-nozzle", "import-nozzle", "approvals", "approval",
             "shutdown":
            return nil
        case "snuff":
            if request.options["all"]?.boolValue == true { return nil }
        case "quench":
            let action = request.arguments.first ?? ""
            if action == "list" || action == "drop" || request.options["drop"]?.boolValue == true {
                return nil
            }
        case "memory":
            guard request.arguments.first == "learn" else { return nil }
            let candidate = request.arguments.dropFirst().first
                ?? request.options["session"]?.stringValue
            return candidate.flatMap { sessions.session(id: $0) != nil ? $0 : nil }
        default:
            break
        }

        let candidate = request.arguments.first ?? request.options["session"]?.stringValue
        guard let candidate, sessions.session(id: candidate) != nil else { return nil }
        return candidate
    }

    /// Verbs that keep a session alive for the next command are subject to that
    /// session's ceilings. Ignite and snuff are deliberately exempt.
    private static let temperedVerbs: Set<String> = [
        "read", "outline", "find", "click", "fill", "select", "press",
        "upload", "wait-for", "back", "forward", "reload", "goto", "look",
        "spark", "solder", "flicker", "flame", "cookies", "storage",
        "locate", "act", "forms", "monitor", "collect", "diagnose", "memory",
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
        if session.ceilings.rssBytes != nil, rss == nil {
            return Wire.failure(
                .internalError,
                message: "cannot enforce the RSS ceiling because daemon RSS is unavailable",
                fields: ["session": .string(sessionID), "rss_bytes": .null]
            )
        }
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

    /// Internal, not private: `ash replay` re-enters the dispatcher from
    /// `Daemon+Ash.swift` to re-run a recorded action list.
    func dispatch(_ object: JSONObject) async -> JSONObject {
        let previousActivity = lastActivity
        lastActivity = Date()
        configStore.reloadIfChanged()
        ember.maxBytes = configStore.config.emberMaxBytes
        ember.maxCount = configStore.config.emberMaxCount
        approvals.ttlSeconds = configStore.config.approvalTTLSeconds
        memory.maxEntriesPerDomain = configStore.config.memoryMaxEntries
        memory.maxBytes = configStore.config.memoryMaxBytes
        memory.ttlSeconds = configStore.config.memoryTTLSeconds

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
            return await snuff(request)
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
        case "locate":
            return await locate(request)
        case "act":
            return await act(request)
        case "forms":
            return await forms(request)
        case "monitor":
            return await monitor(request)
        case "collect":
            return await collect(request)
        case "diagnose":
            return await diagnose(request)
        case "approvals", "approval":
            return approvalCommand(request)
        case "memory":
            return await memoryCommand(request)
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
}
