import Foundation
import SharedModels

public struct AppPaths: Sendable {
    public let root: URL
    public let database: URL
    public let repositories: URL
    public let cache: URL
    public let spool: URL
    public let logs: URL
    public let recovery: URL
    public let schedulerLock: URL
    public let agentLock: URL
    /// Legacy Kopia repositories moved here during migration. Kept until the user
    /// approves releasing them (§14.5); never part of the v3 layout.
    public let legacy: URL
    public let legacyKopia: URL
    /// Rebuildable v3 index data and the bounded encrypted-download cache.
    public let cacheMetadata: URL
    public let downloadedObjects: URL
    /// Encrypted data that has not been confirmed uploaded. Never LRU-evicted.
    public let spoolPending: URL
    public let spoolJournal: URL
    /// Verified restore staging; cleared on completion and on launch.
    public let restoreStaging: URL
    /// Stable directory outside `root` that survives `replaceItemAt(root, …)`.
    /// Lifecycle coordination locks and migration journal files live here.
    public let lifecycleDir: URL
    public let migrationLock: URL
    public let migrationRequest: URL
    /// Cooperative stop marker used while a signed online updater replaces the
    /// application bundle. The LaunchAgent exits without a migration request.
    public let updateRequest: URL
    /// The unified shared/exclusive lifecycle lock file path.
    public let lifecycleLockPath: URL
    /// Shared (backup/restore) vs exclusive (GC/migration) runtime lock.
    public let runtimeLease: URL

    public init(root: URL) {
        self.root = root
        self.database = root.appendingPathComponent("database/codetime.sqlite")
        self.repositories = root.appendingPathComponent("repositories", isDirectory: true)
        self.cache = root.appendingPathComponent("cache", isDirectory: true)
        self.spool = root.appendingPathComponent("spool", isDirectory: true)
        self.logs = root.appendingPathComponent("logs", isDirectory: true)
        self.recovery = root.appendingPathComponent("recovery", isDirectory: true)
        self.legacy = root.appendingPathComponent("legacy", isDirectory: true)
        self.legacyKopia = root.appendingPathComponent("legacy/kopia", isDirectory: true)
        self.cacheMetadata = root.appendingPathComponent("cache/metadata", isDirectory: true)
        self.downloadedObjects = root.appendingPathComponent("cache/downloaded-objects", isDirectory: true)
        self.spoolPending = root.appendingPathComponent("spool/pending", isDirectory: true)
        self.spoolJournal = root.appendingPathComponent("spool/journal", isDirectory: true)
        self.restoreStaging = root.appendingPathComponent("cache/restore-staging", isDirectory: true)
        // Lifecycle locks live OUTSIDE the replaceable data root so they survive
        // a whole-root swap during Beta → Release migration.
        self.lifecycleDir = root.deletingLastPathComponent()
            .appendingPathComponent(".codetime-lifecycle", isDirectory: true)
        self.schedulerLock = lifecycleDir.appendingPathComponent("scheduler.lock")
        self.agentLock = lifecycleDir.appendingPathComponent("agent.lock")
        self.migrationLock = lifecycleDir.appendingPathComponent("migration.lock")
        self.migrationRequest = lifecycleDir.appendingPathComponent("migration-request.json")
        self.updateRequest = lifecycleDir.appendingPathComponent("online-update-request")
        self.lifecycleLockPath = lifecycleDir.appendingPathComponent("lifecycle.lock")
        self.runtimeLease = lifecycleDir.appendingPathComponent("runtime-lease.lock")
    }

    public static func standard() throws -> AppPaths {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw CodeTimeError.repositoryUnavailable("无法定位 Application Support")
        }
        return AppPaths(root: base.appendingPathComponent("CodeTime", isDirectory: true))
    }

    /// Marks the app's own data as excluded from system backups.
    ///
    /// Temvra already keeps its encrypted backup in iCloud. Letting Time Machine
    /// also copy the local (often dataless) iCloud items pins the blocks iCloud
    /// just released, so the disk fills even though the product evicted everything
    /// it could. Excluding the app's data breaks that loop.
    ///
    /// Idempotent: re-stamping an already excluded URL is a no-op.
    public func excludeFromSystemBackup() {
        Self.markExcludedFromSystemBackup(root)
        Self.markExcludedFromSystemBackup(lifecycleDir)
    }

    /// Stamps `isExcludedFromBackup` on a directory. Failures are ignored on
    /// purpose: an exclusion is an optimisation, never a reason to fail a backup.
    public static func markExcludedFromSystemBackup(_ url: URL) {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutable = url
        try? mutable.setResourceValues(values)
        if (try? url.resourceValues(forKeys: [.isExcludedFromBackupKey]))?
            .isExcludedFromBackup == true { return }
        // A FileProvider-backed directory (the iCloud documents folder) ignores
        // the resource value, but Time Machine reads the extended attribute
        // directly, which is what `tmutil addexclusion` writes.
        setBackupExclusionAttribute(url)
    }

    private static let backupExclusionAttribute = "com.apple.metadata:com_apple_backup_excludeItem"

    private static func setBackupExclusionAttribute(_ url: URL) {
        let name = backupExclusionAttribute
        let bytes = Array(name.utf8)
        _ = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return bytes.withUnsafeBytes { buffer in
                setxattr(path, name, buffer.baseAddress, buffer.count, 0, 0)
            }
        }
    }

    /// True when either mechanism reports the path as excluded. Used by tests and
    /// by the app's diagnostics.
    public static func isExcludedFromSystemBackup(_ url: URL) -> Bool {
        if (try? url.resourceValues(forKeys: [.isExcludedFromBackupKey]))?
            .isExcludedFromBackup == true { return true }
        let name = backupExclusionAttribute
        return url.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return false }
            return getxattr(path, name, nil, 0, 0, 0) > 0
        }
    }

    public func createDirectories() throws {
        let fileManager = FileManager.default
        for directory in [
            root,
            database.deletingLastPathComponent(),
            repositories,
            cache,
            cacheMetadata,
            downloadedObjects,
            restoreStaging,
            spool,
            spoolPending,
            spoolJournal,
            logs,
            recovery,
            legacy,
            legacyKopia,
            lifecycleDir,
        ] {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        excludeFromSystemBackup()
    }
}
