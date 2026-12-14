import BlowtorchProtocol
import Darwin
import Foundation

public enum ClientError: Error, Equatable, Sendable {
    case connect(Int32)
    case write(Int32)
    case read(Int32)
    case timeout
    case malformed(String)
    case daemonMissing(String)

    public var message: String {
        switch self {
        case .connect(let code): return "could not connect to the daemon: \(String(cString: strerror(code)))"
        case .write(let code): return "could not write to the daemon: \(String(cString: strerror(code)))"
        case .read(let code): return "could not read from the daemon: \(String(cString: strerror(code)))"
        case .timeout: return "the daemon did not answer before the timeout"
        case .malformed(let text): return "malformed daemon response: \(text)"
        case .daemonMissing(let text): return text
        }
    }
}

extension ClientError: LocalizedError {
    public var errorDescription: String? { message }
}

public enum UnixSocketClient {
    /// Matches the daemon's response cap: a malformed or hostile peer cannot
    /// grow the client's receive buffer without bound.
    private static let maxResponseBytes = 64 * 1024 * 1024

    public static func send(
        path: String,
        object: JSONObject,
        timeout: TimeInterval
    ) throws -> JSONObject {
        let line = try NDJSON.encodeLine(object)
        let request = Data(line)
        let boundedTimeout = min(max(timeout, 0.05), 86_400)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ClientError.connect(errno) }
        defer { close(fd) }

        var noSigPipe: Int32 = 1
        _ = setsockopt(
            fd,
            SOL_SOCKET,
            SO_NOSIGPIPE,
            &noSigPipe,
            socklen_t(MemoryLayout<Int32>.size)
        )

        var tv = timeval()
        tv.tv_sec = Int(boundedTimeout)
        tv.tv_usec = Int32((boundedTimeout - Double(tv.tv_sec)) * 1_000_000)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < capacity else { throw ClientError.connect(ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
        }

        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                connect(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { throw ClientError.connect(errno) }

        try request.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < request.count {
                let written = write(fd, base.advanced(by: offset), request.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw ClientError.write(errno)
                }
                if written == 0 { throw ClientError.write(EPIPE) }
                offset += written
            }
        }

        var response = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            if let newline = response.firstIndex(of: 0x0A) {
                return try NDJSON.decodeLine(Data(response[..<newline]))
            }
            let count = recv(fd, &chunk, chunk.count, 0)
            if count > 0 {
                response.append(contentsOf: chunk.prefix(count))
                guard response.count <= maxResponseBytes else {
                    throw ClientError.malformed("daemon response exceeds \(maxResponseBytes) bytes")
                }
            } else if count == 0 {
                guard !response.isEmpty else {
                    throw ClientError.malformed("daemon closed the socket without a response")
                }
                return try NDJSON.decodeLine(response)
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                throw ClientError.timeout
            } else {
                throw ClientError.read(errno)
            }
        }
    }
}

public enum DaemonLauncher {
    public static func locate(
        executable: URL? = Bundle.main.executableURL,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        applicationDirectories: [URL]? = nil
    ) -> URL? {
        var candidates: [URL] = []
        if let override = environment["BLOWTORCH_DAEMON"], !override.isEmpty {
            candidates.append(URL(fileURLWithPath: override))
        }
        if let executable {
            let directory = executable.deletingLastPathComponent()
            candidates.append(directory.appendingPathComponent("blowtorchd"))
            candidates.append(directory.appendingPathComponent("blowtorchd.app/Contents/MacOS/blowtorchd"))
            candidates.append(directory.appendingPathComponent("../blowtorchd.app/Contents/MacOS/blowtorchd").standardizedFileURL)
            candidates.append(directory.appendingPathComponent("../Resources/blowtorchd").standardizedFileURL)
        }
        // Keep the background app bundle out of Applications; search its
        // standard support location as well as legacy Applications installs.
        for directory in applicationDirectories ?? installedApplicationDirectories(environment: environment) {
            candidates.append(directory.appendingPathComponent("blowtorchd.app/Contents/MacOS/blowtorchd"))
        }
        if let path = environment["PATH"] {
            for directory in path.split(separator: ":") {
                candidates.append(URL(fileURLWithPath: String(directory)).appendingPathComponent("blowtorchd"))
            }
        }
        for candidate in candidates {
            if FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    private static func installedApplicationDirectories(
        environment: [String: String]
    ) -> [URL] {
        var directories: [URL] = []
        if let home = environment["HOME"], !home.isEmpty {
            let homeURL = URL(fileURLWithPath: home)
            directories.append(
                homeURL
                    .appendingPathComponent("Library/Application Support/Blowtorch", isDirectory: true)
            )
            directories.append(homeURL.appendingPathComponent("Applications"))
        } else {
            let homeURL = FileManager.default.homeDirectoryForCurrentUser
            directories.append(
                homeURL
                    .appendingPathComponent("Library/Application Support/Blowtorch", isDirectory: true)
            )
            directories.append(homeURL.appendingPathComponent("Applications"))
        }
        directories.append(URL(fileURLWithPath: "/Applications"))
        return directories
    }

    public static func start(
        paths: BlowtorchPaths,
        timeout: TimeInterval = 6
    ) throws -> JSONObject {
        let boundedTimeout = min(max(timeout, 0.1), 86_400)
        if let response = try? ping(paths: paths, timeout: 0.5) {
            return response
        }
        guard let daemon = locate() else {
            throw ClientError.daemonMissing(
                "blowtorchd was not found next to bt, inside an installed blowtorchd.app, or on PATH (set BLOWTORCH_DAEMON=/path/to/blowtorchd)"
            )
        }
        try paths.createDirectories()
        if !FileManager.default.fileExists(atPath: paths.log.path) {
            FileManager.default.createFile(
                atPath: paths.log.path,
                contents: nil,
                attributes: [.posixPermissions: 0o600]
            )
        }
        let logHandle = try FileHandle(forWritingTo: paths.log)
        try logHandle.seekToEnd()

        let process = Process()
        process.executableURL = daemon
        process.standardOutput = logHandle
        process.standardError = logHandle
        var environment = ProcessInfo.processInfo.environment
        environment[BlowtorchPaths.environmentKey] = paths.root.path
        process.environment = environment
        try process.run()

        let deadline = Date().addingTimeInterval(boundedTimeout)
        while Date() < deadline {
            if let response = try? ping(paths: paths, timeout: 0.5) {
                return response
            }
            if !process.isRunning {
                // Two clients can race to spawn a daemon. The loser exits while
                // the winner still owns the lock and is finishing startup, so
                // wait briefly for that daemon before calling this a failure.
                let grace = min(deadline, Date().addingTimeInterval(2.5))
                while Date() < grace {
                    if let response = try? ping(paths: paths, timeout: 0.25) {
                        return response
                    }
                    Thread.sleep(forTimeInterval: 0.05)
                }
                throw ClientError.daemonMissing(
                    "blowtorchd exited during startup (status \(process.terminationStatus)); see \(paths.log.path)"
                )
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        throw ClientError.daemonMissing(
            "blowtorchd did not answer within \(Int(boundedTimeout))s; see \(paths.log.path)"
        )
    }

    public static func ping(paths: BlowtorchPaths, timeout: TimeInterval) throws -> JSONObject {
        try UnixSocketClient.send(
            path: paths.socket.path,
            object: Wire.request("ping"),
            timeout: timeout
        )
    }
}

public struct DaemonClient {
    public let paths: BlowtorchPaths
    public let timeout: TimeInterval

    public init(paths: BlowtorchPaths, timeout: TimeInterval = 8) {
        self.paths = paths
        self.timeout = min(max(timeout, 0.05), 86_400)
    }

    public func send(_ request: WireRequest, autoStart: Bool = true) throws -> JSONObject {
        do {
            return try UnixSocketClient.send(path: paths.socket.path, object: request.object, timeout: timeout)
        } catch let error as ClientError {
            guard autoStart, case .connect = error else { throw map(error) }
            do {
                _ = try DaemonLauncher.start(paths: paths)
            } catch let startError as ClientError {
                throw map(startError)
            } catch {
                throw WireError(.daemonUnavailable, error.localizedDescription, hint: "bt logs")
            }
            do {
                return try UnixSocketClient.send(path: paths.socket.path, object: request.object, timeout: timeout)
            } catch let retryError as ClientError {
                throw map(retryError)
            } catch {
                throw WireError(.daemonUnavailable, error.localizedDescription, hint: "bt logs")
            }
        }
    }

    public func ensureStarted() throws -> JSONObject {
        if let response = try? DaemonLauncher.ping(paths: paths, timeout: 0.5) {
            return response
        }
        do {
            return try DaemonLauncher.start(paths: paths)
        } catch let error as ClientError {
            throw map(error)
        } catch {
            throw WireError(.daemonUnavailable, error.localizedDescription, hint: "bt logs")
        }
    }

    public func ping(autoStart: Bool = true) throws -> JSONObject {
        try send(WireRequest(verb: "ping"), autoStart: autoStart)
    }

    public func shutdown() throws -> JSONObject {
        try send(WireRequest(verb: "shutdown"), autoStart: false)
    }

    private func map(_ error: ClientError) -> WireError {
        if case .timeout = error {
            return WireError(
                .timeout,
                "client timed out after \(Int(timeout))s waiting for the daemon",
                hint: "the navigation deadline may still be running; raise --timeout or check bt logs"
            )
        }
        return WireError(
            .daemonUnavailable,
            error.message,
            hint: "bt up, or inspect \(paths.log.path)"
        )
    }
}
