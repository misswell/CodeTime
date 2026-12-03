import Foundation
import Darwin
import CodeTimeCore

/// Runs the production iCloud upload probe inside the signed app, using its
/// embedded profile and real CloudDocuments entitlement.
enum ICloudSelfTest {
    static func run() {
        Task.detached {
            let code = await execute()
            exit(code)
        }
        dispatchMain()
    }

    private static func execute() async -> Int32 {
        let diagnostics = CloudSetupService.uploadDiagnostics { message in
            print("ICLOUD_SELFTEST_PROBE \(message)")
        }
        let setup = await CloudSetupService.detect(provision: false)
        CloudSetupService.recordUploadProbeSetup(setup, diagnostics: diagnostics)
        guard setup.isReady else {
            print("ICLOUD_SELFTEST_BLOCKED reason=\(setup.state.rawValue)")
            return 3
        }
        let result = await CloudSetupService.checkUpload(setup, diagnostics: diagnostics)
        guard result.uploadCheck == .confirmed else {
            print("ICLOUD_SELFTEST_BLOCKED reason=upload-unconfirmed")
            return 3
        }
        print("ICLOUD_SELFTEST_READY production_probe=true uploaded=true")
        return 0
    }
}
