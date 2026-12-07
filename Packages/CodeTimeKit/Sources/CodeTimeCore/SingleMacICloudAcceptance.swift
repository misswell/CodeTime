import Foundation
import Darwin
import SystemConfiguration
import SharedModels
import BackupEngine
import CloudMirrorStore
import CodeTimeSecurity
import Persistence

/// Runtime evidence from the candidate's signed process. All writes are scoped
/// to synthetic fixtures in a unique iCloud folder and a temporary workspace.
public enum SingleMacICloudAcceptance {
    public static func run(arguments: [String]) async throws {
        guard arguments.count == 2 else { throw Failure("expected phase and temporary workspace") }
        let phase = arguments[0]
        let workspace = URL(fileURLWithPath: arguments[1], isDirectory: true)
        let fm = FileManager.default
        let stateURL = workspace.appendingPathComponent("run.json")
        let state: Run
        if phase == "backup" {
            try fm.createDirectory(at: workspace, withIntermediateDirectories: false)
            state = Run()
            try JSONEncoder().encode(state).write(to: stateURL, options: .atomic)
        } else {
            state = try JSONDecoder().decode(Run.self, from: Data(contentsOf: stateURL))
        }
        guard let documents = await CloudLocation.iCloudDocuments() else {
            throw Failure("signed iCloud container unavailable")
        }
        let context = try Context(workspace: workspace, documents: documents, run: state)
        switch phase {
        case "backup": try await context.backup()
        case "crash": try await context.crashDuringUpload()
        case "verify": try await context.verifyAfterRestart()
        case "cleanup":
            if fm.fileExists(atPath: context.cloud.path) {
                try await ICloudCoordinatedFileAccess().remove(context.cloud)
            }
            try? fm.removeItem(at: workspace)
        default: throw Failure("unknown acceptance phase")
        }
    }

    private struct Run: Codable {
        var id = UUID()
        var project = UUID()
        var device = UUID()
        var backupPID = getpid()
    }

    private struct Failure: LocalizedError {
        var message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    private struct Context {
        let workspace: URL
        let cloud: URL
        let root: URL
        let source: URL
        let run: Run
        let database: SQLiteStore
        let tracker: UbiquitousUploadTracker
        let candidate: String
        let commit: String
        let key: Data
        let config: UploadQueueConfiguration
        let cache: DiskChunkCache
        let snapshot = "release-acceptance"
        let fixturePaths = [".hidden", "a.txt", "nested/tool"]
        let mode = 0o751
        let mtime = Date(timeIntervalSince1970: 1_700_000_000)

        init(workspace: URL, documents: URL, run: Run) throws {
            self.workspace = workspace
            self.run = run
            cloud = documents.appendingPathComponent("CodeTimeAcceptance-\(run.id.uuidString)", isDirectory: true)
            root = cloud.appendingPathComponent(CloudFormatV3.folderName, isDirectory: true)
            source = workspace.appendingPathComponent("fixture", isDirectory: true)
            let db = try SQLiteStore(path: workspace.appendingPathComponent("acceptance.sqlite").path)
            database = db
            tracker = UbiquitousUploadTracker(containerURL: documents)
            let env = ProcessInfo.processInfo.environment
            guard let candidate = env["CODETIME_ACCEPTANCE_CANDIDATE_SHA"], candidate.count == 64,
                  let commit = env["CODETIME_ACCEPTANCE_COMMIT"], commit.count == 40 else {
                throw Failure("candidate SHA-256 and source commit are required")
            }
            self.candidate = candidate
            self.commit = commit
            // No user data or production key enters this disposable repository.
            key = Data(run.id.uuidString.utf8)
            config = UploadQueueConfiguration(
                spoolRoot: workspace.appendingPathComponent("spool/pending"),
                softLimitBytes: 16 * 1024 * 1024, uploadConcurrency: 1, retryBaseDelay: 0
            )
            cache = DiskChunkCache(root: workspace.appendingPathComponent("cache"), index: db, budget: .init(bytes: 1024 * 1024))
        }

        func store(access: any CloudFileAccess = ICloudCoordinatedFileAccess()) -> CloudObjectStoreV3 {
            CloudObjectStoreV3(
                root: root, deviceID: run.device.uuidString, masterKey: key,
                access: access, tracker: tracker, uploadTimeout: 90, localDurableIsUploaded: false
            )
        }

        func queue(_ store: CloudObjectStoreV3) -> UploadQueue {
            .verifyingV3(store: store, index: database, configuration: config, masterKey: key)
        }

        func publish(using queue: UploadQueue) async throws -> BackupRunReport {
            try await CloudFirstBackupEngine(masterKey: key, deviceID: run.device.uuidString, index: database, sink: queue)
                .run(projectID: run.project, root: source, matcher: ExclusionMatcher(rules: []), snapshotID: snapshot)
        }

        func backup() async throws {
            let fm = FileManager.default
            let folder = source.appendingPathComponent("nested")
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try fm.createDirectory(at: folder.appendingPathComponent("empty"), withIntermediateDirectories: false)
            try Data("hidden file\n".utf8).write(to: source.appendingPathComponent(".hidden"))
            try Data("CodeTime acceptance\n".utf8).write(to: source.appendingPathComponent("a.txt"))
            let tool = folder.appendingPathComponent("tool")
            var bytes = Data(count: 2 * 1024 * 1024)
            bytes.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
                if let address = buffer.baseAddress { arc4random_buf(address, buffer.count) }
            }
            try bytes.write(to: tool)
            try fm.setAttributes([.posixPermissions: mode, .modificationDate: mtime], ofItemAtPath: tool.path)
            let link = source.appendingPathComponent("link")
            try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "a.txt")

            let good = store()
            try await good.prepare(deviceName: "Single Mac acceptance")
            let interrupted = queue(store(access: TestAccess(fault: .writesInterrupted)))
            do {
                _ = try await publish(using: interrupted)
                throw Failure("interrupted backup published")
            } catch let error as Failure {
                throw error
            } catch {
                let tasks = try await database.pendingUploads(state: nil, limit: 100)
                let marker = try await good.readCommit(projectID: run.project, snapshotID: snapshot)
                guard marker == nil, !tasks.isEmpty,
                      tasks.allSatisfy({ fm.fileExists(atPath: $0.localPath) }) else { throw error }
            }
            let pending = await interrupted.status()
            let liveQueue = queue(good)
            let retry = await liveQueue.resumePending()
            guard retry.failed == 0, retry.uploaded > 0 else { throw Failure("upload retry failed: \(retry.errors)") }

            let backup = try await publish(using: liveQueue)
            guard backup.committed, let hash = backup.manifestPayloadHash else { throw Failure("commit missing") }
            let commitURL = good.layout.commitURL(projectID: run.project, snapshotID: snapshot)
            try await tracker.waitForUpload(commitURL, timeout: 90)
            let pendingCount = try await database.pendingUploads(state: nil, limit: 1).count
            guard pendingCount == 0 else { throw Failure("pending uploads remain") }
            let actual: [String: Any] = ["snapshot_id": snapshot, "provider_uploaded": true, "manifest_sha256": hash]
            try emit("backup_created", ["commit_published": true], actual)
            try emit("upload_confirmed", ["upload_confirmed": true, "pending_tasks": pendingCount], actual)
            try emit("upload_interruption", ["snapshot_not_published": true, "spool_preserved": true, "retry_completed": true],
                     ["pending_before_retry": pending.pendingTasks, "preserved_bytes": pending.spoolFileBytes, "retried_uploads": retry.uploaded])

            let reader = CloudRestoreEngine(masterKey: key, source: good, options: .init(cache: cache))
            _ = try await reader.readFileData(projectID: run.project, snapshotID: snapshot, path: "a.txt", maxBytes: 1024)
            guard try await cache.totalBytes() > 0 else { throw Failure("download cache was not populated") }
        }

        func crashDuringUpload() async throws {
            let payload = try ObjectEncoder(masterKey: key).encode(chunk: Data("crash/\(run.id)".utf8))
            let crash = queue(store(access: TestAccess(fault: .killAfterUpload(tracker))))
            _ = try await crash.ensureObjectReady(payload.objectID, payload: payload.payload, storedSize: payload.storedSize)
            throw Failure("upload crash injection was not reached")
        }

        func verifyAfterRestart() async throws {
            let live = store()
            let liveQueue = queue(live)
            let pending = try await database.pendingUploads(state: .uploading, limit: 10)
            let recovered = await liveQueue.resumePending()
            guard pending.count == 1, recovered.alreadyPresent == 1,
                  recovered.uploaded == 0, recovered.failed == 0 else { throw Failure("upload journal did not reconcile") }
            try emit("upload_crash_recovery", ["journal_recovered": true, "no_duplicate_upload": true],
                     ["previous_uploading": pending.count, "already_present": recovered.alreadyPresent, "new_uploads": recovered.uploaded])

            let reader = CloudRestoreEngine(masterKey: key, source: live, options: .init(cache: cache, sourceRoots: [source]))
            let manifest = try await reader.loadManifest(projectID: run.project, snapshotID: snapshot)
            guard getpid() != run.backupPID else { throw Failure("backup and restart used the same process") }
            try emit("app_restart", ["snapshot_readable_after_restart": true],
                     ["backup_pid": Int(run.backupPID), "restarted_pid": Int(getpid()), "root_node": manifest.rootNodeID])

            let cached = try await cache.totalBytes()
            _ = try await cache.removeAllUnpinned()
            let remaining = try await cache.totalBytes()
            guard cached > 0, remaining == 0 else { throw Failure("download cache did not clear") }
            try emit("cache_cleared", ["cache_bytes": remaining], ["before_bytes": cached])

            let files = try await database.fileNodes(projectID: run.project)
            guard let smallPack = files.first(where: { $0.path == "a.txt" })?.chunks.first?.packID,
                  let object = files.first(where: { $0.path == "nested/tool" })?.chunks
                    .first(where: { $0.packID == nil })?.objectID else {
                throw Failure("fixture did not produce a pack and a standalone object")
            }
            let packURL = live.layout.packURL(smallPack)
            func providerStatus() throws -> URLUbiquitousItemDownloadingStatus? {
                let fresh = URL(fileURLWithPath: packURL.path)
                let values = try fresh.resourceValues(forKeys: [
                    .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemDownloadingErrorKey,
                ])
                guard values.isUbiquitousItem == true else { throw Failure("acceptance pack is not an iCloud item") }
                if let error = values.ubiquitousItemDownloadingError { throw error }
                return values.ubiquitousItemDownloadingStatus
            }
            func expectStatus(_ expected: URLUbiquitousItemDownloadingStatus) async throws {
                for _ in 0..<30 {
                    if try providerStatus() == expected { return }
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                }
                throw Failure("iCloud pack did not reach status \(expected.rawValue)")
            }
            try await UbiquitousFiles.ensureDownloaded(packURL)
            try await expectStatus(.current)
            try await tracker.waitForUpload(packURL, timeout: 30)
            let eviction = await ICloudEvictionManager().evictLocalCopies(of: [packURL])
            guard eviction.failed.isEmpty, eviction.skippedNotUploaded.isEmpty else {
                throw Failure("Provider rejected the local copy eviction")
            }
            try await expectStatus(.notDownloaded)
            let candidates = try await CloudRecoveryV3.scan(root: root, masterKey: key, access: ICloudCoordinatedFileAccess(), verifyData: true)
            for candidate in candidates {
                print("ICLOUD_ACCEPTANCE_DIAG recovery_candidate id=\(candidate.id) verification=\(candidate.verification) restorable=\(candidate.restorable) detail=\(candidate.detail)")
            }
            guard candidates.first?.restorable == true else {
                throw Failure("iCloud discovery did not finish downloading and verifying the pack")
            }
            try await expectStatus(.current)
            try emit("redownload_from_icloud", ["redownloaded": true],
                     ["before_eviction": "current", "before": "notDownloaded", "after": "current", "pack_id": smallPack])

            let destination = workspace.appendingPathComponent("restored", isDirectory: true)
            let restoreObject = files.first(where: { $0.path == "nested/tool" })?.chunks.first
            guard let restoreObject else { throw Failure("fixture has no restore chunk") }
            let flaky = store(access: TestAccess(fault: .readDenied(restoreObject.packID ?? restoreObject.objectID)))
            let interrupted = CloudRestoreEngine(masterKey: key, source: flaky, options: .init(sourceRoots: [source]))
            do {
                _ = try await interrupted.restore(projectID: run.project, snapshotID: snapshot, target: .project, destination: destination)
                throw Failure("interrupted restore reached destination")
            } catch let error as Failure {
                throw error
            } catch {
                guard !FileManager.default.fileExists(atPath: destination.path), String(describing: error).contains("acceptance read interrupted") else { throw error }
            }
            let report = try await reader.restore(projectID: run.project, snapshotID: snapshot, target: .project, destination: destination)
            guard report.commited, report.filesSkippedExisting > 0,
                  report.filesRestored + report.filesSkippedExisting == fixturePaths.count else {
                throw Failure("restore did not resume a verified file")
            }
            try emit("restore_interruption", ["partial_rejected": true, "resume_completed": true],
                     ["staged_files_reused": report.filesSkippedExisting])
            try verifyRestoredFixture(at: destination, report: report)

            _ = try await cache.enforceBudget()
            let cacheBytes = try await cache.totalBytes()
            let budget = await cache.currentBudget()
            let spool = await liveQueue.status()
            guard spool.spoolFileBytes <= config.softLimitBytes, cacheBytes <= budget,
                  spool.lockFileCount <= config.lockStripeCount else { throw Failure("space budget exceeded") }
            try emit("space_management", ["spool_within_budget": true, "cache_within_budget": true, "locks_bounded": true],
                     ["spool_bytes": spool.spoolFileBytes, "spool_limit": config.softLimitBytes,
                      "cache_bytes": cacheBytes, "cache_limit": budget,
                      "lock_files": spool.lockFileCount, "lock_limit": config.lockStripeCount])
            try await checkGC(store: live, rootNode: manifest.rootNodeID, packID: smallPack, objectID: object)
        }

        func verifyRestoredFixture(at destination: URL, report: CloudRestoreReport) throws {
            let restored = report.filesRestored + report.filesSkippedExisting
            let expected = fixturePaths.count
            try emit("restore_to_new_directory", ["restored_files": restored, "expected_files": expected],
                     ["restored_bytes": report.bytesWritten, "restored_symlinks": report.symlinksRestored])

            func hashes(_ folder: URL) throws -> [String: String] {
                try Dictionary(uniqueKeysWithValues: fixturePaths.map { path in
                    (path, try Hashing.sha256Hex(fileURL: folder.appendingPathComponent(path)))
                })
            }
            let original = try hashes(source)
            let copy = try hashes(destination)
            guard original == copy else { throw Failure("restored SHA-256 mismatch") }
            try emit("sha256_all_files", ["sha256_all": true, "checked_files": copy.count, "expected_files": expected],
                     ["source_sha256": original, "restored_sha256": copy])

            let tool = destination.appendingPathComponent("nested/tool")
            let attrs = try FileManager.default.attributesOfItem(atPath: tool.path)
            let link = try FileManager.default.destinationOfSymbolicLink(atPath: destination.appendingPathComponent("link").path)
            let empty = destination.appendingPathComponent("nested/empty", isDirectory: true)
            guard report.metadataIncompleteCount == 0,
                  (attrs[.posixPermissions] as? NSNumber)?.intValue == mode,
                  let actualDate = attrs[.modificationDate] as? Date,
                  abs(actualDate.timeIntervalSince(mtime)) < 1, link == "a.txt",
                  try FileManager.default.contentsOfDirectory(atPath: empty.path).isEmpty else {
                throw Failure("restored metadata mismatch")
            }
            try emit("metadata_and_symlinks", ["modes": true, "mtimes": true, "symlinks": true],
                     ["mode": mode, "mtime": actualDate.timeIntervalSince1970, "link_target": link,
                      "empty_directory": true, "hidden_file": copy[".hidden"] != nil])
        }

        func checkGC(store live: CloudObjectStoreV3, rootNode: String, packID: String, objectID: String) async throws {
            let locks = OperationLeaseManager(path: workspace.appendingPathComponent("operation.lock").path)
            let restore = try locks.acquire(.shared)
            do {
                _ = try locks.acquire(.exclusive)
                throw Failure("active restore did not block destructive maintenance")
            } catch CodeTimeError.repositoryBusy {
                restore.release()
            }
            let gcLease = try locks.acquire(.exclusive)
            defer { gcLease.release() }
            let policy = [run.project: RetentionPolicy(keepLatest: 2, keepDaily: 0, keepWeekly: 0, keepMonthly: 0)]
            func collector(_ store: CloudObjectStoreV3) -> CloudGarbageCollector {
                CloudGarbageCollector(store: store, masterKey: key, deviceID: run.device.uuidString, index: database)
            }
            let fault = TestAccess(fault: .readDenied(rootNode))
            do {
                _ = try await collector(store(access: fault)).createTombstones(policies: policy)
                throw Failure("GC planned against an incomplete tree")
            } catch let error as Failure {
                throw error
            } catch {
                // The node read fault must have been the reason for aborting.
                guard String(describing: error).contains("acceptance read interrupted") else { throw error }
            }
            let created = try await collector(live).createTombstones(policies: policy)
            let later = Date().addingTimeInterval(31 * 86_400)
            let firstSweep = try await collector(live).sweep(policies: policy, now: later)
            let acknowledgements = try await collector(live).acknowledgePendingEpochs(now: later)
            let secondSweep = try await collector(live).sweep(policies: policy, now: later)
            let retry = try await collector(live).sweep(policies: policy, now: later)
            let epochs = try await live.epochsStrict()
            let epoch = epochs.first(where: { $0.id == created.epochID })
            let objectPresent = try await live.hasObject(objectID)
            let packPresent = try await live.hasPack(packID)
            print("ICLOUD_ACCEPTANCE_DIAG gc epoch=\(created.epochID) state=\(epoch?.state.rawValue ?? "missing") later=\(later.timeIntervalSince1970) createdAt=\(epoch?.createdAt.timeIntervalSince1970 ?? -1) graceUntil=\(epoch?.graceUntil.timeIntervalSince1970 ?? -1) retry_deleted_objects=\(retry.deletedObjects) retry_deleted_packs=\(retry.deletedPacks) object_present=\(objectPresent) pack_present=\(packPresent) created=\(created) first=\(firstSweep) ack=\(acknowledgements) second=\(secondSweep) retry=\(retry)")
            guard let epoch, epoch.state == .completed,
                  retry.deletedObjects == 0, retry.deletedPacks == 0,
                  objectPresent, packPresent else {
                throw Failure("GC completion, idempotency or retained references could not be verified")
            }
            try emit("gc_safe_single_device", [
                "active_restore_blocks_delete": true, "referenced_objects_protected": true,
                "pack_protected": true, "incomplete_reference_aborts": true, "resume_idempotent": true
            ], ["epoch": epoch.id, "retained_object": objectID, "retained_pack": packID])
        }

        func emit(_ scenario: String, _ assertions: [String: Any], _ measurements: [String: Any]) throws {
            let info = Bundle.main.infoDictionary ?? [:]
            let entry: [String: Any] = [
                "scenario": scenario, "result": "passed", "evidence_kind": "real",
                "producer": "codetime-signed-app-icloud-v1", "host": SingleMacICloudAcceptance.stableHostName,
                "device_id": run.device.uuidString, "run_id": run.id.uuidString,
                "app_version": info["CFBundleShortVersionString"] as? String ?? "",
                "app_build": info["CFBundleVersion"] as? String ?? "",
                "candidate_sha256": candidate, "commit": commit,
                "observed_at": ISO8601DateFormatter().string(from: Date()),
                "assertions": assertions, "measurements": measurements,
            ]
            let data = try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys])
            print("CODETIME_SINGLE_MAC_EVIDENCE \(String(decoding: data, as: UTF8.self))")
            fflush(stdout)
        }
    }

    /// A stable machine identity for the evidence chain.
    ///
    /// A single acceptance run spans several processes. Any host name that can
    /// change between them splits one Mac's evidence into two identities, which
    /// the evidence checker correctly rejects. Two sources are NOT safe:
    /// `ProcessInfo.hostName` resolves through DNS (it degrades to the bare name
    /// when resolution fails), and `Host.current().name` intermittently returns
    /// empty inside the App Sandbox — which then fell through to that same
    /// DNS-derived name. SystemConfiguration reads the name stored on the
    /// machine, with no DNS lookup and no sandbox issue.
    static var stableHostName: String {
        if let local = SCDynamicStoreCopyLocalHostName(nil) as String? {
            let trimmed = local.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        let hostLocal = Host.current().name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !hostLocal.isEmpty { return hostLocal }
        let fallback = ProcessInfo.processInfo.hostName
        return fallback.isEmpty ? "unknown-host" : fallback
    }

    private struct TestAccess: CloudFileAccess {
        enum Fault: Sendable {
            case writesInterrupted
            case killAfterUpload(UbiquitousUploadTracker)
            case readDenied(String)
        }

        let fault: Fault
        private let live = ICloudCoordinatedFileAccess()

        func read(_ url: URL) async throws -> Data {
            if case .readDenied(let item) = fault, url.lastPathComponent == item {
                throw CloudStoreError.coordinationFailed("acceptance read interrupted")
            }
            return try await live.read(url)
        }

        func writeAtomically(_ data: Data, to url: URL) async throws {
            let isPayload = url.pathComponents.contains("objects") || url.deletingLastPathComponent().lastPathComponent == "packs"
            if case .writesInterrupted = fault, isPayload { throw URLError(.networkConnectionLost) }
            try await live.writeAtomically(data, to: url)
            if case .killAfterUpload(let tracker) = fault, isPayload {
                try await tracker.waitForUpload(url, timeout: 90)
                kill(getpid(), SIGKILL)
            }
        }

        func move(_ source: URL, to destination: URL) async throws { try await live.move(source, to: destination) }
        func copy(_ source: URL, to destination: URL) async throws { try await live.copy(source, to: destination) }
        func remove(_ url: URL) async throws { try await live.remove(url) }
        func list(_ url: URL, keys: [URLResourceKey]) async throws -> [URL] { try await live.list(url, keys: keys) }
        func ensureDirectory(_ url: URL) async throws { try await live.ensureDirectory(url) }
        func download(_ url: URL, timeout: TimeInterval) async throws { try await live.download(url, timeout: timeout) }
        func hash(_ url: URL) async throws -> String { try await live.hash(url) }
    }
}
