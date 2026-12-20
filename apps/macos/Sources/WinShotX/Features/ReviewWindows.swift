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
func windowMaterial(content: NSView) -> NSVisualEffectView {
    let background = NSVisualEffectView()
    background.material = .windowBackground
    background.blendingMode = .behindWindow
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
final class QuickAccess: NSObject, NSFilePromiseProviderDelegate {
    private(set) var panel: NSPanel?
    private var dismissTask: Task<Void, Never>?

    func show(_ image: CGImage, preferences: QuickAccessPreferences = .standard, present: Bool = true, copy: @escaping () -> Void, save: @escaping () -> Void, edit: @escaping () -> Void,
              pin: @escaping () -> Void, text: @escaping () -> Void) {
        dismiss()
        let imageView = PromiseThumbnail(image: image, delegate: self)
        let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 364, height: 227),
                            styleMask: [.titled, .closable, .nonactivatingPanel, .utilityWindow],
                            backing: .buffered, defer: false)
        panel.title = "Quick Access"
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        let ocr = ActionButton("OCR", symbol: "text.viewfinder", run: text)
        ocr.setAccessibilityLabel("Recognize text")
        let buttons = NSStackView(views: [ActionButton("Copy", symbol: "document.on.document", run: copy),
                                          ActionButton("Save", symbol: "arrow.down.to.line", run: save),
                                          ActionButton("Edit", symbol: "pencil", run: edit),
                                          ActionButton("Pin", symbol: "pin", run: pin), ocr])
        buttons.spacing = 6
        let stack = NSStackView(views: [imageView, buttons])
        stack.orientation = .vertical
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        panel.contentView = windowMaterial(content: stack)
        imageView.wantsLayer = true
        imageView.layer?.cornerRadius = 7
        imageView.layer?.masksToBounds = true
        imageView.setAccessibilityLabel("Capture preview. Drag to save a PNG.")
        imageView.widthAnchor.constraint(equalToConstant: 340).isActive = true
        imageView.heightAnchor.constraint(equalToConstant: 169).isActive = true
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main {
            let rect = screen.visibleFrame
            panel.setFrameOrigin(CGPoint(x: preferences.onLeft ? rect.minX + 14 : rect.maxX - panel.frame.width - 14, y: rect.minY + 16))
        }
        self.panel = panel
        if present { panel.orderFrontRegardless() }
        guard preferences.timeout > 0, present else { return }
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(preferences.timeout))
            if !Task.isCancelled { self?.dismiss() }
        }
    }

    func dismiss() {
        dismissTask?.cancel()
        dismissTask = nil
        panel?.close()
        panel = nil
    }

    nonisolated func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        "WinShot Capture.png"
    }

    nonisolated func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL,
                                         completionHandler: @escaping (Error?) -> Void) {
        do {
            guard let payload = provider.userInfo as? PromiseImage else { throw WinShotError.message("The capture is unavailable.") }
            try Images.png(payload.image).write(to: url, options: .atomic)
            completionHandler(nil)
        } catch { completionHandler(error) }
    }
}

private final class PromiseImage {
    let image: CGImage
    init(_ image: CGImage) { self.image = image }
}

private final class PromiseThumbnail: NSImageView, NSDraggingSource {
    private let payload: PromiseImage
    private weak var promiseDelegate: NSFilePromiseProviderDelegate?

    init(image: CGImage, delegate: NSFilePromiseProviderDelegate) {
        payload = PromiseImage(image)
        promiseDelegate = delegate
        super.init(frame: .zero)
        self.image = Images.appKit(image)
        imageScaling = .scaleProportionallyUpOrDown
    }

    required init?(coder: NSCoder) { nil }

    override func mouseDragged(with event: NSEvent) {
        guard let promiseDelegate else { return }
        let promise = NSFilePromiseProvider(fileType: UTType.png.identifier, delegate: promiseDelegate)
        promise.userInfo = payload
        let item = NSDraggingItem(pasteboardWriter: promise)
        item.setDraggingFrame(bounds, contents: image)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
}

@MainActor
final class Pins {
    private var panels: [NSPanel] = []

    func add(_ image: CGImage) {
        panels.removeAll { !$0.isVisible && !$0.ignoresMouseEvents }
        let scale = min(1, 580 / CGFloat(image.width), 440 / CGFloat(image.height))
        let size = CGSize(width: max(80, CGFloat(image.width) * scale), height: max(60, CGFloat(image.height) * scale))
        let panel = NSPanel(contentRect: CGRect(origin: .zero, size: size), styleMask: [.closable, .resizable, .titled, .utilityWindow],
                            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.title = "Pinned Capture"
        panel.minSize = CGSize(width: 80, height: 60)
        let imageView = PinImageView(image: Images.appKit(image))
        imageView.zoom = { [weak panel] in Self.resize(panel, scale: $0) }
        imageView.imageScaling = .scaleProportionallyUpOrDown
        let opacity = NSSlider(value: 1, minValue: 0.15, maxValue: 1, target: nil, action: nil)
        let controls = NSStackView(views: [
            ActionButton("−") { [weak panel] in Self.resize(panel, scale: 0.85) },
            ActionButton("+") { [weak panel] in Self.resize(panel, scale: 1.18) },
            ActionButton("Lock") { [weak panel] in if let panel { panel.isMovable.toggle() } },
            ActionButton("Click-through") { [weak panel] in panel?.ignoresMouseEvents = true }, opacity
        ])
        let relay = PinOpacity(panel)
        opacity.target = relay
        opacity.action = #selector(PinOpacity.update(_:))
        let stack = PinStack(views: [imageView, controls])
        stack.relay = relay
        stack.orientation = .vertical
        panel.contentView = stack
        imageView.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        panel.center()
        panel.orderFrontRegardless()
        panels.append(panel)
    }

    func unlock() {
        for panel in panels { panel.ignoresMouseEvents = false; panel.isMovable = true }
    }
    func closeAll() {
        for panel in panels { panel.close() }
        panels.removeAll()
    }

    fileprivate static func resize(_ panel: NSPanel?, scale: CGFloat) {
        guard let panel else { return }
        let size = panel.contentRect(forFrameRect: panel.frame).size
        panel.setContentSize(CGSize(width: min(2500, max(80, size.width * scale)), height: min(1800, max(60, size.height * scale))))
    }
}

private final class PinImageView: NSImageView {
    var zoom: ((CGFloat) -> Void)?
    override func scrollWheel(with event: NSEvent) {
        zoom?(exp(min(12, max(-12, event.scrollingDeltaY)) * 0.035))
    }
}

private final class PinStack: NSStackView { var relay: PinOpacity? }
private final class PinOpacity: NSObject {
    private weak var panel: NSPanel?
    init(_ panel: NSPanel) { self.panel = panel }
    @objc func update(_ sender: NSSlider) { panel?.alphaValue = sender.doubleValue }
}

@MainActor
final class HistoryWindow: NSWindowController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private let store: LocalStore
    private let open: (URL) -> Void
    private var items: [HistoryItem] = []
    private let table = NSTableView()
    private let search = NSSearchField()
    private let status = NSTextField(labelWithString: "")
    private let thumbnails = NSCache<NSURL, NSImage>()

    init(store: LocalStore, open: @escaping (URL) -> Void) {
        self.store = store
        self.open = open
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 570, height: 430),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        thumbnails.countLimit = 120
        window.title = "WinShot X — History"
        window.minSize = CGSize(width: 480, height: 280)
        window.isReleasedWhenClosed = false
        search.placeholderString = "Search by date or file type"
        search.delegate = self
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("capture"))
        column.title = "Local Captures"
        table.addTableColumn(column)
        table.headerView = nil
        table.dataSource = self
        table.delegate = self
        table.rowHeight = 49
        table.target = self
        table.doubleAction = #selector(openSelected)
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        let buttons = NSStackView(views: [
            ActionButton("Open", symbol: "arrow.up.forward.app") { [weak self] in self?.openSelected() },
            ActionButton("Copy", symbol: "document.on.document") { [weak self] in self?.copySelected() },
            ActionButton("Show in Finder", symbol: "folder") { [weak self] in
                guard let self, let item = self.selection else { return }
                NSWorkspace.shared.activateFileViewerSelecting([self.store.url(for: item)])
            },
            ActionButton("Delete…", symbol: "trash") { [weak self] in self?.deleteSelected() }, status
        ])
        status.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [search, scroll, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        window.contentView = windowMaterial(content: stack)
        for view in [search, scroll] {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28).isActive = true
        }
        window.center()
        reload()
    }

    required init?(coder: NSCoder) { nil }

    private var selection: HistoryItem? { items.indices.contains(table.selectedRow) ? items[table.selectedRow] : nil }

    static func label(_ item: HistoryItem) -> String {
        "\(item.ext.uppercased()) · \(item.date.formatted(date: .abbreviated, time: .standard))"
    }

    private func reload() {
        let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        items = store.load("history.json", fallback: [HistoryItem]()).filter {
            query.isEmpty || Self.label($0).localizedStandardContains(query)
        }
        table.reloadData()
        status.stringValue = items.isEmpty ? "No captures found" : ""
    }

    func controlTextDidChange(_ obj: Notification) { reload() }
    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let item = items[row]
        let url = store.url(for: item)
        let view = NSImageView()
        view.imageScaling = .scaleProportionallyUpOrDown
        view.widthAnchor.constraint(equalToConstant: 64).isActive = true
        view.heightAnchor.constraint(equalToConstant: 42).isActive = true
        view.image = NSImage(systemSymbolName: item.ext == "mp4" ? "film" : "photo", accessibilityDescription: nil)
        if let cached = thumbnails.object(forKey: url as NSURL) { view.image = cached }
        else if item.ext == "mp4" {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 128, height: 84)
            Task { [weak view, weak self] in
                if let frame = try? await generator.image(at: .zero).image {
                    let image = Images.appKit(frame)
                    self?.thumbnails.setObject(image, forKey: url as NSURL)
                    view?.image = image
                }
            }
        } else if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 128
                  ] as CFDictionary) {
            let image = Images.appKit(thumb)
            thumbnails.setObject(image, forKey: url as NSURL)
            view.image = image
        }
        let stack = NSStackView(views: [view, NSTextField(labelWithString: Self.label(item))])
        stack.alignment = .centerY
        return stack
    }

    @objc private func openSelected() {
        if let selection { open(store.url(for: selection)) }
    }

    private func copySelected() {
        guard let selection else { return }
        let url = store.url(for: selection)
        do {
            if selection.ext == "mp4" {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.writeObjects([url as NSURL])
            } else {
                guard let image = Images.decode(try Data(contentsOf: url)) else {
                    throw WinShotError.message("Could not read this capture.")
                }
                try Images.copy(image)
            }
            status.stringValue = "Copied"
        } catch { NSApp.presentError(error) }
    }

    private func deleteSelected() {
        guard let selection, let window else { return }
        let alert = NSAlert()
        alert.messageText = "Delete this capture?"
        alert.informativeText = Self.label(selection)
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] result in
            guard let self, result == .alertFirstButtonReturn else { return }
            do { try self.store.delete(selection); self.reload() }
            catch { NSApp.presentError(error) }
        }
    }
}
