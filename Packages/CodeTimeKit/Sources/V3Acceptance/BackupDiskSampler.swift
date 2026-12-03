import Darwin
import Foundation
import os

/// The timing and footprint evidence for one benchmark backup. Sampling runs on
/// a dedicated thread and uses fixed paths and flat spool stat calls.
final class BackupDiskSampler: @unchecked Sendable {
    static let intervalNanoseconds: UInt64 = 100_000_000
    private static let samplingIntervalNanoseconds = intervalNanoseconds / 4
    private static let samplingLaneCount = 2
    private static let secondaryLaneOffsetNanoseconds = samplingIntervalNanoseconds / 2
    private static let policyComputationNanoseconds: UInt64 = 20_000_000
    private static let policyConstraintNanoseconds: UInt64 = samplingIntervalNanoseconds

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
        var lane: Int?
        var time: UInt64
        var duration: UInt64
        var bytes: [Bytes]
        var volumeAvailable: Int64
        var packPayloadBytes: Int
    }

    private struct PolicyCall {
        var policy: String
        var applied = false
        var kernReturn: Int32?
        var importance: Int32?

        var json: [String: Any] {
            var value: [String: Any] = [
                "policy": policy,
                "applied": applied,
                "kernReturn": kernReturn.map { $0 as Any } ?? NSNull(),
            ]
            if let importance { value["importance"] = importance }
            return value
        }
    }

    private struct SchedulingPolicyEvidence {
        var lane: Int
        var deadlineOffsetNanoseconds: UInt64
        var timeConstraint = PolicyCall(policy: "THREAD_TIME_CONSTRAINT_POLICY")
        var precedenceFallback: PolicyCall?
        var selectedPolicy: String?
        var timebaseResult: Int32 = KERN_INVALID_ARGUMENT
        var timebaseNumerator: UInt32 = 0
        var timebaseDenominator: UInt32 = 0
        var periodNanoseconds: UInt64 = samplingIntervalNanoseconds
        var periodMachTicks: UInt32 = 0
        var computationNanoseconds: UInt64 = policyComputationNanoseconds
        var computationMachTicks: UInt32 = 0
        var constraintNanoseconds: UInt64 = policyConstraintNanoseconds
        var constraintMachTicks: UInt32 = 0
        var qualityOfService = "userInteractive"
        var threadPriority = 1.0

        var json: [String: Any] {
            [
                "selectedPolicy": selectedPolicy.map { $0 as Any } ?? NSNull(),
                "lane": lane,
                "deadlineOffsetNanoseconds": deadlineOffsetNanoseconds,
                "timeConstraint": timeConstraint.json,
                "precedenceFallback": precedenceFallback?.json ?? NSNull(),
                "timebaseResult": timebaseResult,
                "timebaseNumerator": timebaseNumerator,
                "timebaseDenominator": timebaseDenominator,
                "periodNanoseconds": periodNanoseconds,
                "periodMachTicks": periodMachTicks,
                "computationNanoseconds": computationNanoseconds,
                "computationMachTicks": computationMachTicks,
                "constraintNanoseconds": constraintNanoseconds,
                "constraintMachTicks": constraintMachTicks,
                "preemptible": false,
                "qualityOfService": qualityOfService,
                "threadPriority": threadPriority,
            ]
        }
    }

    private struct LaneStallInjection {
        var lane = 0
        var afterSamples = 0
        var durationNanoseconds: UInt64 = 0
        var remainingUses = 0
    }

    private struct State {
        var scratch: [[String]] = []
        var monitoring = false
        var samples: [Sample] = []
        var intervalStart: UInt64 = 0
        var intervalEnd: UInt64 = 0
        var failedStat: Int32?
        var schedulingPolicies: [Int: SchedulingPolicyEvidence] = [:]
        var otherUsage = [Bytes](repeating: Bytes(), count: 3)
    }

    private struct CaptureContext {
        var scratch: [[String]]
        var verifyOtherUsage: Bool
        var otherUsage: [Bytes]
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
    private var samplers: [Thread] = []
    private let finished = DispatchGroup()
    private let laneStallInjection = OSAllocatedUnfairLock(initialState: LaneStallInjection())
    private let currentPackPayload = OSAllocatedUnfairLock(initialState: 0)
    private let lastSampleTimestamp = OSAllocatedUnfairLock(initialState: UInt64(0))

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

    func injectStressLaneStall(lane: Int, afterSamples: Int, durationNanoseconds: UInt64) {
        laneStallInjection.withLock { injection in
            injection = LaneStallInjection(
                lane: lane,
                afterSamples: afterSamples,
                durationNanoseconds: durationNanoseconds,
                remainingUses: 1
            )
        }
    }

    func start() {
        state.withLock { state in
            state.monitoring = true
            state.intervalStart = DispatchTime.now().uptimeNanoseconds
        }
        _ = capture(verifyDirectories: true)
        var timebase = mach_timebase_info_data_t()
        let timebaseResult = mach_timebase_info(&timebase)
        // Hosted runners quantize wakeups around the requested deadline.
        // Sampling four times per required interval avoids accepting a long
        // unsampled window while preserving the 100 ms evidence cadence
        // and all existing coverage checks.
        let period = Self.machTicks(
            nanoseconds: Self.samplingIntervalNanoseconds,
            numerator: timebase.numer,
            denominator: timebase.denom
        ) ?? 0
        let startTime = mach_absolute_time()
        let secondaryOffset = Self.machTicks(
            nanoseconds: Self.secondaryLaneOffsetNanoseconds,
            numerator: timebase.numer,
            denominator: timebase.denom
        ) ?? 0
        samplers = (0..<Self.samplingLaneCount).map { lane in
            let deadlineOffset = lane == 0 ? period : secondaryOffset
            let firstDeadline = startTime + deadlineOffset
            let sampler = Thread { [self] in
                applySchedulingPolicy(
                    lane: lane,
                    deadlineOffsetNanoseconds: lane == 0
                        ? Self.samplingIntervalNanoseconds : Self.secondaryLaneOffsetNanoseconds,
                    timebaseResult: timebaseResult,
                    timebaseNumerator: timebase.numer,
                    timebaseDenominator: timebase.denom,
                    periodMachTicks: period
                )
                sampleUntilStopped(
                    lane: lane,
                    firstDeadline: firstDeadline,
                    period: period
                )
            }
            sampler.name = "CodeTime V3 disk measurement lane \(lane)"
            sampler.qualityOfService = .userInteractive
            sampler.threadPriority = 1
            finished.enter()
            return sampler
        }
        samplers.forEach { $0.start() }
    }

    private static func machTicks(
        nanoseconds: UInt64,
        numerator: UInt32,
        denominator: UInt32
    ) -> UInt64? {
        guard numerator > 0, denominator > 0 else { return nil }
        let (scaled, scaledOverflow) = nanoseconds.multipliedReportingOverflow(
            by: UInt64(denominator)
        )
        guard !scaledOverflow else { return nil }
        let (rounded, roundedOverflow) = scaled.addingReportingOverflow(UInt64(numerator) - 1)
        guard !roundedOverflow else { return nil }
        return rounded / UInt64(numerator)
    }

    private func applySchedulingPolicy(
        lane: Int,
        deadlineOffsetNanoseconds: UInt64,
        timebaseResult: Int32,
        timebaseNumerator: UInt32,
        timebaseDenominator: UInt32,
        periodMachTicks: UInt64
    ) {
        var evidence = SchedulingPolicyEvidence(
            lane: lane,
            deadlineOffsetNanoseconds: deadlineOffsetNanoseconds
        )
        evidence.timebaseResult = timebaseResult
        evidence.timebaseNumerator = timebaseNumerator
        evidence.timebaseDenominator = timebaseDenominator
        evidence.threadPriority = Thread.current.threadPriority

        let computation = Self.machTicks(
            nanoseconds: Self.policyComputationNanoseconds,
            numerator: timebaseNumerator,
            denominator: timebaseDenominator
        )
        let constraint = Self.machTicks(
            nanoseconds: Self.policyConstraintNanoseconds,
            numerator: timebaseNumerator,
            denominator: timebaseDenominator
        )

        if timebaseResult == KERN_SUCCESS,
           periodMachTicks > 0, periodMachTicks <= UInt64(UInt32.max),
           let computation, computation > 0, computation <= UInt64(UInt32.max),
           let constraint, constraint > 0, constraint <= UInt64(UInt32.max) {
            evidence.periodMachTicks = UInt32(periodMachTicks)
            evidence.computationMachTicks = UInt32(computation)
            evidence.constraintMachTicks = UInt32(constraint)
            let result = applyTimeConstraintPolicy(
                period: UInt32(periodMachTicks),
                computation: UInt32(computation),
                constraint: UInt32(constraint)
            )
            evidence.timeConstraint.applied = result == KERN_SUCCESS
            evidence.timeConstraint.kernReturn = result
        } else {
            evidence.timeConstraint.kernReturn = KERN_INVALID_ARGUMENT
        }

        if evidence.timeConstraint.applied {
            evidence.selectedPolicy = evidence.timeConstraint.policy
        } else {
            var fallback = PolicyCall(policy: "THREAD_PRECEDENCE_POLICY", importance: 63)
            let result = applyPrecedencePolicy(importance: 63)
            fallback.applied = result == KERN_SUCCESS
            fallback.kernReturn = result
            evidence.precedenceFallback = fallback
            if fallback.applied { evidence.selectedPolicy = fallback.policy }
        }

        let capturedEvidence = evidence
        state.withLock { $0.schedulingPolicies[lane] = capturedEvidence }
    }

    private func applyTimeConstraintPolicy(
        period: UInt32,
        computation: UInt32,
        constraint: UInt32
    ) -> Int32 {
        var policy = thread_time_constraint_policy_data_t(
            period: period,
            computation: computation,
            constraint: constraint,
            preemptible: 0
        )
        let count = mach_msg_type_number_t(
            MemoryLayout<thread_time_constraint_policy_data_t>.size / MemoryLayout<integer_t>.size
        )
        let thread = mach_thread_self()
        defer { mach_port_deallocate(mach_task_self_, thread) }
        return withUnsafeMutablePointer(to: &policy) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                thread_policy_set(
                    thread, thread_policy_flavor_t(THREAD_TIME_CONSTRAINT_POLICY), rebound, count
                )
            }
        }
    }

    private func applyPrecedencePolicy(importance: Int32) -> Int32 {
        var policy = thread_precedence_policy_data_t(importance: importance)
        let count = mach_msg_type_number_t(
            MemoryLayout<thread_precedence_policy_data_t>.size / MemoryLayout<integer_t>.size
        )
        let thread = mach_thread_self()
        defer { mach_port_deallocate(mach_task_self_, thread) }
        return withUnsafeMutablePointer(to: &policy) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                thread_policy_set(
                    thread, thread_policy_flavor_t(THREAD_PRECEDENCE_POLICY), rebound, count
                )
            }
        }
    }

    private func sampleUntilStopped(lane: Int, firstDeadline: UInt64, period: UInt64) {
        defer { finished.leave() }
        var deadline = firstDeadline
        var sampleCount = 0
        while true {
            while mach_absolute_time() < deadline { mach_wait_until(deadline) }
            guard capture(lane: lane) else { return }
            let currentSampleCount = sampleCount
            let shouldStall = laneStallInjection.withLock { injection -> UInt64? in
                guard injection.remainingUses > 0,
                      injection.lane == lane,
                      injection.afterSamples == currentSampleCount else { return nil }
                injection.remainingUses = 0
                return injection.durationNanoseconds
            }
            if let shouldStall { Thread.sleep(forTimeInterval: Double(shouldStall) / 1_000_000_000) }
            sampleCount += 1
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
        samplers = []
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
    private func capture(
        lane: Int? = nil,
        verifyDirectories: Bool = false,
        includingStopped: Bool = false
    ) -> Bool {
        let context = state.withLock { state -> CaptureContext? in
            guard includingStopped || state.monitoring else { return nil }
            return CaptureContext(
                scratch: state.scratch,
                verifyOtherUsage: verifyDirectories || state.samples.count % 10 == 0,
                otherUsage: state.otherUsage
            )
        }
        guard let context else { return false }

        return autoreleasepool {
            let proposedTime = DispatchTime.now().uptimeNanoseconds
            let time = lastSampleTimestamp.withLock { previous in
                let reserved = max(proposedTime, previous &+ 1)
                previous = reserved
                return reserved
            }
            let persistentUsage = persistent.map(footprint)
            let zero = Array(repeating: Bytes(), count: 4)
            let scanUsage = context.scratch.isEmpty ? zero : context.scratch[0].map(footprint)
            let registryUsage = context.scratch.count < 2 ? zero : context.scratch[1].map(footprint)
            var otherUsage = context.otherUsage
            if context.verifyOtherUsage {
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
            let sample = Sample(lane: lane, time: time, duration: duration, bytes: resources,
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
        let samples = snapshot.samples.sorted { $0.time < $1.time }
        let intervalStart = snapshot.intervalStart
        let intervalEnd = snapshot.intervalEnd
        guard let first = samples.first, let last = samples.last else { return }
        var peaks = [Bytes](repeating: Bytes(), count: Self.resources.count)
        for sample in samples {
            autoreleasepool {
                let fields = Dictionary(uniqueKeysWithValues: zip(Self.resources, sample.bytes.map(\.json)))
                emit("V3PERF_DISK_SAMPLE", [
                    "run": run, "lane": sample.lane.map { $0 as Any } ?? NSNull(),
                    "timestampNanoseconds": sample.time, "durationNanoseconds": sample.duration,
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
            "samplingLaneCount": Self.samplingLaneCount,
            "schedulingPolicies": snapshot.schedulingPolicies.keys.sorted().compactMap {
                snapshot.schedulingPolicies[$0]?.json
            },
            "resources": resources,
            "volumeGrowthBytes": max(0, first.volumeAvailable - (samples.map(\.volumeAvailable).min() ?? first.volumeAvailable)),
            "packPayloadBytes": packPayloadBytes, "packPayloadEndBytes": last.packPayloadBytes,
            "spoolPayloadBytes": spoolPayloadBytes,
        ])
    }
}
