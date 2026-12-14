import BlowtorchProtocol
import XCTest
@testable import BlowtorchCore

@MainActor
private final class SparkEvaluationGate {
    private var resultContinuation: CheckedContinuation<Any, Never>?
    private var startedContinuation: CheckedContinuation<Void, Never>?
    private var completedContinuation: CheckedContinuation<Void, Never>?
    private var didStart = false
    private var didComplete = false

    func waitForResult() async -> Any {
        await withCheckedContinuation { continuation in
            resultContinuation = continuation
            didStart = true
            startedContinuation?.resume()
            startedContinuation = nil
        }
    }

    func waitUntilStarted() async {
        guard !didStart else { return }
        await withCheckedContinuation { startedContinuation = $0 }
    }

    func resume(with result: Any) {
        guard let resultContinuation else { return }
        self.resultContinuation = nil
        resultContinuation.resume(returning: result)
    }

    func markCompleted() {
        didComplete = true
        completedContinuation?.resume()
        completedContinuation = nil
    }

    func waitUntilCompleted() async {
        guard !didComplete else { return }
        await withCheckedContinuation { completedContinuation = $0 }
    }
}

@MainActor
private final class WeakObjectProbe {
    weak var session: AnyObject?
    weak var webView: AnyObject?

    init(session: TorchSession) {
        self.session = session
        self.webView = session.webView
    }
}

/// Regressions for remaining lifecycle defects found in the stabilization pass.
final class LifecycleRegressionTests: DaemonTestCase {
    func testGrepReadKeepsTheFullEmberEntry() async throws {
        let daemon = try makeDaemon()
        let ignite = try await igniteFixture(daemon)
        let id = try XCTUnwrap(ignite["session"]?.stringValue)
        let url = "https://fixture.test/index.html"

        let response = await daemon.dispatch(Wire.request(
            "read",
            arguments: [id],
            options: ["grep": .string("Body text")]
        ))

        XCTAssertEqual(response["ok"]?.boolValue, true, "read failed: \(response)")
        XCTAssertEqual(response["total_blocks"]?.intValue, 1)
        let entry = try XCTUnwrap(daemon.ember.entry(forURL: url))
        XCTAssertEqual(entry.blocks.count, 6, "grep replaced the cached page with its filtered window")
    }

    func testFailedURLReadTearsItsSessionDown() async throws {
        let daemon = try makeDaemon()
        let response = await daemon.dispatch(Wire.request(
            "read",
            arguments: ["https://unreachable.invalid/unreachable"],
            options: ["ignore_robots": .bool(true)]
        ))

        XCTAssertEqual(response["ok"]?.boolValue, false)
        XCTAssertEqual(
            response["error"]?["code"]?.stringValue,
            ErrorCode.pageFailure.rawValue
        )
        XCTAssertEqual(daemon.sessions.count, 0, "a failed URL read left a dead session behind")
    }

    func testRepeatedMockedSessionTeardownLeavesNoSessionReferences() async throws {
        let daemon = try makeDaemon()
        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlowtorchLifecycle-\(UUID().uuidString).html")
        try fixtureHTML.write(to: fixture, atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: fixture) }

        for cycle in 0..<20 {
            let ignite = await daemon.dispatch(Wire.request(
                "ignite",
                arguments: ["https://fixture.test/repeated"],
                options: mockOptions(fixture: fixture)
            ))
            XCTAssertEqual(ignite["ok"]?.boolValue, true, "ignite failed: \(ignite)")
            let id = try XCTUnwrap(ignite["session"]?.stringValue)
            let session = try XCTUnwrap(daemon.sessions.session(id: id))
            XCTAssertEqual(session.summary["rss_bytes"], .null)
            XCTAssertEqual(session.summary["physical_footprint_bytes"], .null)

            let snuff = await daemon.dispatch(Wire.request("snuff", arguments: [id]))

            XCTAssertEqual(snuff["ok"]?.boolValue, true, "snuff failed: \(snuff)")
            XCTAssertEqual(snuff["pages_surviving"]?.intValue, 0)
            XCTAssertEqual(daemon.sessions.count, 0)
            if cycle == 0 || cycle == 4 || cycle == 9 || cycle == 19 {
                XCTAssertEqual(daemon.sessions.count, 0)
            }
        }
    }

    func testSparkNormalCompletionCancelsTimeoutRace() async throws {
        let daemon = try makeDaemon()
        let ignite = try await igniteFixture(daemon)
        let id = try XCTUnwrap(ignite["session"]?.stringValue)
        let session = try XCTUnwrap(daemon.sessions.session(id: id))

        let outcome = await session.spark("1 + 1", allowNet: false, timeout: 30)

        XCTAssertFalse(outcome.timedOut)
        XCTAssertEqual(outcome.type, "number")
        XCTAssertEqual(session.sparkRaces.count, 0)
    }

    func testSparkTimeoutReturnsBeforePendingEvaluationCompletes() async throws {
        let daemon = try makeDaemon()
        let ignite = try await igniteFixture(daemon)
        let id = try XCTUnwrap(ignite["session"]?.stringValue)
        let session = try XCTUnwrap(daemon.sessions.session(id: id))
        let gate = SparkEvaluationGate()
        session.sparkJavaScriptEvaluator = { _, _ in
            let result = await gate.waitForResult()
            gate.markCompleted()
            return result
        }

        let sparkTask = Task { @MainActor in
            await session.spark("1 + 1", allowNet: false, timeout: 0.02)
        }
        await gate.waitUntilStarted()
        let outcome = await sparkTask.value

        XCTAssertTrue(outcome.timedOut)
        XCTAssertEqual(outcome.type, "timeout")
        XCTAssertEqual(outcome.error, "spark exceeded 20 ms")
        XCTAssertEqual(session.sparkRaces.count, 0)
        gate.resume(with: "{\"type\":\"number\",\"value\":2}")
        await gate.waitUntilCompleted()
        XCTAssertEqual(session.sparkRaces.count, 0)
    }

    func testTimedOutSparkSessionCanBeSnuffedWhileEvaluationRemainsPending() async throws {
        let daemon = try makeDaemon()
        let ignite = try await igniteFixture(daemon)
        let id = try XCTUnwrap(ignite["session"]?.stringValue)
        var session: TorchSession? = try XCTUnwrap(daemon.sessions.session(id: id))
        let lifetime = WeakObjectProbe(session: try XCTUnwrap(session))
        let gate = SparkEvaluationGate()
        session?.sparkJavaScriptEvaluator = { _, _ in
            let result = await gate.waitForResult()
            gate.markCompleted()
            return result
        }

        let sparkTask = Task { @MainActor [weak session] in
            guard let session else {
                return SparkOutcome(value: .null, type: "cancelled", durationMs: 0)
            }
            return await session.spark("1 + 1", allowNet: false, timeout: 0.02)
        }
        await gate.waitUntilStarted()
        let outcome = await sparkTask.value

        XCTAssertTrue(outcome.timedOut)
        XCTAssertEqual(outcome.type, "timeout")
        XCTAssertEqual(outcome.error, "spark exceeded 20 ms")
        XCTAssertNotNil(daemon.sessions.snuff(id: id))
        XCTAssertNil(daemon.sessions.session(id: id))
        session = nil
        XCTAssertNil(lifetime.session)
        XCTAssertNotNil(lifetime.webView, "the pending evaluator should retain only the WebView")
        gate.resume(with: "{\"type\":\"number\",\"value\":2}")
        await gate.waitUntilCompleted()
        XCTAssertNil(lifetime.session)
    }

    func testSparkRaceCancellationIsExactlyOnce() async {
        let gate = SparkEvaluationGate()
        var retainedRace: SparkRace?
        var finishCount = 0
        let outcome = await withCheckedContinuation { (continuation: CheckedContinuation<SparkOutcome, Never>) in
            let race = SparkRace(continuation: continuation)
            race.onFinish = { finishCount += 1 }
            race.start(
                timeout: 300,
                evaluate: {
                    _ = await gate.waitForResult()
                    gate.markCompleted()
                    return SparkOutcome(value: .null, type: "late", durationMs: 500, timedOut: false)
                },
                timeoutOutcome: {
                    SparkOutcome(value: .null, type: "timeout", durationMs: 300000, timedOut: true)
                }
            )
            retainedRace = race
            Task { @MainActor in
                await gate.waitUntilStarted()
                race.cancel()
            }
        }

        XCTAssertEqual(outcome.type, "cancelled")
        XCTAssertFalse(outcome.timedOut)
        XCTAssertEqual(finishCount, 1)
        gate.resume(with: NSNull())
        await gate.waitUntilCompleted()
        XCTAssertTrue(retainedRace?.isFinished == true)
        XCTAssertEqual(finishCount, 1)
    }

    func testSessionTeardownDuringPendingSparkReleasesSession() async throws {
        let daemon = try makeDaemon()
        let ignite = try await igniteFixture(daemon)
        let id = try XCTUnwrap(ignite["session"]?.stringValue)
        var session: TorchSession? = try XCTUnwrap(daemon.sessions.session(id: id))
        let lifetime = WeakObjectProbe(session: try XCTUnwrap(session))
        let gate = SparkEvaluationGate()
        session?.sparkJavaScriptEvaluator = { _, _ in
            let result = await gate.waitForResult()
            gate.markCompleted()
            return result
        }

        let sparkTask = Task { @MainActor [weak session] in
            guard let session else {
                return SparkOutcome(value: .null, type: "cancelled", durationMs: 0)
            }
            return await session.spark("1 + 1", allowNet: false, timeout: 300)
        }
        await gate.waitUntilStarted()
        XCTAssertNotNil(daemon.sessions.snuff(id: id))
        XCTAssertNil(daemon.sessions.session(id: id))
        session = nil
        let outcome = await sparkTask.value

        XCTAssertEqual(outcome.type, "cancelled")
        XCTAssertNil(lifetime.session)
        XCTAssertNotNil(lifetime.webView, "the pending evaluator should retain only the WebView")
        gate.resume(with: "{\"type\":\"number\",\"value\":2}")
        await gate.waitUntilCompleted()
        XCTAssertNil(lifetime.session, "late WebKit completion must not retain the session")
    }

    func testRepeatedSparkTimeoutsLeaveNoPendingRaces() async throws {
        let daemon = try makeDaemon()
        let ignite = try await igniteFixture(daemon)
        let id = try XCTUnwrap(ignite["session"]?.stringValue)
        let session = try XCTUnwrap(daemon.sessions.session(id: id))

        for _ in 0..<5 {
            let gate = SparkEvaluationGate()
            session.sparkJavaScriptEvaluator = { _, _ in
                let result = await gate.waitForResult()
                gate.markCompleted()
                return result
            }
            let sparkTask = Task { @MainActor in
                await session.spark("1 + 1", allowNet: false, timeout: 0.02)
            }
            await gate.waitUntilStarted()
            let outcome = await sparkTask.value
            XCTAssertTrue(outcome.timedOut)
            XCTAssertEqual(session.sparkRaces.count, 0)
            gate.resume(with: "{\"type\":\"number\",\"value\":2}")
            await gate.waitUntilCompleted()
        }
        XCTAssertEqual(session.sparkRaces.count, 0)
    }
}

@MainActor
final class SessionGateTests: XCTestCase {
    func testConcurrentAcquiresRunOneAtATime() async {
        let gate = SessionGate()
        var active = 0
        var maxActive = 0
        var completed = 0

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask { @MainActor in
                    await gate.acquire()
                    active += 1
                    maxActive = max(maxActive, active)
                    try? await Task.sleep(nanoseconds: 5_000_000)
                    active -= 1
                    completed += 1
                    gate.release()
                }
            }
        }

        XCTAssertEqual(maxActive, 1)
        XCTAssertEqual(completed, 8)
        XCTAssertTrue(gate.isIdle)
    }
}
