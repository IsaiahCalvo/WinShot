import WinShotCoreBridge
import AppKit
import UniformTypeIdentifiers
import ImageIO
import AVFoundation

final class ActionButton: NSButton {
    private let run: () -> Void

    init(_ title: String, symbol: String? = nil, run: @escaping () -> Void) {
        self.run = run
        super.init(frame: .zero)
        self.title = title
        bezelStyle = .rounded
        target = self
        action = #selector(press)
        if let symbol {
            image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            imagePosition = .imageLeading
        }
    }

    required init?(coder: NSCoder) { nil }
    @objc private func press() { run() }
}

@MainActor
func windowMaterial(content: NSView, fill: NSColor = ShippedChrome.canvas) -> NSView {
    let background = ShippedChrome.surface(fill)
    background.appearance = NSAppearance(named: .darkAqua)
    content.translatesAutoresizingMaskIntoConstraints = false
    background.addSubview(content)
    NSLayoutConstraint.activate([
        content.topAnchor.constraint(equalTo: background.topAnchor),
        content.bottomAnchor.constraint(equalTo: background.bottomAnchor),
        content.leadingAnchor.constraint(equalTo: background.leadingAnchor),
        content.trailingAnchor.constraint(equalTo: background.trailingAnchor)
    ])
    return background
}

@MainActor
final class QuickAccess: NSObject, NSWindowDelegate {
    struct MediaActions {
        let copy: (URL) -> Void
        let save: (URL) -> Void
        let edit: (URL, @escaping (URL, CGImage) -> Void) -> Void
    }

    private struct Card {
        let panel: NSPanel
        let screen: NSRect
        let corner: ScreenCorner
        let duration: Int
        let onTimeout: () -> Void
        let export: (URL) throws -> Void
        let reopen: (() -> Bool)?
        var timeout: Task<Void, Never>?
    }

    private var cards: [Card] = []
    private var closed: (() -> Bool)?
    private var hidden = false
    var panel: NSPanel? { cards.first?.panel }
    private let displayFrames: @MainActor () -> (fixed: CGRect, active: CGRect)

    init(displayFrames: @escaping @MainActor () -> (fixed: CGRect, active: CGRect) = {
        let screens = NSScreen.screens
        let fixed = screens.first?.visibleFrame ?? .zero
        let active = screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        return (fixed, active?.visibleFrame ?? fixed)
    }) {
        self.displayFrames = displayFrames
    }

    func show(_ image: CGImage, preferences: QuickAccessPreferences = .standard, present: Bool = true,
              light: Bool = false, mediaURL: URL? = nil, exportFolder: URL? = nil,
              copy: @escaping () -> Void, save: @escaping () -> Void,
              edit: @escaping () -> Void, pin: @escaping () -> Void, text: @escaping () -> Void) {
        show(image, preferences: preferences, present: present, light: light, mediaURL: mediaURL,
             exportFolder: exportFolder, restoreImage: nil, copy: { _ in copy() }, save: { _ in save() },
             edit: { _ in edit() }, pin: { _ in pin() }, text: { _ in text() })
    }

    func show(_ image: CGImage, preferences: QuickAccessPreferences, present: Bool = true,
              light: Bool = false, mediaURL: URL? = nil, exportFolder: URL? = nil, restoreImage: FileHandle?,
              copy: @escaping (CGImage) -> Void, save: @escaping (CGImage) -> Void,
              edit: @escaping (CGImage) -> Void, pin: @escaping (CGImage) -> Void, text: @escaping (CGImage) -> Void,
              saveAs: ((CGImage) -> Void)? = nil, editCard: ((CGImage, @escaping (CGImage) -> Void) -> Void)? = nil,
              backdrop: ((CGImage, @escaping (CGImage) -> Void) -> Void)? = nil, media: MediaActions? = nil) {
        let reopen: (() -> Bool)?
        let backing = CaptureBacking()
        backing.mediaURL = mediaURL
        if present, let file = restoreImage ?? (try? WinShotApp.spoolLastCapture(FastPNGEncoder.capturePNG(image))) {
            backing.file = file
            reopen = { [weak self] in
                guard let self, let file = backing.file, let source = try? WinShotApp.readCapture(file) else { return false }
                show(source, preferences: preferences, light: light, mediaURL: backing.mediaURL, exportFolder: exportFolder,
                     restoreImage: file, copy: copy, save: save, edit: edit, pin: pin, text: text,
                     saveAs: saveAs, editCard: editCard, backdrop: backdrop, media: media)
                return true
            }
        } else {
            reopen = nil
        }
        showCard(image, preferences: preferences, present: present, light: light, mediaURL: mediaURL,
                 exportFolder: exportFolder, reopen: reopen, copy: copy, save: save, edit: edit, pin: pin, text: text,
                 saveAs: saveAs, editCard: editCard, backdrop: backdrop, media: media, backing: backing)
    }

    private final class CaptureBacking {
        var file: FileHandle?
        var mediaURL: URL?
    }

    private func showCard(_ image: CGImage, preferences: QuickAccessPreferences, present: Bool, light: Bool,
                          mediaURL: URL?, exportFolder: URL?, reopen: (() -> Bool)?,
                          copy: @escaping (CGImage) -> Void, save: @escaping (CGImage) -> Void, edit: @escaping (CGImage) -> Void,
                          pin: @escaping (CGImage) -> Void, text: @escaping (CGImage) -> Void,
                          saveAs: ((CGImage) -> Void)?, editCard: ((CGImage, @escaping (CGImage) -> Void) -> Void)?,
                          backdrop: ((CGImage, @escaping (CGImage) -> Void) -> Void)?,
                          media: MediaActions?, backing: CaptureBacking) {
        let percent = min(100, max(0, preferences.sizePercent ?? 50))
        let width = CGFloat(160 + Int((64 * Double(percent) / 100).rounded(.toNearestOrEven)))
        let rect = CGRect(x: 0, y: 0, width: width, height: (width * 10 / 16).rounded(.toNearestOrEven))
        let panel = QuickAccessPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "Quick Access"
        panel.delegate = self
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.acceptsMouseMovedEvents = true
        let card = QuickAccessCard(frame: rect, light: light, showControls: !present)
        let imageView = PromiseThumbnail(image: image, displaySize: rect.size, mediaURL: mediaURL)
        let fileMenu = mediaURL.map { _ in NSMenu() }
        if backing.file != nil {
            imageView.onImageChanged = { image in
                backing.file = try? WinShotApp.spoolLastCapture(FastPNGEncoder.capturePNG(image))
            }
        }
        @inline(never) func onImage(_ run: @escaping (CGImage) -> Void) -> () -> Void {
            { [weak imageView] in
                if let source = imageView?.source { run(source) }
            }
        }
        let copyImage = onImage { source in
            if let media, let url = backing.mediaURL { media.copy(url) } else { copy(source) }
        }
        let editImage = onImage { [weak imageView] source in
            if let media, let url = backing.mediaURL {
                media.edit(url) { [weak imageView] url, frame in
                    guard let imageView, imageView.source != nil else { return }
                    backing.mediaURL = url
                    imageView.replaceMedia(url, frame: frame)
                    if let fileMenu {
                        fileMenu.removeAllItems()
                        CaptureFileActions.addOpenActions(for: url, to: fileMenu)
                    }
                }
                return
            }
            if let editCard { editCard(source) { [weak imageView] in imageView?.replaceImage($0) } }
            else { edit(source) }
        }
        let pinImage = onImage(pin)
        let recognizeImage = onImage(text)
        let saveImage = onImage { source in
            if let media, let url = backing.mediaURL { media.save(url) }
            else { (preferences.promptOnSave == true ? saveAs ?? save : save)(source) }
        }
        panel.copyCapture = copyImage
        panel.editCapture = editImage
        panel.closeCapture = { [weak self, weak panel] in
            if let panel { self?.dismiss(panel) }
        }
        imageView.frame = card.bounds
        imageView.autoresizingMask = [.width, .height]
        imageView.setAccessibilityLabel(mediaURL == nil ? "Capture preview. Drag to save a PNG." : "Recording preview. Drag to copy the video.")
        card.addSubview(imageView)
        let tint = QuickAccessTint()
        tint.wantsLayer = true
        tint.layer?.backgroundColor = ShippedChrome.color(light ? 0x6BECF3FC : 0x400F1219).cgColor
        tint.frame = card.bounds
        tint.autoresizingMask = [.width, .height]
        card.addSubview(tint)
        card.hoverViews = [tint]
        @inline(never) func action(_ title: String, icon: String, rect: CGRect, run: @escaping () -> Void) {
            let button = ChromeButton(title, glyph: "quick-access-\(icon)", width: rect.width,
                                      height: rect.height, glyphOnly: title != "Copy", run: run)
            button.frame = rect
            button.radius = rect.height / 2
            button.face = ShippedChrome.color(light ? 0xCCFFFFFF : 0x96181A20)
            button.hoverFace = ShippedChrome.color(light ? 0x29FFFFFF : 0x70282B32)
            button.pressFace = ShippedChrome.color(light ? 0x90EFF3F8 : 0x90383C44)
            button.edge = ShippedChrome.color(light ? 0xF5FFFFFF : 0x24FFFFFF)
            button.ink = ShippedChrome.color(light ? 0xFF111820 : 0xFFF7F9FC)
            card.addSubview(button)
            card.hoverViews.append(button)
        }
        let near: CGFloat = 9, far = width - 37, top = rect.height - 37
        action("Pin", icon: "pin", rect: CGRect(x: near, y: top, width: 28, height: 28), run: pinImage)
        action("Close", icon: "close", rect: CGRect(x: far, y: top, width: 28, height: 28)) { [weak self, weak panel] in
            if let panel { self?.dismiss(panel) }
        }
        action("Edit", icon: "edit", rect: CGRect(x: near, y: near, width: 28, height: 28), run: editImage)
        action("Save", icon: "save", rect: CGRect(x: far, y: near, width: 28, height: 28), run: saveImage)
        action("Copy", icon: "copy", rect: CGRect(x: rect.midX - 39, y: rect.midY - 13.5, width: 78, height: 27), run: copyImage)
        let menu = NSMenu()
        menu.addItem(PropertyMenuItem(title: mediaURL == nil ? "Open Annotate tool" : "Open recording editor", run: editImage))
        menu.addItem(PropertyMenuItem(title: "Pin to the screen", run: pinImage))
        menu.addItem(PropertyMenuItem(title: "Extract text", run: recognizeImage))
        if mediaURL == nil {
            if let backdrop {
                menu.addItem(PropertyMenuItem(title: "Add backdrop…", run: onImage { [weak imageView] source in
                    backdrop(source) { [weak imageView] image in imageView?.replaceImage(image) }
                }))
            }
            for (title, transform) in [
                ("Rotate Right", CanvasTransform.rotation(.pi / 2)), ("Rotate Left", .rotation(-.pi / 2)),
                ("Flip Horizontal", .flip(horizontal: true)), ("Flip Vertical", .flip(horizontal: false))
            ] {
                menu.addItem(PropertyMenuItem(title: title, run: onImage { [weak imageView] source in
                    do { imageView?.replaceImage(try CaptureFileActions.transformed(source, by: transform)) }
                    catch { NSApp.presentError(error) }
                }))
            }
            menu.addItem(PropertyMenuItem(title: "Resize…") { [weak imageView] in imageView?.resizeImage() })
            menu.addItem(PropertyMenuItem(title: "Print…", run: onImage { CaptureFileActions.printImage($0) }))
        }
        if let saveAs { menu.addItem(PropertyMenuItem(title: "Save As…", run: onImage(saveAs))) }
        if let mediaURL, let fileMenu {
            CaptureFileActions.addOpenActions(for: mediaURL, to: fileMenu)
            let file = NSMenuItem(title: "Recording file", action: nil, keyEquivalent: "")
            file.submenu = fileMenu
            menu.addItem(file)
            menu.addItem(PropertyMenuItem(title: "Move to Trash…") { [weak self, weak panel] in
                guard let panel, let mediaURL = backing.mediaURL else { return }
                let alert = NSAlert()
                alert.messageText = "Move this recording to the Trash?"
                alert.informativeText = mediaURL.lastPathComponent
                alert.addButton(withTitle: "Move to Trash").hasDestructiveAction = true
                alert.addButton(withTitle: "Cancel")
                NSApp.activate()
                guard alert.runModal() == .alertFirstButtonReturn else { return }
                do {
                    try FileManager.default.trashItem(at: mediaURL, resultingItemURL: nil)
                    self?.dismiss(panel, remember: false)
                } catch { NSApp.presentError(error) }
            })
        }
        menu.addItem(PropertyMenuItem(title: "Share…") { [weak card, weak imageView] in
            guard let card, let image = imageView?.source else { return }
            let mediaURL = backing.mediaURL
            if let mediaURL, !FileManager.default.fileExists(atPath: mediaURL.path) {
                NSApp.presentError(CocoaError(.fileNoSuchFile, userInfo: [NSURLErrorKey: mediaURL]))
                return
            }
            let payload: Any = mediaURL.map { $0 as Any } ?? Images.appKit(image)
            NSSharingServicePicker(items: [payload]).show(relativeTo: card.bounds, of: card, preferredEdge: .minY)
        })
        menu.addItem(.separator())
        menu.addItem(PropertyMenuItem(title: "Save", run: saveImage))
        menu.addItem(PropertyMenuItem(title: "Save all…") { [weak self] in self?.chooseExportFolder(exportFolder) })
        menu.addItem(.separator())
        menu.addItem(PropertyMenuItem(title: "Hide stack") { [weak self] in self?.hide() })
        menu.addItem(PropertyMenuItem(title: "Close all") { [weak self] in self?.dismiss() })
        menu.addItem(PropertyMenuItem(title: "Close") { [weak self, weak panel] in
            if let panel { self?.dismiss(panel) }
        })
        card.menu = menu
        imageView.menu = menu
        card.onHover = { [weak self, weak panel, weak imageView] hovered in
            imageView?.setFrosted(hovered)
            if present, let panel { self?.scheduleTimeout(panel, hovering: hovered) }
        }
        if preferences.closeAfterDrag == true {
            imageView.onSuccessfulDrag = { [weak self, weak panel] in
                if let panel { self?.dismiss(panel) }
            }
        }
        card.setHovered(!present)
        panel.contentView = card
        panel.invalidateShadow()
        let screens = displayFrames()
        let frame = preferences.followPointerDisplay == false ? screens.fixed : screens.active
        let onTimeout: () -> Void
        switch preferences.timeoutAction ?? .close {
        case .close: onTimeout = {}
        case .save: onTimeout = saveImage
        case .copy: onTimeout = copyImage
        }
        let export: (URL) throws -> Void = { [weak imageView] folder in
            if let mediaURL = backing.mediaURL {
                let name = mediaURL.deletingPathExtension().lastPathComponent
                let ext = mediaURL.pathExtension
                _ = try CaptureFilename.claim(name, extension: ext) { candidate -> Bool? in
                    do {
                        try FileManager.default.copyItem(at: mediaURL, to: folder.appendingPathComponent(candidate))
                        return true
                    } catch let error as CocoaError where error.code == .fileWriteFileExists {
                        return nil
                    }
                }
            } else if let image = imageView?.source {
                try LocalStore(directory: folder).saveCapture(Images.png(image), in: folder,
                                                               name: "WinShot Capture", extension: "png")
            }
        }
        cards.insert(Card(panel: panel, screen: frame, corner: preferences.placement, duration: preferences.timeout,
                          onTimeout: onTimeout, export: export, reopen: reopen), at: 0)
        if cards.count > 5 {
            if let oldest = cards.last?.panel { dismiss(oldest, remember: false) }
        }
        positionCards()
        if present {
            if hidden { _ = restore() }
            else {
                panel.orderFrontRegardless()
                scheduleTimeout(panel, hovering: false)
            }
        }
    }

    @inline(never) private func scheduleTimeout(_ panel: NSPanel, hovering: Bool) {
        guard let index = cards.firstIndex(where: { $0.panel === panel }), cards[index].duration > 0 else { return }
        cards[index].timeout?.cancel()
        cards[index].timeout = nil
        guard !hovering else { return }
        let duration = cards[index].duration
        cards[index].timeout = Task { [weak self, weak panel] in
            do { try await Task.sleep(for: .seconds(duration)) }
            catch { return }
            guard let self, let panel, let action = cards.first(where: { $0.panel === panel })?.onTimeout else { return }
            action()
            dismiss(panel)
        }
    }

    @inline(never) private func positionCards() {
        var heights: [String: [ScreenCorner: CGFloat]] = [:]
        for (index, card) in cards.enumerated() {
            let frame = card.screen
            (card.panel.contentView as? QuickAccessCard)?.setStackCount(index == 0 ? cards.count : 1)
            let key = NSStringFromRect(frame)
            let offset = min(heights[key]?[card.corner] ?? 16, max(0, frame.height - card.panel.frame.height - 16))
            let size = card.panel.frame.size
            let origin = card.corner.origin(in: frame, size: size, inset: 16, verticalInset: offset)
            if !frame.isEmpty {
                card.panel.setFrameOrigin(CGPoint(
                    x: min(max(frame.minX, frame.maxX - size.width), max(frame.minX, origin.x)),
                    y: min(max(frame.minY, frame.maxY - size.height), max(frame.minY, origin.y))
                ))
            }
            heights[key, default: [:]][card.corner] = offset + card.panel.frame.height + 12
        }
    }

    private func releaseCard(_ panel: NSPanel, remember: Bool) {
        guard let index = cards.firstIndex(where: { $0.panel === panel }) else { return }
        let card = cards.remove(at: index)
        card.timeout?.cancel()
        if remember { closed = card.reopen }
        panel.delegate = nil
        (panel as? QuickAccessPanel)?.releaseActions()
        (panel.contentView as? QuickAccessCard)?.releaseImage()
        panel.contentView = nil
        positionCards()
        IdleMemory.schedule()
    }

    func dismiss(_ panel: NSPanel, remember: Bool = true) {
        releaseCard(panel, remember: remember)
        panel.dismissSurface()
    }

    func dismiss() {
        closed = cards.first?.reopen ?? closed
        for panel in cards.map(\.panel) { dismiss(panel, remember: false) }
        hidden = false
    }

    private func hide() {
        hidden = true
        for index in cards.indices {
            cards[index].timeout?.cancel()
            cards[index].timeout = nil
            cards[index].panel.orderOut(nil)
        }
    }

    @discardableResult
    func restore() -> Bool {
        if hidden {
            hidden = false
            for card in cards {
                card.panel.orderFrontRegardless()
                scheduleTimeout(card.panel, hovering: false)
            }
            return !cards.isEmpty
        }
        guard let reopen = closed else { return false }
        closed = nil
        return reopen()
    }

    private func chooseExportFolder(_ folder: URL?) {
        let picker = NSOpenPanel()
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.canCreateDirectories = true
        picker.directoryURL = folder
        picker.prompt = "Save all"
        NSApp.activate()
        guard picker.runModal() == .OK, let destination = picker.url else { return }
        do { try exportAll(to: destination) }
        catch { NSApp.presentError(error) }
    }

    func exportAll(to folder: URL) throws {
        for card in cards { try card.export(folder) }
    }

    func windowWillClose(_ notification: Notification) {
        if let panel = notification.object as? NSPanel { releaseCard(panel, remember: true) }
    }

}

private final class QuickAccessPanel: NSPanel {
    var copyCapture: (() -> Void)?
    var editCapture: (() -> Void)?
    var closeCapture: (() -> Void)?

    override var canBecomeKey: Bool { true }

    func releaseActions() {
        copyCapture = nil
        editCapture = nil
        closeCapture = nil
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if modifiers == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "c": copyCapture?(); return
            case "e": editCapture?(); return
            default: break
            }
        } else if modifiers.isEmpty, event.keyCode == 53 {
            closeCapture?()
            return
        }
        super.keyDown(with: event)
    }
}

private final class QuickAccessTint: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class QuickAccessCard: NSView {
    var hoverViews: [NSView] = []
    private lazy var countLabel = ShippedChrome.label("", size: 11, weight: .semibold)

    func setStackCount(_ count: Int) {
        if count > 1 {
            countLabel.stringValue = "\(count)"
            countLabel.alignment = .center
            countLabel.setAccessibilityLabel("\(count) captures")
            countLabel.frame = CGRect(x: bounds.midX - 15, y: bounds.maxY - 28, width: 30, height: 18)
            countLabel.wantsLayer = true
            countLabel.layer?.backgroundColor = ShippedChrome.chrome.cgColor
            countLabel.layer?.cornerRadius = 8
            if countLabel.superview == nil { addSubview(countLabel) }
        } else { countLabel.removeFromSuperview() }
    }
    private var tracking: NSTrackingArea?
    private let showControls: Bool
    var onHover: ((Bool) -> Void)?

    init(frame: CGRect, light: Bool, showControls: Bool) {
        self.showControls = showControls
        super.init(frame: frame)
        ShippedChrome.clipCorners(of: self, radius: 11)
        layer?.borderWidth = 1
        layer?.borderColor = ShippedChrome.color(light ? 0x26111820 : 0x2EFFFFFF).cgColor
        layer?.backgroundColor = ShippedChrome.color(light ? 0xFFEEF4FF : 0xFF1C1C1E).cgColor
    }

    required init?(coder: NSCoder) { nil }
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        layer?.borderWidth = 1 / (window?.backingScaleFactor ?? 1)
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited], owner: self)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { setHovered(true) }
    override func mouseExited(with event: NSEvent) { setHovered(false) }
    func releaseImage() {
        onHover = nil
        menu = nil
        for view in subviews {
            (view as? PromiseThumbnail)?.releaseImage()
            view.removeFromSuperview()
        }
        hoverViews.removeAll()
        layer?.contents = nil
    }

    func setHovered(_ value: Bool) {
        let visible = value || showControls
        hoverViews.forEach { $0.isHidden = !visible }
        onHover?(visible)
    }
}

@MainActor
final class ImageFilePromise: NSObject, NSFilePromiseProviderDelegate {
    private static let shared = ImageFilePromise()
    private struct Payload { let image: CGImage }

    static func make(_ image: CGImage) -> NSFilePromiseProvider {
        let provider = NSFilePromiseProvider(fileType: UTType.png.identifier, delegate: shared)
        provider.userInfo = Payload(image: image)
        return provider
    }

    static func preview(_ provider: NSFilePromiseProvider) -> NSImage? {
        (provider.userInfo as? Payload).map { Images.appKit($0.image) }
    }

    nonisolated func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        "WinShot Capture.png"
    }

    nonisolated func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL,
                                         completionHandler: @escaping (Error?) -> Void) {
        do {
            guard let payload = provider.userInfo as? Payload else { throw WinShotError.message("The capture is unavailable.") }
            try Images.png(payload.image).write(to: url, options: .atomic)
            completionHandler(nil)
        } catch { completionHandler(error) }
    }
}

private final class PromiseThumbnail: NSImageView, NSDraggingSource {
    override var needsPanelToBecomeKey: Bool { true }
    private(set) var source: CGImage?
    private let previewSize: CGSize
    private var mediaURL: URL?
    private var original: NSImage?
    private var frosted: NSImage?
    var onSuccessfulDrag: (() -> Void)?
    var onImageChanged: ((CGImage) -> Void)?

    init(image: CGImage, displaySize: CGSize, mediaURL: URL?) {
        previewSize = displaySize
        self.mediaURL = mediaURL
        super.init(frame: .zero)
        replaceImage(image)
        imageScaling = .scaleProportionallyUpOrDown
    }

    func replaceImage(_ image: CGImage) {
        guard mediaURL == nil || source == nil else { return }
        source = image
        original = nil
        frosted = nil
        let scale = min(1, previewSize.width * 2 / CGFloat(image.width), previewSize.height * 2 / CGFloat(image.height))
        if let context = Images.context(max(1, Int(CGFloat(image.width) * scale)), max(1, Int(CGFloat(image.height) * scale))) {
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: context.width, height: context.height))
            original = context.makeImage().map(Images.appKit)
        }
        self.image = original
        onImageChanged?(image)
    }

    func replaceMedia(_ url: URL, frame: CGImage) {
        source = nil
        mediaURL = url
        replaceImage(frame)
    }

    func resizeImage() {
        guard let source else { return }
        CaptureFileActions.resize(source) { [weak self] in self?.replaceImage($0) }
    }

    required init?(coder: NSCoder) { nil }

    func releaseImage() {
        image = nil
        original = nil
        frosted = nil
        source = nil
        layer?.contents = nil
        menu = nil
        onSuccessfulDrag = nil
        onImageChanged = nil
    }

    func setFrosted(_ hover: Bool) {
        if hover, frosted == nil, let source = source {
            let scale = min(previewSize.width / CGFloat(source.width), previewSize.height / CGFloat(source.height))
            let width = max(1, Int(CGFloat(source.width) * scale * 2))
            let height = max(1, Int(CGFloat(source.height) * scale * 2))
            if let small = Images.context(max(1, width / 12), max(1, height / 12)),
               let large = Images.context(width, height) {
                // Resample within the thumbnail extent so opaque edges stay opaque.
                small.interpolationQuality = .medium
                small.draw(source, in: CGRect(x: 0, y: 0, width: small.width, height: small.height))
                if let reduced = small.makeImage() {
                    large.interpolationQuality = .medium
                    large.draw(reduced, in: CGRect(x: 0, y: 0, width: width, height: height))
                    frosted = large.makeImage().map(Images.appKit)
                }
            }
        }
        image = hover ? frosted ?? original : original
    }

    override func mouseDragged(with event: NSEvent) {
        guard let source else { return }
        let writer: NSPasteboardWriting = mediaURL.map { $0 as NSURL } ?? ImageFilePromise.make(source)
        let item = NSDraggingItem(pasteboardWriter: writer)
        item.setDraggingFrame(bounds, contents: image)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        if !operation.isEmpty { onSuccessfulDrag?() }
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
}

private final class PinPanel: RecordingPanel, NSWindowDelegate {
    func constrainToVisibleDisplay() {
        let center = CGPoint(x: frame.midX, y: frame.midY)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? self.screen ?? NSScreen.main else { return }
        let available = screen.visibleFrame
        let scale = min(1, available.width / frame.width, available.height / frame.height)
        if scale < 1 {
            resizeSurface(to: CGSize(width: floor(frame.width * scale), height: floor(frame.height * scale)))
        }
        let x = min(max(available.minX, frame.origin.x), max(available.minX, available.maxX - frame.width))
        let y = min(max(available.minY, frame.origin.y), max(available.minY, available.maxY - frame.height))
        let origin = CGPoint(x: x, y: y)
        if origin != frame.origin { setFrameOrigin(origin) }
    }

    func windowDidEndLiveResize(_ notification: Notification) { constrainToVisibleDisplay() }
    override func sendEvent(_ event: NSEvent) {
        super.sendEvent(event)
        if event.type == .leftMouseUp || event.type == .keyDown { constrainToVisibleDisplay() }
    }
}

@MainActor
final class Pins: NSObject, NSWindowDelegate {
    private var panels: [NSPanel] = []

    func add(_ image: CGImage, rounded: Bool = true, shadow: Bool = true, border: Bool = false,
             edit: @escaping () -> Void, copy: @escaping () -> Void, save: @escaping () -> Void) {
        let available = (NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main)?.visibleFrame
            ?? CGRect(x: 0, y: 0, width: 900, height: 600)
        let scale = min(1, available.width * 0.6 / CGFloat(image.width), available.height * 0.6 / CGFloat(image.height))
        let size = CGSize(width: max(80, (CGFloat(image.width) * scale).rounded()),
                          height: max(60, (CGFloat(image.height) * scale).rounded()))
        let panel = PinPanel.floating(size: size, canActivate: false)
        panel.delegate = panel
        panel.title = "Pinned Capture"
        panel.delegate = self
        panel.hasShadow = shadow
        panel.isMovableByWindowBackground = true
        let pin = PinSurface(size: size, image: image, rounded: rounded)
        pin.layer?.borderWidth = border ? 1 : 0
        pin.layer?.borderColor = ShippedChrome.line.cgColor
        pin.changeScale = { [weak panel] factor in
            guard let panel else { return }
            let visible = panel.screen?.visibleFrame ?? available
            let scale = min(visible.width / panel.frame.width, visible.height / panel.frame.height,
                            max(factor, 80 / panel.frame.width, 60 / panel.frame.height))
            panel.resizeSurface(to: CGSize(width: panel.frame.width * scale, height: panel.frame.height * scale))
            panel.constrainToVisibleDisplay()
        }
        pin.reset = { [weak panel] in
            panel?.resizeSurface(to: size)
            panel?.alphaValue = 1
            panel?.constrainToVisibleDisplay()
        }
        pin.edit = edit
        pin.copy = copy
        pin.save = save
        pin.lock = { [weak panel] in
            panel?.ignoresMouseEvents = true
            panel?.isMovable = false
        }
        pin.close = { [weak panel] in panel?.close() }
        pin.installToolbar()
        panel.installSurface(pin)
        panel.initialFirstResponder = pin
        let offset = CGFloat(panels.count % 8) * 18
        panel.setFrameOrigin(CGPoint(x: (available.midX - size.width / 2 + offset).rounded(),
                                     y: (available.midY - size.height / 2 - offset).rounded()))
        panel.constrainToVisibleDisplay()
        panel.orderFrontRegardless()
        panels.append(panel)
    }

    func toggleVisibility() {
        let hide = panels.contains(where: \.isVisible)
        for panel in panels {
            if hide { panel.orderOut(nil) } else { panel.orderFrontRegardless() }
        }
    }

    func unlock() {
        for panel in panels { panel.ignoresMouseEvents = false; panel.isMovable = true }
    }

    func closeAll() {
        for panel in panels { panel.close() }
    }

    func windowWillClose(_ notification: Notification) {
        guard let panel = notification.object as? NSPanel else { return }
        panels.removeAll { $0 === panel }
        panel.initialFirstResponder = nil
        panel.makeFirstResponder(nil)
        panel.contentView?.layer?.contents = nil
        panel.contentView = nil
        IdleMemory.schedule()
    }
}

private final class PinSurface: NSView {
    var changeScale: ((CGFloat) -> Void)?
    var reset: (() -> Void)?
    var edit: (() -> Void)?
    var copy: (() -> Void)?
    var save: (() -> Void)?
    var lock: (() -> Void)?
    var close: (() -> Void)?
    private let toolbar = ShippedChrome.surface(ShippedChrome.color(0xF5262628), radius: 12, border: ShippedChrome.line)
    private var tracking: NSTrackingArea?
    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { true }

    init(size: CGSize, image: CGImage, rounded: Bool) {
        super.init(frame: CGRect(origin: .zero, size: size))
        ShippedChrome.clipCorners(of: self, radius: rounded ? 7 : 0)
        let thumbnail = NSImageView(image: Images.appKit(image))
        thumbnail.imageScaling = .scaleProportionallyUpOrDown
        thumbnail.frame = bounds
        thumbnail.autoresizingMask = [.width, .height]
        addSubview(thumbnail)
    }

    required init?(coder: NSCoder) { nil }

    func installToolbar() {
        toolbar.frame = CGRect(x: bounds.midX - 91, y: max(0, bounds.maxY - 40), width: 182, height: 34)
        toolbar.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin]
        toolbar.isHidden = true
        let entries: [(String, String, () -> Void)] = [
            ("Edit", "quick-access-edit", { [weak self] in self?.edit?() }),
            ("Copy", "quick-access-copy", { [weak self] in self?.copy?() }),
            ("Save", "quick-access-save", { [weak self] in self?.save?() }),
            ("Lock", "Lock", { [weak self] in self?.lock?() }),
            ("Close", "quick-access-close", { [weak self] in self?.close?() })
        ]
        let menu = NSMenu()
        for (index, entry) in entries.enumerated() {
            let button = ChromeButton(entry.0, glyph: entry.1, width: 32, height: 28, glyphOnly: true, run: entry.2)
            button.frame.origin = CGPoint(x: 7 + CGFloat(index) * 34, y: 3)
            toolbar.addSubview(button)
            if index == 4 { menu.addItem(.separator()) }
            menu.addItem(PropertyMenuItem(title: entry.0, run: entry.2))
        }
        addSubview(toolbar)
        self.menu = menu
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { toolbar.isHidden = false }
    override func mouseExited(with event: NSEvent) { toolbar.isHidden = true }
    override func scrollWheel(with event: NSEvent) {
        let amount = min(12, max(-12, event.scrollingDeltaY))
        if event.modifierFlags.intersection([.command, .control]).isEmpty {
            changeScale?(exp(amount * 0.035))
        } else if let window {
            window.alphaValue = min(1, max(0.15, window.alphaValue + amount * 0.015))
        }
    }

    override func keyDown(with event: NSEvent) {
        let distance: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
        let origin = window?.frame.origin ?? .zero
        if event.modifierFlags.intersection([.command, .control]).isEmpty {
            switch event.keyCode {
            case 53: close?()
            case 123: window?.setFrameOrigin(CGPoint(x: origin.x - distance, y: origin.y))
            case 124: window?.setFrameOrigin(CGPoint(x: origin.x + distance, y: origin.y))
            case 125: window?.setFrameOrigin(CGPoint(x: origin.x, y: origin.y - distance))
            case 126: window?.setFrameOrigin(CGPoint(x: origin.x, y: origin.y + distance))
            default: super.keyDown(with: event)
            }
        } else {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "l": lock?()
            case "c": copy?()
            case "s": save?()
            case "0": reset?()
            default: super.keyDown(with: event)
            }
        }
    }
}
