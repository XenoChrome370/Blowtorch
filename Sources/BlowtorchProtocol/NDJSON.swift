import Foundation

public enum NDJSONError: Error, Equatable, Sendable {
    case emptyLine
    case notAnObject
    case invalidUTF8
}

/// Newline-delimited JSON. Every daemon exchange is exactly one JSON object on
/// one line, encoded with sorted keys so output is byte-for-byte deterministic.
public enum NDJSON {
    public static func encodeLine(_ object: JSONObject) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(JSONValue.object(object))
        data.append(0x0A)
        return data
    }

    public static func encodeLineString(_ object: JSONObject) throws -> String {
        String(decoding: try encodeLine(object), as: UTF8.self)
    }

    public static func decodeLine(_ data: Data) throws -> JSONObject {
        var line = data
        if line.first == 0x0A { line = line.dropFirst() }
        if line.last == 0x0A { line = line.dropLast() }
        if line.last == 0x0D { line = line.dropLast() }
        guard !line.isEmpty else { throw NDJSONError.emptyLine }
        guard String(data: line, encoding: .utf8) != nil else { throw NDJSONError.invalidUTF8 }
        let value = try JSONDecoder().decode(JSONValue.self, from: line)
        guard let object = value.objectValue else { throw NDJSONError.notAnObject }
        return object
    }

    public static func decodeLine(_ string: String) throws -> JSONObject {
        try decodeLine(Data(string.utf8))
    }
}
