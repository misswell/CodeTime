import Darwin
import Foundation

/// The online updater is a separate, non-sandboxed helper application. Before
/// exchanging the installed app, it obtains the same exclusive lifecycle lock
/// used by migrations and therefore proves that no UI or LaunchAgent process
/// can still be writing data.
public final class TemvraUpdateLifecycleLock {
    private let path: String
    private var descriptor: Int32 = -1

    public init(path: URL) {
        self.path = path.path
    }

    public func acquire(timeout: TimeInterval) throws {
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fd = open(path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH)
        guard fd >= 0 else {
            throw TemvraUpdateError.lifecycleBusy
        }

        let deadline = Date().addingTimeInterval(timeout)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            if Date() >= deadline {
                close(fd)
                throw TemvraUpdateError.lifecycleBusy
            }
            usleep(100_000)
        }
        descriptor = fd
    }

    public func release() {
        guard descriptor >= 0 else { return }
        flock(descriptor, LOCK_UN)
        close(descriptor)
        descriptor = -1
    }

    deinit {
        release()
    }
}
