import BlowtorchProtocol
import Darwin
import BlowtorchClient
import Foundation

/// `bt watch` is a read-only terminal view of what the torch is aimed at. It
/// polls `read` and repaints the beam with block ids in the gutter, marking the
/// block addressed by the last action.
enum Watch {
    static func run(_ invocation: Invocation, client: DaemonClient, format: OutputFormat) -> Int32 {
        guard let session = invocation.arguments.first else {
            writeStderr("usage: bt watch <id> [--interval 2s]\n")
            return ExitCode.usage.rawValue
        }
        let interval = invocation.value("--interval").flatMap(ArgumentParser.parseDuration) ?? 2
        let isTTY = isatty(STDOUT_FILENO) != 0 && !invocation.global.noColor

        while true {
            let request = WireRequest(
                verb: "read",
                arguments: [session],
                options: ["max": .int(400)]
            )
            do {
                let response = try client.send(request)
                guard Wire.isOK(response) else {
                    if let error = Wire.error(from: response) {
                        writeStderr("bt: \(error.message)\n")
                        return error.exitCode.rawValue
                    }
                    return ExitCode.pageFailure.rawValue
                }
                if format.isMachine {
                    if let line = try? NDJSON.encodeLineString(response) {
                        writeStdout(line)
                    }
                } else {
                    render(response, clear: isTTY)
                }
            } catch let error as WireError {
                writeStderr("bt: \(error.message)\n")
                return error.exitCode.rawValue
            } catch {
                writeStderr("bt: \(error.localizedDescription)\n")
                return ExitCode.daemonUnavailable.rawValue
            }
            Thread.sleep(forTimeInterval: interval)
        }
    }

    private static func render(_ response: JSONObject, clear: Bool) {
        var lines: [String] = []
        if clear { lines.append("\u{1B}[2J\u{1B}[H") }
        let title = response["title"]?.stringValue ?? ""
        let url = response["url"]?.stringValue ?? ""
        lines.append("session \(response["session"]?.stringValue ?? "?")  \(title)")
        lines.append(url)
        lines.append(String(repeating: "─", count: 72))
        let lastAction = response["last_action_block"]?.stringValue
        for value in response["blocks"]?.arrayValue ?? [] {
            guard let block = value.objectValue else { continue }
            let id = block["id"]?.stringValue ?? "?"
            let role = block["role"]?.stringValue ?? ""
            var text = block["text"]?.stringValue ?? ""
            if text.isEmpty { text = block["name"]?.stringValue ?? "" }
            if let href = block["href"]?.stringValue, !href.isEmpty { text += "  \(href)" }
            let marker = (lastAction == id) ? "▶" : " "
            lines.append("\(marker) \(id.padding(toLength: 5, withPad: " ", startingAt: 0)) \(role.padding(toLength: 10, withPad: " ", startingAt: 0)) \(text)")
        }
        lines.append(String(repeating: "─", count: 72))
        lines.append("\(response["total_blocks"]?.intValue ?? 0) block(s); Ctrl-C to stop")
        writeStdout(lines.joined(separator: "\n"))
    }

    private static func writeStdout(_ text: String) {
        FileHandle.standardOutput.write(Data(text.utf8))
        if !text.hasSuffix("\n") { FileHandle.standardOutput.write(Data([0x0A])) }
    }

    private static func writeStderr(_ text: String) {
        FileHandle.standardError.write(Data(text.utf8))
    }
}
