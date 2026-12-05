import AppKit
import CodeTimeCore
import Foundation
import OnlineUpdate

@MainActor
final class SoftwareUpdate: ObservableObject {
    static let shared = SoftwareUpdate()

    enum State: Equatable {
        case idle
        case checking
        case current
        case available
        case downloading
        case preparing
        case installing
        case failed
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var release: TemvraUpdateRelease?
    @Published private(set) var errorMessage: String?
    @Published var showUpdate = false

    let currentVersion: String
    private let session: URLSession
    private let applicationURL: URL
    private let failureMarkerURL: URL
    private var operation: Task<Void, Never>?
    private var consumedFailureMarker = false

    var isBusy: Bool {
        [.checking, .downloading, .preparing, .installing].contains(state)
    }

    init(
        session: URLSession = .shared,
        applicationURL: URL = Bundle.main.bundleURL,
        currentVersion: String = TemvraUpdateIdentity.currentReleaseVersion()
    ) {
        self.session = session
        self.applicationURL = applicationURL
        self.currentVersion = currentVersion
        failureMarkerURL = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0]
            .appendingPathComponent("CodeTime/update-failure.txt")
    }

    /// Consumes only a marker left by a previous interrupted update. This never
    /// performs an automatic network request.
    func consumePreviousFailureIfNeeded() {
        guard !consumedFailureMarker else { return }
        consumedFailureMarker = true
        guard let data = try? Data(contentsOf: failureMarkerURL) else { return }
        let value = String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try? FileManager.default.removeItem(at: failureMarkerURL)
        guard !value.isEmpty else { return }

        if value.hasPrefix("backup:") {
            errorMessage = "更新中断，旧版本备份保留在 \(String(value.dropFirst("backup:".count)))"
        } else {
            errorMessage = "上次在线更新未完成，现有 Temvra 安装已保留或已恢复。"
        }
        state = .failed
        showUpdate = true
    }

    func check() {
        guard !isBusy else {
            showUpdate = true
            return
        }
        showUpdate = true
        release = nil
        errorMessage = nil
        state = .checking

        operation = Task { [weak self] in
            guard let self else { return }
            do {
                var request = URLRequest(
                    url: TemvraUpdateIdentity.releasesAPIURL,
                    cachePolicy: .reloadIgnoringLocalCacheData,
                    timeoutInterval: 30
                )
                request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
                request.setValue("Temvra/\(currentVersion)", forHTTPHeaderField: "User-Agent")

                let (data, response) = try await session.data(for: request)
                try Task.checkCancellation()
                guard let response = response as? HTTPURLResponse else {
                    throw TemvraUpdateError.invalidRelease
                }
                guard response.statusCode == 200 else {
                    throw TemvraUpdateError.network(response.statusCode)
                }

                if let candidate = try TemvraUpdateRelease.newestEligible(
                    from: data,
                    currentVersion: currentVersion
                ) {
                    release = candidate
                    state = .available
                } else {
                    state = .current
                }
            } catch {
                if Task.isCancelled {
                    state = .idle
                } else {
                    fail(error)
                }
            }
            operation = nil
        }
    }

    func cancel() {
        guard state != .installing else { return }
        operation?.cancel()
    }

    func downloadAndInstall(
        prepareForInstall: @escaping @MainActor () async throws -> Void,
        cancelPreparation: @escaping @MainActor () -> Void
    ) {
        guard !isBusy, let release else { return }
        state = .downloading
        errorMessage = nil

        operation = Task { [weak self] in
            guard let self else { return }
            let workspace = FileManager.default.temporaryDirectory
                .appendingPathComponent("Temvra-update-\(UUID().uuidString)", isDirectory: true)
            var handedToUpdater = false
            var preparationStarted = false
            defer {
                if !handedToUpdater {
                    try? FileManager.default.removeItem(at: workspace)
                }
                operation = nil
            }

            do {
                try FileManager.default.createDirectory(
                    at: workspace,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                let archive = workspace.appendingPathComponent("update.zip")
                let (temporaryURL, response) = try await session.download(from: release.archiveURL)
                try Task.checkCancellation()
                guard let response = response as? HTTPURLResponse else {
                    throw TemvraUpdateError.invalidRelease
                }
                guard response.statusCode == 200 else {
                    throw TemvraUpdateError.network(response.statusCode)
                }
                let size = try temporaryURL.resourceValues(forKeys: [.fileSizeKey]).fileSize
                guard size == Int(release.archiveSize) else {
                    throw TemvraUpdateError.checksum
                }
                try FileManager.default.moveItem(at: temporaryURL, to: archive)

                state = .preparing
                let packageDirectory = workspace.appendingPathComponent("package", isDirectory: true)
                try FileManager.default.createDirectory(
                    at: packageDirectory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                let validation = Task.detached(priority: .userInitiated) {
                    try TemvraUpdatePackage.unpack(archive, release: release, into: packageDirectory)
                }
                let sourceApplication = try await withTaskCancellationHandler {
                    try await validation.value
                } onCancel: {
                    validation.cancel()
                }
                try Task.checkCancellation()

                let destination = applicationURL.standardizedFileURL
                guard !destination.path.contains("/AppTranslocation/"),
                      destination.resolvingSymlinksInPath() == destination else {
                    throw TemvraUpdateError.cannotInstall
                }

                let teamIdentifier = try TemvraUpdatePackage.teamIdentifier(of: destination)
                try await Task.detached(priority: .userInitiated) {
                    try TemvraUpdatePackage.validate(
                        sourceApplication,
                        version: release.version.description,
                        expectedTeamIdentifier: teamIdentifier,
                        // The app is sandboxed. Stapler and Gatekeeper still run in
                        // the non-sandboxed updater before any bundle is replaced.
                        performSystemTrustAssessment: false
                    )
                }.value

                let currentUpdater = TemvraUpdateIdentity.updaterApp(in: destination)
                guard FileManager.default.isExecutableFile(
                    atPath: TemvraUpdateIdentity.updaterExecutable(in: destination).path
                ),
                Bundle(url: currentUpdater)?.bundleIdentifier
                    == TemvraUpdateIdentity.updaterBundleIdentifier else {
                    throw TemvraUpdateError.helperMissing
                }

                let installerDirectory = workspace.appendingPathComponent("installer", isDirectory: true)
                try FileManager.default.createDirectory(
                    at: installerDirectory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                let copiedUpdater = installerDirectory
                    .appendingPathComponent(TemvraUpdateIdentity.updaterAppName, isDirectory: true)
                try FileManager.default.copyItem(at: currentUpdater, to: copiedUpdater)

                state = .installing
                preparationStarted = true
                try await prepareForInstall()
                try Task.checkCancellation()

                let paths = try AppPaths.standard()
                try await launchUpdater(
                    at: copiedUpdater,
                    arguments: [
                        String(ProcessInfo.processInfo.processIdentifier),
                        sourceApplication.path,
                        destination.path,
                        release.version.description,
                        workspace.path,
                        failureMarkerURL.path,
                        paths.lifecycleLockPath.path,
                        paths.updateRequest.path,
                    ]
                )
                handedToUpdater = true
                await Task.yield()
                NSApplication.shared.terminate(nil)
            } catch {
                if preparationStarted {
                    cancelPreparation()
                }
                if Task.isCancelled {
                    state = .available
                } else {
                    fail(error)
                }
            }
        }
    }

    private func launchUpdater(at updaterApp: URL, arguments: [String]) async throws {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = arguments
        configuration.createsNewApplicationInstance = true
        configuration.activates = false

        let running: NSRunningApplication = try await withCheckedThrowingContinuation { continuation in
            NSWorkspace.shared.openApplication(
                at: updaterApp,
                configuration: configuration
            ) { application, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let application,
                          application.bundleIdentifier == TemvraUpdateIdentity.updaterBundleIdentifier,
                          !application.isTerminated {
                    continuation.resume(returning: application)
                } else {
                    continuation.resume(throwing: TemvraUpdateError.launchFailed)
                }
            }
        }
        guard !running.isTerminated else {
            throw TemvraUpdateError.launchFailed
        }
    }

    private func fail(_ error: Error) {
        errorMessage = error.localizedDescription
        state = .failed
    }
}
