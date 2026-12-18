import Foundation
import Darwin
import SharedModels
import CodeTimeSecurity

public enum CloudObjectStoreV3Error: LocalizedError, Sendable, Equatable {
    case objectMissing(String)
    case nodeMissing(String)
    case manifestMissing(String)
    case manifestHashMismatch
    case commitBeforeManifest
    case deviceMismatch(expected: String, found: String)
    case notConfirmed(String)
    /// Existing bytes are not the object they claim to be. Never overwrite
    /// silently; the caller must report corruption or run an explicit repair.
    case objectCorrupted(String)
    /// The repository was created with a different encryption mode.
    case repositoryModeMismatch(expected: String, found: String)

    public var errorDescription: String? {
        switch self {
        case .objectMissing(let id): return "云端数据对象缺失：\(id)"
        case .nodeMissing(let id): return "云端目录节点缺失：\(id)"
        case .manifestMissing(let id): return "云端版本清单缺失：\(id)"
        case .manifestHashMismatch: return "云端版本清单哈希不一致"
        case .commitBeforeManifest: return "版本清单尚未就绪"
        case .deviceMismatch(let expected, let found): return "设备命名空间不符：\(found)，应为 \(expected)"
        case .notConfirmed(let detail): return detail
        case .objectCorrupted(let id): return "云端数据对象校验失败：\(id)"
        case .repositoryModeMismatch(let expected, let found):
            return "备份仓库的加密方式不符：\(found)，应为 \(expected)"
        }
    }

    public var diagnosticCode: String {
        switch self {
        case .objectMissing, .nodeMissing:
            return "ICLOUD_OBJECT_CORRUPTED"
        case .manifestMissing, .manifestHashMismatch, .commitBeforeManifest:
            return "ICLOUD_MANIFEST_UNREADABLE"
        case .deviceMismatch, .notConfirmed:
            return "ICLOUD_UPLOAD_FAILED"
        case .objectCorrupted, .repositoryModeMismatch:
            return "ICLOUD_OBJECT_CORRUPTED"
        }
    }
}

/// Cloud Format v3 object storage.
///
/// Layout (`<root>` = `iCloud Drive/CodeTime/v3`):
///
///     format.json
///     devices/<deviceID>/objects/<ab>/<objectID>
///     devices/<deviceID>/packs/<packID>
///     devices/<deviceID>/nodes/<nodeID>
///     devices/<deviceID>/projects/<projectID>/manifests/<snapshotID>.enc
///     devices/<deviceID>/projects/<projectID>/snapshots/<snapshotID>.commit
///     devices/<deviceID>/tombstones/
///     devices/<deviceID>/recovery-info.enc
///
/// Publish order is enforced here, not by convention: a commit marker can only be
/// written when the manifest it names already exists AND its bytes still hash to
/// the value recorded in the marker. Everything before the commit is idempotent —
/// re-running a backup never rewrites an existing object.
///
/// Object names are `objectID` (HMAC of the content), so nothing in iCloud
/// discloses the plaintext hash or the project path.
public struct CloudObjectStoreV3: Sendable {
    public static let defaultUploadTimeout = CloudAccessCoordinator.defaultUploadTimeout

    public struct Layout: Sendable {
        public let root: URL
        public let deviceID: String

        public init(root: URL, deviceID: String) {
            self.root = root
            self.deviceID = deviceID
        }

        public var deviceRoot: URL {
            root.appendingPathComponent("devices", isDirectory: true)
                .appendingPathComponent(deviceID, isDirectory: true)
        }

        public var formatFile: URL { root.appendingPathComponent(CloudFormatV3.formatFile) }

        public func objectURL(_ objectID: String) -> URL {
            let prefix = String(objectID.prefix(2))
            return deviceRoot.appendingPathComponent("objects", isDirectory: true)
                .appendingPathComponent(prefix, isDirectory: true)
                .appendingPathComponent(objectID)
        }

        public func packURL(_ packID: String) -> URL {
            deviceRoot.appendingPathComponent("packs", isDirectory: true)
                .appendingPathComponent(packID)
        }

        public func nodeURL(_ nodeID: String) -> URL {
            deviceRoot.appendingPathComponent("nodes", isDirectory: true)
                .appendingPathComponent(nodeID)
        }

        /// Directory nodes are also published in packs. One iCloud item per
        /// directory does not scale: a large project has thousands of them and
        /// iCloud confirms a tiny file no faster than a large one.
        public var nodePacksDir: URL {
            deviceRoot.appendingPathComponent("node-packs", isDirectory: true)
        }

        public func nodePackURL(_ packID: String) -> URL {
            nodePacksDir.appendingPathComponent(packID)
        }

        public func projectDir(_ projectID: UUID) -> URL {
            deviceRoot.appendingPathComponent("projects", isDirectory: true)
                .appendingPathComponent(projectID.uuidString, isDirectory: true)
        }

        public func manifestURL(projectID: UUID, snapshotID: String) -> URL {
            projectDir(projectID).appendingPathComponent("manifests", isDirectory: true)
                .appendingPathComponent("\(snapshotID).enc")
        }

        public func commitURL(projectID: UUID, snapshotID: String) -> URL {
            projectDir(projectID).appendingPathComponent("snapshots", isDirectory: true)
                .appendingPathComponent("\(snapshotID).commit")
        }

        public var tombstonesDir: URL {
            deviceRoot.appendingPathComponent("tombstones", isDirectory: true)
        }

        public var recoveryInfoURL: URL {
            deviceRoot.appendingPathComponent("recovery-info.enc")
        }

        public var deviceRecordURL: URL {
            deviceRoot.appendingPathComponent("device.json")
        }

        /// GC epochs and acks live at the container root, not inside one device
        /// namespace: every device must be able to see the plan it has to confirm.
        public var gcDir: URL { root.appendingPathComponent("gc", isDirectory: true) }
        public var epochsDir: URL { gcDir.appendingPathComponent("epochs", isDirectory: true) }
        public func epochURL(_ id: String) -> URL {
            epochsDir.appendingPathComponent("\(id).json")
        }
        public func acksDir(epochID: String) -> URL {
            epochsDir.appendingPathComponent(epochID, isDirectory: true)
                .appendingPathComponent("acks", isDirectory: true)
        }
        public func ackURL(epochID: String, deviceID: String) -> URL {
            acksDir(epochID: epochID).appendingPathComponent("\(deviceID).json")
        }
        public func hiddenAckURL(epochID: String, deviceID: String) -> URL {
            epochsDir.appendingPathComponent(epochID, isDirectory: true)
                .appendingPathComponent("hidden-acks", isDirectory: true)
                .appendingPathComponent("\(deviceID).json")
        }
        public var barriersDir: URL { gcDir.appendingPathComponent("barriers", isDirectory: true) }
        public func barrierURL(epochID: String, deviceID: String) -> URL {
            barriersDir.appendingPathComponent(epochID, isDirectory: true)
                .appendingPathComponent("\(deviceID).json")
        }
        public func hiddenCommitsDir(epochID: String) -> URL {
            gcDir.appendingPathComponent("hidden", isDirectory: true)
                .appendingPathComponent(epochID, isDirectory: true)
        }
        public func hiddenCommitURL(projectID: UUID, snapshotID: String, epochID: String) -> URL {
            hiddenCommitsDir(epochID: epochID)
                .appendingPathComponent(projectID.uuidString, isDirectory: true)
                .appendingPathComponent("\(snapshotID).commit")
        }
    }

    public struct FormatFile: Codable, Sendable, Equatable {
        public var format: Int
        public var createdAt: Date
        public var createdBy: String
        public var deviceName: String
        /// `generated` (or absent, for repositories created before the field),
        /// `passphrase` or `none`.
        public var encryption: RepositoryKeyMode?
        /// Present for `passphrase`: parameters needed to derive the same key on
        /// another Mac.
        public var keyDerivation: PassphraseDerivation?
        /// Present for `passphrase`: proves a passphrase without storing it.
        public var passphraseVerifier: PassphraseVerifier?
        /// Keys retired by an encryption-mode switch, newest first. A version
        /// written before the switch is still sealed with its old key, so the
        /// retired key travels here, sealed under the current key. Sealing the
        /// key — not re-uploading every object — is what makes a switch cheap
        /// and lossless.
        public var previousKeys: [PreviousKeyRecord]?

        public init(
            format: Int,
            createdAt: Date,
            createdBy: String,
            deviceName: String,
            encryption: RepositoryKeyMode?,
            keyDerivation: PassphraseDerivation? = nil,
            passphraseVerifier: PassphraseVerifier? = nil,
            previousKeys: [PreviousKeyRecord]? = nil
        ) {
            self.format = format
            self.createdAt = createdAt
            self.createdBy = createdBy
            self.deviceName = deviceName
            self.encryption = encryption
            self.keyDerivation = keyDerivation
            self.passphraseVerifier = passphraseVerifier
            self.previousKeys = previousKeys
        }
    }

    /// One retired key. `sealedKey` is the retired master key sealed with the
    /// key that replaced it; for a retired `none` mode there is no secret and
    /// the field is nil.
    public struct PreviousKeyRecord: Codable, Sendable, Equatable {
        public var mode: RepositoryKeyMode
        /// Sealed with the *current* key at the time of the switch.
        public var sealedKey: Data?
        public var retiredAt: Date

        public init(mode: RepositoryKeyMode, sealedKey: Data?, retiredAt: Date = Date()) {
            self.mode = mode
            self.sealedKey = sealedKey
            self.retiredAt = retiredAt
        }
    }

    /// Context used when a retired key is sealed under the current one. Distinct
    /// from node/manifest contexts so a sealed key can never be replayed as one.
    public static let previousKeyContext = "v3:previous-key:v1"

    public let layout: Layout
    /// Every key this repository can be read with. The first entry is the
    /// current one and is the only key used for new writes; the rest keep
    /// versions written before a mode switch readable.
    public let keyRing: RepositoryKeyRing
    /// Encryption mode of this repository. Nodes and manifests follow it as
    /// well, so an unencrypted repository is readable end to end.
    public var keyMode: RepositoryKeyMode { keyRing.mode }
    private let cloudAccess: CloudAccessCoordinator
    /// Remembers which node pack holds a node, and the most recently read pack
    /// bytes. A verification walk touches thousands of nodes; without this every
    /// lookup would re-read every pack.
    private let nodePackIndex: NodePackIndex
    private let nodePackInventory: (any CloudNodePackInventory)?
    /// Optional plaintext validation for existing objects. Production passes
    /// `ObjectEncoder.decode`; without it, an existing upload-confirmed object is
    /// reused by identity (never by comparing two random AEAD ciphertexts).
    private let objectValidator: (@Sendable (Data, String) -> Bool)?
    /// Nodes are plaintext file trees, so they are sealed like manifests: an
    /// iCloud file name alone must never reveal project structure.
    private var masterKey: Data { keyRing.current.masterKey }
    /// Local mirrors have no iCloud confirmation step; their localDurable state is
    /// the durable state. iCloud-backed stores leave this false.
    private let localDurableIsUploaded: Bool

    public init(
        root: URL,
        deviceID: String,
        masterKey: Data,
        keyMode: RepositoryKeyMode = .generated,
        access: CloudFileAccess = LocalFileAccess(),
        tracker: CloudUploadTracking = NoopUploadTracker(),
        uploadTimeout: TimeInterval = Self.defaultUploadTimeout,
        eviction: ICloudEvictionManager? = nil,
        evictionObserver: (@Sendable (EvictionOutcome) -> Void)? = nil,
        objectValidator: (@Sendable (Data, String) -> Bool)? = nil,
        leaseManager: LocalCopyLeaseManager = LocalCopyLeaseManager(),
        uploadDispositionOverride: (@Sendable (URL) async -> CloudAccessCoordinator.UploadDisposition)? = nil,
        localDurableIsUploaded: Bool = true,
        nodePackInventory: (any CloudNodePackInventory)? = nil
    ) {
        self.init(
            root: root, deviceID: deviceID,
            keyRing: RepositoryKeyRing(current: RepositoryKeyMaterial(mode: keyMode, masterKey: masterKey)),
            access: access, tracker: tracker, uploadTimeout: uploadTimeout,
            eviction: eviction, evictionObserver: evictionObserver,
            objectValidator: objectValidator, leaseManager: leaseManager,
            uploadDispositionOverride: uploadDispositionOverride,
            localDurableIsUploaded: localDurableIsUploaded,
            nodePackInventory: nodePackInventory
        )
    }

    public init(
        root: URL,
        deviceID: String,
        keyRing: RepositoryKeyRing,
        access: CloudFileAccess = LocalFileAccess(),
        tracker: CloudUploadTracking = NoopUploadTracker(),
        uploadTimeout: TimeInterval = Self.defaultUploadTimeout,
        eviction: ICloudEvictionManager? = nil,
        evictionObserver: (@Sendable (EvictionOutcome) -> Void)? = nil,
        objectValidator: (@Sendable (Data, String) -> Bool)? = nil,
        leaseManager: LocalCopyLeaseManager = LocalCopyLeaseManager(),
        uploadDispositionOverride: (@Sendable (URL) async -> CloudAccessCoordinator.UploadDisposition)? = nil,
        localDurableIsUploaded: Bool = true,
        nodePackInventory: (any CloudNodePackInventory)? = nil
    ) {
        self.layout = Layout(root: root, deviceID: deviceID)
        self.keyRing = keyRing
        self.objectValidator = objectValidator
        self.localDurableIsUploaded = localDurableIsUploaded
        self.nodePackIndex = NodePackIndex()
        self.nodePackInventory = nodePackInventory
        self.cloudAccess = CloudAccessCoordinator(
            access: access,
            tracker: tracker,
            eviction: eviction,
            uploadTimeout: uploadTimeout,
            evictionObserver: evictionObserver,
            leaseManager: leaseManager,
            expectsUbiquitous: eviction != nil,
            uploadDispositionOverride: uploadDispositionOverride
        )
    }

    static func nodeContext(_ nodeID: String) -> String {
        "v3:node:\(nodeID)"
    }

    /// A node is sealed only while its key is an encrypted one; a node written
    /// before a mode switch is opened with the key it was written with.
    static func openNode(_ data: Data, nodeID: String, ring: RepositoryKeyRing) throws -> Data {
        var lastError: Error?
        for material in ring.materials where material.mode.isEncrypted {
            do {
                return try CryptoBox.open(
                    data, masterKey: material.masterKey, context: nodeContext(nodeID)
                )
            } catch {
                lastError = error
            }
        }
        // An unencrypted repository writes nodes as plaintext JSON.
        if ring.materials.contains(where: { !$0.mode.isEncrypted }),
           (try? JSONDecoder().decode(DirectoryNode.self, from: data)) != nil {
            return data
        }
        throw lastError ?? CloudObjectStoreV3Error.notConfirmed("节点解密失败：\(nodeID)")
    }

    /// Confirms the upload and, when configured, releases the local iCloud copy.
    /// A failed eviction is reported to the observer — never silently treated as
    /// released space.
    private func confirmAndRelease(
        _ url: URL,
        expectedHash: String? = nil,
        releaseLocalCopy: Bool = true
    ) async throws {
        try await cloudAccess.confirmAndRelease(
            url: url,
            expectedHash: expectedHash,
            releaseLocalCopy: releaseLocalCopy
        )
    }

    // MARK: - Format / device

    /// Creates the format file only when absent. An existing format.json is never
    /// rewritten: a transiently empty container must not re-initialise the store.
    @discardableResult
    public func prepare(
        deviceName: String,
        createdAt: Date = Date(),
        keyMode: RepositoryKeyMode? = nil,
        keyDerivation: PassphraseDerivation? = nil,
        passphraseVerifier: PassphraseVerifier? = nil
    ) async throws -> FormatFile {
        try await cloudAccess.ensureDirectory(layout.deviceRoot)
        try await cloudAccess.ensureDirectory(
            layout.deviceRoot.appendingPathComponent("objects", isDirectory: true)
        )
        try await cloudAccess.ensureDirectory(
            layout.deviceRoot.appendingPathComponent("packs", isDirectory: true)
        )
        try await cloudAccess.ensureDirectory(
            layout.deviceRoot.appendingPathComponent("nodes", isDirectory: true)
        )
        try await cloudAccess.ensureDirectory(layout.tombstonesDir)

        let formatExists = cloudAccess.exists(layout.formatFile)
        if formatExists {
            guard let existing = try? await cloudAccess.read(layout.formatFile) else {
                // Exists but unreadable (network/placeholder/corruption): never
                // re-initialise over it.
                throw CloudObjectStoreV3Error.notConfirmed("format.json 暂时不可读")
            }
            guard let decoded = try? JSONDecoder().decode(FormatFile.self, from: existing) else {
                // A present but unreadable format marker is corruption, not an
                // invitation to re-initialise the store over it.
                throw CloudObjectStoreV3Error.notConfirmed("format.json 不可解析")
            }
            let storedMode = decoded.encryption ?? .generated
            guard storedMode == self.keyMode else {
                throw CloudObjectStoreV3Error.repositoryModeMismatch(
                    expected: self.keyMode.description,
                    found: storedMode.description
                )
            }
            try await registerDeviceIfNeeded(name: deviceName, at: createdAt)
            return decoded
        }
        let mode = keyMode ?? self.keyMode
        let created = FormatFile(
            format: CloudFormatV3.version,
            createdAt: createdAt,
            createdBy: deviceName,
            deviceName: deviceName,
            encryption: mode,
            keyDerivation: keyDerivation,
            passphraseVerifier: passphraseVerifier
        )
        let data = try JSONEncoder().encode(created)
        try await cloudAccess.writeAtomically(data, to: layout.formatFile)
        try await registerDeviceIfNeeded(name: deviceName, at: createdAt)
        return created
    }

    public func readFormat() async throws -> FormatFile? {
        guard let data = try? await cloudAccess.read(layout.formatFile) else { return nil }
        return try JSONDecoder().decode(FormatFile.self, from: data)
    }

    /// Rewrites `format.json` for an encryption-mode switch. This is the only
    /// writer of an existing format file: the mode and the sealed history of
    /// retired keys must change together, and a reader must never see a format
    /// that claims a mode whose key is not yet published.
    ///
    /// Ordering is deliberate: the new key is installed in the Keychain first,
    /// then this file is replaced atomically. A crash before the write leaves the
    /// old format and the old key authoritative; a crash after it leaves a
    /// format whose current key is already local.
    public func rewriteFormatForModeSwitch(
        previousKeys: [PreviousKeyRecord],
        keyDerivation: PassphraseDerivation?,
        passphraseVerifier: PassphraseVerifier?
    ) async throws {
        guard let existing = try await readFormat() else {
            throw CloudObjectStoreV3Error.notConfirmed("format.json 缺失，无法切换加密方式")
        }
        var updated = existing
        updated.encryption = keyMode
        updated.keyDerivation = keyDerivation
        updated.passphraseVerifier = passphraseVerifier
        updated.previousKeys = previousKeys.isEmpty ? nil : previousKeys
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try await cloudAccess.writeAtomically(try encoder.encode(updated), to: layout.formatFile)
        try await cloudAccess.waitForUpload(layout.formatFile)
    }

    /// Reads `format.json` without opening a store. Recovery must learn the
    /// repository's encryption mode *before* it can build a key, and a wrong
    /// mode would otherwise be refused by `prepare` before anything is read.
    public static func readFormatFile(
        root: URL,
        access: any CloudFileAccess = LocalFileAccess()
    ) async throws -> FormatFile? {
        let url = root.appendingPathComponent(CloudFormatV3.formatFile)
        guard let data = try? await access.read(url) else { return nil }
        guard let decoded = try? JSONDecoder().decode(FormatFile.self, from: data) else {
            throw CloudObjectStoreV3Error.notConfirmed("format.json 不可解析")
        }
        return decoded
    }

    // MARK: - Objects

    public func hasObject(_ objectID: String) async throws -> Bool {
        try existsStrict(layout.objectURL(objectID))
    }

    /// Places bytes into the Provider's upload queue without waiting for
    /// confirmation. This is the asynchronous half of `putObject`; callers must
    /// keep their encrypted spool copy until `objectState` says uploaded.
    @discardableResult
    public func submitObject(_ payload: Data, objectID: String) async throws -> Bool {
        let destination = layout.objectURL(objectID)
        if try existsStrict(destination) {
            switch await cloudAccess.uploadDisposition(destination) {
            case .uploaded, .uploading:
                return false
            case .missing, .failed, .localDurable, .metadataUnavailable:
                break
            }
        }
        try await cloudAccess.ensureDirectory(destination.deletingLastPathComponent())
        try await cloudAccess.writeAtomically(payload, to: destination)
        return true
    }

    /// Uploads one object and waits for confirmation. Returns true when the object
    /// was actually written (false when it already existed).
    @discardableResult
    public func putObject(_ payload: Data, objectID: String) async throws -> Bool {
        let destination = layout.objectURL(objectID)
        if try existsStrict(destination) {
            // AES-GCM uses a random nonce: the same plaintext/object ID produces
            // different valid ciphertext bytes. Reuse by identity + upload
            // confirmation, never by comparing two ciphertexts.
            _ = try await ensureObjectReady(
                objectID,
                payload: payload,
                storedSize: payload.count
            )
            return false
        }
        try await cloudAccess.ensureDirectory(destination.deletingLastPathComponent())
        try await cloudAccess.writeAtomically(payload, to: destination)
        try await confirmAndRelease(destination)
        return true
    }

    public func readObject(_ objectID: String) async throws -> Data {
        let url = layout.objectURL(objectID)
        guard try existsStrict(url) else {
            throw CloudObjectStoreV3Error.objectMissing(objectID)
        }
        return try await readStrict(url)
    }

    public func readObjectIfPresent(_ objectID: String) async throws -> Data? {
        let url = layout.objectURL(objectID)
        guard try existsStrict(url) else { return nil }
        return try await readStrict(url)
    }

    // MARK: - Nodes

    @discardableResult
    public func putNode(_ node: DirectoryNode) async throws -> Bool {
        let destination = layout.nodeURL(node.nodeID)
        let plaintext = try node.v3Payload()
        let stored: Data
        if keyMode.isEncrypted {
            stored = try CryptoBox.seal(
                plaintext,
                masterKey: masterKey,
                context: Self.nodeContext(node.nodeID)
            )
        } else {
            stored = plaintext
        }
        if let existingSize = try existingSizeStrict(destination) {
            // The path is the content address, so the name already states which
            // node belongs there. Compare the stored size instead of decrypting a
            // copy: a node this Mac has already released is a dataless iCloud
            // placeholder, and reading it forces a download. Re-publishing after
            // any interruption therefore downloaded the entire tree again and
            // stalled on thousands of tiny files. Sealing adds a fixed-size
            // nonce, so equal nodes always produce equal stored sizes.
            //
            // Content corruption that preserves the size is caught by
            // `verify(snapshotID:)`, which walks every node and hashes every
            // chunk it references.
            guard existingSize == Int64(stored.count) else {
                throw CloudObjectStoreV3Error.nodeMissing(node.nodeID)
            }
            do {
                // An existing node may still be in the provider's upload queue.
                try await cloudAccess.waitForUpload(destination)
                return false
            } catch {
                // The provider marked this item failed and will not retry it
                // (`ubiquitousItemUploadingError` stays set, `isUploading` goes
                // false). Rewriting the same bytes hands cloudd a fresh version
                // to queue; without this a stuck item blocks the publish forever,
                // because every later pass skips it as already present.
                try await cloudAccess.ensureDirectory(destination.deletingLastPathComponent())
                try await cloudAccess.writeAtomically(stored, to: destination)
                try await confirmAndRelease(
                    destination,
                    expectedHash: CanonicalHashing.sha256Hex(stored)
                )
                return true
            }
        }
        try await cloudAccess.ensureDirectory(destination.deletingLastPathComponent())
        try await cloudAccess.writeAtomically(stored, to: destination)
        try await confirmAndRelease(
            destination,
            expectedHash: CanonicalHashing.sha256Hex(stored)
        )
        return true
    }

    public func readNode(_ nodeID: String) async throws -> DirectoryNode {
        try await readNode(nodeID, near: nil)
    }

    /// `timestamp` is the owning snapshot's creation time. Historical node
    /// packs are written in shallow-to-deep tree order shortly after that
    /// timestamp, so searching near it finds shallow nodes without walking
    /// thousands of newer packs first.
    public func readNode(_ nodeID: String, near timestamp: Date?) async throws -> DirectoryNode {
        let url = layout.nodeURL(nodeID)
        if try existsStrict(url) {
            let data = try await readStrict(url)
            return try decodeNode(data, nodeID: nodeID)
        }
        // Nodes published in packs (the scalable path) are resolved from there.
        if let packed = try await readPackedNode(nodeID, near: timestamp) {
            return packed
        }
        throw CloudObjectStoreV3Error.nodeMissing(nodeID)
    }

    private func decodeNode(_ data: Data, nodeID: String) throws -> DirectoryNode {
        let plaintext: Data
        do {
            plaintext = try Self.openNode(data, nodeID: nodeID, ring: keyRing)
        } catch {
            throw CloudObjectStoreV3Error.notConfirmed("节点解密失败：\(nodeID)")
        }
        return try JSONDecoder().decode(DirectoryNode.self, from: plaintext)
    }

    public func hasNode(_ nodeID: String) async throws -> Bool {
        try existsStrict(layout.nodeURL(nodeID))
    }

    // MARK: - Manifest / Commit

    /// Uploads the encrypted manifest payload and returns its SHA-256, which the
    /// commit marker binds to.
    @discardableResult
    public func putManifest(
        _ payload: Data,
        projectID: UUID,
        snapshotID: String
    ) async throws -> String {
        let destination = layout.manifestURL(projectID: projectID, snapshotID: snapshotID)
        if let existing = try await readExistingStrict(destination) {
            guard existing == payload else {
                // A published manifest is immutable; rewriting it would
                // invalidate the commit hash that points at it.
                throw CloudObjectStoreV3Error.manifestHashMismatch
            }
            // Reuse confirmed bytes; never rewrite an identical manifest.
            try await cloudAccess.waitForUpload(destination)
            return CanonicalHashing.sha256Hex(payload)
        }
        try await cloudAccess.ensureDirectory(destination.deletingLastPathComponent())
        try await cloudAccess.writeAtomically(payload, to: destination)
        try await confirmAndRelease(
            destination,
            expectedHash: CanonicalHashing.sha256Hex(payload)
        )
        return CanonicalHashing.sha256Hex(payload)
    }

    public func readManifestPayload(projectID: UUID, snapshotID: String) async throws -> Data {
        let url = layout.manifestURL(projectID: projectID, snapshotID: snapshotID)
        guard try existsStrict(url) else {
            throw CloudObjectStoreV3Error.manifestMissing(snapshotID)
        }
        return try await readStrict(url)
    }

    /// Publishes the snapshot: objects and nodes must already be uploaded.
    /// Refuses when the manifest is missing or its bytes changed since hashing,
    /// so a commit can never point at a payload that is not there.
    public func putCommit(_ commit: SnapshotCommit) async throws {
        guard commit.deviceID == layout.deviceID else {
            throw CloudObjectStoreV3Error.deviceMismatch(expected: layout.deviceID, found: commit.deviceID)
        }
        let manifest = try await readManifestPayload(
            projectID: commit.projectID,
            snapshotID: commit.snapshotID
        )
        guard CanonicalHashing.sha256Hex(manifest) == commit.manifestPayloadHash else {
            throw CloudObjectStoreV3Error.manifestHashMismatch
        }
        let destination = layout.commitURL(projectID: commit.projectID, snapshotID: commit.snapshotID)
        if let existing = try await readExistingStrict(destination) {
            let decoded = try? JSONDecoder().decode(SnapshotCommit.self, from: existing)
            guard decoded == commit else {
                // A version marker is immutable; a different commit for the same
                // snapshot ID is a conflict, not an update.
                throw CloudObjectStoreV3Error.deviceMismatch(
                    expected: commit.snapshotID,
                    found: "existing commit"
                )
            }
            try await cloudAccess.waitForUpload(destination)
            return
        }
        try await cloudAccess.ensureDirectory(destination.deletingLastPathComponent())
        let data = try JSONEncoder().encode(commit)
        try await cloudAccess.writeAtomically(data, to: destination)
        try await confirmAndRelease(
            destination,
            expectedHash: CanonicalHashing.sha256Hex(data)
        )
    }

    /// Commits are the ONLY thing a reader may enumerate to discover versions:
    /// a snapshot that died before its commit does not exist.
    public func commits(projectID: UUID) async throws -> [SnapshotCommit] {
        let directory = layout.projectDir(projectID).appendingPathComponent("snapshots", isDirectory: true)
        let listing = try await listStrict(directory, keys: [.isRegularFileKey])
        guard case .exists(let entries) = listing else { return [] }
        var result: [SnapshotCommit] = []
        for entry in entries where entry.pathExtension == "commit" {
            if try await isVisibleCommit(at: entry) {
                result.append(try await decodeCommit(at: entry))
            }
        }
        return result.sorted { $0.committedAt < $1.committedAt }
    }

    public func readCommit(projectID: UUID, snapshotID: String) async throws -> SnapshotCommit? {
        let url = layout.commitURL(projectID: projectID, snapshotID: snapshotID)
        guard try existsStrict(url), try await isVisibleCommit(at: url) else { return nil }
        return try await decodeCommit(at: url)
    }

    private func decodeCommit(at url: URL) async throws -> SnapshotCommit {
        let data = try await readStrict(url)
        do {
            return try JSONDecoder().decode(SnapshotCommit.self, from: data)
        } catch {
            throw CloudObjectStoreV3Error.notConfirmed("提交标记损坏：\(url.lastPathComponent)")
        }
    }

    private func isVisibleCommit(at url: URL) async throws -> Bool {
        switch await cloudAccess.uploadDisposition(url) {
        case .uploaded: return true
        case .localDurable: return localDurableIsUploaded
        case .uploading, .missing, .failed: return false
        case .metadataUnavailable(let detail):
            throw CloudObjectStoreV3Error.notConfirmed("无法读取提交标记状态：\(detail)")
        }
    }

    /// Reconciliation must not infer a published commit from its local file.
    public func confirmedCommitForIndex(projectID: UUID, snapshotID: String) async throws -> SnapshotCommit? {
        let url = layout.commitURL(projectID: projectID, snapshotID: snapshotID)
        guard try existsStrict(url) else { return nil }
        switch await cloudAccess.uploadDisposition(url) {
        case .localDurable where !localDurableIsUploaded:
            return nil
        case .uploaded, .localDurable:
            try await cloudAccess.waitForUpload(url)
            return try await decodeCommit(at: url)
        case .uploading, .missing:
            return nil
        case .failed(let detail), .metadataUnavailable(let detail):
            throw CloudObjectLifecycleError.uploadNotConfirmed(objectID: snapshotID, detail: detail)
        }
    }

    // MARK: - Packs

    @discardableResult
    public func putPack(_ payload: Data, packID: String) async throws -> Bool {
        let destination = layout.packURL(packID)
        switch try await packState(packID) {
        case .absent, .staged:
            break
        case .uploaded, .verified, .packed:
            // Existence is not enough; the pack must be upload-confirmed and the
            // existing bytes must match before it can be reused.
            let existing = try await readStrict(destination)
            guard existing == payload else {
                throw CloudObjectStoreV3Error.objectMissing(packID)
            }
            return false
        case .uploading:
            do {
                try await cloudAccess.waitForUpload(destination)
            } catch {
                throw CloudObjectLifecycleError.uploadNotConfirmed(
                    objectID: packID,
                    detail: error.localizedDescription
                )
            }
            let existing = try await readStrict(destination)
            guard existing == payload else {
                throw CloudObjectStoreV3Error.objectMissing(packID)
            }
            return false
        case .failed, .localDurable:
            try await rewriteAndConfirm(payload, to: destination, objectID: packID)
            return true
        case .inaccessible(let detail):
            throw CloudObjectLifecycleError.stateUnavailable(objectID: packID, detail: detail)
        }
        try await cloudAccess.ensureDirectory(destination.deletingLastPathComponent())
        try await cloudAccess.writeAtomically(payload, to: destination)
        try await confirmAndRelease(destination)
        return true
    }

    public func readPack(_ packID: String) async throws -> Data {
        let url = layout.packURL(packID)
        guard try existsStrict(url) else {
            throw CloudObjectStoreV3Error.objectMissing(packID)
        }
        return try await readStrict(url)
    }

    public func readPackIfPresent(_ packID: String) async throws -> Data? {
        let url = layout.packURL(packID)
        guard try existsStrict(url) else { return nil }
        return try await readStrict(url)
    }

    public func hasPack(_ packID: String) async throws -> Bool {
        try existsStrict(layout.packURL(packID))
    }

    /// Asynchronous pack equivalent of `submitObject`.
    @discardableResult
    public func submitPack(_ payload: Data, packID: String) async throws -> Bool {
        let destination = layout.packURL(packID)
        if try existsStrict(destination) {
            switch await cloudAccess.uploadDisposition(destination) {
            case .uploaded, .uploading:
                return false
            case .missing, .failed, .localDurable, .metadataUnavailable:
                break
            }
        }
        try await cloudAccess.ensureDirectory(destination.deletingLastPathComponent())
        try await cloudAccess.writeAtomically(payload, to: destination)
        return true
    }
}

extension CloudObjectStoreV3: CloudObjectSink {}

extension CloudObjectStoreV3: CloudObjectSubmitting {}

extension CloudObjectStoreV3: CloudObjectSource {}

extension CloudObjectStoreV3: CloudGarbageCollectible {
    // MARK: - Strict filesystem enumeration

    /// Distinguishes a genuinely missing path from an unreadable one. `stat`
    /// errors other than ENOENT are surfaced, never treated as absence.
    /// Size of an existing file without reading it. Metadata is available even
    /// for a dataless iCloud placeholder, so this never triggers a download.
    private func existingSizeStrict(_ url: URL) throws -> Int64? {
        var info = stat()
        let result = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else {
                errno = EINVAL
                return -1
            }
            return lstat(path, &info)
        }
        if result == 0 {
            return Int64(info.st_size)
        }
        let code = errno
        if code == ENOENT || code == ENOTDIR {
            return nil
        }
        let description = NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(code)
        ).localizedDescription
        throw CloudObjectStoreV3Error.notConfirmed(
            "无法读取 \(url.lastPathComponent)：\(description)"
        )
    }

    private func existsStrict(_ url: URL) throws -> Bool {
        var info = stat()
        let result = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else {
                errno = EINVAL
                return -1
            }
            return lstat(path, &info)
        }
        if result == 0 {
            return true
        }
        let code = errno
        if code == ENOENT || code == ENOTDIR {
            return false
        }
        let description = NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(code)
        ).localizedDescription
        throw CloudObjectStoreV3Error.notConfirmed(
            "无法读取 \(url.lastPathComponent)：\(description)"
        )
    }

    private func listStrict(_ directory: URL, keys: [URLResourceKey]) async throws -> DirectoryEnumerationResult {
        let existed = try existsStrict(directory)
        do {
            return .exists(try await cloudAccess.list(directory, keys: keys))
        } catch let error as NSError {
            let isMissing = (error.domain == NSCocoaErrorDomain
                && (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError))
                || (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT))
            if isMissing && !existed { return .notFound }
            throw CloudObjectStoreV3Error.notConfirmed("无法枚举 \(directory.lastPathComponent)：\(error)")
        }
    }

    private func namesStrict(in directory: URL) async throws -> [String] {
        switch try await listStrict(directory, keys: [.isRegularFileKey]) {
        case .notFound:
            return []
        case .exists(let entries):
            return entries
                .filter { !$0.lastPathComponent.hasPrefix(".") }
                .map(\.lastPathComponent)
        }
    }

    private func readStrict(_ url: URL, releaseLocalCopy: Bool = true) async throws -> Data {
        do { return try await cloudAccess.readLeased(url, releaseLocalCopy: releaseLocalCopy) }
        catch let error as CloudReadUnavailable { throw error }
        catch CloudStoreError.notDownloaded(let detail) {
            // A placeholder timeout gives no integrity verdict. Let scheduled
            // verification defer it just like other temporary provider reads.
            try Task.checkCancellation()
            throw CloudReadUnavailable(detail)
        }
        catch is CancellationError { throw CancellationError() }
        catch { throw CloudObjectStoreV3Error.notConfirmed("无法读取 \(url.lastPathComponent)：\(error)") }
    }

    /// Strict optional read: a genuinely absent file is nil, while an existing
    /// but unreadable file throws. `try? read` would silently turn the second
    /// case into "missing" and permit overwriting immutable metadata.
    private func readExistingStrict(_ url: URL) async throws -> Data? {
        guard try existsStrict(url) else { return nil }
        return try await readStrict(url)
    }

    // MARK: - Device registry

    public func deviceRecordsStrict() async throws -> [GCDeviceRecord] {
        let result = try await listStrict(layout.root.appendingPathComponent("devices", isDirectory: true),
                                          keys: [.isDirectoryKey])
        let entries: [URL]
        switch result {
        case .notFound:
            // A format file without any device directory is an incomplete sync,
            // not an empty repository.
            if try existsStrict(layout.formatFile) {
                throw CloudObjectStoreV3Error.notConfirmed("format.json 存在但 devices 目录缺失")
            }
            return []
        case .exists(let value):
            entries = value
        }
        var records: [GCDeviceRecord] = []
        for entry in entries where !entry.lastPathComponent.hasPrefix(".") {
            let deviceID = entry.lastPathComponent
            let recordURL = entry.appendingPathComponent("device.json")
            if try existsStrict(recordURL) {
                let data = try await readStrict(recordURL)
                do {
                    var record = try JSONDecoder.canonical.decode(GCDeviceRecord.self, from: data)
                    if record.deviceID != deviceID {
                        throw CloudObjectStoreV3Error.notConfirmed("设备记录 ID 不匹配：\(deviceID)")
                    }
                    record.lastSeenAt = max(record.lastSeenAt, Date(timeIntervalSince1970: 0))
                    records.append(record)
                } catch let error as CloudObjectStoreV3Error {
                    throw error
                } catch {
                    throw CloudObjectStoreV3Error.notConfirmed("设备记录损坏：\(deviceID)")
                }
            } else {
                // Legacy namespace without a record: conservatively active.
                let attrs = try? FileManager.default.attributesOfItem(atPath: entry.path)
                let created = (attrs?[.creationDate] as? Date) ?? Date(timeIntervalSince1970: 0)
                records.append(GCDeviceRecord(
                    deviceID: deviceID,
                    name: deviceID,
                    createdAt: created,
                    lastSeenAt: created,
                    state: .active
                ))
            }
        }
        return records
    }

    public func writeDeviceRecord(_ record: GCDeviceRecord) async throws {
        try await cloudAccess.ensureDirectory(layout.deviceRoot)
        let data = try JSONEncoder.canonical.encode(record)
        try await cloudAccess.writeAtomically(data, to: layout.deviceRecordURL)
    }

    func registerDeviceIfNeeded(name: String, at date: Date) async throws {
        let recordURL = layout.deviceRecordURL
        if try existsStrict(recordURL) {
            let data = try await readStrict(recordURL)
            guard var record = try? JSONDecoder.canonical.decode(GCDeviceRecord.self, from: data) else {
                throw CloudObjectStoreV3Error.notConfirmed("device.json 不可解析")
            }
            if record.state == .retired { return }
            if date.timeIntervalSince(record.lastSeenAt) > 3600 {
                record.lastSeenAt = date
                try await writeDeviceRecord(record)
            }
            return
        }
        try await writeDeviceRecord(GCDeviceRecord(
            deviceID: layout.deviceID,
            name: name,
            createdAt: date,
            lastSeenAt: date,
            state: .active
        ))
    }

    // MARK: - GC epochs / acks

    public func writeEpoch(_ epoch: GCEpoch) async throws {
        try await cloudAccess.ensureDirectory(layout.epochsDir)
        let data = try JSONEncoder.canonical.encode(epoch)
        let url = layout.epochURL(epoch.id)
        if try existsStrict(url) {
            let existingData = try await readStrict(url)
            guard let existing = try? JSONDecoder.canonical.decode(GCEpoch.self, from: existingData) else {
                throw CloudObjectStoreV3Error.notConfirmed("GC Epoch 不可解析：\(epoch.id)")
            }
            // Only progress fields may change. The frozen plan and the required
            // device set can never be rewritten by a later run.
            guard existing.initiatorDeviceID == epoch.initiatorDeviceID,
                  existing.candidates == epoch.candidates,
                  existing.planDigest == epoch.planDigest,
                  existing.retainedSnapshots == epoch.retainedSnapshots,
                  existing.requiredDeviceIDs == epoch.requiredDeviceIDs,
                  (existing.protocolVersion ?? 1) == (epoch.protocolVersion ?? 1) else {
                throw CloudObjectStoreV3Error.notConfirmed("GC Epoch 计划被改写：\(epoch.id)")
            }
        }
        try await cloudAccess.writeAtomically(data, to: url)
    }

    public func epochsStrict() async throws -> [GCEpoch] {
        let names = try await namesStrict(in: layout.epochsDir)
        var epochs: [GCEpoch] = []
        for name in names where name.hasSuffix(".json") {
            let data = try await readStrict(layout.epochsDir.appendingPathComponent(name))
            do { epochs.append(try JSONDecoder.canonical.decode(GCEpoch.self, from: data)) }
            catch { throw CloudObjectStoreV3Error.notConfirmed("GC Epoch 损坏：\(name)") }
        }
        return epochs
    }

    public func writeEpochAck(_ ack: GCEpochAck) async throws {
        let directory = layout.acksDir(epochID: ack.epochID)
        try await cloudAccess.ensureDirectory(directory)
        let url = layout.ackURL(epochID: ack.epochID, deviceID: ack.deviceID)
        if try existsStrict(url) { return }
        let data = try JSONEncoder.canonical.encode(ack)
        try await cloudAccess.writeAtomically(data, to: url)
    }

    public func epochAcks(epochID: String) async throws -> [String: Date] {
        let result = try await listStrict(layout.acksDir(epochID: epochID), keys: [.isRegularFileKey])
        guard case .exists(let entries) = result else { return [:] }
        var acks: [String: Date] = [:]
        for entry in entries where entry.pathExtension == "json" {
            let data = try await readStrict(entry)
            do {
                let ack = try JSONDecoder.canonical.decode(GCEpochAck.self, from: data)
                acks[ack.deviceID] = ack.acknowledgedAt
            } catch {
                throw CloudObjectStoreV3Error.notConfirmed("GC 确认记录损坏：\(entry.lastPathComponent)")
            }
        }
        return acks
    }

    // MARK: - Strict namespace enumeration

    public func strictProjectIDs() async throws -> [UUID] {
        let directory = layout.deviceRoot.appendingPathComponent("projects", isDirectory: true)
        let result = try await listStrict(directory, keys: [.isDirectoryKey])
        guard case .exists(let entries) = result else { return [] }
        var ids: [UUID] = []
        for entry in entries where !entry.lastPathComponent.hasPrefix(".") {
            guard let id = UUID(uuidString: entry.lastPathComponent) else {
                throw CloudObjectStoreV3Error.notConfirmed("无法识别的项目目录：\(entry.lastPathComponent)")
            }
            ids.append(id)
        }
        return ids
    }

    public func strictCommits(projectID: UUID) async throws -> [SnapshotCommit] {
        let directory = layout.projectDir(projectID)
            .appendingPathComponent("snapshots", isDirectory: true)
        let result = try await listStrict(directory, keys: [.isRegularFileKey])
        guard case .exists(let entries) = result else {
            // Manifests without commits mean a half-published/sync-incomplete
            // version; that is never "no history".
            let manifests = layout.projectDir(projectID)
                .appendingPathComponent("manifests", isDirectory: true)
            if case .exists(let files) = try await listStrict(manifests, keys: [.isRegularFileKey]),
               files.contains(where: { !$0.lastPathComponent.hasPrefix(".") }) {
                throw CloudObjectStoreV3Error.notConfirmed(
                    "项目 \(projectID.uuidString) 有清单但没有提交标记，可能仍在发布或同步不完整"
                )
            }
            return []
        }
        var commits: [SnapshotCommit] = []
        for entry in entries where entry.pathExtension == "commit" {
            guard try await isVisibleCommit(at: entry) else {
                throw CloudObjectStoreV3Error.notConfirmed("提交标记尚未获得上传确认：\(entry.lastPathComponent)")
            }
            commits.append(try await decodeCommit(at: entry))
        }
        return commits
    }

    public func strictStandaloneObjectIDs() async throws -> [String] {
        let root = layout.deviceRoot.appendingPathComponent("objects", isDirectory: true)
        let result = try await listStrict(root, keys: [.isDirectoryKey])
        guard case .exists(let prefixes) = result else { return [] }
        var ids: [String] = []
        for prefix in prefixes where !prefix.lastPathComponent.hasPrefix(".") {
            guard prefix.lastPathComponent.count == 2 else {
                throw CloudObjectStoreV3Error.notConfirmed("无法识别的对象前缀：\(prefix.lastPathComponent)")
            }
            for name in try await namesStrict(in: prefix) {
                guard name.count == 64, name.allSatisfy({ $0.isHexDigit }) else {
                    throw CloudObjectStoreV3Error.notConfirmed("无法识别的对象名：\(name)")
                }
                ids.append(name)
            }
        }
        return ids
    }

    public func strictPackIDs() async throws -> [String] {
        let names = try await namesStrict(in: layout.deviceRoot.appendingPathComponent("packs", isDirectory: true))
        for name in names where !(name.count == 64 && name.allSatisfy({ $0.isHexDigit })) {
            throw CloudObjectStoreV3Error.notConfirmed("无法识别的 Pack 名：\(name)")
        }
        return names
    }

    public func strictNodeIDs() async throws -> [String] {
        let names = try await namesStrict(in: layout.deviceRoot.appendingPathComponent("nodes", isDirectory: true))
        for name in names where !(name.count == 64 && name.allSatisfy({ $0.isHexDigit })) {
            throw CloudObjectStoreV3Error.notConfirmed("无法识别的目录节点名：\(name)")
        }
        return names
    }

    /// One iCloud item per directory node does not scale. Nodes are published in
    /// packs (the same immutable pack format as small objects) so a project with
    /// thousands of directories costs a handful of items instead of thousands.
    @discardableResult
    public func putNodePack(_ payload: Data, packID: String) async throws -> Bool {
        let destination = layout.nodePackURL(packID)
        let stored: Int64? = try existingSizeStrict(destination)
        if let stored {
            guard stored == Int64(payload.count) else {
                throw CloudObjectStoreV3Error.nodeMissing(packID)
            }
            do {
                try await cloudAccess.waitForUpload(destination)
                return false
            } catch {
                try await rewriteAndConfirm(payload, to: destination, objectID: packID)
                return true
            }
        }
        try await cloudAccess.ensureDirectory(layout.nodePacksDir)
        try await rewriteAndConfirm(payload, to: destination, objectID: packID)
        return true
    }

    /// Publishes several directory nodes as one immutable pack and returns its
    /// ID. Sealing stays here so the pack never contains plaintext, and the
    /// in-memory index is updated so a walk can resolve these nodes immediately.
    public func nodePackingAvailable() async -> Bool { true }

    @discardableResult
    public func putNodesAsPack(_ nodes: [DirectoryNode]) async throws -> String? {
        try await putNodePack(nodes: nodes)
    }

    @discardableResult
    public func putNodePack(nodes: [DirectoryNode]) async throws -> String? {
        guard !nodes.isEmpty else { return nil }
        var objects: [(objectID: String, payload: Data)] = []
        objects.reserveCapacity(nodes.count)
        for node in nodes {
            let plaintext = try node.v3Payload()
            let sealed: Data
            if keyMode.isEncrypted {
                sealed = try CryptoBox.seal(
                    plaintext,
                    masterKey: masterKey,
                    context: Self.nodeContext(node.nodeID)
                )
            } else {
                sealed = plaintext
            }
            objects.append((objectID: node.nodeID, payload: sealed))
        }
        let built = try ObjectPackBuilder().build(objects)
        var lastID: String?
        for pack in built {
            _ = try await putNodePack(pack.payload, packID: pack.packID)
            await rememberNodePack(packID: pack.packID, entries: pack.entries)
            lastID = pack.packID
        }
        return lastID
    }

    public func readNodePack(_ packID: String) async throws -> Data {
        try await readStrict(layout.nodePackURL(packID))
    }

    public func deleteNodePack(_ packID: String) async throws {
        try await cloudAccess.remove(layout.nodePackURL(packID))
        await forgetNodePack(packID: packID)
    }

    /// Every node ID that lives inside a node pack. GC needs the union with the
    /// per-node files, otherwise a packed snapshot looks like it lost its tree.
    public func packedNodeIDs() async throws -> [String] {
        for packID in try await strictNodePackIDs() {
            if await nodePackIndex.isScanned(packID) { continue }
            let payload = try await nodePackPayload(packID)
            let entries = try ObjectPackReader().entries(in: payload)
            await rememberNodePack(packID: packID, entries: entries)
        }
        return await nodePackIndex.allNodeIDs()
    }

    public func strictNodePackIDs() async throws -> [String] {
        guard try existsStrict(layout.nodePacksDir) else { return [] }
        let names = try await namesStrict(in: layout.nodePacksDir)
        for name in names where !(name.count == 64 && name.allSatisfy({ $0.isHexDigit })) {
            throw CloudObjectStoreV3Error.notConfirmed("无法识别的节点 Pack 名：\(name)")
        }
        return names
    }

    /// Which node pack holds this node, if any. The garbage collector needs it to
 /// keep a pack alive while any version still references a node inside it.
    public func nodePackID(for nodeID: String) async throws -> String? {
        _ = try await readPackedNode(nodeID, near: nil)
        return await nodePackIndex.packID(for: nodeID)
    }

    private func readPackedNode(
        _ nodeID: String,
        near timestamp: Date?
    ) async throws -> DirectoryNode? {
        guard let location = try await nodePackLocation(for: nodeID, near: timestamp) else {
            return nil
        }
        let payload = try await nodePackPayload(location.packID)
        let entry = location.entry
        guard entry.offset >= 0,
              entry.length >= 0,
              entry.offset + entry.length <= payload.count else {
            throw CloudObjectStoreV3Error.notConfirmed("节点 Pack 范围无效：\(nodeID)")
        }
        let slice = payload.subdata(in: entry.offset..<(entry.offset + entry.length))
        return try decodeNode(slice, nodeID: nodeID)
    }

    private func nodePackLocation(
        for nodeID: String,
        near timestamp: Date?
    ) async throws -> (packID: String, entry: ObjectPackFormat.Entry)? {
        if let hit = await nodePackIndex.entry(for: nodeID) {
            if try existsStrict(layout.nodePackURL(hit.packID)) { return hit }
            // GC on another device can retire a pack without touching this reader.
            await forgetNodePack(packID: hit.packID)
        }
        if let inventory = nodePackInventory,
           let saved = try? await inventory.cachedNodePackLocation(
               for: nodeID,
               deviceID: layout.deviceID
           ),
           let offset = Int(exactly: saved.offset) {
            let entry = ObjectPackFormat.Entry(
                objectID: nodeID,
                offset: offset,
                length: saved.length
            )
            if try existsStrict(layout.nodePackURL(saved.packID)) {
                await nodePackIndex.rememberSavedEntry(
                    nodeID: nodeID,
                    packID: saved.packID,
                    entry: entry
                )
                return (saved.packID, entry)
            }
            await forgetNodePack(packID: saved.packID)
        }
        let packIDs = try await strictNodePackIDs(near: timestamp)
        for packID in packIDs {
            if await nodePackIndex.isScanned(packID) { continue }
            let payload = try await nodePackPayload(packID)
            let entries = try ObjectPackReader().entries(in: payload)
            await rememberNodePack(packID: packID, entries: entries)
            if let hit = await nodePackIndex.entry(for: nodeID) { return hit }
        }
        return await nodePackIndex.entry(for: nodeID)
    }

    private func strictNodePackIDs(near timestamp: Date?) async throws -> [String] {
        let names = try await namesStrict(in: layout.nodePacksDir)
        func modified(_ name: String) -> (Int64, Int64, String) {
            let url = layout.nodePackURL(name)
            var info = stat()
            if lstat(url.path, &info) == 0 {
                return (Int64(info.st_mtimespec.tv_sec), Int64(info.st_mtimespec.tv_nsec), name)
            }
            return (Int64.min, 0, name)
        }
        let packs = names.map(modified)
        if let timestamp {
            let target = timestamp.timeIntervalSince1970
            return packs.sorted { lhs, rhs in
                let lhsTime = Double(lhs.0) + Double(lhs.1) / 1_000_000_000
                let rhsTime = Double(rhs.0) + Double(rhs.1) / 1_000_000_000
                let lhsAfter = lhsTime >= target
                let rhsAfter = rhsTime >= target
                if lhsAfter != rhsAfter { return lhsAfter }
                let lhsDistance = abs(lhsTime - target)
                let rhsDistance = abs(rhsTime - target)
                if lhsDistance != rhsDistance { return lhsDistance < rhsDistance }
                if lhs.0 != rhs.0 { return lhs.0 > rhs.0 }
                if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
                return lhs.2 < rhs.2
            }.map(\.2)
        }
        return packs.sorted { lhs, rhs in
            if lhs.0 != rhs.0 { return lhs.0 > rhs.0 }
            if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
            return lhs.2 < rhs.2
        }.map(\.2)
    }

    private func rememberNodePack(
        packID: String,
        entries: [ObjectPackFormat.Entry]
    ) async {
        await nodePackIndex.record(packID: packID, entries: entries)
        if let inventory = nodePackInventory {
            try? await inventory.cacheNodePackLocations(
                deviceID: layout.deviceID,
                packID: packID,
                entries: entries
            )
        }
    }

    private func forgetNodePack(packID: String) async {
        await nodePackIndex.forget(packID: packID)
        if let inventory = nodePackInventory {
            try? await inventory.removeNodePackLocations(
                deviceID: layout.deviceID,
                packID: packID
            )
        }
    }

    /// Reads a node pack, keeping the most recent ones in memory: a verification
    /// walk touches many nodes from the same pack and must not re-read the file
    /// per node.
    private func nodePackPayload(_ packID: String) async throws -> Data {
        let url = layout.nodePackURL(packID)
        let before = NodePackIndex.stamp(url)
        if let cached = await nodePackIndex.payload(for: packID, currentStamp: before) {
            return cached
        }
        let payload = try await readStrict(url)
        guard CanonicalHashing.sha256Hex(payload) == packID else {
            await forgetNodePack(packID: packID)
            throw CloudObjectStoreV3Error.notConfirmed("节点 Pack 内容哈希不匹配：\(packID)")
        }
        if let after = NodePackIndex.stamp(url), before == nil || before == after {
            await nodePackIndex.remember(payload: payload, packID: packID, stamp: after)
        }
        return payload
    }

    public func strictTombstonePayloads() async throws -> [Data] {
        let names = try await namesStrict(in: layout.tombstonesDir)
        var payloads: [Data] = []
        for name in names {
            payloads.append(try await readStrict(layout.tombstonesDir.appendingPathComponent(name)))
        }
        return payloads
    }

    // MARK: - Deletion / hiding

    public func deleteObject(_ objectID: String) async throws {
        try await removeIfExists(layout.objectURL(objectID))
    }

    public func deletePack(_ packID: String) async throws {
        try await removeIfExists(layout.packURL(packID))
    }

    public func deleteNode(_ nodeID: String) async throws {
        try await removeIfExists(layout.nodeURL(nodeID))
    }

    public func deleteManifest(projectID: UUID, snapshotID: String) async throws {
        try await removeIfExists(layout.manifestURL(projectID: projectID, snapshotID: snapshotID))
    }

    public func deleteCommit(projectID: UUID, snapshotID: String) async throws {
        try await removeIfExists(layout.commitURL(projectID: projectID, snapshotID: snapshotID))
    }

    private func removeIfExists(_ url: URL) async throws {
        guard try existsStrict(url) else { return }
        do { try await cloudAccess.remove(url) }
        catch { throw CloudObjectStoreV3Error.notConfirmed("无法删除 \(url.lastPathComponent)：\(error)") }
    }

    public func putTombstone(_ payload: Data, id: String) async throws {
        try await cloudAccess.ensureDirectory(layout.tombstonesDir)
        try await cloudAccess.writeAtomically(
            payload,
            to: layout.tombstonesDir.appendingPathComponent("\(id).json")
        )
    }

    public func deleteTombstone(id: String) async throws {
        try await removeIfExists(layout.tombstonesDir.appendingPathComponent("\(id).json"))
    }

    public func hideCommit(projectID: UUID, snapshotID: String, epochID: String) async throws {
        let source = layout.commitURL(projectID: projectID, snapshotID: snapshotID)
        let destination = layout.hiddenCommitURL(projectID: projectID, snapshotID: snapshotID, epochID: epochID)
        let sourceExists = try existsStrict(source)
        let hiddenExists = try existsStrict(destination)
        if !sourceExists {
            if hiddenExists { return }
            throw CloudObjectStoreV3Error.notConfirmed("提交标记缺失：\(snapshotID)")
        }
        try await cloudAccess.ensureDirectory(destination.deletingLastPathComponent())
        try await cloudAccess.move(source, to: destination)
    }

    public func hiddenCommitIDs(epochID: String) async throws -> [String] {
        let root = layout.hiddenCommitsDir(epochID: epochID)
        let result = try await listStrict(root, keys: [.isDirectoryKey])
        guard case .exists(let projects) = result else { return [] }
        var ids: [String] = []
        for project in projects where !project.lastPathComponent.hasPrefix(".") {
            for name in try await namesStrict(in: project) where name.hasSuffix(".commit") {
                ids.append(String(name.dropLast(".commit".count)))
            }
        }
        return ids
    }

    public func deleteHiddenCommit(projectID: UUID, snapshotID: String, epochID: String) async throws {
        try await removeIfExists(layout.hiddenCommitURL(
            projectID: projectID, snapshotID: snapshotID, epochID: epochID
        ))
    }
}

// MARK: - Object lifecycle

extension CloudObjectStoreV3 {
    /// Distinguishes a local file name from a cloud-confirmed object.
    public func objectState(_ objectID: String) async throws -> CloudObjectState {
        let url = layout.objectURL(objectID)
        let observation = await cloudAccess.uploadObservation(url)
        switch observation.disposition {
        case .missing:
            return .absent
        case .localDurable:
            return localDurableIsUploaded
                ? .uploaded(storedSize: Int(clamping: observation.storedSize ?? 0))
                : .localDurable
        case .uploaded:
            return .uploaded(storedSize: Int(clamping: observation.storedSize ?? 0))
        case .uploading:
            return .uploading
        case .failed(let detail):
            return .failed(detail)
        case .metadataUnavailable(let detail):
            return .inaccessible(detail)
        }
    }

    /// Ensures an object is durable before another file references it.
    public func ensureObjectReady(
        _ objectID: String,
        payload: Data,
        storedSize: Int
    ) async throws -> StoredObjectLocation {
        let url = layout.objectURL(objectID)
        guard try existsStrict(url) else {
            try await cloudAccess.ensureDirectory(url.deletingLastPathComponent())
            try await cloudAccess.writeAtomically(payload, to: url)
            try await confirmAndRelease(url)
            return StoredObjectLocation(storedSize: payload.count)
        }

        switch await cloudAccess.uploadDisposition(url) {
        case .missing:
            // Raced with deletion after the existence check: write once, then
            // confirm. This is still a single-writer operation under UploadQueue.
            try await cloudAccess.ensureDirectory(url.deletingLastPathComponent())
            try await cloudAccess.writeAtomically(payload, to: url)
            try await confirmAndRelease(url)
            return StoredObjectLocation(storedSize: payload.count)
        case .uploading:
            do {
                try await cloudAccess.waitForUpload(url)
            } catch {
                throw CloudObjectLifecycleError.uploadNotConfirmed(
                    objectID: objectID,
                    detail: error.localizedDescription
                )
            }
        case .failed:
            // A provider upload error is not permanently fatal: the local
            // encrypted bytes are still available from the spool. Rewriting the
            // content-addressed file is a safe retry and resets the provider's
            // failed upload state.
            try await rewriteAndConfirm(payload, to: url, objectID: objectID)
            return StoredObjectLocation(storedSize: payload.count)
        case .metadataUnavailable(let detail):
            throw CloudObjectLifecycleError.stateUnavailable(objectID: objectID, detail: detail)
        case .localDurable, .uploaded:
            break
        }

        let existing = try await readStrict(url)
        if let objectValidator, !objectValidator(existing, objectID) {
            throw CloudObjectStoreV3Error.objectCorrupted(objectID)
        }
        return StoredObjectLocation(storedSize: existing.count)
    }

    /// Rewrites a failed upload atomically and waits for fresh confirmation.
    /// Used only when the caller still has the exact payload (spool/source).
    private func rewriteAndConfirm(
        _ payload: Data,
        to url: URL,
        objectID: String
    ) async throws {
        do {
            try await cloudAccess.ensureDirectory(url.deletingLastPathComponent())
            try await cloudAccess.writeAtomically(payload, to: url)
            try await confirmAndRelease(url)
        } catch {
            throw CloudObjectLifecycleError.uploadNotConfirmed(
                objectID: objectID,
                detail: error.localizedDescription
            )
        }
    }

}

extension CloudObjectStoreV3 {
    public func packState(_ packID: String) async throws -> CloudObjectState {
        let url = layout.packURL(packID)
        let observation = await cloudAccess.uploadObservation(url)
        switch observation.disposition {
        case .missing:
            return .absent
        case .localDurable:
            return localDurableIsUploaded
                ? .uploaded(storedSize: Int(clamping: observation.storedSize ?? 0))
                : .localDurable
        case .uploaded:
            return .uploaded(storedSize: Int(clamping: observation.storedSize ?? 0))
        case .uploading:
            return .uploading
        case .failed(let detail):
            return .failed(detail)
        case .metadataUnavailable(let detail):
            return .inaccessible(detail)
        }
    }
}

// MARK: - GC device barriers / hidden acknowledgements

extension CloudObjectStoreV3 {
    public func writeHiddenEpochAck(epochID: String, deviceID: String, at date: Date) async throws {
        let record: [String: String] = [
            "epochID": epochID,
            "deviceID": deviceID,
            "acknowledgedAt": ISO8601DateFormatter().string(from: date),
        ]
        let data = try JSONEncoder().encode(record)
        let url = layout.hiddenAckURL(epochID: epochID, deviceID: deviceID)
        try await cloudAccess.ensureDirectory(url.deletingLastPathComponent())
        try await cloudAccess.writeAtomically(data, to: url)
        try await confirmAndRelease(url, expectedHash: CanonicalHashing.sha256Hex(data))
    }

    public func hiddenEpochAcks(epochID: String) async throws -> [String: Date] {
        let directory = layout.hiddenAckURL(epochID: epochID, deviceID: "x").deletingLastPathComponent()
        switch try await listStrict(directory, keys: [.isRegularFileKey]) {
        case .notFound:
            return [:]
        case .exists(let entries):
            var result: [String: Date] = [:]
            let decoder = JSONDecoder()
            for entry in entries where entry.pathExtension == "json" {
                let data = try await readStrict(entry)
                let object = try decoder.decode([String: String].self, from: data)
                guard let device = object["deviceID"],
                      let raw = object["acknowledgedAt"],
                      let date = ISO8601DateFormatter().date(from: raw) else { continue }
                result[device] = date
            }
            return result
        }
    }

    public func writeDeviceBarrier(_ barrier: GCDeviceBarrier) async throws {
        let data = try JSONEncoder.canonical.encode(barrier)
        let url = layout.barrierURL(epochID: barrier.epochID, deviceID: barrier.deviceID)
        try await cloudAccess.ensureDirectory(url.deletingLastPathComponent())
        try await cloudAccess.writeAtomically(data, to: url)
        try await confirmAndRelease(url, expectedHash: CanonicalHashing.sha256Hex(data))
    }

    public func deviceBarrier(epochID: String, deviceID: String) async throws -> GCDeviceBarrier? {
        let url = layout.barrierURL(epochID: epochID, deviceID: deviceID)
        guard try existsStrict(url) else { return nil }
        let data = try await readStrict(url)
        do {
            return try JSONDecoder.canonical.decode(GCDeviceBarrier.self, from: data)
        } catch {
            throw CloudObjectStoreV3Error.notConfirmed("GC Barrier 损坏：\(epochID)/\(deviceID)")
        }
    }

    public func deviceBarriers(epochID: String) async throws -> [GCDeviceBarrier] {
        let directory = layout.barriersDir.appendingPathComponent(epochID, isDirectory: true)
        switch try await listStrict(directory, keys: [.isRegularFileKey]) {
        case .notFound:
            return []
        case .exists(let entries):
            var barriers: [GCDeviceBarrier] = []
            for entry in entries where entry.pathExtension == "json" {
                let data = try await readStrict(entry)
                do {
                    barriers.append(try JSONDecoder.canonical.decode(GCDeviceBarrier.self, from: data))
                } catch {
                    throw CloudObjectStoreV3Error.notConfirmed("GC Barrier 损坏：\(entry.lastPathComponent)")
                }
            }
            return barriers
        }
    }

    public func deleteDeviceBarrier(epochID: String, deviceID: String) async throws {
        let url = layout.barrierURL(epochID: epochID, deviceID: deviceID)
        guard try existsStrict(url) else { return }
        try await cloudAccess.remove(url)
    }

    /// Enumerates every active barrier and returns the snapshots it protects.
    /// Used by the restore entry point; an enumeration failure aborts restore.
    public func blockedSnapshotIDs() async throws -> Set<String> {
        let result = try await listStrict(layout.barriersDir, keys: [.isDirectoryKey])
        guard case .exists(let epochs) = result else { return [] }
        var blocked = Set<String>()
        for epochDir in epochs {
            let entries = try await listStrict(epochDir, keys: [.isRegularFileKey])
            guard case .exists(let files) = entries else { continue }
            for file in files where file.pathExtension == "json" {
                let data = try await readStrict(file)
                let barrier = try JSONDecoder.canonical.decode(GCDeviceBarrier.self, from: data)
                if barrier.phase != .released {
                    blocked.formUnion(barrier.candidateSnapshotIDs)
                }
            }
        }
        return blocked
    }
}

extension CloudObjectStoreV3: RemoteReuseRevisionProviding {
    public func readWithReuseRevision(
        _ id: String, isPack: Bool
    ) async throws -> (payload: Data, revision: String?)? {
        let url = isPack ? layout.packURL(id) : layout.objectURL(id)
        guard try existsStrict(url) else {
            throw CloudObjectStoreV3Error.objectMissing(id)
        }
        return try await cloudAccess.withReadLease(url) {
            let before: String?
            let payload: Data
            let after: String?
            if let iCloud = cloudAccess.access as? ICloudCoordinatedFileAccess {
                // A placeholder reports its logical size before download.
                // Observe the revision inside the coordinated, materialized read.
                (before, payload, after) = try await iCloud.withDownloadedRead(url) { actual in
                    let before = reuseRevision(id, isPack: isPack)
                    let payload = try autoreleasepool { try Data(contentsOf: actual) }
                    return (before, payload, reuseRevision(id, isPack: isPack))
                }
            } else {
                before = reuseRevision(id, isPack: isPack)
                payload = try await cloudAccess.access.read(url)
                after = reuseRevision(id, isPack: isPack)
            }
            guard before == after else {
                throw CloudObjectLifecycleError.stateUnavailable(
                    objectID: id, detail: "读取期间云端对象版本发生变化"
                )
            }
            return (payload, after)
        }
    }

    public func reuseRevision(_ id: String, isPack: Bool) -> String? {
        let url = isPack ? layout.packURL(id) : layout.objectURL(id)
        let revision: String
        if cloudAccess.access is ICloudCoordinatedFileAccess {
            // The provider's generation identifier changes if the bytes change.
            // A missing or unsupported token always forfeits the cache hit.
            let freshURL = URL(fileURLWithPath: url.path)
            guard let values = try? freshURL.resourceValues(forKeys: [
                .isUbiquitousItemKey, .generationIdentifierKey, .fileResourceIdentifierKey
            ]), values.isUbiquitousItem == true,
                  let generation = Self.revisionToken(values.generationIdentifier),
                  let identity = Self.revisionToken(values.fileResourceIdentifier) else { return nil }
            revision = "\(identity)|\(generation)"
        } else if cloudAccess.access is LocalFileAccess {
            var info = stat()
            guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
            revision = "\(info.st_dev):\(info.st_ino):\(info.st_size):\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec)"
        } else {
            return nil
        }
        return Self.receiptKey(url, revision: revision, keyHash: CanonicalHashing.sha256Hex(masterKey))
    }

    static func receiptKey(_ url: URL, revision: String, keyHash: String) -> String {
        CanonicalHashing.hex(of: [
            "CodeTime v3 reuse verification 1", url.standardizedFileURL.path, revision, keyHash
        ])
    }

    public func reuseContentReceiptKey(_ id: String, isPack: Bool) -> String? {
        guard cloudAccess.access is ICloudCoordinatedFileAccess else { return nil }
        let url = isPack ? layout.packURL(id) : layout.objectURL(id)
        return CanonicalHashing.hex(of: [
            "CodeTime v3 content verification 1", url.standardizedFileURL.path,
            CanonicalHashing.sha256Hex(masterKey)
        ])
    }

    static func revisionToken(_ token: Any?) -> String? {
        switch token {
        case let data as Data: return "data:\(data.base64EncodedString())"
        case let number as NSNumber: return "number:\(number.stringValue)"
        case let string as String: return "string:\(string)"
        default: return nil
        }
    }
}

/// Lookup state for packed directory nodes. Shared by every copy of
/// `CloudObjectStoreV3` (a struct) so one walk pays for the pack scan once.
actor NodePackIndex {
    private struct Hit {
        let packID: String
        let entry: ObjectPackFormat.Entry
    }

    private var hits: [String: Hit] = [:]
    private var scannedPacks: Set<String> = []
    // Check the current filesystem identity before using bytes across calls.
    // The pack hash is checked on every miss, including after materialization.
    struct Stamp: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let changed: Int
        let nanos: Int
    }

    static func stamp(_ url: URL) -> Stamp? {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
        return Stamp(device: info.st_dev, inode: info.st_ino, size: info.st_size,
                     changed: info.st_ctimespec.tv_sec, nanos: info.st_ctimespec.tv_nsec)
    }

    private var payloads: [String: (stamp: Stamp, data: Data)] = [:]
    private let byteLimit = 16 * 1024 * 1024
    private var payloadOrder: [String] = []
    private let payloadLimit = 4

    func entry(for nodeID: String) -> (packID: String, entry: ObjectPackFormat.Entry)? {
        guard let hit = hits[nodeID] else { return nil }
        return (hit.packID, hit.entry)
    }

    func packID(for nodeID: String) -> String? { hits[nodeID]?.packID }

    func isScanned(_ packID: String) -> Bool { scannedPacks.contains(packID) }

    func record(packID: String, entries: [ObjectPackFormat.Entry]) {
        scannedPacks.insert(packID)
        for entry in entries {
            // Later packs never redefine an existing node: nodes are immutable.
            if hits[entry.objectID] == nil {
                hits[entry.objectID] = Hit(packID: packID, entry: entry)
            }
        }
    }

    /// Remembers one cached node without claiming the rest of the pack has
    /// already been scanned.
    func rememberSavedEntry(
        nodeID: String,
        packID: String,
        entry: ObjectPackFormat.Entry
    ) {
        if hits[nodeID] == nil {
            hits[nodeID] = Hit(packID: packID, entry: entry)
        }
    }

    func payload(for packID: String, currentStamp: Stamp?) -> Data? {
        guard let saved = payloads[packID] else { return nil }
        if let currentStamp, saved.stamp != currentStamp { return nil }
        return saved.data
    }

    func allNodeIDs() -> [String] { Array(hits.keys) }

    /// Drops every trace of a deleted pack so a later lookup cannot resolve a
    /// node to a pack that no longer exists.
    func forget(packID: String) {
        scannedPacks.remove(packID)
        payloads.removeValue(forKey: packID)
        payloadOrder.removeAll { $0 == packID }
        hits = hits.filter { $0.value.packID != packID }
    }

    func remember(payload: Data, packID: String, stamp: Stamp) {
        guard payload.count <= byteLimit else { return }
        payloads[packID] = (stamp, payload)
        payloadOrder.removeAll { $0 == packID }
        payloadOrder.append(packID)
        while payloadOrder.count > payloadLimit || payloads.values.reduce(0, { $0 + $1.data.count }) > byteLimit {
            let evicted = payloadOrder.removeFirst()
            payloads.removeValue(forKey: evicted)
        }
    }

}
