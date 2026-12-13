import AppKit
import BlowtorchProtocol
import CryptoKit
import Darwin
import Foundation
import WebKit

/// Fume — clear cookies, storage, cache, and ember.
extension Daemon {
    // MARK: - Fume

    func fume(_ request: WireRequest) async -> JSONObject {
        let dry = request.options["dry"]?.boolValue ?? false
        let confirmed = request.options["yes"]?.boolValue ?? false
        let profile = request.options["profile"]?.boolValue
            ?? request.options["all"]?.boolValue
            ?? false
        let categories = fumeCategories(request)
        guard !categories.isEmpty else {
            return Wire.failure(.badArguments, message: "fume needs a category")
        }
        if !dry, !confirmed {
            return Wire.failure(
                .policyRefused,
                message: "fume is destructive and needs --yes (or --dry)",
                hint: "bt fume --dry, or bt fume --yes"
            )
        }

        let targetName: String?
        if profile {
            targetName = nil
        } else {
            targetName = request.arguments.first
                ?? request.options["nozzle"]?.stringValue
                ?? configStore.config.defaultNozzle
        }

        if let targetName,
           !NozzleIdentity.syntheticNames.contains(targetName),
           nozzles.load(targetName) == nil
        {
            return Wire.failure(.nozzleNotFound, message: "no nozzle '\(targetName)'", hint: "bt nozzle list")
        }

        var names: [String] = []
        if let targetName {
            names = [targetName]
        } else {
            names = ["default"] + nozzles.list().map(\.name)
        }

        var stores: [(name: String, store: WKWebsiteDataStore)] = []
        for name in names {
            let identity = nozzles.load(name)
            let blue = name == "none" || (identity?.blue ?? false)
            let store = PageConfiguration.dataStore(
                privateBrowsing: false,
                nozzle: identity,
                blue: blue
            )
            stores.append((name, store))
        }

        var cookieEntries: [JSONObject] = []
        if categories.contains("cookies") {
            for (name, store) in stores {
                for cookie in await CookieJar.all(in: store) {
                    var entry = CookieJar.json(cookie)
                    entry["nozzle"] = .string(name)
                    cookieEntries.append(entry)
                }
            }
        }

        var storageKeys: [String: [String]] = [:]
        if categories.contains("storage") {
            for name in names {
                guard let session = sessions.session(forNozzle: name) else { continue }
                let local = await session.storageList("local")
                let sessionStorage = await session.storageList("session")
                storageKeys[name] = local.keys.sorted() + sessionStorage.keys.sorted()
            }
        }

        var emberTargets: [String] = []
        if categories.contains("ember") {
            for summary in ember.list() {
                if let targetName {
                    if summary.nozzle == targetName { emberTargets.append(summary.url) }
                } else {
                    emberTargets.append(summary.url)
                }
            }
        }

        if !dry {
            let types = fumeTypes(categories)
            if !types.isEmpty {
                for (_, store) in stores {
                    await removeData(from: store, types: types)
                }
            }
            if categories.contains("storage") {
                for name in names {
                    guard let session = sessions.session(forNozzle: name) else { continue }
                    for key in await session.storageList("local").keys {
                        _ = await session.storageDelete("local", key: key)
                    }
                    for key in await session.storageList("session").keys {
                        _ = await session.storageDelete("session", key: key)
                    }
                }
            }
            if categories.contains("ember") {
                if targetName == nil {
                    ember.dropAll()
                } else {
                    for url in emberTargets { ember.drop(url: url) }
                }
            }
        }

        log.info("fume \(dry ? "preview" : "applied") for \(names.joined(separator: ","))")
        return Wire.success([
            "nozzle": targetName.map(JSONValue.string) ?? .null,
            "profile": .bool(profile),
            "applied": .bool(!dry),
            "dry": .bool(dry),
            "categories": .array(categories.sorted().map(JSONValue.string)),
            "targets": .array(names.map(JSONValue.string)),
            "cookies": .array(cookieEntries.map(JSONValue.object)),
            "cookie_count": .int(cookieEntries.count),
            "ember": .array(emberTargets.map(JSONValue.string)),
            "ember_count": .int(emberTargets.count),
            "storage": .object(storageKeys.mapValues { .array($0.map(JSONValue.string)) }),
        ])
    }

    func fumeCategories(_ request: WireRequest) -> Set<String> {
        var categories = Set<String>()
        if request.options["cookies"]?.boolValue == true { categories.insert("cookies") }
        if request.options["storage"]?.boolValue == true { categories.insert("storage") }
        if request.options["cache"]?.boolValue == true { categories.insert("cache") }
        if request.options["ember"]?.boolValue == true { categories.insert("ember") }
        return categories.isEmpty ? ["cookies", "storage", "cache", "ember"] : categories
    }

    func fumeTypes(_ categories: Set<String>) -> Set<String> {
        var types = Set<String>()
        if categories.contains("cookies") {
            types.insert(WKWebsiteDataTypeCookies)
        }
        if categories.contains("storage") {
            types.insert(WKWebsiteDataTypeLocalStorage)
            types.insert(WKWebsiteDataTypeSessionStorage)
            types.insert(WKWebsiteDataTypeIndexedDBDatabases)
            types.insert(WKWebsiteDataTypeWebSQLDatabases)
        }
        if categories.contains("cache") {
            types.insert(WKWebsiteDataTypeDiskCache)
            types.insert(WKWebsiteDataTypeMemoryCache)
        }
        return types
    }

    func removeData(from store: WKWebsiteDataStore, types: Set<String>) async {
        await withCheckedContinuation { continuation in
            store.removeData(ofTypes: types, modifiedSince: .distantPast) {
                continuation.resume()
            }
        }
    }
}
