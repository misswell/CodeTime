import CryptoKit
import Foundation
import Security

public enum TemvraUpdatePackage {
    public static func sha256(at url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }

        var hash = SHA256()
        while let chunk = try file.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            hash.update(data: chunk)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func unpack(
        _ archive: URL,
        release: TemvraUpdateRelease,
        into directory: URL
    ) throws -> URL {
        let size = try archive.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard size == Int(release.archiveSize),
              try sha256(at: archive) == release.sha256 else {
            throw TemvraUpdateError.checksum
        }

        let summary = try run("/usr/bin/zipinfo", ["-t", archive.path])
        let expression = try NSRegularExpression(pattern: #"([0-9]+) bytes uncompressed"#)
        guard let match = expression.firstMatch(
            in: summary,
            range: NSRange(summary.startIndex..., in: summary)
        ),
        let range = Range(match.range(at: 1), in: summary),
        let expandedSize = Int64(summary[range]),
        expandedSize <= 2 * 1024 * 1024 * 1024 else {
            throw TemvraUpdateError.invalidApplication
        }

        let listing = try run("/usr/bin/zipinfo", ["-1", archive.path])
        let entries = listing.split(separator: "\n")
        guard !entries.isEmpty,
              entries.allSatisfy({ entry in
                  !entry.hasPrefix("/")
                      && !entry.split(separator: "/").contains("..")
                      && (
                          entry.hasPrefix("Temvra.app/")
                              || entry == "Temvra.app"
                              || entry.hasPrefix("__MACOSX/")
                      )
              }) else {
            throw TemvraUpdateError.invalidApplication
        }

        let modes = try run("/usr/bin/zipinfo", ["-l", archive.path])
        guard !modes.split(separator: "\n").contains(where: { $0.hasPrefix("l") }) else {
            throw TemvraUpdateError.invalidApplication
        }

        try run("/usr/bin/ditto", ["--norsrc", "--noextattr", "-x", "-k", archive.path, directory.path])
        let application = directory.appendingPathComponent("Temvra.app", isDirectory: true)
        // The client is sandboxed and `xcrun stapler` cannot execute there. The
        // non-sandboxed updater runs stapler and Gatekeeper before any replacement.
        try validate(
            application,
            version: release.version.description,
            performSystemTrustAssessment: false
        )
        return application
    }

    public static func info(at application: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: application.appendingPathComponent("Contents/Info.plist"))
        guard let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw TemvraUpdateError.invalidApplication
        }
        return info
    }

    public static func validate(
        _ application: URL,
        version: String,
        expectedTeamIdentifier: String? = nil,
        performSystemTrustAssessment: Bool = true
    ) throws {
        try Task.checkCancellation()
        let metadata = try info(at: application)
        let executable = application.appendingPathComponent(
            "Contents/MacOS/\(TemvraUpdateIdentity.executableName)"
        )
        let updater = TemvraUpdateIdentity.updaterExecutable(in: application)
        let updaterInfo = try info(at: TemvraUpdateIdentity.updaterApp(in: application))

        guard let expectedVersion = TemvraUpdateVersion(version),
              metadata["CFBundleIdentifier"] as? String == TemvraUpdateIdentity.bundleIdentifier,
              metadata["CFBundleExecutable"] as? String == TemvraUpdateIdentity.executableName,
              let releaseVersion = metadata["TemvraReleaseVersion"] as? String,
              TemvraUpdateVersion(releaseVersion) == expectedVersion,
              updaterInfo["CFBundleIdentifier"] as? String == TemvraUpdateIdentity.updaterBundleIdentifier,
              updaterInfo["CFBundleExecutable"] as? String == TemvraUpdateIdentity.updaterExecutableName,
              hasExecutablePermission(executable),
              hasExecutablePermission(updater) else {
            throw TemvraUpdateError.invalidApplication
        }

        if let minimum = metadata["LSMinimumSystemVersion"] as? String,
           let required = TemvraUpdateVersion(minimum) {
            let version = ProcessInfo.processInfo.operatingSystemVersion
            let running = TemvraUpdateVersion(
                "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
            )!
            guard required <= running else {
                throw TemvraUpdateError.incompatibleSystem
            }
        }

        try verifyUniversalBinary(executable)
        try verifyUniversalBinary(updater)
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", "--verbose=2", application.path])

        let signer: String
        if let expectedTeamIdentifier {
            signer = expectedTeamIdentifier
        } else {
            signer = try teamIdentifier(of: application)
        }
        try verifySignature(application, teamIdentifier: signer)
        if performSystemTrustAssessment {
            try run("/usr/bin/xcrun", ["stapler", "validate", application.path])
            try run("/usr/sbin/spctl", ["--assess", "--type", "execute", "--verbose=2", application.path])
        }
    }

    /// The sandbox quarantines every file the client writes
    /// (`LSQuarantineTypeSandboxed`). The kernel refuses to execute such files
    /// without a user-approved launch and LaunchServices relocates quarantined
    /// bundles, and copying the package keeps the flag. The non-sandboxed
    /// updater removes it from the bundle that already passed the signature,
    /// ticket and Gatekeeper checks.
    public static func clearQuarantine(at application: URL) throws {
        _ = try run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", application.path])
    }

    public static func teamIdentifier(of application: URL) throws -> String {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(application as CFURL, [], &code) == errSecSuccess,
              let code else {
            throw TemvraUpdateError.signature
        }

        var information: CFDictionary?
        guard SecCodeCopySigningInformation(
            code,
            SecCSFlags(rawValue: kSecCSSigningInformation),
            &information
        ) == errSecSuccess,
        let dictionary = information as? [String: Any],
        let teamIdentifier = dictionary[kSecCodeInfoTeamIdentifier as String] as? String,
        !teamIdentifier.isEmpty else {
            throw TemvraUpdateError.signature
        }
        return teamIdentifier
    }

    /// The App Sandbox denies `access(X_OK)` for files the app extracted into its
    /// own container, so the permission bits are read instead.
    static func hasExecutablePermission(_ binary: URL) -> Bool {
        var information = stat()
        guard lstat(binary.path, &information) == 0,
              information.st_mode & S_IFMT == S_IFREG,
              information.st_mode & S_IXUSR != 0 else {
            return false
        }
        return true
    }

    /// Reads the Mach-O headers in-process. `/usr/bin/lipo` is an `xcrun` shim
    /// that refuses to run inside the App Sandbox, and its `-verify_arch`
    /// argument handling differs between macOS versions.
    static func architectures(of binary: URL) throws -> Set<String> {
        let file = try FileHandle(forReadingFrom: binary)
        defer { try? file.close() }
        let header = try file.read(upToCount: 8 + 20 * 16) ?? Data()

        func uint32(_ offset: Int, bigEndian: Bool) -> UInt32? {
            guard header.count >= offset + 4 else { return nil }
            return header[offset..<offset + 4].enumerated().reduce(UInt32(0)) { value, byte in
                let position = bigEndian ? 3 - byte.offset : byte.offset
                return value | UInt32(byte.element) << (UInt32(position) * 8)
            }
        }
        func name(_ cpuType: UInt32) -> String? {
            switch cpuType {
            case 0x0100000C: return "arm64"
            case 0x01000007: return "x86_64"
            default: return nil
            }
        }

        // Universal binaries carry a big-endian fat header followed by
        // 20-byte `fat_arch` records whose first field is the CPU type.
        if uint32(0, bigEndian: true) == 0xCAFEBABE,
           let count = uint32(4, bigEndian: true) {
            var names = Set<String>()
            for index in 0..<min(count, 16) {
                if let cpuType = uint32(8 + Int(index) * 20, bigEndian: true),
                   let architecture = name(cpuType) {
                    names.insert(architecture)
                }
            }
            return names
        }

        // Thin little-endian Mach-O files put the CPU type after the 32-bit magic.
        if let magic = uint32(0, bigEndian: false),
           magic == 0xFEEDFACF || magic == 0xFEEDFACE,
           let cpuType = uint32(4, bigEndian: false),
           let architecture = name(cpuType) {
            return [architecture]
        }
        return []
    }

    private static let requiredArchitectures: Set<String> = ["arm64", "x86_64"]

    private static func verifyUniversalBinary(_ binary: URL) throws {
        guard try architectures(of: binary).isSuperset(of: requiredArchitectures) else {
            throw TemvraUpdateError.invalidApplication
        }
    }

    public static func verifySignature(_ application: URL, teamIdentifier: String) throws {
        let requirement = """
        anchor apple generic and identifier "\(TemvraUpdateIdentity.bundleIdentifier)" \
        and certificate leaf[subject.OU] = "\(teamIdentifier)" \
        and certificate leaf[field.1.2.840.113635.100.6.1.13] exists
        """
        var code: SecStaticCode?
        var rule: SecRequirement?
        guard SecStaticCodeCreateWithPath(application as CFURL, [], &code) == errSecSuccess,
              SecRequirementCreateWithString(requirement as CFString, [], &rule) == errSecSuccess,
              let code,
              let rule,
              SecStaticCodeCheckValidity(
                  code,
                  SecCSFlags(
                      rawValue: kSecCSCheckAllArchitectures
                          | kSecCSCheckNestedCode
                          | kSecCSStrictValidate
                  ),
                  rule
              ) == errSecSuccess else {
            throw TemvraUpdateError.signature
        }
    }

    @discardableResult
    public static func run(_ executable: String, _ arguments: [String]) throws -> String {
        try Task.checkCancellation()
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw TemvraUpdateError.commandFailed
        }
        return String(decoding: data, as: UTF8.self)
    }
}
