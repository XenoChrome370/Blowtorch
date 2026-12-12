import Foundation
import WebKit

/// New-tab page. The document is `Resources/StartPage/index.html`, next to the
/// mark images, so it can be opened in a browser. The app fills in the search
/// engine and private flag, then writes that copy beside the marks.
enum StartPage {
    /// Cmd-click and middle-click. The rest of the message is a query or URL.
    static let newTabPrefix = "__blowtorch_tab__"

    /// Cache folder the page is allowed to read: HTML and the copied marks.
    static var directory: URL { workingDirectory }

    /// Install the start page into `webView` (file URL + relative images).
    @MainActor
    static func load(into webView: WKWebView, searchEngineName: String, isPrivate: Bool) {
        let file = prepare(searchEngineName: searchEngineName, isPrivate: isPrivate)
        webView.loadFileURL(file, allowingReadAccessTo: directory)
    }

    /// Write `normal.html` or `private.html` when the engine or the source file changes.
    /// A new tab is the most common action, so the unchanged path does no reads:
    /// it checks the stamp and returns before rendering.
    @MainActor
    @discardableResult
    static func prepare(searchEngineName: String, isPrivate: Bool) -> URL {
        let filename = isPrivate ? "private.html" : "normal.html"
        let file = workingDirectory.appendingPathComponent(filename)
        let stamp = pageStamp(engine: searchEngineName, isPrivate: isPrivate)
        if stamps[filename] == stamp, FileManager.default.fileExists(atPath: file.path) {
            return file
        }
        let html: String
        if stamps[filename] == stamp, let cached = rendered[filename] {
            // The staged file vanished but the rendered page has not changed.
            html = cached
        } else if let fresh = render(engine: searchEngineName, isPrivate: isPrivate) {
            html = fresh
            rendered[filename] = fresh
        } else {
            return bundledPage ?? file
        }
        do {
            try html.write(to: file, atomically: true, encoding: .utf8)
            stamps[filename] = stamp
        } catch {
            stamps[filename] = nil
        }
        return file
    }

    nonisolated static func isResourceURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "file" else { return false }
        let path = url.path
        return path.contains("/StartPage/") || path.hasSuffix("/StartPage")
    }

    // MARK: - Staging

    private static let workingDirectory: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Blowtorch/StartPage", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        stageMarks(into: base)
        try? FileManager.default.removeItem(at: base.appendingPathComponent("icons", isDirectory: true))
        return base
    }()

    private static var stamps: [String: String] = [:]
    /// Last rendered page per filename, so an invalidated stamp does not force a
    /// second read of the bundled source before it is written out again.
    private static var rendered: [String: String] = [:]

    /// Placeholder in `index.html`. Replaced when the page is written for a tab.
    private static let defaultConfig = #"{"engine":"the web","private":false}"#
    private static let defaultLabel = "Search the web, or type an address"

    private static var bundledPage: URL? {
        if let url = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "StartPage") {
            return url
        }
        return Bundle.main.resourceURL?.appendingPathComponent("StartPage/index.html")
    }

    private static func stageMarks(into directory: URL) {
        let fm = FileManager.default
        for name in ["mark-dark.png", "mark-light.png"] {
            let dest = directory.appendingPathComponent(name)
            let bundled = Bundle.main.url(
                forResource: String(name.dropLast(4)),
                withExtension: "png",
                subdirectory: "StartPage"
            ) ?? Bundle.main.resourceURL?.appendingPathComponent("StartPage/\(name)")
            guard let bundled, fm.fileExists(atPath: bundled.path) else { continue }
            let bundledSize = (try? fm.attributesOfItem(atPath: bundled.path)[.size] as? NSNumber)?.intValue
            let destSize = (try? fm.attributesOfItem(atPath: dest.path)[.size] as? NSNumber)?.intValue
            if destSize == bundledSize { continue }
            try? fm.removeItem(at: dest)
            try? fm.copyItem(at: bundled, to: dest)
        }
    }

    private static func pageStamp(engine: String, isPrivate: Bool) -> String {
        let source = bundledPage.map(fileStamp) ?? "0"
        return [engine, isPrivate ? "p" : "n", source].joined(separator: "\n")
    }

    private static func fileStamp(_ url: URL) -> String {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber
        else { return "0" }
        let modified = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(size.intValue)-\(Int(modified))"
    }

    private static func render(engine: String, isPrivate: Bool) -> String? {
        guard let url = bundledPage, let source = try? String(contentsOf: url, encoding: .utf8) else {
            return nil
        }
        let config = #"{"engine":"\#(jsString(engine))","private":\#(isPrivate ? "true" : "false")}"#
        let label = "Search \(html(engine)), or type an address"
        return source
            .replacingOccurrences(of: defaultConfig, with: config)
            .replacingOccurrences(of: defaultLabel, with: label)
    }

    private static func jsString(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "<", with: "\\u003c")
    }

    private static func html(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
