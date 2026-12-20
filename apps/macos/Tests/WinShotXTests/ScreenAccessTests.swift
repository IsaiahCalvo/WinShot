import AppKit
import ScreenCaptureKit
import WinShotStartup
import XCTest
@testable import WinShotX

@MainActor
final class ScreenAccessTests: XCTestCase {
    private var denial: NSError {
        NSError(domain: SCStreamError.errorDomain, code: SCStreamError.Code.userDeclined.rawValue)
    }

    func testSingleWindowPickerCannotSelectDisplaysOrApps() async {
        let config = SingleWindowPicker.configuration(bundleID: "example.test")
        XCTAssertEqual(config.allowedPickerModes, [.singleWindow])
        XCTAssertEqual(config.excludedBundleIDs, ["example.test"])
        XCTAssertFalse(config.allowsChangingSelectedContent)
    }

    func testSingleWindowSnapshotUsesOnlySyntheticPanel() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["WINSHOT_TEST_OWN_WINDOW"] == "1",
                          "Requires a desktop session for a synthetic window.")
        _ = NSApplication.shared
        let panel = NSPanel(contentRect: CGRect(x: 180, y: 160, width: 180, height: 120),
                            styleMask: .borderless, backing: .buffered, defer: false)
        panel.hidesOnDeactivate = false
        panel.hasShadow = false
        let view = NSView(frame: panel.contentRect(forFrameRect: panel.frame))
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor(srgbRed: 0, green: 1, blue: 0, alpha: 1).cgColor
        let left = NSView(frame: CGRect(x: 0, y: 0, width: 90, height: 120))
        left.wantsLayer = true
        left.layer?.backgroundColor = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1).cgColor
        view.addSubview(left)
        panel.contentView = view
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(200))
        let content = try await SCShareableContent.currentProcess
        let fixture = try XCTUnwrap(content.windows.first { $0.windowID == CGWindowID(panel.windowNumber) })
        let filter = SCContentFilter(desktopIndependentWindow: fixture)
        let image = try await SingleWindowPicker.snapshot(filter)
        XCTAssertEqual(image.width, Int(180 * panel.backingScaleFactor))
        XCTAssertEqual(image.height, Int(120 * panel.backingScaleFactor))
        let bitmap = NSBitmapImageRep(cgImage: image)
        let red = try XCTUnwrap(bitmap.colorAt(x: image.width / 4, y: image.height / 2)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(red.redComponent, 0.9)
        // The display profile can mix channels. Check the dominant color on each side.
        XCTAssertGreaterThan(red.redComponent - max(red.greenComponent, red.blueComponent), 0.35)
        let color = try XCTUnwrap(bitmap.colorAt(x: image.width * 3 / 4, y: image.height / 2)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(color.greenComponent, 0.9)
        XCTAssertGreaterThan(color.greenComponent - max(color.redComponent, color.blueComponent), 0.35)
    }

    func testWindowWithoutAccessSkipsDiscoveryAndHonorsCancel() async throws {
        let access = CapturePermissions.ScreenAccess()
        var picks = 0
        do {
            try await access.perform(.window, preflight: { false }, capture: { XCTFail("No display access") },
                                     pickWindow: { picks += 1; throw CancellationError() },
                                     recover: { XCTFail("No Settings prompt") })
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertEqual(picks, 1)
    }

    func testWindowUsesNormalPathWhenGrantedAndPickerOnActualDenial() async throws {
        let access = CapturePermissions.ScreenAccess()
        var events = [String]()
        for revoked in [false, true] {
            try await access.perform(.window, preflight: { true }, capture: {
                events.append("normal")
                if revoked { throw denial }
            }, pickWindow: { events.append("picker") }, recover: { XCTFail("No Settings prompt") })
        }
        XCTAssertEqual(events, ["normal", "normal", "picker"])
    }

    func testStalePreflightDoesNotBlockWorkingDiscovery() async throws {
        let access = CapturePermissions.ScreenAccess()
        var captured = false
        try await access.perform(.region, preflight: { false }, capture: { captured = true },
                                 pickWindow: { XCTFail() }, recover: { XCTFail("Access works") })
        XCTAssertTrue(captured)
    }

    func testDenialStopsSystemRequestsUntilAccessChangesAndSuccessClearsDenial() async throws {
        let access = CapturePermissions.ScreenAccess()
        var requests = 0
        var recoveries = 0
        for command in [Command.windowBackground, .fullscreen] {
            try await access.perform(command, preflight: { false }, capture: {
                requests += 1
                throw denial
            }, pickWindow: { XCTFail("These modes require the display") }, recover: { recoveries += 1 })
        }
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(recoveries, 2)
        for granted in [true, false] {
            try await access.perform(.region, preflight: { granted }, capture: { requests += 1 },
                                     pickWindow: { XCTFail() }, recover: { XCTFail("Permission restored") })
        }
        XCTAssertEqual(requests, 3)
    }

    func testOtherErrorsAreUnchangedAndDoNotBlockRetry() async throws {
        let access = CapturePermissions.ScreenAccess()
        for failure in [NSError(domain: "other", code: SCStreamError.Code.userDeclined.rawValue),
                        NSError(domain: SCStreamError.errorDomain, code: SCStreamError.Code.failedToStart.rawValue)] {
            do {
                try await access.perform(.window, preflight: { true }, capture: { throw failure },
                                         pickWindow: { XCTFail() }, recover: { XCTFail("Unrelated failure") })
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
