import Foundation

/// Opt-in probe logging. Only bounded, redacted strings leave the probe.
public struct ICloudUploadDiagnostics: Sendable {
    private let write: @Sendable (String) -> Void
    private let started = DispatchTime.now().uptimeNanoseconds

    public init(_ write: @escaping @Sendable (String) -> Void) { self.write = write }

    public func record(_ stage: String, fields: [String: Any] = [:], error: Error? = nil) {
        var row = fields
        row["stage"] = stage
        row["elapsedNanoseconds"] = DispatchTime.now().uptimeNanoseconds - started
        if let error {
            var seen = Set<ObjectIdentifier>()
            row["error"] = Self.describe(error as NSError, visited: &seen, depth: 0)
        }
        guard let data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]),
              let message = String(data: data, encoding: .utf8) else { return }
        write(message)
    }

    public static func redactedPath(_ url: URL) -> String {
        let components = url.standardizedFileURL.pathComponents
        if let documents = components.lastIndex(of: "Mobile Documents"), documents + 1 < components.count {
            let container = components[documents + 1]
            if container.hasPrefix("iCloud~") || container.hasPrefix("iCloud.") {
                return "<redacted-root>/Library/Mobile Documents/\(container)"
            }
        }
        // Provider-backed paths can be quoted under another filesystem root.
        // Only the public container name can be retained in that case.
        let leaf = url.lastPathComponent
        if leaf.hasPrefix("iCloud~") || leaf.hasPrefix("iCloud.") { return "<redacted-root>/\(leaf)" }
        return "<redacted-container-path>"
    }

    public func file(_ stage: String, url: URL) {
        let values = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [
            .fileSizeKey, .fileAllocatedSizeKey, .isRegularFileKey, .isUbiquitousItemKey, .ubiquitousItemIsUploadedKey,
        ])
        let fm = FileManager.default
        record(stage, fields: [
            "exists": fm.fileExists(atPath: url.path),
            "size": values?.fileSize.map { $0 as Any } ?? NSNull(),
            "allocatedSize": values?.fileAllocatedSize.map { $0 as Any } ?? NSNull(),
            "isRegular": values?.isRegularFile.map { $0 as Any } ?? NSNull(),
            "isUbiquitousItem": values?.isUbiquitousItem.map { $0 as Any } ?? NSNull(),
            "isUploaded": values?.ubiquitousItemIsUploaded.map { $0 as Any } ?? NSNull(),
        ])
    }

    private static func describe(_ error: NSError, visited: inout Set<ObjectIdentifier>, depth: Int) -> [String: Any] {
        guard depth < 24, visited.insert(ObjectIdentifier(error)).inserted else {
            return ["cycleOrDepthLimit": true, "domain": error.domain, "code": error.code]
        }
        var info: [String: Any] = [:]
        for (key, value) in error.userInfo {
            let lowered = key.lowercased()
            if let child = value as? NSError {
                info[key] = describe(child, visited: &visited, depth: depth + 1)
            } else if let children = value as? [NSError] {
                info[key] = children.map { describe($0, visited: &visited, depth: depth + 1) }
            } else if lowered.contains("description") || lowered.contains("reason") {
                info[key] = (value as? String).map(redact) ?? "<redacted>"
            } else if key == "NSFileProviderErrorDomain" {
                info[key] = (value as? String).map(redact) ?? "<redacted>"
            } else {
                info[key] = "<redacted>"
            }
        }
        return ["domain": error.domain, "code": error.code,
                "localizedDescription": redact(error.localizedDescription), "userInfo": info]
    }

    private static func redact(_ value: String) -> String {
        let truncated = String(value.prefix(2048))
        return truncated
            .replacingOccurrences(of: #"(?i)(?:file://)?/(?:Users|Volumes|private|var|tmp)/[^"<>\n]*"#,
                                  with: "<path>", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}"#,
                                  with: "<account>", options: .regularExpression)
    }
}
