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

    func testUniversalArchitectureValidationUsesOneArchitecturePerLipoCall() {
        let binary = URL(fileURLWithPath: "/tmp/Temvra")
        XCTAssertEqual(
            TemvraUpdatePackage.architectureVerificationArguments(for: binary),
            [
                ["/tmp/Temvra", "-verify_arch", "arm64"],
                ["/tmp/Temvra", "-verify_arch", "x86_64"],
            ]
        )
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

    func testUpdateLifecyclePathsStayOutsideReplaceableDataRoot() {
        let paths = AppPaths(
            root: URL(fileURLWithPath: "/tmp/Temvra-OnlineUpdate/Application Support/CodeTime")
        )
        XCTAssertFalse(paths.updateRequest.path.hasPrefix(paths.root.path + "/"))
        XCTAssertFalse(paths.lifecycleLockPath.path.hasPrefix(paths.root.path + "/"))
        XCTAssertEqual(paths.updateRequest.deletingLastPathComponent(), paths.lifecycleDir)
    }
}
