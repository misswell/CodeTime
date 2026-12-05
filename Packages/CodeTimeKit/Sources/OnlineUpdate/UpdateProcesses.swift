import AppKit
import Foundation

public enum TemvraUpdateProcesses {
    /// Waits until no application with this bundle identifier is running apart
    /// from `excluding`. LaunchServices keeps reporting a process for a moment
    /// after it is gone, so the parent, whose exit was already confirmed, is not
    /// counted, and the others are given time instead of failing at once.
    public static func waitForOthers(
        bundleIdentifier: String,
        excluding excluded: pid_t,
        timeout: TimeInterval = 10,
        running: (String) -> [pid_t] = { identifier in
            NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
                .filter { !$0.isTerminated }
                .map(\.processIdentifier)
        },
        pause: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
        now: () -> Date = Date.init
    ) throws {
        let deadline = now().addingTimeInterval(timeout)
        repeat {
            if !running(bundleIdentifier).contains(where: { $0 != excluded }) {
                return
            }
            pause(0.1)
        } while now() < deadline
        throw TemvraUpdateError.parentRunning
    }
}
