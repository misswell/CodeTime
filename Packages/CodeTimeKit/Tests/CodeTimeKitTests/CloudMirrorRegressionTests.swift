import XCTest
import Foundation
import os
@testable import SharedModels
@testable import CloudMirrorStore

/// Permanent regressions CT-001 … CT-012 from the reliability task book.
/// Each test fails loudly if the corresponding safety invariant is weakened.
final class CloudMirrorRegressionTests: XCTestCase {
    private func makeCloud(_ name: String) throws -> RegressionCloud {
        try RegressionCloud(name: name)
    }

    // CT-001: 一个无法读取的清单必须中止整个 GC，不能按“可见清单”继续删除。
    func testCT001_UnreadableManifestAbortsCleanup() async throws {
        let cloud = try makeCloud("ct001")
        defer { cloud.cleanup() }
        let device = UUID()
        let store = cloud.store(deviceID: device, sweepGrace: 0)

        try cloud.workspace.writeFile("a.txt", "v1")
        _ = try await cloud.publish(store, deviceID: device, createdAt: Date().addingTimeInterval(-300))
        try cloud.workspace.writeFile("a.txt", "v2")
        _ = try await cloud.publish(store, deviceID: device, createdAt: Date().addingTimeInterval(-200))
        try cloud.workspace.writeFile("a.txt", "v3")
        _ = try await cloud.publish(store, deviceID: device, createdAt: Date().addingTimeInterval(-100))

        let corrupt = cloud.workspace.commitsDirectory(deviceID: device, repositoryID: cloud.repositoryID)
            .appendingPathComponent("\(UUID().uuidString).ctm")
        try Data("this-is-not-a-sealed-manifest".utf8).write(to: corrupt)

        let objectsBefore = try cloud.workspace.objectFiles(deviceID: device, repositoryID: cloud.repositoryID)
            .map(\.lastPathComponent)
        let report = try await store.cleanup(
            repositoryId: cloud.repositoryID,
            gracePeriod: 0,
            minimumGenerations: 1
        )

        XCTAssertNotNil(report.skippedReason, "存在不可读清单时清理必须暂停")
        XCTAssertEqual(report.deletedObjects, 0)
        XCTAssertEqual(
            try cloud.workspace.objectFiles(deviceID: device, repositoryID: cloud.repositoryID).map(\.lastPathComponent),
            objectsBefore,
            "中止的清理不得删除任何对象"
        )
        XCTAssertEqual(
            try cloud.workspace.commitFiles(deviceID: device, repositoryID: cloud.repositoryID).count,
            4,
            "所有原清单都必须保留"
        )
    }

    // CT-002: GC 在 tombstone 与 sweep 之间被终止后，下一次运行必须能继续并完成。
    func testCT002_InterruptedGarbageCollectionResumes() async throws {
        let cloud = try makeCloud("ct002")
        defer { cloud.cleanup() }
        let device = UUID()
        let journals = MemoryJournalStore()
        let first = cloud.store(deviceID: device, journalStore: journals, sweepGrace: 3_600)

        try cloud.workspace.writeFile("a.txt", "v1")
        let g1 = try await cloud.publish(first, deviceID: device, createdAt: Date().addingTimeInterval(-300))
        try cloud.workspace.writeFile("a.txt", "v2")
        _ = try await cloud.publish(first, deviceID: device, createdAt: Date().addingTimeInterval(-200))
        try cloud.workspace.writeFile("a.txt", "v3")
        _ = try await cloud.publish(first, deviceID: device, createdAt: Date().addingTimeInterval(-100))

        let v1Object = cloud.workspace.objectURL(
            deviceID: device,
            repositoryID: cloud.repositoryID,
            hash: sha256Hex("v1")
        )
        let v2Object = cloud.workspace.objectURL(
            deviceID: device,
            repositoryID: cloud.repositoryID,
            hash: sha256Hex("v2")
        )
        let v3Object = cloud.workspace.objectURL(
            deviceID: device,
            repositoryID: cloud.repositoryID,
            hash: sha256Hex("v3")
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: v1Object.path))

        let paused = try await first.cleanup(
            repositoryId: cloud.repositoryID,
            gracePeriod: 0,
            minimumGenerations: 1
        )
        XCTAssertNotNil(paused.skippedReason)
        XCTAssertEqual(journals.latest(repositoryID: cloud.repositoryID)?.phase, .gracePeriod)
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: cloud.workspace.commitURL(
                    deviceID: device,
                    repositoryID: cloud.repositoryID,
                    generationID: g1
                ).path
            ),
            "旧清单必须已进入 tombstone"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: v1Object.path), "宽限期内对象必须保留")

        // Simulated restart with an elapsed grace period.
        journals.fastForwardGraceDeadline = true
        let second = cloud.store(deviceID: device, journalStore: journals, sweepGrace: 0)
        let resumed = try await second.cleanup(
            repositoryId: cloud.repositoryID,
            gracePeriod: 0,
            minimumGenerations: 1
        )

        XCTAssertNil(resumed.skippedReason)
        XCTAssertGreaterThanOrEqual(resumed.deletedObjects, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: v1Object.path), "旧对象应在宽限后清扫")
        XCTAssertTrue(FileManager.default.fileExists(atPath: v2Object.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: v3Object.path))
        XCTAssertEqual(journals.latest(repositoryID: cloud.repositoryID)?.phase, .completed)
    }

    // CT-003: 清单删除必须等待同步与宽限期，不能与删除动作同时发生。
    func testCT003_ManifestDeletionWaitsForGrace() async throws {
        let cloud = try makeCloud("ct003")
        defer { cloud.cleanup() }
        let device = UUID()
        let journals = MemoryJournalStore()
        let store = cloud.store(deviceID: device, journalStore: journals, sweepGrace: 3_600)

        try cloud.workspace.writeFile("a.txt", "old")
        let oldGeneration = try await cloud.publish(store, deviceID: device, createdAt: Date().addingTimeInterval(-300))
        try cloud.workspace.writeFile("a.txt", "mid")
        _ = try await cloud.publish(store, deviceID: device, createdAt: Date().addingTimeInterval(-200))
        try cloud.workspace.writeFile("a.txt", "new")
        _ = try await cloud.publish(store, deviceID: device, createdAt: Date().addingTimeInterval(-100))

        let oldObject = cloud.workspace.objectURL(
            deviceID: device,
            repositoryID: cloud.repositoryID,
            hash: sha256Hex("old")
        )
        let report = try await store.cleanup(
            repositoryId: cloud.repositoryID,
            gracePeriod: 0,
            minimumGenerations: 1
        )

        XCTAssertTrue(report.skippedReason?.contains("宽限期") ?? false, "首次清理必须停在宽限期")
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: cloud.workspace.commitURL(
                    deviceID: device,
                    repositoryID: cloud.repositoryID,
                    generationID: oldGeneration
                ).path
            )
        )
        XCTAssertEqual(
            try cloud.workspace.tombstoneURLs(deviceID: device, repositoryID: cloud.repositoryID).count,
            1,
            "旧清单必须以 tombstone 形式保留删除意图"
        )
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: oldObject.path),
            "宽限期内对象不可删除，避免其他设备上传中被截断"
        )
    }

    // CT-004: 同大小、不同内容的对象必须在 SHA-256 校验中失败，而不是按大小通过。
    func testCT004_SameSizeDifferentContentFailsVerification() async throws {
        let cloud = try makeCloud("ct004")
        defer { cloud.cleanup() }
        let device = UUID()
        let store = cloud.store(deviceID: device)

        try cloud.workspace.writeFile("a.txt", "AAAA")
        let generation = try await cloud.publish(store, deviceID: device)

        let object = cloud.workspace.objectURL(
            deviceID: device,
            repositoryID: cloud.repositoryID,
            hash: sha256Hex("AAAA")
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: object.path))
        // Same byte count, different content.
        try Data("BBBB".utf8).write(to: object)

        let result = try await store.verifyGeneration(generation)
        XCTAssertEqual(result.outcome, .failed)
        XCTAssertTrue(result.details.contains("校验失败"))

        let entries = try await store.listGenerationEntries(repositoryId: cloud.repositoryID)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(
            entries.first?.readState,
            .valid,
            "清单本身仍可读；损坏的是对象，必须如实报告在对象校验里"
        )
    }

    // CT-005: 上传未确认时禁止产生 generation 提交点。
    func testCT005_UnconfirmedUploadProducesNoGeneration() async throws {
        let cloud = try makeCloud("ct005")
        defer { cloud.cleanup() }
        let device = UUID()
        let tracker = SwitchableUploadTracker(failEverything: true)
        let store = cloud.store(deviceID: device, tracker: tracker)

        try cloud.workspace.writeFile("a.txt", "offline")
        await assertThrowsAsync(try await cloud.publish(store, deviceID: device)) { error in
            guard let storeError = error as? CloudStoreError, case .uploadNotConfirmed = storeError else {
                return XCTFail("应报告上传未确认，实际：\(error)")
            }
        }

        XCTAssertTrue(
            try cloud.workspace.commitFiles(deviceID: device, repositoryID: cloud.repositoryID).isEmpty,
            "失败的发布不能留下清单"
        )
        let generations = try await store.listGenerations(repositoryId: cloud.repositoryID)
        XCTAssertTrue(generations.isEmpty)
    }

    // CT-006: iCloud 元数据读取失败必须 fail-closed，不能被当成“已上传”。
    func testCT006_MetadataFailureIsNotTreatedAsUploaded() async throws {
        let directory = try makeEnvironmentFile("local.txt", contents: "local")
        defer { try? FileManager.default.removeItem(at: directory) }
        let tracker = UbiquitousUploadTracker()

        await assertThrowsAsync(
            try await tracker.waitForUpload(directory.appendingPathComponent("local.txt"), timeout: 0.5)
        ) { error in
            guard let storeError = error as? CloudStoreError, case .notICloudItem = storeError else {
                return XCTFail("本地文件必须被明确拒绝，实际：\(error)")
            }
        }

        await assertThrowsAsync(
            try await tracker.waitForUpload(directory.appendingPathComponent("missing.txt"), timeout: 0.5)
        ) { error in
            guard let storeError = error as? CloudStoreError, case .metadataUnavailable = storeError else {
                return XCTFail("元数据读取失败必须显式报错，实际：\(error)")
            }
        }
    }

    // CT-321: 首次 Provider 状态读取的 4355 是短暂排队错误。必须在超时窗口内
    // 重试，并且只有连续确认 uploaded 后才能成功；持续错误仍然 fail-closed。
    func testCT321_TransientProviderErrorIsRetriedUntilUploaded() async throws {
        let transient = NSError(domain: NSCocoaErrorDomain, code: 4355, userInfo: [:])
        let observations = OSAllocatedUnfairLock(initialState: [
            UbiquitousUploadObservation.ubiquitous(isUploaded: false, uploadingError: transient),
            .ubiquitous(isUploaded: true, uploadingError: nil),
            .ubiquitous(isUploaded: true, uploadingError: nil),
        ])
        let tracker = UbiquitousUploadTracker()
        let url = URL(fileURLWithPath: "/tmp/codetime-provider-retry")

        try await tracker.waitForUpload(url, timeout: 2.0) {
            observations.withLock { $0.removeFirst() }
        }
        XCTAssertEqual(observations.withLock { $0.count }, 0)

        let persistent = OSAllocatedUnfairLock(
            initialState: UbiquitousUploadObservation.ubiquitous(
                isUploaded: false,
                uploadingError: transient
            )
        )
        await assertThrowsAsync(
            try await tracker.waitForUpload(url, timeout: 0.05) {
                persistent.withLock { $0 }
            }
        ) { error in
            guard let storeError = error as? CloudStoreError,
                  case .uploadIncomplete(let detail) = storeError else {
                return XCTFail("持续 4355 必须报告上传未完成，实际：\(error)")
            }
            XCTAssertTrue(detail.contains("NSCocoaErrorDomain 4355"))
            XCTAssertTrue(detail.contains("本地加密备份已安全保留"))
            XCTAssertFalse(detail.contains("codetime-provider-retry"))
        }
    }

    // CT-322: a stale URLResourceValues snapshot that reports 4355 may be
    // cross-checked with a same-file NSMetadataQuery observation. The fallback
    // must agree twice and returns unknown/contradictory data as failure.
    func testCT322_StaleProviderErrorRequiresStableMetadataQueryConfirmation() async throws {
        let transient = NSError(domain: NSCocoaErrorDomain, code: 4355, userInfo: [:])
        let primary = UbiquitousUploadObservation.ubiquitous(
            isUploaded: false,
            uploadingError: transient
        )
        let observations = OSAllocatedUnfairLock<[UbiquitousUploadObservation?]>(initialState: [
            nil,
            .ubiquitous(isUploaded: true, uploadingError: nil),
            .ubiquitous(isUploaded: true, uploadingError: nil),
        ])
        let tracker = UbiquitousUploadTracker()
        let url = URL(fileURLWithPath: "/tmp/codetime-metadata-query")

        try await tracker.waitForUpload(url, timeout: 2.0) {
            primary
        } metadataObserving: { _ in
            observations.withLock { $0.removeFirst() }
        }
        XCTAssertEqual(observations.withLock { $0.count }, 0)

        await assertThrowsAsync(
            try await tracker.waitForUpload(url, timeout: 0.05) {
                primary
            } metadataObserving: { _ in
                .ubiquitous(isUploaded: false, uploadingError: nil)
            }
        ) { error in
            guard let storeError = error as? CloudStoreError,
                  case .uploadIncomplete = storeError else {
                return XCTFail("矛盾的第二来源必须保持 fail-closed，实际：\(error)")
            }
        }
    }

    // CT-323: URLResourceValues for a long-lived URL can remain notDownloaded.
    // The polling loop must refresh the URL and accept the provider's current
    // state without weakening the initial fail-closed state handling.
    func testCT323_DownloadPollingUsesFreshURLAfterStaleNotDownloaded() async throws {
        let original = URL(fileURLWithPath: "/tmp/codetime-stale-download")
        let initial = UbiquitousDownloadObservation(
            isUbiquitousItem: true,
            status: .notDownloaded,
            error: nil
        )
        let staleReads = OSAllocatedUnfairLock(initialState: 0)
        let freshReads = OSAllocatedUnfairLock(initialState: 0)
        let downloadsStarted = OSAllocatedUnfairLock(initialState: 0)

        try await UbiquitousFiles.waitForConfirmedDownload(
            original,
            timeout: 1,
            initial: initial,
            refreshURL: { URL(fileURLWithPath: $0.path + "-fresh") },
            observe: { url in
                if url.path == original.path {
                    staleReads.withLock { $0 += 1 }
                    return initial
                }
                XCTAssertEqual(url.path, original.path + "-fresh")
                freshReads.withLock { $0 += 1 }
                return UbiquitousDownloadObservation(
                    isUbiquitousItem: true,
                    status: .current,
                    error: nil
                )
            },
            startDownload: { _ in downloadsStarted.withLock { $0 += 1 } },
            pause: {}
        )

        XCTAssertEqual(staleReads.withLock { $0 }, 0)
        XCTAssertEqual(freshReads.withLock { $0 }, 1)
        XCTAssertEqual(downloadsStarted.withLock { $0 }, 1)
    }

    // CT-324: GC records are canonical millisecond dates. Encoding as canonical
    // and decoding with Foundation's reference-date strategy turns the grace
    // deadline into a date thousands of years away and blocks every sweep.
    func testCT324_GCEpochCanonicalDatesRoundTripWithoutGracePeriodDrift() throws {
        let createdAt = Date(timeIntervalSince1970: 1_800_000_000)
        let graceUntil = createdAt.addingTimeInterval(30 * 24 * 3600)
        let epoch = GCEpoch(
            id: "epoch-canonical-date",
            initiatorDeviceID: "device-A",
            createdAt: createdAt,
            graceUntil: graceUntil,
            state: .gracePeriod,
            candidates: GCCandidateSet(objects: ["orphan"]),
            retainedSnapshots: [],
            planDigest: "digest",
            requiredDeviceIDs: ["device-A"]
        )

        let decoded = try JSONDecoder.canonical.decode(
            GCEpoch.self,
            from: JSONEncoder.canonical.encode(epoch)
        )

        XCTAssertEqual(decoded.createdAt.timeIntervalSince1970, createdAt.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(decoded.graceUntil.timeIntervalSince1970, graceUntil.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertLessThan(decoded.graceUntil, createdAt.addingTimeInterval(31 * 24 * 3600))
    }

    // CT-325: the metadata fallback must remain scoped to the exact filename;
    // otherwise a large account enumerates the entire UbiquitousDocuments scope.
    func testCT325_MetadataQueryPredicateIsFilenameScoped() {
        let url = URL(fileURLWithPath: "/tmp/iCloud-Documents/object-123")
        let predicate = UbiquitousMetadataQueryConfiguration.predicate(for: url)

        XCTAssertTrue(predicate.evaluate(with: [NSMetadataItemFSNameKey: "object-123"]))
        XCTAssertFalse(predicate.evaluate(with: [NSMetadataItemFSNameKey: "object-456"]))
        XCTAssertFalse(predicate.evaluate(with: [:]))
    }

    // CT-326: the metadata fallback is error-path-only. Normal uploaded primary
    // observations must not start a query or pay its provider index cost.
    func testCT326_UploadedPrimaryPathDoesNotStartMetadataFallback() async throws {
        let tracker = UbiquitousUploadTracker()
        let metadataCalls = OSAllocatedUnfairLock(initialState: 0)
        try await tracker.waitForUpload(
            URL(fileURLWithPath: "/tmp/codetime-query-not-needed"),
            timeout: 2
        ) {
            .ubiquitous(isUploaded: true, uploadingError: nil)
        } metadataObserving: { _ in
            metadataCalls.withLock { $0 += 1 }
            return .ubiquitous(isUploaded: true, uploadingError: nil)
        }

        XCTAssertEqual(metadataCalls.withLock { $0 }, 0)
    }

    // CT-007: 不可读取的 iCloud 文件不能被视为“不存在”，恢复必须报错。
    func testCT007_UnreadableCloudFileFailsClosed() async throws {
        let directory = try makeEnvironmentFile("placeholder", contents: "x")
        defer { try? FileManager.default.removeItem(at: directory) }
        let missing = directory.appendingPathComponent("not-downloaded.ctm")

        switch UbiquitousFiles.state(of: missing) {
        case .unavailable:
            break
        default:
            XCTFail("缺失文件的元数据读取必须落到 unavailable")
        }

        await assertThrowsAsync(
            try await UbiquitousFiles.ensureDownloaded(missing, timeout: 0.1)
        ) { error in
            guard let storeError = error as? CloudStoreError, case .metadataUnavailable = storeError else {
                return XCTFail("不可读文件必须显式报错，实际：\(error)")
            }
        }
    }

    // Hashing an object the process just wrote must not wait on iCloud's upload
    // state. The migration copies every object into the cloud directory and then
    // hashes it; `hash` used to call `ensureDownloaded` unconditionally, which
    // waits up to 300 s per object while the item is merely uploading. That is
    // what made the migration appear to hang.
    func testHashOfLocalFileDoesNotWaitForDownloadConfirmation() async throws {
        let directory = try makeEnvironmentFile("local-object", contents: "payload")
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("object.cto")
        try Data("payload".utf8).write(to: file)

        // Must return promptly: no iCloud round-trip for a file with local bytes.
        let started = Date()
        try await UbiquitousFiles.ensureDownloadedIfNeeded(file, timeout: 300)
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertLessThan(elapsed, 5, "本地已有字节的文件不应等待下载确认")
    }

    // A dataless placeholder still has to be fetched — the fast path above must
    // not silently accept an absent file as readable.
    func testEnsureDownloadedIfNeededStillRejectsMissingFile() async throws {
        let directory = try makeEnvironmentFile("placeholder-missing", contents: "x")
        defer { try? FileManager.default.removeItem(at: directory) }
        let missing = directory.appendingPathComponent("absent.cto")

        await assertThrowsAsync(
            try await UbiquitousFiles.ensureDownloadedIfNeeded(missing, timeout: 0.1)
        ) { error in
            guard let storeError = error as? CloudStoreError,
                  case .metadataUnavailable = storeError else {
                return XCTFail("缺失文件必须显式报错，实际：\(error)")
            }
        }
    }

    // A coordinated read must use the same local-bytes fast path as hashing.
    // FileProvider can report an already materialized iCloud file as
    // notDownloaded while it is being uploaded; waiting for that status made
    // startup read format.json for five minutes before any backup began.
    func testCoordinatedReadOfMaterializedFileDoesNotWaitForDownloadConfirmation() async throws {
        let directory = try makeEnvironmentFile("coordinated-local-read", contents: "payload")
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("format.json")
        try Data("payload".utf8).write(to: file)
        let access = ICloudCoordinatedFileAccess()

        let started = Date()
        let data = try await access.read(file)
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertEqual(data, Data("payload".utf8))
        XCTAssertLessThan(elapsed, 5, "本地已有字节的文件读取不应等待下载确认")
    }

    // CT-008: 两个进程并发上传同一对象时，对象只保留一份且两份清单都有效。
    func testCT008_ConcurrentPublisherOfSameObjectKeepsOneVerifiedCopy() async throws {
        let cloud = try makeCloud("ct008")
        defer { cloud.cleanup() }
        let device = UUID()
        let lockURL = cloud.workspace.root.appendingPathComponent("cloud.lock")
        let first = cloud.store(deviceID: device, lockURL: lockURL)
        let second = cloud.store(deviceID: device, lockURL: lockURL)

        try cloud.workspace.writeFile("a.txt", "shared-body")

        async let a = cloud.publish(first, deviceID: device)
        async let b = cloud.publish(second, deviceID: device)
        let generations = try await [a, b]

        XCTAssertEqual(Set(generations).count, 2)
        let objects = try cloud.workspace.objectFiles(deviceID: device, repositoryID: cloud.repositoryID)
        XCTAssertEqual(objects.count, 1, "相同内容只应有一个对象")
        XCTAssertEqual(
            try cloud.workspace.commitFiles(deviceID: device, repositoryID: cloud.repositoryID).count,
            2
        )
        for generation in generations {
            let verification = try await first.verifyGeneration(generation)
            XCTAssertEqual(verification.outcome, .passed)
        }
    }

    // CT-009: 新版本清单发布失败时，旧版本必须保持可读、可校验。
    func testCT009_FailedManifestPublishLeavesOldGenerationIntact() async throws {
        let cloud = try makeCloud("ct009")
        defer { cloud.cleanup() }
        let device = UUID()
        let tracker = SwitchableUploadTracker()
        let store = cloud.store(deviceID: device, tracker: tracker)

        try cloud.workspace.writeFile("a.txt", "v1")
        let first = try await cloud.publish(store, deviceID: device)

        try cloud.workspace.writeFile("a.txt", "v2")
        await tracker.block("/commits/")
        await assertThrowsAsync(try await cloud.publish(store, deviceID: device)) { error in
            guard let storeError = error as? CloudStoreError, case .uploadNotConfirmed = storeError else {
                return XCTFail("应报告清单上传未确认，实际：\(error)")
            }
        }

        let commitFiles = try cloud.workspace.commitFiles(deviceID: device, repositoryID: cloud.repositoryID)
        XCTAssertEqual(commitFiles.count, 1)
        let listed = try await store.listGenerations(repositoryId: cloud.repositoryID)
        XCTAssertEqual(listed.map(\.id), [first])
        let verification = try await store.verifyGeneration(first)
        XCTAssertEqual(verification.outcome, .passed)
    }

    // CT-010: 失效的哈希缓存必须重新计算，不能把旧哈希写进新清单。
    func testCT010_InvalidHashCacheIsRecomputed() async throws {
        let cloud = try makeCloud("ct010")
        defer { cloud.cleanup() }
        let device = UUID()
        let cache = MemoryHashCacheStore()
        let store = cloud.store(deviceID: device, hashCacheStore: cache)
        let body = "cache-body-\(UUID().uuidString)"
        let realHash = sha256Hex(body)

        try cloud.workspace.writeFile("a.txt", body)
        cache.seed(ObjectHashCacheEntry(
            relativePath: "a.txt",
            fileIdentity: "0:0",
            size: Int64(body.utf8.count),
            modifiedAt: .distantPast,
            contentHash: String(repeating: "0", count: 64)
        ))

        let generation = try await cloud.publish(store, deviceID: device)

        let object = cloud.workspace.objectURL(deviceID: device, repositoryID: cloud.repositoryID, hash: realHash)
        XCTAssertTrue(FileManager.default.fileExists(atPath: object.path), "必须按真实内容写入对象")
        XCTAssertEqual(cache.entry("a.txt")?.contentHash, realHash, "缓存必须被正确结果替换")
        let verification = try await store.verifyGeneration(generation)
        XCTAssertEqual(verification.outcome, .passed)
    }

    // CT-011: 多设备同时上传时，两台设备都必须出现在恢复候选中。
    func testCT011_TwoDevicesPublishIndependentGenerations() async throws {
        let cloud = try makeCloud("ct011")
        defer { cloud.cleanup() }
        let deviceA = UUID()
        let deviceB = UUID()
        let storeA = cloud.store(deviceID: deviceA)
        let storeB = cloud.store(deviceID: deviceB)

        try cloud.workspace.writeFile("a.txt", "from-a")
        let generationA = try await cloud.publish(storeA, deviceID: deviceA)
        try cloud.workspace.writeFile("a.txt", "from-b")
        let generationB = try await cloud.publish(storeB, deviceID: deviceB)

        let candidates = try await CloudMirrorStore.recoverCandidates(
            storageRoot: cloud.workspace.storageRoot,
            recoveryKey: cloud.masterKey
        )
        XCTAssertEqual(candidates.count, 2)
        XCTAssertEqual(Set(candidates.map(\.deviceID)), [deviceA, deviceB])
        XCTAssertTrue(candidates.allSatisfy(\.isRestorable))
        XCTAssertEqual(
            Set(candidates.compactMap(\.latestGenerationID)),
            [generationA, generationB]
        )
    }

    // CT-012: GC 宽限期内产生的新版本必须被重新验证并保留。
    func testCT012_NewGenerationDuringCleanupIsPreserved() async throws {
        let cloud = try makeCloud("ct012")
        defer { cloud.cleanup() }
        let device = UUID()
        let journals = MemoryJournalStore()
        let store = cloud.store(deviceID: device, journalStore: journals, sweepGrace: 3_600)

        try cloud.workspace.writeFile("a.txt", "v1")
        _ = try await cloud.publish(store, deviceID: device, createdAt: Date().addingTimeInterval(-300))
        try cloud.workspace.writeFile("a.txt", "v2")
        _ = try await cloud.publish(store, deviceID: device, createdAt: Date().addingTimeInterval(-200))
        try cloud.workspace.writeFile("a.txt", "v3")
        _ = try await cloud.publish(store, deviceID: device, createdAt: Date().addingTimeInterval(-100))

        _ = try await store.cleanup(repositoryId: cloud.repositoryID, gracePeriod: 0, minimumGenerations: 1)

        // A new snapshot arrives while GC is in its grace period.
        try cloud.workspace.writeFile("a.txt", "v4")
        let latest = try await cloud.publish(store, deviceID: device, createdAt: Date())

        journals.fastForwardGraceDeadline = true
        let resumer = cloud.store(deviceID: device, journalStore: journals, sweepGrace: 0)
        _ = try await resumer.cleanup(repositoryId: cloud.repositoryID, gracePeriod: 0, minimumGenerations: 1)

        let verification = try await resumer.verifyGeneration(latest)
        XCTAssertEqual(verification.outcome, .passed, "清理期间产生的新版本不能被清扫")
        XCTAssertTrue(FileManager.default.fileExists(atPath: cloud.workspace.objectURL(
            deviceID: device,
            repositoryID: cloud.repositoryID,
            hash: sha256Hex("v4")
        ).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cloud.workspace.objectURL(
            deviceID: device,
            repositoryID: cloud.repositoryID,
            hash: sha256Hex("v1")
        ).path))
    }

    // CT-013: Browsing a legacy snapshot must not copy the whole cloud repository.
    func testCT013_LegacyReadViewLinksCloudObjectsWithoutCopying() async throws {
        let cloud = try makeCloud("ct013")
        defer { cloud.cleanup() }
        let device = UUID()
        let store = cloud.store(deviceID: device)

        let payload = String(repeating: "legacy-payload-", count: 128)
        try cloud.workspace.writeFile("packs/p1", payload)
        try cloud.workspace.writeFile("metadata/root", "metadata")
        let generation = try await cloud.publish(store, deviceID: device)

        let readView = cloud.workspace.root.appendingPathComponent("legacy-read-view", isDirectory: true)
        try await store.linkRepositoryForRead(generationId: generation, destination: readView)

        let fileManager = FileManager.default
        for relative in ["packs/p1", "metadata/root"] {
            let linked = readView.appendingPathComponent(relative)
            let values = try linked.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
            XCTAssertEqual(values.isSymbolicLink, true, "\(relative) 必须是只读链接")
            XCTAssertNotEqual(values.isRegularFile, true, "\(relative) 不能复制成普通文件")
        }

        let linkedPayload = try String(
            contentsOf: readView.appendingPathComponent("packs/p1"),
            encoding: .utf8
        )
        XCTAssertEqual(linkedPayload, payload)

        let linkedTarget = try fileManager.destinationOfSymbolicLink(
            atPath: readView.appendingPathComponent("packs/p1").path
        )
        let objectTarget = cloud.workspace.objectURL(
            deviceID: device,
            repositoryID: cloud.repositoryID,
            hash: sha256Hex(payload)
        ).path
        XCTAssertEqual(linkedTarget, objectTarget, "链接必须直接指向不可变的云端仓库对象")

        await assertThrowsAsync(
            try await store.linkRepositoryForRead(generationId: generation, destination: readView)
        ) { error in
            guard let codeTimeError = error as? CodeTimeError,
                  case .destinationExists = codeTimeError else {
                return XCTFail("非空目标必须被拒绝，实际：\(error)")
            }
        }
    }
}
