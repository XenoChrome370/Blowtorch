import Darwin
import Foundation

/// Process facts the daemon reports: RSS, the resident binary size, and the
/// WebKit version shipping with this macOS.
public enum SystemMetrics {
    public static func residentBytes() -> Int {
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
        guard result == KERN_SUCCESS else { return 0 }
        return Int(info.resident_size)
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
