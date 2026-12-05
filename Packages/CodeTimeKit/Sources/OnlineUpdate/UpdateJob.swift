import Foundation

/// What the sandboxed client wants the updater to do. LaunchServices starts
/// the updater on behalf of a sandboxed app through CoreServicesUIAgent, which
/// does not forward command line arguments, so the job is also left in a file
/// next to the lifecycle lock.
public struct TemvraUpdateJob: Codable, Equatable, Sendable {
    /// A job that is not picked up promptly belongs to an abandoned attempt.
    public static let maximumAge: TimeInterval = 10 * 60
    public static let fileName = "online-update-job.json"

    public let parentPID: Int32
    public let sourceApplication: URL
    public let destinationApplication: URL
    public let version: String
    public let workspace: URL
    public let failureMarker: URL
    public let lifecycleLock: URL
    public let updateRequest: URL
    public let created: Date

    public init(
        parentPID: Int32,
        sourceApplication: URL,
        destinationApplication: URL,
        version: String,
        workspace: URL,
        failureMarker: URL,
        lifecycleLock: URL,
        updateRequest: URL,
        created: Date = Date()
    ) {
        self.parentPID = parentPID
        self.sourceApplication = sourceApplication
        self.destinationApplication = destinationApplication
        self.version = version
        self.workspace = workspace
        self.failureMarker = failureMarker
        self.lifecycleLock = lifecycleLock
        self.updateRequest = updateRequest
        self.created = created
    }

    public static func file(inLifecycleDir lifecycleDir: URL) -> URL {
        lifecycleDir.appendingPathComponent(fileName)
    }

    /// The App Sandbox moves the client's Application Support directory into
    /// its container. The updater is not sandboxed and sees the real home.
    public static func clientLifecycleDir(
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        home.appendingPathComponent(
            "Library/Containers/\(TemvraUpdateIdentity.bundleIdentifier)/Data/Library/Application Support/.codetime-lifecycle",
            isDirectory: true
        )
    }

    public func write(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }

    /// Reads and validates a job. The caller removes the file once it owns the job.
    public static func read(from url: URL, now: Date = Date()) throws -> TemvraUpdateJob {
        guard let data = try? Data(contentsOf: url) else {
            throw TemvraUpdateError.updateJobUnavailable("no job at \(url.path)")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let job = try? decoder.decode(TemvraUpdateJob.self, from: data),
              job.parentPID > 0 else {
            throw TemvraUpdateError.updateJobUnavailable("unreadable job at \(url.path)")
        }
        let age = now.timeIntervalSince(job.created)
        guard age <= maximumAge else {
            throw TemvraUpdateError.updateJobUnavailable(
                "the job at \(url.path) is \(Int(age)) seconds old"
            )
        }
        return job
    }
}
