import Foundation
import Darwin

/// Real iCloud container self-test for the signed app.
///
/// This runs inside `CodeTime.app`, so it uses the embedded provisioning profile
/// and the real iCloud entitlements — unlike an unsigned CLI probe. It writes one
/// 2 MiB test file, waits for the provider to confirm the upload, and removes it.
enum ICloudSelfTest {
    static let containerIdentifier = "iCloud.com.codetime.app"

    static func run() {
        Task.detached {
            let code = await execute()
            exit(code)
        }
        dispatchMain()
    }

    private static func execute() async -> Int32 {
        let fm = FileManager.default
        let hasIdentity = fm.ubiquityIdentityToken != nil
        print("ubiquityIdentityToken=\(hasIdentity)")
        guard hasIdentity else {
            print("ICLOUD_SELFTEST_BLOCKED reason=account-token-unavailable")
            return 3
        }
        guard let container = fm.url(forUbiquityContainerIdentifier: containerIdentifier) else {
            let defaultContainer = fm.url(forUbiquityContainerIdentifier: nil) != nil
            print("ICLOUD_SELFTEST_BLOCKED reason=container-unavailable default_container_available=\(defaultContainer)")
            return 3
        }
        print("container=\(container.path)")
        let root = container.appendingPathComponent("Documents/CodeTimeSelfTest-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
        } catch {
            logError("create-directory", error)
            return 3
        }
        defer {
            do { try fm.removeItem(at: root); print("probe_cleanup=removed") }
            catch { print("probe_cleanup=failed detail=\(error.localizedDescription)") }
        }
        let url = root.appendingPathComponent("upload-probe.bin")
        var payload = Data(count: 2 * 1024 * 1024)
        payload.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            if let base = bytes.baseAddress { arc4random_buf(base, bytes.count) }
        }
        var coordinationError: NSError?
        var writeError: Error?
        NSFileCoordinator(filePresenter: nil).coordinate(
            writingItemAt: url, options: .forReplacing, error: &coordinationError
        ) { coordinated in
            do { try payload.write(to: coordinated, options: .atomic) }
            catch { writeError = error }
        }
        if let coordinationError {
            logError("file-coordination", coordinationError)
            return 3
        }
        if let writeError {
            logError("write", writeError)
            return 3
        }
        print("probe=\(url.path) bytes=\(payload.count)")

        let keys: Set<URLResourceKey> = [
            .isUbiquitousItemKey,
            .ubiquitousItemIsUploadedKey,
            .ubiquitousItemUploadingErrorKey,
            .ubiquitousItemDownloadingStatusKey,
        ]
        var uploadedOnce = false
        for attempt in 0..<60 {
            do {
                let values = try URL(fileURLWithPath: url.path).resourceValues(forKeys: keys)
                if let error = values.ubiquitousItemUploadingError {
                    logError("upload-error", error)
                    return 3
                }
                let uploaded = values.isUbiquitousItem == true && values.ubiquitousItemIsUploaded == true
                if uploaded && uploadedOnce {
                    print("ICLOUD_SELFTEST_READY attempt=\(attempt) uploaded=true")
                    return 0
                }
                uploadedOnce = uploaded
                if attempt % 5 == 0 {
                    print("waiting attempt=\(attempt) uploaded=\(String(describing: values.ubiquitousItemIsUploaded))")
                }
            } catch {
                logError("provider-metadata", error)
                return 3
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        print("ICLOUD_SELFTEST_BLOCKED reason=upload-timeout")
        return 3
    }

    private static func logError(_ reason: String, _ error: Error) {
        let value = error as NSError
        print("ICLOUD_SELFTEST_BLOCKED reason=\(reason) domain=\(value.domain) code=\(value.code) detail=\(value.localizedDescription)")
        if let underlying = value.userInfo[NSUnderlyingErrorKey] as? NSError {
            print("underlying_domain=\(underlying.domain) underlying_code=\(underlying.code) detail=\(underlying.localizedDescription)")
        }
    }
}
