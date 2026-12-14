import Foundation

/// The exit codes are part of the CLI contract. They never change inside a
/// major version.
public enum ExitCode: Int32, Sendable, CaseIterable {
    case ok = 0
    case usage = 1
    case pageFailure = 2
    case notFound = 3
    case temperCeiling = 4
    case policyRefused = 5
    case daemonUnavailable = 6
    case interrupted = 7
    case internalError = 8
}

public enum ErrorCode: String, Sendable, CaseIterable {
    case badArguments = "bad_arguments"
    case pageFailure = "page_failure"
    case notFound = "not_found"
    case blockNotFound = "block_not_found"
    case temperCeiling = "temper_ceiling"
    case policyRefused = "policy_refused"
    case daemonUnavailable = "daemon_unavailable"
    case interrupted
    case internalError = "internal_error"
    case assayFailed = "assay_failed"
    case daemonBusy = "daemon_busy"
    case timeout
    case scriptError = "script_error"
    case nozzleNotFound = "nozzle_not_found"
    case archiveInvalid = "archive_invalid"
    case downloadDenied = "download_denied"
    case robotsDisallowed = "robots_disallowed"
    case queueFull = "queue_full"
    case quenchInvalid = "quench_invalid"
    case ambiguousTarget = "ambiguous_target"
    case assertionFailed = "assertion_failed"
    case approvalRequired = "approval_required"
    case approvalInvalid = "approval_invalid"
    case memoryNotFound = "memory_not_found"

    public var exitCode: ExitCode {
        switch self {
        case .badArguments, .archiveInvalid, .quenchInvalid, .ambiguousTarget: return .usage
        case .pageFailure, .timeout, .scriptError, .assertionFailed: return .pageFailure
        case .notFound, .blockNotFound, .nozzleNotFound, .memoryNotFound: return .notFound
        case .temperCeiling: return .temperCeiling
        case .policyRefused, .daemonBusy, .downloadDenied, .robotsDisallowed, .queueFull,
             .approvalRequired, .approvalInvalid:
            return .policyRefused
        case .daemonUnavailable: return .daemonUnavailable
        case .interrupted: return .interrupted
        case .internalError, .assayFailed: return .internalError
        }
    }
}

public struct WireError: Error, Equatable, Sendable {
    public var code: ErrorCode
    public var message: String
    public var hint: String?

    public init(_ code: ErrorCode, _ message: String, hint: String? = nil) {
        self.code = code
        self.message = message
        self.hint = hint
    }

    public var exitCode: ExitCode { code.exitCode }
}

/// Builds the flat success and error objects defined by the CLI contract.
public enum Wire {
    public static func success(_ fields: JSONObject = [:]) -> JSONObject {
        var object = fields
        object["ok"] = .bool(true)
        return object
    }

    public static func failure(
        _ code: ErrorCode,
        message: String,
        hint: String? = nil,
        fields: JSONObject = [:]
    ) -> JSONObject {
        var error: JSONObject = [
            "code": .string(code.rawValue),
            "message": .string(message),
        ]
        if let hint { error["hint"] = .string(hint) }
        var object = fields
        object["ok"] = .bool(false)
        object["error"] = .object(error)
        return object
    }

    public static func failure(_ error: WireError, fields: JSONObject = [:]) -> JSONObject {
        failure(error.code, message: error.message, hint: error.hint, fields: fields)
    }

    public static func isOK(_ object: JSONObject) -> Bool {
        object["ok"]?.boolValue ?? false
    }

    public static func error(from object: JSONObject) -> WireError? {
        if isOK(object) { return nil }
        guard let payload = object["error"]?.objectValue else {
            return WireError(.internalError, "daemon returned a failure without an error object")
        }
        let rawCode = payload["code"]?.stringValue ?? ErrorCode.internalError.rawValue
        let code = ErrorCode(rawValue: rawCode) ?? .internalError
        return WireError(
            code,
            payload["message"]?.stringValue ?? "unknown error",
            hint: payload["hint"]?.stringValue
        )
    }

    /// A request is one JSON object with a verb, positional arguments, typed
    /// options, and a correlation id.
    public static func request(
        _ verb: String,
        arguments: [String] = [],
        options: JSONObject = [:],
        id: String = UUID().uuidString
    ) -> JSONObject {
        [
            "id": .string(id),
            "verb": .string(verb),
            "args": .array(arguments.map(JSONValue.string)),
            "options": .object(options),
        ]
    }
}

public struct WireRequest: Equatable, Sendable {
    public var id: String
    public var verb: String
    public var arguments: [String]
    public var options: JSONObject

    public init(
        id: String = UUID().uuidString,
        verb: String,
        arguments: [String] = [],
        options: JSONObject = [:]
    ) {
        self.id = id
        self.verb = verb
        self.arguments = arguments
        self.options = options
    }

    public init?(object: JSONObject) {
        guard let verb = object["verb"]?.stringValue, !verb.isEmpty else { return nil }
        self.id = object["id"]?.stringValue ?? UUID().uuidString
        self.verb = verb
        self.arguments = object["args"]?.arrayValue?.compactMap(\.stringValue) ?? []
        self.options = object["options"]?.objectValue ?? [:]
    }

    public var object: JSONObject {
        Wire.request(verb, arguments: arguments, options: options, id: id)
    }
}

public enum BlowtorchVersion {
    /// The CLI contract (NDJSON schema, exit codes, verb set) is frozen at 1.0.
    /// Additive verbs and fields ship in minor releases.
    public static let current = "1.1.0"
}
