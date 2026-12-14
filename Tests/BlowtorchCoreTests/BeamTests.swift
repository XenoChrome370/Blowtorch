import BlowtorchProtocol
import XCTest
@testable import BlowtorchCore

final class BeamDocumentTests: XCTestCase {
    private func document() -> BeamDocument {
        BeamDocument.assemble(
            [
                RawNode(key: "k0", role: "heading", text: "Welcome", name: "Welcome", level: 1),
                RawNode(key: "k1", role: "paragraph", text: "Hello world", name: "Hello world"),
                RawNode(
                    key: "k2",
                    role: "link",
                    text: "Read more",
                    name: "Read more",
                    href: "https://example.com/more"
                ),
                RawNode(key: "k3", role: "textbox", text: "", name: "Email", value: "a@b.c"),
                RawNode(key: "k4", role: "heading", text: "Details", name: "Details", level: 2),
                RawNode(key: "k5", role: "button", text: "Submit", name: "Submit"),
            ],
            html: "<article><h1>Welcome</h1></article>"
        )
    }

    func testAssignsStableSequentialIDs() {
        let doc = document()
        XCTAssertEqual(doc.blocks.map(\.id), ["b1", "b2", "b3", "b4", "b5", "b6"])
        XCTAssertEqual(doc.blocks.map(\.key), ["k0", "k1", "k2", "k3", "k4", "k5"])
        // A re-assemble of the same walk assigns the same ids.
        XCTAssertEqual(document().contentHash, doc.contentHash)
    }

    func testSemanticHashIncludesInteractiveState() {
        let unchecked = BeamDocument.assemble([
            RawNode(key: "checkbox", role: "checkbox", text: "", name: "Agree", checked: false),
        ])
        let checked = BeamDocument.assemble([
            RawNode(key: "checkbox", role: "checkbox", text: "", name: "Agree", checked: true),
        ])

        XCTAssertEqual(unchecked.contentHash, checked.contentHash)
        XCTAssertNotEqual(unchecked.semanticHash, checked.semanticHash)
    }

    func testWindowTruncatesAndCursorResumes() throws {
        let doc = document()
        let first = try doc.window(cursor: nil, maxBlocks: 2)
        XCTAssertTrue(first.truncated)
        XCTAssertEqual(first.totalBlocks, 6)
        XCTAssertEqual(first.blocks.map(\.id), ["b1", "b2"])
        XCTAssertEqual(first.cursor, "b2")
        XCTAssertTrue(first.markdown.contains("<!-- b1 -->"))

        let second = try doc.window(cursor: "b2", maxBlocks: 10)
        XCTAssertFalse(second.truncated)
        XCTAssertEqual(second.blocks.map(\.id), ["b3", "b4", "b5", "b6"])
        XCTAssertNil(second.cursor)
    }

    func testUnknownCursorThrows() {
        XCTAssertThrowsError(try document().window(cursor: "b99", maxBlocks: 5)) { error in
            XCTAssertEqual(error as? BeamError, .unknownCursor("b99"))
        }
    }

    func testOutlineFiltersToHeadingsAndControls() throws {
        let window = try document().outlineWindow(cursor: nil, maxBlocks: 10)
        XCTAssertEqual(window.blocks.map(\.id), ["b1", "b3", "b4", "b5", "b6"])
        XCTAssertEqual(window.totalBlocks, 5)
        XCTAssertTrue(window.outline.first?.hasPrefix("b1  h1") == true)
        XCTAssertTrue(window.outline.contains { $0.contains("https://example.com/more") })
    }

    func testFindIsLiteralAndCaseInsensitiveByDefault() throws {
        let doc = document()
        let literal = try doc.find(query: "READ", regex: false, cursor: nil, maxMatches: 10)
        XCTAssertEqual(literal.matches.map(\.id), ["b3"])
        XCTAssertEqual(literal.totalMatches, 1)
    }

    func testFindRegexAndBadPattern() throws {
        let doc = document()
        let regex = try doc.find(query: "wel+", regex: true, cursor: nil, maxMatches: 10)
        XCTAssertEqual(regex.matches.map(\.id), ["b1"])
        XCTAssertThrowsError(try doc.find(query: "(", regex: true, cursor: nil, maxMatches: 10)) { error in
            XCTAssertEqual(error as? BeamError, .badPattern("("))
        }
    }

    func testFindTruncatesAndResumes() throws {
        let doc = document()
        let first = try doc.find(query: "e", regex: false, cursor: nil, maxMatches: 2)
        XCTAssertTrue(first.truncated)
        let cursor = try XCTUnwrap(first.cursor)
        let second = try doc.find(query: "e", regex: false, cursor: cursor, maxMatches: 10)
        XCTAssertFalse(second.matches.contains { $0.id == first.matches.first?.id })
        XCTAssertEqual(first.matches.count + second.matches.count, first.totalMatches)
    }

    func testBlockRendersMarkdownAndOutline() {
        let blocks = document().blocks
        XCTAssertEqual(blocks[0].markdownBody, "# Welcome")
        XCTAssertEqual(blocks[2].markdownBody, "[Read more](https://example.com/more)")
        XCTAssertEqual(blocks[5].markdownBody, "[button] Submit")
        XCTAssertEqual(blocks[3].jsonObject["value"], .string("a@b.c"))
    }
}

final class PageScriptTests: XCTestCase {
    func testBlockIDValidation() {
        XCTAssertTrue(PageScript.isBlockID("b12"))
        XCTAssertFalse(PageScript.isBlockID("b0"))
        XCTAssertFalse(PageScript.isBlockID("12"))
        XCTAssertFalse(PageScript.isBlockID("b12x"))
        XCTAssertFalse(PageScript.isBlockID("b"))
    }

    func testQuoteEscapesControlCharacters() {
        XCTAssertEqual(PageScript.quote("a\"b"), "\"a\\\"b\"")
        XCTAssertEqual(PageScript.quote("line\nbreak"), "\"line\\nbreak\"")
    }

    func testCanonicalKeyIsCaseInsensitive() {
        XCTAssertEqual(PageScript.canonicalKey("enter"), "Enter")
        XCTAssertEqual(PageScript.canonicalKey("Escape"), "Escape")
        XCTAssertNil(PageScript.canonicalKey("F13"))
    }
}
