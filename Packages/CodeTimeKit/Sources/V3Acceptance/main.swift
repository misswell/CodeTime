import Foundation
import Darwin
import SharedModels
import BackupEngine
import CloudMirrorStore
import Persistence
import CodeTimeSecurity

// §16.H / §17 acceptance harness. It is intentionally NOT part of the product
// or the regression gate: it needs a real iCloud Drive folder and large volumes.

private let masterKey = Data((0..<32).map { UInt8(($0 * 31 + 7) % 251) })

private func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(2)
}

private func directoryBytes(_ url: URL, physical: Bool = false) -> Int64 {
    guard let enumerator = FileManager.default.enumerator(
        at: url,
        includingPropertiesForKeys: [.fileSizeKey, .totalFileAllocatedSizeKey, .isRegularFileKey]
    ) else { return 0 }
    var total: Int64 = 0
    while autoreleasepool(invoking: {
        for _ in 0..<128 {
            guard let item = enumerator.nextObject() else { return false }
            guard let file = item as? URL, let values = try? file.resourceValues(
                forKeys: [.fileSizeKey, .totalFileAllocatedSizeKey, .isRegularFileKey]
            ), values.isRegularFile == true else { continue }
            total += Int64(physical ? (values.totalFileAllocatedSize ?? values.fileSize ?? 0)
                                    : (values.fileSize ?? 0))
        }
        return true
    }) {
    }
    return total
}

private func peakMemoryBytes() -> Int64 {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    // macOS reports ru_maxrss in bytes.
    return Int64(usage.ru_maxrss)
}

private func residentBytes() -> Int64 {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(
        MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size
    )
    let result = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), rebound, &count)
        }
    }
    return result == KERN_SUCCESS ? Int64(info.resident_size) : 0
}

/// Samples resident memory only during the measured backup, excluding dataset
/// generation (which allocates its own temporary buffers).
private final class ResidentPeak: @unchecked Sendable {
    private var task: Task<Void, Never>?
    private var peak: Int64 = 0
    private let lock = NSLock()

    func start() {
        task = Task { [self] in
            while !Task.isCancelled {
                let value = residentBytes()
                lock.lock()
                peak = max(peak, value)
                lock.unlock()
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
    }

    func stop() async -> Int64 {
        task?.cancel()
        await task?.value
        lock.lock(); defer { lock.unlock() }
        return peak
    }
}

private func emit(_ prefix: String, _ values: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: values, options: [.sortedKeys]),
          let text = String(data: data, encoding: .utf8) else { return }
    print("\(prefix) \(text)")
    fflush(stdout)
}

private func availableBytes(on url: URL) -> Int64? {
    var info = statfs()
    guard statfs(url.path, &info) == 0 else { return nil }
    return Int64(info.f_bavail) * Int64(info.f_bsize)
}

/// Samples live database files throughout the run, including the interval
/// when a transaction or checkpoint grows the main file and its journal.
private final class BackupDiskPeaks: @unchecked Sendable {
    static let intervalMS = 100
    private let lock = NSLock()
    private let persistent: String
    private let spool: URL
    private let baseline: Int64?
    private var scratch: [String] = []
    private var peaks: [String: Int64] = [:]
    private var sampleCount = 0
    private var peakPack = 0

    init(databasePath: String, spool: URL) {
        persistent = databasePath
        self.spool = spool
        baseline = availableBytes(on: spool)
    }

    func register(_ database: URL) {
        lock.lock(); defer { lock.unlock() }
        scratch.append(database.path)
    }

    private func bytes(_ path: String) -> Int64 {
        var info = stat()
        return lstat(path, &info) == 0 ? Int64(info.st_blocks) * 512 : 0
    }

    func sample(packBytes: Int = 0) {
        lock.lock(); defer { lock.unlock() }
        let main = bytes(persistent)
        let wal = bytes(persistent + "-wal")
        let journal = bytes(persistent + "-journal")
        let scan = scratch.first
        let scanMain = scan.map { bytes($0) } ?? 0
        let scanWAL = scan.map { bytes($0 + "-wal") } ?? 0
        let scanJournal = scan.map { bytes($0 + "-journal") } ?? 0
        let scratchTotal = scratch.reduce(into: Int64(0)) { result, path in
            result += bytes(path) + bytes(path + "-wal") + bytes(path + "-journal") + bytes(path + "-shm")
        }
        let values = [
            "persistentMainBytes": main, "persistentWALBytes": wal, "persistentJournalBytes": journal,
            "persistentTotalBytes": main + wal + journal + bytes(persistent + "-shm"),
            "scanMainBytes": scanMain, "scanWALBytes": scanWAL, "scanJournalBytes": scanJournal,
            "scratchTotalBytes": scratchTotal, "spoolPhysicalBytes": directoryBytes(spool, physical: true),
        ]
        for (key, value) in values { peaks[key] = max(peaks[key] ?? 0, value) }
        if let baseline, let current = availableBytes(on: spool) {
            peaks["volumeGrowthBytes"] = max(peaks["volumeGrowthBytes"] ?? 0, baseline - current)
        }
        peakPack = max(peakPack, packBytes)
        sampleCount += 1
    }

    func record(label: String, spoolBytes: Int64) {
        lock.lock(); defer { lock.unlock() }
        var result = peaks.mapValues { $0 as Any }
        result["run"] = label
        result["sampleCount"] = sampleCount
        result["intervalMilliseconds"] = Self.intervalMS
        result["packPayloadBytes"] = peakPack
        result["spoolPayloadBytes"] = spoolBytes
        emit("V3PERF_DISK", result)
    }
}

/// APFS available-space sampling avoids enumerating a million paths during
/// backup/restore. It includes other activity on the same volume.
private func measureVolume(_ workRoot: URL) -> Task<Int64?, Never> {
    let baseline = availableBytes(on: workRoot)
    return Task.detached(priority: .utility) {
        guard let baseline else { return nil }
        var minimum = baseline
        while !Task.isCancelled {
            if let available = availableBytes(on: workRoot) { minimum = min(available, minimum) }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        if let available = availableBytes(on: workRoot) { minimum = min(available, minimum) }
        return baseline - minimum
    }
}

private func makeRandomBlock(seed: UInt64, size: Int) -> Data {
    // Seed the LCG directly: `seed | 1` mapped consecutive seeds onto the same
    // value, so adjacent 4 MiB fixture blocks were byte-identical and the
    // large-file scenario silently deduplicated about a fifth of its content.
    var state = seed
    var bytes = [UInt8](repeating: 0, count: size)
    for index in 0..<size {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        bytes[index] = UInt8(truncatingIfNeeded: state >> 33)
    }
    return Data(bytes)
}

/// Writes a file with the requested logical size. When `physicalRatio < 1`, only
/// that fraction is backed by random data and the rest stays a sparse hole; this
/// allows a 100 GB logical input on an 80 GB volume while still exercising
/// streaming, chunking, encryption and compression on real bytes.
private func writeTestFile(
    at url: URL,
    logicalBytes: Int64,
    physicalRatio: Double,
    blockSize: Int = 4 * 1024 * 1024
) throws {
    FileManager.default.createFile(atPath: url.path, contents: nil)
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    let ratio = min(1.0, max(0.01, physicalRatio))
    let stride = max(blockSize, Int(Double(blockSize) / ratio))
    var offset: Int64 = 0
    var blockIndex: UInt64 = 0
    while offset < logicalBytes {
        let remaining = Int(min(Int64(blockSize), logicalBytes - offset))
        let block = makeRandomBlock(seed: blockIndex &+ 0x9E3779B97F4A7C15, size: remaining)
        try handle.seek(toOffset: UInt64(offset))
        try handle.write(contentsOf: block)
        blockIndex += 1
        offset += Int64(stride)
    }
    try handle.truncate(atOffset: UInt64(logicalBytes))
}

private func makeProjectFiles(_ root: URL, count: Int, bytesPerFile: Int, layout: String) throws {
    let fm = FileManager.default
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    var directory = root
    for index in 0..<count {
        if layout != "wide", index.isMultiple(of: 1_000) {
            let branch = root.appendingPathComponent("d\(index / 1_000)", isDirectory: true)
            let depth = String(repeating: "level/", count: 35) + "leaf"
            directory = layout == "deep" ? branch.appendingPathComponent(depth, isDirectory: true) : branch
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try autoreleasepool {
            let payload = layout == "repeated" ? Data(repeating: 42, count: bytesPerFile) :
                Data("file-\(index)-".utf8) + makeRandomBlock(seed: UInt64(index) &+ 1, size: max(0, bytesPerFile - 16))
            try payload.write(to: directory.appendingPathComponent("f\(index).bin"))
        }
    }
}

private func runBackup(
    projectID: UUID,
    sourceRoot: URL,
    database: SQLiteStore,
    cloudRoot: URL,
    spool: URL,
    objectCacheLimit: Int64,
    scanOptions: ScanOptions = .default,
    label: String
) async throws -> (report: BackupRunReport, seconds: Double, reuseReads: Int, receiptHits: Int, spoolPeak: Int64) {
    let encoder = ObjectEncoder(masterKey: masterKey)
    let store = CloudObjectStoreV3(
        root: cloudRoot,
        deviceID: "acceptance-device",
        masterKey: masterKey,
        objectValidator: { payload, id in
            (try? encoder.decode(payload, objectID: id)) != nil
        }
    )
    try await store.prepare(deviceName: "V3Acceptance")
    let queue = UploadQueue.verifyingV3(
        store: store,
        index: database,
        configuration: UploadQueueConfiguration(
            spoolRoot: spool,
            softLimitBytes: objectCacheLimit,
            uploadConcurrency: 2
        ),
        masterKey: masterKey
    )
    let disk = BackupDiskPeaks(databasePath: await database.path, spool: spool)
    disk.sample()
    let diskSampler = Task.detached(priority: .utility) {
        while !Task.isCancelled {
            do { try await Task.sleep(nanoseconds: UInt64(BackupDiskPeaks.intervalMS) * 1_000_000) }
            catch { return }
            disk.sample()
        }
    }
    defer { diskSampler.cancel() }
    let engine = CloudFirstBackupEngine(
        masterKey: masterKey,
        deviceID: "acceptance-device",
        index: database,
        sink: queue,
        options: BackupRunOptions(phaseObserver: { sample in
            disk.sample(packBytes: sample.peakPackPayloadBytes)
            let database = spool.deletingLastPathComponent().deletingLastPathComponent()
            let spoolBytes = directoryBytes(spool, physical: true)
            let cacheBytes = directoryBytes(database.appendingPathComponent("cache"), physical: true)
            let databaseBytes = directoryBytes(database, physical: true) - spoolBytes - cacheBytes
            emit("V3PERF_PHASE", [
                "run": label, "phase": sample.phase.rawValue, "residentBytes": residentBytes(),
                "processPeakRSSBytes": peakMemoryBytes(), "temporaryIndexPhysicalBytes": sample.temporaryIndexBytes,
                "peakPackPayloadBytes": sample.peakPackPayloadBytes, "spoolPhysicalBytes": spoolBytes,
                "indexDirectoryPhysicalBytes": databaseBytes, "cachePhysicalBytes": cacheBytes,
                "localMirrorPhysicalBytes": directoryBytes(cloudRoot, physical: true),
                "volumeAvailableBytes": availableBytes(on: sourceRoot) as Any? ?? NSNull(),
            ])
        }, scratchDatabaseObserver: { disk.register($0) })
    )
    let started = Date()
    let report = try await engine.run(
        projectID: projectID,
        root: sourceRoot,
        matcher: ExclusionMatcher(rules: []),
        scanOptions: scanOptions
    )
    let elapsed = Date().timeIntervalSince(started)
    diskSampler.cancel()
    await diskSampler.value
    disk.sample()
    let reuse = await queue.reuseVerificationCounts()
    let spoolPeak = await queue.peakSpoolPayloadBytes
    disk.record(label: label, spoolBytes: spoolPeak)
    return (report, elapsed, reuse.reads, reuse.hits, spoolPeak)
}

private func commandPerf(_ arguments: [String]) async throws {
    guard arguments.count >= 3 else { fail("usage: perf <workRoot> large <logicalBytes> <physicalRatio> | small <count> <fileBytes>") }
    let workRoot = URL(fileURLWithPath: arguments[0], isDirectory: true)
    let kind = arguments[1]
    let fm = FileManager.default
    try fm.createDirectory(at: workRoot, withIntermediateDirectories: true)
    let beforeFixture = availableBytes(on: workRoot)
    emit("V3PERF_STORAGE_BASELINE", ["volumeAvailableBytes": beforeFixture as Any? ?? NSNull()])
    let volume = measureVolume(workRoot)
    defer { volume.cancel() }
    let source = workRoot.appendingPathComponent("source", isDirectory: true)
    let cloud = workRoot.appendingPathComponent("cloud", isDirectory: true)
    let appData = workRoot.appendingPathComponent("appdata", isDirectory: true)
    let spool = appData.appendingPathComponent("spool/pending", isDirectory: true)
    try fm.createDirectory(at: appData, withIntermediateDirectories: true)
    try fm.createDirectory(at: spool, withIntermediateDirectories: true)
    let database = try SQLiteStore(path: appData.appendingPathComponent("codetime.sqlite").path)
    func sqliteBytes(_ name: String) -> Int64 {
        let path = appData.appendingPathComponent(name).path
        let attributes = try? fm.attributesOfItem(atPath: path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }

    var scenario = ""
    var logicalBytes: Int64 = 0
    var files = 0
    let projectID = UUID()
    switch kind {
    case "large":
        let size = Int64(arguments[2]) ?? 10 * 1024 * 1024 * 1024
        let ratio = Double(arguments.count > 3 ? arguments[3] : "1.0") ?? 1.0
        logicalBytes = size
        files = 1
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        let file = source.appendingPathComponent("large.bin")
        let createStarted = Date()
        let existingDataset = arguments.contains("--existing")
        if !existingDataset {
            try writeTestFile(at: file, logicalBytes: size, physicalRatio: ratio)
        }
        let createSeconds = Date().timeIntervalSince(createStarted)
        if arguments.contains("--prepare-only") {
            print("V3PERF_PREPARED \(file.path)")
            return
        }
        let sampler = ResidentPeak()
        sampler.start()
        let first = try await runBackup(
            projectID: projectID, sourceRoot: source,
            database: database, cloudRoot: cloud, spool: spool,
            objectCacheLimit: 32 * 1024 * 1024 * 1024, label: "first"
        )
        let firstPeak = await sampler.stop()
        let skipIncremental = arguments.contains("--no-incremental")
        var second = first
        var secondPeak = firstPeak
        if !skipIncremental {
            // Change 1 KiB in the middle: only nearby chunks should be uploaded.
            let handle = try FileHandle(forWritingTo: file)
            try handle.seek(toOffset: UInt64(size / 2))
            try handle.write(contentsOf: makeRandomBlock(seed: 424242, size: 1024))
            try handle.close()
            let incrementalSampler = ResidentPeak()
            incrementalSampler.start()
            second = try await runBackup(
                projectID: projectID, sourceRoot: source,
                database: database, cloudRoot: cloud, spool: spool,
                objectCacheLimit: 32 * 1024 * 1024 * 1024, label: "incremental"
            )
            secondPeak = await incrementalSampler.stop()
        }
        scenario = ratio >= 0.999 ? "single-large-file" : "single-large-file-sparse-\(ratio)"
        let peakRSS = peakMemoryBytes()
        volume.cancel()
        let sampledVolumeGrowth = await volume.value
        emit("V3PERF_RESULT", [
            "scenario": scenario,
            "logicalBytes": size,
            "sourcePhysicalBytes": directoryBytes(source, physical: true),
            "createSeconds": createSeconds,
            "backupSeconds": first.seconds,
            "firstBytesUploaded": first.report.bytesUploaded,
            "firstRemoteVerificationReads": first.reuseReads,
            "firstRemoteVerificationReceiptHits": first.receiptHits,
            "incrementalRemoteVerificationReads": skipIncremental ? NSNull() as Any : second.reuseReads,
            "incrementalRemoteVerificationReceiptHits": skipIncremental ? NSNull() as Any : second.receiptHits,
            "firstObjectsUploaded": first.report.objectsUploaded,
            "firstBytesRead": first.report.bytesRead,
            "incrementalSeconds": second.seconds,
            "incrementalBytesUploaded": second.report.bytesUploaded,
            "incrementalObjectsUploaded": second.report.objectsUploaded,
            "incrementalBytesRead": second.report.bytesRead,
            "peakMemoryBytes": peakRSS,
            "sampledVolumeGrowthBytes": sampledVolumeGrowth as Any? ?? NSNull(),
            "backupPeakResidentBytes": firstPeak,
            "incrementalPeakResidentBytes": secondPeak,
            "databaseBytes": directoryBytes(appData),
            "sqliteDatabaseBytes": sqliteBytes("codetime.sqlite"),
            "sqliteWALBytes": sqliteBytes("codetime.sqlite-wal"),
            "spoolBytesAfter": directoryBytes(spool),
            "peakSpoolPayloadBytes": max(first.spoolPeak, second.spoolPeak),
            "cloudBytes": directoryBytes(cloud),
            "files": files,
            "committed": first.report.committed && second.report.committed,
        ])
    case "small":
        let count = Int(arguments[2]) ?? 100_000
        let bytesPerFile = Int(arguments.count > 3 ? arguments[3] : "1024") ?? 1024
        let layout = arguments.count > 4 ? arguments[4] : "clustered"
        guard count > 0, bytesPerFile > 0 else { fail("file count and size must be positive") }
        guard ["clustered", "wide", "deep", "repeated"].contains(layout) else { fail("unknown file layout: \(layout)") }
        let directories = layout == "wide" ? 0 : (1 + (count - 1) / 1_000) * (layout == "deep" ? 37 : 1)
        let (entries, entryOverflow) = count.addingReportingOverflow(directories)
        let (bytes, byteOverflow) = count.multipliedReportingOverflow(by: bytesPerFile)
        guard !entryOverflow, !byteOverflow else { fail("requested fixture is too large") }
        let scanOptions = ScanOptions(maxFiles: max(ScanOptions.default.maxFiles, entries))
        files = count
        logicalBytes = Int64(bytes)
        let createStarted = Date()
        try makeProjectFiles(source, count: count, bytesPerFile: bytesPerFile, layout: layout)
        let createSeconds = Date().timeIntervalSince(createStarted)
        let first = try await runBackup(
            projectID: projectID, sourceRoot: source,
            database: database, cloudRoot: cloud, spool: spool,
            objectCacheLimit: 4 * 1024 * 1024 * 1024, scanOptions: scanOptions, label: "first"
        )
        let second = try await runBackup(
            projectID: projectID, sourceRoot: source,
            database: database, cloudRoot: cloud, spool: spool,
            objectCacheLimit: 4 * 1024 * 1024 * 1024, scanOptions: scanOptions, label: "incremental"
        )
        let peakRSS = peakMemoryBytes()
        volume.cancel()
        let sampledVolumeGrowth = await volume.value
        emit("V3PERF_RESULT", [
            "scenario": "many-small-files",
            "layout": layout,
            "files": count,
            "scannerEntryLimit": scanOptions.maxFiles,
            "logicalBytes": logicalBytes,
            "sourcePhysicalBytes": directoryBytes(source, physical: true),
            "createSeconds": createSeconds,
            "backupSeconds": first.seconds,
            "firstBytesUploaded": first.report.bytesUploaded,
            "firstRemoteVerificationReads": first.reuseReads,
            "firstRemoteVerificationReceiptHits": first.receiptHits,
            "incrementalRemoteVerificationReads": second.reuseReads,
            "incrementalRemoteVerificationReceiptHits": second.receiptHits,
            "firstObjectsUploaded": first.report.objectsUploaded,
            "firstPacksUploaded": first.report.packsUploaded,
            "secondSeconds": second.seconds,
            "secondBytesUploaded": second.report.bytesUploaded,
            "secondFilesReused": second.report.filesReused,
            "peakMemoryBytes": peakRSS,
            "sampledVolumeGrowthBytes": sampledVolumeGrowth as Any? ?? NSNull(),
            "databaseBytes": directoryBytes(appData),
            "sqliteDatabaseBytes": sqliteBytes("codetime.sqlite"),
            "sqliteWALBytes": sqliteBytes("codetime.sqlite-wal"),
            "spoolBytesAfter": directoryBytes(spool),
            "peakSpoolPayloadBytes": max(first.spoolPeak, second.spoolPeak),
            "cloudBytes": directoryBytes(cloud),
            "committed": first.report.committed && second.report.committed,
        ])
    default:
        fail("unknown perf kind: \(kind)")
    }
    print("V3PERF_WORKROOT \(workRoot.path)")
}

private func commandRestorePerf(_ arguments: [String]) async throws {
    guard arguments.count == 2 else { fail("usage: restore-perf <perf-work-root> <new-destination>") }
    let workspace = URL(fileURLWithPath: arguments[0], isDirectory: true)
    let destination = URL(fileURLWithPath: arguments[1], isDirectory: true)
    let volume = measureVolume(destination.deletingLastPathComponent())
    defer { volume.cancel() }
    let mirror = workspace.appendingPathComponent("cloud", isDirectory: true)
    let original = workspace.appendingPathComponent("source", isDirectory: true)
    let store = CloudObjectStoreV3(root: mirror, deviceID: "acceptance-device", masterKey: masterKey)
    let projects = try await store.strictProjectIDs()
    guard projects.count == 1, let project = projects.first,
          let commit = try await store.strictCommits(projectID: project).max(by: { $0.committedAt < $1.committedAt }) else {
        fail("expected one committed local-mirror performance fixture")
    }
    let reader = CloudRestoreEngine(
        masterKey: masterKey, source: store,
        options: RestoreOptions(readPolicy: .verifyRemote, sourceRoots: [original], protectedRoots: [mirror])
    )
    let sampler = ResidentPeak()
    sampler.start()
    let started = Date()
    let restored = try await reader.restore(
        projectID: project, snapshotID: commit.snapshotID, target: .project, destination: destination
    )
    let seconds = Date().timeIntervalSince(started)
    let peak = await sampler.stop()
    volume.cancel()
    let sampledVolumeGrowth = await volume.value
    guard restored.commited, restored.filesRestored + restored.symlinksRestored == commit.fileCount else {
        fail("restore did not complete the full fixture")
    }
    emit("V3RESTOREPERF_RESULT", [
        "files": restored.filesRestored, "bytes": restored.bytesWritten,
        "seconds": seconds, "peakResidentBytes": peak,
        "sampledVolumeGrowthBytes": sampledVolumeGrowth as Any? ?? NSNull(),
        "packsDownloaded": restored.packsDownloaded, "chunksDownloaded": restored.chunksDownloaded,
        "metadataFailures": restored.metadataIncompleteCount,
    ])
}

private func commandICloud(_ arguments: [String]) async throws {
    guard arguments.count >= 1 else {
        fail("usage: icloud <iCloudDriveCodeTimeFolder> [--container <iCloudDriveRoot>]")
    }
    let iCloudFolder = URL(fileURLWithPath: arguments[0], isDirectory: true)
    var container = iCloudFolder.deletingLastPathComponent()
    if let index = arguments.firstIndex(of: "--container"), arguments.count > index + 1 {
        container = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
    }
    let fm = FileManager.default
    guard fm.fileExists(atPath: iCloudFolder.path) else {
        fail("iCloud folder does not exist: \(iCloudFolder.path)")
    }
    let workRoot = fm.temporaryDirectory
        .appendingPathComponent("V3ICloudAcceptance-\(UUID().uuidString)", isDirectory: true)
    let source = workRoot.appendingPathComponent("source", isDirectory: true)
    let appData = workRoot.appendingPathComponent("appdata", isDirectory: true)
    let spool = appData.appendingPathComponent("spool/pending", isDirectory: true)
    let cloudRoot = iCloudFolder.appendingPathComponent("CodeTimeV3Acceptance-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: source, withIntermediateDirectories: true)
    try fm.createDirectory(at: appData, withIntermediateDirectories: true)
    try fm.createDirectory(at: spool, withIntermediateDirectories: true)
    try fm.createDirectory(at: cloudRoot, withIntermediateDirectories: true)
    defer {
        try? fm.removeItem(at: cloudRoot)
        try? fm.removeItem(at: workRoot)
    }
    try Data("tiny-file".utf8).write(to: source.appendingPathComponent("tiny.txt"))
    try Data(repeating: 0x5A, count: 2 * 1024 * 1024).write(to: source.appendingPathComponent("medium.bin"))

    let database = try SQLiteStore(path: appData.appendingPathComponent("codetime.sqlite").path)
    let encoder = ObjectEncoder(masterKey: masterKey)
    let store = CloudObjectStoreV3(
        root: cloudRoot,
        deviceID: "icloud-acceptance-device",
        masterKey: masterKey,
        access: ICloudCoordinatedFileAccess(),
        tracker: UbiquitousUploadTracker(containerURL: container),
        uploadTimeout: 300,
        eviction: ICloudEvictionManager(),
        objectValidator: { payload, id in
            (try? encoder.decode(payload, objectID: id)) != nil
        }
    )
    try await store.prepare(deviceName: "V3 Acceptance")
    let queue = UploadQueue.verifyingV3(
        store: store,
        index: database,
        configuration: UploadQueueConfiguration(
            spoolRoot: spool,
            softLimitBytes: 512 * 1024 * 1024,
            uploadConcurrency: 2
        ),
        masterKey: masterKey
    )
    let projectID = UUID()
    let engine = CloudFirstBackupEngine(
        masterKey: masterKey,
        deviceID: "icloud-acceptance-device",
        index: database,
        sink: queue
    )
    let started = Date()
    let report = try await engine.run(
        projectID: projectID,
        root: source,
        matcher: ExclusionMatcher(rules: [])
    )
    let uploadSeconds = Date().timeIntervalSince(started)
    guard report.committed else { fail("snapshot did not commit") }

    // A second, independent reader/store instance: this is the same path another
    // Mac would use after the version is visible.
    let readerStore = CloudObjectStoreV3(
        root: cloudRoot,
        deviceID: "icloud-acceptance-device",
        masterKey: masterKey,
        access: ICloudCoordinatedFileAccess(),
        tracker: UbiquitousUploadTracker(containerURL: container),
        uploadTimeout: 300
    )
    let restore = CloudRestoreEngine(
        masterKey: masterKey,
        source: readerStore,
        options: RestoreOptions(sourceRoots: [source])
    )
    let destination = workRoot.appendingPathComponent("restored", isDirectory: true)
    let restoreStarted = Date()
    let restoreReport = try await restore.restore(
        projectID: projectID,
        snapshotID: report.snapshotID,
        target: .project,
        destination: destination
    )
    let restoreSeconds = Date().timeIntervalSince(restoreStarted)
    let medium = try Data(contentsOf: destination.appendingPathComponent("medium.bin"))
    let tiny = try Data(contentsOf: destination.appendingPathComponent("tiny.txt"))

    // Real iCloud local-copy state and eviction attempt (best effort; macOS may
    // refuse while the file is open or the sync queue is busy).
    var objectURL: URL?
    if let enumerator = fm.enumerator(at: cloudRoot.appendingPathComponent("devices"), includingPropertiesForKeys: nil) {
        for case let url as URL in enumerator where url.path.contains("/objects/") {
            objectURL = url
            break
        }
    }
    var stateBefore = "missing"
    var stateAfter = "missing"
    var evicted = 0
    var evictionFailed = 0
    var skippedNotUploaded = 0
    if let objectURL {
        stateBefore = "\(UbiquitousFiles.state(of: objectURL))"
        let outcome = await ICloudEvictionManager().evictLocalCopies(of: [objectURL])
        evicted = outcome.evicted
        evictionFailed = outcome.failed.count
        skippedNotUploaded = outcome.skippedNotUploaded.count
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        stateAfter = "\(UbiquitousFiles.state(of: objectURL))"
    }
    emit("V3ICLOUD_RESULT", [
        "uploadSeconds": uploadSeconds,
        "restoreSeconds": restoreSeconds,
        "filesUploaded": report.filesScanned,
        "objectsUploaded": report.objectsUploaded,
        "packsUploaded": report.packsUploaded,
        "bytesUploaded": report.bytesUploaded,
        "restoredFiles": restoreReport.filesRestored,
        "restoredBytes": restoreReport.bytesWritten,
        "mediumVerified": medium == Data(repeating: 0x5A, count: 2 * 1024 * 1024),
        "tinyVerified": tiny == Data("tiny-file".utf8),
        "objectStateBeforeEviction": stateBefore,
        "objectStateAfterEviction": stateAfter,
        "evicted": evicted,
        "evictionFailed": evictionFailed,
        "skippedNotUploaded": skippedNotUploaded,
        "cloudRoot": cloudRoot.path,
    ])
}

let args = CommandLine.arguments.dropFirst()
guard let command = args.first else {
    fail("usage: v3acceptance icloud <folder> | perf <workRoot> large <bytes> [ratio] | perf <workRoot> small <count> [bytes] | restore-perf <perf-work-root> <new-destination>")
}
do {
    switch command {
    case "icloud":
        try await commandICloud(Array(args.dropFirst()))
    case "perf":
        try await commandPerf(Array(args.dropFirst()))
    case "restore-perf":
        try await commandRestorePerf(Array(args.dropFirst()))
    case "directory-streaming-prototype":
        try V3DirectoryStreamingPrototype.run()
    default:
        fail("unknown command: \(command)")
    }
} catch {
    fail("\(error)")
}
