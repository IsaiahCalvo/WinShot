import ScreenCaptureKit
import XCTest
@testable import WinShotX

@MainActor
final class ScreenAccessTests: XCTestCase {
    func testStalePreflightDoesNotBlockWorkingDiscovery() async throws {
        let access = CapturePermissions.ScreenAccess()
        let result = try await access.load(preflight: { false }, discover: { 42 },
                                           recover: { XCTFail("Access works") })
        XCTAssertEqual(result, 42)
    }

    func testDenialStopsSystemRequestsUntilAccessChangesAndSuccessClearsDenial() async throws {
        let access = CapturePermissions.ScreenAccess()
        var requests = 0
        var recoveries = 0
        for _ in 0..<2 {
            do {
                try await access.load(preflight: { false }, discover: {
                    requests += 1
                    throw NSError(domain: SCStreamError.errorDomain, code: SCStreamError.Code.userDeclined.rawValue)
                }, recover: { recoveries += 1 })
                XCTFail("Expected cancellation")
            } catch is CancellationError {}
        }
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(recoveries, 2)
        for granted in [true, false] {
            try await access.load(preflight: { granted }, discover: { requests += 1 },
                                  recover: { XCTFail("Permission restored") })
        }
        XCTAssertEqual(requests, 3)
    }

    func testOtherErrorsAreUnchangedAndDoNotBlockRetry() async throws {
        let access = CapturePermissions.ScreenAccess()
        for failure in [NSError(domain: "other", code: SCStreamError.Code.userDeclined.rawValue),
                        NSError(domain: SCStreamError.errorDomain, code: SCStreamError.Code.failedToStart.rawValue)] {
            do {
                try await access.load(preflight: { false }, discover: { throw failure },
                                      recover: { XCTFail("Unrelated failure") })
                XCTFail("Expected discovery failure")
            } catch { XCTAssertTrue(error as NSError === failure) }
        }
    }

    func testRecoveryIdentifiesExactCopy() async {
        let path = "/Applications/Alternate Folder/WinShot X.app"
        let message = CapturePermissions.screenRecoveryMessage(appURL: URL(fileURLWithPath: path))
        XCTAssertTrue(message.contains(path))
        XCTAssertTrue(message.contains("already on"))
    }
}
