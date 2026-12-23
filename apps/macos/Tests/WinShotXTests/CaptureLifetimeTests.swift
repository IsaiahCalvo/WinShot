import AppKit
import WinShotStartup
import XCTest
@testable import WinShotX

@MainActor
final class CaptureLifetimeTests: XCTestCase {
    func testFrozenOverlayCancellationDetachesViewAndFrame() async throws {
        let app = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main)
        weak var frame: CGImage?
        let task = Task { () -> Selection in
            let image = Self.image()
            frame = image
            return await FrozenOverlay().pick([FrozenDisplay(screen: screen, id: CGMainDisplayID(), image: image)])
        }
        defer { task.cancel() }
        let panel = try await waitForWindow(in: app) { $0.contentView is SelectorView }
        let view = try XCTUnwrap(panel.contentView as? SelectorView)
        task.cancel()
        guard case .cancelled = await task.value else { return XCTFail("Selector did not cancel") }
        XCTAssertFalse(panel.isVisible)
        XCTAssertNil(panel.contentView)
        XCTAssertNil(view.layer?.contents)
        XCTAssertNil(frame)
    }

    func testDisplayChangeCancelsSelectorAndResumesOnce() async throws {
        let app = NSApplication.shared
        let window = NSPanel()
        window.isReleasedWhenClosed = false
        let picker = SelectorSession(cancelled: false)
        let wait = Task {
            await picker.run {
                window.makeKeyAndOrderFront(nil)
                return [window]
            }
        }
        defer { wait.cancel() }
        _ = try await waitForWindow(in: app) { $0 === window && $0.isVisible }
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: app)
        picker.finish(true)
        let selected = await wait.value
        XCTAssertFalse(selected)
        XCTAssertNil(window.contentView)
    }

    func testNewCommandReplacesCaptureAndUnlocksQueue() async throws {
        let app = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let winshot = WinShotApp(startup: StartupContext(enabled: false), store: LocalStore(directory: folder))
        defer { try? FileManager.default.removeItem(at: folder) }

        var timer = CommandRequest(.timer)
        timer.delay = 60
        winshot.run(timer)
        let initial = try XCTUnwrap(winshot.commandTask)
        let countdown = try await waitForWindow(in: app) { $0.isVisible && $0.contentView is CountdownRingView }
        winshot.run(CommandRequest(.history))
        await initial.value
        await winshot.commandTask?.value
        XCTAssertNil(winshot.commandTask)
        XCTAssertFalse(countdown.isVisible)
        XCTAssertNil(countdown.contentView)
        let history = try await waitForWindow(in: app) { $0.title.contains("History") && $0.isVisible }
        history.close()

        winshot.run(timer)
        let again = try XCTUnwrap(winshot.commandTask)
        again.cancel()
        await again.value
        XCTAssertNil(winshot.commandTask)
    }

    func testQuickAccessDismissalClearsPreviewAndSourceEvenWhenViewsAreHeld() async throws {
        _ = NSApplication.shared
        let quick = QuickAccess()
        weak var source: CGImage?
        autoreleasepool {
            let image = Self.image()
            source = image
            quick.show(image, present: false, copy: { _ = image.width }, save: {},
                       edit: {}, pin: {}, text: {})
        }
        let panel = try XCTUnwrap(quick.panel)
        let card = try XCTUnwrap(panel.contentView)
        // Drain temporary AppKit references to the old subviews while keeping
        // the panel, card, and thumbnail alive for the cleanup assertions.
        let thumbnail = try autoreleasepool {
            let thumbnail = try XCTUnwrap(card.subviews.compactMap { $0 as? NSImageView }.first)
            XCTAssertNotNil(source)
            XCTAssertNotNil(thumbnail.image)
            quick.dismiss(panel)
            return thumbnail
        }
        XCTAssertNil(quick.panel)
        XCTAssertNil(panel.contentView)
        XCTAssertNil(thumbnail.image)
        XCTAssertNil(thumbnail.layer?.contents)
        XCTAssertTrue(card.subviews.isEmpty)
        // AppKit can release temporary references on the next main run loop turn.
        for _ in 0..<20 where source != nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        withExtendedLifetime((panel, card, thumbnail)) {
            XCTAssertNil(source)
        }
    }

    func testSnapshotTimeoutIgnoresLateReply() async throws {
        var callback: ((Result<Int, Error>) -> Void)?
        do {
            _ = try await CaptureReply<Int>.wait(for: .milliseconds(15)) { callback = $0 }
            XCTFail("Capture without a callback did not time out")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("timed out"))
        }
        callback?(.success(42))
        callback?(.success(43))
        let value = try await CaptureReply<Int>.wait { $0(.success(7)) }
        XCTAssertEqual(value, 7)
    }

    private static func image() -> CGImage {
        let context = Images.context(80, 48)!
        context.setFillColor(NSColor.systemBlue.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 80, height: 48))
        return context.makeImage()!
    }

    private func waitForWindow(in app: NSApplication, matching: (NSWindow) -> Bool) async throws -> NSWindow {
        for _ in 0..<100 {
            if let window = app.windows.first(where: matching) { return window }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw WinShotError.message("Expected test window was not created.")
    }
}
