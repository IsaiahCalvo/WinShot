import AppKit

@MainActor
final class DesktopIconCover {
    private(set) var windows: [NSWindow] = []
    var isShowing: Bool { !windows.isEmpty }

    func show() throws {
        let next = try NSScreen.screens.map { screen -> NSWindow in
            let workspace = NSWorkspace.shared
            let options = workspace.desktopImageOptions(for: screen) ?? [:]
            let fill = options[.fillColor] as? NSColor ?? .black
            let pixels = Int(max(screen.frame.width, screen.frame.height) * screen.backingScaleFactor)
            let image = workspace.desktopImageURL(for: screen)
                .flatMap { WindowCaptureAppearance.load($0, pixels: pixels) }
            guard image != nil || options[.fillColor] != nil else {
                throw WinShotError.message("Could not read the wallpaper for this display.")
            }
            let window = Self.makeWindow(frame: screen.frame, color: fill, wallpaper: image,
                                         scaling: options[.imageScaling] as? UInt,
                                         clips: options[.allowClipping] as? Bool ?? true)
            return window
        }
        guard !next.isEmpty else { throw WinShotError.message("No desktop display is available.") }
        close()
        windows = next
        for window in windows { window.orderFrontRegardless() }
    }

    func close() {
        for window in windows { window.close() }
        windows.removeAll()
    }

    private final class CoverPanel: NSPanel {
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }

    static func makeWindow(frame: CGRect, color: NSColor, wallpaper: CGImage?,
                           scaling: UInt?, clips: Bool) -> NSWindow {
        let window = CoverPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: true, screen: nil)
        window.level = .init(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        window.setFrame(frame, display: false)
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        window.hidesOnDeactivate = false
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.backgroundColor = color
        if let wallpaper {
            let view = NSView(frame: CGRect(origin: .zero, size: frame.size))
            view.wantsLayer = true
            view.layer?.masksToBounds = true
            view.layer?.contents = wallpaper
            switch scaling.flatMap(NSImageScaling.init(rawValue:)) {
            case .scaleAxesIndependently: view.layer?.contentsGravity = .resize
            case .scaleNone: view.layer?.contentsGravity = .center
            default: view.layer?.contentsGravity = clips ? .resizeAspectFill : .resizeAspect
            }
            window.contentView = view
        }
        return window
    }
}
