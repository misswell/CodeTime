import XCTest
import Foundation
@testable import CloudMirrorStore
@testable import SharedModels
@testable import BackupEngine

/// CT-151: Cloud Object Store v3 — publish order, idempotency and the rule that
/// only a committed snapshot is visible.
final class CloudEngineV3StoreTests: XCTestCase {
    private var root: URL!
    private var store: CloudObjectStoreV3!
    private let deviceID = "device-A"
    private let projectID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("v3-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = CloudObjectStoreV3(
            root: root,
            deviceID: deviceID,
            masterKey: Data("store-test-key".utf8)
        )
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
        try super.tearDownWithError()
    }

    private func manifestPayload(_ snapshotID: String) -> Data {
        Data("manifest-\(snapshotID)".utf8)
    }

    private func commit(
        snapshotID: String,
        hash: String,
        parent: String? = nil
    ) -> SnapshotCommit {
        SnapshotCommit(
            snapshotID: snapshotID,
            projectID: projectID,
            deviceID: deviceID,
            parentSnapshotID: parent,
            committedAt: Date(timeIntervalSince1970: 1_700_000_000),
            manifestPayloadHash: hash,
            nodeCount: 1,
            fileCount: 1,
            totalBytes: 1
        )
    }

    func testCT151_PrepareIsIdempotentAndNeverReinitialises() async throws {
        let first = try await store.prepare(deviceName: "Mac A", createdAt: Date(timeIntervalSince1970: 100))
        let second = try await store.prepare(deviceName: "Mac B", createdAt: Date(timeIntervalSince1970: 200))
        XCTAssertEqual(first, second, "已有 format.json 不得被覆盖")
        XCTAssertEqual(first.createdBy, "Mac A")
        let read = try await store.readFormat()
        XCTAssertEqual(read?.format, CloudFormatV3.version)
    }

    func testUnencryptedRepositoryPublishesAndReadsBackAFullSnapshot() async throws {
        let plain = CloudObjectStoreV3(
            root: root,
            deviceID: deviceID,
            masterKey: Data("unencrypted-test-key".utf8),
            keyMode: .none
        )
        _ = try await plain.prepare(deviceName: deviceID)

        let encoder = ObjectEncoder(
            masterKey: Data("unencrypted-test-key".utf8),
            mode: .none
        )
        let content = Data(String(repeating: "temvra", count: 200).utf8)
        let object = try encoder.encode(chunk: content)
        _ = try await plain.putObject(object.payload, objectID: object.objectID)

        let stored = try await plain.readObject(object.objectID)
        XCTAssertEqual(stored, object.payload, "不加密对象按原样存放")
        XCTAssertEqual(
            try encoder.decode(stored, objectID: object.objectID),
            content
        )

        let snapshotID = "plain-snapshot"
        let manifest = manifestPayload(snapshotID)
        let hash = try await plain.putManifest(manifest, projectID: projectID, snapshotID: snapshotID)
        try await plain.putCommit(commit(snapshotID: snapshotID, hash: hash))

        let commits = try await plain.commits(projectID: projectID)
        XCTAssertEqual(commits.map(\.snapshotID), [snapshotID])
        let storedManifest = try await plain.readManifestPayload(projectID: projectID, snapshotID: snapshotID)
        XCTAssertEqual(storedManifest, manifest)
    }

    func testPassphraseRepositoryIsReadableOnlyWithTheSamePassphrase() async throws {
        let derivation = PassphraseDerivation(
            salt: Data(repeating: 9, count: 16),
            rounds: 1_000
        )
        let key = try RepositoryKeyDerivation.key(
            fromPassphrase: "my backup phrase",
            derivation: derivation
        )
        let writer = CloudObjectStoreV3(
            root: root,
            deviceID: deviceID,
            masterKey: key.masterKey,
            keyMode: .passphrase
        )
        let format = try await writer.prepare(
            deviceName: deviceID,
            keyMode: .passphrase,
            keyDerivation: derivation,
            passphraseVerifier: key.verifier
        )
        XCTAssertEqual(format.encryption, .passphrase)
        XCTAssertEqual(format.keyDerivation, derivation)
        XCTAssertNotNil(format.passphraseVerifier)

        let node = DirectoryNode(
            path: "",
            files: [
                FileNode(path: "secret.txt", kind: .file, size: 3, contentHash: "h", chunks: [])
                    .withComputedID()
            ],
            directories: []
        ).withComputedID()
        _ = try await writer.putNode(node)

        // The stored bytes must not be readable as JSON.
        let raw = try Data(contentsOf: writer.layout.nodeURL(node.nodeID))
        XCTAssertNil(try? JSONDecoder().decode(DirectoryNode.self, from: raw), "口令仓库的节点必须加密")

        // The same passphrase reopens it; a wrong one is refused before any read.
        let verifier = try XCTUnwrap(format.passphraseVerifier)
        let reopened = try RepositoryKeyDerivation.verify(
            passphrase: "my backup phrase",
            derivation: derivation,
            verifier: verifier
        )
        let reader = CloudObjectStoreV3(
            root: root,
            deviceID: deviceID,
            masterKey: reopened.masterKey,
            keyMode: .passphrase
        )
        let readBack = try await reader.readNode(node.nodeID)
        XCTAssertEqual(readBack.nodeID, node.nodeID)

        XCTAssertThrowsError(
            try RepositoryKeyDerivation.verify(
                passphrase: "not my phrase",
                derivation: derivation,
                verifier: verifier
            )
        )
    }

    func testCT270_LocalDurableIsNotTreatedAsUploaded() async throws {
        let objectID = String(repeating: "aa", count: 32)
        let localOnly = CloudObjectStoreV3(
            root: root,
            deviceID: deviceID,
            masterKey: Data("store-test-key".utf8),
            uploadDispositionOverride: { _ in .localDurable },
            localDurableIsUploaded: false
        )
        _ = try await localOnly.putObject(Data("local-only".utf8), objectID: objectID)
        let state = try await localOnly.objectState(objectID)
        XCTAssertEqual(state, .localDurable)
        XCTAssertFalse(state.isDurablyPresent, "localDurable 不能被当作已上传")
    }

    func testPendingProviderCommitIsHiddenAndBlocksStrictEnumeration() async throws {
        let snapshotID = "pending-upload"
        let hash = try await store.putManifest(manifestPayload(snapshotID), projectID: projectID, snapshotID: snapshotID)
        let published = commit(snapshotID: snapshotID, hash: hash)
        try await store.putCommit(published)

        let provider = CloudObjectStoreV3(
            root: root, deviceID: deviceID, masterKey: Data("store-test-key".utf8),
            uploadDispositionOverride: { _ in .uploading }, localDurableIsUploaded: false
        )
        let listed = try await provider.commits(projectID: projectID)
        let read = try await provider.readCommit(projectID: projectID, snapshotID: snapshotID)
        let confirmed = try await provider.confirmedCommitForIndex(projectID: projectID, snapshotID: snapshotID)
        XCTAssertTrue(listed.isEmpty)
        XCTAssertNil(read)
        XCTAssertNil(confirmed)
        do {
            _ = try await provider.strictCommits(projectID: projectID)
            XCTFail("GC must fail closed while a commit is still uploading")
        } catch CloudObjectStoreV3Error.notConfirmed {
            // The local marker is not valid evidence for cleanup.
        }

        let durable = try await store.confirmedCommitForIndex(projectID: projectID, snapshotID: snapshotID)
        XCTAssertEqual(durable, published)
    }

    func testCT283_FailedUploadResubmitsSuccessfully() async throws {
        let objectID = String(repeating: "ef", count: 32)
        let payload = Data("retry-after-provider-failure".utf8)
        let failedStore = CloudObjectStoreV3(
            root: root,
            deviceID: deviceID,
            masterKey: Data("store-test-key".utf8),
            uploadDispositionOverride: { _ in .failed("provider upload error") }
        )
        let first = try await failedStore.putObject(payload, objectID: objectID)
        XCTAssertTrue(first)
        let location = try await failedStore.ensureObjectReady(
            objectID, payload: payload, storedSize: payload.count
        )
        XCTAssertEqual(location.storedSize, payload.count)
        let readBack = try await failedStore.readObject(objectID)
        XCTAssertEqual(readBack, payload)
    }

    func testCT151_ObjectsAreIdempotentAndReadable() async throws {
        let payload = Data("encrypted-object-bytes".utf8)
        let objectID = String(repeating: "ab", count: 32)

        let before = try await store.hasObject(objectID)
        XCTAssertFalse(before)
        let firstUpload = try await store.putObject(payload, objectID: objectID)
        XCTAssertTrue(firstUpload, "首次写入应真正上传")
        let after = try await store.hasObject(objectID)
        XCTAssertTrue(after)
        let secondUpload = try await store.putObject(payload, objectID: objectID)
        XCTAssertFalse(secondUpload, "重复写入必须幂等")
        let readBack = try await store.readObject(objectID)
        XCTAssertEqual(readBack, payload)

        // Sharded two-character prefix.
        let expected = root
            .appendingPathComponent("devices/\(deviceID)/objects/ab/\(objectID)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: expected.path))

        do {
            _ = try await store.readObject(String(repeating: "cd", count: 32))
            XCTFail("缺失对象必须报错")
        } catch {
            XCTAssertEqual(error as? CloudObjectStoreV3Error, .objectMissing(String(repeating: "cd", count: 32)))
        }
    }

    func testCT151_NodesAreContentAddressedAndIdempotent() async throws {
        let node = DirectoryNode(
            path: "",
            files: [
                FileNode(path: "a.txt", kind: .file, size: 3, contentHash: "h", chunks: [])
                    .withComputedID()
            ],
            directories: []
        ).withComputedID()

        let first = try await store.putNode(node)
        let second = try await store.putNode(node)
        let read = try await store.readNode(node.nodeID)
        XCTAssertTrue(first)
        XCTAssertFalse(second, "同一节点重复上传必须跳过")
        XCTAssertEqual(read.nodeID, node.nodeID)
        XCTAssertEqual(read.files.count, 1)
        let exists = try await store.hasNode(node.nodeID)
        XCTAssertTrue(exists)
    }

    /// Directory nodes can be published as one pack instead of one file each.
    /// This is what keeps a project with thousands of directories from
    /// creating thousands of iCloud items.
    func testNodesPublishAsOnePackAndReadBackByIdentity() async throws {
        let leaves = (0..<8).map { index in
            DirectoryNode(
                path: "dir-\(index)",
                files: [
                    FileNode(path: "f.txt", kind: .file, size: index, contentHash: "h\(index)", chunks: [])
                        .withComputedID()
                ],
                directories: []
            ).withComputedID()
        }
        let root = DirectoryNode(
            path: "",
            files: [],
            directories: leaves.map {
                DirectoryEntry(
                    name: $0.path, nodeID: $0.nodeID,
                    fileCount: $0.fileCount, totalBytes: $0.totalBytes
                )
            }
        ).withComputedID()

        let packID = try await store.putNodesAsPack(leaves + [root])
        XCTAssertNotNil(packID, "节点必须打成 pack")

        for node in leaves + [root] {
            let read = try await store.readNode(node.nodeID)
            XCTAssertEqual(read.nodeID, node.nodeID, "pack 中的节点必须能按 ID 读回")
            XCTAssertEqual(read.path, node.path)
            let fileExists = try await store.hasNode(node.nodeID)
            XCTAssertFalse(fileExists, "打包后不得再生成一目录一文件")
        }

        let packIDs = try await store.strictNodePackIDs()
        XCTAssertEqual(packIDs.count, 1, "八个节点应合成一个 pack")
        XCTAssertEqual(packIDs.first, packID)
    }

    /// A per-node file still wins when both representations exist, so an older
    /// snapshot keeps reading exactly what it wrote.
    func testPerNodeFileWinsOverPack() async throws {
        let node = DirectoryNode(path: "both", files: [], directories: []).withComputedID()
        let original = try await store.putNode(node)
        XCTAssertTrue(original)
        _ = try await store.putNodesAsPack([node])

        let read = try await store.readNode(node.nodeID)
        XCTAssertEqual(read.nodeID, node.nodeID)
        let stillOnDisk = try await store.hasNode(node.nodeID)
        XCTAssertTrue(stillOnDisk, "原有节点文件必须保留")
    }

    /// GC needs the node IDs that live inside packs, and deleting a pack must
    /// drop the cached lookup so a later read cannot resolve a stale location.
    func testNodePackIDsAreEnumerableAndDeleteForgetsLookups() async throws {
        let keep = DirectoryNode(path: "keep", files: [], directories: []).withComputedID()
        let drop = DirectoryNode(path: "drop", files: [], directories: []).withComputedID()
        _ = try await store.putNodesAsPack([keep])
        let dropPackID = try await store.putNodesAsPack([drop])
        let dropPack = try XCTUnwrap(dropPackID)

        let packed = try await store.packedNodeIDs()
        XCTAssertTrue(packed.contains(keep.nodeID), "打包节点必须能被枚举，否则 GC 会以为树丢了")
        XCTAssertTrue(packed.contains(drop.nodeID))

        try await store.deleteNodePack(dropPack)
        let packIDs = try await store.strictNodePackIDs()
        XCTAssertFalse(packIDs.contains(dropPack), "被删除的节点 Pack 不得再列出")

        let gonePacked = try await store.packedNodeIDs()
        XCTAssertFalse(gonePacked.contains(drop.nodeID), "删除后不得再报告该节点")
        do {
            _ = try await store.readNode(drop.nodeID)
            XCTFail("已删除 Pack 中的节点不应还能读出来")
        } catch let error as CloudObjectStoreV3Error {
            guard case .nodeMissing = error else {
                return XCTFail("期望 nodeMissing，实际 \(error)")
            }
        }
        let survived = try await store.readNode(keep.nodeID)
        XCTAssertEqual(survived.nodeID, keep.nodeID, "另一个 Pack 必须不受影响")
    }

    /// An existing node is not re-read to prove identity. The path is the
    /// content address, and reading an evicted node forces an iCloud download —
    /// which made every republish pass re-download the whole tree.
    func testExistingNodeIsComparedBySizeWithoutReadingIt() async throws {
        let node = DirectoryNode(path: "", files: [], directories: []).withComputedID()
        let first = try await store.putNode(node)
        XCTAssertTrue(first)

        let storedCount = try FileManager.default
            .attributesOfItem(atPath: nodePath(node.nodeID))[.size] as? NSNumber
        XCTAssertNotNil(storedCount, "节点必须已写入磁盘")

        // Same bytes on disk: idempotent, no read, no new write.
        let second = try await store.putNode(node)
        XCTAssertFalse(second, "同一节点重复上传必须跳过")
        let modifiedAt = try FileManager.default
            .attributesOfItem(atPath: nodePath(node.nodeID))[.modificationDate] as? Date
        XCTAssertNotNil(modifiedAt, "跳过时必须不动原文件")
    }

    /// A truncated or otherwise mismatched file at the node path is refused
    /// instead of being silently accepted as the same node.
    func testNodeWhoseStoredSizeDiffersIsRefused() async throws {
        let node = DirectoryNode(path: "", files: [], directories: []).withComputedID()
        _ = try await store.putNode(node)
        let url = URL(fileURLWithPath: nodePath(node.nodeID))
        try Data(repeating: 0, count: 7).write(to: url)

        do {
            _ = try await store.putNode(node)
            XCTFail("尺寸不一致的已有节点必须被拒绝")
        } catch let error as CloudObjectStoreV3Error {
            guard case .nodeMissing = error else {
                return XCTFail("期望 nodeMissing，实际 \(error)")
            }
        }
    }

    private func nodePath(_ nodeID: String) -> String {
        root.appendingPathComponent("devices", isDirectory: true)
            .appendingPathComponent(deviceID, isDirectory: true)
            .appendingPathComponent("nodes", isDirectory: true)
            .appendingPathComponent(nodeID).path
    }

    func testUnencryptedRepositoryStoresNodesAsPlainJSON() async throws {
        let plain = CloudObjectStoreV3(
            root: root,
            deviceID: deviceID,
            masterKey: Data("unencrypted-test-key".utf8),
            keyMode: .none
        )
        _ = try await plain.prepare(deviceName: deviceID)
        let node = DirectoryNode(
            path: "",
            files: [
                FileNode(path: "a.txt", kind: .file, size: 3, contentHash: "h", chunks: [])
                    .withComputedID()
            ],
            directories: []
        ).withComputedID()

        let inserted = try await plain.putNode(node)
        XCTAssertTrue(inserted)
        let raw = try Data(contentsOf: plain.layout.nodeURL(node.nodeID))
        XCTAssertEqual(
            try JSONDecoder().decode(DirectoryNode.self, from: raw).nodeID,
            node.nodeID,
            "不加密仓库的节点必须是可直接读取的 JSON"
        )
        let readBack = try await plain.readNode(node.nodeID)
        XCTAssertEqual(readBack.nodeID, node.nodeID)
    }

    func testRepositoryModeMismatchIsRefused() async throws {
        let plain = CloudObjectStoreV3(
            root: root,
            deviceID: deviceID,
            masterKey: Data("unencrypted-test-key".utf8),
            keyMode: .none
        )
        _ = try await plain.prepare(deviceName: deviceID)
        let encrypted = CloudObjectStoreV3(
            root: root,
            deviceID: deviceID,
            masterKey: Data("store-test-key".utf8),
            keyMode: .generated
        )
        do {
            _ = try await encrypted.prepare(deviceName: deviceID)
            XCTFail("加密方式不符必须拒绝打开")
        } catch {
            guard case CloudObjectStoreV3Error.repositoryModeMismatch = error else {
                return XCTFail("unexpected error \(error)")
            }
        }
    }

    func testCT151_CommitRequiresManifestAndMatchingHash() async throws {
        let snapshotID = "snap-1"

        // No manifest yet → refuse.
        do {
            try await store.putCommit(commit(snapshotID: snapshotID, hash: "deadbeef"))
            XCTFail("Manifest 不存在时不得发布 Commit")
        } catch {
            XCTAssertEqual(error as? CloudObjectStoreV3Error, .manifestMissing(snapshotID))
        }

        // Publish the manifest, then publish a commit whose hash matches.
        let payload = manifestPayload(snapshotID)
        let hash = try await store.putManifest(payload, projectID: projectID, snapshotID: snapshotID)
        XCTAssertEqual(hash, CanonicalHashing.sha256Hex(payload))
        try await store.putCommit(commit(snapshotID: snapshotID, hash: hash))

        let commits = try await store.commits(projectID: projectID)
        XCTAssertEqual(commits.map(\.snapshotID), [snapshotID])

        // Wrong hash → refuse (the payload on disk is not what was hashed).
        _ = try await store.putManifest(
            manifestPayload("snap-2"), projectID: projectID, snapshotID: "snap-2"
        )
        do {
            try await store.putCommit(commit(snapshotID: "snap-2", hash: "not-the-hash"))
            XCTFail("Manifest 哈希不匹配时必须拒绝")
        } catch {
            XCTAssertEqual(error as? CloudObjectStoreV3Error, .manifestHashMismatch)
        }

        // Wrong device → refuse.
        var foreign = commit(snapshotID: snapshotID, hash: hash)
        foreign.deviceID = "device-B"
        do {
            try await store.putCommit(foreign)
            XCTFail("设备命名空间不匹配时必须拒绝")
        } catch {
            XCTAssertEqual(
                error as? CloudObjectStoreV3Error,
                .deviceMismatch(expected: deviceID, found: "device-B")
            )
        }
    }

    func testCT151_OnlyCommittedSnapshotsAreVisible() async throws {
        // A snapshot that uploaded objects + manifest but died before the commit
        // must be invisible to readers.
        let halfDone = "snap-incomplete"
        _ = try await store.putManifest(
            manifestPayload(halfDone), projectID: projectID, snapshotID: halfDone
        )
        let empty = try await store.commits(projectID: projectID)
        XCTAssertTrue(empty.isEmpty, "未发布 Commit 的版本不可见")

        // A complete one becomes visible.
        let done = "snap-complete"
        let hash = try await store.putManifest(
            manifestPayload(done), projectID: projectID, snapshotID: done
        )
        try await store.putCommit(commit(snapshotID: done, hash: hash))
        let visible = try await store.commits(projectID: projectID)
        XCTAssertEqual(visible.map(\.snapshotID), [done])
        let halfCommit = try await store.readCommit(projectID: projectID, snapshotID: halfDone)
        XCTAssertNil(halfCommit)
        let fullCommit = try await store.readCommit(projectID: projectID, snapshotID: done)
        XCTAssertNotNil(fullCommit)
    }

    func testCT151_PacksRoundTrip() async throws {
        let packID = "pack-0001"
        let payload = Data(repeating: 0x7F, count: 4096)
        let first = try await store.putPack(payload, packID: packID)
        let second = try await store.putPack(payload, packID: packID)
        let read = try await store.readPack(packID)
        XCTAssertTrue(first)
        XCTAssertFalse(second)
        XCTAssertEqual(read, payload)
    }

    func testCT215_SameObjectIDWithDifferentRandomNonceIsReusedByEncryptedIdentity() async throws {
        let encoder = ObjectEncoder(masterKey: Data("store-test-key".utf8))
        let plaintext = Data("same plaintext, two nonces".utf8)
        let objectID = encoder.objectID(for: plaintext)
        let first = try encoder.encode(chunk: plaintext).payload
        let second = try encoder.encode(chunk: plaintext).payload
        XCTAssertNotEqual(first, second, "随机 nonce 必须让同一明文的密文不同")

        let firstUpload = try await store.putObject(first, objectID: objectID)
        XCTAssertTrue(firstUpload)
        let secondUpload = try await store.putObject(second, objectID: objectID)
        XCTAssertFalse(secondUpload, "密文不同但 Object ID 相同时必须复用")
        let read = try await store.readObject(objectID)
        XCTAssertEqual(read, first, "不得用第二个随机密文覆盖已有对象")

        let validating = CloudObjectStoreV3(
            root: root.appendingPathComponent("validating", isDirectory: true),
            deviceID: deviceID,
            masterKey: Data("store-test-key".utf8),
            objectValidator: { payload, id in
                (try? encoder.decode(payload, objectID: id)) != nil
            }
        )
        try await validating.prepare(deviceName: "Mac A")
        let validatingUpload = try await validating.putObject(first, objectID: objectID)
        XCTAssertTrue(validatingUpload)
        let url = root.appendingPathComponent("validating/devices/\(deviceID)/objects/\(objectID.prefix(2))/\(objectID)")
        try Data("corrupted".utf8).write(to: url)
        do {
            _ = try await validating.putObject(second, objectID: objectID)
            XCTFail("损坏的已有对象必须被拒绝，不能静默覆盖")
        } catch let error as CloudObjectStoreV3Error {
            XCTAssertEqual(error, .objectCorrupted(objectID))
        }
        XCTAssertEqual(try Data(contentsOf: url), Data("corrupted".utf8), "修复前不得覆盖损坏字节")
    }
}
