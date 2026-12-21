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

    func testWindowStreamUsesNativePixelsWithoutShadowsOrChildWindows() async throws {
        let config = try SingleWindowPicker.streamConfiguration(size: CGSize(width: 360.5, height: 236), scale: 2)
        XCTAssertEqual(config.width, 721)
        XCTAssertEqual(config.height, 472)
        XCTAssertEqual(config.sourceRect, .zero)
        XCTAssertTrue(config.ignoreShadowsSingleWindow)
        XCTAssertFalse(config.includeChildWindows)
        XCTAssertFalse(config.showsCursor)
        XCTAssertFalse(config.capturesAudio)
        XCTAssertThrowsError(try SingleWindowPicker.streamConfiguration(size: .zero, scale: 1))
        XCTAssertThrowsError(try SingleWindowPicker.streamConfiguration(size: CGSize(width: 10, height: 10), scale: .nan))
    }

    func testWindowCaptureUsesOnlyTheFirstReply() async throws {
        let reply = WindowCaptureReply<Int>()
        let value = try await reply.wait(timeout: .seconds(1)) {
            reply.finish(.success(42))
            reply.finish(.failure(CancellationError()))
        }
        XCTAssertEqual(value, 42)
        XCTAssertFalse(reply.isPending)
    }

    func testWindowCaptureTimeoutIgnoresLateFrame() async {
        let reply = WindowCaptureReply<Int>()
        do {
            _ = try await reply.wait(timeout: .milliseconds(10))
            XCTFail("Expected a timeout")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("timed out"))
        }
        reply.finish(.success(1))
        XCTAssertFalse(reply.isPending)
    }

    func testWindowCaptureCancellationIgnoresLateFrame() async {
        let reply = WindowCaptureReply<Int>()
        let task = Task {
            try await reply.wait(timeout: .seconds(1)) {
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch { XCTAssertTrue(error is CancellationError) }
        reply.finish(.success(1))
        XCTAssertFalse(reply.isPending)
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
        var picks = 0
        do {
            try await CapturePermissions.ScreenAccess.perform(.window, preflight: { false },
                request: { XCTFail("The picker needs no broad grant"); return false },
                capture: { XCTFail("No display access") }, pickWindow: { picks += 1; throw CancellationError() },
                recover: { XCTFail("No Settings prompt") })
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertEqual(picks, 1)
    }

    func testWindowUsesNormalPathWhenGrantedAndPickerOnActualDenial() async throws {
        var events = [String]()
        for revoked in [false, true] {
            try await CapturePermissions.ScreenAccess.perform(.window, preflight: { true },
                request: { XCTFail("Use the picker after revocation"); return false }, capture: {
                events.append("normal")
                if revoked { throw denial }
            }, pickWindow: { events.append("picker") }, recover: { XCTFail("No Settings prompt") })
        }
        XCTAssertEqual(events, ["normal", "normal", "picker"])
    }

    func testStalePreflightDoesNotBlockWorkingDiscovery() async throws {
        var captured = false
        try await CapturePermissions.ScreenAccess.perform(.region, preflight: { false },
            request: { XCTFail("Capture already works"); return false }, capture: { captured = true },
            pickWindow: { XCTFail() }, recover: { XCTFail("Access works") })
        XCTAssertTrue(captured)
    }

    func testDenialRequestsPermissionAndNextCaptureRechecksEvenWithStalePreflight() async throws {
        var events = [String]()
        try await CapturePermissions.ScreenAccess.perform(.windowBackground, preflight: { false },
            request: { events.append("request"); return false },
            capture: { events.append("denial"); throw denial },
            pickWindow: { XCTFail("Window background requires the display") }, recover: { events.append("settings") })
        try await CapturePermissions.ScreenAccess.perform(.fullscreen, preflight: { false },
            request: { XCTFail("Capture already works"); return false }, capture: { events.append("capture") },
            pickWindow: { XCTFail() }, recover: { XCTFail("Permission restored") })
        XCTAssertEqual(events, ["denial", "request", "settings", "capture"])
    }

    func testNewGrantRetriesOnlyOnceAndUsesLiveResult() async throws {
        for failsAfterGrant in [false, true] {
            var events = [String]()
            try await CapturePermissions.ScreenAccess.perform(.fullscreen, preflight: { false },
                request: { events.append("request"); return true }, capture: {
                    events.append("capture")
                    if events.count == 1 || failsAfterGrant { throw denial }
                }, pickWindow: { XCTFail() }, recover: { events.append("settings") })
            XCTAssertEqual(events, ["capture", "request", "capture"] + (failsAfterGrant ? ["settings"] : []))
        }
    }

    func testOtherErrorsAreUnchangedAndDoNotBlockRetry() async throws {
        for failure in [NSError(domain: "other", code: SCStreamError.Code.userDeclined.rawValue),
                        NSError(domain: SCStreamError.errorDomain, code: SCStreamError.Code.failedToStart.rawValue)] {
            for retry in [false, true] {
                var attempts = 0
                do {
                    try await CapturePermissions.ScreenAccess.perform(.fullscreen, preflight: { false },
                        request: { XCTAssertTrue(retry); return true }, capture: {
                            attempts += 1
                            if retry && attempts == 1 { throw denial }
                            throw failure
                        }, pickWindow: { XCTFail() }, recover: { XCTFail("Unrelated failure") })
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
