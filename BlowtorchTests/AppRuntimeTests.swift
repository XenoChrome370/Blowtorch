import Foundation
import XCTest
@testable import Blowtorch

final class AppRuntimeTests: XCTestCase {
    /// The hosted test target must not build browser windows or start WebKit.
    func testTestHostIsDetected() {
        XCTAssertTrue(AppRuntime.isRunningTests)
    }
}

/// Guards the compressed blocklist the app ships. A bad artifact would only
/// surface as a silent fallback to the tiny embedded list, so decode it here.
final class ContentRuleBundleTests: XCTestCase {
    func testBundledBlocklistIsCompressedAndDecodes() throws {
        let bundle = Bundle.main
        let url = bundle.url(forResource: "blocker", withExtension: "deflate", subdirectory: "Blocker")
            ?? bundle.url(forResource: "blocker", withExtension: "deflate")
        let compressed = try Data(contentsOf: XCTUnwrap(url, "bundled blocklist is missing"))
        let json = try (compressed as NSData).decompressed(using: .zlib) as Data
        let rules = try JSONSerialization.jsonObject(with: json) as? [[String: Any]]
        XCTAssertGreaterThanOrEqual(rules?.count ?? 0, 1000)
        // The compressed artifact is what keeps the app small; guard against a
        // future refresh committing it uncompressed or as a different framing.
        XCTAssertLessThan(compressed.count, json.count / 4)
    }
}
