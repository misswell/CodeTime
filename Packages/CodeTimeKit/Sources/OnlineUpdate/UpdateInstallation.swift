import Darwin
import Foundation

public enum TemvraUpdateInstallation {
    /// Replaces the app on the same volume using an atomic exchange. The previous
    /// complete bundle is retained until the new process has passed launch checks.
    /// `prepare` receives the validated copy before anything is replaced.
    public static func install(
        source: URL,
        destination: URL,
        validate: (URL) throws -> Void,
        beforeLaunch: () throws -> Void,
        launch: (URL) throws -> Void,
        rollbackLaunch: (URL) throws -> Void,
        prepare: (URL) throws -> Void = { _ in }
    ) throws {
        let manager = FileManager.default
        let parent = destination.deletingLastPathComponent()
        let token = UUID().uuidString
        let incoming = parent.appendingPathComponent(".Temvra-update-\(token).app")
        var keepBackup = false
        defer {
            if !keepBackup {
                try? manager.removeItem(at: incoming)
            }
        }

        try manager.copyItem(at: source, to: incoming)
        try validate(incoming)
        try prepare(incoming)
        guard renameatx_np(
            AT_FDCWD,
            incoming.path,
            AT_FDCWD,
            destination.path,
            UInt32(RENAME_SWAP)
        ) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        do {
            try beforeLaunch()
            try launch(destination)
        } catch {
            let launchError = error
            guard renameatx_np(
                AT_FDCWD,
                incoming.path,
                AT_FDCWD,
                destination.path,
                UInt32(RENAME_SWAP)
            ) == 0 else {
                keepBackup = true
                throw TemvraUpdateError.rollbackFailed(incoming.path)
            }
            try? rollbackLaunch(destination)
            throw launchError
        }
    }
}
