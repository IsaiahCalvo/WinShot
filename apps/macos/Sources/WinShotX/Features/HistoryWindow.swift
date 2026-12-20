import AppKit
import AVFoundation
import ImageIO

@MainActor
final class HistoryWindow: NSWindowController, NSCollectionViewDataSource, NSCollectionViewDelegate, NSSearchFieldDelegate {
    private let store: LocalStore
    private let open: (URL) -> Void
    private let pin: (CGImage) -> Void
    private var items: [HistoryItem] = []
    private let grid = HistoryGrid()
    private let search = NSSearchField()
    private let status = ShippedChrome.label("", size: 11, color: ShippedChrome.muted)
    private let thumbnails = NSCache<NSURL, NSImage>()
    private var filter = 0
    private var filters: [ChromeButton] = []
    private var ascending = false
    private var sortedByType = false
    private var limit = 60
    private var selectMode = false
    private var selectionActions: NSStackView?
    private var more: ChromeButton?

    init(store: LocalStore, pin: @escaping (CGImage) -> Void = { _ in }, open: @escaping (URL) -> Void) {
        self.store = store
        self.open = open
        self.pin = pin
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1200, height: 760),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        setup(window)
    }

    private func setup(_ window: NSWindow) {
        thumbnails.countLimit = 120
        window.title = "WinShot X — History"
        window.contentMinSize = CGSize(width: 720, height: 480)
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.backgroundColor = ShippedChrome.canvas
        window.appearance = NSAppearance(named: .darkAqua)
        search.placeholderString = "Search"
        search.delegate = self
        search.widthAnchor.constraint(equalToConstant: 236).isActive = true

        let layout = NSCollectionViewFlowLayout()
        layout.itemSize = CGSize(width: 260, height: 205)
        layout.minimumInteritemSpacing = 12
        layout.minimumLineSpacing = 12
        layout.sectionInset = NSEdgeInsets(top: 12, left: 0, bottom: 12, right: 0)
        grid.collectionViewLayout = layout
        grid.backgroundColors = [ShippedChrome.canvas]
        grid.isSelectable = true
        grid.delegate = self
        grid.dataSource = self
        grid.register(HistoryCard.self, forItemWithIdentifier: HistoryCard.identifier)
        grid.activate = { [weak self] in self?.openSelection() }
        grid.copy = { [weak self] in self?.copySelection() }
        grid.preview = { [weak self] in self?.previewSelection() }
        grid.focusSearch = { [weak self] in
            guard let self else { return }
            self.window?.makeFirstResponder(self.search)
        }

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = grid

        let select = ChromeButton("Select", glyph: "SelectBox", width: 82) { [weak self] in self?.toggleSelectMode() }
        select.makePrimary()
        selectionButton = select
        let sort = NSPopUpButton()
        sort.addItems(withTitles: ["Date", "File type"])
        sort.target = self
        sort.action = #selector(sortBy(_:))
        sort.setAccessibilityLabel("Sort by")
        let direction = ChromeButton("Reverse sort", glyph: "SortDescending", glyphOnly: true) { [weak self] in
            guard let self else { return }
            ascending.toggle()
            directionButton?.glyph = ascending ? "SortAscending" : "SortDescending"
            reload()
        }
        directionButton = direction
        let refresh = ChromeButton("Refresh", glyph: "Refresh", width: 90) { [weak self] in self?.reload() }
        sort.controlSize = .small
        let sortLabel = ShippedChrome.label("Sort by:", size: 12, color: ShippedChrome.muted)
        let commands = NSStackView(views: [select, NSView(), sortLabel, sort, direction])
        commands.spacing = 8

        filters = [("All", 48.0), ("Screenshots", 92.0), ("Scrolling", 74.0), ("Videos", 60.0), ("GIFs", 50.0)]
            .enumerated().map { index, entry in
                ChromeButton(entry.0, width: entry.1, height: 26) { [weak self] in
                    guard let self else { return }
                    filter = index
                    limit = 60
                    for (offset, button) in filters.enumerated() { button.selected = index == offset }
                    reload()
                }
            }
        for button in filters {
            button.selectedFace = ShippedChrome.accent
            button.selectedEdge = .clear
        }
        filters.first?.selected = true
        let filterBar = NSStackView(views: [NSView()] + filters + [NSView(), search])
        filterBar.spacing = 8

        let selected = NSStackView(views: [
            ChromeButton("Select all", glyph: "SelectAll", width: 91) { [weak self] in
                guard let self else { return }
                grid.selectionIndexPaths = Set(items.indices.map { IndexPath(item: $0, section: 0) })
                updateStatus()
            },
            ChromeButton("Copy to", glyph: "CopyTo", width: 84) { [weak self] in self?.copySelection() },
            ChromeButton("Pin", glyph: "Pin", width: 58) { [weak self] in self?.pinSelection() },
            ChromeButton("Share", glyph: "Share", width: 70) { [weak self] in self?.shareSelection() },
            ChromeButton("Delete", glyph: "Trash", width: 74) { [weak self] in self?.deleteSelection() },
            NSView()
        ])
        selected.isHidden = true
        selectionActions = selected
        let load = ChromeButton("Load more", width: 96) { [weak self] in
            self?.limit += 60
            self?.reload()
        }
        more = load
        let footer = NSStackView(views: [status, NSView(), load, refresh])
        let stack = NSStackView(views: [filterBar, commands, selected, scroll, footer])
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 16, bottom: 10, right: 16)
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 8
        window.contentView = windowMaterial(content: stack)
        for view in [commands, filterBar, selected, scroll, footer] {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32).isActive = true
        }
        scroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 150).isActive = true
        window.center()
        reload()
    }

    private weak var selectionButton: ChromeButton?
    private weak var directionButton: ChromeButton?
    required init?(coder: NSCoder) { nil }

    private var selection: [HistoryItem] {
        grid.selectionIndexPaths.map(\.item).sorted().compactMap { items.indices.contains($0) ? items[$0] : nil }
    }

    static func label(_ item: HistoryItem) -> String {
        "\(item.ext.uppercased()) · \(item.date.formatted(date: .abbreviated, time: .shortened))"
    }

    private func reload() {
        let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let results = store.load("history.json", fallback: [HistoryItem]()).filter { item in
            let type = item.ext == "mp4" ? 3 : item.ext == "gif" ? 4 : item.kind == "scrolling" ? 2 : 1
            return (filter == 0 || filter == type) && (query.isEmpty || Self.label(item).localizedStandardContains(query))
        }.sorted { lhs, rhs in
            if sortedByType, lhs.ext != rhs.ext { return ascending ? lhs.ext < rhs.ext : lhs.ext > rhs.ext }
            return ascending ? lhs.date < rhs.date : lhs.date > rhs.date
        }
        items = Array(results.prefix(limit))
        grid.deselectAll(nil)
        grid.reloadData()
        more?.isHidden = items.count == results.count
        updateStatus()
    }

    private func updateStatus() {
        status.stringValue = selectMode ? "\(selection.count) selected" :
            items.isEmpty ? "No captures found" : "\(items.count) captures"
    }

    private func toggleSelectMode() {
        selectMode.toggle()
        grid.allowsMultipleSelection = selectMode
        grid.deselectAll(nil)
        selectionActions?.isHidden = !selectMode
        selectionButton?.title = selectMode ? "Done" : "Select"
        selectionButton?.selected = selectMode
        updateStatus()
    }

    @objc private func sortBy(_ sender: NSPopUpButton) {
        sortedByType = sender.indexOfSelectedItem == 1
        reload()
    }

    func controlTextDidChange(_ obj: Notification) { limit = 60; reload() }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard commandSelector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        search.stringValue = ""
        reload()
        window?.makeFirstResponder(grid)
        return true
    }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { items.count }
    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) { updateStatus() }
    func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) { updateStatus() }
    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt path: IndexPath) -> NSCollectionViewItem {
        let card = collectionView.makeItem(withIdentifier: HistoryCard.identifier, for: path) as! HistoryCard
        let item = items[path.item]
        let url = store.url(for: item)
        card.configure(id: item.id, label: Self.label(item), icon: item.ext == "mp4" ? "Video" : item.ext == "gif" ? "Gif" : "Photo")
        card.actions = [
            { [weak self] in self?.open(url) },
            { [weak self] in self?.copy([item]) },
            { NSWorkspace.shared.activateFileViewerSelecting([url]) },
            { [weak self] in self?.delete([item]) }
        ]
        if let image = thumbnails.object(forKey: url as NSURL) {
            card.thumbnail.image = image
        } else if item.ext == "mp4" {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 520, height: 328)
            Task { [weak card, weak self] in
                if let frame = try? await generator.image(at: .zero).image {
                    let image = Images.appKit(frame)
                    self?.thumbnails.setObject(image, forKey: url as NSURL)
                    if card?.captureID == item.id { card?.thumbnail.image = image }
                }
            }
        } else if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 520
                  ] as CFDictionary) {
            let image = Images.appKit(thumb)
            thumbnails.setObject(image, forKey: url as NSURL)
            card.thumbnail.image = image
        }
        return card
    }

    private func openSelection() {
        if let first = selection.first { open(store.url(for: first)) }
    }
    private func previewSelection() {
        guard let item = selection.first else { return }
        let url = store.url(for: item)
        guard let image = NSImage(contentsOf: url) else { open(url); return }
        let size = image.size
        let scale = min(1, 760 / max(1, size.width), 540 / max(1, size.height))
        let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: size.width * scale, height: size.height * scale),
                            styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: false)
        panel.title = Self.label(item)
        let preview = NSImageView(image: image)
        preview.imageScaling = .scaleProportionallyUpOrDown
        panel.contentView = preview
        panel.center()
        previewPanel = panel
        panel.makeKeyAndOrderFront(nil)
    }
    private var previewPanel: NSPanel?

    private func copySelection() { copy(selection) }
    private func copy(_ items: [HistoryItem]) {
        guard let first = items.first else { return }
        do {
            NSPasteboard.general.clearContents()
            if items.count == 1, first.ext != "mp4",
               let image = Images.decode(try Data(contentsOf: store.url(for: first))) {
                try Images.copy(image)
            } else {
                NSPasteboard.general.writeObjects(items.map { store.url(for: $0) as NSURL })
            }
            status.stringValue = "Copied"
        } catch { NSApp.presentError(error) }
    }
    private func pinSelection() {
        for item in selection {
            if let bytes = try? Data(contentsOf: store.url(for: item)), let image = Images.decode(bytes) { pin(image) }
        }
    }
    private func shareSelection() {
        guard !selection.isEmpty, let selectionActions else { return }
        NSSharingServicePicker(items: selection.map(store.url(for:))).show(relativeTo: selectionActions.bounds,
                                                                            of: selectionActions, preferredEdge: .minY)
    }
    private func deleteSelection() { delete(selection) }
    private func delete(_ items: [HistoryItem]) {
        guard !items.isEmpty, let window else { return }
        let alert = NSAlert()
        alert.messageText = items.count == 1 ? "Delete this capture?" : "Delete \(items.count) captures?"
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] result in
            guard let self, result == .alertFirstButtonReturn else { return }
            defer { self.reload() }
            do { for item in items { try self.store.delete(item) } }
            catch { NSApp.presentError(error) }
        }
    }
}

final class HistoryGrid: NSCollectionView {
    var activate: (() -> Void)?
    var copy: (() -> Void)?
    var preview: (() -> Void)?
    var focusSearch: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2, let path = indexPathForItem(at: convert(event.locationInWindow, from: nil)) {
            selectionIndexPaths = [path]
            activate?()
        } else {
            super.mouseDown(with: event)
        }
    }

    override func keyDown(with event: NSEvent) {
        switch (event.keyCode, event.modifierFlags.contains(.command)) {
        case (36, false): activate?()
        case (49, false): preview?()
        case (8, true): copy?()
        case (3, true): focusSearch?()
        default: super.keyDown(with: event)
        }
    }
}

private final class HistoryCard: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("Capture")
    let thumbnail = NSImageView()
    private let caption = ShippedChrome.label("", size: 12)
    private var overlay: NSView?
    private var hover = false
    private(set) var captureID: UUID?
    var actions: [() -> Void] = []

    override func loadView() {
        let root = ShippedChrome.surface(ShippedChrome.canvas, radius: 8, border: ShippedChrome.line)
        root.frame = CGRect(x: 0, y: 0, width: 260, height: 205)
        root.layer?.masksToBounds = true
        thumbnail.imageScaling = .scaleProportionallyUpOrDown
        thumbnail.frame = CGRect(x: 0, y: 41, width: 260, height: 164)
        root.addSubview(thumbnail)
        caption.frame = CGRect(x: 12, y: 11, width: 237, height: 18)
        root.addSubview(caption)
        let overlay = ShippedChrome.surface(ShippedChrome.chrome.withAlphaComponent(0.96))
        overlay.frame = CGRect(x: 0, y: 41, width: 260, height: 56)
        for (index, entry) in [("Open", "Pen"), ("Copy", "Copy"), ("Show in Finder", "Photo"), ("Delete", "Trash")].enumerated() {
            let button = ChromeButton(entry.0, glyph: entry.1, glyphOnly: true) { [weak self] in
                if let self, actions.indices.contains(index) { actions[index]() }
            }
            button.frame.origin = CGPoint(x: 52 + CGFloat(index) * 41, y: 13)
            overlay.addSubview(button)
        }
        overlay.isHidden = true
        root.addSubview(overlay)
        self.overlay = overlay
        root.addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect], owner: self))
        view = root
    }

    override var isSelected: Bool {
        didSet { view.layer?.borderColor = (isSelected ? ShippedChrome.accent : ShippedChrome.line).cgColor; updateOverlay() }
    }

    func configure(id: UUID, label: String, icon: String) {
        captureID = id
        caption.stringValue = label
        thumbnail.image = ShippedGlyph.image(icon, size: 28)
        hover = false
        updateOverlay()
    }
    private func updateOverlay() { overlay?.isHidden = !isSelected && !hover }
    override func mouseEntered(with event: NSEvent) { hover = true; updateOverlay() }
    override func mouseExited(with event: NSEvent) { hover = false; updateOverlay() }
}
