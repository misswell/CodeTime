import AppKit
import Darwin
import Foundation
import OnlineUpdate

private enum UpdaterError: LocalizedError {
    // The detail names the rejected check so that a failed hand-off can be
    // diagnosed from the log. It only ever holds local paths.
    case invalidArguments(String)

    var errorDescription: String? {
        switch self {
        case .invalidArguments(let detail):
            return "在线更新安装器收到无效参数：\(detail)"
        }
    }
}

private struct UpdaterArguments {
    let parentPID: pid_t
    let sourceApplication: URL
    let destinationApplication: URL
    let version: String
    let workspace: URL
    let failureMarker: URL
    let lifecycleLock: URL
    let updateRequest: URL

    init() throws {
        let values = CommandLine.arguments
        if values.count == 1 {
            // LaunchServices starts the updater on behalf of the sandboxed
            // client without its arguments, so the job comes from the file the
            // client left next to the lifecycle lock.
            let jobFile = TemvraUpdateJob.file(
                inLifecycleDir: TemvraUpdateJob.clientLifecycleDir()
            )
            let job: TemvraUpdateJob
            do {
                job = try TemvraUpdateJob.read(from: jobFile)
            } catch {
                throw UpdaterError.invalidArguments(error.localizedDescription)
            }
            try? FileManager.default.removeItem(at: jobFile)
            parentPID = job.parentPID
            sourceApplication = job.sourceApplication.standardizedFileURL
            destinationApplication = job.destinationApplication.standardizedFileURL
            version = job.version
            workspace = job.workspace.standardizedFileURL
            failureMarker = job.failureMarker.standardizedFileURL
            lifecycleLock = job.lifecycleLock.standardizedFileURL
            updateRequest = job.updateRequest.standardizedFileURL
            return
        }
        guard values.count == 9,
              let parentPID = pid_t(values[1]),
              parentPID > 0 else {
            throw UpdaterError.invalidArguments(
                "expected 8 arguments, received \(max(values.count - 1, 0))"
            )
        }

        self.parentPID = parentPID
        sourceApplication = URL(fileURLWithPath: values[2]).standardizedFileURL
        destinationApplication = URL(fileURLWithPath: values[3]).standardizedFileURL
        version = values[4]
        workspace = URL(fileURLWithPath: values[5]).standardizedFileURL
        failureMarker = URL(fileURLWithPath: values[6]).standardizedFileURL
        lifecycleLock = URL(fileURLWithPath: values[7]).standardizedFileURL
        updateRequest = URL(fileURLWithPath: values[8]).standardizedFileURL
    }

    func validatePaths() throws {
        // The sandbox quarantines everything the client writes and the system
        // refuses to launch such a copy, so the updater always runs from the
        // installed bundle it is about to replace.
        let executable = Bundle.main.executableURL
            ?? URL(fileURLWithPath: CommandLine.arguments[0])
        let expectedUpdater = TemvraUpdateIdentity.updaterApp(in: destinationApplication)
            .appendingPathComponent("Contents/MacOS", isDirectory: true)
        let expectedSource = workspace
            .appendingPathComponent("package", isDirectory: true)
            .appendingPathComponent("Temvra.app", isDirectory: true)
        let destinationParent = destinationApplication.deletingLastPathComponent()

        var rejected: [String] = []
        if !workspace.lastPathComponent.hasPrefix("Temvra-update-") {
            rejected.append("workspace name")
        }
        if sourceApplication != expectedSource {
            // URL standardization only yields the directory form of a path
            // that this process can see, so the file system answer is logged.
            var information = stat()
            let visible = lstat(sourceApplication.path, &information) == 0
                ? "is a directory" : "lstat errno \(errno)"
            rejected.append(
                "source \(sourceApplication.path) \(visible), expected \(expectedSource.path)"
            )
        }
        // Bundle, LaunchServices and the client disagree on the `/private`
        // prefix and on the trailing slash of a directory, so both sides go
        // through the same normalization.
        if Self.directoryPath(executable.deletingLastPathComponent())
            != Self.directoryPath(expectedUpdater) {
            rejected.append("updater \(executable.path)")
        }
        if destinationApplication.pathExtension != "app" {
            rejected.append("destination extension")
        }
        if destinationApplication.path.hasPrefix(workspace.path + "/") {
            rejected.append("destination inside workspace")
        }
        if destinationApplication.path.contains("/AppTranslocation/") {
            rejected.append("translocated destination")
        }
        if destinationApplication.resolvingSymlinksInPath() != destinationApplication {
            rejected.append("symbolic links in destination")
        }
        if !FileManager.default.isWritableFile(atPath: destinationParent.path) {
            rejected.append("unwritable \(destinationParent.path)")
        }
        guard rejected.isEmpty else {
            throw UpdaterError.invalidArguments(rejected.joined(separator: "; "))
        }
    }

    private static func directoryPath(_ url: URL) -> String {
        URL(fileURLWithPath: url.path).standardizedFileURL.path
    }
}

private let logQueue = DispatchQueue(label: "com.codetime.app.updater.log")

private func appendLog(_ message: String, to url: URL) {
    logQueue.sync {
        let line = "[\(ISO8601DateFormatter().string(from: Date()))] \(message)\n"
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if !FileManager.default.fileExists(atPath: url.path) {
            try? Data(line.utf8).write(to: url, options: .atomic)
            return
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(line.utf8))
    }
}

private func processIsAlive(_ pid: pid_t) -> Bool {
    kill(pid, 0) == 0 || errno == EPERM
}

private func waitForParent(_ pid: pid_t, timeout: TimeInterval = 45) throws {
    let deadline = Date().addingTimeInterval(timeout)
    while processIsAlive(pid) {
        guard Date() < deadline else {
            throw TemvraUpdateError.parentRunning
        }
        Thread.sleep(forTimeInterval: 0.1)
    }
}

private func waitForApplication(
    at applicationURL: URL,
    excluding existingPIDs: Set<pid_t>
) throws -> pid_t {
    for _ in 0..<200 {
        if let running = NSRunningApplication
            .runningApplications(withBundleIdentifier: TemvraUpdateIdentity.bundleIdentifier)
            .first(where: {
                !existingPIDs.contains($0.processIdentifier)
                    && !$0.isTerminated
                    && $0.bundleURL?.standardizedFileURL == applicationURL.standardizedFileURL
            }) {
            return running.processIdentifier
        }
        usleep(100_000)
    }
    throw TemvraUpdateError.launchFailed
}

private func launchAndVerify(_ applicationURL: URL) throws {
    let existingPIDs = Set(
        NSRunningApplication.runningApplications(
            withBundleIdentifier: TemvraUpdateIdentity.bundleIdentifier
        ).map(\.processIdentifier)
    )
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.createsNewApplicationInstance = true
    configuration.activates = false

    var launchError: Error?
    var launched: NSRunningApplication?
    let semaphore = DispatchSemaphore(value: 0)
    NSWorkspace.shared.openApplication(
        at: applicationURL,
        configuration: configuration
    ) { application, error in
        launched = application
        launchError = error
        semaphore.signal()
    }

    let deadline = Date().addingTimeInterval(20)
    while semaphore.wait(timeout: .now()) != .success && Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }
    if let launchError {
        throw launchError
    }
    guard let launched,
          !launched.isTerminated,
          launched.bundleURL?.standardizedFileURL == applicationURL.standardizedFileURL else {
        launched?.terminate()
        throw TemvraUpdateError.launchFailed
    }

    let pid = try waitForApplication(at: applicationURL, excluding: existingPIDs)
    let observationEnd = Date().addingTimeInterval(2)
    while Date() < observationEnd {
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        if let running = NSRunningApplication(processIdentifier: pid),
           running.isTerminated {
            throw TemvraUpdateError.launchFailed
        }
    }

    // The UI process is sandboxed. The non-sandboxed updater owns the
    // post-launch service restart, after the replacement app has consumed the
    // update marker and before the old backup is released.
    let restart = Process()
    restart.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    restart.arguments = ["kickstart", "-k", "gui/\(getuid())/com.codetime.agent"]
    restart.standardOutput = FileHandle.nullDevice
    restart.standardError = FileHandle.nullDevice
    do {
        try restart.run()
        restart.waitUntilExit()
    } catch {}
}

private func runUpdater() {
    let arguments: UpdaterArguments
    var workspace: URL?
    var failureMarker: URL?
    var destination: URL?
    var previousVersion: String?
    var parentExited = false
    var stableLog: URL?

    do {
        arguments = try UpdaterArguments()
        try arguments.validatePaths()
        workspace = arguments.workspace
        failureMarker = arguments.failureMarker
        destination = arguments.destinationApplication

        let logURL = arguments.failureMarker
            .deletingLastPathComponent()
            .appendingPathComponent("online-update.log")
        stableLog = logURL
        appendLog("updater launched for version \(arguments.version)", to: logURL)

        try waitForParent(arguments.parentPID)
        parentExited = true

        let lifecycleLock = TemvraUpdateLifecycleLock(path: arguments.lifecycleLock)
        try lifecycleLock.acquire(timeout: 60)
        defer { lifecycleLock.release() }

        // Other Temvra processes must be gone before the bundle is replaced.
        try TemvraUpdateProcesses.waitForOthers(
            bundleIdentifier: TemvraUpdateIdentity.bundleIdentifier,
            excluding: arguments.parentPID
        )

        let currentInfo = try TemvraUpdatePackage.info(at: arguments.destinationApplication)
        guard let currentVersion = currentInfo["TemvraReleaseVersion"] as? String,
              let current = TemvraUpdateVersion(currentVersion),
              let next = TemvraUpdateVersion(arguments.version),
              next > current else {
            throw TemvraUpdateError.invalidApplication
        }
        previousVersion = currentVersion

        let teamIdentifier = try TemvraUpdatePackage.teamIdentifier(
            of: arguments.destinationApplication
        )
        try TemvraUpdatePackage.validate(
            arguments.sourceApplication,
            version: arguments.version,
            expectedTeamIdentifier: teamIdentifier
        )

        try TemvraUpdateInstallation.install(
            source: arguments.sourceApplication,
            destination: arguments.destinationApplication,
            validate: { incoming in
                try TemvraUpdatePackage.validate(
                    incoming,
                    version: arguments.version,
                    expectedTeamIdentifier: teamIdentifier,
                    performSystemTrustAssessment: false
                )
            },
            beforeLaunch: {
                lifecycleLock.release()
            },
            launch: launchAndVerify,
            rollbackLaunch: { _ in },
            prepare: { incoming in
                try TemvraUpdatePackage.clearQuarantine(at: incoming)
            }
        )

        try? FileManager.default.removeItem(at: arguments.failureMarker)
        appendLog(
            "online update installed and launched: \(arguments.destinationApplication.path)",
            to: logURL
        )
    } catch {
        if let failureMarker {
            try? FileManager.default.createDirectory(
                at: failureMarker.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let marker: String
            if case TemvraUpdateError.rollbackFailed(let backup) = error {
                marker = "backup:\(backup)"
            } else {
                marker = "failed"
            }
            try? Data(marker.utf8).write(to: failureMarker, options: .atomic)
        }
        appendLog(
            "online update failed: \(error.localizedDescription)",
            to: stableLog ?? failureFallbackLog()
        )

        if let destination,
           let previousVersion,
           parentExited,
           FileManager.default.fileExists(atPath: destination.path),
           (try? TemvraUpdatePackage.info(at: destination)["TemvraReleaseVersion"] as? String)
               == previousVersion,
           !NSRunningApplication.runningApplications(
               withBundleIdentifier: TemvraUpdateIdentity.bundleIdentifier
           ).contains(where: { !$0.isTerminated }) {
            try? launchAndVerify(destination)
        }
    }

    if let workspace {
        try? FileManager.default.removeItem(at: workspace)
    }
}

private func failureFallbackLog() -> URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("CodeTime/online-update.log")
}

private final class UpdaterDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        runUpdater()
        NSApplication.shared.terminate(nil)
    }
}

let application = NSApplication.shared
private let delegate = UpdaterDelegate()
application.delegate = delegate
application.setActivationPolicy(.prohibited)
application.run()
