import Foundation

public enum TemvraUpdateIdentity {
    public static let bundleIdentifier = "com.codetime.app"
    public static let updaterBundleIdentifier = "com.codetime.app.updater"
    public static let executableName = "Temvra"
    public static let updaterAppName = "TemvraUpdater.app"
    public static let updaterExecutableName = "TemvraUpdater"
    public static let repository = "misswell/CodeTime"

    /// GitHub asset digests and the signed app validation protect the update.
    /// This is intentionally smaller than the current universal package while
    /// still leaving ample headroom for future bundled runtimes.
    public static let maximumArchiveSize: Int64 = 512 * 1024 * 1024

    public static let releasesAPIURL = URL(
        string: "https://api.github.com/repos/\(repository)/releases?per_page=50"
    )!
    public static let releasesURL = URL(string: "https://github.com/\(repository)/releases")!

    public static func archiveName(for version: TemvraUpdateVersion) -> String {
        "Temvra-\(version)-macos-universal.zip"
    }

    public static func updaterApp(in applicationURL: URL) -> URL {
        applicationURL.appendingPathComponent(
            "Contents/Library/LoginItems/\(updaterAppName)",
            isDirectory: true
        )
    }

    public static func updaterExecutable(in applicationURL: URL) -> URL {
        updaterApp(in: applicationURL)
            .appendingPathComponent("Contents/MacOS/\(updaterExecutableName)")
    }

    public static func currentReleaseVersion(bundle: Bundle = .main) -> String {
        if let releaseVersion = bundle.object(forInfoDictionaryKey: "TemvraReleaseVersion") as? String,
           TemvraUpdateVersion(releaseVersion) != nil {
            return releaseVersion
        }
        return bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    }
}
