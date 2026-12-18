import Foundation
import SharedModels
import BackupEngine
import CloudMirrorStore

/// Remembers which v3 snapshots were created as migration baselines, so the
/// verification step proves exactly those versions instead of guessing.
public actor MigrationBaselineRegistry {
    private var records: [UUID: MigrationRecordV3] = [:]
    private let journal: (any MigrationJournaling)?
    private let clock: @Sendable () -> Date

    public init(
        journal: (any MigrationJournaling)? = nil,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.journal = journal
        self.clock = clock
    }

    public func ensurePending(projectID: UUID, sourceRepositoryID: String) async throws {
        if records[projectID]?.sourceRepositoryID == sourceRepositoryID { return }
        if let existing = try await journal?.migrationRecord(projectID: projectID),
           existing.sourceRepositoryID == sourceRepositoryID {
            records[projectID] = existing
            return
        }
        let record = MigrationRecordV3(
            migrationID: MigrationRecordV3.identifier(
                projectID: projectID,
                sourceRepositoryID: sourceRepositoryID
            ),
            projectID: projectID,
            sourceRepositoryID: sourceRepositoryID,
            state: .pending,
            startedAt: clock(),
            updatedAt: clock()
        )
        try await persist(record)
    }

    public func record(
        _ snapshotID: String,
        projectID: UUID,
        sourceRepositoryID: String
    ) async throws {
        var record = try existingRecord(projectID: projectID, sourceRepositoryID: sourceRepositoryID)
        record.baselineSnapshotID = snapshotID
        record.state = .baselineCreated
        record.updatedAt = clock()
        try await persist(record)
    }

    public func markVerified(projectID: UUID, sourceRepositoryID: String) async throws {
        var record = try existingRecord(projectID: projectID, sourceRepositoryID: sourceRepositoryID)
        record.state = .baselineVerified
        record.updatedAt = clock()
        try await persist(record)
    }

    public func markCompleted(projectID: UUID, sourceRepositoryID: String) async throws {
        var record = try existingRecord(projectID: projectID, sourceRepositoryID: sourceRepositoryID)
        record.state = .completed
        record.updatedAt = clock()
        try await persist(record)
    }

    public func record(projectID: UUID) -> MigrationRecordV3? {
        records[projectID]
    }

    private func existingRecord(projectID: UUID, sourceRepositoryID: String) throws -> MigrationRecordV3 {
        guard let record = records[projectID], record.sourceRepositoryID == sourceRepositoryID else {
            throw CodeTimeError.repositoryUnavailable("缺少项目 \(projectID) 的迁移记录")
        }
        return record
    }

    private func persist(_ record: MigrationRecordV3) async throws {
        try await journal?.upsertMigrationRecord(record)
        records[record.projectID] = record
    }
}

/// Records the exact repository directory and cloud manifest verified before
/// the archive move. A cleanup retry can verify cloud data after a partial
/// deletion, when the archive itself may no longer open as a Kopia repository.
struct LegacyCleanupProof: Codable, Sendable {
    let generationID: UUID
    let manifestHash: String
    private let volume: UInt64
    private let inode: UInt64

    init(generation: CloudGeneration, directory: URL) throws {
        guard !generation.manifestHash.isEmpty,
              let identity = try Self.directoryIdentity(directory) else {
            throw CodeTimeError.restoreVerificationFailed("无法记录已验证的旧仓库清理凭据")
        }
        generationID = generation.id
        manifestHash = generation.manifestHash
        volume = identity.volume
        inode = identity.inode
    }

    static func key(repositoryID: UUID) -> String {
        "migration.legacy-cleanup.\(repositoryID.uuidString)"
    }

    func matches(_ directory: URL) throws -> Bool {
        guard let identity = try Self.directoryIdentity(directory) else { return false }
        return identity.volume == volume && identity.inode == inode
    }

    private static func directoryIdentity(_ url: URL) throws -> (volume: UInt64, inode: UInt64)? {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              let volume = attributes[.systemNumber] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber else { return nil }
        return (volume.uint64Value, inode.uint64Value)
    }
}

private enum LegacyReadPreparationError: Error {
    /// A readable generation did not contain every requested snapshot.
    case snapshotMissing
}

/// Read-only compatibility layer for the legacy Kopia world (§14).
///
/// Everything that still touches the v2 repository — listing old versions,
/// publishing the old repository to the v2 cloud format, verifying it, and
/// finally releasing the local copy — is isolated here. The cloud-first engine
/// never calls into this type.
///
/// The safety ordering lives in `BackupMigrationCoordinator`; this type only
/// performs the individual steps and reports facts.
public struct LegacyKopiaCoordinator: Sendable, MigrationProbing {
    private let engine: KopiaBackupEngine
    private let store: CloudStore
    private let repositoryID: UUID
    private let deviceID: UUID
    private let legacyRoot: URL
    private let snapshotIDs: @Sendable () async throws -> [String]
    private let activeProjects: @Sendable () async throws -> [Project]
    /// Every configured project, enabled or not. Used only to tell "this Mac has
    /// no projects" (a legitimate empty baseline) apart from "the user disabled
    /// every project", which must block instead of reporting a silent success.
    private let allProjects: @Sendable () async throws -> [Project]
    /// Creates (or resumes) a v3 baseline for one project; the snapshot ID is
    /// recorded so verification later proves the exact same versions.
    private let makeNativeBaseline: @Sendable (Project) async throws -> String?
    private let verifyNativeSnapshot: @Sendable (String) async throws -> Bool
    private actor CloudCoverage {
        private var rebuilt: (id: UUID, manifestHash: String, snapshots: Set<String>)?

        func snapshots(
            in generation: CloudGeneration,
            refresh: Bool,
            read: @Sendable (CloudGeneration) async throws -> Set<String>
        ) async throws -> Set<String> {
            if !refresh, let rebuilt,
               rebuilt.id == generation.id, rebuilt.manifestHash == generation.manifestHash {
                return rebuilt.snapshots
            }
            let actual = try await read(generation)
            rebuilt = (generation.id, generation.manifestHash, actual)
            return actual
        }
    }

    private let cloudCoverage = CloudCoverage()
    private let repositorySnapshotIDs: @Sendable () async throws -> Set<String>
    private let cloudSnapshotIDs: @Sendable (CloudGeneration) async throws -> Set<String>
    private let recordCleanupProof: @Sendable (CloudGeneration, URL) async throws -> Void
    private let baselines: MigrationBaselineRegistry
    private let makeEngineAtRoot: @Sendable (URL) async throws -> KopiaBackupEngine
    private let clock: @Sendable () -> Date

    public init(
        engine: KopiaBackupEngine,
        store: CloudStore,
        repositoryID: UUID,
        deviceID: UUID,
        legacyRoot: URL,
        snapshotIDs: @escaping @Sendable () async throws -> [String],
        activeProjects: @escaping @Sendable () async throws -> [Project],
        allProjects: (@Sendable () async throws -> [Project])? = nil,
        makeNativeBaseline: @escaping @Sendable (Project) async throws -> String?,
        verifyNativeSnapshot: @escaping @Sendable (String) async throws -> Bool,
        makeEngineAtRoot: @escaping @Sendable (URL) async throws -> KopiaBackupEngine,
        repositorySnapshotIDs: (@Sendable () async throws -> Set<String>)? = nil,
        cloudSnapshotIDs: (@Sendable (UUID) async throws -> Set<String>)? = nil,
        recordCleanupProof: @escaping @Sendable (CloudGeneration, URL) async throws -> Void = { _, _ in
            throw CodeTimeError.repositoryUnavailable("无法持久化旧仓库清理凭据")
        },
        baselines: MigrationBaselineRegistry = MigrationBaselineRegistry(),
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.engine = engine
        self.store = store
        self.repositoryID = repositoryID
        self.deviceID = deviceID
        self.legacyRoot = legacyRoot
        self.snapshotIDs = snapshotIDs
        self.activeProjects = activeProjects
        self.allProjects = allProjects ?? activeProjects
        self.makeNativeBaseline = makeNativeBaseline
        self.verifyNativeSnapshot = verifyNativeSnapshot
        self.repositorySnapshotIDs = repositorySnapshotIDs ?? {
            guard await engine.repositoryState() == .ready else {
                throw CodeTimeError.repositoryUnavailable("无法读取本地 Kopia 仓库的快照清单")
            }
            return try await engine.snapshotIdentifiers()
        }
        self.recordCleanupProof = recordCleanupProof
        self.cloudSnapshotIDs = { generation in
            let generationID = generation.id
            if let cloudSnapshotIDs { return try await cloudSnapshotIDs(generationID) }
            let integrity: VerificationResult
            if let mirror = store as? CloudMirrorStore {
                guard !generation.manifestHash.isEmpty else {
                    throw CodeTimeError.restoreVerificationFailed("无法确认旧备份的云端清单哈希")
                }
                integrity = try await mirror.verifyGeneration(
                    generationID, requireUploaded: true, expectedManifestHash: generation.manifestHash
                )
                if integrity.outcome == .passed,
                   try await mirror.generationMatchesLocalRepository(
                       generationID, expectedManifestHash: generation.manifestHash
                   ) {
                    return try await engine.snapshotIdentifiers()
                }
            } else {
                integrity = try await store.verifyGeneration(generationID)
            }
            guard integrity.outcome == .passed else {
                throw CodeTimeError.restoreVerificationFailed(integrity.details)
            }
            let fm = FileManager.default
            let root = fm.temporaryDirectory
                .appendingPathComponent("CodeTimeMigration-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? fm.removeItem(at: root) }
            let repo = root.appendingPathComponent(repositoryID.uuidString).appendingPathComponent("repo")
            if let mirror = store as? CloudMirrorStore {
                try await mirror.restoreRepository(
                    generationId: generationID, destination: repo, expectedManifestHash: generation.manifestHash
                )
            } else {
                try await store.restoreRepository(generationId: generationID, destination: repo)
            }
            guard try !fm.contentsOfDirectory(atPath: repo.path).isEmpty else {
                throw CodeTimeError.repositoryUnavailable("云端副本中的 Kopia 仓库为空")
            }
            let restored = try await makeEngineAtRoot(root)
            // A valid cloud copy has repo files but no machine-local Kopia config.
            return try await restored.snapshotIdentifiers()
        }
        self.baselines = baselines
        self.makeEngineAtRoot = makeEngineAtRoot
        self.clock = clock
    }

    // MARK: - Legacy access

    /// Old versions are still listed and restored through the Kopia engine; the
    /// v3 switch never deletes them.
    public func listLegacySnapshots(project: Project) async throws -> [Snapshot] {
        try await engine.listSnapshots(project: project)
    }

    public func legacyEngine() -> KopiaBackupEngine { engine }

    /// A read-only legacy engine plus the temporary directory it needs, if any.
    ///
    /// When the local repository is present the existing engine is returned. When
    /// it was released (or never existed on this Mac), the newest Cloud Format v2
    /// generation that contains the old snapshots is exposed as a temporary
    /// read-only view and connected with the same password. The caller owns the
    /// temporary directory and must remove it when done.
    public func legacyEngineForRead(
        snapshotIDs: [String] = [],
        preferredGenerationID: UUID? = nil
    ) async throws -> (
        engine: KopiaBackupEngine,
        temporaryRoot: URL?,
        snapshotIDs: Set<String>,
        confirmedGenerationID: UUID?
    ) {
        let required = Set(snapshotIDs)
        if await engine.repositoryState() == .ready {
            let available = try await engine.snapshotIdentifiers()
            if required.isSubset(of: available) {
                return (engine, nil, available, nil)
            }
        }
        let fm = FileManager.default
        func prepare(
            _ generationID: UUID
        ) async throws -> (
            engine: KopiaBackupEngine,
            temporaryRoot: URL?,
            snapshotIDs: Set<String>,
            confirmedGenerationID: UUID?
        ) {
            let temporaryRoot = fm.temporaryDirectory
                .appendingPathComponent("CodeTimeLegacy-\(UUID().uuidString)", isDirectory: true)
            let repositoryURL = temporaryRoot
                .appendingPathComponent(repositoryID.uuidString, isDirectory: true)
                .appendingPathComponent("repo", isDirectory: true)
            do {
                try fm.createDirectory(at: repositoryURL, withIntermediateDirectories: true)
                if let mirror = store as? CloudMirrorStore {
                    try await mirror.linkRepositoryForRead(
                        generationId: generationID,
                        destination: repositoryURL
                    )
                } else {
                    try await store.restoreRepository(
                        generationId: generationID,
                        destination: repositoryURL
                    )
                }
                let temporaryEngine = try await makeEngineAtRoot(temporaryRoot)
                try await temporaryEngine.ensureRepository()
                let available = try await temporaryEngine.snapshotIdentifiers()
                guard required.isSubset(of: available) else {
                    throw LegacyReadPreparationError.snapshotMissing
                }
                let confirmed: UUID?
                if let mirror = store as? CloudMirrorStore,
                   await mirror.isGenerationUploadConfirmed(generationID) {
                    confirmed = generationID
                } else {
                    confirmed = nil
                }
                return (temporaryEngine, temporaryRoot, available, confirmed)
            } catch {
                try? fm.removeItem(at: temporaryRoot)
                throw error
            }
        }

        var preferredError: Error?
        if let preferredGenerationID {
            do {
                return try await prepare(preferredGenerationID)
            } catch is CancellationError {
                throw CancellationError()
            } catch LegacyReadPreparationError.snapshotMissing {
                // The recorded generation may predate the requested snapshot.
                // Fall through to the complete generation inventory instead of
                // reusing a read-only repository that does not contain it.
            } catch {
                guard Self.shouldTryAlternateGeneration(after: error) else {
                    throw error
                }
                preferredError = error
            }
        }

        let generations: [CloudGeneration]
        do {
            generations = try await store.listGenerations(repositoryId: repositoryID)
        } catch {
            throw preferredError ?? error
        }
        let candidates = generations.filter {
            $0.state == .published || $0.state == .verified
        }
        let ordered = candidates.sorted {
            ($0.publishedAt ?? $0.createdAt) > ($1.publishedAt ?? $1.createdAt)
        }
        if required.isEmpty {
            guard let newest = ordered.first else {
                throw preferredError
                    ?? CodeTimeError.restoreSourceUnavailable("云端没有可用的旧版 v2 备份")
            }
            return try await prepare(newest.id)
        }

        // Manifests carry the cumulative legacy inventory, but older builds could
        // label that inventory inaccurately. Always try the newest repository;
        // when retention has pruned a snapshot from it, also try the oldest
        // generation that still listed the snapshot.
        let matching = ordered.filter { generation in
            required.isSubset(of: Set(generation.snapshotIDs))
        }
        var candidatesToTry: [UUID] = []
        if let newestOverall = ordered.first?.id {
            candidatesToTry.append(newestOverall)
        }
        if let newestMatch = matching.first?.id, !candidatesToTry.contains(newestMatch) {
            candidatesToTry.append(newestMatch)
        }
        if let oldestMatch = matching.last?.id, !candidatesToTry.contains(oldestMatch) {
            candidatesToTry.append(oldestMatch)
        }
        guard !candidatesToTry.isEmpty else {
            throw preferredError
                ?? CodeTimeError.restoreSourceUnavailable("云端没有可用的旧版 v2 备份")
        }
        var firstProviderError: Error?
        for generationID in candidatesToTry {
            do {
                return try await prepare(generationID)
            } catch is CancellationError {
                throw CancellationError()
            } catch LegacyReadPreparationError.snapshotMissing {
                continue
            } catch {
                if firstProviderError == nil { firstProviderError = error }
                continue
            }
        }
        if let firstProviderError {
            throw firstProviderError
        }
        throw CodeTimeError.restoreSourceUnavailable(
            "这个旧版快照不在可用的 v2 备份中，可能已被保留策略清理"
        )
    }

    private static func shouldTryAlternateGeneration(after error: Error) -> Bool {
        guard let cloudError = error as? CloudStoreError else { return false }
        switch cloudError {
        case .invalidFormat, .manifestUnavailable, .manifestNotDownloaded,
             .manifestCorrupt, .objectMissing:
            return true
        default:
            return false
        }
    }

    /// Bytes currently occupied by local Kopia repositories. A fresh v3 install
    /// has none; a legacy install reports the real number the user may reclaim.
    public func localRepositoryBytes() -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: engine.repositoryRootURL,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if values?.isRegularFile == true {
                total += Int64(values?.fileSize ?? 0)
            }
        }
        return total
    }

    // MARK: - Migration steps

    public func inspectLegacy() async throws -> LegacyRepositoryState {
        let generations = try await store.listGenerations(repositoryId: repositoryID)
        let contents = try FileManager.default.contentsOfDirectory(atPath: engine.repositoryRootURL.path)
        return LegacyRepositoryState(
            localPresent: !contents.isEmpty,
            localBytes: localRepositoryBytes(),
            cloudV2Present: !generations.isEmpty,
            cloudV2Verified: generations.contains {
                $0.state == .verified || $0.verifiedAt != nil
            }
        )
    }

    private func legacySnapshotInventory() async throws -> Set<String> {
        let indexed = try await snapshotIDs()
        let actual = try await repositorySnapshotIDs()
        return actual.union(indexed)
    }

    private func coveringGenerations(for expected: Set<String>) async throws -> [CloudGeneration] {
        try await store.listGenerations(repositoryId: repositoryID)
            .filter {
                ($0.state == .published || $0.state == .verified)
                    && expected.isSubset(of: Set($0.snapshotIDs))
            }
            .sorted { ($0.publishedAt ?? $0.createdAt) > ($1.publishedAt ?? $1.createdAt) }
    }

    public func publishLegacyToCloud() async throws {
        let expected = try await legacySnapshotInventory()
        let candidates = try await coveringGenerations(for: expected)
        // An existing generation may have been labelled with an incomplete or
        // inaccurate inventory by older builds. Actual Kopia coverage is the proof.
        if let newest = candidates.first {
            let actual = try await cloudCoverage.snapshots(in: newest, refresh: false, read: cloudSnapshotIDs)
            if expected.isSubset(of: actual) { return }
        }

        let generation = CloudGeneration(
            repositoryID: repositoryID,
            deviceID: deviceID,
            state: .staging,
            snapshotIDs: expected.sorted()
        )
        try await store.publish(repositoryId: repositoryID, generation: generation)
    }

    public func verifyLegacyCloud() async throws -> Bool {
        try await verifiedLegacyGeneration(refresh: false) != nil
    }

    private func verifiedLegacyGeneration(refresh: Bool) async throws -> CloudGeneration? {
        let expected = try await legacySnapshotInventory()
        guard let newest = try await coveringGenerations(for: expected).first else { return nil }
        let actual = try await cloudCoverage.snapshots(in: newest, refresh: refresh, read: cloudSnapshotIDs)
        return expected.isSubset(of: actual) ? newest : nil
    }

    private struct ProjectInventory: Equatable {
        let all: Set<UUID>
        let active: Set<UUID>
    }

    private func baselineProjects() async throws -> (projects: [Project], inventory: ProjectInventory) {
        let all = try await allProjects()
        let projects = try await activeProjects()
        let inventory = ProjectInventory(all: Set(all.map(\.id)), active: Set(projects.map(\.id)))
        guard inventory.active.isSubset(of: inventory.all) else {
            throw CodeTimeError.repositoryUnavailable("迁移期间项目清单发生变化，请重试")
        }
        return (projects, inventory)
    }

    public func createNativeBaseline() async throws -> Bool {
        let (projects, inventory) = try await baselineProjects()
        if projects.isEmpty, !inventory.all.isEmpty {
            throw CodeTimeError.repositoryUnavailable(
                "有 \(inventory.all.count) 个项目未启用，无法建立新格式基线。请先在「项目」里启用要备份的项目，再重新开始迁移。"
            )
        }
        let sourceRepositoryID = repositoryID.uuidString
        for project in projects {
            try Task.checkCancellation()
            try await baselines.ensurePending(projectID: project.id, sourceRepositoryID: sourceRepositoryID)
            if let existing = await baselines.record(projectID: project.id),
               let snapshotID = existing.baselineSnapshotID,
               try await verifyNativeSnapshot(snapshotID) {
                continue
            }
            guard let snapshotID = try await makeNativeBaseline(project) else { return false }
            try await baselines.record(
                snapshotID, projectID: project.id, sourceRepositoryID: sourceRepositoryID
            )
        }
        return true
    }

    public func verifyNativeBaseline() async throws -> Bool {
        let (projects, inventory) = try await baselineProjects()
        if projects.isEmpty { return inventory.all.isEmpty }
        let sourceRepositoryID = repositoryID.uuidString
        for project in projects {
            try Task.checkCancellation()
            guard let record = await baselines.record(projectID: project.id),
                  record.sourceRepositoryID == sourceRepositoryID,
                  let snapshotID = record.baselineSnapshotID,
                  try await verifyNativeSnapshot(snapshotID) else { return false }
            try await baselines.markVerified(projectID: project.id, sourceRepositoryID: sourceRepositoryID)
        }
        return try await baselineProjects().inventory == inventory
    }

    public var cleanupArchive: URL {
        Self.cleanupArchive(in: legacyRoot, repositoryID: repositoryID)
    }

    static func cleanupArchive(in legacyRoot: URL, repositoryID: UUID) -> URL {
        legacyRoot.appendingPathComponent("kopia-\(repositoryID.uuidString)", isDirectory: true)
    }

    /// The service has already durably switched to v3. Move only this repository,
    /// leaving the parent and any other repositories in place. On interruption or
    /// partial deletion, the staging path is available for a later cleanup retry.
    public func cleanupLegacyLocal() async throws {
        guard let generation = try await verifiedLegacyGeneration(refresh: true) else {
            throw CodeTimeError.restoreVerificationFailed("旧备份云端覆盖已变化，已保留本地仓库")
        }
        let (projects, inventory) = try await baselineProjects()
        let sourceRepositoryID = repositoryID.uuidString
        guard !projects.isEmpty || inventory.all.isEmpty else {
            throw CodeTimeError.repositoryUnavailable("项目清单变化，旧仓库已保留")
        }
        for project in projects {
            guard let record = await baselines.record(projectID: project.id),
                  record.state == .baselineVerified || record.state == .completed else {
                throw CodeTimeError.repositoryUnavailable("项目 \(project.id) 没有已验证的迁移基线")
            }
            try await baselines.markCompleted(projectID: project.id, sourceRepositoryID: sourceRepositoryID)
        }
        try Task.checkCancellation()
        let fm = FileManager.default
        try fm.createDirectory(at: legacyRoot, withIntermediateDirectories: true)
        try await recordCleanupProof(generation, engine.repositoryRootURL)
        try Task.checkCancellation()
        try fm.moveItem(at: engine.repositoryRootURL, to: cleanupArchive)
        try removeCleanupArchive()
    }

    public func removeCleanupArchive() throws {
        try FileManager.default.removeItem(at: cleanupArchive)
    }
}
