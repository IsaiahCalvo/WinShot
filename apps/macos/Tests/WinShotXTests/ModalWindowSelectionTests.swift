import AppKit
import ScreenCaptureKit
import WinShotStartup
import XCTest
@testable import WinShotX

@MainActor
final class ModalWindowSelectionTests: XCTestCase {
    private let display = CGRect(x: 0, y: 0, width: 1512, height: 982)
    private let normal = CGRect(x: 0, y: 0, width: 1200, height: 800)
    private let modal = CGRect(x: 390, y: 320, width: 420, height: 160)

    func testWindowServerOrderIncludesAllVisibleLayersWithoutScreenCaptureKitMembership() {
        let rows = [
            row(1, layer: .popUpMenuWindow, owner: "Control Center"),
            row(2, layer: .statusWindow, owner: "Notification Center"),
            row(3, layer: .utilityWindow),
            row(4, layer: .modalPanelWindow, owner: "CoreServicesUIAgent"),
            row(5, layer: .modalPanelWindow, owner: "WiFiAgent"),
            row(6, layer: .floatingWindow),
            row(7, layer: .normalWindow, frame: normal),
            row(8, layer: .normalWindow, frame: modal)
        ]
        let targets = ScreenCapture.windowTargets(rows, displayBounds: [display])
        XCTAssertEqual(targets.map(\.id), [1, 2, 3, 4, 5, 6, 7, 8])
        XCTAssertEqual(targets[3].frame, modal)
        XCTAssertEqual(targets[3].appName, "CoreServicesUIAgent")
        XCTAssertEqual(targets[3].owner, 42)
    }

    func testExcludesInvisibleWindowsAndSystemChromeButKeepsShortStatusPopovers() {
        let secondary = CGRect(x: -1000, y: -600, width: 1000, height: 800)
        let strip = CGRect(x: -800, y: -599, width: 150, height: 33)
        var notificationBackdrop = row(16, layer: .mainMenuWindow, owner: "Notification Center", frame: display)
        notificationBackdrop[kCGWindowLayer as String] = Int(CGWindowLevelForKey(.mainMenuWindow)) - 1
        let rows = [
            row(1, layer: .mainMenuWindow),
            row(2, layer: .dockWindow, owner: "Dock", frame: display),
            row(3, layer: .normalWindow, owner: "Window Server"),
            row(4, layer: .modalPanelWindow, alpha: 0),
            row(5, layer: .modalPanelWindow, alpha: 0.01),
            row(6, layer: .floatingWindow, frame: CGRect(x: 30, y: 40, width: 23, height: 200)),
            row(7, layer: .floatingWindow, frame: CGRect(x: 30, y: 40, width: 200, height: 23)),
            row(8, layer: .desktopWindow),
            row(9, layer: .screenSaverWindow, frame: display),
            row(10, layer: .cursorWindow, owner: "WindowServer"),
            row(11, layer: .modalPanelWindow, pid: ProcessInfo.processInfo.processIdentifier),
            row(12, layer: .statusWindow, owner: "Control Center", frame: strip),
            row(13, layer: .statusWindow, owner: "Control Center", frame: strip.offsetBy(dx: 0, dy: 35)),
            row(14, layer: .statusWindow, owner: "UserNotificationCenter", frame: modal),
            row(15, layer: .modalPanelWindow, owner: "Dock", frame: modal),
            notificationBackdrop
        ]
        XCTAssertEqual(ScreenCapture.windowTargets(rows, displayBounds: [display, secondary]).map(\.id), [13, 14, 15])
    }

    func testRaisedDisplayBackdropsAreExcludedBeforeHitTestingRegardlessOfOwner() {
        let secondary = CGRect(x: -1920, y: 100, width: 1920, height: 1080)
        let owners = ["ControlCenter", "WindowManager", "Wallpaper", "SystemUIServer", "CoreServicesUIAgent",
                      "CursorUIViewService", "Any Third-Party Owner"]
        let overlays = owners.enumerated().map { offset, owner in
            row(offset + 1, layer: .modalPanelWindow, owner: owner,
                frame: (offset.isMultiple(of: 2) ? display : secondary).insetBy(dx: 3, dy: 3), title: "Backdrop")
        }
        var hotspot = row(20, layer: .modalPanelWindow, owner: "ControlCenter", title: "Personal Hotspot")
        hotspot[kCGWindowSharingState as String] = CGWindowSharingType.none.rawValue
        let targets = ScreenCapture.windowTargets(overlays + [hotspot, row(21, layer: .normalWindow, frame: normal)],
                                                   displayBounds: [display, secondary])
        XCTAssertEqual(targets.map(\.id), [20, 21])
        XCTAssertEqual(targets.first { $0.frame.contains(CGPoint(x: modal.midX, y: modal.midY)) }?.id, 20)
        XCTAssertEqual(targets.first { $0.frame.contains(CGPoint(x: 120, y: 120)) }?.id, 21)
        XCTAssertNil(targets.first { $0.frame.contains(CGPoint(x: 1490, y: 940)) })
    }

    func testNormalLayerDropsDesktopSurfacesAndKeepsUntitledFullscreenApps() {
        let owners = ["Dock", "Wallpaper", "WallpaperAgent", "WindowManager", "ControlCenter", "Notification Center",
                      "NotificationCenter", "SystemUIServer", "Spotlight", "ScreenSaverEngine", "Finder"]
        let desktops = owners.enumerated().map { offset, owner in
            row(offset + 1, layer: .normalWindow, owner: owner, frame: display)
        }
        var offscreen = row(20, layer: .modalPanelWindow, owner: "SecurityAgent")
        offscreen[kCGWindowIsOnscreen as String] = false
        var unshareable = row(21, layer: .normalWindow)
        unshareable[kCGWindowSharingState as String] = CGWindowSharingType.none.rawValue
        let allowed = [row(30, layer: .normalWindow, owner: "Finder", frame: display, title: "Downloads"),
                       row(31, layer: .normalWindow, owner: "T3 Code", frame: display),
                       row(32, layer: .statusWindow, owner: "Notification Center")]
        XCTAssertEqual(ScreenCapture.windowTargets(desktops + [offscreen, unshareable] + allowed,
                                                    displayBounds: [display]).map(\.id), [21, 30, 31, 32])
    }

    func testLiveSuperhumanGoEdgeSurfaceDoesNotStealWindowHover() {
        var edge = row(44225, layer: .floatingWindow, owner: "Superhuman Go",
                       frame: CGRect(x: 1480, y: 50, width: 35, height: 888), pid: 82703, title: "Grammarly")
        edge[kCGWindowLayer as String] = 5
        edge[kCGWindowIsOnscreen as String] = true
        edge[kCGWindowSharingState as String] = CGWindowSharingType.readOnly.rawValue
        edge[kCGWindowStoreType as String] = 1
        edge[kCGWindowMemoryUsage as String] = 2432
        var panel = row(42, layer: .floatingWindow, owner: "Superhuman Go", title: "Grammarly")
        panel[kCGWindowLayer as String] = edge[kCGWindowLayer as String]
        let t3 = row(18409, layer: .normalWindow, owner: "T3 Code (Beta)",
                     frame: CGRect(x: 0, y: 33, width: 1512, height: 859))

        let targets = ScreenCapture.windowTargets([edge, panel, t3], displayBounds: [display])
        XCTAssertEqual(targets.map(\.id), [42, 18409])
        XCTAssertEqual(targets.first { $0.frame.contains(CGPoint(x: 1490, y: 400)) }?.id, 18409)
    }

    func testHighPromptsBeatBackgroundAndChildControlsInAllSelectors() throws {
        let policy = WinShotMotion.policy
        WinShotMotion.policy = { false }
        defer { WinShotMotion.policy = policy }
        let point = CGPoint(x: modal.midX, y: modal.midY)
        let background = row(2, layer: .normalWindow, owner: "T3 Code", frame: normal)
        let cases = [1000, 1001, 1500, 2000, Int(CGShieldingWindowLevel())].map { ("SecurityAgent", $0) }
            + [("LocalAuthenticationUIAgent", 0), ("CoreServicesUIAgent", 8),
               ("UserNotificationCenter", 25), ("ControlCenter", 101), ("Notification Center", 0)]
        for (owner, layer) in cases {
            var prompt = row(1, layer: .normalWindow, owner: owner)
            prompt[kCGWindowLayer as String] = layer
            prompt[kCGWindowSharingState as String] = CGWindowSharingType.none.rawValue
            let targets = ScreenCapture.windowTargets([prompt, background], displayBounds: [display])
            XCTAssertEqual(targets.map(\.id), [1, 2])
            XCTAssertEqual(targets.first?.layer, layer)
            let panel = OverlayPanel.make(covering: normal, windows: targets)
            defer { panel.close() }
            XCTAssertEqual(panel.level.rawValue, max(1000, layer + 1))
            for command in [Command.window, .region, .allInOne] {
                var selection: Selection?
                let view = try selector(command, targets: targets) { selection = $0 }
                defer { view.releaseFrame() }
                view.elementChain = { _, _ in
                    XCTFail("Do not inspect a prompt's controls")
                    return []
                }
                try sendMouse(.mouseMoved, to: view, at: point)
                XCTAssertEqual(view.hoverPresentation, modal, "\(owner) / \(command) / \(layer)")
                try sendMouse(.leftMouseDown, to: view, at: point)
                if command != .window { try sendMouse(.leftMouseUp, to: view, at: point) }
                guard case .window(let id)? = selection else { return XCTFail("Expected \(command) to pick \(owner)") }
                XCTAssertEqual(id, 1)
            }
        }
    }

    func testObservedKeychainPromptOnSecondDisplayAndMaximumLayerBeatFullscreenT3() throws {
        let secondary = CGRect(x: 1920, y: 0, width: 1920, height: 1080)
        let frame = CGRect(x: 2663, y: 247, width: 434, height: 186)
        let app = row(2, layer: .normalWindow, owner: "T3 Code", frame: secondary)
        let maximum = Int(CGWindowLevelForKey(.maximumWindow))
        for layer in [1000, 1001, 2000, maximum - 1, maximum] {
            for sharing in [0, 1] {
                var prompt = row(355, layer: .screenSaverWindow, owner: "SecurityAgent", frame: frame, title: "")
                prompt[kCGWindowLayer as String] = layer
                prompt[kCGWindowIsOnscreen as String] = true
                prompt[kCGWindowSharingState as String] = sharing
                let targets = ScreenCapture.windowTargets([prompt, app], displayBounds: [display, secondary])
                XCTAssertEqual(targets.map(\.id), [355, 2])
                XCTAssertEqual(targets.first { $0.frame.contains(CGPoint(x: 2880, y: 340)) }?.frame, frame)
                let panel = OverlayPanel.make(covering: secondary, windows: targets)
                defer { panel.close() }
                XCTAssertEqual(panel.level.rawValue, min(layer + 1, maximum))
                XCTAssertFalse(panel.hidesOnDeactivate)
            }
        }
    }

    func testShieldsUseVisibleCoverageAndExcludeRaisedDesktopChrome() {
        let screen = CGRect(x: -1000, y: 100, width: 1000, height: 800)
        let shield = CGRect(x: -1020, y: 140, width: 1040, height: 720)
        let rows = [
            row(1, layer: .floatingWindow, frame: shield),
            row(2, layer: .screenSaverWindow, frame: shield),
            row(3, layer: .maximumWindow, frame: screen),
            row(4, layer: .maximumWindow, owner: "Dock"),
            row(5, layer: .screenSaverWindow, owner: "Wallpaper"),
            row(6, layer: .screenSaverWindow, owner: "ScreenSaverEngine"),
            row(7, layer: .maximumWindow, pid: ProcessInfo.processInfo.processIdentifier),
            row(8, layer: .maximumWindow, frame: shield.insetBy(dx: 0, dy: 1)),
            row(9, layer: .normalWindow, owner: "T3 Code", frame: screen)
        ]
        XCTAssertEqual(ScreenCapture.windowTargets(rows, displayBounds: [screen, display]).map(\.id), [8, 9])
    }

    func testSpaceInRegionModeUsesTheFrontmostHighWindow() throws {
        let policy = WinShotMotion.policy
        WinShotMotion.policy = { false }
        defer { WinShotMotion.policy = policy }
        let targets = ScreenCapture.windowTargets([row(1, layer: .maximumWindow), row(2, layer: .normalWindow,
            owner: "T3 Code", frame: normal)], displayBounds: [display])
        var result: Selection?
        let view = try selector(.region, targets: targets) { result = $0 }
        defer { view.releaseFrame() }
        let point = CGPoint(x: modal.midX, y: modal.midY)
        try sendMouse(.mouseMoved, to: view, at: point)
        view.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, characters: " ", charactersIgnoringModifiers: " ",
            isARepeat: false, keyCode: 49)))
        XCTAssertTrue(view.picksWindow)
        XCTAssertEqual(view.hoverPresentation, modal)
        try sendMouse(.leftMouseDown, to: view, at: point)
        guard case .window(let id)? = result else { return XCTFail("Expected a window") }
        XCTAssertEqual(id, 1)
    }

    func testShieldTilesAndRaisedStripsDoNotHideSmallPrompts() {
        let halves = display.divided(atDistance: display.height / 2, from: .minYEdge)
        var rows = [row(1, layer: .screenSaverWindow, owner: "Vorssaint", frame: halves.slice),
                    row(2, layer: .screenSaverWindow, owner: "Vorssaint", frame: halves.remainder),
                    row(3, layer: .screenSaverWindow, frame: display.insetBy(dx: 4, dy: 4)),
                    row(4, layer: .screenSaverWindow, frame: CGRect(x: 100, y: 0, width: 100, height: 40)),
                    row(5, layer: .screenSaverWindow, owner: "WindowServer"),
                    row(6, layer: .screenSaverWindow, owner: "SecurityAgent")]
        for index in rows.indices { rows[index][kCGWindowLayer as String] = Int(CGShieldingWindowLevel()) }
        XCTAssertEqual(ScreenCapture.windowTargets(rows, displayBounds: [display]).map(\.id), [6])
    }

    func testBlankFramesPreserveValidOpaqueAndPartlyTransparentWindows() throws {
        let context = try XCTUnwrap(Images.context(240, 160))
        let bounds = CGRect(x: 0, y: 0, width: 240, height: 160)
        context.clear(bounds)
        XCTAssertTrue(ScreenCapture.blankWindow(try XCTUnwrap(context.makeImage()), prompt: false))
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(bounds)
        let black = try XCTUnwrap(context.makeImage())
        XCTAssertTrue(ScreenCapture.blankWindow(black, prompt: true))
        XCTAssertFalse(ScreenCapture.blankWindow(black, prompt: false))
        context.clear(bounds)
        context.fill(bounds.insetBy(dx: 60, dy: 50))
        XCTAssertFalse(ScreenCapture.blankWindow(try XCTUnwrap(context.makeImage()), prompt: true))
    }

    func testBothSelectorsHighlightAndPickTheFrontmostModal() throws {
        let policy = WinShotMotion.policy
        WinShotMotion.policy = { false }
        defer { WinShotMotion.policy = policy }
        let targets = try overlappingTargets()
        for command in [Command.window, .region] {
            var selection: Selection?
            let view = try selector(command, targets: targets) { selection = $0 }
            defer { view.releaseFrame() }
            let point = CGPoint(x: modal.midX, y: modal.midY)
            try sendMouse(.mouseMoved, to: view, at: point)
            XCTAssertEqual(view.hoverPresentation, modal)
            try sendMouse(.leftMouseDown, to: view, at: point)
            if command == .region { try sendMouse(.leftMouseUp, to: view, at: point) }
            guard case .window(let id)? = selection else { return XCTFail("Expected \(command) to pick the modal window") }
            XCTAssertEqual(id, targets[0].id)
        }
    }

    func testRegionCanSnapToAnAccessibleButtonInTheFrontmostModal() throws {
        let policy = WinShotMotion.policy
        WinShotMotion.policy = { false }
        defer { WinShotMotion.policy = policy }
        let targets = try overlappingTargets()
        let button = CGRect(x: modal.midX - 48, y: modal.midY + 16, width: 96, height: 32)
        let point = CGPoint(x: button.midX, y: button.midY)
        var selection: Selection?
        let view = try selector(.region, targets: targets) { selection = $0 }
        defer { view.releaseFrame() }
        view.elementChain = { target, _ in
            XCTAssertEqual(target.id, targets[0].id)
            return [button]
        }
        try sendMouse(.mouseMoved, to: view, at: point)
        XCTAssertEqual(view.hoverPresentation, button)
        try sendMouse(.leftMouseDown, to: view, at: point)
        try sendMouse(.leftMouseUp, to: view, at: point)
        guard case .region(let region, let image, _)? = selection else { return XCTFail("Expected the button's region") }
        XCTAssertEqual(region.pixels, button)
        XCTAssertEqual([image.width, image.height], [96, 32])
    }

    func testElementCandidatesKeepTheExactFrontmostFrameWhenRungsAreNearlyEqual() {
        let foreground = CaptureWindow(id: 1, frame: modal)
        let behind = CaptureWindow(id: 2, frame: modal.insetBy(dx: 2, dy: 2))
        let candidates = ScreenCapture.elementCandidates(at: CGPoint(x: modal.midX, y: modal.midY),
                                                         windows: [foreground, behind], chain: { _, _ in [] })
        XCTAssertEqual(candidates.rects, [modal])
        XCTAssertEqual(candidates.resolved, 0)
    }

    func testWindowCaptureCropsTheFrozenDisplayForAnUnshareableModal() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let id = CGMainDisplayID()
        let bounds = CGDisplayBounds(id)
        let local = CGRect(x: 60, y: 40, width: 120, height: 80)
        let frame = local.offsetBy(dx: bounds.minX, dy: bounds.minY)
        let context = try XCTUnwrap(Images.context(Int(bounds.width * 2), Int(bounds.height * 2)))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: bounds.width * 2, height: bounds.height * 2))
        context.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
        context.fill(CGRect(x: local.minX * 2, y: (bounds.height - local.maxY) * 2,
                            width: local.width * 2, height: local.height * 2))
        let display = FrozenDisplay(screen: screen, id: id, image: try XCTUnwrap(context.makeImage()))
        for target in [CaptureWindow(id: 456, frame: frame),
                       CaptureWindow(id: 457, frame: frame, appName: "SecurityAgent", layer: 1000)] {
            let result = try await ScreenCapture.window(target, shareable: nil, displays: [display],
                                                        trimCorners: !target.prefersWholeWindow) { _ in
                XCTFail("A window missing from ScreenCaptureKit has no independent filter")
                throw CancellationError()
            }
            XCTAssertEqual(result.scale, 2)
            XCTAssertEqual([result.image.width, result.image.height], [240, 160])
            for (x, y) in [(0, 0), (239, 0), (0, 159), (239, 159)] {
                let color = try XCTUnwrap(ScreenColor.sample(result.image, x: x, y: y))
                XCTAssertEqual([color.red, color.green, color.blue], [0, 255, 0])
            }
        }
    }

    func testFrozenPromptHonoursCornerTrimAndWallpaper() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let id = CGMainDisplayID()
        let bounds = CGDisplayBounds(id)
        let context = try XCTUnwrap(Images.context(Int(bounds.width * 2), Int(bounds.height * 2)))
        context.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        let display = FrozenDisplay(screen: screen, id: id, image: try XCTUnwrap(context.makeImage()))
        let target = CaptureWindow(id: 1, frame: CGRect(x: 50, y: 50, width: 120, height: 80),
                                   appName: "SecurityAgent", layer: 1001)
        for trim in [false, true] {
            let result = try await ScreenCapture.window(target, shareable: nil, displays: [display],
                                                        trimCorners: trim) { _ in throw CancellationError() }
            XCTAssertEqual([result.image.width, result.image.height], [240, 160])
            let image = NSBitmapImageRep(cgImage: result.image)
            XCTAssertEqual(image.colorAt(x: 0, y: 0)?.alphaComponent, trim ? 0 : 1)
            XCTAssertEqual(image.colorAt(x: 120, y: 80)?.alphaComponent, 1)
            let padded = try WindowCaptureAppearance(wallpaper: true, padding: 10)
                .render(result.image, scale: result.scale, wallpaperURL: nil)
            XCTAssertEqual([padded.width, padded.height], [280, 200])
            XCTAssertEqual(NSBitmapImageRep(cgImage: padded).colorAt(x: 20, y: 20)?.alphaComponent, 1)
        }
    }

    private func row(_ id: Int, layer: CGWindowLevelKey, owner: String = "Fixture", frame: CGRect? = nil,
                     alpha: Double = 1, pid: pid_t = 42, title: String? = nil) -> [String: Any] {
        var info: [String: Any] = [
            kCGWindowNumber as String: id,
            kCGWindowLayer as String: Int(CGWindowLevelForKey(layer)),
            kCGWindowBounds as String: (frame ?? modal).dictionaryRepresentation,
            kCGWindowOwnerName as String: owner,
            kCGWindowOwnerPID as String: pid,
            kCGWindowAlpha as String: alpha
        ]
        info[kCGWindowName as String] = title
        return info
    }

    private func overlappingTargets() throws -> [CaptureWindow] {
        let origin = CGDisplayBounds(CGMainDisplayID()).origin
        let rows = [row(1, layer: .modalPanelWindow, frame: modal.offsetBy(dx: origin.x, dy: origin.y)),
                    row(2, layer: .normalWindow, frame: normal.offsetBy(dx: origin.x, dy: origin.y))]
        let targets = ScreenCapture.windowTargets(rows, displayBounds: [CGDisplayBounds(CGMainDisplayID())])
        try XCTSkipIf(NSScreen.main == nil, "Selector requires an AppKit display")
        XCTAssertEqual(targets.map(\.id), [1, 2])
        return targets
    }

    private func selector(_ command: Command, targets: [CaptureWindow], finish: @escaping (Selection) -> Void) throws -> SelectorView {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main)
        let context = try XCTUnwrap(Images.context(Int(normal.width), Int(normal.height)))
        let display = FrozenDisplay(screen: screen, id: CGMainDisplayID(), image: try XCTUnwrap(context.makeImage()))
        let view = SelectorView(frame: normal, display: display, color: false, measure: false, windows: targets,
                                windowOnly: command == .window, allInOne: command == .allInOne,
                                preferences: .standard, command: command, finish: finish)
        view.elementChain = { _, _ in [] }
        return view
    }

    private func sendMouse(_ type: NSEvent.EventType, to view: SelectorView, at point: CGPoint) throws {
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [],
                                                    timestamp: 0, windowNumber: 0, context: nil,
                                                    eventNumber: 0, clickCount: 1, pressure: 1))
        switch type {
        case .mouseMoved: view.mouseMoved(with: event)
        case .leftMouseDown: view.mouseDown(with: event)
        case .leftMouseUp: view.mouseUp(with: event)
        default: XCTFail("Unsupported mouse event")
        }
    }
}

final class ModalWindowSelectionLiveTests: Round18LiveCase {
    @MainActor
    func testAppKitFloatingPanelModalPanelAndAlertAreSeparateTargets() async throws {
        try liveSetUp()
        let screen = try XCTUnwrap(NSScreen.main)
        let frame = CGRect(x: screen.frame.midX - 230, y: screen.frame.midY - 120, width: 460, height: 240)
        let panels = [NSWindow.Level.floating, .modalPanel].map { level in
            let panel = NSPanel(contentRect: frame, styleMask: [.titled, .nonactivatingPanel],
                                backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.hidesOnDeactivate = false
            panel.level = level
            panel.orderFrontRegardless()
            return panel
        }
        defer { for panel in panels { panel.close() } }
        try await Task.sleep(for: .milliseconds(150))
        let panelIDs = try panels.map { try XCTUnwrap(CGWindowID(exactly: $0.windowNumber)) }
        let rows = try XCTUnwrap(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                                  as? [[String: Any]])
        let displays = [CGDisplayBounds(CGMainDisplayID())]
        let own = ProcessInfo.processInfo.processIdentifier
        let shown = ScreenCapture.windowTargets(rows, displayBounds: displays, ownPID: -1)
        XCTAssertEqual(shown.map(\.id).filter { panelIDs.contains($0) }, Array(panelIDs.reversed()))
        XCTAssertFalse(ScreenCapture.windowTargets(rows, displayBounds: displays).contains { panelIDs.contains($0.id) })

        // The test runner can inspect the row even when AppKit keeps the alert off the active desktop.
        let alert = NSAlert()
        alert.messageText = "WinShot alert capture fixture"
        alert.addButton(withTitle: "OK")
        alert.layout()
        let alertWindow = alert.window
        alertWindow.level = .modalPanel
        alertWindow.hidesOnDeactivate = false
        let session = NSApp.beginModalSession(for: alertWindow)
        defer {
            NSApp.endModalSession(session)
            alertWindow.orderOut(nil)
        }
        _ = NSApp.runModalSession(session)
        try await Task.sleep(for: .milliseconds(150))
        let alertID = try XCTUnwrap(CGWindowID(exactly: alertWindow.windowNumber))
        let allRows = try XCTUnwrap(CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]])
        let alertRows = allRows.filter { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == alertID }
        let alertRow = try XCTUnwrap(alertRows.first)
        let alertTargets = ScreenCapture.windowTargets(alertRows, displayBounds: displays, ownPID: -1)
        if (alertRow[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue == false {
            XCTAssertTrue(alertTargets.isEmpty)
            return
        }
        let target = try XCTUnwrap(alertTargets.first)
        XCTAssertEqual(target.id, alertID)
        XCTAssertEqual(target.owner, own)
        XCTAssertFalse(panelIDs.contains(target.id))
    }

    @MainActor
    func testBothCaptureCommandsSelectTheLiveModalOverItsParent() async throws {
        try await assertModalCapture(level: .modalPanel, commands: [.window, .region])
    }

    @MainActor
    func testAllThreeCommandsDeliverOnlyTheRaisedForeignPrompt() async throws {
        for level in [1000, 1001, 2000, Int(CGWindowLevelForKey(.maximumWindow))] {
            try await assertModalCapture(level: .init(rawValue: level), commands: [.window, .region, .allInOne])
        }
    }

    @MainActor
    private func assertModalCapture(level: NSWindow.Level, commands: [Command]) async throws {
        try liveSetUp()
        let policy = WinShotMotion.policy
        WinShotMotion.policy = { false }
        defer { WinShotMotion.policy = policy }
        let screen = try XCTUnwrap(NSScreen.main)
        let modal = CGRect(x: screen.frame.midX - 210, y: screen.frame.midY - 80, width: 420, height: 160)
        let parent = screen.frame
        let below = try await foreignWindows([(parent, .red)], level: .normal)
        let above = try await foreignWindows([(modal, .green)], level: level)
        // Lower panels still allow snapping to individual accessible controls.
        // On high prompts a click over text must select the entire window.
        if level >= .screenSaver {
            try above.text(0, "Window Test")
            try await Task.sleep(for: .milliseconds(100))
        }
        let content = try await ScreenCapture.shareable()
        let ids = Set(below.ids + above.ids)
        let targets = ScreenCapture.windowTargets(content).filter { ids.contains($0.id) }
        XCTAssertEqual(targets.map(\.id), above.ids + below.ids)
        guard targets.count == 2 else { return }

        let localModal = local(modal, on: screen)
        let point = CGPoint(x: localModal.midX, y: localModal.midY)
        let store = try captureStore { $0.windowWallpaper = false }
        for command in commands {
            let (app, board) = liveApp(store)
            app.run(CommandRequest(command))
            defer { app.commandTask?.cancel() }
            let view = try await selector(on: screen)
            try mouse(.mouseMoved, view, point)
            XCTAssertEqual(view.hoverPresentation, localModal, "\(command) should highlight the modal")
            try mouse(.leftMouseDown, view, point)
            if command != .window { try mouse(.leftMouseUp, view, point) }
            try await finishCommand(app)
            let image = try XCTUnwrap(Images.clipboard(from: board))
            XCTAssertEqual(image.width, Int(modal.width * screen.backingScaleFactor))
            XCTAssertEqual(image.height, Int(modal.height * screen.backingScaleFactor))
            XCTAssertTrue(matches(image, image.width / 2, image.height / 4, 0, 255, 0))
            if level >= .screenSaver {
                let text = try TextRecognition.words(image).flatMap { $0 }.map(\.text).joined(separator: " ")
                XCTAssertEqual(text, "Window Test")
                print("Captured", command, level.rawValue, image.width, image.height, text)
            }
            XCTAssertTrue(selectors().isEmpty)
        }
    }

    @MainActor
    func testHighPanelsReceiveSelectorClicksAboveThePromptAndEscapeCloses() async throws {
        try liveSetUp()
        let policy = WinShotMotion.policy
        WinShotMotion.policy = { false }
        defer { WinShotMotion.policy = policy }
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let modal = CGRect(x: screen.frame.midX - 150, y: screen.frame.midY - 80, width: 300, height: 160)
        let parent = fixture(modal.insetBy(dx: -80, dy: -80), color: .red, level: .normal)
        let localModal = local(modal, on: screen)
        let point = CGPoint(x: localModal.midX, y: localModal.midY)
        let id = CGMainDisplayID()
        for level in [1000, 1001, 1500, 2000, Int(CGShieldingWindowLevel())] {
            print("Testing layer", level)
            let prompt = fixture(modal, color: .green, level: .init(rawValue: level))
            defer { prompt.orderOut(nil) }
            try await Task.sleep(for: .milliseconds(100))
            let ids = [CGWindowID(prompt.windowNumber), CGWindowID(parent.windowNumber)]
            let rows = try XCTUnwrap(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0)
                                     as? [[String: Any]])
            let targets = ScreenCapture.windowTargets(rows, displayBounds: [CGDisplayBounds(id)], ownPID: -1)
                .filter { ids.contains($0.id) }
            XCTAssertEqual(targets.map(\.id), ids)
            let target = try XCTUnwrap(targets.first)
            XCTAssertEqual(target.layer, level)
            XCTAssertEqual(target.frame, localModal)
            let content = try await ScreenCapture.shareable()
            let screenInfo = try XCTUnwrap(content.displays.first { $0.displayID == id })
            // This fixture belongs to XCTest itself, so include the test process in the frozen image.
            let image = try await ScreenCapture.snapshot(SCContentFilter(display: screenInfo, excludingWindows: []))
            let display = FrozenDisplay(screen: screen, id: id, image: image)
            let shareable = try XCTUnwrap(content.windows.first { $0.windowID == target.id })
            for choice: Command? in [.window, .region, .allInOne, nil] {
                let command = choice ?? .window
                let capture = Task { @MainActor in
                    await FrozenOverlay().pick([display], windows: targets, windowOnly: command == .window,
                                               allInOne: command == .allInOne, command: command)
                }
                defer { capture.cancel() }
                let view = try await selector(on: screen)
                let panel = try XCTUnwrap(view.window as? OverlayPanel)
                XCTAssertEqual(panel.level.rawValue, level + 1)
                XCTAssertFalse(panel.ignoresMouseEvents)
                let center = CGPoint(x: modal.midX, y: modal.midY)
                // Wait for WindowServer to present the first frame before checking input routing.
                try await wait("overlay above layer \(level)", seconds: 2) {
                    NSWindow.windowNumber(at: center, belowWindowWithWindowNumber: 0) == panel.windowNumber
                }
                let ordered = try XCTUnwrap(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0)
                                            as? [[String: Any]])
                let pair = ordered.filter { row in
                    let id = row[kCGWindowNumber as String] as? Int
                    return id == panel.windowNumber || id == prompt.windowNumber
                }
                XCTAssertEqual(pair.compactMap { $0[kCGWindowLayer as String] as? Int }, [level + 1, level])
                try mouse(.mouseMoved, view, point)
                XCTAssertEqual(view.hoverPresentation, localModal)
                if choice == nil {
                    try escape(view)
                    guard case .cancelled = await capture.value else { return XCTFail("Escape must cancel") }
                } else {
                    // Deliver only to this test panel. No system-wide input is posted.
                    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil),
                            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                            windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
                        panel.sendEvent(event)
                        if !panel.isVisible { break }
                    }
                    try await wait("selector click", seconds: 2) { !panel.isVisible }
                    guard case .window(let picked) = await capture.value else { return XCTFail("Expected the prompt") }
                    XCTAssertEqual(picked, target.id)
                    let result = try await ScreenCapture.window(target, shareable: shareable, displays: [display]) { filter in
                        try await ScreenCapture.snapshot(filter)
                    }
                    XCTAssertEqual([result.image.width, result.image.height],
                                   [Int(modal.width * result.scale), Int(modal.height * result.scale)])
                    XCTAssertTrue(matches(result.image, result.image.width / 2, result.image.height / 2, 0, 255, 0))
                }
                XCTAssertTrue(selectors().isEmpty)
            }
        }
    }

    @MainActor
    func testPromptAboveSelectorOffersAnActionOutsideItsLiveControls() async throws {
        try liveSetUp()
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let rect = CGRect(x: screen.frame.midX - 217, y: screen.frame.minY + 10, width: 434, height: 186)
        let prompt = fixture(rect, color: .green, level: .init(rawValue: 2000))
        let target = CaptureWindow(id: CGWindowID(prompt.windowNumber), frame: local(rect, on: screen),
                                   appName: "SecurityAgent", layer: 2000)
        let image = try XCTUnwrap(Images.context(Int(screen.frame.width), Int(screen.frame.height))?.makeImage())
        let display = FrozenDisplay(screen: screen, id: CGMainDisplayID(), image: image)
        for command in [Command.window, .region] {
            // Simulate the ordering WindowServer enforces for SecurityAgent even at maximum level.
            let panel = OverlayPanel.make(covering: screen.frame)
            defer { panel.dismissSurface() }
            var result: Selection?
            let view = SelectorView(frame: CGRect(origin: .zero, size: screen.frame.size), display: display,
                                    color: false, measure: false, windows: [target], windowOnly: command == .window,
                                    preferences: .standard, command: command) { result = $0 }
            panel.contentView = view
            panel.orderFrontRegardless()
            try await wait("live prompt above selector") {
                NSWindow.windowNumber(at: CGPoint(x: rect.midX, y: rect.midY),
                                      belowWindowWithWindowNumber: 0) == prompt.windowNumber
            }
            XCTAssertTrue(view.installPromptActions())
            let action = try XCTUnwrap(button("Capture this window")?.1)
            let frame = panel.convertToScreen(action.convert(action.bounds, to: nil))
            XCTAssertFalse(frame.intersects(rect))
            XCTAssertTrue(screen.frame.contains(frame))
            let center = CGPoint(x: frame.midX, y: frame.midY)
            try await wait("WindowServer to route the capture button to this panel", seconds: 2) {
                NSWindow.windowNumber(at: center, belowWindowWithWindowNumber: 0) == panel.windowNumber
            }
            try mouse(.mouseMoved, view, view.convert(panel.convertPoint(fromScreen: center), from: nil))
            XCTAssertEqual(view.hoverTarget, target.frame)
            XCTAssertFalse(view.aimAidsVisible)
            action.performClick(nil)
            guard case .window(let selected)? = result else { return XCTFail("Expected the protected prompt") }
            XCTAssertEqual(selected, target.id)
        }
    }

    @MainActor
    func testIndependentCaptureFailureUsesTheFrozenPixelsOfALiveModal() async throws {
        try liveSetUp()
        let screen = try XCTUnwrap(NSScreen.main)
        let modal = CGRect(x: screen.frame.midX - 120, y: screen.frame.midY - 80, width: 240, height: 160)
        let fixture = try await foreignWindows([(modal, .green)], level: .init(rawValue: 1001))
        let content = try await ScreenCapture.shareable()
        let id = try XCTUnwrap(fixture.ids.first)
        let target = try XCTUnwrap(ScreenCapture.windowTargets(content).first { $0.id == id })
        let shareable = try XCTUnwrap(content.windows.first { $0.windowID == id })
        let displays = try await ScreenCapture.freeze(content)
        var attempted = false
        let result = try await ScreenCapture.window(target, shareable: shareable, displays: displays) { _ in
            attempted = true
            throw WinShotError.message("Fixture window disappeared")
        }
        XCTAssertTrue(attempted)
        XCTAssertEqual([result.image.width, result.image.height],
                       [Int(modal.width * result.scale), Int(modal.height * result.scale)])
        let display = try XCTUnwrap(displays.first { $0.id == CGMainDisplayID() })
        let bounds = CGDisplayBounds(display.id)
        let frozenCenter = try XCTUnwrap(ScreenColor.sample(
            display.image, x: Int((target.frame.midX - bounds.minX) * display.pixelScale),
            y: Int((target.frame.midY - bounds.minY) * display.pixelScale)))
        let context = try XCTUnwrap(Images.context(result.image.width, result.image.height))
        let boundsInPixels = CGRect(x: 0, y: 0, width: result.image.width, height: result.image.height)
        context.clear(boundsInPixels)
        let transparent = try XCTUnwrap(context.makeImage())
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(boundsInPixels)
        let wrongSize = try XCTUnwrap(Images.context(result.image.width + 1, result.image.height))
        wrongSize.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        wrongSize.fill(boundsInPixels)
        for blank in [transparent, try XCTUnwrap(context.makeImage()), try XCTUnwrap(wrongSize.makeImage())] {
            let fallback = try await ScreenCapture.window(target, shareable: shareable, displays: displays) { _ in blank }
            XCTAssertEqual([fallback.image.width, fallback.image.height], [result.image.width, result.image.height])
            XCTAssertEqual(ScreenColor.sample(fallback.image, x: fallback.image.width / 2, y: fallback.image.height / 2),
                           frozenCenter)
        }
        do {
            _ = try await ScreenCapture.window(target, shareable: shareable, displays: displays) { _ in throw CancellationError() }
            XCTFail("Cancellation should not capture the desktop")
        } catch is CancellationError {}
        // The display capture can translate the fixture's green through the monitor profile.
        XCTAssertGreaterThan(Int(frozenCenter.green) - Int(max(frozenCenter.red, frozenCenter.blue)), 50)
        XCTAssertEqual(ScreenColor.sample(result.image, x: result.image.width / 2, y: result.image.height / 2),
                       frozenCenter)
    }
}
