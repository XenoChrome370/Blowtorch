import Darwin
import Foundation
import BlowtorchProtocol

public struct ProcessMemoryReading: Equatable, Sendable {
    public let rssBytes: Int?
    public let physicalFootprintBytes: Int?

    public init(rssBytes: Int?, physicalFootprintBytes: Int?) {
        self.rssBytes = Self.valid(rssBytes)
        self.physicalFootprintBytes = Self.valid(physicalFootprintBytes)
    }

    public var jsonFields: JSONObject {
        [
            "rss_bytes": Self.jsonValue(rssBytes),
            "daemon_rss_bytes": Self.jsonValue(rssBytes),
            "physical_footprint_bytes": Self.jsonValue(physicalFootprintBytes),
            "daemon_physical_footprint_bytes": Self.jsonValue(physicalFootprintBytes),
            "webkit_webcontent_rss_bytes": .null,
            "webkit_networking_rss_bytes": .null,
            "browser_workload_rss_bytes": .null,
            "browser_workload_physical_footprint_bytes": .null,
            "application_controlled_overhead_bytes": .null,
            "memory_attribution": .string(
                "Only daemon process metrics are available; session-level attribution, WebKit child attribution, and shared-memory deduplication are unavailable."
            ),
        ]
    }

    fileprivate static func valid(_ value: Int?) -> Int? {
        guard let value, value > 0 else { return nil }
        return value
    }

    static func jsonValue(_ value: Int?) -> JSONValue {
        value.map(JSONValue.int) ?? .null
    }
}

/// Process facts the daemon reports: process RSS, physical footprint, binary
/// size, and the WebKit version shipping with this macOS.
public enum SystemMetrics {
    public static func residentBytes() -> Int? {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(
            MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size
        )
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(
                    mach_task_self_,
                    task_flavor_t(MACH_TASK_BASIC_INFO),
                    rebound,
                    &count
                )
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return ProcessMemoryReading.valid(Int(info.resident_size))
    }

    public static func physicalFootprintBytes() -> Int? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size
        )
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(
                    mach_task_self_,
                    task_flavor_t(TASK_VM_INFO),
                    rebound,
                    &count
                )
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return ProcessMemoryReading.valid(Int(info.phys_footprint))
    }

    public static func memoryReading() -> ProcessMemoryReading {
        ProcessMemoryReading(
            rssBytes: residentBytes(),
            physicalFootprintBytes: physicalFootprintBytes()
        )
    }

    public static func executableSizeBytes() -> Int {
        executableSizeBytes(
            atPath: Bundle.main.executableURL?.path ?? CommandLine.arguments.first ?? ""
        )
    }

    /// Size of the executable behind `path`. Resolves symlinks first so a cask
    /// that links `blowtorchd` into a bin directory measures the real binary,
    /// not the link itself.
    public static func executableSizeBytes(atPath path: String) -> Int {
        guard !path.isEmpty,
              let attributes = try? FileManager.default.attributesOfItem(
                  atPath: URL(fileURLWithPath: path).resolvingSymlinksInPath().path
              ),
              let size = attributes[.size] as? NSNumber
        else { return 0 }
        return size.intValue
    }

    public static func executablePath() -> String {
        resolvedExecutablePath(
            Bundle.main.executableURL?.path ?? CommandLine.arguments.first ?? "blowtorchd"
        )
    }

    /// The real path behind an executable path, with symlinks resolved.
    public static func resolvedExecutablePath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    public static func webKitVersion() -> String {
        let candidates = [
            "/System/Library/Frameworks/WebKit.framework/Resources/Info.plist",
            "/System/Library/Frameworks/WebKit.framework/Versions/A/Resources/Info.plist",
        ]
        for path in candidates {
            if let version = NSDictionary(contentsOfFile: path)?["CFBundleVersion"] as? String,
               !version.isEmpty
            {
                return "WebKit \(version)"
            }
        }
        if let version = Bundle(path: "/System/Library/Frameworks/WebKit.framework")?
            .infoDictionary?["CFBundleVersion"] as? String, !version.isEmpty
        {
            return "WebKit \(version)"
        }
        return "WebKit unknown"
    }

    public static func processIdentifier() -> Int32 {
        getpid()
    }
}
