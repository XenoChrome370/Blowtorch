import BlowtorchProtocol
import Darwin
import Foundation

public enum SocketServerError: LocalizedError {
    case socketFailed(Int32)
    case pathTooLong
    case bindFailed(Int32)
    case listenFailed(Int32)
    case chmodFailed(Int32)

    public var errorDescription: String? {
        switch self {
        case .socketFailed(let code): return "socket() failed: \(String(cString: strerror(code)))"
        case .pathTooLong: return "socket path is too long"
        case .bindFailed(let code): return "bind() failed: \(String(cString: strerror(code)))"
        case .listenFailed(let code): return "listen() failed: \(String(cString: strerror(code)))"
        case .chmodFailed(let code): return "chmod() failed: \(String(cString: strerror(code)))"
        }
    }
}

/// One request per connection, one NDJSON line in each direction. The listener
/// is nonblocking; one read source per client keeps a slow page load from
/// blocking a `ping`.
public final class UnixSocketServer: @unchecked Sendable {
    public typealias Handler = @Sendable (JSONObject) async -> JSONObject

    public var handler: Handler?

    private let path: String
    private let log: TorchLog
    private let queue = DispatchQueue(label: "app.blowtorch.socket")

    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var connections: [Int32: Connection] = [:]
    private var isStopping = false

    private final class Connection {
        let fd: Int32
        var buffer = Data()
        var source: DispatchSourceRead?

        init(fd: Int32) {
            self.fd = fd
        }
    }

    public init(path: String, log: TorchLog) {
        self.path = path
        self.log = log
    }

    public func start() throws {
        try queue.sync {
            guard listenFD < 0 else { return }
            isStopping = false

            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw SocketServerError.socketFailed(errno) }

            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(path.utf8)
            let capacity = MemoryLayout.size(ofValue: address.sun_path)
            guard bytes.count < capacity else {
                close(fd)
                throw SocketServerError.pathTooLong
            }
            withUnsafeMutableBytes(of: &address.sun_path) { raw in
                raw.copyBytes(from: bytes)
            }

            unlink(path)

            let bindResult = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                    Darwin.bind(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bindResult == 0 else {
                let code = errno
                close(fd)
                throw SocketServerError.bindFailed(code)
            }

            guard listen(fd, 16) == 0 else {
                let code = errno
                close(fd)
                throw SocketServerError.listenFailed(code)
            }

            guard chmod(path, 0o600) == 0 else {
                let code = errno
                close(fd)
                unlink(path)
                throw SocketServerError.chmodFailed(code)
            }

            let flags = fcntl(fd, F_GETFL, 0)
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

            listenFD = fd
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in
                self?.acceptLoop()
            }
            source.setCancelHandler {
                close(fd)
            }
            acceptSource = source
            source.resume()
        }
    }

    public func stop() {
        queue.sync {
            guard !isStopping else { return }
            isStopping = true
            acceptSource?.cancel()
            acceptSource = nil
            listenFD = -1
            unlink(path)
            let open = connections.values
            connections.removeAll()
            for connection in open {
                connection.source?.cancel()
                close(connection.fd)
            }
        }
    }

    // MARK: - Connections

    private func acceptLoop() {
        guard !isStopping else { return }
        while true {
            let client = accept(listenFD, nil, nil)
            if client < 0 { return }

            var uid = uid_t()
            var gid = gid_t()
            guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else {
                log.warn("rejected socket peer uid \(uid)")
                close(client)
                continue
            }

            var one: Int32 = 1
            _ = setsockopt(
                client,
                SOL_SOCKET,
                SO_NOSIGPIPE,
                &one,
                socklen_t(MemoryLayout<Int32>.size)
            )
            let flags = fcntl(client, F_GETFL, 0)
            _ = fcntl(client, F_SETFL, flags | O_NONBLOCK)
            serve(client)
        }
    }

    private func serve(_ fd: Int32) {
        let connection = Connection(fd: fd)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        connection.source = source
        source.setEventHandler { [weak self, weak connection] in
            guard let self, let connection else { return }
            self.read(connection)
        }
        connections[fd] = connection
        source.resume()
    }

    private func read(_ connection: Connection) {
        var chunk = [UInt8](repeating: 0, count: 8192)
        let count = recv(connection.fd, &chunk, chunk.count, 0)
        if count > 0 {
            connection.buffer.append(contentsOf: chunk.prefix(count))
        } else if count < 0, errno == EAGAIN || errno == EWOULDBLOCK {
            return
        }

        if let newline = connection.buffer.firstIndex(of: 0x0A) {
            let line = Data(connection.buffer[..<newline])
            finish(connection, line: line)
            return
        }
        if count <= 0 {
            if connection.buffer.isEmpty {
                cancel(connection)
            } else {
                finish(connection, line: connection.buffer)
            }
        }
    }

    private func finish(_ connection: Connection, line: Data) {
        let fd = connection.fd
        cancel(connection)

        let request: JSONObject
        do {
            request = try NDJSON.decodeLine(line)
        } catch {
            respond(
                fd,
                Wire.failure(.badArguments, message: "request is not a JSON object", hint: "send one NDJSON object")
            )
            return
        }

        guard let handler else {
            respond(fd, Wire.failure(.internalError, message: "daemon has no request handler"))
            return
        }

        Task { [weak self] in
            let response = await handler(request)
            self?.queue.async {
                self?.respond(fd, response)
            }
        }
    }

    private func cancel(_ connection: Connection) {
        connection.source?.cancel()
        connection.source = nil
        connections.removeValue(forKey: connection.fd)
    }

    private func respond(_ fd: Int32, _ object: JSONObject) {
        if let data = try? NDJSON.encodeLine(object) {
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var offset = 0
                while offset < data.count {
                    let written = write(fd, base.advanced(by: offset), data.count - offset)
                    if written <= 0 { break }
                    offset += written
                }
            }
        }
        close(fd)
    }
}
