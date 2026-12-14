import AppKit
import BlowtorchProtocol
import CryptoKit
import Darwin
import Foundation
import WebKit

/// Signed nozzle export/import and its crypto helpers.
extension Daemon {
    func exportNozzle(_ request: WireRequest) async -> JSONObject {
        guard let name = request.arguments.first ?? request.options["nozzle"]?.stringValue else {
            return Wire.failure(.badArguments, message: "export-nozzle needs a nozzle", hint: "bt export-nozzle research --to research.btnozzle")
        }
        guard let destination = request.options["to"]?.stringValue, !destination.isEmpty else {
            return Wire.failure(.badArguments, message: "export-nozzle needs --to <path>")
        }

        let identity: NozzleIdentity
        if let stored = nozzles.load(name) {
            identity = stored
        } else if name == configStore.config.defaultNozzle || name == "default" {
            identity = NozzleIdentity(name: name)
        } else if name == "none" {
            return Wire.failure(.badArguments, message: "the none nozzle has nothing to export")
        } else {
            return Wire.failure(.nozzleNotFound, message: "no nozzle '\(name)'", hint: "bt nozzle list")
        }

        let store = PageConfiguration.dataStore(
            privateBrowsing: false,
            nozzle: nozzles.load(name),
            blue: false
        )
        let cookies = await CookieJar.all(in: store)

        var localStorage: [String: String] = [:]
        var sessionStorage: [String: String] = [:]
        var storageApplied = false
        if let session = sessions.session(forNozzle: name) {
            localStorage = await session.storageList("local")
            sessionStorage = await session.storageList("session")
            storageApplied = true
        }

        let payload: JSONObject = [
            "format": .string("blowtorch-nozzle"),
            "version": .int(1),
            "nozzle": .object(identity.jsonObject),
            "cookies": .array(cookies.map { .object(CookieJar.json($0)) }),
            "storage": .object([
                "local": .object(localStorage.mapValues(JSONValue.string)),
                "session": .object(sessionStorage.mapValues(JSONValue.string)),
            ]),
            "storage_live": .bool(storageApplied),
        ]

        do {
            let payloadData = try encodeJSON(.object(payload))
            let key = signingKey()
            let signature = try key.signature(for: payloadData)
            let archive: JSONObject = [
                "format": .string("blowtorch-nozzle-archive"),
                "version": .int(1),
                "algorithm": .string("ed25519"),
                "public_key": .string(key.publicKey.rawRepresentation.base64EncodedString()),
                "signature": .string(signature.base64EncodedString()),
                "payload": .string(payloadData.base64EncodedString()),
            ]
            let data = try encodeJSON(.object(archive))
            let url = URL(fileURLWithPath: destination)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            log.info("exported nozzle \(name) to \(url.path)")
            return Wire.success([
                "nozzle": .string(name),
                "path": .string(url.path),
                "bytes": .int(data.count),
                "cookies": .int(cookies.count),
                "storage_live": .bool(storageApplied),
                "fingerprint": .string(ContentHash.hex(key.publicKey.rawRepresentation)),
            ])
        } catch {
            return Wire.failure(.internalError, message: "could not export: \(error.localizedDescription)")
        }
    }

    func importNozzle(_ request: WireRequest) async -> JSONObject {
        guard let raw = request.arguments.first ?? request.options["from"]?.stringValue else {
            return Wire.failure(.badArguments, message: "import-nozzle needs an archive path", hint: "bt import-nozzle research.btnozzle")
        }
        let url = URL(fileURLWithPath: raw)
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
           size > 16 * 1024 * 1024
        {
            return Wire.failure(.archiveInvalid, message: "the archive is larger than 16 MiB")
        }
        guard let data = try? Data(contentsOf: url) else {
            return Wire.failure(.notFound, message: "no archive at \(raw)")
        }
        guard data.count <= 16 * 1024 * 1024 else {
            return Wire.failure(.archiveInvalid, message: "the archive is larger than 16 MiB")
        }

        do {
            let archive = try JSONDecoder().decode(JSONValue.self, from: data).objectValue ?? [:]
            guard archive["format"]?.stringValue == "blowtorch-nozzle-archive",
                  let publicKeyB64 = archive["public_key"]?.stringValue,
                  let signatureB64 = archive["signature"]?.stringValue,
                  let payloadB64 = archive["payload"]?.stringValue,
                  let publicKeyData = Data(base64Encoded: publicKeyB64),
                  let signature = Data(base64Encoded: signatureB64),
                  let payloadData = Data(base64Encoded: payloadB64)
            else {
                return Wire.failure(.archiveInvalid, message: "not a Blowtorch nozzle archive")
            }

            let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: publicKeyData)
            guard publicKey.isValidSignature(signature, for: payloadData) else {
                return Wire.failure(.archiveInvalid, message: "the archive signature does not verify")
            }

            let payload = try JSONDecoder().decode(JSONValue.self, from: payloadData).objectValue ?? [:]
            guard let nozzleObject = payload["nozzle"]?.objectValue else {
                return Wire.failure(.archiveInvalid, message: "the archive has no nozzle")
            }

            let requestedName = request.options["as"]?.stringValue
                ?? nozzleObject["name"]?.stringValue
                ?? "imported"
            guard !NozzleIdentity.syntheticNames.contains(requestedName) else {
                return Wire.failure(
                    .badArguments,
                    message: "import needs --as <name>; '\(requestedName)' is a reserved nozzle",
                    hint: "bt import-nozzle \(raw) --as research"
                )
            }
            let existing = nozzles.load(requestedName)
            let archivedIdentifier = nozzleObject["identifier"]?.stringValue.flatMap { value in
                UUID(uuidString: value) == nil ? nil : value
            }
            let identifier = existing?.identifier
                ?? archivedIdentifier
                ?? UUID().uuidString
            let identity = NozzleIdentity(
                name: requestedName,
                userAgent: nozzleObject["user_agent"]?.stringValue,
                proxy: nozzleObject["proxy"]?.stringValue,
                headers: (nozzleObject["headers"]?.objectValue ?? [:]).compactMapValues(\.stringValue),
                blue: nozzleObject["blue"]?.boolValue ?? false,
                identifier: identifier
            )
            do {
                try nozzles.save(identity)
            } catch {
                return Wire.failure(.badArguments, message: error.localizedDescription)
            }

            let store = PageConfiguration.dataStore(
                privateBrowsing: false,
                nozzle: identity,
                blue: identity.blue
            )
            var importedCookies = 0
            for value in payload["cookies"]?.arrayValue ?? [] {
                guard let object = value.objectValue, let cookie = makeCookie(from: object) else { continue }
                await CookieJar.set(cookie, in: store)
                importedCookies += 1
            }

            var storageApplied = false
            if let session = sessions.session(forNozzle: requestedName) {
                let storage = payload["storage"]?.objectValue ?? [:]
                for (key, value) in storage["local"]?.objectValue ?? [:] {
                    if let text = value.stringValue {
                        _ = await session.storageSet("local", key: key, value: text)
                    }
                }
                for (key, value) in storage["session"]?.objectValue ?? [:] {
                    if let text = value.stringValue {
                        _ = await session.storageSet("session", key: key, value: text)
                    }
                }
                storageApplied = true
            }

            log.info("imported nozzle \(requestedName) (\(importedCookies) cookies)")
            return Wire.success([
                "applied": .bool(true),
                "nozzle": .object(nozzleJSON(identity)),
                "cookies_imported": .int(importedCookies),
                "storage_applied": .bool(storageApplied),
                "fingerprint": .string(ContentHash.hex(publicKeyData)),
            ])
        } catch {
            return Wire.failure(.archiveInvalid, message: "could not read the archive: \(error.localizedDescription)")
        }
    }

    func makeCookie(from object: JSONObject) -> HTTPCookie? {
        guard let name = object["name"]?.stringValue,
              let value = object["value"]?.stringValue,
              let domain = object["domain"]?.stringValue
        else { return nil }
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: name,
            .value: value,
            .domain: domain,
            .path: object["path"]?.stringValue ?? "/",
        ]
        if object["secure"]?.boolValue == true { properties[.secure] = "TRUE" }
        if let expires = object["expires_at"]?.doubleValue {
            properties[.expires] = Date(timeIntervalSince1970: expires)
        }
        return HTTPCookie(properties: properties)
    }

    func encodeJSON(_ value: JSONValue) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(value)
        data.append(0x0A)
        return data
    }

    func signingKey() -> Curve25519.Signing.PrivateKey {
        let file = paths.keysDirectory.appendingPathComponent("id_ed25519")
        if let data = try? Data(contentsOf: file),
           let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: data)
        {
            return key
        }
        let key = Curve25519.Signing.PrivateKey()
        try? paths.createDirectories()
        try? key.rawRepresentation.write(to: file, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return key
    }

    func parseHeader(_ raw: String) -> (name: String, value: String)? {
        guard let colon = raw.firstIndex(of: ":") else { return nil }
        let name = raw[..<colon].trimmingCharacters(in: .whitespacesAndNewlines)
        let value = raw[raw.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        return (name, value)
    }
}
