import Darwin
import Foundation
import SharedModels

/// iCloud local-copy eviction.
///
/// `FileManager.evictUbiquitousItem` only drops the local copy — the file stays in
/// iCloud. Two safety rules:
/// 1. Never evict something that is not confirmed uploaded. An evicted file that
///    only existed locally is gone.
/// 2. Never report a failed eviction as success. macOS may refuse temporarily; the
///    UI must then say "云端已备份，本地空间等待释放" and retry later.
public protocol UbiquitousItemProbing: Sendable {
    func isUploaded(_ url: URL) async -> Bool
    func evict(_ url: URL) async throws
    func isUbiquitous(_ url: URL) async -> Bool
    func downloadState(_ url: URL) async -> CloudItemState
}

public struct FileManagerUbiquitousProbe: UbiquitousItemProbing {
    public init() {}

    public func isUbiquitous(_ url: URL) async -> Bool {
        (try? await CloudProviderIO.run(
            lane: .providerMetadata,
            timeout: CloudProviderIO.defaultMetadataTimeout
        ) {
            (try? url.resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem ?? false
        }) ?? false
    }

    public func isUploaded(_ url: URL) async -> Bool {
        (try? await CloudProviderIO.run(
            lane: .providerMetadata,
            timeout: CloudProviderIO.defaultMetadataTimeout
        ) {
            let values = try? url.resourceValues(forKeys: [
                .ubiquitousItemIsUploadedKey,
                .ubiquitousItemIsUploadingKey,
                .ubiquitousItemUploadingErrorKey,
            ])
            return values?.ubiquitousItemIsUploaded == true
                && values?.ubiquitousItemIsUploading != true
                && values?.ubiquitousItemUploadingError == nil
        }) ?? false
    }

    public func downloadState(_ url: URL) async -> CloudItemState {
        do {
            return try await CloudProviderIO.run(
                lane: .providerMetadata,
                timeout: CloudProviderIO.defaultMetadataTimeout
            ) {
                UbiquitousFiles.state(of: url)
            }
        } catch {
            return .unavailable(error.localizedDescription)
        }
    }

    public func evict(_ url: URL) async throws {
        // Eviction is housekeeping and can block for a long time inside
        // FileProvider. Keep it off the metadata and file-coordination queues;
        // if an earlier eviction is still stuck, leave the local copy in place
        // rather than stacking more blocking XPC calls behind it.
        _ = try await CloudProviderIO.runEvictionIfAvailable(
            timeout: CloudProviderIO.defaultEvictionTimeout
        ) {
            try FileManager.default.evictUbiquitousItem(at: url)
        }
    }
}

public struct EvictionOutcome: Sendable, Equatable {
    public var evicted: Int
    public var alreadyReleased: Int
    public var awaitingRelease: [URL]
    public var skippedNotUploaded: [URL]
    public var failed: [URL]
    public var failureCodes: [String] = []

    public init(evicted: Int = 0, skippedNotUploaded: [URL] = [], failed: [URL] = [],
                alreadyReleased: Int = 0, awaitingRelease: [URL] = []) {
        self.evicted = evicted
        self.alreadyReleased = alreadyReleased
        self.awaitingRelease = awaitingRelease
        self.skippedNotUploaded = skippedNotUploaded
        self.failed = failed
    }

    /// True only when everything we intended to release was released.
    public var isComplete: Bool { failed.isEmpty && skippedNotUploaded.isEmpty && awaitingRelease.isEmpty }
}

public struct ICloudEvictionManager: Sendable {
    private let probe: UbiquitousItemProbing
    private let receipts: (index: any RemoteReuseVerificationIndex, keyHash: String)?

    public init(probe: UbiquitousItemProbing = FileManagerUbiquitousProbe()) {
        self.probe = probe
        self.receipts = nil
    }

    public init(reuseIndex: any RemoteReuseVerificationIndex, masterKey: Data) {
        self.probe = FileManagerUbiquitousProbe()
        self.receipts = (reuseIndex, CanonicalHashing.sha256Hex(masterKey))
    }

    // FileProvider changes the APFS generation when it removes local bytes.
    // Bridge only our own confirmed transition. An arbitrary generation change
    // on a later lookup still forces a fresh authenticated read.
    struct Revision: Sendable {
        let identity: String
        let generation: String
        let size: Int
        let modified: Date

        static func observe(_ url: URL, materialized: Bool) -> Self? {
            guard let v = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [
                .fileResourceIdentifierKey, .generationIdentifierKey, .fileSizeKey,
                .contentModificationDateKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey,
                .ubiquitousItemHasUnresolvedConflictsKey, .ubiquitousItemIsUploadedKey,
                .ubiquitousItemIsUploadingKey, .ubiquitousItemUploadingErrorKey
            ]), v.isUbiquitousItem == true, v.ubiquitousItemIsUploaded == true,
                v.ubiquitousItemIsUploading == false, v.ubiquitousItemUploadingError == nil,
                v.ubiquitousItemHasUnresolvedConflicts == false,
                v.ubiquitousItemDownloadingStatus == (materialized ? .current : .notDownloaded),
                let identity = CloudObjectStoreV3.revisionToken(v.fileResourceIdentifier),
                let generation = CloudObjectStoreV3.revisionToken(v.generationIdentifier),
                let size = v.fileSize, let modified = v.contentModificationDate else { return nil }
            return Self(identity: identity, generation: generation, size: size, modified: modified)
        }

        func key(_ url: URL, keyHash: String) -> String {
            CloudObjectStoreV3.receiptKey(url, revision: identity + "|" + generation, keyHash: keyHash)
        }

        func carryVerification(to after: Self, url: URL, keyHash: String,
                               index: any RemoteReuseVerificationIndex) async throws {
            guard identity == after.identity, size == after.size, modified == after.modified,
                  generation != after.generation,
                  let date = try await index.lastReuseVerification(key(url, keyHash: keyHash)) else { return }
            try await index.recordReuseVerification(after.key(url, keyHash: keyHash), at: date)
        }
    }

    /// Evicts the local copies of the given urls, but only after the provider
    /// confirms each one is uploaded.
    public func evictLocalCopies(of urls: [URL]) async -> EvictionOutcome {
        await evictLocalCopies(of: urls, retryImmediately: true)
    }

    func evictLocalCopies(of urls: [URL], retryImmediately: Bool) async -> EvictionOutcome {
        var outcome = EvictionOutcome()
        for url in urls {
            await release(url, into: &outcome, retryImmediately: retryImmediately)
        }
        return outcome
    }

    private func release(_ url: URL, into outcome: inout EvictionOutcome, retryImmediately: Bool) async {
        for attempt in 0...1 {
            // Never reuse cached upload metadata after a provider error.
            let fresh = URL(fileURLWithPath: url.path)
            guard await probe.isUbiquitous(fresh), await probe.isUploaded(fresh) else {
                outcome.skippedNotUploaded.append(url)
                return
            }
            if await probe.downloadState(fresh) == .notDownloaded {
                outcome.alreadyReleased += 1
                return
            }
            do {
                let before: Revision?
                if receipts == nil {
                    before = nil
                } else {
                    before = try? await CloudProviderIO.run(
                        lane: .providerMetadata,
                        timeout: CloudProviderIO.defaultMetadataTimeout
                    ) {
                        Revision.observe(url, materialized: true)
                    }
                }
                try await probe.evict(fresh)
                if await probe.downloadState(URL(fileURLWithPath: url.path)) == .notDownloaded {
                    outcome.evicted += 1
                    let after: Revision?
                    if before != nil, receipts != nil {
                        after = try? await CloudProviderIO.run(
                            lane: .providerMetadata,
                            timeout: CloudProviderIO.defaultMetadataTimeout
                        ) {
                            Revision.observe(url, materialized: false)
                        }
                    } else {
                        after = nil
                    }
                    if let before, let receipts, let after {
                        try? await before.carryVerification(
                            to: after, url: url, keyHash: receipts.keyHash, index: receipts.index
                        )
                    }
                } else {
                    outcome.awaitingRelease.append(url)
                }
                return
            } catch {
                // The provider may already have released the copy, or still be
                // finishing the upload. Re-probe once before reporting failure.
                if retryImmediately && attempt == 0 && !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    if !Task.isCancelled { continue }
                }
                let failure = error as NSError
                outcome.failed.append(url)
                outcome.failureCodes.append("\(failure.domain)/\(failure.code)")
                return
            }
        }
    }

    /// Releases the local copies of everything under `root` that the provider
    /// already accepted. This is the bulk form of `evictLocalCopies`, used when
    /// the system kept data the backup no longer needs locally.
    public func releaseUploadedCopies(
        in root: URL,
        minimumBytes: Int = 1_048_576,
        leaseManager: LocalCopyLeaseManager? = nil
    ) async -> LocalCopyReleaseReport {
        var report = LocalCopyReleaseReport()
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            report.failed = 1
            return report
        }
        var candidates: [UploadedCopyCandidate] = []
        for case let url as URL in enumerator {
            var metadata = stat()
            let status = url.withUnsafeFileSystemRepresentation { path in
                path.map { lstat($0, &metadata) } ?? -1
            }
            guard status == 0,
                  metadata.st_mode & S_IFMT == S_IFREG,
                  metadata.st_flags & UInt32(SF_DATALESS) == 0,
                  metadata.st_size >= minimumBytes else { continue }
            // The enumerator can yield /private/var/... while the callers and the
            // provider report /var/...; both sides use the standardized form.
            candidates.append(UploadedCopyCandidate(
                url: URL(fileURLWithPath: url.path).standardizedFileURL,
                size: Int(metadata.st_size)
            ))
        }
        report.scanned = candidates.count
        for candidate in candidates {
            if let leaseManager {
                guard await leaseManager.beginEviction(candidate.url) else {
                    report.skippedInUse += 1
                    continue
                }
            }
            let outcome = await evictLocalCopies(of: [candidate.url])
            if let leaseManager {
                await leaseManager.endEviction(candidate.url)
            }
            report.skippedNotUploaded += outcome.skippedNotUploaded.count
            report.alreadyReleased += outcome.alreadyReleased
            report.released += outcome.evicted
            report.releasedBytes += Int64(outcome.evicted * candidate.size)
            report.awaitingRelease += outcome.awaitingRelease.count
            report.failed += outcome.failed.count
        }
        return report
    }
}

private struct UploadedCopyCandidate: Sendable {
    let url: URL
    let size: Int
}
