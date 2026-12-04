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
        // NSMetadataQuery completes its initial gathering on the main run loop.
        // dispatchMain() services dispatch sources but does not provide the
        // run-loop timers/ports that the iCloud query needs. This CLI-only entry
        // mirrors the SwiftUI app's active main run loop.
        RunLoop.main.run()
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
