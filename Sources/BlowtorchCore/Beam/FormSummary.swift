import BlowtorchProtocol
import Foundation

/// Structured form state derived from the same beam as `read`/`outline`. The
/// summary never carries field values, so a password or token cannot leak
/// through a normal form inspection.
public struct FormFieldSummary: Equatable, Sendable {
    public var block: String
    public var role: String
    public var name: String
    public var label: String?
    public var placeholder: String?
    public var inputType: String?
    public var required: Bool
    public var filled: Bool?
    public var missing: Bool
    public var validity: String?
    public var validationMessage: String?
    public var sensitive: Bool
    public var disabled: Bool
    public var options: [String]

    public var jsonObject: JSONObject {
        var object: JSONObject = [
            "block": .string(block),
            "role": .string(role),
            "name": .string(name),
            "required": .bool(required),
            "missing": .bool(missing),
            "sensitive": .bool(sensitive),
            "disabled": .bool(disabled),
        ]
        if let label, !label.isEmpty { object["label"] = .string(label) }
        if let placeholder, !placeholder.isEmpty { object["placeholder"] = .string(placeholder) }
        if let inputType, !inputType.isEmpty { object["input_type"] = .string(inputType) }
        if let filled { object["filled"] = .bool(filled) }
        if let validity { object["validity"] = .string(validity) }
        if let validationMessage, !validationMessage.isEmpty {
            object["validation_message"] = .string(validationMessage)
        }
        if !options.isEmpty { object["options"] = .array(options.map(JSONValue.string)) }
        return object
    }
}

public struct FormErrorSummary: Equatable, Sendable {
    public var block: String
    public var field: String
    public var message: String

    public var jsonObject: JSONObject {
        [
            "block": .string(block),
            "field": .string(field),
            "message": .string(message),
        ]
    }
}

public struct FormSummary: Equatable, Sendable {
    public var key: String
    public var id: String?
    public var name: String?
    public var action: String?
    public var method: String?
    public var fields: [FormFieldSummary]
    public var submitControls: [BeamBlock]
    public var missingRequired: [String]
    public var errors: [FormErrorSummary]
    public var valid: Bool
    public var submittable: Bool

    public var jsonObject: JSONObject {
        var object: JSONObject = [
            "key": .string(key),
            "fields": .array(fields.map { .object($0.jsonObject) }),
            "submit_controls": .array(submitControls.map { block in
                .object([
                    "block": .string(block.id),
                    "name": .string(block.name.isEmpty ? block.text : block.name),
                    "disabled": .bool(block.disabled ?? false),
                ])
            }),
            "missing_required": .array(missingRequired.map(JSONValue.string)),
            "errors": .array(errors.map { .object($0.jsonObject) }),
            "valid": .bool(valid),
            "submittable": .bool(submittable),
        ]
        if let id { object["id"] = .string(id) }
        if let name { object["name"] = .string(name) }
        if let action { object["action"] = .string(action) }
        if let method { object["method"] = .string(method) }
        return object
    }
}

public struct FormReport: Equatable, Sendable {
    public var forms: [FormSummary]
    /// Controls on the page that are not owned by a `<form>` element. They are
    /// still addressable blocks; they simply have no boundary to report.
    public var unboundFields: [FormFieldSummary]
    public var formCount: Int
    public var fieldCount: Int
    public var valid: Bool

    public var jsonObject: JSONObject {
        [
            "forms": .array(forms.map { .object($0.jsonObject) }),
            "unbound_fields": .array(unboundFields.map { .object($0.jsonObject) }),
            "form_count": .int(formCount),
            "field_count": .int(fieldCount),
            "valid": .bool(valid),
            "submittable": .bool(forms.allSatisfy(\.submittable)),
        ]
    }
}

public enum FormSummarizer {
    public static let fieldRoles: Set<String> = [
        "textbox", "select", "checkbox", "radio", "file",
    ]

    public static func summarize(_ document: BeamDocument) -> FormReport {
        var fieldsByForm: [String: [FormFieldSummary]] = [:]
        var unbound: [FormFieldSummary] = []
        var buttonsByForm: [String: [BeamBlock]] = [:]

        for block in document.blocks {
            if fieldRoles.contains(SemanticLocator.canonicalRole(block.role)) {
                let field = summarize(block)
                if let form = block.formKey {
                    fieldsByForm[form, default: []].append(field)
                } else {
                    unbound.append(field)
                }
            } else if SemanticLocator.canonicalRole(block.role) == "button",
                      block.submit == true,
                      let form = block.formKey {
                buttonsByForm[form, default: []].append(block)
            }
        }

        let knownKeys = Set(document.forms.map(\.key))
        var forms: [FormSummary] = []
        for raw in document.forms {
            let fields = fieldsByForm[raw.key] ?? []
            forms.append(summarize(raw, fields: fields, submitControls: buttonsByForm[raw.key] ?? []))
        }
        // Some SPAs put controls under a form-like ancestor without a `<form>`.
        // Group them by a synthetic key so an agent still sees the relationship.
        for (key, fields) in fieldsByForm where !knownKeys.contains(key) {
            forms.append(summarize(
                RawForm(key: key),
                fields: fields,
                submitControls: buttonsByForm[key] ?? []
            ))
        }

        forms.sort { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
        let fieldCount = forms.reduce(0) { $0 + $1.fields.count } + unbound.count
        return FormReport(
            forms: forms,
            unboundFields: unbound,
            formCount: forms.count,
            fieldCount: fieldCount,
            valid: forms.allSatisfy(\.valid)
        )
    }

    private static func summarize(_ block: BeamBlock) -> FormFieldSummary {
        let role = SemanticLocator.canonicalRole(block.role)
        let required = block.required == true
        let missing = block.missing == true || (required && block.filled != true)
        return FormFieldSummary(
            block: block.id,
            role: role,
            name: block.name,
            label: block.label,
            placeholder: block.placeholder,
            inputType: block.inputType,
            required: required,
            filled: block.filled,
            missing: missing,
            validity: block.validity,
            validationMessage: block.validationMessage,
            sensitive: block.sensitive == true,
            disabled: block.disabled == true,
            options: block.options
        )
    }

    private static func summarize(
        _ raw: RawForm,
        fields: [FormFieldSummary],
        submitControls: [BeamBlock]
    ) -> FormSummary {
        let missing = fields.filter(\.missing).map(\.block)
        let errors = fields.compactMap { field -> FormErrorSummary? in
            guard field.validity == "invalid",
                  let message = field.validationMessage,
                  !message.isEmpty
            else { return nil }
            return FormErrorSummary(block: field.block, field: field.name, message: message)
        }
        let valid = fields.allSatisfy { $0.validity != "invalid" }
        return FormSummary(
            key: raw.key,
            id: raw.id,
            name: raw.name,
            action: raw.action,
            method: raw.method,
            fields: fields,
            submitControls: submitControls,
            missingRequired: missing,
            errors: errors,
            valid: valid,
            submittable: valid && missing.isEmpty
        )
    }
}
