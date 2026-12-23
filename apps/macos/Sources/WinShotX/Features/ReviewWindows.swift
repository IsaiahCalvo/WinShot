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
    @MainActor struct FileActions {
        var open: (URL) -> Void = CaptureFileActions.openInDefaultApplication
        var chooseApplication: (URL) -> Void = CaptureFileActions.chooseApplication
        var reveal: (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
        var trash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
        var report: (Error) -> Void = { Toast.report($0) }
        var share: (Any, QuickAccessCard) -> Void = { payload, card in
            let picker = NSSharingServicePicker(items: [payload])
            card.sharingPicker = picker
            picker.show(relativeTo: card.bounds, of: card, preferredEdge: .minX)
        }
    }

    struct MediaActions {
        let copy: (URL) -> Void
        let save: (URL) -> Void
        let edit: (URL, @escaping (URL, CGImage) -> Void) -> Void
    }

    private struct Card {
        let panel: QuickAccessPanel
        let screen: NSRect
        let corner: ScreenCorner
        let duration: Int
        let onTimeout: () -> Void
        let export: (URL) throws -> Void
        let reopen: (() -> Bool)?
        let clearTemporaryFile: () -> Void
        var timeout: Task<Void, Never>?
    }

    private var cards: [Card] = []
    private var departing: [QuickAccessPanel] = []
    private var closed: (() -> Bool)?
    private var hidden = false
    var panel: NSPanel? { cards.first?.panel }
    let hoverKeys = HoverKeys()
    let tallPreview = TallPreview()
    private weak var hoverOwner: NSPanel?
    /// The card whose "Extract text" was last chosen, so the answer can show on it.
    private(set) weak var textCard: QuickAccessCard?
    private let displayFrames: @MainActor () -> (fixed: CGRect, active: CGRect)
    private let files: FileActions

    init(files: FileActions? = nil, displayFrames: @escaping @MainActor () -> (fixed: CGRect, active: CGRect) = {
        let screens = NSScreen.screens
        let fixed = screens.first?.visibleFrame ?? .zero
        let active = screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        return (fixed, active?.visibleFrame ?? fixed)
    }) {
        self.files = files ?? FileActions()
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
              saveAs: ((CGImage) -> Void)? = nil, fileURL: URL? = nil,
              saveFile: ((CGImage, Bool) -> URL?)? = nil, editCard: ((CGImage, @escaping (CGImage) -> Void) -> Void)? = nil,
              backdrop: ((CGImage, @escaping (CGImage) -> Void) -> Void)? = nil, media: MediaActions? = nil,
              editSession: ((CGImage, @escaping (CGImage) -> Void, @escaping () -> Void) -> Void)? = nil) {
        let reopen: (() -> Bool)?
        let backing = CaptureBacking()
        backing.mediaURL = mediaURL
        backing.savedURL = fileURL
        if present, let file = restoreImage ?? (try? WinShotApp.spoolLastCapture(FastPNGEncoder.capturePNG(image))) {
            backing.file = file
            reopen = { [weak self] in
                guard let self, let file = backing.file, let source = try? WinShotApp.readCapture(file) else { return false }
                show(source, preferences: preferences, light: light, mediaURL: backing.mediaURL, exportFolder: exportFolder,
                     restoreImage: file, copy: copy, save: save, edit: edit, pin: pin, text: text,
                     saveAs: saveAs, fileURL: backing.savedURL, saveFile: saveFile, editCard: editCard, backdrop: backdrop, media: media, editSession: editSession)
                return true
            }
        } else {
            reopen = nil
        }
        showCard(image, preferences: preferences, present: present, light: light, mediaURL: mediaURL,
                 exportFolder: exportFolder, reopen: reopen, copy: copy, save: save, edit: edit, pin: pin, text: text,
                 saveAs: saveAs, saveFile: saveFile, editCard: editCard, backdrop: backdrop, media: media, editSession: editSession, backing: backing)
    }

    private final class CaptureBacking {
        var file: FileHandle?
        var mediaURL: URL?
        var savedURL: URL?
        var temporaryURL: URL?

        func clearTemporaryFile() {
            guard let temporaryURL else { return }
            try? FileManager.default.removeItem(at: temporaryURL.deletingLastPathComponent())
            self.temporaryURL = nil
        }

        deinit { clearTemporaryFile() }
    }

    private func showCard(_ image: CGImage, preferences: QuickAccessPreferences, present: Bool, light: Bool,
                          mediaURL: URL?, exportFolder: URL?, reopen: (() -> Bool)?,
                          copy: @escaping (CGImage) -> Void, save: @escaping (CGImage) -> Void, edit: @escaping (CGImage) -> Void,
                          pin: @escaping (CGImage) -> Void, text: @escaping (CGImage) -> Void,
                          saveAs: ((CGImage) -> Void)?, saveFile: ((CGImage, Bool) -> URL?)?,
                          editCard: ((CGImage, @escaping (CGImage) -> Void) -> Void)?,
                          backdrop: ((CGImage, @escaping (CGImage) -> Void) -> Void)?,
                          media: MediaActions?, editSession: ((CGImage, @escaping (CGImage) -> Void, @escaping () -> Void) -> Void)?,
                          backing: CaptureBacking) {
        let percent = min(100, max(0, preferences.sizePercent ?? 50))
        let longSide = CGFloat(160 + Int((64 * Double(percent) / 100).rounded(.toNearestOrEven)))
        let scale = longSide / CGFloat(max(image.width, image.height))
        let rect = CGRect(x: 0, y: 0, width: max(80, (CGFloat(image.width) * scale).rounded()),
                          height: max(80, (CGFloat(image.height) * scale).rounded()))
        let width = rect.width
        let panel = QuickAccessPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "Quick Access"
        panel.animationBehavior = .none
        panel.appearance = NSAppearance(named: light ? .aqua : .darkAqua)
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
        imageView.onImageChanged = { image in
            backing.clearTemporaryFile()
            backing.savedURL = nil
            if backing.file != nil {
                backing.file = try? WinShotApp.spoolLastCapture(FastPNGEncoder.capturePNG(image))
            }
        }
        @inline(never) func onImage(_ run: @escaping (CGImage) -> Void) -> () -> Void {
            { [weak imageView] in
                if let source = imageView?.source { run(source) }
            }
        }
        let copyImage = onImage { [weak card] source in
            if let media, let url = backing.mediaURL { media.copy(url) } else { copy(source) }
            card?.markCopied()
        }
        let editImage = onImage { [weak self, weak panel, weak imageView] source in
            if let media, let url = backing.mediaURL {
                media.edit(url) { [weak imageView] url, frame in
                    guard let imageView, imageView.source != nil else { return }
                    backing.mediaURL = url
                    imageView.replaceMedia(url, frame: frame)
                }
                return
            }
            if let editSession, let panel, let self {
                stepAside(panel, true)
                editSession(source, { [weak imageView] in imageView?.replaceImage($0) }) { [weak self, weak panel] in
                    if let panel { self?.stepAside(panel, false) }
                }
            } else if let editCard { editCard(source) { [weak imageView] in imageView?.replaceImage($0) } }
            else { edit(source) }
        }
        let pinImage = onImage(pin)
        let recognize = onImage(text)
        let recognizeImage = { [weak self, weak card] in
            self?.textCard = card
            recognize()
        }
        let saveImage = onImage { source in
            if let media, let url = backing.mediaURL { media.save(url) }
            else if let saveFile {
                if let url = saveFile(source, preferences.promptOnSave == true) { backing.savedURL = url }
            } else { (preferences.promptOnSave == true ? saveAs ?? save : save)(source) }
        }
        let saveAsImage = onImage { source in
            if let media, let url = backing.mediaURL { media.save(url) }
            else if let saveFile {
                if let url = saveFile(source, true) { backing.savedURL = url }
            } else { (saveAs ?? save)(source) }
        }
        let closeCard = { [weak self, weak panel] in
            if let panel { self?.dismiss(panel) }
        }
        card.edit = editImage
        imageView.click = card.click
        imageView.edit = { [weak card] in card?.edit?() }
        imageView.contextOwner = card
        panel.initialFirstResponder = card
        imageView.frame = card.bounds
        imageView.autoresizingMask = [.width, .height]
        imageView.setAccessibilityLabel(mediaURL == nil ? "Capture preview. Drag to save a PNG." : "Recording preview. Drag to copy the video.")
        card.addSubview(imageView)
        let tint = QuickAccessTint()
        tint.contextOwner = card
        tint.wantsLayer = true
        tint.layer?.backgroundColor = ShippedChrome.color(light ? 0x6BECF3FC : 0x400F1219).cgColor
        tint.frame = card.bounds
        tint.autoresizingMask = [.width, .height]
        card.addSubview(tint)
        card.hoverViews = [tint]
        @inline(never) func action(_ title: String, icon: String, rect: CGRect, run: @escaping () -> Void) {
            let button = ContextChromeButton(title, glyph: "quick-access-\(icon)", width: rect.width,
                                      height: rect.height, glyphOnly: title != "Copy", run: run)
            button.contextOwner = card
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
        if mediaURL == nil {
            action("Pin", icon: "pin", rect: CGRect(x: near, y: top, width: 28, height: 28), run: pinImage)
        }
        action("Close", icon: "close", rect: CGRect(x: far, y: top, width: 28, height: 28)) { [weak self, weak panel] in
            if let panel { self?.dismiss(panel) }
        }
        action("Edit", icon: "edit", rect: CGRect(x: near, y: near, width: 28, height: 28), run: editImage)
        action("Save", icon: "save", rect: CGRect(x: far, y: near, width: 28, height: 28), run: saveImage)
        action("Copy", icon: "copy", rect: CGRect(x: rect.midX - 39, y: rect.midY - 13.5, width: 78, height: 27), run: copyImage)
        let menu = NSMenu()
        func row(_ title: String, _ key: String = "", modifiers: NSEvent.ModifierFlags = .command,
                 icon: String? = nil, run: @escaping () -> Void) {
            let item = PropertyMenuItem(title: title, run: run)
            item.keyEquivalent = key
            item.keyEquivalentModifierMask = modifiers
            if let icon {
                item.image = ShippedGlyph.image("quick-access-\(icon)")
                item.image?.isTemplate = true
            }
            menu.addItem(item)
        }
        let background = onImage { [weak imageView] source in
            backdrop?(source) { [weak imageView] image in imageView?.replaceImage(image) }
        }
        let fileAction: (@escaping (URL) -> Void) -> () -> Void = { [weak imageView, files] action in
            {
                do {
                    let url: URL
                    if let existing = backing.mediaURL ?? backing.savedURL {
                        url = try CaptureFileActions.requireFile(existing)
                    } else if let temporary = backing.temporaryURL, FileManager.default.fileExists(atPath: temporary.path) {
                        url = temporary
                    } else if backing.mediaURL == nil, let image = imageView?.source {
                        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                        url = folder.appendingPathComponent("WinShot Capture.png")
                        backing.temporaryURL = url
                        do { try Images.png(image).write(to: url, options: .atomic) }
                        catch { backing.clearTemporaryFile(); throw error }
                    } else { throw CocoaError(.fileNoSuchFile) }
                    action(url)
                } catch {
                    (imageView?.contextOwner as? QuickAccessCard)?.flash("Couldn’t access the file")
                    files.report(error)
                }
            }
        }
        if mediaURL != nil {
            row("Open", run: fileAction(files.open))
            if media != nil { row("Edit video", "e", run: editImage) }
            menu.addItem(.separator())
            row("Save a copy…", "s", run: saveAsImage)
        } else {
            row("Open Annotate tool", "e", icon: "edit", run: editImage)
            row("Pin to the screen", "p", modifiers: [], icon: "pin", run: pinImage)
            row("Extract text", "o", modifiers: [], icon: "text", run: recognizeImage)
            row("Add background", "b", modifiers: [], icon: "background", run: background)
            menu.addItem(.separator())
            for (title, icon, transform) in [
                ("Rotate left", "rotate-left", CanvasTransform.rotation(-.pi / 2)),
                ("Rotate right", "rotate-right", .rotation(.pi / 2)),
                ("Flip horizontal", "flip-horizontal", .flip(horizontal: true)),
                ("Flip vertical", "flip-vertical", .flip(horizontal: false))
            ] {
                row(title, icon: icon, run: onImage { [weak imageView] source in
                    do { imageView?.replaceImage(try CaptureFileActions.transformed(source, by: transform)) }
                    catch { Toast.report(error) }
                })
            }
            row("Resize…", icon: "resize") { [weak imageView] in imageView?.resizeImage() }
            menu.addItem(.separator())
            row("Print…", run: onImage { CaptureFileActions.printImage($0) })
            row("Save", "s", run: saveImage)
            row("Save as…", run: saveAsImage)
        }
        menu.addItem(.separator())
        if mediaURL == nil { row("Open", run: fileAction(files.open)) }
        row("Open with…", run: fileAction(files.chooseApplication))
        row("Show in Finder", run: fileAction(files.reveal))
        row("Move to Trash") { [weak self, weak panel, files] in
            guard let panel else { return }
            if let url = backing.mediaURL ?? backing.savedURL ?? backing.temporaryURL {
                do { try files.trash(CaptureFileActions.requireFile(url)) }
                catch { files.report(error); return }
            }
            self?.dismiss(panel, remember: false)
        }
        menu.addItem(.separator())
        row("Share…") { [weak card, weak imageView, files] in
            guard let card, let image = imageView?.source else { return }
            do {
                let payload: Any
                if let url = backing.mediaURL { payload = try CaptureFileActions.requireFile(url) }
                else { payload = Images.appKit(image) }
                files.share(payload, card)
            } catch { files.report(error) }
        }
        menu.addItem(.separator())
        row("Save all…") { [weak self] in self?.chooseExportFolder(exportFolder) }
        row("Close all") { [weak self] in self?.dismiss() }
        row("Temporarily hide") { [weak self] in self?.hide() }
        row("Close", "w", run: closeCard)
        card.menu = menu
        card.keyActions = ["⌘c": copyImage, "c": copyImage, "s": saveImage,
                           "⌘s": saveImage, "⌘w": closeCard, "\u{1b}": closeCard]
        if mediaURL == nil || media != nil { card.keyActions["⌘e"] = editImage }
        if mediaURL == nil {
            card.keyActions.merge(["e": editImage, "p": pinImage, "o": recognizeImage, "b": background]) { _, new in new }
        }
        card.onHoverFrame = { [weak imageView] in imageView?.setFrosted($0) }
        card.onHover = { [weak self, weak panel, weak imageView] hovered in
            if present, let panel { self?.scheduleTimeout(panel, hovering: hovered || imageView?.isDragging == true) }
        }
        card.onPointer = { [weak self, weak panel, weak card, weak imageView] inside in
            guard let self, let panel else { return }
            guard inside, present, let card else { return endHover(panel) }
            if hoverOwner === panel && hoverKeys.isArmed { return hoverKeys.touch() }
            hoverOwner = panel
            // Only these two are taken from the app being typed in, as on Windows. The rest
            // wait until the card has the keyboard.
            hoverKeys.arm(card.keyActions.filter { $0.key == "⌘c" || $0.key == "⌘e" })
            if mediaURL == nil, let source = imageView?.source, tallPreview.panel == nil {
                tallPreview.show(source, beside: panel.frame, area: panel.screen?.visibleFrame ?? displayFrames().active)
            }
        }
        imageView.onDragStateChanged = { [weak self, weak panel] active, shouldClose in
            guard let self, let panel else { return }
            if active { endHover(panel) }
            if shouldClose && preferences.closeAfterDrag == true {
                dismiss(panel)
            } else if present {
                scheduleTimeout(panel, hovering: active || panel.frame.contains(NSEvent.mouseLocation))
            }
        }
        card.setHovered(!present)
        panel.contentView = card
        panel.invalidateShadow()
        let screens = displayFrames()
        let frame = preferences.followPointerDisplay == false ? screens.fixed : screens.active
        let onTimeout: () -> Void
        switch preferences.timeoutAction ?? .save {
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
                          onTimeout: onTimeout, export: export, reopen: reopen, clearTemporaryFile: backing.clearTemporaryFile), at: 0)
        if cards.count > 5, let oldest = cards.last?.panel {
            dismiss(oldest, remember: false, reflow: false)
        }
        positionCards(entering: present && !hidden ? panel : nil)
        if present {
            if hidden { _ = restore() }
            else {
                panel.orderFrontRegardless()
                scheduleTimeout(panel, hovering: false)
            }
        }
    }

    /// Gives the hover keys back and closes the tall-capture preview.
    private func endHover(_ panel: NSPanel) {
        guard hoverOwner === panel || hoverOwner == nil else { return }
        hoverOwner = nil
        hoverKeys.disarm()
        tallPreview.hide()
    }

    @inline(never) private func scheduleTimeout(_ panel: NSPanel, hovering: Bool) {
        guard let index = cards.firstIndex(where: { $0.panel === panel }), cards[index].duration > 0 else { return }
        cards[index].timeout?.cancel()
        cards[index].timeout = nil
        guard !hovering, !hidden, !cards[index].panel.parked else { return }
        let duration = cards[index].duration
        cards[index].timeout = Task { [weak self, weak panel] in
            do { try await Task.sleep(for: .seconds(duration)) }
            catch { return }
            guard let self, let panel, let action = cards.first(where: { $0.panel === panel })?.onTimeout else { return }
            action()
            dismiss(panel)
        }
    }

    @inline(never) private func positionCards(entering: QuickAccessPanel? = nil) {
        var heights: [String: [ScreenCorner: CGFloat]] = [:]
        let stacked = cards.filter { !$0.panel.parked }
        for (index, card) in stacked.enumerated() {
            let frame = card.screen
            (card.panel.contentView as? QuickAccessCard)?.setStackCount(index == 0 ? stacked.count : 1)
            let key = NSStringFromRect(frame)
            let offset = min(heights[key]?[card.corner] ?? 16, max(0, frame.height - card.panel.frame.height - 16))
            let size = card.panel.frame.size
            let origin = card.corner.origin(in: frame, size: size, inset: 16, verticalInset: offset)
            if !frame.isEmpty {
                let target = CGPoint(
                    x: min(max(frame.minX, frame.maxX - size.width), max(frame.minX, origin.x)),
                    y: min(max(frame.minY, frame.maxY - size.height), max(frame.minY, origin.y))
                )
                let panel = card.panel
                if panel === entering, WinShotMotion.enabled {
                    // Windows bottom corners enter from below. AppKit's Y axis points up.
                    let y = card.corner.isTop ? min(frame.maxY - size.height, target.y + 12) : max(frame.minY, target.y - 12)
                    panel.setFrameOrigin(CGPoint(x: target.x, y: y))
                    panel.move(to: target, entering: true)
                } else if panel.isVisible {
                    panel.move(to: target, entering: panel.entering)
                } else {
                    panel.setFrameOrigin(target)
                }
            }
            heights[key, default: [:]][card.corner] = offset + card.panel.frame.height + 12
        }
    }

    private func finishDismiss(_ panel: QuickAccessPanel) {
        departing.removeAll { $0 === panel }
        panel.card?.releaseImage()
        panel.dismissSurface()
        IdleMemory.schedule()
    }

    func dismiss(_ panel: NSPanel, remember: Bool = true, reflow: Bool = true) {
        guard let index = cards.firstIndex(where: { $0.panel === panel }) else { return }
        let card = cards.remove(at: index)
        let panel = card.panel
        card.timeout?.cancel()
        card.clearTemporaryFile()
        if remember { closed = card.reopen }
        panel.delegate = nil
        panel.ignoresMouseEvents = true
        panel.resignKey()
        panel.travel.cancel()
        panel.opacityMotion.cancel()
        endHover(panel)
        panel.card?.stopInteraction()
        if reflow { positionCards() }
        guard panel.isVisible, !card.screen.isEmpty, WinShotMotion.captureFeedbackEnabled else {
            finishDismiss(panel)
            return
        }
        departing.append(panel)
        let overshoot = max(16, floor(panel.frame.width / 6))
        let end = card.corner.isLeft ? card.screen.minX - panel.frame.width - overshoot : card.screen.maxX + overshoot
        // Moving a window onto the next display stalls the window server, so the panel stays
        // on its own display, stretched to that edge, and the card slides inside it.
        let display = panel.screen?.frame ?? card.screen
        let sled = panel.anchor(to: card.corner.isLeft ? display.minX : display.maxX)
        let start = sled.frame.minX, finish = end - panel.frame.minX
        let alpha = panel.alphaValue
        panel.travel.run(WinShotMotion.exit, on: panel.screen, spatial: true, ease: WinShotMotion.linear) { [weak panel, weak sled] t in
            guard let panel, let sled else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            sled.setFrameOrigin(CGPoint(x: WinShotMotion.mix(start, finish, WinShotMotion.easeInOutSine(t)),
                                        y: sled.frame.minY))
            CATransaction.commit()
            let opacity = max(0.02, alpha * (1 - t))
            if panel.alphaValue != opacity { panel.alphaValue = opacity }
        } done: { [weak self, weak panel] in
            guard let panel else { return }
            if let self { finishDismiss(panel) } else { panel.dismissSurface() }
        }
    }

    func dismiss() {
        closed = cards.first?.reopen ?? closed
        for panel in cards.map(\.panel) { dismiss(panel, remember: false, reflow: false) }
        hidden = false
    }

    func shutDown() {
        dismiss()
        for panel in departing {
            panel.travel.cancel()
            finishDismiss(panel)
        }
        closed = nil
    }

    private func hide() {
        hidden = true
        for card in cards {
            endHover(card.panel)
            scheduleTimeout(card.panel, hovering: true)
            if !card.panel.parked { card.panel.fade(visible: false) }
        }
    }

    private func stepAside(_ panel: QuickAccessPanel, _ parked: Bool) {
        guard cards.contains(where: { $0.panel === panel }) else { return }
        panel.parked = parked
        if parked { endHover(panel) }
        if !hidden { panel.fade(visible: !parked) }
        scheduleTimeout(panel, hovering: parked)
        positionCards()
    }

    @discardableResult
    func restore() -> Bool {
        if hidden {
            hidden = false
            for card in cards where !card.panel.parked {
                card.panel.fade(visible: true)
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
        catch { Toast.report(error) }
    }

    func exportAll(to folder: URL) throws {
        for card in cards { try card.export(folder) }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if let panel = sender as? QuickAccessPanel { dismiss(panel) }
        return false
    }

}

private final class QuickAccessPanel: NSPanel {
    let travel = WinShotMotion.Tween()
    let opacityMotion = WinShotMotion.Tween()
    private var destination: CGPoint?
    private(set) var entering = false
    var parked = false
    /// The card while it slides out, when it is no longer the panel's content view.
    private var departingCard: QuickAccessCard?
    var card: QuickAccessCard? { departingCard ?? contentView as? QuickAccessCard }

    /// Stretches the panel to a display edge without moving the card on screen, and returns
    /// the view that now carries the card (and its shadow, which the window can no longer draw).
    func anchor(to edge: CGFloat) -> NSView {
        let start = frame
        let wide = CGRect(x: min(start.minX, edge), y: start.minY,
                          width: max(start.maxX, edge) - min(start.minX, edge), height: start.height)
        let content = contentView
        departingCard = content as? QuickAccessCard
        let stage = NSView(frame: CGRect(origin: .zero, size: wide.size))
        stage.wantsLayer = true
        let sled = NSView(frame: CGRect(x: start.minX - wide.minX, y: 0, width: start.width, height: start.height))
        sled.wantsLayer = true
        sled.layer?.masksToBounds = false
        sled.layer?.shadowOpacity = 0.35
        sled.layer?.shadowRadius = 12
        sled.layer?.shadowOffset = CGSize(width: 0, height: -5)
        sled.layer?.shadowPath = CGPath(roundedRect: sled.bounds, cornerWidth: 12, cornerHeight: 12, transform: nil)
        contentView = stage
        if let content {
            content.autoresizingMask = []
            content.frame = sled.bounds
            sled.addSubview(content)
        }
        stage.addSubview(sled)
        hasShadow = false
        setFrame(wide, display: true)
        return sled
    }

    /// Cards are placed exactly and slide past the screen edge, so AppKit's on-screen
    /// correction is unwanted, and it asks the window server a slow question on every frame.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    func move(to target: CGPoint, entering: Bool) {
        guard destination != target || !travel.isRunning else { return }
        let from = frame.origin
        guard from != target else {
            travel.cancel()
            self.entering = false
            return
        }
        destination = target
        self.entering = entering
        travel.run(entering ? WinShotMotion.quickAccessEnter : WinShotMotion.restack, on: screen,
                   ease: entering ? WinShotMotion.easeOutBack : WinShotMotion.easeOutCubic,
                   // Drawing a new card can stall a frame for longer than the whole entrance.
                   longestStep: entering ? 1.0 / 30 : .infinity) { [weak self] t in
            guard let self else { return }
            let origin = CGPoint(x: WinShotMotion.mix(from.x, target.x, t),
                                 y: WinShotMotion.mix(from.y, target.y, t))
            if frame.origin != origin { setFrameOrigin(origin) }
        } done: { [weak self] in self?.entering = false }
    }

    func fade(visible: Bool) {
        if visible && !isVisible {
            alphaValue = 0
            orderFrontRegardless()
        }
        ignoresMouseEvents = !visible
        let from = alphaValue
        opacityMotion.run(WinShotMotion.quick, on: screen,
                          ease: visible ? WinShotMotion.easeOutCubic : WinShotMotion.easeInCubic) { [weak self] t in
            self?.alphaValue = WinShotMotion.mix(from, visible ? 1 : 0, t)
        } done: { [weak self] in
            if !visible { self?.orderOut(nil) }
        }
    }

    override var canBecomeKey: Bool { true }

    override func keyDown(with event: NSEvent) {
        if (contentView as? QuickAccessCard)?.performKey(event) != true { super.keyDown(with: event) }
    }
}

@MainActor
class ContextSurface: NSView {
    var presentContextMenu: (NSMenu, NSEvent, NSView) -> Void = { menu, event, view in
        guard let window = view.window else { return }
        // AppKit's contextual menu helper can add system actions to this list.
        menu.popUp(positioning: nil, at: window.convertPoint(toScreen: event.locationInWindow), in: nil)
    }
    var edit: (() -> Void)?
    let click = CaptureClick()
    override var acceptsFirstResponder: Bool { true }
    override var needsPanelToBecomeKey: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func menu(for event: NSEvent) -> NSMenu? { menu }

    override func rightMouseDown(with event: NSEvent) {
        guard let window, let menu = menu(for: event) else { return }
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(self)
        presentContextMenu(menu, contextEvent(event, menu: menu, window: window), self)
    }

    static func menuOrigin(card: CGRect, menu: CGSize, screen: CGRect) -> CGPoint {
        let left = card.minX - 8 - menu.width
        let x = left >= screen.minX ? left : card.maxX + 8
        return CGPoint(x: min(max(screen.minX, screen.maxX - menu.width), max(x, screen.minX)),
                       y: min(max(screen.minY, screen.maxY - menu.height), max(card.minY, screen.minY)))
    }

    func contextEvent(_ event: NSEvent, menu: NSMenu, window: NSWindow) -> NSEvent {
        guard let visible = (window.screen ?? NSScreen.main)?.visibleFrame, !visible.isEmpty else { return event }
        let size = menu.size
        let origin = Self.menuOrigin(card: window.frame, menu: size, screen: visible)
        let location = window.convertPoint(fromScreen: CGPoint(x: origin.x, y: origin.y + size.height))
        return NSEvent.mouseEvent(with: .rightMouseDown, location: location, modifierFlags: [],
                                  timestamp: event.timestamp, windowNumber: window.windowNumber,
                                  context: nil, eventNumber: event.eventNumber, clickCount: 1, pressure: 1) ?? event
    }

    func focus() {
        window?.makeKey()
        window?.makeFirstResponder(self)
    }

    override func mouseDown(with event: NSEvent) {
        focus()
        click.begin(event)
    }
    override func mouseDragged(with event: NSEvent) { _ = click.dragged(event) }
    override func mouseUp(with event: NSEvent) {
        if click.end(event) { edit?() }
    }
}

@MainActor
final class CaptureClick {
    private var down: NSEvent?

    func begin(_ event: NSEvent) { down = event }

    func dragged(_ event: NSEvent) -> Bool {
        guard let down else { return false }
        let a = down.locationInWindow, b = event.locationInWindow
        guard abs(a.x - b.x) >= 4 || abs(a.y - b.y) >= 4 else { return false }
        self.down = nil
        return true
    }

    func end(_ event: NSEvent) -> Bool {
        _ = dragged(event)
        defer { down = nil }
        return down?.clickCount == 2
    }
}

final class ContextChromeButton: ChromeButton {
    weak var contextOwner: ContextSurface?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func rightMouseDown(with event: NSEvent) { contextOwner?.rightMouseDown(with: event) }
    override func menu(for event: NSEvent) -> NSMenu? { contextOwner?.menu(for: event) }
}

final class QuickAccessTint: NSView {
    weak var contextOwner: ContextSurface?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func rightMouseDown(with event: NSEvent) { contextOwner?.rightMouseDown(with: event) }
    override func menu(for event: NSEvent) -> NSMenu? { contextOwner?.menu(for: event) }
}

final class QuickAccessCard: ContextSurface {
    var sharingPicker: NSSharingServicePicker?
    var keyActions: [String: () -> Void] = [:]

    override func keyDown(with event: NSEvent) {
        if !performKey(event) { super.keyDown(with: event) }
    }

    func performKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let key = event.keyCode == 53 ? "\u{1b}" : event.charactersIgnoringModifiers?.lowercased() ?? ""
        guard flags.isEmpty || flags == .command,
              let action = keyActions[(flags == .command ? "⌘" : "") + key] else { return false }
        action()
        return true
    }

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
    var onHoverFrame: ((CGFloat) -> Void)?
    /// True while the real pointer is over the card, false when it leaves.
    var onPointer: ((Bool) -> Void)?
    private let hoverMotion = WinShotMotion.Tween()
    private let flashMotion = WinShotMotion.Tween()
    private var hoverAmount: CGFloat = 0
    private var hoverTarget: Bool?
    private var flashDwell: Task<Void, Never>?
    private var status: NSTextField?
    private var copyDwell: Task<Void, Never>?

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
        let area = NSTrackingArea(rect: .zero,
                                  options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved], owner: self)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) {
        setHovered(true)
        onPointer?(true)
    }
    override func mouseMoved(with event: NSEvent) { onPointer?(true) }
    override func mouseExited(with event: NSEvent) {
        setHovered(false)
        onPointer?(false)
    }
    func stopInteraction() {
        hoverMotion.cancel()
        flashDwell?.cancel()
        flashDwell = nil
        flashMotion.cancel()
        copyDwell?.cancel()
        copyDwell = nil
        onHover = nil
        onHoverFrame = nil
        onPointer = nil
    }

    func releaseImage() {
        stopInteraction()
        edit = nil
        keyActions.removeAll()
        sharingPicker = nil
        menu = nil
        for view in subviews {
            (view as? PromiseThumbnail)?.releaseImage()
            view.removeFromSuperview()
        }
        hoverViews.removeAll()
        layer?.contents = nil
    }

    func setHovered(_ value: Bool, useForcedControls: Bool = true) {
        let visible = value || (useForcedControls && showControls)
        if status?.superview != nil {
            hoverTarget = visible
            return
        }
        onHover?(visible)
        guard hoverTarget != visible else { return }
        hoverTarget = visible
        let from = hoverAmount
        if visible { hoverViews.forEach { $0.isHidden = false } }
        hoverMotion.run(window?.isVisible == true ? WinShotMotion.quick : 0, on: window?.screen,
                        ease: WinShotMotion.easeOutCubic) { [weak self] t in
            guard let self else { return }
            hoverAmount = WinShotMotion.mix(from, visible ? 1 : 0, t)
            hoverViews.forEach { $0.alphaValue = self.hoverAmount }
            onHoverFrame?(hoverAmount)
        } done: { [weak self] in
            if !visible { self?.hoverViews.forEach { $0.isHidden = true } }
        }
    }

    func markCopied() {
        guard window?.isVisible == true,
              let button = hoverViews.compactMap({ $0 as? ContextChromeButton })
                .first(where: { $0.title == "Copy" }) else { return }
        button.displayTitle = "Copied"
        copyDwell?.cancel()
        copyDwell = Task { [weak self, weak button] in
            do { try await Task.sleep(for: .milliseconds(1200)) } catch { return }
            button?.displayTitle = nil
            self?.copyDwell = nil
        }
    }

    func flash(_ message: String) {
        guard window?.isVisible == true else { return }
        flashDwell?.cancel()
        flashMotion.cancel()
        let label = status ?? ShippedChrome.label(message, size: 13, weight: .semibold)
        status = label
        label.stringValue = message
        label.alignment = .center
        label.wantsLayer = true
        label.frame = CGRect(x: 8, y: bounds.midY - 11, width: bounds.width - 16, height: 22)
        label.alphaValue = 1
        addSubview(label, positioned: .above, relativeTo: nil)
        hoverMotion.cancel()
        hoverViews.forEach { $0.isHidden = true }
        onHoverFrame?(1)
        onHover?(true)
        let hold = min(5200, max(1300, message.split(whereSeparator: \.isWhitespace).count * 300))
        flashDwell = Task { [weak self, weak label] in
            do { try await Task.sleep(for: .milliseconds(hold)) } catch { return }
            self?.flashDwell = nil
            self?.flashMotion.run(420, on: self?.window?.screen, ease: WinShotMotion.easeOutCubic) { [weak self] t in
                label?.alphaValue = 1 - t
                self?.onHoverFrame?(1 - t)
            } done: { [weak self] in
                label?.removeFromSuperview()
                guard let self else { return }
                let hovering = hoverTarget == true
                hoverTarget = nil
                hoverAmount = 0
                setHovered(hovering)
            }
        }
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

final class PromiseThumbnail: NSImageView, NSDraggingSource {
    override var needsPanelToBecomeKey: Bool { true }
    weak var contextOwner: ContextSurface?
    var click = CaptureClick()
    var edit: (() -> Void)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func rightMouseDown(with event: NSEvent) { contextOwner?.rightMouseDown(with: event) }
    override func menu(for event: NSEvent) -> NSMenu? { contextOwner?.menu(for: event) }
    override func mouseDown(with event: NSEvent) {
        contextOwner?.focus()
        click.begin(event)
    }
    override func mouseUp(with event: NSEvent) {
        if click.end(event) { edit?() }
    }
    private(set) var source: CGImage?
    private let previewSize: CGSize
    private var mediaURL: URL?
    private var original: NSImage?
    private var frosted: NSImage?
    private var frostAmount: CGFloat = 0
    private(set) var isDragging = false
    var onDragStateChanged: ((Bool, Bool) -> Void)?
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
        let width = Int(previewSize.width * 2)
        let height = Int(previewSize.height * 2)
        if let context = Images.context(width, height) {
            let scale = max(CGFloat(width) / CGFloat(image.width), CGFloat(height) / CGFloat(image.height))
            let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: (CGFloat(width) - size.width) / 2, y: (CGFloat(height) - size.height) / 2,
                                           width: size.width, height: size.height))
            original = context.makeImage().map(Images.appKit)
        }
        self.image = original
        setFrosted(frostAmount)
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
        onDragStateChanged = nil
        onImageChanged = nil
    }

    func setFrosted(_ amount: CGFloat) {
        if amount > 0, frosted == nil, let preview = original?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            let width = preview.width, height = preview.height
            if let small = Images.context(max(1, width / 12), max(1, height / 12)),
               let large = Images.context(width, height) {
                small.interpolationQuality = .medium
                small.draw(preview, in: CGRect(x: 0, y: 0, width: small.width, height: small.height))
                if let reduced = small.makeImage() {
                    large.interpolationQuality = .medium
                    large.draw(reduced, in: CGRect(x: 0, y: 0, width: width, height: height))
                    frosted = large.makeImage().map(Images.appKit)
                }
            }
        }
        frostAmount = amount
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard frostAmount > 0, let frosted else { return }
        let scale = min(bounds.width / frosted.size.width, bounds.height / frosted.size.height)
        let size = CGSize(width: frosted.size.width * scale, height: frosted.size.height * scale)
        frosted.draw(in: CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                                width: size.width, height: size.height),
                     from: .zero, operation: .sourceOver, fraction: frostAmount, respectFlipped: true, hints: nil)
    }

    override func mouseDragged(with event: NSEvent) {
        guard click.dragged(event), let writer = dragPayload() else { return }
        let item = NSDraggingItem(pasteboardWriter: writer)
        item.setDraggingFrame(bounds, contents: image)
        isDragging = true
        onDragStateChanged?(true, false)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func dragPayload() -> NSPasteboardWriting? {
        if let mediaURL, source != nil { return mediaURL as NSURL }
        return source.map(ImageFilePromise.make)
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        completeDrag(operation, keepOpen: NSEvent.modifierFlags.contains(.option))
    }

    func completeDrag(_ operation: NSDragOperation, keepOpen: Bool) {
        isDragging = false
        onDragStateChanged?(false, !operation.isEmpty && !keepOpen)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
}

private final class PinPanel: RecordingPanel {
    let motion = WinShotMotion.Tween()
    var closing = false
    var headedForVisible = true
    private var restingAlpha: CGFloat = 1

    func setVisible(_ visible: Bool) {
        guard !closing else { return }
        if !visible && headedForVisible && !motion.isRunning { restingAlpha = alphaValue }
        headedForVisible = visible
        if visible && !isVisible {
            alphaValue = 0
            orderFrontRegardless()
        }
        ignoresMouseEvents = !visible || (contentView as? PinSurface)?.locked == true
        let from = alphaValue
        let opacity = restingAlpha
        motion.run(WinShotMotion.quick, on: screen,
                   ease: visible ? WinShotMotion.easeOutCubic : WinShotMotion.easeInCubic) { [weak self] t in
            self?.alphaValue = WinShotMotion.mix(from, visible ? opacity : 0, t)
        } done: { [weak self] in
            guard let self, !visible else { return }
            orderOut(nil)
            alphaValue = opacity
        }
    }

    func fadeAndClose() {
        guard !closing else { return }
        closing = true
        ignoresMouseEvents = true
        let from = alphaValue
        motion.run(isVisible ? WinShotMotion.swap : 0, on: screen, ease: WinShotMotion.easeInCubic) { [weak self] t in
            self?.alphaValue = from * (1 - t)
        } done: { [weak self] in self?.close() }
    }

    func constrainToVisibleDisplay(on preferredScreen: NSScreen? = nil) {
        let center = CGPoint(x: frame.midX, y: frame.midY)
        guard let screen = preferredScreen ?? NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? self.screen ?? NSScreen.main else { return }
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

    override func sendEvent(_ event: NSEvent) {
        super.sendEvent(event)
        if event.type == .leftMouseUp || event.type == .keyDown { constrainToVisibleDisplay() }
    }
}

@MainActor
final class Pins: NSObject, NSWindowDelegate {
    private var panels: [PinPanel] = []

    func add(_ image: CGImage, rounded: Bool = true, shadow: Bool = true, border: Bool = false,
             edit: @escaping () -> Void, copy: @escaping () -> Void, save: @escaping () -> Void) {
        let available = (NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main)?.visibleFrame
            ?? CGRect(x: 0, y: 0, width: 900, height: 600)
        let scale = min(1, available.width * 0.6 / CGFloat(image.width), available.height * 0.6 / CGFloat(image.height))
        let size = CGSize(width: max(80, (CGFloat(image.width) * scale).rounded()),
                          height: max(60, (CGFloat(image.height) * scale).rounded()))
        let panel = PinPanel.floating(size: size, canActivate: false)
        panel.title = "Pinned Capture"
        panel.delegate = self
        panel.hasShadow = shadow
        panel.isMovableByWindowBackground = false
        let pin = PinSurface(size: size, image: image, rounded: rounded)
        pin.layer?.borderWidth = border ? 1 : 0
        pin.layer?.borderColor = ShippedChrome.line.cgColor
        pin.changeScale = { [weak panel] factor in
            guard let panel else { return }
            let screen = NSScreen.screens.first { $0.frame.contains(panel.frame.origin) } ?? panel.screen
            let visible = screen?.visibleFrame ?? available
            let scale = min(visible.width / panel.frame.width, visible.height / panel.frame.height,
                            max(factor, 80 / panel.frame.width, 60 / panel.frame.height))
            panel.resizeSurface(to: CGSize(width: panel.frame.width * scale, height: panel.frame.height * scale))
            panel.constrainToVisibleDisplay(on: screen)
        }
        pin.reset = { [weak panel] in
            panel?.resizeSurface(to: size)
            (panel?.contentView as? PinSurface)?.restoreOpacity()
            panel?.constrainToVisibleDisplay()
        }
        pin.edit = edit
        pin.copy = copy
        pin.save = save
        pin.lock = { [weak pin] in
            guard let pin else { return }
            pin.locked.toggle()
        }
        pin.close = { [weak panel] in panel?.fadeAndClose() }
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
        let hide = panels.contains { !$0.closing && $0.headedForVisible }
        for panel in panels { panel.setVisible(!hide) }
    }

    func unlock() {
        for panel in panels { (panel.contentView as? PinSurface)?.locked = false }
    }

    func closeAll() {
        for panel in panels { panel.fadeAndClose() }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        (sender as? PinPanel)?.fadeAndClose()
        return false
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        (notification.object as? PinPanel)?.constrainToVisibleDisplay()
    }

    func windowWillClose(_ notification: Notification) {
        guard let panel = notification.object as? NSPanel else { return }
        panels.removeAll { $0 === panel }
        panel.initialFirstResponder = nil
        panel.makeFirstResponder(nil)
        (panel.contentView as? PinSurface)?.stopMotion()
        panel.contentView?.layer?.contents = nil
        panel.contentView = nil
        IdleMemory.schedule()
    }
}

final class PinSurface: ContextSurface {
    var changeScale: ((CGFloat) -> Void)?
    var reset: (() -> Void)?
    var copy: (() -> Void)?
    var save: (() -> Void)?
    var lock: (() -> Void)?
    var close: (() -> Void)?
    private let toolbar = ShippedChrome.surface(ShippedChrome.color(0xF5262628), radius: 12, border: ShippedChrome.line)
    private var tracking: NSTrackingArea?
    private let chromeMotion = WinShotMotion.Tween()
    private let imageMotion = WinShotMotion.Tween()
    private weak var thumbnail: NSImageView?
    private var hovered = false
    private var lockedPointerMonitors: [Any] = []
    var locked = false {
        didSet {
            window?.ignoresMouseEvents = locked || (window as? PinPanel)?.headedForVisible == false
            window?.isMovable = !locked
            stopLockedTracking()
            arrangeToolbar()
            if locked { trackLockedPointer() }
            updateHoverAppearance()
        }
    }
    private var opacity: CGFloat = 1
    private var dragOrigin: CGPoint?
    private var dragging = false
    private var resize: (handle: ResizeHandle, frame: CGRect, start: CGPoint)?
    private var toolbarButtons: [String: ChromeButton] = [:]
    private var readout: NSPanel?
    private var readoutTimer: Timer?
    private(set) var readoutText: String?
    override var mouseDownCanMoveWindow: Bool { false }

    /// Corners take a 14 point square and edges a 6 point band.
    func resizeHandle(at point: CGPoint) -> ResizeHandle? {
        guard !locked, bounds.contains(point) else { return nil }
        let corner: CGFloat = 14, edge: CGFloat = 6
        let left = point.x <= corner, right = point.x >= bounds.maxX - corner
        let bottom = point.y <= corner, top = point.y >= bounds.maxY - corner
        if top && left { return .topLeft }
        if top && right { return .topRight }
        if bottom && left { return .bottomLeft }
        if bottom && right { return .bottomRight }
        if point.x <= edge { return .left }
        if point.x >= bounds.maxX - edge { return .right }
        if point.y >= bounds.maxY - edge { return .top }
        return point.y <= edge ? .bottom : nil
    }

    override func mouseDown(with event: NSEvent) {
        if let window, let handle = resizeHandle(at: convert(event.locationInWindow, from: nil)) {
            resize = (handle, window.frame, window.convertPoint(toScreen: event.locationInWindow))
            return
        }
        super.mouseDown(with: event)
        dragOrigin = window?.convertPoint(toScreen: event.locationInWindow)
    }

    /// Resizes on the picture's own shape, leaving the opposite side where it was.
    private func drag(_ resize: (handle: ResizeHandle, frame: CGRect, start: CGPoint), to point: CGPoint) {
        guard let panel = window as? RecordingPanel else { return }
        let start = resize.frame, side = resize.handle.horizontal, end = resize.handle.vertical
        let wide = (start.width + side * (point.x - resize.start.x)) / start.width
        let tall = (start.height - end * (point.y - resize.start.y)) / start.height
        var scale = side == 0 ? tall : end == 0 ? wide : abs(wide - 1) > abs(tall - 1) ? wide : tall
        if let visible = panel.screen?.visibleFrame {
            scale = min(scale, visible.width / start.width, visible.height / start.height)
        }
        scale = max(scale, 80 / start.width, 60 / start.height)
        panel.resizeSurface(to: CGSize(width: start.width * scale, height: start.height * scale))
        let size = panel.frame.size
        panel.setFrameOrigin(CGPoint(
            x: side < 0 ? start.maxX - size.width : side > 0 ? start.minX : start.midX - size.width / 2,
            y: end < 0 ? start.minY : end > 0 ? start.maxY - size.height : start.midY - size.height / 2))
    }

    override func mouseMoved(with event: NSEvent) {
        if locked { return checkLockedPointer() }
        (resizeHandle(at: convert(event.locationInWindow, from: nil))?.cursor ?? .arrow).set()
    }

    override func mouseDragged(with event: NSEvent) {
        if let resize, let window { return drag(resize, to: window.convertPoint(toScreen: event.locationInWindow)) }
        guard !locked, let window, let dragOrigin else { return }
        dragging = click.dragged(event) || dragging
        guard dragging else { return }
        let point = window.convertPoint(toScreen: event.locationInWindow)
        window.setFrameOrigin(CGPoint(x: window.frame.minX + point.x - dragOrigin.x,
                                      y: window.frame.minY + point.y - dragOrigin.y))
        self.dragOrigin = point
    }

    override func otherMouseUp(with event: NSEvent) {
        if event.buttonNumber == 2 { close?() } else { super.otherMouseUp(with: event) }
    }

    override func mouseUp(with event: NSEvent) {
        if resize != nil {
            resize = nil
            return
        }
        super.mouseUp(with: event)
        dragOrigin = nil
        dragging = false
    }

    init(size: CGSize, image: CGImage, rounded: Bool) {
        super.init(frame: CGRect(origin: .zero, size: size))
        ShippedChrome.clipCorners(of: self, radius: rounded ? 7 : 0)
        let thumbnail = PinThumbnail(image: Images.appKit(image))
        thumbnail.imageScaling = .scaleProportionallyUpOrDown
        thumbnail.frame = bounds
        thumbnail.autoresizingMask = [.width, .height]
        addSubview(thumbnail)
        self.thumbnail = thumbnail
    }

    required init?(coder: NSCoder) { nil }

    func restoreOpacity() {
        opacity = 1
        window?.alphaValue = 1
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let lockItem = menu?.items.first { $0.keyEquivalent == "l" }
        lockItem?.title = locked ? "Unlock" : "Lock"
        lockItem?.state = locked ? .on : .off
        return menu
    }

    override func rightMouseDown(with event: NSEvent) { super.rightMouseDown(with: event) }

    func installToolbar() {
        toolbar.frame = CGRect(x: bounds.midX - 63, y: max(0, bounds.maxY - 38), width: 126, height: 34)
        toolbar.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin]
        toolbar.alphaValue = 0
        toolbar.isHidden = true
        let entries: [(String, String, () -> Void)] = [
            ("Copy", "quick-access-copy", { [weak self] in self?.copy?() }),
            ("Save", "quick-access-save", { [weak self] in self?.save?() }),
            ("Lock", "Lock", { [weak self] in self?.lock?() }),
            ("Close", "quick-access-close", { [weak self] in self?.close?() })
        ]
        let menu = NSMenu()
        menu.addItem(PropertyMenuItem(title: "Annotate") { [weak self] in self?.edit?() })
        for (index, entry) in entries.enumerated() {
            let button = ContextChromeButton(entry.0, glyph: entry.1, width: 28, height: 28, glyphOnly: true, run: entry.2)
            button.contextOwner = self
            button.frame.origin = CGPoint(x: 4 + CGFloat(index) * 30, y: 3)
            toolbar.addSubview(button)
            toolbarButtons[entry.0] = button
            if entry.0 == "Close" { menu.addItem(.separator()) }
            let item = PropertyMenuItem(title: entry.0 == "Save" ? "Save…" : entry.0, run: entry.2)
            if entry.0 == "Lock" { item.keyEquivalent = "l" }
            menu.addItem(item)
        }
        addSubview(toolbar)
        self.menu = menu
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .mouseMoved, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { setHovered(true) }
    override func mouseExited(with event: NSEvent) {
        if locked { return checkLockedPointer() }
        NSCursor.arrow.set()
        setHovered(false)
    }

    /// A locked pin keeps just Unlock and Close, so it never needs the menu bar to come back.
    private func arrangeToolbar() {
        guard let lock = toolbarButtons["Lock"], let close = toolbarButtons["Close"] else { return }
        toolbarButtons["Copy"]?.isHidden = locked
        toolbarButtons["Save"]?.isHidden = locked
        lock.title = locked ? "Unlock" : "Lock"
        lock.setAccessibilityLabel(lock.title)
        lock.toolTip = lock.title
        lock.frame.origin.x = locked ? 4 : 64
        close.frame.origin.x = locked ? 34 : 94
        let width: CGFloat = locked ? 66 : 126
        toolbar.frame = CGRect(x: bounds.midX - width / 2, y: toolbar.frame.minY, width: width, height: 34)
    }
    func setHovered(_ hovered: Bool) {
        guard self.hovered != hovered else { return }
        self.hovered = hovered
        updateHoverAppearance()
    }

    private func updateHoverAppearance() {
        let from = toolbar.alphaValue
        let to: CGFloat = hovered ? 1 : 0
        let screen = window?.screen
        if hovered { toolbar.isHidden = false }
        if from != to || chromeMotion.isRunning {
            chromeMotion.run(WinShotMotion.quick, on: screen,
                             ease: hovered ? WinShotMotion.easeOutCubic : WinShotMotion.easeInCubic) { [weak self] t in
                self?.toolbar.alphaValue = WinShotMotion.mix(from, to, t)
            } done: { [weak self] in self?.toolbar.isHidden = to == 0 }
        }
        guard let thumbnail else { return }
        let imageFrom = thumbnail.alphaValue
        let imageTo: CGFloat = locked && hovered ? 0.85 : 1
        guard imageFrom != imageTo || imageMotion.isRunning else { return }
        imageMotion.run(WinShotMotion.quick, on: screen,
                        ease: imageTo < imageFrom ? WinShotMotion.easeOutCubic : WinShotMotion.easeInCubic) { [weak thumbnail] t in
            thumbnail?.alphaValue = WinShotMotion.mix(imageFrom, imageTo, t)
        }
    }

    /// The pin stays click-through except over its two controls.
    func checkLockedPointer(at point: CGPoint = NSEvent.mouseLocation) {
        guard locked, let window else { return }
        let inside = window.isVisible && window.frame.contains(point)
        setHovered(inside)
        let controls = window.convertToScreen(convert(toolbar.frame.insetBy(dx: -4, dy: -4), to: nil))
        let reachable = inside && controls.contains(point) && (window as? PinPanel)?.headedForVisible != false
        window.ignoresMouseEvents = !reachable
    }

    private func showReadout(_ text: String) {
        guard let window else { return }
        readoutText = text
        let size = CGSize(width: 108, height: 26)
        let panel = readout ?? {
            let panel = NSPanel(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.ignoresMouseEvents = true
            panel.level = window.level
            return panel
        }()
        let badge = ShippedChrome.surface(ShippedChrome.color(0xE6202020), radius: 8)
        badge.frame = CGRect(origin: .zero, size: size)
        let label = ShippedChrome.label(text, size: 12, weight: .semibold)
        label.textColor = .white
        label.alignment = .center
        label.frame = CGRect(x: 0, y: 5, width: size.width, height: 16)
        badge.addSubview(label)
        panel.contentView = badge
        // A child window keeps its own alpha, so the figure stays legible on a faint pin.
        panel.setFrameOrigin(CGPoint(x: window.frame.midX - size.width / 2, y: window.frame.midY - size.height / 2))
        if panel.parent == nil { window.addChildWindow(panel, ordered: .above) }
        panel.alphaValue = 1
        readout = panel
        readoutTimer?.invalidate()
        readoutTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.hideReadout() }
        }
    }

    private func hideReadout() {
        readoutTimer?.invalidate()
        readoutTimer = nil
        readoutText = nil
        guard let readout else { return }
        readout.parent?.removeChildWindow(readout)
        readout.orderOut(nil)
        self.readout = nil
    }

    private func trackLockedPointer() {
        checkLockedPointer()
        let events: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: events, handler: { [weak self] event in
            self?.checkLockedPointer()
            return event
        }) { lockedPointerMonitors.append(monitor) }
        if let monitor = NSEvent.addGlobalMonitorForEvents(matching: events, handler: { [weak self] _ in
            Task { @MainActor in self?.checkLockedPointer() }
        }) { lockedPointerMonitors.append(monitor) }
    }

    private func stopLockedTracking() {
        lockedPointerMonitors.forEach(NSEvent.removeMonitor)
        lockedPointerMonitors.removeAll()
    }

    func stopMotion() {
        hideReadout()
        stopLockedTracking()
        chromeMotion.cancel()
        imageMotion.cancel()
    }
    override func scrollWheel(with event: NSEvent) {
        guard !locked else { return }
        let amount = min(12, max(-12, event.scrollingDeltaY))
        if event.modifierFlags.intersection([.command, .control]).isEmpty {
            changeScale?(exp(amount * 0.035))
        } else if let window {
            opacity = min(1, max(0.15, opacity + amount * 0.015))
            showReadout("Opacity \(Int((opacity * 100).rounded()))%")
            window.alphaValue = opacity
        }
    }

    override func keyDown(with event: NSEvent) {
        let distance: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
        let origin = window?.frame.origin ?? .zero
        if event.modifierFlags.intersection([.command, .control]).isEmpty {
            switch event.keyCode {
            case 53: close?()
            case 123 where !locked: window?.setFrameOrigin(CGPoint(x: origin.x - distance, y: origin.y))
            case 124 where !locked: window?.setFrameOrigin(CGPoint(x: origin.x + distance, y: origin.y))
            case 125 where !locked: window?.setFrameOrigin(CGPoint(x: origin.x, y: origin.y - distance))
            case 126 where !locked: window?.setFrameOrigin(CGPoint(x: origin.x, y: origin.y + distance))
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

private final class PinThumbnail: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
