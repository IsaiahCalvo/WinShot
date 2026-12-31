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
func windowMaterial(content: NSView, fill: NSColor = ShippedChrome.canvas, border: NSColor? = nil) -> NSView {
    let background = ShippedChrome.surface(fill, border: border)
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
final class QuickAccess: NSObject, NSWindowDelegate, NSMenuDelegate {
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
        let edit: ((URL, @escaping (URL, CGImage) -> Void) -> Void)?
        var saveURL: ((URL) -> URL?)? = nil

        init(copy: @escaping (URL) -> Void, save: @escaping (URL) -> Void,
             edit: ((URL, @escaping (URL, CGImage) -> Void) -> Void)? = nil,
             saveURL: ((URL) -> URL?)? = nil) {
            self.copy = copy
            self.save = save
            self.edit = edit
            self.saveURL = saveURL
        }
    }

    typealias EditSession = (CGImage, @escaping (CGImage) -> Void, @escaping () -> Void,
                             @escaping () -> CGRect?, String) -> Void

    private struct Card {
        let panel: QuickAccessPanel
        let screen: NSRect
        let anchor: QuickAccessAnchor
        let duration: Int
        let onTimeout: () -> Void
        let export: (URL) throws -> Void
        let reopen: (() -> Bool)?
        let clearTemporaryFile: () -> Void
        let inHistory: Bool
        var remainingTimeout: TimeInterval
        var timeoutStartedAt: ContinuousClock.Instant?
        var timeout: Task<Void, Never>?
    }

    static let stackOnlyMenuItemID = NSUserInterfaceItemIdentifier("quick-access-stack-only")

    /// Fixed 16:10 card shape matching Windows QuickAccessOverlayLayout.Calculate.
    static func cardSize(sizePercent: Int?) -> CGSize {
        let percent = min(100, max(0, sizePercent ?? 50))
        let width = CGFloat(160 + Int((64.0 * Double(percent) / 100.0).rounded(.toNearestOrEven)))
        let height = (width * 10.0 / 16.0).rounded(.toNearestOrEven)
        return CGSize(width: width, height: height)
    }

    static func saveConfirmation(url: URL) -> (title: String, message: String) {
        let folder = url.deletingLastPathComponent().lastPathComponent
        let name = url.lastPathComponent
        return folder.isEmpty
            ? ("Saved", "\(name) is on disk.")
            : ("Saved", "\(name) is in \(folder).")
    }

    static func batchSaveConfirmation(written: Int, failed: Int, folder: URL) -> (title: String, message: String) {
        let whereName = folder.lastPathComponent.isEmpty ? folder.path : folder.lastPathComponent
        if failed == 0 {
            return ("Saved \(written) \(written == 1 ? "capture" : "captures")",
                    written == 1 ? "It is in \(whereName)." : "All of them are in \(whereName).")
        }
        if written == 0 {
            return ("Nothing was saved",
                    "\(failed) \(failed == 1 ? "capture" : "captures") could not be written to \(whereName).")
        }
        return ("Saved \(written) of \(written + failed) captures",
                "\(failed) could not be written to \(whereName).")
    }

    static func closeAllConfirmation(count: Int, allInHistory: Bool) -> (title: String, message: String) {
        ("Closed \(count) \(count == 1 ? "capture" : "captures")",
         allInHistory ? "They are still in your capture history."
                      : "Any that reached your capture history are still there.")
    }

    static func hideAllConfirmation(count: Int) -> (title: String, message: String) {
        ("Hid \(count) \(count == 1 ? "capture" : "captures")",
         "Your next capture brings them back.")
    }

    private var cards: [Card] = []
    private var departing: [QuickAccessPanel] = []
    private var closedStack: [() -> Bool] = []
    private var handoffTemporaryURLs: [URL] = []
    private var hidden = false
    var panel: NSPanel? { cards.first?.panel }
    var stackedCardCount: Int { cards.filter { !$0.panel.parked }.count }
    var recentlyClosedCount: Int { closedStack.count }
    let hoverKeys = HoverKeys()
    let tallPreview = TallPreview()
    /// Injectable Option-modifier probe so tests can exercise Option-Copy and Option-Save deterministically.
    var isOptionHeld: () -> Bool = { NSEvent.modifierFlags.contains(.option) }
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
              editSession: EditSession? = nil,
              pinFromRect: ((CGImage, CGRect) -> Bool)? = nil,
              suggestedFilename: String? = nil,
              mediaDuration: TimeInterval? = nil,
              mediaFileSize: Int64? = nil,
              inHistory: Bool = true, landingScreen: CGRect? = nil, pending: CaptureBacking? = nil) {
        let reopen: (() -> Bool)?
        let backing = pending ?? CaptureBacking()
        backing.mediaURL = mediaURL
        backing.savedURL = fileURL
        let dragName = suggestedFilename
            ?? mediaURL?.lastPathComponent
            ?? fileURL?.lastPathComponent
            ?? "WinShot Capture.png"
        if present, mediaURL == nil {
            if pending == nil {
                backing.file = restoreImage ?? (try? WinShotApp.spoolLastCapture(FastPNGEncoder.capturePNG(image)))
            }
            reopen = { [weak self] in
                guard let self, let file = backing.file, let source = try? WinShotApp.readCapture(file) else { return false }
                show(source, preferences: preferences, light: light, mediaURL: backing.mediaURL, exportFolder: exportFolder,
                     restoreImage: file, copy: copy, save: save, edit: edit, pin: pin, text: text,
                     saveAs: saveAs, fileURL: backing.savedURL, saveFile: saveFile, editCard: editCard,
                     backdrop: backdrop, media: media, editSession: editSession, pinFromRect: pinFromRect,
                     suggestedFilename: dragName, mediaDuration: mediaDuration, mediaFileSize: mediaFileSize,
                     inHistory: inHistory)
                return true
            }
        } else {
            reopen = nil
        }
        showCard(image, preferences: preferences, present: present, light: light, mediaURL: mediaURL,
                 exportFolder: exportFolder, reopen: reopen, copy: copy, save: save, edit: edit, pin: pin, text: text,
                 saveAs: saveAs, saveFile: saveFile, editCard: editCard, backdrop: backdrop, media: media,
                 editSession: editSession, pinFromRect: pinFromRect, dragFilename: dragName,
                 mediaDuration: mediaDuration, mediaFileSize: mediaFileSize, inHistory: inHistory, backing: backing, landingScreen: landingScreen)
    }

    final class CaptureBacking {
        var replaced = false

        func complete(file: FileHandle?, savedURL: URL?) {
            guard !replaced else { return }
            self.file = file
            if self.savedURL == nil { self.savedURL = savedURL }
        }

        var file: FileHandle?
        var mediaURL: URL?
        var savedURL: URL?
        var temporaryURL: URL?
        var pinned = false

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
                          media: MediaActions?, editSession: EditSession?,
                          pinFromRect: ((CGImage, CGRect) -> Bool)?,
                          dragFilename: String, mediaDuration: TimeInterval?, mediaFileSize: Int64?,
                          inHistory: Bool, backing: CaptureBacking, landingScreen: CGRect?) {
        let cardSize = Self.cardSize(sizePercent: preferences.sizePercent)
        let rect = CGRect(origin: .zero, size: cardSize)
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
        let imageView = PromiseThumbnail(image: image, displaySize: rect.size, mediaURL: mediaURL,
                                         suggestedFilename: dragFilename)
        imageView.onImageChanged = { image in
            backing.clearTemporaryFile()
            backing.savedURL = nil
            backing.replaced = true
            if mediaURL == nil, present {
                backing.file = try? WinShotApp.spoolLastCapture(FastPNGEncoder.capturePNG(image))
            }
        }
        @inline(never) func onImage(_ run: @escaping (CGImage) -> Void) -> () -> Void {
            { [weak imageView] in
                if let source = imageView?.source { run(source) }
            }
        }
        let copyAction: (Bool) -> Void = { [weak self, weak panel, weak card, weak imageView] keepOpen in
            guard let source = imageView?.source else { return }
            if let media, let url = backing.mediaURL { media.copy(url) } else { copy(source) }
            if keepOpen {
                card?.markCopied()
            } else if let panel {
                self?.dismiss(panel)
            }
        }
        let copyAndClose = { [weak self] in
            copyAction(self?.isOptionHeld() == true)
        }
        let copyKeepingOpen = { copyAction(true) }
        let canEditMedia = mediaURL == nil || media?.edit != nil
        let editImage = onImage { [weak self, weak panel, weak imageView] source in
            if let media, let url = backing.mediaURL {
                media.edit?(url) { [weak imageView] url, frame in
                    guard let imageView, imageView.source != nil else { return }
                    backing.mediaURL = url
                    imageView.replaceMedia(url, frame: frame)
                }
                return
            }
            if let editSession, let panel, let self {
                stepAside(panel, true)
                editSession(source, { [weak imageView] in imageView?.replaceImage($0) }, { [weak self, weak panel] in
                    if let panel { self?.stepAside(panel, false) }
                }, { [weak self, weak panel] in
                    guard let panel else { return nil }
                    return self?.landingFrame(for: panel)
                }, dragFilename)
            } else if let editCard { editCard(source) { [weak imageView] in imageView?.replaceImage($0) } }
            else { edit(source) }
        }
        let pinImage = onImage { [weak self, weak panel] source in
            guard !backing.pinned else { return }
            backing.pinned = true
            if let pinFromRect, let panel {
                let grew = pinFromRect(source, panel.frame)
                self?.dismiss(panel, animated: !grew)
            } else {
                pin(source)
                if let panel { self?.dismiss(panel, animated: false) }
            }
        }
        let recognize = onImage(text)
        let recognizeImage = { [weak self, weak card] in
            self?.textCard = card
            recognize()
        }
        let performSave: (Bool) -> Void = { [weak self, weak panel, weak imageView] forcePrompt in
            guard let source = imageView?.source else { return }
            let ask = forcePrompt || (self?.isOptionHeld() == true) || (preferences.promptOnSave == true)
            let anchor = panel?.frame
            if let media, let url = backing.mediaURL {
                if let saveURL = media.saveURL {
                    if let saved = saveURL(url) {
                        let info = Self.saveConfirmation(url: saved)
                        Toast.show(info.title, message: info.message, above: anchor)
                        if let panel { self?.dismiss(panel) }
                    }
                } else {
                    media.save(url)
                    if let panel { self?.dismiss(panel) }
                }
            } else if let saveFile {
                if let saved = saveFile(source, ask) {
                    backing.savedURL = saved
                    let info = Self.saveConfirmation(url: saved)
                    Toast.show(info.title, message: info.message, above: anchor)
                    if let panel { self?.dismiss(panel) }
                }
            } else {
                (ask ? saveAs ?? save : save)(source)
                if let panel { self?.dismiss(panel) }
            }
        }
        let saveImage = { performSave(false) }
        let saveAsImage = { performSave(true) }
        // Auto-close "Save and close" saves screenshots silently (never opening a Save panel, even
        // when "Ask where to save" is enabled), and for recordings just closes without prompting.
        let saveSilentlyForTimeout: () -> Void = { [weak panel, weak imageView] in
            guard media == nil && backing.mediaURL == nil, let source = imageView?.source else { return }
            let anchor = panel?.frame
            if let saveFile {
                if let saved = saveFile(source, false) {
                    backing.savedURL = saved
                    let info = Self.saveConfirmation(url: saved)
                    Toast.show(info.title, message: info.message, above: anchor)
                }
            } else {
                save(source)
            }
        }
        let closeCard = { [weak self, weak panel] in
            if let panel { self?.dismiss(panel) }
        }
        card.edit = canEditMedia ? editImage : nil
        imageView.click = card.click
        imageView.edit = { [weak card] in card?.edit?() }
        imageView.contextOwner = card
        panel.initialFirstResponder = card
        imageView.frame = card.bounds
        imageView.autoresizingMask = [.width, .height]
        imageView.setAccessibilityLabel(mediaURL == nil ? "Capture preview. Drag to save a PNG." : "Recording preview. Drag to copy the video.")
        card.addSubview(imageView)

        if let mediaURL {
            let fileSize = mediaFileSize ?? Int64((try? mediaURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            let strip = QuickAccessMediaStrip(frame: card.bounds, duration: mediaDuration, fileSize: fileSize,
                                              controlInset: 9 + 28)
            strip.contextOwner = card
            strip.autoresizingMask = [.width, .height]
            card.addSubview(strip)
            if mediaDuration == nil {
                Task { [weak strip] in
                    let asset = AVURLAsset(url: mediaURL)
                    if let seconds = try? await asset.load(.duration).seconds, seconds.isFinite, seconds > 0 {
                        strip?.update(duration: seconds)
                    }
                }
            }
        }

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
        action("Pin", icon: "pin", rect: CGRect(x: near, y: top, width: 28, height: 28), run: pinImage)
        action("Close", icon: "close", rect: CGRect(x: far, y: top, width: 28, height: 28)) { [weak self, weak panel] in
            if let panel { self?.dismiss(panel) }
        }
        if canEditMedia {
            action("Edit", icon: "edit", rect: CGRect(x: near, y: near, width: 28, height: 28), run: editImage)
        }
        action("Save", icon: "save", rect: CGRect(x: far, y: near, width: 28, height: 28), run: saveImage)
        action("Copy", icon: "copy", rect: CGRect(x: rect.midX - 39, y: rect.midY - 13.5, width: 78, height: 27), run: copyAndClose)
        let menu = NSMenu()
        menu.delegate = self
        func row(_ title: String, _ key: String = "", modifiers: NSEvent.ModifierFlags = .command,
                 icon: String? = nil, stackOnly: Bool = false, run: @escaping () -> Void) {
            let item = PropertyMenuItem(title: title, run: run)
            item.keyEquivalent = key
            item.keyEquivalentModifierMask = modifiers
            if stackOnly { item.identifier = Self.stackOnlyMenuItemID }
            if let icon {
                item.image = ShippedGlyph.image("quick-access-\(icon)")
                item.image?.isTemplate = true
            }
            menu.addItem(item)
        }
        let background = onImage { [weak self, weak panel, weak imageView] source in
            backdrop?(source) { [weak imageView] image in imageView?.replaceImage(image) }
            if let panel { self?.dismiss(panel) }
        }
        let fileAction: (@escaping (URL) -> Void, Bool) -> () -> Void = { [weak self, weak panel, weak imageView, files] action, closeAfter in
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
                        url = folder.appendingPathComponent(dragFilename)
                        backing.temporaryURL = url
                        do { try Images.png(image).write(to: url, options: .atomic) }
                        catch { backing.clearTemporaryFile(); throw error }
                    } else { throw CocoaError(.fileNoSuchFile) }
                    if let temp = backing.temporaryURL, temp == url {
                        self?.handoffTemporaryURLs.append(temp)
                        backing.temporaryURL = nil
                    }
                    action(url)
                    if closeAfter, let panel { self?.dismiss(panel) }
                } catch {
                    (imageView?.contextOwner as? QuickAccessCard)?.flash("Couldn’t access the file")
                    files.report(error)
                }
            }
        }
        if mediaURL != nil {
            row("Open", run: fileAction(files.open, true))
            if media?.edit != nil { row("Edit video", "e", run: editImage) }
            row("Pin to the screen", "p", modifiers: [], icon: "pin", run: pinImage)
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
        if mediaURL == nil { row("Open", run: fileAction(files.open, false)) }
        row("Open with…", run: fileAction(files.chooseApplication, true))
        row("Show in Finder", run: fileAction(files.reveal, true))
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
        row("Save all…", stackOnly: true) { [weak self] in self?.chooseExportFolder(exportFolder) }
        row("Close all", stackOnly: true) { [weak self] in self?.closeAll() }
        row("Temporarily hide") { [weak self] in self?.hide() }
        row("Close", "w", run: closeCard)
        card.menu = menu
        card.overflowAction = { [weak card, weak menu] in
            guard let card, let menu else { return }
            menu.popUp(positioning: nil, at: CGPoint(x: card.bounds.midX, y: card.bounds.midY), in: card)
        }
        card.keyActions = [
            "⌘c": { copyAction(false) },
            "⌥⌘c": copyKeepingOpen,
            "c": copyKeepingOpen,
            "s": saveImage,
            "⌘s": saveImage,
            "⌥s": saveAsImage,
            "⌥⌘s": saveAsImage,
            "p": pinImage,
            "⌘w": closeCard,
            "\u{1b}": closeCard
        ]
        if canEditMedia { card.keyActions["⌘e"] = editImage }
        if mediaURL == nil {
            card.keyActions.merge(["e": editImage, "o": recognizeImage, "b": background]) { _, new in new }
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
            if mediaURL == nil, let source = imageView?.source {
                tallPreview.show(source, beside: panel.frame, area: panel.screen?.visibleFrame ?? displayFrames().active)
            }
        }
        imageView.onDragStateChanged = { [weak self, weak panel] active, shouldClose in
            guard let self, let panel else { return }
            if active {
                endHover(panel)
                panel.alphaValue = 0.35
            } else {
                panel.alphaValue = 1
            }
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
        let frame = landingScreen ?? (preferences.followPointerDisplay == false ? screens.fixed : screens.active)
        let onTimeout: () -> Void
        switch preferences.timeoutAction ?? .save {
        case .close: onTimeout = {}
        case .save: onTimeout = saveSilentlyForTimeout
        case .copy: onTimeout = { copyAction(false) }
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
                let stem = URL(fileURLWithPath: dragFilename).deletingPathExtension().lastPathComponent
                try LocalStore(directory: folder).saveCapture(Images.png(image), in: folder,
                                                               name: stem.isEmpty ? "WinShot Capture" : stem, extension: "png")
            }
        }
        let anchor = landingScreen == nil ? preferences.resolvedAnchor : .bottomRight
        let wasHidden = hidden
        cards.insert(Card(panel: panel, screen: frame, anchor: anchor, duration: preferences.timeout,
                          onTimeout: onTimeout, export: export, reopen: reopen, clearTemporaryFile: backing.clearTemporaryFile,
                          inHistory: inHistory, remainingTimeout: TimeInterval(max(0, preferences.timeout)),
                          timeoutStartedAt: nil, timeout: nil), at: 0)
        let capacity = Self.stackCapacity(visibleHeight: frame.height, cardHeight: rect.height)
        while cards.count > capacity, let oldest = cards.last?.panel {
            dismiss(oldest, remember: false, reflow: false)
        }
        updateAllStackMenus()
        if landingScreen != nil {
            positionCards()
        } else if present {
            if wasHidden {
                // Hidden-card revive: slide the new card in while fading previously hidden cards back.
                hidden = false
                positionCards(entering: panel)
                scheduleTimeout(panel, hovering: false)
                for card in cards where card.panel !== panel && !card.panel.parked {
                    card.panel.fade(visible: true)
                    scheduleTimeout(card.panel, hovering: false)
                }
            } else {
                positionCards(entering: panel)
                scheduleTimeout(panel, hovering: false)
            }
        } else {
            positionCards(entering: nil)
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        updateStackMenuItems(in: menu)
    }

    private func updateStackMenuItems(in menu: NSMenu) {
        let stacked = stackedCardCount > 1
        for item in menu.items where item.identifier == Self.stackOnlyMenuItemID {
            item.isHidden = !stacked
        }
    }

    private func updateAllStackMenus() {
        for card in cards {
            if let menu = card.panel.card?.menu { updateStackMenuItems(in: menu) }
        }
    }

    /// Gives the hover keys back and closes the tall-capture preview.
    private func endHover(_ panel: NSPanel) {
        guard hoverOwner === panel || hoverOwner == nil else { return }
        hoverOwner = nil
        hoverKeys.disarm()
        tallPreview.hide()
    }

    /// Remaining auto-close duration in seconds for a card, accounting for active countdown elapsed time.
    func remainingAutoCloseTime(for panel: NSPanel) -> TimeInterval? {
        guard let card = cards.first(where: { $0.panel === panel }), card.duration > 0 else { return nil }
        if let started = card.timeoutStartedAt {
            let elapsed = started.duration(to: .now)
            let secs = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            return max(0, card.remainingTimeout - secs)
        }
        return card.remainingTimeout
    }

    @inline(never) private func scheduleTimeout(_ panel: NSPanel, hovering: Bool) {
        guard let index = cards.firstIndex(where: { $0.panel === panel }), cards[index].duration > 0 else { return }
        if hovering || hidden || cards[index].panel.parked {
            if let started = cards[index].timeoutStartedAt {
                let elapsed = started.duration(to: .now)
                let secs = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                cards[index].remainingTimeout = max(0.05, cards[index].remainingTimeout - secs)
                cards[index].timeoutStartedAt = nil
            }
            cards[index].timeout?.cancel()
            cards[index].timeout = nil
            return
        }
        guard cards[index].timeout == nil else { return }
        let remaining = cards[index].remainingTimeout
        guard remaining > 0 else { return }
        cards[index].timeoutStartedAt = .now
        cards[index].timeout = Task { [weak self, weak panel] in
            do { try await Task.sleep(for: .milliseconds(Int((remaining * 1000).rounded()))) }
            catch { return }
            guard let self, let panel,
                  let idx = cards.firstIndex(where: { $0.panel === panel }) else { return }
            cards[idx].remainingTimeout = 0
            cards[idx].timeoutStartedAt = nil
            cards[idx].timeout = nil
            let action = cards[idx].onTimeout
            action()
            dismiss(panel)
        }
    }

    /// Clamps stack capacity to both 5 and the number of cards that fit cleanly within `visibleHeight`.
    static func stackCapacity(visibleHeight: CGFloat, cardHeight: CGFloat = 178, margin: CGFloat = 16, gap: CGFloat = 12) -> Int {
        guard visibleHeight > 0, cardHeight > 0 else { return 5 }
        let usable = visibleHeight - margin * 2
        let fit = Int(floor((usable + gap) / (cardHeight + gap)))
        return max(1, min(5, fit))
    }

    /// Fires a card's auto-close timeout immediately (for deterministic testing).
    func triggerTimeout(for panel: NSPanel) {
        guard let idx = cards.firstIndex(where: { $0.panel === panel }) else { return }
        cards[idx].timeout?.cancel()
        cards[idx].timeout = nil
        cards[idx].remainingTimeout = 0
        cards[idx].timeoutStartedAt = nil
        let action = cards[idx].onTimeout
        action()
        dismiss(panel)
    }

    private func landingFrame(for panel: QuickAccessPanel) -> CGRect? {
        guard let index = cards.firstIndex(where: { $0.panel === panel }) else { return nil }
        let card = cards[index]
        let preceding = cards[..<index].filter {
            !$0.panel.parked && $0.screen == card.screen && $0.anchor == card.anchor
        }
        let height = preceding.reduce(CGFloat(16)) { $0 + $1.panel.frame.height + 12 }
        return stackFrame(for: card, offset: height)
    }

    func revealLandingCard(_ panel: NSPanel) {
        guard let panel = panel as? QuickAccessPanel, cards.contains(where: { $0.panel === panel }) else { return }
        if hidden {
            hidden = false
            for card in cards where card.panel !== panel && !card.panel.parked { card.panel.fade(visible: true) }
        }
        panel.alphaValue = 1
        panel.ignoresMouseEvents = false
        panel.orderFrontRegardless()
        scheduleTimeout(panel, hovering: false)
    }

    private func stackFrame(for card: Card, offset: CGFloat) -> CGRect {
        let screen = card.screen, size = card.panel.frame.size
        let inset = min(offset, max(0, screen.height - size.height - 16))
        let origin = card.anchor.origin(in: screen, size: size, inset: 16, verticalInset: inset)
        return CGRect(x: min(max(screen.minX, screen.maxX - size.width), max(screen.minX, origin.x)),
                      y: min(max(screen.minY, screen.maxY - size.height), max(screen.minY, origin.y)),
                      width: size.width, height: size.height)
    }

    @inline(never) private func positionCards(entering: QuickAccessPanel? = nil) {
        var heights: [String: [QuickAccessAnchor: CGFloat]] = [:]
        let stacked = cards.filter { !$0.panel.parked }
        for (index, card) in stacked.enumerated() {
            let frame = card.screen
            (card.panel.contentView as? QuickAccessCard)?.setStackCount(index == 0 ? stacked.count : 1)
            let key = NSStringFromRect(frame)
            let offset = heights[key]?[card.anchor] ?? 16
            let size = card.panel.frame.size
            if !frame.isEmpty {
                let target = stackFrame(for: card, offset: offset).origin
                let panel = card.panel
                if panel === entering {
                    let start = WinShotMotion.enabled
                        ? card.anchor.enterOrigin(target: target, size: size, in: frame, travel: 12) : target
                    panel.setFrameOrigin(start)
                    panel.orderFrontRegardless()
                    panel.move(to: target, entering: true)
                } else if panel.isVisible {
                    panel.move(to: target, entering: panel.entering)
                } else {
                    panel.setFrameOrigin(target)
                }
            }
            heights[key, default: [:]][card.anchor] = offset + card.panel.frame.height + 12
        }
        if let entering, !entering.isVisible { entering.orderFrontRegardless() }
    }

    private func finishDismiss(_ panel: QuickAccessPanel) {
        departing.removeAll { $0 === panel }
        panel.card?.releaseImage()
        panel.dismissSurface()
        IdleMemory.schedule()
    }

    func dismiss(_ panel: NSPanel, remember: Bool = true, reflow: Bool = true, animated: Bool = true) {
        guard let index = cards.firstIndex(where: { $0.panel === panel }) else { return }
        let card = cards.remove(at: index)
        let panel = card.panel
        card.timeout?.cancel()
        card.clearTemporaryFile()
        if remember, let reopen = card.reopen {
            closedStack.append(reopen)
            if closedStack.count > 50 { closedStack.removeFirst(closedStack.count - 50) }
        }
        panel.delegate = nil
        panel.ignoresMouseEvents = true
        panel.resignKey()
        panel.travel.cancel()
        panel.opacityMotion.cancel()
        endHover(panel)
        panel.card?.stopInteraction()
        // The exit animation only needs the small preview.
        panel.card?.subviews.compactMap { $0 as? PromiseThumbnail }.forEach { $0.releaseSource() }
        updateAllStackMenus()
        if reflow { positionCards() }
        guard animated, panel.isVisible, !card.screen.isEmpty, WinShotMotion.captureFeedbackEnabled else {
            finishDismiss(panel)
            return
        }
        departing.append(panel)
        let overshoot = max(16, floor(panel.frame.width / 6))
        let exitsLeft: Bool
        switch card.anchor {
        case .left, .bottomLeft: exitsLeft = true
        case .right, .bottomRight: exitsLeft = false
        default: exitsLeft = panel.frame.midX < card.screen.midX
        }
        let end = exitsLeft ? card.screen.minX - panel.frame.width - overshoot : card.screen.maxX + overshoot
        // Moving a window onto the next display stalls the window server, so the panel stays
        // on its own display, stretched to that edge, and the card slides inside it.
        let display = panel.screen?.frame ?? card.screen
        let sled = panel.anchor(to: exitsLeft ? display.minX : display.maxX)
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

    /// Close all stacked cards with the Windows batch confirmation toast.
    func closeAll() {
        let stacked = cards.filter { !$0.panel.parked }
        guard !stacked.isEmpty else { return }
        let anchor = stacked.first?.panel.frame
        let allInHistory = stacked.allSatisfy(\.inHistory)
        for card in stacked.reversed() {
            dismiss(card.panel, remember: true, reflow: false)
        }
        hidden = false
        let info = Self.closeAllConfirmation(count: stacked.count, allInHistory: allInHistory)
        Toast.show(info.title, message: info.message, above: anchor)
    }

    func dismiss() {
        for card in cards.reversed() {
            dismiss(card.panel, remember: true, reflow: false)
        }
        hidden = false
    }

    func shutDown() {
        for panel in cards.map(\.panel) { dismiss(panel, remember: false, reflow: false, animated: false) }
        for panel in departing {
            panel.travel.cancel()
            finishDismiss(panel)
        }
        for url in handoffTemporaryURLs {
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
        handoffTemporaryURLs.removeAll()
        closedStack.removeAll()
        hidden = false
    }

    deinit {
        for url in handoffTemporaryURLs {
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
    }

    func hide() {
        let stacked = cards.filter { !$0.panel.parked }
        hidden = true
        let anchor = stacked.first?.panel.frame
        for card in cards {
            endHover(card.panel)
            scheduleTimeout(card.panel, hovering: true)
            if !card.panel.parked { card.panel.fade(visible: false) }
        }
        if !stacked.isEmpty {
            let info = Self.hideAllConfirmation(count: stacked.count)
            Toast.show(info.title, message: info.message, above: anchor)
        }
    }

    private func stepAside(_ panel: QuickAccessPanel, _ parked: Bool) {
        guard cards.contains(where: { $0.panel === panel }) else { return }
        panel.parked = parked
        if parked { endHover(panel) }
        if !hidden { panel.fade(visible: !parked) }
        scheduleTimeout(panel, hovering: parked)
        updateAllStackMenus()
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
        while let reopen = closedStack.popLast() {
            if reopen() { return true }
        }
        return false
    }

    private func chooseExportFolder(_ folder: URL?) {
        let batch = cards.filter { !$0.panel.parked }
        for card in batch { scheduleTimeout(card.panel, hovering: true) }
        let picker = NSOpenPanel()
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.canCreateDirectories = true
        picker.directoryURL = folder
        picker.prompt = "Save all"
        NSApp.activate()
        guard picker.runModal() == .OK, let destination = picker.url else {
            for card in batch { scheduleTimeout(card.panel, hovering: false) }
            return
        }
        saveAll(to: destination, cards: batch)
    }

    func saveAll(to folder: URL) {
        saveAll(to: folder, cards: cards.filter { !$0.panel.parked })
    }

    private func saveAll(to folder: URL, cards batch: [Card]) {
        guard !batch.isEmpty else { return }
        let anchor = batch.first?.panel.frame
        var written = 0
        var failed = 0
        for card in batch {
            guard cards.contains(where: { $0.panel === card.panel }) else { continue }
            do {
                try card.export(folder)
                written += 1
                dismiss(card.panel)
            } catch {
                failed += 1
                scheduleTimeout(card.panel, hovering: false)
            }
        }
        let info = Self.batchSaveConfirmation(written: written, failed: failed, folder: folder)
        Toast.show(info.title, message: info.message, above: anchor)
    }

    func exportAll(to folder: URL) throws {
        for card in cards { try card.export(folder) }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if let panel = sender as? QuickAccessPanel { dismiss(panel) }
        return false
    }

}

final class QuickAccessPanel: NSPanel {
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
                   ease: entering ? WinShotMotion.easeOutBack : WinShotMotion.easeOutCubic) { [weak self] t in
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
        guard hypot(a.x - b.x, a.y - b.y) >= 4 else { return false }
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

/// Bottom duration and file-size strip for recording/GIF Quick Access cards.
final class QuickAccessMediaStrip: NSView {
    weak var contextOwner: ContextSurface?
    private var duration: TimeInterval?
    private let fileSize: Int64
    private let controlInset: CGFloat

    init(frame: CGRect, duration: TimeInterval?, fileSize: Int64, controlInset: CGFloat) {
        self.duration = duration
        self.fileSize = fileSize
        self.controlInset = controlInset
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func rightMouseDown(with event: NSEvent) { contextOwner?.rightMouseDown(with: event) }
    override func menu(for event: NSEvent) -> NSMenu? { contextOwner?.menu(for: event) }

    func update(duration: TimeInterval?) {
        self.duration = duration
        needsDisplay = true
    }

    static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    static func formatSize(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "" }
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024
        if kb < 1024 { return String(format: "%.0f KB", kb) }
        return String(format: "%.1f MB", kb / 1024)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let stripH: CGFloat = 24
        let gradH: CGFloat = 20
        let scrim = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.72)
        // Gradient ramp above the flat bottom strip (AppKit bottom-left origin).
        if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                     colors: [scrim.cgColor, scrim.withAlphaComponent(0).cgColor] as CFArray,
                                     locations: [0, 1]) {
            context.drawLinearGradient(gradient,
                                       start: CGPoint(x: 0, y: stripH),
                                       end: CGPoint(x: 0, y: stripH + gradH),
                                       options: [])
        }
        scrim.setFill()
        CGRect(x: 0, y: 0, width: bounds.width, height: stripH).fill()

        let pad: CGFloat = 6
        let runLeft = controlInset + pad
        let runRight = bounds.width - controlInset - pad
        guard runRight > runLeft else { return }

        let font = ShippedChrome.font(10.5, weight: .medium)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
        var textLeft = runLeft
        if let icon = ShippedGlyph.image("quick-access-camcorder", size: 12, color: .white) {
            let iconSize = CGSize(width: 12, height: 12)
            if iconSize.width < runRight - runLeft {
                icon.draw(in: CGRect(x: textLeft, y: (stripH - iconSize.height) / 2,
                                     width: iconSize.width, height: iconSize.height))
                textLeft += iconSize.width + 4
            }
        }
        var textRight = runRight
        if fileSize > 0 {
            let sizeText = Self.formatSize(fileSize) as NSString
            let measured = sizeText.size(withAttributes: attrs)
            sizeText.draw(at: CGPoint(x: runRight - measured.width, y: (stripH - measured.height) / 2),
                          withAttributes: attrs)
            textRight = runRight - measured.width - pad
        }
        if let duration, textRight > textLeft {
            let durText = Self.formatDuration(duration) as NSString
            let measured = durText.size(withAttributes: attrs)
            durText.draw(in: CGRect(x: textLeft, y: (stripH - measured.height) / 2,
                                    width: textRight - textLeft, height: measured.height),
                         withAttributes: attrs)
        }
    }
}

final class QuickAccessCard: ContextSurface {
    var sharingPicker: NSSharingServicePicker?
    var keyActions: [String: () -> Void] = [:]
    var overflowAction: (() -> Void)?
    private weak var focusedButton: ChromeButton?

    override func keyDown(with event: NSEvent) {
        if !performKey(event) { super.keyDown(with: event) }
    }

    func performKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if event.keyCode == 48, flags.isEmpty || flags == .shift {
            let buttons = hoverViews.compactMap { $0 as? ChromeButton }.filter { !$0.isHidden && $0.isEnabled }
            guard !buttons.isEmpty else { return false }
            let direction = flags.contains(.shift) ? -1 : 1
            let index = focusedButton.flatMap { previous in buttons.firstIndex { $0 === previous } }
                ?? (direction > 0 ? -1 : 0)
            focusedButton?.layer?.borderWidth = 0
            let button = buttons[(index + direction + buttons.count) % buttons.count]
            focusedButton = button
            button.wantsLayer = true
            button.layer?.borderColor = ShippedChrome.accent.cgColor
            button.layer?.borderWidth = 2
            button.layer?.cornerRadius = button.radius
            setHovered(true)
            return true
        }
        if flags.isEmpty, [36, 49, 76].contains(event.keyCode),
           let focusedButton, !focusedButton.isHidden, focusedButton.isEnabled {
            focusedButton.performClick(nil)
            return true
        }
        if flags == .shift && event.keyCode == 109 || flags == .control && event.keyCode == 96 {
            overflowAction?()
            return true
        }
        let key = event.keyCode == 53 ? "\u{1b}" : event.charactersIgnoringModifiers?.lowercased() ?? ""
        var prefix = ""
        if flags.contains(.option) { prefix += "⌥" }
        if flags.contains(.command) { prefix += "⌘" }
        if flags.contains(.control) || flags.contains(.shift) { return false }
        guard let action = keyActions[prefix + key] else { return false }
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
    private let statusTint: NSColor
    var onHover: ((Bool) -> Void)?
    var onHoverFrame: ((CGFloat) -> Void)?
    /// True while the real pointer is over the card, false when it leaves.
    var onPointer: ((Bool) -> Void)?
    private let hoverMotion = WinShotMotion.Tween()
    private let flashMotion = WinShotMotion.Tween()
    private var hoverAmount: CGFloat = 0
    private var hoverTarget: Bool?
    private var flashDwell: Task<Void, Never>?
    private var flashPointerOrigin: CGPoint?
    private var status: NSTextField?
    private lazy var statusScrim: QuickAccessTint = {
        let view = QuickAccessTint(frame: bounds)
        view.contextOwner = self
        view.wantsLayer = true
        view.layer?.backgroundColor = statusTint.cgColor
        view.autoresizingMask = [.width, .height]
        return view
    }()
    private var copyDwell: Task<Void, Never>?
    var isFlashing: Bool { status?.superview != nil }

    init(frame: CGRect, light: Bool, showControls: Bool) {
        self.showControls = showControls
        statusTint = ShippedChrome.color(light ? 0x6BECF3FC : 0x8C0F1219)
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
        if isFlashing { endStatusFlash(hovering: true) }
        setHovered(true)
        onPointer?(true)
    }
    override func mouseMoved(with event: NSEvent) {
        if isFlashing {
            let point = window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
            if let origin = flashPointerOrigin,
               abs(point.x - origin.x) > 3 || abs(point.y - origin.y) > 3 {
                endStatusFlash(hovering: true)
            }
        }
        onPointer?(true)
    }
    override func mouseExited(with event: NSEvent) {
        setHovered(false)
        onPointer?(false)
    }
    func stopInteraction() {
        hoverMotion.cancel()
        flashDwell?.cancel()
        flashDwell = nil
        flashMotion.cancel()
        flashPointerOrigin = nil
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
        guard let button = hoverViews.compactMap({ $0 as? ContextChromeButton })
                .first(where: { $0.title == "Copy" }) else { return }
        button.displayTitle = "Copied"
        button.setGlyph("Check", morph: true)
        copyDwell?.cancel()
        copyDwell = Task { [weak self, weak button] in
            do { try await Task.sleep(for: .milliseconds(1200)) } catch { return }
            button?.displayTitle = nil
            button?.setGlyph("quick-access-copy", morph: true)
            self?.copyDwell = nil
        }
    }

    func endStatusFlash(hovering: Bool? = nil) {
        flashDwell?.cancel()
        flashDwell = nil
        flashMotion.cancel()
        flashPointerOrigin = nil
        status?.removeFromSuperview()
        statusScrim.removeFromSuperview()
        let nextHover = hovering ?? (hoverTarget == true)
        hoverTarget = nil
        hoverViews.forEach { $0.isHidden = false; $0.alphaValue = 1 }
        setHovered(nextHover)
    }

    func flash(_ message: String, pointerOrigin: CGPoint = NSEvent.mouseLocation) {
        guard window?.isVisible == true else { return }
        flashDwell?.cancel()
        flashMotion.cancel()
        flashPointerOrigin = pointerOrigin
        let label = status ?? ShippedChrome.label(message, size: 13, weight: .semibold)
        status = label
        label.stringValue = message
        label.alignment = .center
        label.wantsLayer = true
        label.frame = CGRect(x: 8, y: bounds.midY - 11, width: bounds.width - 16, height: 22)
        label.alphaValue = 1
        addSubview(statusScrim, positioned: .above, relativeTo: nil)
        addSubview(label, positioned: .above, relativeTo: nil)
        hoverMotion.cancel()
        hoverViews.forEach { $0.isHidden = true }
        hoverAmount = 1
        onHoverFrame?(1)
        onHover?(true)
        let hold = min(5200, max(1300, message.split(whereSeparator: \.isWhitespace).count * 300))
        flashDwell = Task { [weak self, weak label] in
            do { try await Task.sleep(for: .milliseconds(hold)) } catch { return }
            self?.flashDwell = nil
            self?.flashMotion.run(420, on: self?.window?.screen, ease: WinShotMotion.easeOutCubic) { t in
                label?.alphaValue = 1 - t
            } done: { [weak self] in
                self?.endStatusFlash()
            }
        }
    }
}

@MainActor
enum DragPNG {
    static func filename() -> String {
        Settings().captureFilename()
    }

    static func write(_ image: CGImage, filename: String) throws -> URL {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("WinShotDrag", isDirectory: true)
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            let stem = URL(fileURLWithPath: filename.isEmpty ? self.filename() : filename)
                .deletingPathExtension().lastPathComponent
            return try CaptureFilename.claim(stem, extension: "png") { name in
                let url = folder.appendingPathComponent(name)
                try Images.png(image).write(to: url, options: .atomic)
                return url
            }
        } catch {
            try? fm.removeItem(at: folder)
            throw error
        }
    }

    static func retire(_ url: URL) {
        // Some recipients open the URL asynchronously after AppKit ends the session.
        let folder = url.deletingLastPathComponent()
        DispatchQueue.main.asyncAfter(deadline: .now() + 120) {
            try? FileManager.default.removeItem(at: folder)
        }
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
    let suggestedFilename: String
    private var original: NSImage?
    private var frosted: NSImage?
    private var frostAmount: CGFloat = 0
    private var draggedStill: URL?
    private(set) var isDragging = false
    private(set) var dragKeepOpenAtStart = false
    var onDragStateChanged: ((Bool, Bool) -> Void)?
    var onImageChanged: ((CGImage) -> Void)?

    init(image: CGImage, displaySize: CGSize, mediaURL: URL?, suggestedFilename: String? = nil) {
        previewSize = displaySize
        self.mediaURL = mediaURL
        self.suggestedFilename = suggestedFilename ?? DragPNG.filename()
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

    func releaseSource() { source = nil }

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

    /// Rounded thumbnail ghost for drag-out sessions.
    func dragGhostImage() -> NSImage? {
        guard let original else { return nil }
        let size = bounds.size.width > 0 ? bounds.size : previewSize
        let ghost = NSImage(size: size)
        ghost.lockFocus()
        let rect = CGRect(origin: .zero, size: size)
        let path = NSBezierPath(roundedRect: rect, xRadius: 11, yRadius: 11)
        path.addClip()
        original.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 0.92)
        ShippedChrome.color(0x44FFFFFF).setStroke()
        path.lineWidth = 1
        path.stroke()
        ghost.unlockFocus()
        return ghost
    }

    override func mouseDragged(with event: NSEvent) {
        guard click.dragged(event), let writer = dragPayload() as? NSURL else { return }
        if mediaURL == nil { draggedStill = writer as URL }
        let item = NSDraggingItem(pasteboardWriter: writer)
        item.setDraggingFrame(bounds, contents: dragGhostImage() ?? image)
        dragKeepOpenAtStart = event.modifierFlags.contains(.option)
        isDragging = true
        onDragStateChanged?(true, false)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func dragPayload() -> NSPasteboardWriting? {
        if let mediaURL, source != nil { return mediaURL as NSURL }
        guard let source else { return nil }
        let name = suggestedFilename == "WinShot Capture.png" ? DragPNG.filename() : suggestedFilename
        do { return try DragPNG.write(source, filename: name) as NSURL }
        catch { Toast.report(error); return nil }
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        completeDrag(operation, keepOpen: dragKeepOpenAtStart)
    }

    func completeDrag(_ operation: NSDragOperation, keepOpen: Bool) {
        if let draggedStill { DragPNG.retire(draggedStill) }
        draggedStill = nil
        isDragging = false
        dragKeepOpenAtStart = false
        onDragStateChanged?(false, !operation.isEmpty && !keepOpen)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
}

private final class PinPanel: RecordingPanel {
    let motion = WinShotMotion.Tween()
    let growMotion = WinShotMotion.Tween()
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
        growMotion.cancel()
        let from = alphaValue
        motion.run(isVisible ? WinShotMotion.swap : 0, on: screen, ease: WinShotMotion.easeInCubic) { [weak self] t in
            self?.alphaValue = from * (1 - t)
        } done: { [weak self] in self?.close() }
    }

    /// Grows smoothly out of `origin` (Quick Access card rect) to `target` over 100 ms.
    func grow(from origin: CGRect, to target: CGRect) {
        guard WinShotMotion.enabled, origin != target else {
            setFrame(target, display: true)
            return
        }
        setFrame(origin, display: true)
        let scale = backingScaleFactor
        growMotion.run(WinShotMotion.quickAccessEnter, on: screen, ease: WinShotMotion.easeOutCubic) { [weak self] t in
            guard let self else { return }
            setFrame(WinShotMotion.rect(origin, target, t, scale: scale), display: true)
        }
    }

    override func keyDown(with event: NSEvent) {
        if let pin = contentView as? PinSurface, pin.handlePinKey(event) { return }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let pin = contentView as? PinSurface, pin.handlePinKey(event) { return true }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor
final class Pins: NSObject, NSWindowDelegate {
    static let cascadeOffset: CGFloat = 24
    private var panels: [PinPanel] = []
    private var openCount = 0

    /// Cascade 24 px × (index % 8), clamped inside the cursor screen's visible work area.
    static func cascadeOrigin(area: CGRect, size: CGSize, index: Int) -> CGPoint {
        let offset = CGFloat(max(0, index) % 8) * cascadeOffset
        let rawX = (area.midX - size.width / 2 + offset).rounded()
        let rawY = (area.midY - size.height / 2 - offset).rounded()
        let maxX = max(area.minX, area.maxX - size.width)
        let maxY = max(area.minY, area.maxY - size.height)
        return CGPoint(x: min(maxX, max(area.minX, rawX)),
                       y: min(maxY, max(area.minY, rawY)))
    }

    @discardableResult
    func add(_ image: CGImage, rounded: Bool = true, shadow: Bool = true, border: Bool = false,
             growFrom: CGRect? = nil,
             edit: @escaping () -> Void, copy: @escaping () -> Void, save: @escaping () -> Void) -> Bool {
        let targetScreen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        let available = targetScreen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 900, height: 600)
        let natural = CGSize(width: CGFloat(image.width), height: CGFloat(image.height))
        let initialScale = min(1, available.width * 0.6 / max(1, natural.width),
                               available.height * 0.6 / max(1, natural.height))
        let size = CGSize(width: max(80, (natural.width * initialScale).rounded()),
                          height: max(60, (natural.height * initialScale).rounded()))
        let panel = PinPanel.floating(size: size, canActivate: false)
        panel.title = "Pinned Capture"
        panel.delegate = self
        panel.hasShadow = shadow
        panel.isMovableByWindowBackground = false
        let pin = PinSurface(size: size, image: image, rounded: rounded, naturalSize: natural, initialScale: initialScale)
        pin.layer?.borderWidth = border ? 1 : 0
        pin.layer?.borderColor = ShippedChrome.line.cgColor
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
        let cascadeIndex = openCount
        openCount += 1
        let origin = Self.cascadeOrigin(area: available, size: size, index: cascadeIndex)
        let targetRect = CGRect(origin: origin, size: size)
        let canGrow: Bool
        if let growFrom, growFrom.width > 1, growFrom.height > 1 {
            let originScreen = NSScreen.screens.first { $0.frame.intersects(growFrom) }
            let destScreen = NSScreen.screens.first { $0.frame.intersects(targetRect) } ?? targetScreen
            canGrow = originScreen == nil || destScreen == nil || originScreen === destScreen
        } else {
            canGrow = false
        }
        if canGrow, let growFrom {
            panel.setFrame(growFrom, display: false)
            panel.orderFrontRegardless()
            panel.grow(from: growFrom, to: targetRect)
        } else {
            panel.setFrame(targetRect, display: false)
            panel.orderFrontRegardless()
        }
        panels.append(panel)
        return canGrow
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
    static let chipOrder = ["Edit", "Copy", "Save", "Lock", "Close"]
    static let lockedChipOrder = ["Lock", "Close"]
    static let chipSize: CGFloat = 28
    static let chipRadius: CGFloat = 8
    static let chipGap: CGFloat = 4
    static let barPad: CGFloat = 6
    static let barTopInset: CGFloat = 4
    static let minScale: CGFloat = 0.2
    static let maxScale: CGFloat = 3.0
    static let scaleStep: CGFloat = 1.1
    static let opacityStep: CGFloat = 0.1
    static let minOpacity: CGFloat = 0.3
    static let tooltipDelayMs: Int = 300
    static let preciseScrollThreshold: CGFloat = 12

    var copy: (() -> Void)?
    var save: (() -> Void)?
    var lock: (() -> Void)?
    var close: (() -> Void)?
    let naturalSize: CGSize
    private(set) var scale: CGFloat
    private(set) var opacity: CGFloat = 1
    private(set) var focusedChipKey: String?
    private var preciseScrollAccum: CGFloat = 0

    private let toolbar = ShippedChrome.surface(ShippedChrome.color(0xEB262628), radius: 8, border: ShippedChrome.line)
    private let zoomChip = ShippedChrome.surface(ShippedChrome.color(0xEB262628), radius: 10, border: ShippedChrome.line)
    private let zoomLabel = ShippedChrome.label("100%", size: 11, weight: .bold)
    private let lockBadge = ShippedChrome.surface(ShippedChrome.color(0xD9262628), radius: 11, border: ShippedChrome.accent)
    private let lockBadgeIcon = NSImageView()
    private var tracking: NSTrackingArea?
    private let chromeMotion = WinShotMotion.Tween()
    private let imageMotion = WinShotMotion.Tween()
    private let lockSwapMotion = WinShotMotion.Tween()
    private weak var thumbnail: NSImageView?
    private var hovered = false
    private var lockedPointerMonitors: [Any] = []
    private var dragOrigin: CGPoint?
    private var dragging = false
    private var resize: (handle: ResizeHandle, frame: CGRect, start: CGPoint)?
    private var toolbarButtons: [String: ContextChromeButton] = [:]
    private var readout: NSPanel?
    private var readoutTimer: Timer?
    private(set) var readoutText: String?
    private var tooltipPanel: NSPanel?
    private var tooltipTimer: Timer?
    private var hoveredTooltipKey: String?
    private(set) var activeTooltipText: String?
    override var mouseDownCanMoveWindow: Bool { false }

    var locked = false {
        didSet {
            guard locked != oldValue else { return }
            window?.ignoresMouseEvents = locked || (window as? PinPanel)?.headedForVisible == false
            window?.isMovable = !locked
            stopLockedTracking()
            lockBadge.isHidden = !locked
            if locked {
                focusedChipKey = nil
                hideChipTooltip()
                trackLockedPointer()
            }
            updateFocusRing()
            animateLockToolbarSwap(wasLocked: oldValue)
            updateHoverAppearance()
        }
    }

    static func barWidth(count: Int) -> CGFloat {
        CGFloat(count) * chipSize + CGFloat(max(0, count - 1)) * chipGap + barPad * 2
    }

    static func zoomChipText(for scale: CGFloat) -> String {
        let percent = Double(scale) * 100.0
        if percent >= 10.0 { return "\(Int(percent.rounded()))%" }
        if percent >= 1.0 {
            let rounded = (percent * 10).rounded() / 10
            return rounded.truncatingRemainder(dividingBy: 1) == 0 ? "\(Int(rounded))%" : String(format: "%.1f%%", rounded)
        }
        return String(format: "%.1f%%", max(percent, 0.1))
    }

    static func adjustScale(_ current: CGFloat, deltaY: CGFloat) -> CGFloat {
        guard deltaY != 0 else { return current }
        let multiplier = deltaY > 0 ? scaleStep : (1.0 / scaleStep)
        let floorScale = min(minScale, current)
        return min(maxScale, max(floorScale, current * multiplier))
    }

    static func adjustOpacity(_ current: CGFloat, deltaY: CGFloat) -> CGFloat {
        guard deltaY != 0 else { return current }
        let next = current + (deltaY > 0 ? opacityStep : -opacityStep)
        return min(1.0, max(minOpacity, (next * 10).rounded() / 10))
    }

    /// Windows `FitToWidth`: drop chips from the left (Edit -> Copy -> Save) when narrow so Lock
    /// and Close always stay inside the pin window and clickable even on an 80 pt pin.
    static func fitToWidth(availableWidth: CGFloat, locked: Bool) -> [String] {
        if locked { return lockedChipOrder }
        var keys = chipOrder
        let budget = availableWidth - 4
        while keys.count > lockedChipOrder.count && barWidth(count: keys.count) > budget {
            keys.removeFirst()
        }
        return keys
    }

    var visibleChipKeys: [String] {
        Self.fitToWidth(availableWidth: bounds.width, locked: locked)
    }

    func toolbarButton(for key: String) -> ChromeButton? { toolbarButtons[key] }
    var toolbarFrame: CGRect { toolbar.frame }

    var zoomChipText: String { zoomLabel.stringValue }
    var isLockBadgeVisible: Bool { !lockBadge.isHidden }
    var isZoomChipVisible: Bool { !zoomChip.isHidden }
    var toolbarWidth: CGFloat { toolbar.frame.width }
    var isLockSwapAnimating: Bool { lockSwapMotion.isRunning }

    func tooltipText(for key: String) -> String {
        switch key {
        case "Edit": return "Edit"
        case "Copy": return "Copy (⌘C)"
        case "Save": return "Save (⌘S)"
        case "Lock": return locked ? "Unlock — ⌘L" : "Lock (click-through) — ⌘L"
        case "Close": return "Close"
        default: return key
        }
    }

    /// Corners take a 14 point square and edges a 6 point band.
    func resizeHandle(at point: CGPoint) -> ResizeHandle? {
        guard !locked, bounds.contains(point) else { return nil }
        if !toolbar.isHidden && toolbar.frame.contains(point) { return nil }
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
        let local = convert(event.locationInWindow, from: nil)
        if let window, let handle = resizeHandle(at: local) {
            resize = (handle, window.frame, window.convertPoint(toScreen: event.locationInWindow))
            return
        }
        focusedChipKey = nil
        updateFocusRing()
        super.mouseDown(with: event)
        dragOrigin = window?.convertPoint(toScreen: event.locationInWindow)
    }

    /// Resizes on the picture's own shape, leaving the opposite side where it was.
    private func drag(_ resize: (handle: ResizeHandle, frame: CGRect, start: CGPoint), to point: CGPoint) {
        guard let panel = window as? RecordingPanel else { return }
        let start = resize.frame, side = resize.handle.horizontal, end = resize.handle.vertical
        let wide = (start.width + side * (point.x - resize.start.x)) / start.width
        let tall = (start.height - end * (point.y - resize.start.y)) / start.height
        var factor = side == 0 ? tall : end == 0 ? wide : abs(wide - 1) > abs(tall - 1) ? wide : tall
        let minFactor = max(Self.minScale * naturalSize.width / max(1, start.width), 16 / max(1, start.width), 16 / max(1, start.height))
        let maxFactor = Self.maxScale * naturalSize.width / max(1, start.width)
        factor = min(maxFactor, max(minFactor, factor))
        let newSize = CGSize(width: max(1, (start.width * factor).rounded()),
                             height: max(1, (start.height * factor).rounded()))
        panel.resizeSurface(to: newSize)
        let size = panel.frame.size
        panel.setFrameOrigin(CGPoint(
            x: side < 0 ? start.maxX - size.width : side > 0 ? start.minX : start.midX - size.width / 2,
            y: end < 0 ? start.minY : end > 0 ? start.maxY - size.height : start.midY - size.height / 2))
        syncScaleFromBounds()
    }

    override func mouseMoved(with event: NSEvent) {
        if locked {
            checkLockedPointer()
            updateChipTooltip(at: convert(event.locationInWindow, from: nil))
            return
        }
        let local = convert(event.locationInWindow, from: nil)
        updateChipTooltip(at: local)
        (resizeHandle(at: local)?.cursor ?? .arrow).set()
    }

    override func mouseDragged(with event: NSEvent) {
        if let resize, let window { return drag(resize, to: window.convertPoint(toScreen: event.locationInWindow)) }
        guard !locked, let window, let dragOrigin else { return }
        dragging = click.dragged(event) || dragging
        guard dragging else { return }
        let point = window.convertPoint(toScreen: event.locationInWindow)
        // Allow dragging partially off-screen without snapping back (matching Windows FastPinWindow).
        window.setFrameOrigin(CGPoint(x: window.frame.minX + point.x - dragOrigin.x,
                                      y: window.frame.minY + point.y - dragOrigin.y))
        self.dragOrigin = point
    }

    override func otherMouseDown(with event: NSEvent) {
        if event.buttonNumber == 2 { close?() } else { super.otherMouseDown(with: event) }
    }

    override func mouseUp(with event: NSEvent) {
        if resize != nil {
            resize = nil
            return
        }
        let local = convert(event.locationInWindow, from: nil)
        let overButton = !toolbar.isHidden && toolbar.frame.contains(local)
        if click.end(event), !overButton {
            close?()
        }
        dragOrigin = nil
        dragging = false
    }

    init(size: CGSize, image: CGImage, rounded: Bool, naturalSize: CGSize? = nil, initialScale: CGFloat? = nil) {
        let natural = naturalSize ?? CGSize(width: CGFloat(image.width), height: CGFloat(image.height))
        self.naturalSize = natural
        self.scale = initialScale ?? (size.width / max(1, natural.width))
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

    override func layout() {
        super.layout()
        let targetWidth = lockSwapMotion.isRunning && toolbar.frame.width > 0
            ? toolbar.frame.width
            : Self.barWidth(count: visibleChipKeys.count)
        layoutToolbar(width: targetWidth)
        layoutZoomChip()
        lockBadge.frame = CGRect(x: 6, y: max(0, bounds.maxY - 6 - 22), width: 22, height: 22)
    }

    func restoreOpacity() {
        opacity = 1
        window?.alphaValue = 1
    }

    func resetToNatural() {
        scale = 1.0
        opacity = 1.0
        window?.alphaValue = 1.0
        if let panel = window as? RecordingPanel {
            let center = CGPoint(x: panel.frame.midX, y: panel.frame.midY)
            panel.resizeSurface(to: naturalSize)
            panel.setFrameOrigin(CGPoint(x: (center.x - panel.frame.width / 2).rounded(),
                                         y: (center.y - panel.frame.height / 2).rounded()))
        }
        updateZoomChip()
        showReadout("100%", at: CGPoint(x: bounds.midX, y: bounds.midY))
    }

    private func syncScaleFromBounds() {
        guard naturalSize.width > 0, naturalSize.height > 0 else { return }
        let sx = bounds.width / naturalSize.width
        let sy = bounds.height / naturalSize.height
        scale = min(Self.maxScale, max(sx, sy))
        updateZoomChip()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let lockItem = menu?.items.first { $0.keyEquivalent == "l" }
        lockItem?.title = locked ? "Unlock" : "Lock"
        lockItem?.state = locked ? .on : .off
        return menu
    }

    override func rightMouseDown(with event: NSEvent) { super.rightMouseDown(with: event) }

    func installToolbar() {
        let barW = Self.barWidth(count: visibleChipKeys.count)
        let barH = Self.chipSize + Self.barPad * 2
        toolbar.frame = CGRect(x: bounds.midX - barW / 2, y: max(0, bounds.maxY - Self.barTopInset - barH),
                               width: barW, height: barH)
        toolbar.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin]
        toolbar.alphaValue = 0
        toolbar.isHidden = true
        toolbar.wantsLayer = true
        toolbar.layer?.masksToBounds = true

        let entries: [(String, String, () -> Void)] = [
            ("Edit", "quick-access-edit", { [weak self] in self?.edit?() }),
            ("Copy", "quick-access-copy", { [weak self] in self?.copy?() }),
            ("Save", "quick-access-save", { [weak self] in self?.save?() }),
            ("Lock", "quick-access-unlock", { [weak self] in self?.lock?() }),
            ("Close", "quick-access-close", { [weak self] in self?.close?() })
        ]
        let menu = NSMenu()
        for entry in entries {
            let button = ContextChromeButton(entry.0, glyph: entry.1, width: Self.chipSize, height: Self.chipSize,
                                             glyphOnly: true, run: entry.2)
            button.contextOwner = self
            button.radius = Self.chipRadius
            button.face = .clear
            button.edge = .clear
            button.hoverFace = ShippedChrome.color(0x26FFFFFF)
            button.pressFace = ShippedChrome.color(0x3DFFFFFF)
            button.toolTip = tooltipText(for: entry.0)
            button.setAccessibilityLabel(entry.0)
            toolbar.addSubview(button)
            toolbarButtons[entry.0] = button
            if entry.0 == "Close" { menu.addItem(.separator()) }
            let item = PropertyMenuItem(title: entry.0 == "Save" ? "Save…" : entry.0, run: entry.2)
            if entry.0 == "Lock" { item.keyEquivalent = "l" }
            if entry.0 == "Copy" { item.keyEquivalent = "c" }
            if entry.0 == "Save" { item.keyEquivalent = "s" }
            menu.addItem(item)
        }
        // Persistent zoom-% chip directly under the toolbar.
        zoomChip.alphaValue = 0
        zoomChip.isHidden = true
        zoomLabel.alignment = .center
        zoomLabel.textColor = ShippedChrome.ink
        zoomChip.addSubview(zoomLabel)
        addSubview(zoomChip)

        // Always-on lock badge in top-left corner when locked.
        lockBadge.frame = CGRect(x: 6, y: max(0, bounds.maxY - 6 - 22), width: 22, height: 22)
        lockBadge.autoresizingMask = [.maxXMargin, .minYMargin]
        lockBadgeIcon.image = ShippedGlyph.image("quick-access-lock", size: 12, color: ShippedChrome.ink)
        lockBadgeIcon.frame = CGRect(x: 5, y: 5, width: 12, height: 12)
        lockBadge.addSubview(lockBadgeIcon)
        lockBadge.isHidden = !locked
        addSubview(lockBadge)

        addSubview(toolbar)
        self.menu = menu
        updateZoomChip()

        layoutToolbar(width: barW)
        layoutZoomChip()
    }

    private func layoutToolbar(width: CGFloat) {
        let barH = Self.chipSize + Self.barPad * 2
        let x = min(max(0, bounds.width - width), max(0, ((bounds.width - width) / 2).rounded()))
        let y = max(0, bounds.maxY - Self.barTopInset - barH)
        toolbar.frame = CGRect(x: x, y: y, width: width, height: barH)
        let visible = Set(visibleChipKeys)
        // Anchor every chip from the bar's right edge so Lock and Close stay planted as the bar glides.
        let count = Self.chipOrder.count
        for (index, key) in Self.chipOrder.enumerated() {
            guard let button = toolbarButtons[key] else { continue }
            let fromEnd = count - 1 - index
            let chipX = width - Self.barPad - Self.chipSize - CGFloat(fromEnd) * (Self.chipSize + Self.chipGap)
            button.frame = CGRect(x: chipX, y: Self.barPad, width: Self.chipSize, height: Self.chipSize)
            if !lockSwapMotion.isRunning {
                button.isHidden = !visible.contains(key)
                button.alphaValue = visible.contains(key) ? 1 : 0
            }
        }
    }

    private func updateZoomChip() {
        zoomLabel.stringValue = Self.zoomChipText(for: scale)
        layoutZoomChip()
    }

    private func layoutZoomChip() {
        let text = zoomLabel.stringValue as NSString
        let measured = text.size(withAttributes: [.font: zoomLabel.font ?? ShippedChrome.font(11, weight: .bold)])
        let w = ceil(measured.width) + 14
        let h = ceil(measured.height) + 6
        let x = (toolbar.frame.midX - w / 2).rounded()
        let y = toolbar.frame.minY - 4 - h
        zoomChip.frame = CGRect(x: x, y: y, width: w, height: h)
        zoomChip.layer?.cornerRadius = h / 2
        zoomLabel.frame = CGRect(x: 0, y: (h - measured.height) / 2, width: w, height: measured.height)
        let fits = y >= 2 && x >= 0 && x + w <= bounds.width
        zoomChip.isHidden = !fits || toolbar.isHidden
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
        hideChipTooltip()
        if locked { return checkLockedPointer() }
        NSCursor.arrow.set()
        setHovered(false)
    }

    private func updateLockButtonLabels() {
        guard let lock = toolbarButtons["Lock"] else { return }
        lock.title = locked ? "Unlock" : "Lock"
        lock.setGlyph(locked ? "quick-access-lock" : "quick-access-unlock", morph: true)
        lock.setAccessibilityLabel(lock.title)
        lock.toolTip = tooltipText(for: "Lock")
    }

    /// Glides toolbar width and cross-dissolves Edit/Copy/Save over WinShotMotion.swap (220 ms).
    private func animateLockToolbarSwap(wasLocked: Bool) {
        updateLockButtonLabels()
        let targetWidth = Self.barWidth(count: visibleChipKeys.count)
        let fromWidth = toolbar.frame.width > 0 ? toolbar.frame.width : Self.barWidth(count: wasLocked ? Self.lockedChipOrder.count : Self.chipOrder.count)
        let transientKeys = ["Edit", "Copy", "Save"]
        lockSwapMotion.cancel()

        guard toolbar.alphaValue > 0.01, WinShotMotion.enabled, fromWidth != targetWidth else {
            for key in transientKeys {
                toolbarButtons[key]?.isHidden = locked
                toolbarButtons[key]?.alphaValue = locked ? 0 : 1
            }
            layoutToolbar(width: targetWidth)
            layoutZoomChip()
            return
        }

        for key in transientKeys {
            toolbarButtons[key]?.isHidden = false
            toolbarButtons[key]?.alphaValue = locked ? 1 : 0
        }
        let locking = locked
        lockSwapMotion.run(WinShotMotion.swap, on: window?.screen, ease: WinShotMotion.easeOutCubic) { [weak self] t in
            guard let self else { return }
            let width = WinShotMotion.mix(fromWidth, targetWidth, t).rounded()
            layoutToolbar(width: width)
            layoutZoomChip()
            let chipAlpha: CGFloat = locking ? max(0, 1 - min(1, t * 2)) : max(0, t * 2 - 1)
            for key in transientKeys { toolbarButtons[key]?.alphaValue = chipAlpha }
        } done: { [weak self] in
            guard let self else { return }
            for key in transientKeys {
                toolbarButtons[key]?.isHidden = locked
                toolbarButtons[key]?.alphaValue = locked ? 0 : 1
            }
            layoutToolbar(width: Self.barWidth(count: visibleChipKeys.count))
            layoutZoomChip()
        }
    }

    func setHovered(_ hovered: Bool) {
        guard self.hovered != hovered else { return }
        self.hovered = hovered
        updateHoverAppearance()
    }

    private var toolbarShouldShow: Bool { hovered || focusedChipKey != nil }

    private func updateHoverAppearance() {
        let show = toolbarShouldShow
        let from = toolbar.alphaValue
        let to: CGFloat = show ? 1 : 0
        let screen = window?.screen
        if show {
            toolbar.isHidden = false
            layoutZoomChip()
        }
        if from != to || chromeMotion.isRunning {
            chromeMotion.run(window?.isVisible == true ? WinShotMotion.quick : 0, on: screen,
                             ease: show ? WinShotMotion.easeOutCubic : WinShotMotion.easeInCubic) { [weak self] t in
                guard let self else { return }
                let value = WinShotMotion.mix(from, to, t)
                toolbar.alphaValue = value
                zoomChip.alphaValue = value
            } done: { [weak self] in
                guard let self else { return }
                if to == 0 {
                    toolbar.isHidden = true
                    zoomChip.isHidden = true
                }
            }
        }
        guard let thumbnail else { return }
        let imageFrom = thumbnail.alphaValue
        let imageTo: CGFloat = locked && hovered ? 0.85 : 1
        guard imageFrom != imageTo || imageMotion.isRunning else { return }
        imageMotion.run(window?.isVisible == true ? WinShotMotion.quick : 0, on: screen,
                        ease: imageTo < imageFrom ? WinShotMotion.easeOutCubic : WinShotMotion.easeInCubic) { [weak thumbnail] t in
            thumbnail?.alphaValue = WinShotMotion.mix(imageFrom, imageTo, t)
        }
    }

    /// The pin stays click-through except over its two controls.
    func checkLockedPointer(at point: CGPoint = NSEvent.mouseLocation) {
        guard locked, let window else { return }
        let inside = window.isVisible && window.frame.contains(point)
        setHovered(inside)
        let reachable = inside && (window as? PinPanel)?.headedForVisible != false
            && visibleChipKeys.contains { key in
                guard let button = toolbarButtons[key], !button.isHidden, button.isEnabled else { return false }
                return window.convertToScreen(button.convert(button.bounds, to: nil)).contains(point)
            }
        window.ignoresMouseEvents = !reachable
    }

    private func updateFocusRing() {
        for (key, button) in toolbarButtons {
            let focused = (key == focusedChipKey)
            button.wantsLayer = true
            button.layer?.borderWidth = focused ? 1.5 : 0
            button.layer?.borderColor = focused ? ShippedChrome.accent.cgColor : nil
            button.layer?.cornerRadius = Self.chipRadius
        }
    }

    private func updateChipTooltip(at localPoint: CGPoint) {
        guard !toolbar.isHidden else { hideChipTooltip(); return }
        let inBar = toolbar.convert(localPoint, from: self)
        let hit = visibleChipKeys.first { key in
            guard let btn = toolbarButtons[key], !btn.isHidden else { return false }
            return btn.frame.contains(inBar)
        }
        if hit == hoveredTooltipKey { return }
        hideChipTooltip()
        hoveredTooltipKey = hit
        guard let key = hit else { return }
        tooltipTimer = Timer.scheduledTimer(withTimeInterval: Double(Self.tooltipDelayMs) / 1000.0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.presentChipTooltip(for: key) }
        }
    }

    func presentChipTooltip(for key: String) {
        guard let window, let button = toolbarButtons[key], !button.isHidden else { return }
        let text = tooltipText(for: key)
        activeTooltipText = text
        let font = ShippedChrome.font(11)
        let measured = (text as NSString).size(withAttributes: [.font: font])
        let size = CGSize(width: ceil(measured.width) + 14, height: ceil(measured.height) + 8)
        let panel = tooltipPanel ?? {
            let p = NSPanel(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
            p.isReleasedWhenClosed = false
            p.isOpaque = false
            p.backgroundColor = .clear
            p.ignoresMouseEvents = true
            p.level = window.level
            return p
        }()
        let surface = ShippedChrome.surface(ShippedChrome.color(0xF0202022), radius: 6, border: ShippedChrome.line)
        surface.frame = CGRect(origin: .zero, size: size)
        let label = ShippedChrome.label(text, size: 11)
        label.alignment = .center
        label.frame = CGRect(x: 0, y: (size.height - measured.height) / 2, width: size.width, height: measured.height)
        surface.addSubview(label)
        panel.setContentSize(size)
        panel.contentView = surface
        let btnInWindow = button.convert(button.bounds, to: nil)
        let btnScreen = window.convertToScreen(btnInWindow)
        panel.setFrameOrigin(CGPoint(x: (btnScreen.midX - size.width / 2).rounded(),
                                     y: (btnScreen.minY - size.height - 6).rounded()))
        if panel.parent == nil { window.addChildWindow(panel, ordered: .above) }
        panel.alphaValue = 1
        tooltipPanel = panel
    }

    private func hideChipTooltip() {
        tooltipTimer?.invalidate()
        tooltipTimer = nil
        hoveredTooltipKey = nil
        activeTooltipText = nil
        guard let tooltipPanel else { return }
        tooltipPanel.parent?.removeChildWindow(tooltipPanel)
        tooltipPanel.orderOut(nil)
        self.tooltipPanel = nil
    }

    private func showReadout(_ text: String, at localPoint: CGPoint? = nil) {
        guard let window else { return }
        readoutText = text
        let font = ShippedChrome.font(12, weight: .semibold)
        let measured = (text as NSString).size(withAttributes: [.font: font])
        let size = CGSize(width: max(56, ceil(measured.width) + 18), height: 26)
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
        let badge = ShippedChrome.surface(ShippedChrome.color(0xEB262628), radius: size.height / 2, border: ShippedChrome.line)
        badge.frame = CGRect(origin: .zero, size: size)
        let label = ShippedChrome.label(text, size: 12, weight: .semibold)
        label.textColor = .white
        label.alignment = .center
        label.frame = CGRect(x: 0, y: 5, width: size.width, height: 16)
        badge.addSubview(label)
        panel.setContentSize(size)
        panel.contentView = badge
        // Position near the pointer (clamped inside pin bounds), or centered when no pointer given.
        let originInWindow: CGPoint
        if let pt = localPoint {
            let x = min(max(2, bounds.width - size.width - 2), max(2, pt.x + 12))
            let y = min(max(2, bounds.height - size.height - 2), max(2, pt.y - size.height - 12))
            originInWindow = CGPoint(x: x, y: y)
        } else {
            originInWindow = CGPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2)
        }
        let screenOrigin = window.convertPoint(toScreen: originInWindow)
        panel.setFrameOrigin(screenOrigin)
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
        hideChipTooltip()
        stopLockedTracking()
        chromeMotion.cancel()
        imageMotion.cancel()
        lockSwapMotion.cancel()
    }

    /// Accumulates precise trackpad scroll deltas until `preciseScrollThreshold` is reached before
    /// firing one discrete step; discrete mouse wheel notches step immediately.
    func consumeScrollStep(deltaY: CGFloat, precise: Bool, phase: NSEvent.Phase = [],
                           momentumPhase: NSEvent.Phase = []) -> CGFloat {
        if phase == .ended || phase == .cancelled || momentumPhase == .ended || momentumPhase == .cancelled {
            preciseScrollAccum = 0
        }
        guard deltaY != 0 else { return 0 }
        guard precise else {
            preciseScrollAccum = 0
            return deltaY > 0 ? 1 : -1
        }
        if (preciseScrollAccum > 0 && deltaY < 0) || (preciseScrollAccum < 0 && deltaY > 0) {
            preciseScrollAccum = 0
        }
        preciseScrollAccum += deltaY
        guard abs(preciseScrollAccum) >= Self.preciseScrollThreshold else { return 0 }
        let direction: CGFloat = preciseScrollAccum > 0 ? 1 : -1
        preciseScrollAccum -= direction * Self.preciseScrollThreshold
        return direction
    }

    override func scrollWheel(with event: NSEvent) {
        guard !locked else { return }
        let step = consumeScrollStep(deltaY: event.scrollingDeltaY,
                                     precise: event.hasPreciseScrollingDeltas,
                                     phase: event.phase,
                                     momentumPhase: event.momentumPhase)
        guard step != 0 else { return }
        let pointer = event.locationInWindow
        if event.modifierFlags.intersection([.command, .control]).isEmpty {
            let newScale = Self.adjustScale(scale, deltaY: step)
            guard abs(newScale - scale) > 0.0001, let panel = window as? RecordingPanel else { return }
            let factor = newScale / scale
            let newSize = CGSize(width: max(1, (naturalSize.width * newScale).rounded()),
                                 height: max(1, (naturalSize.height * newScale).rounded()))
            let newOrigin = CGPoint(x: (panel.frame.minX - pointer.x * (factor - 1)).rounded(),
                                    y: (panel.frame.minY - pointer.y * (factor - 1)).rounded())
            scale = newScale
            panel.setFrame(CGRect(origin: newOrigin, size: newSize), display: true)
            panel.contentView?.layoutSubtreeIfNeeded()
            panel.invalidateShadow()
            updateZoomChip()
        } else if let window {
            opacity = Self.adjustOpacity(opacity, deltaY: step)
            window.alphaValue = opacity
            showReadout("Opacity \(Int((opacity * 100).rounded()))%", at: pointer)
        }
    }

    func handlePinKey(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if event.keyCode == 48, mods.isEmpty || mods == .shift {
            let offered = visibleChipKeys
            guard !offered.isEmpty else { return false }
            let dir = mods == .shift ? -1 : 1
            if let current = focusedChipKey, let idx = offered.firstIndex(of: current) {
                focusedChipKey = offered[(idx + dir + offered.count) % offered.count]
            } else {
                focusedChipKey = dir > 0 ? offered.first : offered.last
            }
            updateFocusRing()
            updateHoverAppearance()
            return true
        }
        if (event.keyCode == 36 || event.keyCode == 76 || event.keyCode == 49), mods.isEmpty,
           let key = focusedChipKey, let button = toolbarButtons[key], !button.isHidden, button.isEnabled {
            button.performClick(nil)
            return true
        }
        let distance: CGFloat = mods.contains(.shift) ? 10 : 1
        let origin = window?.frame.origin ?? .zero
        if mods.intersection([.command, .control]).isEmpty {
            switch event.keyCode {
            case 53: close?(); return true
            case 123 where !locked: window?.setFrameOrigin(CGPoint(x: origin.x - distance, y: origin.y)); return true
            case 124 where !locked: window?.setFrameOrigin(CGPoint(x: origin.x + distance, y: origin.y)); return true
            case 125 where !locked: window?.setFrameOrigin(CGPoint(x: origin.x, y: origin.y - distance)); return true
            case 126 where !locked: window?.setFrameOrigin(CGPoint(x: origin.x, y: origin.y + distance)); return true
            default: return false
            }
        } else {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "l": lock?(); return true
            case "c": copy?(); return true
            case "s": save?(); return true
            case "0": resetToNatural(); return true
            default: return false
            }
        }
    }

    override func keyDown(with event: NSEvent) {
        if !handlePinKey(event) { super.keyDown(with: event) }
    }
}

private final class PinThumbnail: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
