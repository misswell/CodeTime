import XCTest
@testable import BackupEngine
@testable import CloudMirrorStore
@testable import CodeTimeSecurity
@testable import SharedModels

/// Switching encryption mode must never rewrite or orphan published data: the
/// old key is carried in the ring (and sealed into `format.json`) so every
/// earlier version stays readable while new writes use the new mode.
final class RepositoryKeyRingTests: XCTestCase {
    private var root: URL!
    private let deviceID = "device-ring"
    private let projectID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
    private let generatedKey = Data(repeating: 5, count: 32)

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("v3-ring-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
        try super.tearDownWithError()
    }

    private func material(_ mode: RepositoryKeyMode, _ key: Data) -> RepositoryKeyMaterial {
        RepositoryKeyMaterial(mode: mode, masterKey: key)
    }

    func testSwitchingPutsTheOldKeyInHistoryOnce() {
        let first = material(.generated, generatedKey)
        let second = material(.passphrase, Data(repeating: 7, count: 32))
        var ring = RepositoryKeyRing(current: first)
        ring = ring.switching(to: second)
        XCTAssertEqual(ring.current, second)
        XCTAssertEqual(ring.previous, [first])

        // Switching back restores the first key and retires the second, without
        // duplicating an entry that is already known.
        ring = ring.switching(to: first)
        XCTAssertEqual(ring.current, first)
        XCTAssertEqual(ring.previous, [second])

        ring = ring.switching(to: first)
        XCTAssertEqual(ring.previous, [second], "切换到同一个密钥不应堆积历史")
    }

    func testEncoderReadsObjectsWrittenBeforeTheSwitch() throws {
        let passphraseKey = try RepositoryKeyDerivation.key(
            fromPassphrase: "before the switch",
            derivation: PassphraseDerivation(salt: Data(repeating: 3, count: 16), rounds: 1_000)
        )
        let chunk = Data(String(repeating: "legacy-version-", count: 300).utf8)

        // Written while the repository was encrypted.
        let oldEncoder = ObjectEncoder(
            masterKey: passphraseKey.masterKey, mode: .passphrase
        )
        let oldObject = try oldEncoder.encode(chunk: chunk)

        // After switching to the app key, the old object must still open.
        let ring = RepositoryKeyRing(
            current: material(.generated, generatedKey),
            previous: [material(.passphrase, passphraseKey.masterKey)]
        )
        let newEncoder = ObjectEncoder(keyRing: ring)
        XCTAssertEqual(
            try newEncoder.decode(oldObject.payload, objectID: oldObject.objectID),
            chunk
        )

        // New writes use the current key only.
        let newObject = try newEncoder.encode(chunk: chunk)
        XCTAssertNotEqual(newObject.objectID, oldObject.objectID)
        XCTAssertNoThrow(
            try ObjectEncoder(masterKey: generatedKey, mode: .generated)
                .decode(newObject.payload, objectID: newObject.objectID)
        )
        XCTAssertThrowsError(
            try ObjectEncoder(masterKey: generatedKey, mode: .generated)
                .decode(oldObject.payload, objectID: oldObject.objectID)
        )
    }

    func testEncoderReadsPlaintextObjectAfterSwitchToEncrypted() throws {
        let chunk = Data("written while unencrypted".utf8)
        let plainObject = try ObjectEncoder(
            masterKey: RepositoryKey.unencrypted.masterKey, mode: .none
        ).encode(chunk: chunk)

        let ring = RepositoryKeyRing(
            current: material(.generated, generatedKey),
            previous: [material(.none, RepositoryKey.unencrypted.masterKey)]
        )
        XCTAssertEqual(
            try ObjectEncoder(keyRing: ring).decode(
                plainObject.payload, objectID: plainObject.objectID
            ),
            chunk
        )
    }

    func testStoreReadsNodeWrittenBeforeTheSwitch() async throws {
        let passphraseKey = try RepositoryKeyDerivation.key(
            fromPassphrase: "node before switch",
            derivation: PassphraseDerivation(salt: Data(repeating: 4, count: 16), rounds: 1_000)
        )
        let node = DirectoryNode(
            path: "",
            files: [FileNode(path: "a.txt", kind: .file, size: 3)],
            directories: []
        ).withComputedID()

        let oldStore = CloudObjectStoreV3(
            root: root, deviceID: deviceID,
            masterKey: passphraseKey.masterKey, keyMode: .passphrase
        )
        _ = try await oldStore.putNode(node)

        let newStore = CloudObjectStoreV3(
            root: root, deviceID: deviceID,
            keyRing: RepositoryKeyRing(
                current: material(.generated, generatedKey),
                previous: [material(.passphrase, passphraseKey.masterKey)]
            )
        )
        let readBack = try await newStore.readNode(node.nodeID)
        XCTAssertEqual(readBack, node)

        // A ring that lacks the old key must not silently return garbage.
        let wrongStore = CloudObjectStoreV3(
            root: root, deviceID: deviceID, masterKey: Data(repeating: 8, count: 32)
        )
        do {
            _ = try await wrongStore.readNode(node.nodeID)
            XCTFail("缺少旧密钥时必须失败")
        } catch {
            // Expected: the node cannot be authenticated.
        }
    }

    func testFormatRewriteRecordsSealedPreviousKeys() async throws {
        let passphraseKey = try RepositoryKeyDerivation.key(
            fromPassphrase: "first key",
            derivation: PassphraseDerivation(salt: Data(repeating: 6, count: 16), rounds: 1_000)
        )
        let store = CloudObjectStoreV3(
            root: root, deviceID: deviceID,
            masterKey: passphraseKey.masterKey, keyMode: .passphrase
        )
        _ = try await store.prepare(
            deviceName: deviceID,
            keyMode: .passphrase,
            keyDerivation: passphraseKey.derivation,
            passphraseVerifier: passphraseKey.verifier
        )

        let newKey = Data(repeating: 11, count: 32)
        let sealed = try CryptoBox.seal(
            passphraseKey.masterKey,
            masterKey: newKey,
            context: CloudObjectStoreV3.previousKeyContext
        )
        let switched = CloudObjectStoreV3(
            root: root, deviceID: deviceID, masterKey: newKey, keyMode: .generated
        )
        try await switched.rewriteFormatForModeSwitch(
            previousKeys: [
                CloudObjectStoreV3.PreviousKeyRecord(mode: .passphrase, sealedKey: sealed)
            ],
            keyDerivation: nil,
            passphraseVerifier: nil
        )

        let format = try await CloudObjectStoreV3.readFormatFile(root: root)
        XCTAssertEqual(format?.encryption, .generated)
        XCTAssertNil(format?.keyDerivation)
        XCTAssertEqual(format?.previousKeys?.count, 1)
        XCTAssertEqual(format?.previousKeys?.first?.mode, .passphrase)
        let opened = try CryptoBox.open(
            try XCTUnwrap(format?.previousKeys?.first?.sealedKey),
            masterKey: newKey,
            context: CloudObjectStoreV3.previousKeyContext
        )
        XCTAssertEqual(opened, passphraseKey.masterKey, "旧密钥必须可由新密钥解开")
    }

    func testSealedPreviousKeyCannotBeReplayedAsNodeOrManifest() throws {
        let newKey = Data(repeating: 12, count: 32)
        let sealed = try CryptoBox.seal(
            Data(repeating: 13, count: 32),
            masterKey: newKey,
            context: CloudObjectStoreV3.previousKeyContext
        )
        XCTAssertThrowsError(
            try CryptoBox.open(
                sealed, masterKey: newKey, context: "v3:node:deadbeef"
            )
        )
        XCTAssertThrowsError(
            try CryptoBox.open(
                sealed, masterKey: newKey,
                context: "v3:manifest:AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE:snap"
            )
        )
    }
}
