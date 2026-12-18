import Foundation

public enum CloudProviderIOError: LocalizedError, CustomNSError, Sendable, Equatable {
    case timedOut(seconds: Double)

    public static var errorDomain: String { "CloudProviderIOErrorDomain" }
    public var errorCode: Int { 512 }

    public var errorDescription: String? {
        switch self {
        case .timedOut(let seconds):
            let value = String(format: "%.1f", seconds)
            return "底层存储操作在 \(value) 秒内未响应"
        }
    }
}

/// Runs blocking FileProvider, NSFileCoordinator and local filesystem work
/// outside Swift's cooperative concurrency pool.
///
/// Foundation exposes synchronous methods (`URL.resourceValues`,
/// `NSFileCoordinator`, `FileManager`) that perform synchronous XPC into
/// FileProvider. A stalled provider can block the calling thread indefinitely.
/// Running several of those calls directly in Tasks exhausts the cooperative
/// pool and freezes logging, scheduling, UI updates and cancellation. Bounded
/// queues keep the process responsive while still allowing a small amount of
/// useful concurrency.
public enum CloudProviderIO {
    public enum Lane: Sendable {
        case providerMetadata
        case providerEviction
        case fileCoordination
        case localFilesystem
        case systemMetadata
    }

    /// Cooperative cancellation shared between a timeout/cancelled caller and
    /// a blocking walk running on one of the dedicated IO queues. The walk can
    /// check it between entries and stop instead of occupying a queue slot.
    public final class CancellationToken: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        public var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        fileprivate func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }
    }

    public static let metadataConcurrency = 2
    public static let evictionConcurrency = 1
    public static let fileConcurrency = 4
    public static let localFilesystemConcurrency = 2
    public static let systemMetadataConcurrency = 1
    public static let defaultMetadataTimeout: TimeInterval = 10
    public static let defaultEvictionTimeout: TimeInterval = 10
    public static let defaultFileTimeout: TimeInterval = 120
    public static let defaultLocalFilesystemTimeout: TimeInterval = 30
    public static let defaultSystemMetadataTimeout: TimeInterval = 5

    private static let metadataQueue = makeQueue(
        name: "com.codetime.icloud-provider-metadata",
        concurrency: metadataConcurrency
    )
    private static let evictionQueue = makeQueue(
        name: "com.codetime.icloud-provider-eviction",
        concurrency: evictionConcurrency
    )
    private static let fileQueue = makeQueue(
        name: "com.codetime.icloud-provider-files",
        concurrency: fileConcurrency
    )
    private static let localFilesystemQueue = makeQueue(
        name: "com.codetime.local-filesystem-io",
        concurrency: localFilesystemConcurrency
    )
    private static let systemMetadataQueue = makeQueue(
        name: "com.codetime.system-metadata",
        concurrency: systemMetadataConcurrency
    )
    private static let evictionGate = EvictionLaneGate()

    public static func run<Value: Sendable>(
        lane: Lane,
        timeout: TimeInterval? = nil,
        _ work: @escaping @Sendable () throws -> Value
    ) async throws -> Value {
        try await runCancellable(lane: lane, timeout: timeout) { _ in
            try work()
        }
    }

    public static func runCancellable<Value: Sendable>(
        lane: Lane,
        timeout: TimeInterval? = nil,
        _ work: @escaping @Sendable (CancellationToken) throws -> Value
    ) async throws -> Value {
        try await runCancellableInternal(
            lane: lane,
            timeout: timeout,
            onOperationFinished: nil,
            work
        )
    }

    /// Runs at most one provider eviction. If the provider has not returned
    /// from an earlier eviction, new requests are dropped instead of occupying
    /// the shared metadata or file-coordination queues. The gate is released
    /// only when the blocking operation actually exits.
    public static func runEvictionIfAvailable<Value: Sendable>(
        timeout: TimeInterval? = nil,
        _ work: @escaping @Sendable () throws -> Value
    ) async throws -> Value? {
        guard evictionGate.tryAcquire() else { return nil }
        do {
            return try await runCancellableInternal(
                lane: .providerEviction,
                timeout: timeout,
                onOperationFinished: { evictionGate.release() }
            ) { _ in
                try work()
            }
        } catch let error as CloudProviderIOError {
            if case .timedOut = error {
                evictionGate.stall()
            }
            throw error
        }
    }

    static func resetEvictionGateForTesting() {
        evictionGate.reset()
    }

    private static func runCancellableInternal<Value: Sendable>(
        lane: Lane,
        timeout: TimeInterval?,
        onOperationFinished: (@Sendable () -> Void)?,
        _ work: @escaping @Sendable (CancellationToken) throws -> Value
    ) async throws -> Value {
        let effectiveTimeout = max(0.001, timeout ?? defaultTimeout(for: lane))
        let queue = queue(for: lane)
        let token = CancellationToken()
        let gate = CompletionGate<Value>()
        gate.install(token)
        let finished = OnceAction(onOperationFinished)

        return try await withTaskCancellationHandler {
            if Task.isCancelled {
                finished.run()
                throw CancellationError()
            }
            return try await withCheckedThrowingContinuation { continuation in
                guard gate.attach(continuation) else {
                    finished.run()
                    return
                }

                let operation = BlockingWorkOperation(
                    gate: gate,
                    token: token,
                    work: work
                )
                guard gate.install(operation) else {
                    finished.run()
                    return
                }
                operation.completionBlock = {
                    finished.run()
                }
                queue.addOperation(operation)

                let timer = DispatchWorkItem {
                    gate.finish(.failure(CloudProviderIOError.timedOut(seconds: effectiveTimeout)))
                }
                if gate.install(timer) {
                    DispatchQueue.global(qos: .utility).asyncAfter(
                        deadline: .now() + effectiveTimeout,
                        execute: timer
                    )
                }
            }
        } onCancel: {
            gate.finish(.failure(CancellationError()))
        }
    }

    private static func defaultTimeout(for lane: Lane) -> TimeInterval {
        switch lane {
        case .providerMetadata:
            return defaultMetadataTimeout
        case .providerEviction:
            return defaultEvictionTimeout
        case .fileCoordination:
            return defaultFileTimeout
        case .localFilesystem:
            return defaultLocalFilesystemTimeout
        case .systemMetadata:
            return defaultSystemMetadataTimeout
        }
    }

    private static func queue(for lane: Lane) -> OperationQueue {
        switch lane {
        case .providerMetadata:
            return metadataQueue
        case .providerEviction:
            return evictionQueue
        case .fileCoordination:
            return fileQueue
        case .localFilesystem:
            return localFilesystemQueue
        case .systemMetadata:
            return systemMetadataQueue
        }
    }

    private static func makeQueue(name: String, concurrency: Int) -> OperationQueue {
        let queue = OperationQueue()
        queue.name = name
        queue.maxConcurrentOperationCount = concurrency
        queue.qualityOfService = .utility
        return queue
    }
}

private final class EvictionLaneGate: @unchecked Sendable {
    private let lock = NSLock()
    private var inFlight = false
    private var cooldownUntil: Date?
    private let cooldown: TimeInterval = 60

    func tryAcquire() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if inFlight { return false }
        if let cooldownUntil, Date() < cooldownUntil { return false }
        inFlight = true
        return true
    }

    func release() {
        lock.lock()
        inFlight = false
        lock.unlock()
    }

    func stall() {
        lock.lock()
        cooldownUntil = Date().addingTimeInterval(cooldown)
        lock.unlock()
    }

    func reset() {
        lock.lock()
        inFlight = false
        cooldownUntil = nil
        lock.unlock()
    }
}

private final class OnceAction: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (@Sendable () -> Void)?

    init(_ action: (@Sendable () -> Void)?) {
        self.action = action
    }

    func run() {
        lock.lock()
        let action = self.action
        self.action = nil
        lock.unlock()
        action?()
    }
}

private final class BlockingWorkOperation<Value: Sendable>: Operation, @unchecked Sendable {
    private let gate: CompletionGate<Value>
    private let token: CloudProviderIO.CancellationToken
    private let work: @Sendable (CloudProviderIO.CancellationToken) throws -> Value

    init(
        gate: CompletionGate<Value>,
        token: CloudProviderIO.CancellationToken,
        work: @escaping @Sendable (CloudProviderIO.CancellationToken) throws -> Value
    ) {
        self.gate = gate
        self.token = token
        self.work = work
    }

    override func main() {
        guard !isCancelled, !gate.isFinished, !token.isCancelled else { return }
        autoreleasepool {
            do {
                gate.finish(.success(try work(token)))
            } catch {
                gate.finish(.failure(error))
            }
        }
    }
}

private final class CompletionGate<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    private var result: Result<Value, Error>?
    private var operation: Operation?
    private var timer: DispatchWorkItem?
    private var token: CloudProviderIO.CancellationToken?
    private var finished = false

    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }

    /// Returns false when cancellation or timeout already completed the gate.
    func attach(_ continuation: CheckedContinuation<Value, Error>) -> Bool {
        let early: Result<Value, Error>?
        lock.lock()
        if finished {
            early = result
        } else {
            self.continuation = continuation
            early = nil
        }
        lock.unlock()
        if let early {
            continuation.resume(with: early)
            return false
        }
        return true
    }

    func install(_ operation: Operation) -> Bool {
        lock.lock()
        if finished {
            lock.unlock()
            operation.cancel()
            return false
        }
        self.operation = operation
        lock.unlock()
        return true
    }

    func install(_ token: CloudProviderIO.CancellationToken) {
        lock.lock()
        self.token = token
        lock.unlock()
    }

    func install(_ timer: DispatchWorkItem) -> Bool {
        lock.lock()
        if finished {
            lock.unlock()
            timer.cancel()
            return false
        }
        self.timer = timer
        lock.unlock()
        return true
    }

    func finish(_ result: Result<Value, Error>) {
        var continuation: CheckedContinuation<Value, Error>?
        var operation: Operation?
        var timer: DispatchWorkItem?
        var token: CloudProviderIO.CancellationToken?

        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        self.result = result
        continuation = self.continuation
        self.continuation = nil
        operation = self.operation
        self.operation = nil
        timer = self.timer
        self.timer = nil
        token = self.token
        self.token = nil
        lock.unlock()

        operation?.cancel()
        timer?.cancel()
        token?.cancel()
        continuation?.resume(with: result)
    }
}
