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
        let setup = await CloudSetupService.detect(provision: false)
        guard setup.isReady else {
            print("ICLOUD_SELFTEST_BLOCKED reason=\(setup.state.rawValue) detail=\(setup.detail)")
            return 3
        }
        print("ICLOUD_SELFTEST_SETUP account=present container=\(CloudSetupService.containerIdentifier)")
        let result = await CloudSetupService.checkUpload(setup, reportProgress: { message in
            print("ICLOUD_SELFTEST_PROBE \(message)")
        })
        guard result.uploadCheck == .confirmed else {
            print("ICLOUD_SELFTEST_BLOCKED reason=upload-unconfirmed detail=\(result.detail)")
            return 3
        }
        print("ICLOUD_SELFTEST_READY production_probe=true uploaded=true")
        return 0
    }
}
