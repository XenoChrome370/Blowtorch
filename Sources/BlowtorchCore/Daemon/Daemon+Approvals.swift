import AppKit
import BlowtorchProtocol
import CryptoKit
import Darwin
import Foundation
import WebKit

/// Human approval requests, decisions, and consumption.
extension Daemon {
    struct ApprovalGate {
        var failure: JSONObject?
        var consumed: ApprovalRecord?
    }

    /// Enforce an explicit policy or an explicit request. The mechanism never
    /// guesses that an action is dangerous from its label. `approval_actions`
    /// and `--require-approval` are the only triggers.
    func approvalGate(
        request: WireRequest,
        session: TorchSession,
        target: ApprovalTarget
    ) -> ApprovalGate {
        let explicit = request.options["require_approval"]?.boolValue == true
            || (request.options["approval_reason"]?.stringValue?.isEmpty == false)
        let policy = configStore.config.approvalActions
            .map { $0.lowercased() }
            .contains(target.action.lowercased())
        let keywordHit = target.name.map { name in
            configStore.config.approvalKeywords.contains { keyword in
                !keyword.isEmpty && name.range(of: keyword, options: .caseInsensitive) != nil
            }
        } ?? false
        let needsApproval = explicit || policy || keywordHit
        let approvalID = request.options["approval_id"]?.stringValue
        let targetHash = ApprovalStore.targetHash(action: target.action, target: target.signature)

        if let approvalID, !approvalID.isEmpty {
            do {
                let record = try approvals.consume(
                    approvalID,
                    session: session.id,
                    action: target.action,
                    targetHash: targetHash
                )
                ash.append([
                    "event": .string("approval"),
                    "status": .string("consumed"),
                    "approval_id": .string(record.id),
                    "session": .string(session.id),
                    "action": .string(target.action),
                    "target": .string(target.label),
                ])
                return ApprovalGate(failure: nil, consumed: record)
            } catch let error as ApprovalError {
                return ApprovalGate(
                    failure: Wire.failure(
                        .approvalInvalid,
                        message: error.localizedDescription,
                        hint: "bt approvals list",
                        fields: ["approval_id": .string(approvalID)]
                    )
                )
            } catch {
                return ApprovalGate(
                    failure: Wire.failure(.approvalInvalid, message: error.localizedDescription)
                )
            }
        }

        guard needsApproval else { return ApprovalGate() }

        do {
            let reason = request.options["approval_reason"]?.stringValue
            let record = try approvals.create(
                session: session.id,
                action: target.action,
                target: target.label,
                targetHash: targetHash,
                reason: reason
            )
            ash.append([
                "event": .string("approval_request"),
                "approval_id": .string(record.id),
                "session": .string(session.id),
                "action": .string(target.action),
                "target": .string(target.label),
            ])
            return ApprovalGate(
                failure: Wire.failure(
                    .approvalRequired,
                    message: "this action needs human approval",
                    hint: "a person must run: bt approvals approve \(record.id)",
                    fields: [
                        "approval_id": .string(record.id),
                        "approval": .object(record.jsonObject),
                        "session": .string(session.id),
                        "action": .string(target.action),
                        "target": .string(target.label),
                    ]
                )
            )
        } catch {
            return ApprovalGate(
                failure: Wire.failure(.internalError, message: "could not create an approval: \(error.localizedDescription)")
            )
        }
    }

    func approvalCommand(_ request: WireRequest) -> JSONObject {
        let action = request.arguments.first ?? "list"
        switch action {
        case "list":
            let includeExpired = request.options["all"]?.boolValue ?? false
            var records = approvals.list(includeExpired: includeExpired)
            if let status = request.options["status"]?.stringValue,
               let wanted = ApprovalStatus(rawValue: status) {
                records = records.filter { $0.status == wanted }
            }
            return Wire.success([
                "approvals": .array(records.map { .object($0.jsonObject) }),
                "count": .int(records.count),
                "pending": .int(records.filter { $0.status == .pending && !$0.isExpired() }.count),
                "path": .string(paths.approvalsDirectory.path),
            ])
        case "show":
            guard let id = request.arguments.dropFirst().first else {
                return Wire.failure(.badArguments, message: "approvals show needs an id", hint: "bt approvals list")
            }
            do {
                return Wire.success(["approval": .object(try approvals.load(id).jsonObject)])
            } catch {
                return approvalError(error, id: id)
            }
        case "approve", "reject":
            guard let id = request.arguments.dropFirst().first else {
                return Wire.failure(.badArguments, message: "approvals \(action) needs an id", hint: "bt approvals list")
            }
            do {
                let record = try approvals.decide(
                    id,
                    approved: action == "approve",
                    note: request.options["note"]?.stringValue
                )
                ash.append([
                    "event": .string("approval"),
                    "status": .string(record.status.rawValue),
                    "approval_id": .string(record.id),
                    "session": .string(record.session),
                    "action": .string(record.action),
                    "target": .string(record.target),
                ])
                return Wire.success([
                    "applied": .bool(true),
                    "approval": .object(record.jsonObject),
                ])
            } catch {
                return approvalError(error, id: id)
            }
        case "drop":
            guard let id = request.arguments.dropFirst().first else {
                return Wire.failure(.badArguments, message: "approvals drop needs an id", hint: "bt approvals list")
            }
            if request.options["yes"]?.boolValue != true {
                return Wire.failure(
                    .policyRefused,
                    message: "dropping an approval record needs --yes",
                    hint: "bt approvals drop \(id) --yes"
                )
            }
            return Wire.success([
                "applied": .bool(true),
                "approval_id": .string(id),
                "removed": .bool(approvals.drop(id)),
            ])
        default:
            return Wire.failure(
                .badArguments,
                message: "unknown approvals action '\(action)'",
                hint: "bt approvals list|show|approve|reject|drop"
            )
        }
    }

    func approvalError(_ error: Error, id: String) -> JSONObject {
        if let approval = error as? ApprovalError {
            let code: ErrorCode
            switch approval {
            case .notFound: code = .notFound
            default: code = .approvalInvalid
            }
            return Wire.failure(
                code,
                message: approval.localizedDescription,
                hint: "bt approvals list",
                fields: ["approval_id": .string(id)]
            )
        }
        return Wire.failure(.internalError, message: error.localizedDescription)
    }
}
