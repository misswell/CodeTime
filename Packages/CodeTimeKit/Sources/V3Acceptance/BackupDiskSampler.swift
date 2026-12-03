import Darwin
import Foundation
import os

/// The timing and footprint evidence for one benchmark backup. Sampling runs on
/// a dedicated thread and uses fixed paths and flat spool stat calls.
final class BackupDiskSampler: @unchecked Sendable {
    static let intervalNanoseconds: UInt64 = 100_000_000
    private static let samplingIntervalNanoseconds = intervalNanoseconds / 4

    private struct Bytes {
        var logical: Int64 = 0
        var physical: Int64 = 0

        static func + (lhs: Self, rhs: Self) -> Self {
            Self(logical: lhs.logical + rhs.logical, physical: lhs.physical + rhs.physical)
        }

        mutating func includePeak(_ value: Self) {
            logical = max(logical, value.logical)
            physical = max(physical, value.physical)
        }

        var json: [String: Int64] { ["logicalBytes": logical, "physicalBytes": physical] }
    }

    private struct Sample {
        var time: UInt64
        var duration: UInt64
        var bytes: [Bytes]
        var volumeAvailable: Int64
        var packPayloadBytes: Int
    }

    private struct State {
        var scratch: [[String]] = []
        var monitoring = false
        var samples: [Sample] = []
        var intervalStart: UInt64 = 0
        var intervalEnd: UInt64 = 0
        var failedStat: Int32?
        var otherUsage = [Bytes](repeating: Bytes(), count: 3)
    }

    private static let resources = [
        "persistentMain", "persistentWAL", "persistentSHM", "persistentJournal",
        "scanMain", "scanWAL", "scanSHM", "scanJournal",
        "registryMain", "registryWAL", "registrySHM", "registryJournal",
        "spool", "pack", "cache", "recovery", "otherTemporary",
        "persistentTotal", "scratchTotal",
    ]
    private static let sqliteSuffixes = ["", "-wal", "-shm", "-journal"]
    private let persistent: [String]
    private let spool: String
    private let otherDirectories: [String]
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let captureLock = NSLock()
    private var sampler: Thread?
    private let finished = DispatchSemaphore(value: 0)
    private let currentPackPayload = OSAllocatedUnfairLock(initialState: 0)

    init(databasePath: String, spool: URL) {
        persistent = Self.sqliteSuffixes.map { databasePath + $0 }
        self.spool = spool.path
        let spoolRoot = spool.deletingLastPathComponent()
        let appData = spoolRoot.deletingLastPathComponent()
        otherDirectories = [
            appData.appendingPathComponent("cache").path,
            appData.appendingPathComponent("recovery").path,
            spoolRoot.appendingPathComponent("upload-locks").path,
        ]
    }

    func register(_ database: URL) {
        let paths = Self.sqliteSuffixes.map { database.path + $0 }
        state.withLock { $0.scratch.append(paths) }
    }

    func recordPackPayload(_ bytes: Int) {
        currentPackPayload.withLock { $0 = bytes }
    }

    func start() {
        state.withLock { state in
            state.monitoring = true
            state.intervalStart = DispatchTime.now().uptimeNanoseconds
        }
        _ = capture(verifyDirectories: true)
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        // Hosted runners quantize wakeups around the requested deadline.
        // Sampling four times per required interval avoids accepting a long
        // unsampled window while preserving the 100 ms evidence cadence
        // and all existing coverage checks.
        let period = Self.samplingIntervalNanoseconds * UInt64(timebase.denom) / UInt64(timebase.numer)
        let firstDeadline = mach_absolute_time() + period
        let sampler = Thread { [self] in sampleUntilStopped(firstDeadline: firstDeadline, period: period) }
        sampler.name = "CodeTime V3 disk measurement"
        sampler.qualityOfService = .userInteractive
        sampler.threadPriority = 1
        self.sampler = sampler
        sampler.start()
    }

    private func sampleUntilStopped(firstDeadline: UInt64, period: UInt64) {
        defer { finished.signal() }
        var deadline = firstDeadline
        while true {
            while mach_absolute_time() < deadline { mach_wait_until(deadline) }
            guard capture() else { return }
            deadline += period
            let now = mach_absolute_time()
            // Keep the monotonic schedule after a delayed sample, without
            // inventing catch-up samples for deadlines that already passed.
            if deadline <= now { deadline += ((now - deadline) / period + 1) * period }
        }
    }

    func stop() {
        state.withLock { $0.monitoring = false }
        _ = capture(verifyDirectories: true, includingStopped: true)
        state.withLock { $0.intervalEnd = DispatchTime.now().uptimeNanoseconds }
        finished.wait()
        sampler = nil
    }

    private func footprint(_ path: String) -> Bytes {
        var info = stat()
        if lstat(path, &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFREG else { return Bytes() }
            return Bytes(logical: info.st_size, physical: Int64(info.st_blocks) * 512)
        }
        if errno != ENOENT {
            let code = errno
            state.withLock { state in
                if state.failedStat == nil { state.failedStat = code }
            }
        }
        return Bytes()
    }

    /// The upload spool stores its payloads in one flat directory. The other
    /// benchmark paths are usually absent, and are fully checked once per second.
    private func directory(_ path: String, recursive: Bool) -> Bytes {
        guard let handle = opendir(path) else {
            if errno != ENOENT {
                let code = errno
                state.withLock { state in
                    if state.failedStat == nil { state.failedStat = code }
                }
            }
            return Bytes()
        }
        defer { closedir(handle) }
        var sum = Bytes()
        while true {
            errno = 0
            guard let entry = readdir(handle) else {
                if errno != 0 {
                    let code = errno
                    state.withLock { state in
                        if state.failedStat == nil { state.failedStat = code }
                    }
                }
                break
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                    String(cString: $0)
                }
            }
            guard name != ".", name != ".." else { continue }
            let child = path + "/" + name
            if recursive, entry.pointee.d_type == UInt8(DT_DIR) {
                sum = sum + directory(child, recursive: true)
            } else {
                sum = sum + footprint(child)
            }
        }
        return sum
    }

    @discardableResult
    private func capture(verifyDirectories: Bool = false, includingStopped: Bool = false) -> Bool {
        captureLock.lock()
        defer { captureLock.unlock() }
        let snapshot = state.withLock { $0 }
        guard includingStopped || snapshot.monitoring else { return false }

        return autoreleasepool {
            let time = DispatchTime.now().uptimeNanoseconds
            let persistentUsage = persistent.map(footprint)
            let zero = Array(repeating: Bytes(), count: 4)
            let scanUsage = snapshot.scratch.isEmpty ? zero : snapshot.scratch[0].map(footprint)
            let registryUsage = snapshot.scratch.count < 2 ? zero : snapshot.scratch[1].map(footprint)
            var otherUsage = snapshot.otherUsage
            if verifyDirectories || snapshot.samples.count % 10 == 0 {
                otherUsage = otherDirectories.map { directory($0, recursive: true) }
            }
            let spoolUsage = directory(spool, recursive: false)
            var info = statfs()
            let available: Int64
            if statfs(spool, &info) == 0 {
                available = Int64(info.f_bavail) * Int64(info.f_bsize)
            } else {
                let code = errno
                state.withLock { state in
                    if state.failedStat == nil { state.failedStat = code }
                }
                available = -1
            }
            // PackBuffer is in memory. Its exact payload high water is carried
            // separately from disk allocation measured at these samples.
            let persistentTotal = persistentUsage.reduce(Bytes()) { $0 + $1 }
            let scanTotal = scanUsage.reduce(Bytes()) { $0 + $1 }
            let registryTotal = registryUsage.reduce(Bytes()) { $0 + $1 }
            var resources = persistentUsage
            resources.append(contentsOf: scanUsage)
            resources.append(contentsOf: registryUsage)
            resources.append(spoolUsage)
            resources.append(Bytes())
            resources.append(contentsOf: otherUsage)
            resources.append(persistentTotal)
            resources.append(scanTotal + registryTotal)
            let payload = currentPackPayload.withLock { $0 }
            let duration = DispatchTime.now().uptimeNanoseconds - time
            let sample = Sample(time: time, duration: duration, bytes: resources,
                                volumeAvailable: available, packPayloadBytes: payload)
            let capturedOtherUsage = otherUsage
            state.withLock { state in
                state.otherUsage = capturedOtherUsage
                state.samples.append(sample)
            }
            return true
        }
    }

    func report(run: String, packPayloadBytes: Int, spoolPayloadBytes: Int64,
                emit: (String, [String: Any]) -> Void) {
        let snapshot = state.withLock { $0 }
        let samples = snapshot.samples
        let intervalStart = snapshot.intervalStart
        let intervalEnd = snapshot.intervalEnd
        guard let first = samples.first, let last = samples.last else { return }
        var peaks = [Bytes](repeating: Bytes(), count: Self.resources.count)
        for sample in samples {
            autoreleasepool {
                let fields = Dictionary(uniqueKeysWithValues: zip(Self.resources, sample.bytes.map(\.json)))
                emit("V3PERF_DISK_SAMPLE", [
                    "run": run, "timestampNanoseconds": sample.time, "durationNanoseconds": sample.duration,
                    "bytes": fields, "volumeAvailableBytes": sample.volumeAvailable, "packPayloadBytes": sample.packPayloadBytes,
                ])
                for index in peaks.indices { peaks[index].includePeak(sample.bytes[index]) }
            }
        }
        let intervals = zip(samples, samples.dropFirst()).map { $1.time - $0.time }
        let sorted = intervals.sorted()
        let allGaps = intervals + [first.time - intervalStart, intervalEnd - last.time]
        let duration = intervalEnd - intervalStart
        let covered = allGaps.reduce(UInt64(0)) { $0 + min($1, Self.intervalNanoseconds) }
        let p95 = sorted.isEmpty ? 0 : sorted[(sorted.count * 95 + 99) / 100 - 1]
        let million = 1_000_000.0
        var resources: [String: [String: [String: Int64]]] = [:]
        for (index, resource) in Self.resources.enumerated() {
            let final = last.bytes[index].json
            resources[resource] = ["current": final, "peak": peaks[index].json, "end": final]
        }
        emit("V3PERF_DISK", [
            "run": run, "nominalIntervalMilliseconds": Self.intervalNanoseconds / 1_000_000,
            "actualSampleCount": samples.count,
            "monitoringStartTime": intervalStart, "monitoringEndTime": intervalEnd,
            "maxObservedIntervalMilliseconds": Double(allGaps.max() ?? 0) / million,
            "averageObservedIntervalMilliseconds": intervals.isEmpty ? 0.0 :
                Double(intervals.reduce(0, +)) / Double(intervals.count) / million,
            "p95ObservedIntervalMilliseconds": Double(p95) / million,
            "maxSampleDurationMilliseconds": Double(samples.map(\.duration).max() ?? 0) / million,
            "samplingCoverage": duration == 0 ? 0 : Double(covered) / Double(duration),
            "errno": snapshot.failedStat.map { $0 as Any } ?? NSNull(),
            "resources": resources,
            "volumeGrowthBytes": max(0, first.volumeAvailable - (samples.map(\.volumeAvailable).min() ?? first.volumeAvailable)),
            "packPayloadBytes": packPayloadBytes, "packPayloadEndBytes": last.packPayloadBytes,
            "spoolPayloadBytes": spoolPayloadBytes,
        ])
    }
}
