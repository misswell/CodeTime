import Foundation
import XCTest
@testable import CodeTimeCore
@testable import OnlineUpdate

final class OnlineUpdateTests: XCTestCase {
    private func releaseJSON(
        version: String,
        assetName: String? = nil,
        digest: String? = "sha256:" + String(repeating: "a", count: 64),
        size: Int64 = 42
    ) throws -> [String: Any] {
        let name = assetName ?? "Temvra-\(version)-macos-universal.zip"
        var asset: [String: Any] = [
            "name": name,
            "browser_download_url":
                "https://github.com/misswell/CodeTime/releases/download/v\(version)/\(name)",
            "size": size,
            "state": "uploaded",
        ]
        asset["digest"] = digest
        return [
            "tag_name": "v\(version)",
            "body": "Release \(version)",
            "draft": false,
            "prerelease": TemvraUpdateVersion(version)?.isPrerelease ?? true,
            "assets": [asset],
        ]
    }

    func testSemanticVersionOrderingSupportsBetaAndStableReleases() throws {
        XCTAssertLessThan(
            try XCTUnwrap(TemvraUpdateVersion("1.0.0-beta.7")),
            try XCTUnwrap(TemvraUpdateVersion("1.0.0-beta.8"))
        )
        XCTAssertLessThan(
            try XCTUnwrap(TemvraUpdateVersion("1.0.0-rc.1")),
            try XCTUnwrap(TemvraUpdateVersion("1.0.0"))
        )
        XCTAssertGreaterThan(
            try XCTUnwrap(TemvraUpdateVersion("1.0.0-beta.10")),
            try XCTUnwrap(TemvraUpdateVersion("1.0.0-beta.9"))
        )
        XCTAssertNil(TemvraUpdateVersion("1.0"))
        XCTAssertNil(TemvraUpdateVersion("1.0.0-beta.01"))
    }

    func testPrereleaseInstallCanAdvanceButStableInstallIgnoresPrereleases() throws {
        let releases = [
            try releaseJSON(version: "1.0.0-beta.8"),
            try releaseJSON(version: "1.0.0-rc.1"),
            try releaseJSON(version: "1.0.0"),
            try releaseJSON(version: "1.0.1-beta.1"),
            try releaseJSON(version: "1.0.1"),
        ]
        let data = try JSONSerialization.data(withJSONObject: releases)

        let beta = try XCTUnwrap(
            TemvraUpdateRelease.newestEligible(
                from: data,
                currentVersion: "1.0.0-beta.7"
            )
        )
        XCTAssertEqual(beta.version.description, "1.0.1")

        let stable = try XCTUnwrap(
            TemvraUpdateRelease.newestEligible(
                from: data,
                currentVersion: "1.0.0"
            )
        )
        XCTAssertEqual(stable.version.description, "1.0.1")
    }

    func testReleaseRequiresExactAssetURLNameAndDigest() throws {
        for invalid in [
            try releaseJSON(version: "1.0.1", assetName: "other.zip"),
            try releaseJSON(version: "1.0.1", digest: "sha256:bad"),
            try releaseJSON(version: "1.0.1", digest: nil),
            try releaseJSON(version: "1.0.1", size: 0),
        ] {
            let data = try JSONSerialization.data(withJSONObject: [invalid])
            XCTAssertNil(
                try TemvraUpdateRelease.newestEligible(
                    from: data,
                    currentVersion: "1.0.0"
                )
            )
        }
    }

    private func bigEndian(_ value: UInt32) -> [UInt8] {
        [UInt8(value >> 24), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)]
    }

    private func littleEndian(_ value: UInt32) -> [UInt8] {
        Array(bigEndian(value).reversed())
    }

    private func temporaryBinary(in root: URL, _ bytes: [UInt8], mode: NSNumber = 0o644) throws -> URL {
        let url = root.appendingPathComponent(UUID().uuidString)
        try Data(bytes).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        return url
    }

    func testArchitectureCheckReadsUniversalAndThinMachOHeaders() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OnlineUpdateArch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let fatArch = { (cpuType: UInt32) in
            self.bigEndian(cpuType) + self.bigEndian(0) + self.bigEndian(0x4000)
                + self.bigEndian(1) + self.bigEndian(14)
        }
        let universal = bigEndian(0xCAFEBABE) + bigEndian(2) + fatArch(0x0100000C) + fatArch(0x01000007)
        let arm64Only = bigEndian(0xCAFEBABE) + bigEndian(1) + fatArch(0x0100000C)
        let thinIntel = littleEndian(0xFEEDFACF) + littleEndian(0x01000007)
            + [UInt8](repeating: 0, count: 16)

        XCTAssertEqual(
            try TemvraUpdatePackage.architectures(of: temporaryBinary(in: root, universal)),
            ["arm64", "x86_64"]
        )
        XCTAssertEqual(
            try TemvraUpdatePackage.architectures(of: temporaryBinary(in: root, arm64Only)),
            ["arm64"]
        )
        XCTAssertEqual(
            try TemvraUpdatePackage.architectures(of: temporaryBinary(in: root, thinIntel)),
            ["x86_64"]
        )
        XCTAssertEqual(
            try TemvraUpdatePackage.architectures(
                of: temporaryBinary(in: root, Array("not a binary".utf8))
            ),
            []
        )
        XCTAssertThrowsError(
            try TemvraUpdatePackage.architectures(of: root.appendingPathComponent("missing"))
        )
    }

    func testExecutablePermissionComesFromModeBits() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OnlineUpdateMode-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        XCTAssertTrue(
            TemvraUpdatePackage.hasExecutablePermission(try temporaryBinary(in: root, [0x1], mode: 0o755))
        )
        XCTAssertFalse(
            TemvraUpdatePackage.hasExecutablePermission(try temporaryBinary(in: root, [0x1], mode: 0o644))
        )
        XCTAssertFalse(TemvraUpdatePackage.hasExecutablePermission(root))
    }

    func testAtomicInstallationKeepsOldAppWhenLaunchFails() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OnlineUpdateInstall-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let source = root.appendingPathComponent("new.app", isDirectory: true)
        let destination = root.appendingPathComponent("Temvra.app", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("new".utf8).write(to: source.appendingPathComponent("version"))
        try Data("old".utf8).write(to: destination.appendingPathComponent("version"))

        var oldVersionRelaunched = false
        XCTAssertThrowsError(
            try TemvraUpdateInstallation.install(
                source: source,
                destination: destination,
                validate: { candidate in
                    XCTAssertEqual(
                        try Data(contentsOf: candidate.appendingPathComponent("version")),
                        Data("new".utf8)
                    )
                },
                beforeLaunch: {},
                launch: { _ in throw TemvraUpdateError.launchFailed },
                rollbackLaunch: { app in
                    oldVersionRelaunched = true
                    XCTAssertEqual(
                        try Data(contentsOf: app.appendingPathComponent("version")),
                        Data("old".utf8)
                    )
                }
            )
        )
        XCTAssertTrue(oldVersionRelaunched)
        XCTAssertEqual(
            try Data(contentsOf: destination.appendingPathComponent("version")),
            Data("old".utf8)
        )
    }

    private func quarantineProperties(of url: URL) throws -> [String: Any]? {
        try url.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties
    }

    private func markQuarantined(_ url: URL) throws {
        _ = try TemvraUpdatePackage.run(
            "/usr/bin/xattr",
            ["-w", "com.apple.quarantine", "0086;00000000;probe;", url.path]
        )
    }

    private func quarantinedApplication(in root: URL, version: String) throws -> URL {
        let application = root.appendingPathComponent("Temvra.app", isDirectory: true)
        let contents = application.appendingPathComponent("Contents", isDirectory: true)
        let updater = application.appendingPathComponent(
            "Contents/Library/LoginItems/TemvraUpdater.app/Contents/MacOS/TemvraUpdater"
        )
        try FileManager.default.createDirectory(
            at: updater.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(version.utf8).write(to: contents.appendingPathComponent("version"))
        try Data("updater".utf8).write(to: updater)
        for url in [application, contents.appendingPathComponent("version"), updater] {
            try markQuarantined(url)
        }
        return application
    }

    func testClearQuarantineRemovesTheFlagFromEveryFile() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OnlineUpdateQuarantine-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let application = try quarantinedApplication(in: root, version: "1.0.0")

        try TemvraUpdatePackage.clearQuarantine(at: application)

        let files = try XCTUnwrap(
            FileManager.default.enumerator(at: application, includingPropertiesForKeys: nil)?
                .allObjects as? [URL]
        )
        // Contents, version, Library, LoginItems, TemvraUpdater.app, Contents,
        // MacOS and the updater executable.
        XCTAssertEqual(files.count, 8)
        for file in [application] + files {
            XCTAssertNil(try quarantineProperties(of: file), file.path)
        }
        // A bundle that was never quarantined is not an error.
        try TemvraUpdatePackage.clearQuarantine(at: application)
    }

    func testInstallationClearsQuarantineOnTheValidatedCopyBeforeReplacement() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OnlineUpdateQuarantineInstall-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try quarantinedApplication(in: root, version: "new")
        let destination = root.appendingPathComponent("Installed.app", isDirectory: true)
        let version = { (app: URL) in app.appendingPathComponent("Contents/version") }
        try FileManager.default.createDirectory(
            at: destination.appendingPathComponent("Contents"),
            withIntermediateDirectories: true
        )
        try Data("old".utf8).write(to: version(destination))

        var steps: [String] = []
        try TemvraUpdateInstallation.install(
            source: source,
            destination: destination,
            validate: { candidate in
                steps.append("validate")
                XCTAssertTrue(candidate.lastPathComponent.hasPrefix(".Temvra-update-"))
            },
            beforeLaunch: {},
            launch: { app in
                steps.append("launch")
                XCTAssertEqual(try Data(contentsOf: version(app)), Data("new".utf8))
                for file in try XCTUnwrap(
                    FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil)?
                        .allObjects as? [URL]
                ) {
                    XCTAssertNil(try quarantineProperties(of: file), file.path)
                }
            },
            rollbackLaunch: { _ in XCTFail("the launch succeeded") },
            prepare: { candidate in
                steps.append("prepare")
                // Nothing is replaced yet, and the copy kept the sandbox flag.
                XCTAssertEqual(try Data(contentsOf: version(destination)), Data("old".utf8))
                XCTAssertNotNil(try quarantineProperties(of: version(candidate)))
                try TemvraUpdatePackage.clearQuarantine(at: candidate)
            }
        )
        XCTAssertEqual(steps, ["validate", "prepare", "launch"])
    }

    func testUpdateJobRoundTripsAndRejectsStaleOrDamagedFiles() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OnlineUpdateJob-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let created = Date(timeIntervalSince1970: 1_800_000_000)
        let job = TemvraUpdateJob(
            parentPID: 42,
            sourceApplication: URL(fileURLWithPath: "/tmp/Temvra-update-1/package/Temvra.app"),
            destinationApplication: URL(fileURLWithPath: "/Applications/Temvra.app"),
            version: "1.0.0",
            workspace: URL(fileURLWithPath: "/tmp/Temvra-update-1"),
            failureMarker: URL(fileURLWithPath: "/tmp/state/update-failure.txt"),
            lifecycleLock: URL(fileURLWithPath: "/tmp/state/lifecycle.lock"),
            updateRequest: URL(fileURLWithPath: "/tmp/state/online-update-request"),
            created: created
        )
        let file = TemvraUpdateJob.file(inLifecycleDir: root)
        XCTAssertEqual(file.lastPathComponent, "online-update-job.json")

        try job.write(to: file)
        XCTAssertEqual(
            try TemvraUpdateJob.read(from: file, now: created.addingTimeInterval(60)),
            job
        )
        XCTAssertThrowsError(try TemvraUpdateJob.read(
            from: file,
            now: created.addingTimeInterval(TemvraUpdateJob.maximumAge + 1)
        ))
        try Data("not a job".utf8).write(to: file)
        XCTAssertThrowsError(try TemvraUpdateJob.read(from: file, now: created))
        XCTAssertThrowsError(try TemvraUpdateJob.read(
            from: root.appendingPathComponent("missing.json"),
            now: created
        ))
    }

    func testUpdateJobLivesNextToTheClientLifecycleLock() {
        let directory = TemvraUpdateJob.clientLifecycleDir(
            home: URL(fileURLWithPath: "/Users/demo")
        )
        XCTAssertEqual(
            directory.path,
            "/Users/demo/Library/Containers/com.codetime.app/Data/Library/Application Support/.codetime-lifecycle"
        )
    }

    func testWaitingForOtherApplicationsIgnoresTheExitedParent() throws {
        // LaunchServices still reports the parent although its exit was confirmed.
        XCTAssertNoThrow(try TemvraUpdateProcesses.waitForOthers(
            bundleIdentifier: "com.codetime.app",
            excluding: 7,
            running: { identifier in
                XCTAssertEqual(identifier, "com.codetime.app")
                return [7]
            },
            pause: { _ in XCTFail("nothing else is running, so nothing is waited for") }
        ))

        // Another process is given time to exit.
        var polls = 0
        var pauses: [TimeInterval] = []
        XCTAssertNoThrow(try TemvraUpdateProcesses.waitForOthers(
            bundleIdentifier: "com.codetime.app",
            excluding: 7,
            running: { _ in
                polls += 1
                return polls <= 3 ? [7, 9] : [7]
            },
            pause: { pauses.append($0) },
            now: { Date(timeIntervalSince1970: 100) }
        ))
        XCTAssertEqual(polls, 4)
        XCTAssertEqual(pauses, [0.1, 0.1, 0.1])

        // A process that stays blocks the update with the timeout.
        var clock = Date(timeIntervalSince1970: 0)
        XCTAssertThrowsError(try TemvraUpdateProcesses.waitForOthers(
            bundleIdentifier: "com.codetime.app",
            excluding: 7,
            timeout: 1,
            running: { _ in [7, 9] },
            pause: { clock = clock.addingTimeInterval($0) },
            now: { clock }
        )) { error in
            guard case TemvraUpdateError.parentRunning = error else {
                return XCTFail("unexpected error \(error)")
            }
        }
    }

    func testUpdateLifecyclePathsStayOutsideReplaceableDataRoot() {
        let paths = AppPaths(
            root: URL(fileURLWithPath: "/tmp/Temvra-OnlineUpdate/Application Support/CodeTime")
        )
        XCTAssertFalse(paths.updateRequest.path.hasPrefix(paths.root.path + "/"))
        XCTAssertFalse(paths.lifecycleLockPath.path.hasPrefix(paths.root.path + "/"))
        XCTAssertEqual(paths.updateRequest.deletingLastPathComponent(), paths.lifecycleDir)
    }
}
