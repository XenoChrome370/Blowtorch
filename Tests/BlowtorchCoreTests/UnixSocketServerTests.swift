import BlowtorchCore
import BlowtorchProtocol
import Darwin
import Foundation
import XCTest
@testable import BlowtorchCore

/// Regressions for the one-request-per-connection socket contract: a response
/// larger than the kernel socket buffer must arrive in full, and a single
/// connection must never receive another connection's reply.
final class UnixSocketServerTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlowtorchSocketTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    func testLargeResponseIsNotTruncated() throws {
        let payload = String(repeating: "x", count: 200_000)
        let (server, path) = try startServer { _ in
            Wire.success(["payload": .string(payload)])
        }
        defer { server.stop() }

        let response = try roundTrip(path: path, request: ["verb": .string("ping")])
        XCTAssertEqual(response["payload"]?.stringValue?.count, payload.count)
    }

    func testConcurrentConnectionsKeepTheirOwnResponses() throws {
        let (server, path) = try startServer { request in
            Wire.success([
                "id": request["id"] ?? .null,
                "verb": request["verb"] ?? .null,
            ])
        }
        defer { server.stop() }

        let lock = NSLock()
        var failures: [String] = []
        var responses = 0
        DispatchQueue.concurrentPerform(iterations: 12) { index in
            do {
                let id = "request-\(index)"
                let result = try roundTrip(
                    path: path,
                    request: [
                        "id": .string(id),
                        "verb": .string("echo-\(index)"),
                    ]
                )
                lock.lock()
                if result["id"]?.stringValue != id || result["verb"]?.stringValue != "echo-\(index)" {
                    failures.append("\(index): \(result)")
                }
                responses += 1
                lock.unlock()
            } catch {
                lock.lock()
                failures.append("\(index): \(error)")
                lock.unlock()
            }
        }

        XCTAssertEqual(responses, 12)
        XCTAssertTrue(failures.isEmpty, "interleaved responses: \(failures)")
    }

    func testOversizedRequestIsRefused() throws {
        let limit = 64 * 1024
        let (server, path) = try startServer(maxRequestBytes: limit) { _ in
            Wire.success(["unexpected": .bool(true)])
        }
        defer { server.stop() }

        let huge = String(repeating: "x", count: limit + 1)
        let request: [String: JSONValue] = [
            "verb": .string("ping"),
            "args": .array([.string(huge)]),
        ]
        let response = try roundTrip(path: path, request: request)
        XCTAssertEqual(response["ok"]?.boolValue, false)
        XCTAssertEqual(response["error"]?["code"]?.stringValue, ErrorCode.badArguments.rawValue)
    }

    // MARK: - Helpers

    private func startServer(
        maxRequestBytes: Int = UnixSocketServer.defaultMaxRequestBytes,
        handler: @escaping UnixSocketServer.Handler
    ) throws -> (UnixSocketServer, String) {
        // Unix socket paths are limited to 104 bytes; /tmp plus a short UUID fits.
        let path = "/tmp/bt-sock-\(UUID().uuidString.prefix(8))"
        let server = UnixSocketServer(
            path: path,
            log: TorchLog(url: directory.appendingPathComponent("test.log")),
            maxRequestBytes: maxRequestBytes
        )
        server.handler = handler
        try server.start()
        return (server, path)
    }

    private func roundTrip(path: String, request: [String: JSONValue]) throws -> JSONObject {
        let line = try NDJSON.encodeLine(request)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }

        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        // A refused oversized request closes the peer while this side may still
        // be writing; bound that write so the regression test cannot hang.
        var sendTimeout = timeval(tv_sec: 2, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout, socklen_t(MemoryLayout<timeval>.size))

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

        line.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < line.count {
                let written = write(fd, base.advanced(by: offset), line.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0, errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
        _ = shutdown(fd, SHUT_WR)

        var response = Data()
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = recv(fd, &chunk, chunk.count, 0)
            if count > 0 {
                response.append(contentsOf: chunk.prefix(count))
            } else if count < 0, errno == EINTR {
                continue
            } else {
                break
            }
        }
        return try NDJSON.decodeLine(response)
    }
}
