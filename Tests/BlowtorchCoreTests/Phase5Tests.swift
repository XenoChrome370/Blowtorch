import BlowtorchProtocol
import XCTest
@testable import BlowtorchCore

final class FlickerTests: XCTestCase {
    private func block(_ id: String, _ text: String, role: String = "paragraph", key: String? = nil) -> BeamBlock {
        BeamBlock(id: id, key: key ?? id, role: role, text: text, name: text)
    }

    func testReportsModifiedBlockAsTokenDiff() {
        let old = [block("b1", "the price is $18"), block("b2", "In stock")]
        let new = [block("b1", "the price is $20"), block("b2", "In stock")]
        let changes = Flicker.diff(old: old, new: new)

        XCTAssertEqual(changes.unchanged, 1)
        XCTAssertEqual(changes.changed, 1)
        XCTAssertEqual(changes.added, 0)
        XCTAssertEqual(changes.removed, 0)
        let modified = changes.changes.first { $0.op == "~" }
        XCTAssertEqual(modified?.block, "b1")
        XCTAssertTrue(modified?.text.contains("{-$18-}") == true)
        XCTAssertTrue(modified?.text.contains("{+$20+}") == true)
    }

    func testReportsAddedAndRemovedBlocks() {
        // Additions: the new page has more blocks than the old one.
        let added = Flicker.diff(
            old: [block("b1", "One")],
            new: [block("b1", "One"), block("b2", "Two"), block("b3", "Three")]
        )
        XCTAssertEqual(added.added, 2)
        XCTAssertEqual(added.removed, 0)
        XCTAssertTrue(added.changes.contains { $0.op == "+" && $0.block == "b3" })

        // Removals: the new page has fewer blocks than the old one.
        let removed = Flicker.diff(
            old: [block("b1", "One"), block("b2", "Two"), block("b3", "Three")],
            new: [block("b1", "One")]
        )
        XCTAssertEqual(removed.added, 0)
        XCTAssertEqual(removed.removed, 2)
        XCTAssertTrue(removed.text.contains("- b2"))
        XCTAssertTrue(removed.text.contains("- b3"))
    }

    func testNoChangesIsEmpty() {
        let blocks = [block("b1", "Stable"), block("b2", "Also stable")]
        let changes = Flicker.diff(old: blocks, new: blocks)
        XCTAssertTrue(changes.isEmpty)
        XCTAssertEqual(changes.unchanged, 2)
    }

    func testReorderedBlocksAreUnchanged() {
        let old = [block("b1", "A"), block("b2", "B")]
        let new = [block("b9", "B"), block("b8", "A")]
        let changes = Flicker.diff(old: old, new: new)
        XCTAssertTrue(changes.isEmpty)
        XCTAssertEqual(changes.unchanged, 2)
    }

    func testSemanticStateChangesAreNotTreatedAsUnchanged() {
        let old = BeamBlock(
            id: "b1",
            key: "b1",
            role: "checkbox",
            text: "Accept",
            name: "Accept",
            required: false,
            disabled: false,
            checked: false,
            selected: false,
            expanded: false,
            pressed: false,
            validity: "valid"
        )
        var new = old
        new.required = true
        new.disabled = true
        new.checked = true
        new.selected = true
        new.expanded = true
        new.pressed = true
        new.validity = "invalid"

        let changes = Flicker.diff(old: [old], new: [new])
        XCTAssertEqual(changes.changed, 1)
        XCTAssertTrue(changes.changes.contains { $0.op == "~" })
    }

    func testValidatorsReadCaseInsensitively() {
        let validators = HttpValidators(headers: ["ETag": "\"abc\"", "Last-Modified": "Mon"])
        XCTAssertEqual(validators.etag, "\"abc\"")
        XCTAssertEqual(validators.lastModified, "Mon")
        XCTAssertEqual(validators.kind, "etag")
        XCTAssertEqual(validators.headers["If-None-Match"], "\"abc\"")
        XCTAssertEqual(validators.headers["If-Modified-Since"], "Mon")
    }
}

final class AshReaderTests: XCTestCase {
    private func events() -> [JSONObject] {
        [
            ["event": "navigate", "verb": "ignite", "session": "4f2a", "url": "https://a", "bytes": 100],
            ["event": "action", "verb": "click", "session": "4f2a", "block": "b1"],
            ["event": "action", "verb": "fill", "session": "4f2a", "block": "b2", "text": "hello"],
            ["event": "navigate", "verb": "goto", "session": "4f2a", "url": "https://b"],
            ["event": "spark", "session": "4f2a", "expression": "1 + 1", "allow_net": false],
            ["event": "fetch", "session": "other", "url": "https://c", "bytes": 50],
        ]
    }

    func testStatsCountsEveryEvent() {
        let stats = AshReader.stats(events())
        XCTAssertEqual(stats.events, 6)
        XCTAssertEqual(stats.navigations, 2)
        XCTAssertEqual(stats.actions, 2)
        XCTAssertEqual(stats.sparks, 1)
        XCTAssertEqual(stats.fetches, 1)
        XCTAssertEqual(stats.requests, 3)
        XCTAssertEqual(stats.bytes, 150)
        XCTAssertEqual(stats.sessions.count, 2)
    }

    func testReplayPlanRebuildsActionsForOneSession() {
        let plan = AshReader.replayPlan(events: events(), session: "4f2a")
        XCTAssertEqual(plan.map(\.verb), ["ignite", "click", "fill", "goto", "spark"])
        XCTAssertEqual(plan[0].arguments, ["https://a"])
        XCTAssertEqual(plan[1].arguments, ["b1"])
        XCTAssertEqual(plan[2].arguments, ["b2", "hello"])
        XCTAssertEqual(plan[3].arguments, ["https://b"])
        XCTAssertEqual(plan[4].arguments, ["1 + 1"])
    }

    func testReplayPlanStartsFromAnEventWithoutNavigate() {
        let events: [JSONObject] = [
            ["event": "action", "verb": "click", "session": "x", "block": "b1", "url": "https://start"],
        ]
        let plan = AshReader.replayPlan(events: events, session: "x")
        XCTAssertEqual(plan.first?.verb, "ignite")
        XCTAssertEqual(plan.first?.arguments, ["https://start"])
    }
}
