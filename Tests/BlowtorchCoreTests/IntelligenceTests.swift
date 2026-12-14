import BlowtorchProtocol
import XCTest
@testable import BlowtorchCore

private func block(
    _ id: String,
    role: String,
    name: String,
    text: String = "",
    form: String? = nil,
    required: Bool? = nil,
    sensitive: Bool? = nil,
    validity: String? = nil,
    missing: Bool? = nil,
    filled: Bool? = nil,
    message: String? = nil,
    inputType: String? = nil
) -> BeamBlock {
    BeamBlock(
        id: id,
        key: id,
        role: role,
        text: text.isEmpty ? name : text,
        name: name,
        inputType: inputType,
        required: required,
        sensitive: sensitive,
        formKey: form,
        validity: validity,
        validationMessage: message,
        filled: filled,
        missing: missing
    )
}

final class SemanticLocatorTests: XCTestCase {
    private var document: BeamDocument {
        BeamDocument(
            blocks: [
                block("b1", role: "button", name: "Sign in"),
                block("b2", role: "button", name: "Sign in"),
                block("b3", role: "button", name: "Sign out"),
                block("b4", role: "link", name: "Help", text: "Help"),
                block("b5", role: "textbox", name: "Email", inputType: "email"),
                block("b6", role: "select", name: "Country"),
            ],
            contentHash: "hash"
        )
    }

    func testExactMatchResolvesUniqueTarget() {
        let resolution = SemanticLocator.resolve(
            SemanticQuery(role: "button", name: "Sign out"),
            in: document
        )
        XCTAssertEqual(resolution.resolved?.id, "b3")
        XCTAssertFalse(resolution.ambiguous)
        XCTAssertEqual(resolution.selectedBy, "exact")
    }

    func testDuplicateExactMatchesAreAmbiguous() {
        let resolution = SemanticLocator.resolve(
            SemanticQuery(role: "button", name: "Sign in"),
            in: document
        )
        XCTAssertNil(resolution.resolved)
        XCTAssertTrue(resolution.ambiguous)
        XCTAssertEqual(resolution.candidates.map(\.block.id), ["b1", "b2"])
    }

    func testRoleAliasesNormalize() {
        let textbox = SemanticLocator.resolve(
            SemanticQuery(role: "textfield", name: "Email"),
            in: document
        )
        XCTAssertEqual(textbox.resolved?.id, "b5")
        let combo = SemanticLocator.resolve(
            SemanticQuery(role: "combobox", name: "Country"),
            in: document
        )
        XCTAssertEqual(combo.resolved?.id, "b6")
    }

    func testFuzzyIsExplicitAndLabelled() {
        let exactOnly = SemanticLocator.resolve(
            SemanticQuery(role: "link", name: "Hel"),
            in: document
        )
        XCTAssertNil(exactOnly.resolved)
        XCTAssertFalse(exactOnly.nearMisses.isEmpty)

        let fuzzy = SemanticLocator.resolve(
            SemanticQuery(role: "link", name: "Hel", fuzzy: true),
            in: document
        )
        XCTAssertEqual(fuzzy.resolved?.id, "b4")
        XCTAssertEqual(fuzzy.selectedBy, "fuzzy")
    }

    func testNthExplicitlyDisambiguates() {
        let resolution = SemanticLocator.resolve(
            SemanticQuery(role: "button", name: "Sign in", nth: 1),
            in: document
        )
        XCTAssertEqual(resolution.resolved?.id, "b2")
        XCTAssertEqual(resolution.selectedBy, "nth")
        XCTAssertTrue(resolution.ambiguous)
    }

    func testMissingTargetReturnsNoResolution() {
        let resolution = SemanticLocator.resolve(
            SemanticQuery(role: "button", name: "Nothing like this"),
            in: document
        )
        XCTAssertNil(resolution.resolved)
        XCTAssertFalse(resolution.ambiguous)
    }
}

final class FormSummaryTests: XCTestCase {
    func testSummarizesMissingRequiredInvalidAndSensitiveFields() {
        let document = BeamDocument(
            blocks: [
                block(
                    "b1", role: "textbox", name: "Email", form: "f0",
                    required: true, validity: "invalid", missing: true, filled: false,
                    message: "Fill out this field", inputType: "email"
                ),
                block(
                    "b2", role: "textbox", name: "Password", form: "f0",
                    required: true, sensitive: true, validity: "invalid", missing: true,
                    filled: false, message: "Fill out this field", inputType: "password"
                ),
                block("b3", role: "button", name: "Log in", form: "f0").withSubmit(),
                block("b4", role: "textbox", name: "Search"),
            ],
            contentHash: "hash",
            forms: [RawForm(key: "f0", id: "login", name: "login", action: "/login", method: "post")]
        )
        let report = FormSummarizer.summarize(document)
        XCTAssertEqual(report.formCount, 1)
        XCTAssertEqual(report.unboundFields.map(\.block), ["b4"])
        let form = report.forms[0]
        XCTAssertEqual(form.name, "login")
        XCTAssertEqual(form.fields.map(\.block), ["b1", "b2"])
        XCTAssertEqual(form.missingRequired, ["b1", "b2"])
        XCTAssertEqual(form.submitControls.map(\.id), ["b3"])
        XCTAssertFalse(form.valid)
        XCTAssertFalse(form.submittable)
        XCTAssertTrue(form.fields[1].sensitive)

        // Form output carries no field values, only presence/state.
        let text = try! JSONEncoder().encode(JSONValue.object(form.jsonObject)).base64EncodedString()
        let decoded = String(data: Data(base64Encoded: text)!, encoding: .utf8) ?? ""
        XCTAssertFalse(decoded.contains("hunter2"))
        XCTAssertFalse(decoded.contains("\"value\""))
    }

    func testValidFormIsSubmittable() {
        let document = BeamDocument(
            blocks: [
                block("b1", role: "textbox", name: "Email", form: "f0", required: true, validity: "valid", filled: true),
                block("b2", role: "button", name: "Send", form: "f0").withSubmit(),
            ],
            contentHash: "hash",
            forms: [RawForm(key: "f0")]
        )
        let form = FormSummarizer.summarize(document).forms[0]
        XCTAssertTrue(form.valid)
        XCTAssertTrue(form.submittable)
        XCTAssertTrue(form.missingRequired.isEmpty)
    }
}

private extension BeamBlock {
    func withSubmit() -> BeamBlock {
        var copy = self
        copy.submit = true
        return copy
    }
}

final class MonitorConditionTests: XCTestCase {
    private let baseline = MonitorBaseline(
        blocks: [
            block("b1", role: "paragraph", name: "Ready"),
            block("b2", role: "checkbox", name: "Agree"),
        ],
        contentHash: "old",
        url: "https://example.com",
        title: "Example"
    )

    func testTextAppears() {
        let current = BeamDocument(
            blocks: [block("b1", role: "paragraph", name: "Order confirmed")],
            contentHash: "new"
        )
        let match = MonitorConditionEvaluator.evaluate(
            .text("confirmed"), current: current,
            url: baseline.url, title: baseline.title, baseline: baseline
        )
        XCTAssertEqual(match?.reason, "text")
        XCTAssertEqual(match?.block, "b1")
    }

    func testTextDisappears() {
        let current = BeamDocument(blocks: [], contentHash: "new")
        XCTAssertNotNil(MonitorConditionEvaluator.evaluate(
            .gone("Ready"), current: current,
            url: baseline.url, title: baseline.title, baseline: baseline
        ))
    }

    func testChangedBlockIncludesState() {
        var changed = block("b2", role: "checkbox", name: "Agree")
        changed.checked = true
        let current = BeamDocument(
            blocks: [block("b1", role: "paragraph", name: "Ready"), changed],
            contentHash: "new"
        )
        let match = MonitorConditionEvaluator.evaluate(
            .changed(block: "b2"), current: current,
            url: baseline.url, title: baseline.title, baseline: baseline
        )
        XCTAssertEqual(match?.reason, "changed")
        XCTAssertEqual(match?.before, MonitorConditionEvaluator.fingerprint(baseline.blocks[1]))
    }

    func testUnchangedBlockDoesNotMatch() {
        let current = BeamDocument(blocks: baseline.blocks, contentHash: "old")
        XCTAssertNil(MonitorConditionEvaluator.evaluate(
            .changed(block: "b2"), current: current,
            url: baseline.url, title: baseline.title, baseline: baseline
        ))
        XCTAssertNil(MonitorConditionEvaluator.evaluate(
            .anyChange, current: current,
            url: baseline.url, title: baseline.title, baseline: baseline
        ))
    }

    func testAnyChangeSeesStateWithoutTextChange() {
        var checked = block("b2", role: "checkbox", name: "Agree")
        checked.checked = true
        let current = BeamDocument(
            blocks: [baseline.blocks[0], checked],
            contentHash: baseline.contentHash
        )
        XCTAssertNotNil(MonitorConditionEvaluator.evaluate(
            .anyChange, current: current,
            url: baseline.url, title: baseline.title, baseline: baseline
        ))
    }

    func testURLAndTitleConditions() {
        let current = BeamDocument(blocks: [], contentHash: "new")
        XCTAssertNotNil(MonitorConditionEvaluator.evaluate(
            .url("https://example.com/done"), current: current,
            url: "https://example.com/done", title: "Done", baseline: baseline
        ))
        XCTAssertNotNil(MonitorConditionEvaluator.evaluate(
            .title("done"), current: current,
            url: baseline.url, title: "Order Done", baseline: baseline
        ))
    }
}

final class CollectionTests: XCTestCase {
    func testDeduplicationKeepsFirstOrigin() {
        var first = CollectedPage(
            url: "https://a.test", status: "ok", contentHash: "h", text: "Same page"
        )
        var second = CollectedPage(
            url: "https://b.test", status: "ok", contentHash: "h", text: "Same   page"
        )
        var dedupe = CollectionDeduplicator()
        dedupe.mark(&first)
        dedupe.mark(&second)
        XCTAssertNil(first.duplicateOf)
        XCTAssertEqual(second.duplicateOf, "https://a.test")
    }

    func testFailedPageIsNotDeduplicated() {
        var failed = CollectedPage(url: "https://a.test", status: "error", text: "")
        var dedupe = CollectionDeduplicator()
        dedupe.mark(&failed)
        XCTAssertNil(failed.duplicateOf)
    }

    func testTextIsBoundedAndNormalized() {
        let blocks = [
            block("b1", role: "paragraph", name: "One   two"),
            block("b2", role: "paragraph", name: "Three"),
        ]
        let full = CollectionText.text(from: blocks, maxChars: 100)
        XCTAssertEqual(full.text, "One two\nThree")
        XCTAssertFalse(full.truncated)
        let short = CollectionText.text(from: blocks, maxChars: 5)
        XCTAssertEqual(short.text, "One t")
        XCTAssertTrue(short.truncated)
    }
}

final class ApprovalStoreTests: XCTestCase {
    private func makeStore() -> (ApprovalStore, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ApprovalStoreTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return (ApprovalStore(directory: root, ttlSeconds: 60), root)
    }

    func testApproveConsumeAndReplayPrevention() throws {
        let (store, _) = makeStore()
        let target = ApprovalTarget(action: "click", block: "b12", name: "Sign in")
        let record = try store.create(
            session: "4f2a",
            action: target.action,
            target: target.label,
            targetHash: ApprovalStore.targetHash(action: target.action, target: target.signature)
        )
        XCTAssertEqual(record.status, .pending)
        _ = try store.decide(record.id, approved: true)
        _ = try store.consume(
            record.id,
            session: "4f2a",
            action: target.action,
            targetHash: ApprovalStore.targetHash(action: target.action, target: target.signature)
        )
        XCTAssertThrowsError(try store.consume(
            record.id,
            session: "4f2a",
            action: target.action,
            targetHash: ApprovalStore.targetHash(action: target.action, target: target.signature)
        )) { error in
            XCTAssertEqual(error as? ApprovalError, .wrongStatus(record.id, .consumed))
        }
    }

    func testExpiryAndScopeMismatchAreRefused() throws {
        let (store, _) = makeStore()
        let target = "click block b1 \"Go\""
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let record = try store.create(
            session: "s1",
            action: "click",
            target: target,
            ttlSeconds: 10,
            now: now
        )
        XCTAssertThrowsError(try store.decide(record.id, approved: true, now: now.addingTimeInterval(11))) { error in
            XCTAssertEqual(error as? ApprovalError, .expired(record.id))
        }

        let fresh = try store.create(session: "s1", action: "click", target: target, ttlSeconds: 60, now: now)
        _ = try store.decide(fresh.id, approved: true, now: now)
        XCTAssertThrowsError(try store.consume(
            fresh.id,
            session: "s2",
            action: "click",
            targetHash: ApprovalStore.targetHash(action: "click", target: "other"),
            now: now
        )) { error in
            XCTAssertEqual(error as? ApprovalError, .mismatch(fresh.id))
        }
    }

    func testRejectCannotBeConsumedAndInvalidIDsAreRejected() throws {
        let (store, _) = makeStore()
        let record = try store.create(session: "s", action: "upload", target: "file")
        _ = try store.reject(record.id, note: "no")
        XCTAssertThrowsError(try store.consume(
            record.id,
            session: "s",
            action: "upload",
            targetHash: ApprovalStore.targetHash(action: "upload", target: "file")
        ))
        XCTAssertThrowsError(try store.load("../escape")) { error in
            XCTAssertEqual(error as? ApprovalError, .invalidID("../escape"))
        }
    }
}

final class SiteMemoryStoreTests: XCTestCase {
    private func makeStore(maxEntries: Int = 16) -> SiteMemoryStore {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SiteMemoryTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return SiteMemoryStore(directory: root, maxEntriesPerDomain: maxEntries, ttlSeconds: 60)
    }

    func testLearnSeparatesDomainsAndStripsQuerySecrets() {
        let store = makeStore()
        let page = BeamDocument(
            blocks: [
                block("b1", role: "link", name: "Account").withHref("https://example.com/account?token=secret"),
                block("b2", role: "textbox", name: "Password", sensitive: true, inputType: "password"),
            ],
            contentHash: "h",
            forms: [RawForm(key: "f0", name: "login")]
        )
        store.learn(host: "example.com", blocks: page.blocks, forms: page.forms)
        store.learn(host: "other.example", blocks: [block("b1", role: "button", name: "Go")], forms: [])

        let domain = store.load(host: "example.com")
        XCTAssertEqual(domain?.entries.count, 3)
        let link = domain?.entries.first { $0.role == "link" }
        XCTAssertEqual(link?.href, "https://example.com/account")
        XCTAssertFalse(domain?.entries.contains { $0.name == "secret" } == true)
        XCTAssertEqual(store.load(host: "other.example")?.entries.count, 1)
        XCTAssertEqual(store.list().map(\.host), ["example.com", "other.example"])
    }

    func testSuggestAndTTLExpiry() {
        let store = makeStore()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        store.learn(
            host: "example.com",
            blocks: [block("b1", role: "button", name: "Sign in")],
            forms: [],
            now: now
        )
        XCTAssertEqual(
            store.suggest(host: "example.com", role: "button", name: "sign in", fuzzy: false, now: now).count,
            1
        )
        XCTAssertTrue(store.suggest(
            host: "example.com",
            role: "button",
            name: "sign in",
            fuzzy: false,
            now: now.addingTimeInterval(61)
        ).isEmpty)
        XCTAssertNil(store.load(host: "example.com", now: now.addingTimeInterval(61)))
    }

    func testForgetAndBoundedEntries() {
        let store = makeStore(maxEntries: 2)
        for index in 0..<5 {
            store.learn(
                host: "example.com",
                blocks: [block("b\(index)", role: "button", name: "Button \(index)")],
                forms: []
            )
        }
        XCTAssertEqual(store.load(host: "example.com")?.entries.count, 2)
        XCTAssertTrue(store.forget(host: "example.com"))
        XCTAssertNil(store.load(host: "example.com"))
        store.learn(host: "a.test", blocks: [block("b1", role: "button", name: "A")], forms: [])
        store.learn(host: "b.test", blocks: [block("b1", role: "button", name: "B")], forms: [])
        XCTAssertEqual(store.forgetAll(), 2)
        XCTAssertEqual(store.count, 0)
    }
}

private extension BeamBlock {
    func withHref(_ href: String) -> BeamBlock {
        var copy = self
        copy.href = href
        return copy
    }
}

final class BeamCompatibilityTests: XCTestCase {
    func testOldBeamAndEmberJSONDecodeWithDefaults() throws {
        let oldBlock = """
        {"id":"b1","key":"k0","role":"paragraph","text":"Old","name":"","level":null,
         "href":null,"value":null,"options":[]}
        """
        let json = """
        {"blocks":[\(oldBlock)],"contentHash":"abc","html":"<html></html>"}
        """
        let document = try JSONDecoder().decode(BeamDocument.self, from: Data(json.utf8))
        XCTAssertEqual(document.blocks.count, 1)
        XCTAssertTrue(document.forms.isEmpty)

        let entryJSON = """
        {"url":"https://example.com","title":"Old","contentHash":"abc",
         "storedAt":1700000000,"html":"<html></html>","blocks":[\(oldBlock)],"bytes":10}
        """
        let entry = try JSONDecoder().decode(EmberEntry.self, from: Data(entryJSON.utf8))
        XCTAssertEqual(entry.blocks.count, 1)
        XCTAssertTrue(entry.forms.isEmpty)
    }
}
