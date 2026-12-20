import AppKit
import UniformTypeIdentifiers

final class ActionButton: NSButton {
    private let run: () -> Void

    init(_ title: String, run: @escaping () -> Void) {
        self.run = run
        super.init(frame: .zero)
        self.title = title
        bezelStyle = .rounded
        target = self
        action = #selector(press)
    }

    required init?(coder: NSCoder) { nil }
    @objc private func press() { run() }
}

@MainActor
final class QuickAccess: NSObject, NSFilePromiseProviderDelegate {
    private var panel: NSPanel?
    private var image: CGImage?
    private var dismissTask: Task<Void, Never>?

    func show(_ image: CGImage, copy: @escaping () -> Void, save: @escaping () -> Void, edit: @escaping () -> Void,
              pin: @escaping () -> Void, text: @escaping () -> Void) {
        dismiss()
        self.image = image
        let imageView = PromiseThumbnail(image: image, delegate: self)
        let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 310, height: 188),
                            styleMask: [.titled, .closable, .nonactivatingPanel, .utilityWindow],
                            backing: .buffered, defer: false)
        panel.title = "Quick Access"
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        let buttons = NSStackView(views: [ActionButton("Copy", run: copy), ActionButton("Save", run: save),
                                          ActionButton("Edit", run: edit), ActionButton("Pin", run: pin),
                                          ActionButton("OCR", run: text)])
        let stack = NSStackView(views: [imageView, buttons])
        stack.orientation = .vertical
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        panel.contentView = stack
        imageView.widthAnchor.constraint(equalToConstant: 292).isActive = true
        imageView.heightAnchor.constraint(equalToConstant: 136).isActive = true
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main {
            let rect = screen.visibleFrame
            panel.setFrameOrigin(CGPoint(x: rect.maxX - 324, y: rect.minY + 16))
        }
        self.panel = panel
        panel.orderFrontRegardless()
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            if !Task.isCancelled { self?.dismiss() }
        }
    }

    func dismiss() {
        dismissTask?.cancel()
        dismissTask = nil
        panel?.close()
        panel = nil
        image = nil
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
        let imageView = NSImageView(image: Images.appKit(image))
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

    private static func resize(_ panel: NSPanel?, scale: CGFloat) {
        guard let panel else { return }
        let size = panel.contentRect(forFrameRect: panel.frame).size
        panel.setContentSize(CGSize(width: min(2500, max(80, size.width * scale)), height: min(1800, max(60, size.height * scale))))
    }
}

private final class PinStack: NSStackView { var relay: PinOpacity? }
private final class PinOpacity: NSObject {
    private weak var panel: NSPanel?
    init(_ panel: NSPanel) { self.panel = panel }
    @objc func update(_ sender: NSSlider) { panel?.alphaValue = sender.doubleValue }
}

@MainActor
final class HistoryWindow: NSWindowController, NSTableViewDataSource, NSTableViewDelegate {
    private let store: LocalStore
    private let open: (URL) -> Void
    private let items: [HistoryItem]
    private let table = NSTableView()

    init(store: LocalStore, open: @escaping (URL) -> Void) {
        self.store = store
        self.open = open
        items = store.load("history.json", fallback: [])
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 550, height: 430),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "WinShot X — History"
        window.isReleasedWhenClosed = false
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("capture"))
        column.title = "Local Captures"
        table.addTableColumn(column)
        table.dataSource = self
        table.delegate = self
        table.rowHeight = 29
        table.target = self
        table.doubleAction = #selector(openSelected)
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        let buttons = NSStackView(views: [
            ActionButton("Open") { [weak self] in self?.openSelected() },
            ActionButton("Show in Finder") { [weak self] in
                guard let self, self.items.indices.contains(self.table.selectedRow) else { return }
                NSWorkspace.shared.activateFileViewerSelecting([self.store.url(for: self.items[self.table.selectedRow])])
            }
        ])
        let stack = NSStackView(views: [scroll, buttons])
        stack.orientation = .vertical
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        window.contentView = stack
        scroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -20).isActive = true
        window.center()
    }

    required init?(coder: NSCoder) { nil }

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let item = items[row]
        return NSTextField(labelWithString: "\(item.ext.uppercased())   \(item.date.formatted(date: .abbreviated, time: .standard))")
    }

    @objc private func openSelected() {
        guard items.indices.contains(table.selectedRow) else { return }
        open(store.url(for: items[table.selectedRow]))
    }
}
