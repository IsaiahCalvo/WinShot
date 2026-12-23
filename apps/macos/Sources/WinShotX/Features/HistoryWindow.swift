import AppKit
import AVFoundation
import ImageIO

@MainActor
final class HistoryWindow: NSWindowController, NSCollectionViewDataSource, NSCollectionViewDelegate, NSSearchFieldDelegate, NSWindowDelegate {
    private let store: LocalStore
    private let exportFolder: URL?
    private let open: (URL) -> Void
    private let pin: (CGImage) -> Void
    private let files: CaptureFileActions.OpenActions
    private let printCapture: (CGImage) -> Void
    private let shareFiles: ([URL], NSView) -> Void
    var historyChanged: (() -> Void)?
    private var items: [HistoryItem] = []
    private let grid = HistoryGrid()
    private let search = NSSearchField()
    private let status = ShippedChrome.label("", size: 11, color: ShippedChrome.muted)
    private let thumbnails = NSCache<NSURL, NSImage>()
    private var filter = 0
    private var filters: [ChromeButton] = []
    private var ascending = false
    private var sortField = 0
    private var limit = 60
    private var selectMode = false
    private var matchedCount = 0
    private var bulkButtons: [ChromeButton] = []
    private var selectionActions: NSStackView?
    private var more: ChromeButton?
    private var list = false
    private var layoutWidth: CGFloat = 0
    private let clipboard: NSPasteboard

    init(store: LocalStore, exportFolder: URL? = nil, clipboard: NSPasteboard = .general,
         files: CaptureFileActions.OpenActions? = nil, printCapture: ((CGImage) -> Void)? = nil,
         shareFiles: (([URL], NSView) -> Void)? = nil,
         pin: @escaping (CGImage) -> Void = { _ in }, open: @escaping (URL) -> Void) {
        self.store = store
        self.exportFolder = exportFolder
        self.clipboard = clipboard
        self.files = files ?? CaptureFileActions.OpenActions()
        self.printCapture = printCapture ?? CaptureFileActions.printImage
        self.shareFiles = shareFiles ?? { urls, view in
            NSSharingServicePicker(items: urls).show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
        }
        list = store.load("history-list.json", fallback: false)
        self.open = open
        self.pin = pin
        let window = MotionWindow(contentRect: CGRect(x: 0, y: 0, width: 1200, height: 760),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.delegate = self
        setup(window)
        NotificationCenter.default.addObserver(self, selector: #selector(storeChanged(_:)),
                                               name: LocalStore.historyChanged, object: nil)
    }

    /// Captures added, renamed or deleted while History is open show without losing the selection.
    @objc private func storeChanged(_ notification: Notification) {
        guard notification.object as? String == store.historyPath else { return }
        let selected = Set(selection.map(\.id))
        reload()
        grid.selectionIndexPaths = Set(items.indices.filter { selected.contains(items[$0].id) }
            .map { IndexPath(item: $0, section: 0) })
        updateStatus()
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
        grid.resized = { [weak self] width in
            guard let self, layoutWidth != width else { return }
            layoutWidth = width
            updateLayout()
        }
        grid.backgroundColors = [ShippedChrome.canvas]
        grid.isSelectable = true
        grid.delegate = self
        grid.dataSource = self
        grid.register(HistoryCard.self, forItemWithIdentifier: HistoryCard.identifier)
        grid.activate = { [weak self] in self?.openSelection() }
        grid.copy = { [weak self] in self?.copySelection() }
        grid.preview = { [weak self] in self?.togglePreview() }
        grid.remove = { [weak self] in
            guard let self, !selection.isEmpty else { return false }
            deleteSelection()
            return true
        }
        grid.selectEverything = { [weak self] in
            guard let self, !items.isEmpty else { return }
            if !selectMode { toggleSelectMode() }
            selectAllCaptures()
        }
        grid.draggedFiles = { [weak self] in self?.selection.compactMap { self?.store.url(for: $0) } ?? [] }
        grid.setDraggingSourceOperationMask(.copy, forLocal: false)
        grid.focusSearch = { [weak self] in
            guard let self else { return }
            self.window?.makeFirstResponder(self.search)
        }

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = grid

        let select = ChromeButton("Select", width: 72) { [weak self] in self?.toggleSelectMode() }
        select.makePrimary()
        selectionButton = select
        let sort = ChromePopup()
        sort.addItems(withTitles: ["Date", "Name", "Size"])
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
        let style = ChromePopup()
        style.addItems(withTitles: ["Grid", "List"])
        style.selectItem(at: list ? 1 : 0)
        style.setAccessibilityLabel("History layout")
        style.target = self
        style.action = #selector(changeLayout(_:))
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
            button.radius = 13
            button.selectedFace = ShippedChrome.accent
            button.selectedEdge = .clear
        }
        filters.first?.selected = true
        let leftMargin = NSView()
        let rightMargin = NSView()
        let filterBar = NSStackView(views: [leftMargin] + filters + [rightMargin, search])
        filterBar.spacing = 8
        leftMargin.widthAnchor.constraint(equalTo: rightMargin.widthAnchor).isActive = true

        bulkButtons = [
            ChromeButton("Select all", glyph: "SelectAll", width: 91) { [weak self] in
                self?.selectAllCaptures()
            },
            ChromeButton("Copy", glyph: "Copy", width: 67) { [weak self] in self?.copyFiles(self?.selection ?? []) },
            ChromeButton("Export", glyph: "Download", width: 77) { [weak self] in self?.exportSelection() },
            ChromeButton("Pin", glyph: "Pin", width: 58) { [weak self] in self?.pinSelection() },
            ChromeButton("Share", glyph: "Share", width: 70) { [weak self] in self?.shareSelection() },
            ChromeButton("Delete", glyph: "Trash", width: 74) { [weak self] in self?.deleteSelection() }
        ]
        let selected = NSStackView(views: bulkButtons + [NSView()])
        selected.isHidden = true
        selectionActions = selected
        let load = ChromeButton("Load more", width: 96) { [weak self] in
            self?.limit += 60
            self?.reload()
        }
        more = load
        let footer = NSStackView(views: [status, NSView(), load, style, refresh])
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
        window.initialFirstResponder = grid
        let saved = store.load("history-window.json", fallback: CGRect.null)
        if saved.isNull { window.center() }
        if let visible = NSScreen.screens.first(where: { $0.visibleFrame.intersects(saved) })?.visibleFrame
            ?? NSScreen.main?.visibleFrame, !saved.isNull {
            window.setFrame(Self.fit(saved, in: visible), display: false)
        }
        reload()
    }

    static func fit(_ frame: CGRect, in screen: CGRect) -> CGRect {
        let width = min(screen.width, max(720, frame.width))
        let height = min(screen.height, max(480, frame.height))
        return CGRect(x: min(screen.maxX - width, max(screen.minX, frame.minX)),
                      y: min(screen.maxY - height, max(screen.minY, frame.minY)), width: width, height: height)
    }

    private weak var selectionButton: ChromeButton?
    private weak var directionButton: ChromeButton?
    required init?(coder: NSCoder) { nil }

    private var selection: [HistoryItem] {
        grid.selectionIndexPaths.map(\.item).sorted().compactMap { items.indices.contains($0) ? items[$0] : nil }
    }

    static func label(_ item: HistoryItem) -> String {
        item.filename ?? "\(item.ext.uppercased()) · \(item.date.formatted(date: .abbreviated, time: .shortened))"
    }

    static func relativeTime(_ date: Date, now: Date = .now) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        func ago(_ count: Int, _ unit: String) -> String {
            "\(count) \(unit)\(count == 1 ? "" : "s") ago"
        }
        if seconds < 45 { return "Just now" }
        if seconds < 3600 { return ago(max(1, Int((seconds / 60).rounded())), "minute") }
        if seconds < 86400 { return ago(Int(seconds / 3600), "hour") }
        let calendar = Calendar.current
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) { return "Yesterday" }
        if seconds < 7 * 86400 { return ago(Int(seconds / 86400), "day") }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }

    static func metadata(bytes: Int?, ext: String) -> String {
        let type = ext.uppercased()
        guard let bytes, bytes > 0 else { return type }
        if bytes < 1024 { return "\(bytes) B · \(type)" }
        let unit = bytes < 1024 * 1024 ? "KB" : "MB"
        let size = Double(bytes) / (unit == "KB" ? 1024 : 1024 * 1024)
        return "\(size.formatted(.number.precision(.fractionLength(0...1)))) \(unit) · \(type)"
    }

    private func updateLayout() {
        guard let layout = grid.collectionViewLayout as? NSCollectionViewFlowLayout else { return }
        layout.itemSize = list ? CGSize(width: max(1, layoutWidth - 4), height: 60) : CGSize(width: 260, height: 205)
    }

    @objc private func changeLayout(_ sender: NSPopUpButton) {
        let selected = grid.selectionIndexPaths
        list = sender.indexOfSelectedItem == 1
        try? store.write(list, as: "history-list.json")
        updateLayout()
        grid.reloadData()
        grid.selectionIndexPaths = selected
        updateStatus()
        window?.makeFirstResponder(grid)
    }

    @inline(never) private func reload() {
        let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let results = store.load("history.json", fallback: [HistoryItem]()).filter { item in
            let type = item.ext == "mp4" ? 3 : item.ext == "gif" ? 4 : item.kind == "scrolling" ? 2 : 1
            return (filter == 0 || filter == type) && (query.isEmpty || (Self.label(item).localizedStandardContains(query) || store.url(for: item).lastPathComponent.localizedStandardContains(query)))
        }
        let ordered = sorted(results)
        matchedCount = ordered.count
        items = Array(ordered.prefix(limit))
        grid.deselectAll(nil)
        grid.reloadData()
        more?.isHidden = items.count == ordered.count
        updateStatus()
    }

    /// Date, name or size, ties broken by file path, matching the Windows History comparer.
    private func sorted(_ results: [HistoryItem]) -> [HistoryItem] {
        let keyed = results.map { item -> (item: HistoryItem, path: String, size: Int) in
            let url = store.url(for: item)
            let size = sortField == 2 ? (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 : 0
            return (item, url.path, size)
        }
        return keyed.sorted { lhs, rhs in
            var order: ComparisonResult = .orderedSame
            if sortField == 1 {
                order = URL(fileURLWithPath: lhs.path).lastPathComponent
                    .localizedCaseInsensitiveCompare(URL(fileURLWithPath: rhs.path).lastPathComponent)
            } else if sortField == 2 {
                if lhs.size != rhs.size { order = lhs.size < rhs.size ? .orderedAscending : .orderedDescending }
            } else if lhs.item.date != rhs.item.date {
                order = lhs.item.date < rhs.item.date ? .orderedAscending : .orderedDescending
            }
            if order == .orderedSame { order = lhs.path.caseInsensitiveCompare(rhs.path) }
            return ascending ? order == .orderedAscending : order == .orderedDescending
        }.map(\.item)
    }

    @inline(never) private func updateStatus() {
        let count = selection.count
        let total = "\(matchedCount) items"
        if selectMode { status.stringValue = "\(count) selected · \(total)" }
        else if matchedCount == 0 {
            status.stringValue = search.stringValue.isEmpty && filter == 0 ? "No captures yet" : "No matching captures"
        } else { status.stringValue = total }
        for (index, button) in bulkButtons.enumerated() { button.isEnabled = index == 0 ? !items.isEmpty : count > 0 }
    }

    func selectAllCaptures() {
        guard selectMode else { return }
        grid.selectionIndexPaths = Set(items.indices.map { IndexPath(item: $0, section: 0) })
        updateStatus()
    }

    func toggleSelectMode() {
        selectMode.toggle()
        grid.allowsMultipleSelection = selectMode
        grid.toggleOnClick = selectMode
        grid.deselectAll(nil)
        selectionActions?.isHidden = !selectMode
        selectionButton?.title = selectMode ? "Done" : "Select"
        selectionButton?.setAccessibilityLabel(selectMode ? "Done selecting" : "Select captures")
        grid.reloadData()
        updateStatus()
    }

    @objc private func sortBy(_ sender: NSPopUpButton) {
        sortField = sender.indexOfSelectedItem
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
    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        updateStatus()
        if previewPanel?.isVisible == true { previewSelection(activate: false) }
    }
    func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) { updateStatus() }
    func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath) -> NSPasteboardWriting? {
        guard items.indices.contains(indexPath.item) else { return nil }
        let url = store.url(for: items[indexPath.item])
        return FileManager.default.fileExists(atPath: url.path) ? url as NSURL : nil
    }
    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt path: IndexPath) -> NSCollectionViewItem {
        let card = collectionView.makeItem(withIdentifier: HistoryCard.identifier, for: path) as! HistoryCard
        let item = items[path.item]
        let url = store.url(for: item)
        let still = Self.isStill(item.ext)
        let icon = item.ext == "mp4" ? "Video" : item.ext == "gif" ? "Gif" : "Photo"
        let bytes = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        card.configure(id: item.id, bulk: selectMode, list: list, label: Self.relativeTime(item.date),
                       details: Self.metadata(bytes: bytes, ext: item.ext), icon: icon)
        card.actions = [
            { [weak self] in self?.open(url) },
            { [weak self] in self?.copy([item]) },
            { [weak self, files] in
                do { files.reveal(try CaptureFileActions.requireFile(url)) }
                catch { self?.files.report(error) }
            },
            { [weak self] in self?.delete([item]) }
        ]
        let menu = NSMenu()
        menu.addItem(PropertyMenuItem(title: "Restore preview") { [weak self] in self?.preview(item) })
        menu.addItem(PropertyMenuItem(title: "Copy capture") { [weak self] in self?.copy([item]) })
        menu.addItem(PropertyMenuItem(title: "Edit in WinShot") { [weak self] in self?.open(url) })
        if still {
            menu.addItem(PropertyMenuItem(title: "Pin to the screen") { [weak self] in self?.pinItem(item) })
            menu.addItem(PropertyMenuItem(title: "Rotate left") { [weak self] in self?.rotate(item, by: -.pi / 2) })
            menu.addItem(PropertyMenuItem(title: "Rotate right") { [weak self] in self?.rotate(item, by: .pi / 2) })
            menu.addItem(PropertyMenuItem(title: "Print…") { [weak self] in
                guard let self else { return }
                do { printCapture(try stillImage(item)) }
                catch { files.report(error) }
            })
        }
        menu.addItem(PropertyMenuItem(title: "Rename…") { [weak self] in self?.askToRename(item) })
        menu.addItem(PropertyMenuItem(title: "Share…") { [weak self, weak card] in
            guard let self, let view = card?.view else { return }
            withAvailableFiles([url]) { self.shareFiles($0, view) }
        })
        CaptureFileActions.addOpenActions(for: url, to: menu, using: files)
        menu.addItem(.separator())
        menu.addItem(PropertyMenuItem(title: "Delete") { [weak self] in
            guard let self else { return }
            // A right-click inside a multi-selection deletes the whole selection.
            delete(selection.count > 1 && selection.contains { $0.id == item.id } ? selection : [item])
        })
        card.view.menu = menu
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
    private func rotate(_ item: HistoryItem, by angle: CGFloat) {
        let url = store.url(for: item)
        change(item) {
            let output = try CaptureFileActions.transformed(try stillImage(item), by: .rotation(angle))
            let format: ImageExportFormat = item.ext == "webp" ? .webp : ["jpg", "jpeg"].contains(item.ext) ? .jpg : .png
            try format.encode(output).write(to: url, options: .atomic)
        }
    }

    static func isStill(_ ext: String) -> Bool { ["png", "webp", "jpg", "jpeg"].contains(ext) }

    private func togglePreview() {
        if let previewPanel, previewPanel.isVisible { previewPanel.close() }
        else { previewSelection() }
    }

    /// Left and Right move the open preview to the neighbouring picture, passing over videos.
    func stepPreview(_ offset: Int) {
        guard previewPanel != nil, var index = items.firstIndex(where: { $0.id == previewID }) else { return }
        repeat { index += offset } while items.indices.contains(index) && items[index].ext == "mp4"
        guard items.indices.contains(index) else { return }
        grid.selectionIndexPaths = [IndexPath(item: index, section: 0)]
        grid.scrollToItems(at: [IndexPath(item: index, section: 0)], scrollPosition: .nearestHorizontalEdge)
        updateStatus()
        preview(items[index], activate: false)
    }

    private func previewSelection(activate: Bool = true) {
        guard let item = selection.first else { return }
        preview(item, activate: activate)
    }

    private func preview(_ item: HistoryItem, activate: Bool = true) {
        let url = store.url(for: item)
        guard let image = NSImage(contentsOf: url) else {
            if activate { open(url) } else { previewPanel?.close() }
            return
        }
        let size = image.size
        let scale = min(1, 760 / max(1, size.width), 540 / max(1, size.height))
        let rect = CGRect(x: 0, y: 0, width: size.width * scale, height: size.height * scale)
        let panel = previewPanel ?? {
            let panel = HistoryPreviewPanel(contentRect: rect, styleMask: [.titled, .closable, .utilityWindow],
                                            backing: .buffered, defer: false)
            panel.step = { [weak self] in self?.stepPreview($0) }
            return panel
        }()
        previewID = item.id
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.setContentSize(rect.size)
        panel.title = Self.label(item)
        let preview = NSImageView(image: image)
        preview.imageScaling = .scaleProportionallyUpOrDown
        panel.contentView = preview
        panel.center()
        previewPanel = panel
        if activate { panel.makeKeyAndOrderFront(nil) }
    }
    private var previewPanel: NSPanel?
    private var previewID: UUID?

    func windowWillClose(_ notification: Notification) {
        if let previewPanel, notification.object as? NSWindow === previewPanel {
            (previewPanel.contentView as? NSImageView)?.image = nil
            previewPanel.contentView?.layer?.contents = nil
            previewPanel.contentView = nil
            self.previewPanel = nil
            IdleMemory.schedule()
        } else {
            if let window { try? store.write(window.frame, as: "history-window.json") }
            previewPanel?.close()
            thumbnails.removeAllObjects()
        }
    }

    private func copySelection() {
        if selectMode { copyFiles(selection) } else { copy(selection) }
    }
    private func copyFiles(_ items: [HistoryItem]) {
        guard !items.isEmpty else { return }
        clipboard.clearContents()
        if clipboard.writeObjects(items.map { store.url(for: $0) as NSURL }) {
            status.stringValue = "Copied \(items.count) captures"
        }
    }
    private func exportSelection() {
        let items = selection
        guard !items.isEmpty, let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = exportFolder
        panel.prompt = "Export"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let folder = panel.url else { return }
            do {
                try store.export(items, to: folder)
                status.stringValue = "Exported \(items.count) captures"
            } catch { Toast.report(error) }
        }
    }
    private func copy(_ items: [HistoryItem]) {
        guard let first = items.first else { return }
        do {
            if items.count == 1, first.ext != "mp4" && first.ext != "gif",
               let image = Images.decode(try Data(contentsOf: store.url(for: first))) {
                Images.copyPNG(try Images.png(image), to: clipboard)
            } else {
                copyFiles(items)
            }
            status.stringValue = "Copied"
        } catch { Toast.report(error) }
    }
    private func pinSelection() {
        for item in selection where Self.isStill(item.ext) { pinItem(item) }
    }

    private func stillImage(_ item: HistoryItem) throws -> CGImage {
        guard let image = Images.decode(try Data(contentsOf: store.url(for: item))) else {
            throw WinShotError.message("Could not read this capture.")
        }
        return image
    }

    private func pinItem(_ item: HistoryItem) {
        do { pin(try stillImage(item)) } catch { Toast.report(error) }
    }

    private func askToRename(_ item: HistoryItem) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "Rename capture"
        let input = NSTextField(string: store.url(for: item).deletingPathExtension().lastPathComponent)
        input.frame.size.width = 260
        alert.accessoryView = input
        alert.window.initialFirstResponder = input
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            change(item) { try self.store.rename(item, stem: input.stringValue) }
        }
    }

    private func change(_ item: HistoryItem, run: () throws -> Void) {
        do {
            try run()
            thumbnails.removeObject(forKey: store.url(for: item) as NSURL)
            reload()
            if let index = items.firstIndex(where: { $0.id == item.id }) {
                grid.selectionIndexPaths = [IndexPath(item: index, section: 0)]
                updateStatus()
                if previewPanel?.isVisible == true { preview(items[index], activate: false) }
            }
            historyChanged?()
        } catch { Toast.report(error) }
    }
    private func shareSelection() {
        guard !selection.isEmpty, let selectionActions else { return }
        withAvailableFiles(selection.map(store.url(for:))) { shareFiles($0, selectionActions) }
    }

    private func withAvailableFiles(_ urls: [URL], run: ([URL]) -> Void) {
        do { run(try urls.map(CaptureFileActions.requireFile)) }
        catch { files.report(error) }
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
            do {
                try self.store.delete(items)
                self.historyChanged?()
            }
            catch { Toast.report(error) }
        }
    }
}

final class HistoryGrid: NSCollectionView {
    var resized: ((CGFloat) -> Void)?

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        resized?(newSize.width)
    }
    var toggleOnClick = false
    var activate: (() -> Void)?
    var copy: (() -> Void)?
    var preview: (() -> Void)?
    var focusSearch: (() -> Void)?
    var remove: (() -> Bool)?
    var selectEverything: (() -> Void)?
    var draggedFiles: (() -> [URL])?
    private var pressed: (path: IndexPath, point: CGPoint)?

    override func selectAll(_ sender: Any?) {
        if let selectEverything { selectEverything() } else { super.selectAll(sender) }
    }

    /// Select mode handles the press itself, so it has to start its own drag.
    override func mouseDragged(with event: NSEvent) {
        guard toggleOnClick, let pressed else { return super.mouseDragged(with: event) }
        let point = convert(event.locationInWindow, from: nil)
        guard hypot(point.x - pressed.point.x, point.y - pressed.point.y) > 4 else { return }
        self.pressed = nil
        if !selectionIndexPaths.contains(pressed.path) {
            selectItems(at: [pressed.path], scrollPosition: [])
            delegate?.collectionView?(self, didSelectItemsAt: [pressed.path])
        }
        let dragged = (draggedFiles?() ?? []).filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !dragged.isEmpty else { return }
        let frame = item(at: pressed.path)?.view.frame ?? CGRect(origin: point, size: CGSize(width: 64, height: 64))
        beginDraggingSession(with: dragged.map { url in
            let dragging = NSDraggingItem(pasteboardWriter: url as NSURL)
            dragging.setDraggingFrame(frame, contents: NSWorkspace.shared.icon(forFile: url.path))
            return dragging
        }, event: event, source: self)
    }

    override func mouseDown(with event: NSEvent) {
        pressed = indexPathForItem(at: convert(event.locationInWindow, from: nil))
            .map { ($0, convert(event.locationInWindow, from: nil)) }
        if toggleOnClick, event.clickCount == 1,
           event.modifierFlags.intersection([.shift, .command]).isEmpty,
           let path = indexPathForItem(at: convert(event.locationInWindow, from: nil)) {
            window?.makeFirstResponder(self)
            if selectionIndexPaths.contains(path) {
                deselectItems(at: [path])
                delegate?.collectionView?(self, didDeselectItemsAt: [path])
            } else {
                selectItems(at: [path], scrollPosition: [])
                delegate?.collectionView?(self, didSelectItemsAt: [path])
            }
        } else if !toggleOnClick, event.clickCount == 2, let path = indexPathForItem(at: convert(event.locationInWindow, from: nil)) {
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
        case (51, false), (117, false), (51, true):
            if remove?() != true { super.keyDown(with: event) }
        case (0, true): selectAll(nil)
        case (8, true): copy?()
        case (3, true): focusSearch?()
        default: super.keyDown(with: event)
        }
    }
}

final class HistoryPreviewPanel: NSPanel {
    var step: ((Int) -> Void)?

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123: step?(-1)
        case 124: step?(1)
        case 49, 53: close()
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
    private var bulk = false
    private var check: NSImageView?
    private let metadataLabel = ShippedChrome.label("", size: 11, color: ShippedChrome.muted)
    private var list = false
    private(set) var captureID: UUID?
    var actions: [() -> Void] = []

    override func loadView() {
        let root = ShippedChrome.surface(ShippedChrome.canvas, radius: 8, border: ShippedChrome.line)
        root.frame = CGRect(x: 0, y: 0, width: 260, height: 205)
        thumbnail.imageScaling = .scaleProportionallyUpOrDown
        thumbnail.frame = CGRect(x: 0, y: 41, width: 260, height: 164)
        root.addSubview(thumbnail)
        caption.frame = CGRect(x: 12, y: 11, width: 237, height: 18)
        root.addSubview(caption)
        root.addSubview(metadataLabel)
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
        let check = NSImageView()
        check.frame = CGRect(x: 230, y: 175, width: 20, height: 20)
        check.contentTintColor = ShippedChrome.accent
        root.addSubview(check)
        self.check = check
        root.addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect], owner: self))
        view = root
    }

    override var isSelected: Bool {
        didSet { view.layer?.borderColor = (isSelected ? ShippedChrome.accent : ShippedChrome.line).cgColor; updateOverlay() }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let size = view.bounds.size
        thumbnail.frame = list ? CGRect(x: 8, y: 4, width: 82, height: 52) :
            CGRect(x: 0, y: 41, width: size.width, height: max(0, size.height - 41))
        let labelX: CGFloat = list ? 100 : 10
        let labelWidth = max(0, size.width - labelX - (list ? 224 : 10))
        caption.frame = CGRect(x: labelX, y: list ? 29 : 21, width: labelWidth, height: 16)
        metadataLabel.frame = CGRect(x: labelX, y: list ? 12 : 5, width: labelWidth, height: 15)
        overlay?.frame = list ? CGRect(x: max(0, size.width - 224), y: 0, width: 224, height: 56) :
            CGRect(x: 0, y: 41, width: size.width, height: 56)
        check?.frame.origin = CGPoint(x: size.width - 30, y: size.height - 30)
    }

    func configure(id: UUID, bulk: Bool, list: Bool, label: String, details: String, icon: String) {
        captureID = id
        self.bulk = bulk
        self.list = list
        caption.stringValue = label
        thumbnail.image = ShippedGlyph.image(icon, size: 28)
        metadataLabel.stringValue = details
        view.needsLayout = true
        hover = false
        updateOverlay()
    }
    private func updateOverlay() {
        overlay?.isHidden = bulk || (!isSelected && !hover)
        check?.isHidden = !bulk
        check?.image = bulk ? NSImage(systemSymbolName: isSelected ? "checkmark.circle.fill" : "circle",
                                       accessibilityDescription: nil) : nil
    }
    override func mouseEntered(with event: NSEvent) { hover = true; updateOverlay() }
    override func mouseExited(with event: NSEvent) { hover = false; updateOverlay() }
}
