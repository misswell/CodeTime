import XCTest
import Foundation
@testable import BackupEngine
@testable import CloudMirrorStore
@testable import Persistence
@testable import SharedModels

/// CT330: a first backup completes locally while iCloud is still reporting the
/// 4355/uploading state. No Commit may appear until the Provider confirms the
/// object queue, and a later publisher pass must finish the same snapshot.
final class DeferredCloudPublishTests: XCTestCase {
    private var workspace: URL!
    private let masterKey = Data("deferred-cloud-publish-test-key".utf8)

    override func setUpWithError() throws {
        try super.setUpWithError()
        workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("deferred-publish-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let workspace {
            try? FileManager.default.removeItem(at: workspace)
        }
        try super.tearDownWithError()
    }

    func testCT330_ProviderPendingDoesNotBlockLocalSnapshotOrPublishCommitEarly() async throws {
        let source = workspace.appendingPathComponent("source", isDirectory: true)
        let cloud = workspace.appendingPathComponent("cloud", isDirectory: true)
        let spool = workspace.appendingPathComponent("spool/pending", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("first\n".utf8).write(to: source.appendingPathComponent("README.md"))
        try Data("second\n".utf8).write(to: source.appendingPathComponent("main.swift"))

        let disposition = DispositionBox(.failed("NSCocoaErrorDomain 4355"))
        let store = CloudObjectStoreV3(
            root: cloud,
            deviceID: "test-device",
            masterKey: masterKey,
            uploadDispositionOverride: { _ in await disposition.value },
            localDurableIsUploaded: false
        )
        try await store.prepare(deviceName: "Test Mac")
        let database = try SQLiteStore(
            path: workspace.appendingPathComponent("index.sqlite").path
        )
        let queue = UploadQueue.verifyingV3(
            store: store,
            index: database,
            configuration: UploadQueueConfiguration(
                spoolRoot: spool,
                maxRetries: 8,
                retryBaseDelay: 0,
                deferCloudPublish: true
            ),
            masterKey: masterKey
        )
        let projectID = UUID()
        let snapshotID = UUID().uuidString
        let engine = CloudFirstBackupEngine(
            masterKey: masterKey,
            deviceID: "test-device",
            index: database,
            sink: queue,
            options: BackupRunOptions(packObjectsUpTo: nil)
        )

        let local = try await engine.run(
            projectID: projectID,
            root: source,
            matcher: ExclusionMatcher(rules: []),
            snapshotID: snapshotID
        )
        XCTAssertFalse(local.committed)
        XCTAssertTrue(local.pendingCloudPublish)
        let commitsWhilePending = try await store.commits(projectID: projectID)
        XCTAssertTrue(commitsWhilePending.isEmpty)
        let initialIntents = try await database.pendingCloudPublishes(limit: 10)
        XCTAssertEqual(initialIntents.count, 1)
        XCTAssertEqual(initialIntents.first?.localIndexImported, true)
        let pending = await queue.status()
        XCTAssertGreaterThan(pending.pendingTasks, 0)

        // Simulate a crash after the prepared index was imported but before the
        // intent flag became durable. The publisher must import it idempotently.
        var recoveryIntent = try XCTUnwrap(initialIntents.first)
        recoveryIntent.localIndexImported = false
        try await database.enqueueCloudPublish(recoveryIntent)

        await disposition.set(.uploaded)
        let publisher = CloudSnapshotPublisher(
            queue: queue,
            sink: store,
            source: store,
            index: database,
            onPublished: { _ in }
        )
        let published = await publisher.publishPending()

        XCTAssertEqual(published.publishedSnapshots, [snapshotID])
        XCTAssertFalse(published.hasPendingWork)
        let finalCommits = try await store.commits(projectID: projectID)
        let finalCommitIDs: [String] = finalCommits.map { $0.snapshotID }
        XCTAssertEqual(finalCommitIDs, [snapshotID])
        let remainingIntents = try await database.pendingCloudPublishes(limit: 10)
        XCTAssertEqual(remainingIntents.count, 0)
        let record = try await database.snapshotRecord(snapshotID)
        XCTAssertEqual(record?.commitState, .committed)
        XCTAssertEqual(record?.uploadState, .uploaded)
    }
}

private actor DispositionBox {
    private var stored: CloudAccessCoordinator.UploadDisposition

    init(_ stored: CloudAccessCoordinator.UploadDisposition) {
        self.stored = stored
    }

    var value: CloudAccessCoordinator.UploadDisposition {
        stored
    }

    func set(_ value: CloudAccessCoordinator.UploadDisposition) {
        stored = value
    }
}
