import ScreenCaptureKit
import XCTest
@testable import WinShotX

@MainActor
final class ScreenAccessTests: XCTestCase {
    private var denial: NSError {
        NSError(domain: SCStreamError.errorDomain, code: SCStreamError.Code.userDeclined.rawValue)
    }

    func testStalePreflightDoesNotBlockWorkingDiscovery() async throws {
        var captured = false
        try await CapturePermissions.ScreenAccess.perform(preflight: { false },
            request: { XCTFail("Capture already works"); return false }, capture: { captured = true },
            recover: { XCTFail("Access works") })
        XCTAssertTrue(captured)
    }

    func testDenialRequestsPermissionAndNextCaptureRechecksEvenWithStalePreflight() async throws {
        var events = [String]()
        try await CapturePermissions.ScreenAccess.perform(preflight: { false },
            request: { events.append("request"); return false },
            capture: { events.append("denial"); throw denial },
            recover: { events.append("settings") })
        try await CapturePermissions.ScreenAccess.perform(preflight: { false },
            request: { XCTFail("Capture already works"); return false }, capture: { events.append("capture") },
            recover: { XCTFail("Permission restored") })
        XCTAssertEqual(events, ["denial", "request", "settings", "capture"])
    }

    func testNewGrantRetriesOnlyOnceAndUsesLiveResult() async throws {
        for failsAfterGrant in [false, true] {
            var events = [String]()
            try await CapturePermissions.ScreenAccess.perform(preflight: { false },
                request: { events.append("request"); return true }, capture: {
                    events.append("capture")
                    if events.count == 1 || failsAfterGrant { throw denial }
                }, recover: { events.append("settings") })
            XCTAssertEqual(events, ["capture", "request", "capture"] + (failsAfterGrant ? ["settings"] : []))
        }
    }

    func testOtherErrorsAreUnchangedAndDoNotBlockRetry() async throws {
        for failure in [NSError(domain: "other", code: SCStreamError.Code.userDeclined.rawValue),
                        NSError(domain: SCStreamError.errorDomain, code: SCStreamError.Code.failedToStart.rawValue)] {
            for retry in [false, true] {
                var attempts = 0
                do {
                    try await CapturePermissions.ScreenAccess.perform(preflight: { false },
                        request: { XCTAssertTrue(retry); return true }, capture: {
                            attempts += 1
                            if retry && attempts == 1 { throw denial }
                            throw failure
                        }, recover: { XCTFail("Unrelated failure") })
                    XCTFail("Expected capture failure")
                } catch { XCTAssertTrue(error as NSError === failure) }
                XCTAssertEqual(attempts, retry ? 2 : 1)
            }
        }
    }

    func testRecoveryIdentifiesExactCopy() async {
        let path = "/Applications/Alternate Folder/WinShot X.app"
        let message = CapturePermissions.screenRecoveryMessage(appURL: URL(fileURLWithPath: path))
        XCTAssertTrue(message.contains(path))
        XCTAssertTrue(message.contains("already on"))
    }
}
