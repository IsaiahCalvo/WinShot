import AppKit
import AVFoundation
import ImageIO
import QuartzCore

@MainActor
final class HistoryWindow: NSWindowController, NSCollectionViewDataSource, NSCollectionViewDelegate, NSSearchFieldDelegate, NSWindowDelegate {
    private let store: LocalStore
    private let exportFolder: URL?
    private let open: (URL) -> Void
    private let pin: (CGImage) -> Void
    private let restoreToQuickAccess: ((HistoryItem, URL) -> Void)?
    private let onNewCapture: (() -> Void)?
    private let files: CaptureFileActions.OpenActions
    private let printCapture: (CGImage) -> Void
    private let shareFiles: ([URL], NSView) -> Void
    var historyChanged: (() -> Void)?
    private var items: [HistoryItem] = []
    private let grid = HistoryGrid()
    private let search = NSSearchField()
    private let status = ShippedChrome.label("", size: 11, color: ShippedChrome.muted)
    private let selectionReadout = ShippedChrome.label("", size: 12, color: ShippedChrome.ink)
    private let emptyState = NSView()
    private let emptyTitle = ShippedChrome.label("No captures yet", size: 15, weight: .semibold)
    private let emptySubtitle = ShippedChrome.label("Your screenshots and recordings will appear here.", size: 12, color: ShippedChrome.muted)
    private var emptyCaptureButton: ChromeButton?
    private let thumbnails = NSCache<NSURL, NSImage>()
    private var appIconCache: [String: NSImage] = [:]
    private var filter = 0
    private var filters: [ChromeButton] = []
    private var ascending = false
    private var sortField = 0
    private var limit = 60
    private(set) var selectMode = false
    private var matchedCount = 0
    private var bulkButtons: [ChromeButton] = []
    private var selectionActions: NSStackView?
    private var more: ChromeButton?
    private var list = false
    private var layoutWidth: CGFloat = 0
    private let clipboard: NSPasteboard
    private var folderWatchers: [DispatchSourceFileSystemObject] = []
    private var refreshTask: Task<Void, Never>?

    init(store: LocalStore, exportFolder: URL? = nil, clipboard: NSPasteboard = .general,
         files: CaptureFileActions.OpenActions? = nil, printCapture: ((CGImage) -> Void)? = nil,
         shareFiles: (([URL], NSView) -> Void)? = nil,
         pin: @escaping (CGImage) -> Void = { _ in },
         restore: ((HistoryItem, URL) -> Void)? = nil,
         newCapture: (() -> Void)? = nil,
         open: @escaping (URL) -> Void) {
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
        self.restoreToQuickAccess = restore
        self.onNewCapture = newCapture
        let window = HistoryMotionWindow(contentRect: CGRect(x: 0, y: 0, width: 1200, height: 760),
                                         styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.delegate = self
        window.onEscape = { [weak self] in
            guard let self else { return false }
            if let responder = self.window?.firstResponder,
               responder === self.search || responder === self.search.currentEditor() {
                return self.handleSearchEscape()
            }
            return self.handleEscape()
        }
        setup(window)
        NotificationCenter.default.addObserver(self, selector: #selector(storeChanged(_:)),
                                               name: LocalStore.historyChanged, object: nil)
        startFolderWatch()
    }

    private func startFolderWatch() {
        let folder = URL(fileURLWithPath: store.historyPath, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for path in [folder.path, store.directory.path] {
            let descriptor = Darwin.open(path, O_EVTONLY | O_CLOEXEC)
            guard descriptor >= 0 else { continue }
            let watcher = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
                                                                   eventMask: [.write, .rename, .delete], queue: .main)
            watcher.setCancelHandler { Darwin.close(descriptor) }
            watcher.setEventHandler { [weak self, weak watcher] in
                guard let self else { return }
                let restart = watcher?.data.intersection([.rename, .delete]).isEmpty == false
                refreshTask?.cancel()
                refreshTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(120))
                    guard let self, !Task.isCancelled else { return }
                    thumbnails.removeAllObjects()
                    storeChanged(Notification(name: LocalStore.historyChanged, object: store.historyPath))
                    if restart { stopFolderWatch(); startFolderWatch() }
                }
            }
            folderWatchers.append(watcher)
            watcher.activate()
        }
    }

    private func stopFolderWatch() {
        refreshTask?.cancel()
        refreshTask = nil
        folderWatchers.forEach { $0.cancel() }
        folderWatchers.removeAll()
    }

    deinit { folderWatchers.forEach { $0.cancel() } }

    /// Captures added, renamed or deleted while History is open show without losing the selection.
    @objc private func storeChanged(_ notification: Notification) {
        guard notification.object as? String == store.historyPath else { return }
        let selected = Set(selection.map(\.id))
        reload()
        grid.selectionIndexPaths = Set(items.indices.filter { selected.contains(items[$0].id) }
            .map { IndexPath(item: $0, section: 0) })
        updateStatus()
    }

    /// Escape inside the search field clears non-empty text, or focuses the grid when empty — never closes History.
    @discardableResult
    func handleSearchEscape() -> Bool {
        if !search.stringValue.isEmpty {
            search.stringValue = ""
            limit = 60
            reload()
            return true
        }
        window?.makeFirstResponder(grid)
        return true
    }

    /// 3-level Escape: close quick preview -> exit selection mode -> clear search -> close window.
    @discardableResult
    func handleEscape() -> Bool {
        if let previewPanel, previewPanel.isVisible {
            previewPanel.fadeOutAndClose()
            return true
        }
        if selectMode {
            toggleSelectMode()
            return true
        }
        if !search.stringValue.isEmpty {
            search.stringValue = ""
            reload()
            window?.makeFirstResponder(grid)
            return true
        }
        window?.close()
        return true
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
        grid.activate = { [weak self] in self?.activateSelection() }
        grid.copy = { [weak self] in self?.copySelection() }
        grid.preview = { [weak self] in self?.togglePreview() }
        grid.escape = { [weak self] in self?.handleEscape() }
        grid.rangeSelect = { [weak self] target in self?.rangeSelect(to: target) }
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

        // Empty state with "New capture" button.
        let newCaptureBtn = ChromeButton("New capture", width: 124, height: 32) { [weak self] in
            self?.onNewCapture?()
        }
        newCaptureBtn.makePrimary()
        emptyCaptureButton = newCaptureBtn
        emptyTitle.alignment = .center
        emptySubtitle.alignment = .center
        let emptyStack = NSStackView(views: [emptyTitle, emptySubtitle, newCaptureBtn])
        emptyStack.orientation = .vertical
        emptyStack.alignment = .centerX
        emptyStack.spacing = 10
        emptyStack.translatesAutoresizingMaskIntoConstraints = false
        emptyState.translatesAutoresizingMaskIntoConstraints = false
        emptyState.addSubview(emptyStack)
        NSLayoutConstraint.activate([
            emptyStack.centerXAnchor.constraint(equalTo: emptyState.centerXAnchor),
            emptyStack.centerYAnchor.constraint(equalTo: emptyState.centerYAnchor)
        ])
        let contentContainer = NSView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(scroll)
        contentContainer.addSubview(emptyState)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: contentContainer.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
            emptyState.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            emptyState.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            emptyState.topAnchor.constraint(equalTo: contentContainer.topAnchor),
            emptyState.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor)
        ])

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
            ChromeButton("Select all", glyph: "SelectAll", width: 118) { [weak self] in
                self?.toggleSelectAllCaptures()
            },
            ChromeButton("Copy", glyph: "Copy", width: 67) { [weak self] in self?.copyFiles(self?.selection ?? []) },
            ChromeButton("Copy to", glyph: "CopyTo", width: 84) { [weak self] in self?.exportSelection() },
            ChromeButton("Pin", glyph: "Pin", width: 58) { [weak self] in self?.pinSelection() },
            ChromeButton("Share", glyph: "Share", width: 70) { [weak self] in self?.shareSelection() },
            ChromeButton("Delete", glyph: "Trash", width: 74) { [weak self] in self?.deleteSelection() }
        ]
        selectionReadout.setAccessibilityLabel("Selection summary")
        let selected = NSStackView(views: bulkButtons + [NSView(), selectionReadout])
        selected.spacing = 8
        selected.isHidden = true
        selectionActions = selected
        let load = ChromeButton("Load more", width: 96) { [weak self] in
            self?.limit += 60
            self?.reload()
        }
        more = load
        let footer = NSStackView(views: [status, NSView(), load, style, refresh])
        let stack = NSStackView(views: [filterBar, commands, selected, contentContainer, footer])
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 16, bottom: 10, right: 16)
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 8
        window.contentView = windowMaterial(content: stack)
        for view in [commands, filterBar, selected, contentContainer, footer] {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32).isActive = true
        }
        contentContainer.setContentHuggingPriority(.defaultLow, for: .vertical)
        contentContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 150).isActive = true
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

    var selectionSummaryText: String { selectionReadout.stringValue }
    var statusText: String { status.stringValue }
    var isEmptyStateVisible: Bool { !emptyState.isHidden }

    private var selection: [HistoryItem] {
        grid.selectionIndexPaths.map(\.item).sorted().compactMap { items.indices.contains($0) ? items[$0] : nil }
    }

    static func label(_ item: HistoryItem) -> String {
        item.filename ?? "\(item.ext.uppercased()) · \(item.date.formatted(date: .abbreviated, time: .shortened))"
    }

    static func formatBytes(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "0 B" }
        if bytes < 1024 { return "\(bytes) B" }
        let unit = bytes < 1024 * 1024 ? "KB" : "MB"
        let size = Double(bytes) / (unit == "KB" ? 1024 : 1024 * 1024)
        return "\(size.formatted(.number.precision(.fractionLength(0...1)))) \(unit)"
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
        return "\(formatBytes(Int64(bytes))) · \(type)"
    }

    static func sourceAppName(for item: HistoryItem) -> String? {
        if let explicit = item.sourceApp?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            return explicit
        }
        guard let filename = item.filename else { return nil }
        let stem = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
        if let range = stem.range(of: "_", options: .backwards),
           range.upperBound < stem.endIndex {
            let candidate = String(stem[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !candidate.isEmpty, candidate.rangeOfCharacter(from: .letters) != nil {
                return candidate
            }
        }
        return nil
    }

    private func appIcon(named appName: String) -> NSImage? {
        if let cached = appIconCache[appName] { return cached }
        if let running = NSWorkspace.shared.runningApplications.first(where: {
            $0.localizedName?.caseInsensitiveCompare(appName) == .orderedSame
        }), let icon = running.icon {
            appIconCache[appName] = icon
            return icon
        }
        let paths = ["/Applications/\(appName).app", "/System/Applications/\(appName).app"]
        for path in paths where FileManager.default.fileExists(atPath: path) {
            let icon = NSWorkspace.shared.icon(forFile: path)
            appIconCache[appName] = icon
            return icon
        }
        return nil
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

    static func matches(_ tokens: [String], item: HistoryItem, url: URL, bytes: Int?) -> Bool {
        guard !tokens.isEmpty else { return true }
        let kind = item.kind ?? (item.ext == "mp4" ? "recording" : item.ext == "gif" ? "GIF recording" : "screenshot")
        let date = item.date.formatted(.iso8601.year().month().day().dateSeparator(.dash))
        let fields = [url.lastPathComponent, label(item), sourceAppName(for: item) ?? "", date, kind,
                      metadata(bytes: bytes, ext: item.ext), bytes.map(String.init) ?? ""]
        return tokens.allSatisfy { token in fields.contains { $0.localizedStandardContains(token) } }
    }

    @inline(never) private func reload() {
        let tokens = search.stringValue.split(whereSeparator: \.isWhitespace).map(String.init)
        let results = store.load("history.json", fallback: [HistoryItem]()).filter { item in
            let type = item.ext == "mp4" ? 3 : item.ext == "gif" ? 4 : item.kind == "scrolling" ? 2 : 1
            guard filter == 0 || filter == type else { return false }
            let url = store.url(for: item)
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true else { return false }
            return Self.matches(tokens, item: item, url: url, bytes: values.fileSize)
        }
        let ordered = sorted(results)
        matchedCount = ordered.count
        items = Array(ordered.prefix(limit))
        grid.selectionAnchor = nil
        grid.deselectAll(nil)
        grid.reloadData()
        more?.isHidden = items.count == ordered.count
        updateEmptyState()
        updateStatus()
    }

    private func updateEmptyState() {
        let empty = items.isEmpty
        emptyState.isHidden = !empty
        if empty {
            let unfiltered = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && filter == 0
            emptyTitle.stringValue = unfiltered ? "No captures yet" : "No matching captures"
            emptySubtitle.stringValue = unfiltered
                ? "Take a screenshot or recording to see it in History."
                : "Try another search or filter."
            emptyCaptureButton?.isHidden = !unfiltered
        }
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
        let selected = selection
        let count = selected.count
        let total = "\(matchedCount) items"
        if selectMode {
            let bytes = selected.reduce(Int64(0)) { sum, item in
                let size = (try? store.url(for: item).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                return sum + Int64(size)
            }
            let summary = count == 0 ? "0 selected" : "\(count) selected  \(Self.formatBytes(bytes))"
            selectionReadout.stringValue = summary
            status.stringValue = count == 0 ? "0 selected · \(total)" : "\(summary) · \(total)"
        } else {
            selectionReadout.stringValue = ""
            if matchedCount == 0 {
                status.stringValue = search.stringValue.isEmpty && filter == 0 ? "No captures yet" : "No matching captures"
            } else { status.stringValue = total }
        }
        let allSelected = !items.isEmpty && count == items.count
        if let selectAllButton = bulkButtons.first {
            selectAllButton.title = allSelected ? "Clear selection" : "Select all"
            selectAllButton.setAccessibilityLabel(allSelected ? "Clear selection" : "Select all")
        }
        for (index, button) in bulkButtons.enumerated() { button.isEnabled = index == 0 ? !items.isEmpty : count > 0 }
    }

    func toggleSelectAllCaptures() {
        guard selectMode else { return }
        if !items.isEmpty && selection.count == items.count {
            grid.deselectAll(nil)
            grid.selectionAnchor = nil
            updateStatus()
        } else {
            selectAllCaptures()
        }
    }

    func selectAllCaptures() {
        guard selectMode else { return }
        grid.selectionIndexPaths = Set(items.indices.map { IndexPath(item: $0, section: 0) })
        if !items.isEmpty { grid.selectionAnchor = IndexPath(item: 0, section: 0) }
        updateStatus()
    }

    func rangeSelect(to target: IndexPath) {
        guard items.indices.contains(target.item) else { return }
        let wasInSelectMode = selectMode
        let previousAnchor = grid.selectionAnchor
        let previousSelection = grid.selectionIndexPaths
        if !wasInSelectMode { toggleSelectMode() }
        let anchor = (wasInSelectMode ? previousAnchor?.item : nil)
            ?? (wasInSelectMode ? previousSelection.map(\.item).min() : nil)
            ?? target.item
        let lo = min(anchor, target.item)
        let hi = max(anchor, target.item)
        let range = Set((lo...hi).map { IndexPath(item: $0, section: 0) })
        grid.selectionIndexPaths = wasInSelectMode ? previousSelection.union(range) : range
        grid.selectionAnchor = IndexPath(item: anchor, section: 0)
        updateStatus()
    }

    func toggleSelectMode() {
        selectMode.toggle()
        grid.allowsMultipleSelection = selectMode
        grid.toggleOnClick = selectMode
        grid.selectionAnchor = nil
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
        return handleSearchEscape()
    }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { items.count }
    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        if let first = indexPaths.first, grid.selectionAnchor == nil {
            grid.selectionAnchor = first
        }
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
        let sourceApp = Self.sourceAppName(for: item)
        let appIconImage = sourceApp.flatMap { appIcon(named: $0) }
        card.configure(id: item.id, bulk: selectMode, list: list, still: still, label: Self.relativeTime(item.date),
                       details: Self.metadata(bytes: bytes, ext: item.ext), icon: icon,
                       sourceApp: sourceApp, sourceAppIcon: appIconImage)
        // 5 labeled hover buttons: Restore, Copy, Edit, Pin, Delete.
        card.actions = [
            { [weak self] in self?.restoreItem(item) },
            { [weak self] in self?.copy([item]) },
            { [weak self] in self?.open(url) },
            { [weak self] in self?.pinItem(item) },
            { [weak self] in self?.delete([item]) }
        ]
        let menu = NSMenu()
        if still {
            menu.addItem(PropertyMenuItem(title: "Restore to Quick Access") { [weak self] in self?.restoreItem(item) })
        }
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
            card.setThumbnail(image)
        } else if item.ext == "mp4" {
            card.setShimmering(true)
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 520, height: 328)
            Task { [weak card, weak self] in
                if let frame = try? await generator.image(at: .zero).image {
                    let image = Images.appKit(frame)
                    self?.thumbnails.setObject(image, forKey: url as NSURL)
                    if card?.captureID == item.id { card?.setThumbnail(image) }
                } else if card?.captureID == item.id {
                    card?.setShimmering(false)
                }
            }
        } else if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 520
                  ] as CFDictionary) {
            let image = Images.appKit(thumb)
            thumbnails.setObject(image, forKey: url as NSURL)
            card.setThumbnail(image)
        } else {
            card.setShimmering(false)
        }
        return card
    }

    private func restoreItem(_ item: HistoryItem) {
        let url = store.url(for: item)
        if let restoreToQuickAccess {
            restoreToQuickAccess(item, url)
        } else {
            preview(item)
        }
    }

    private func activateSelection() {
        guard let first = selection.first else { return }
        if Self.isStill(first.ext), let restoreToQuickAccess {
            restoreToQuickAccess(first, store.url(for: first))
        } else {
            open(store.url(for: first))
        }
    }

    private func rotate(_ item: HistoryItem, by angle: CGFloat) {
        let url = store.url(for: item)
        change(item) {
            let output = try CaptureFileActions.transformed(try stillImage(item), by: .rotation(angle))
            let format: ImageExportFormat = item.ext == "webp" ? .webp : ["jpg", "jpeg"].contains(item.ext) ? .jpg : .png
            try format.encode(output).write(to: url, options: .atomic)
            Toast.show("Rotated", message: "Saved to \(url.lastPathComponent).")
        }
    }

    static func isStill(_ ext: String) -> Bool { ["png", "webp", "jpg", "jpeg"].contains(ext) }

    private func togglePreview() {
        if let previewPanel, previewPanel.isVisible { previewPanel.fadeOutAndClose() }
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
        preview(items[index], activate: false, replacing: true)
    }

    private func previewSelection(activate: Bool = true) {
        guard let item = selection.first else { return }
        preview(item, activate: activate)
    }

    func preview(_ item: HistoryItem, activate: Bool = true, replacing: Bool = false) {
        let url = store.url(for: item)
        guard let image = NSImage(contentsOf: url) else {
            if activate { open(url) } else { previewPanel?.closeNow() }
            return
        }
        let area = (window?.screen ?? NSScreen.main)?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
        let maxW = max(240, min(area.width * 0.85, 1100))
        let maxH = max(180, min(area.height * 0.85, 760))
        let inset: CGFloat = 8
        let size = image.size
        let scale = min(1, (maxW - inset * 2) / max(1, size.width), (maxH - inset * 2) / max(1, size.height))
        let contentSize = CGSize(width: max(120, (size.width * scale).rounded()) + inset * 2,
                                 height: max(90, (size.height * scale).rounded()) + inset * 2)
        let isExistingVisible = previewPanel?.isVisible == true
        let panel = previewPanel ?? {
            let panel = HistoryPreviewPanel(contentRect: CGRect(origin: .zero, size: contentSize))
            panel.step = { [weak self] in self?.stepPreview($0) }
            return panel
        }()
        previewID = item.id
        panel.delegate = self
        panel.configure(image: image, title: Self.label(item), size: contentSize, inset: inset, in: area)
        previewPanel = panel
        if replacing && isExistingVisible {
            panel.alphaValue = 1
            if activate { panel.makeKeyAndOrderFront(nil) }
        } else {
            panel.present(activate: activate)
        }
    }
    private(set) var previewPanel: HistoryPreviewPanel?
    private var previewID: UUID?

    func windowWillClose(_ notification: Notification) {
        if let previewPanel, notification.object as? NSWindow === previewPanel {
            previewPanel.releaseSurface()
            self.previewPanel = nil
            IdleMemory.schedule()
        } else {
            stopFolderWatch()
            if let window { try? store.write(window.frame, as: "history-window.json") }
            previewPanel?.closeNow()
            thumbnails.removeAllObjects()
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        if let previewPanel, notification.object as? NSWindow === previewPanel, previewPanel.isVisible {
            previewPanel.fadeOutAndClose()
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
        panel.prompt = "Copy to"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let folder = panel.url else { return }
            do {
                try store.export(items, to: folder)
                status.stringValue = "Copied \(items.count) captures"
                Toast.show("Copied \(items.count) \(items.count == 1 ? "capture" : "captures")",
                           message: "Saved to \(folder.lastPathComponent).")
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
                if previewPanel?.isVisible == true { preview(items[index], activate: false, replacing: true) }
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

private final class HistoryMotionWindow: MotionWindow {
    var onEscape: (() -> Bool)?

    override func cancelOperation(_ sender: Any?) {
        if onEscape?() != true { super.cancelOperation(sender) }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, onEscape?() == true { return }
        super.keyDown(with: event)
    }
}

final class HistoryGrid: NSCollectionView {
    var resized: ((CGFloat) -> Void)?

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        resized?(newSize.width)
    }
    var toggleOnClick = false
    var selectionAnchor: IndexPath?
    var activate: (() -> Void)?
    var copy: (() -> Void)?
    var preview: (() -> Void)?
    var escape: (() -> Void)?
    var rangeSelect: ((IndexPath) -> Void)?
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
        let local = convert(event.locationInWindow, from: nil)
        let hitPath = indexPathForItem(at: local)
        pressed = hitPath.map { ($0, local) }
        if event.modifierFlags.contains(.shift), let path = hitPath {
            window?.makeFirstResponder(self)
            rangeSelect?(path)
            return
        }
        if toggleOnClick, event.clickCount == 1,
           event.modifierFlags.intersection([.shift, .command]).isEmpty,
           let path = hitPath {
            window?.makeFirstResponder(self)
            if selectionIndexPaths.contains(path) {
                deselectItems(at: [path])
                delegate?.collectionView?(self, didDeselectItemsAt: [path])
            } else {
                selectionAnchor = path
                selectItems(at: [path], scrollPosition: [])
                delegate?.collectionView?(self, didSelectItemsAt: [path])
            }
        } else if !toggleOnClick, event.clickCount == 2, let path = hitPath {
            selectionIndexPaths = [path]
            selectionAnchor = path
            activate?()
        } else {
            if let path = hitPath { selectionAnchor = path }
            super.mouseDown(with: event)
        }
    }

    override func keyDown(with event: NSEvent) {
        switch (event.keyCode, event.modifierFlags.contains(.command)) {
        case (36, false): activate?()
        case (49, false): preview?()
        case (53, false): escape?()
        case (51, false), (117, false), (51, true):
            if remove?() != true { super.keyDown(with: event) }
        case (0, true): selectAll(nil)
        case (8, true): copy?()
        case (3, true): focusSearch?()
        default: super.keyDown(with: event)
        }
    }
}

/// Borderless rounded quick preview matching Windows FastQuickPreviewWindow:
/// 280 ms fade in, 220 ms fade out, closes on Space, Esc, click, or deactivate.
@MainActor
final class HistoryPreviewPanel: NSPanel {
    static let fadeInMs: Int = WinShotMotion.enter   // 280 ms
    static let fadeOutMs: Int = WinShotMotion.swap   // 220 ms
    static let cornerRadius: CGFloat = 12

    var step: ((Int) -> Void)?
    private let fadeMotion = WinShotMotion.Tween()
    private var closing = false
    private var resignObserver: NSObjectProtocol?

    override var canBecomeKey: Bool { true }

    init(contentRect: CGRect) {
        super.init(contentRect: contentRect, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isFloatingPanel = true
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        appearance = NSAppearance(named: .darkAqua)
        animationBehavior = .none
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                if self?.isVisible == true { self?.fadeOutAndClose() }
            }
        }
    }

    deinit {
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
    }

    func configure(image: NSImage, title: String, size: CGSize, inset: CGFloat, in area: CGRect) {
        self.title = title
        let view = (contentView as? QuickPreviewSurface) ?? QuickPreviewSurface(frame: CGRect(origin: .zero, size: size))
        view.frame = CGRect(origin: .zero, size: size)
        view.inset = inset
        view.image = image
        view.onClick = { [weak self] in self?.fadeOutAndClose() }
        ShippedChrome.clipCorners(of: view, radius: Self.cornerRadius)
        view.layer?.backgroundColor = ShippedChrome.chrome.cgColor
        view.layer?.borderColor = ShippedChrome.line.cgColor
        view.layer?.borderWidth = 1
        view.needsDisplay = true
        setContentSize(size)
        if contentView !== view { contentView = view }
        let origin = CGPoint(x: area.minX + max(0, (area.width - size.width) / 2).rounded(),
                             y: area.minY + max(0, (area.height - size.height) / 2).rounded())
        setFrameOrigin(origin)
        invalidateShadow()
    }

    func present(activate: Bool) {
        closing = false
        fadeMotion.cancel()
        alphaValue = WinShotMotion.enabled ? 0 : 1
        if activate { makeKeyAndOrderFront(nil) } else { orderFrontRegardless() }
        fadeMotion.run(Self.fadeInMs, on: screen, ease: WinShotMotion.easeOutCubic) { [weak self] t in
            self?.alphaValue = t
        }
    }

    func fadeOutAndClose() {
        guard !closing else { return }
        closing = true
        guard isVisible, WinShotMotion.enabled else {
            fadeMotion.cancel()
            super.close()
            return
        }
        let from = alphaValue
        fadeMotion.run(Self.fadeOutMs, on: screen, ease: WinShotMotion.easeInCubic) { [weak self] t in
            self?.alphaValue = from * (1 - t)
        } done: { [weak self] in
            self?.finishFadeClose()
        }
    }

    private func finishFadeClose() {
        super.close()
    }

    func closeNow() {
        closing = true
        fadeMotion.cancel()
        super.close()
    }

    func releaseSurface() {
        fadeMotion.cancel()
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
            self.resignObserver = nil
        }
        (contentView as? NSImageView)?.image = nil
        contentView?.layer?.contents = nil
        contentView = nil
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123: step?(-1)
        case 124: step?(1)
        case 49, 53: fadeOutAndClose()
        default: super.keyDown(with: event)
        }
    }
}

private final class QuickPreviewSurface: NSImageView {
    var inset: CGFloat = 8
    var onClick: (() -> Void)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { onClick?() }

    override func draw(_ dirtyRect: NSRect) {
        ShippedChrome.chrome.setFill()
        bounds.fill()
        guard let image else { return }
        let target = bounds.insetBy(dx: inset, dy: inset)
        guard target.width > 0, target.height > 0 else { return }
        let size = image.size
        let scale = min(target.width / max(1, size.width), target.height / max(1, size.height))
        let drawSize = CGSize(width: size.width * scale, height: size.height * scale)
        let rect = CGRect(x: target.midX - drawSize.width / 2, y: target.midY - drawSize.height / 2,
                          width: drawSize.width, height: drawSize.height)
        image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1,
                   respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
    }
}

/// Vertical icon + micro-label hover button matching Windows HistoryWindow.xaml OverlayActionButton.
final class HistoryOverlayButton: NSButton {
    private let glyphName: String
    private let labelText: String
    private let run: () -> Void
    private var hovered = false
    private var tracking: NSTrackingArea?

    init(title: String, glyph: String, run: @escaping () -> Void) {
        self.glyphName = glyph
        self.labelText = title
        self.run = run
        super.init(frame: CGRect(x: 0, y: 0, width: 46, height: 42))
        self.title = title
        isBordered = false
        target = self
        action = #selector(press)
        setAccessibilityLabel(title)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }
    @objc private func press() { run() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        if hovered || isHighlighted {
            let fill = isHighlighted ? ShippedChrome.color(0x38FFFFFF) : ShippedChrome.color(0x20FFFFFF)
            fill.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 7, yRadius: 7).fill()
        }
        let tint = (labelText == "Delete" && hovered) ? ShippedChrome.color(0xFFFF6B60) : ShippedChrome.ink
        if let icon = ShippedGlyph.image(glyphName, size: 14, color: tint) {
            // NSButton is flipped (y = 0 at top), so icon sits at the top and label sits underneath.
            icon.draw(in: CGRect(x: ((bounds.width - 14) / 2).rounded(), y: 5, width: 14, height: 14))
        }
        let font = ShippedChrome.font(9.5, weight: .medium)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: tint]
        let str = labelText as NSString
        let size = str.size(withAttributes: attrs)
        str.draw(at: CGPoint(x: ((bounds.width - size.width) / 2).rounded(), y: 23), withAttributes: attrs)
    }
}

final class HistoryCard: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("Capture")
    let thumbnail = NSImageView()
    private let caption = ShippedChrome.label("", size: 12)
    private var overlay: NSView?
    private var overlayButtons: [HistoryOverlayButton] = []
    private let sourceBadge = ShippedChrome.surface(ShippedChrome.color(0xD81C1C1E), radius: 10, border: ShippedChrome.line)
    private let sourceBadgeIcon = NSImageView()
    private let sourceBadgeLabel = ShippedChrome.label("", size: 10, weight: .medium)
    private let shimmerLayer = CAGradientLayer()
    private var hover = false
    private var bulk = false
    private var still = true
    private var check: NSImageView?
    private let metadataLabel = ShippedChrome.label("", size: 11, color: ShippedChrome.muted)
    private var list = false
    private(set) var captureID: UUID?
    var actions: [() -> Void] = []

    var hoverButtonTitles: [String] { overlayButtons.filter { !$0.isHidden }.map(\.title) }
    var sourceAppBadgeText: String? { sourceBadge.isHidden ? nil : sourceBadgeLabel.stringValue }
    var isShimmering: Bool { !shimmerLayer.isHidden }

    override func loadView() {
        let root = ShippedChrome.surface(ShippedChrome.canvas, radius: 8, border: ShippedChrome.line)
        root.frame = CGRect(x: 0, y: 0, width: 260, height: 205)
        thumbnail.imageScaling = .scaleProportionallyUpOrDown
        thumbnail.wantsLayer = true
        thumbnail.frame = CGRect(x: 0, y: 41, width: 260, height: 164)
        shimmerLayer.colors = [
            ShippedChrome.color(0xFF232326).cgColor,
            ShippedChrome.color(0xFF323236).cgColor,
            ShippedChrome.color(0xFF232326).cgColor
        ]
        shimmerLayer.locations = [0, 0.5, 1]
        shimmerLayer.startPoint = CGPoint(x: 0, y: 0.5)
        shimmerLayer.endPoint = CGPoint(x: 1, y: 0.5)
        shimmerLayer.isHidden = true
        thumbnail.layer?.addSublayer(shimmerLayer)
        root.addSubview(thumbnail)

        // Source-app pill badge in top-left of tile thumbnail (added only when a source app is present).
        sourceBadge.isHidden = true
        sourceBadgeIcon.imageScaling = .scaleProportionallyUpOrDown
        sourceBadge.addSubview(sourceBadgeIcon)
        sourceBadgeLabel.lineBreakMode = .byTruncatingTail
        sourceBadge.addSubview(sourceBadgeLabel)

        caption.frame = CGRect(x: 12, y: 11, width: 237, height: 18)
        root.addSubview(caption)
        root.addSubview(metadataLabel)

        let overlay = ShippedChrome.surface(ShippedChrome.chrome.withAlphaComponent(0.95))
        overlay.frame = CGRect(x: 0, y: 41, width: 260, height: 50)
        // 5 labeled hover buttons: Restore, Copy, Edit, Pin, Delete.
        let spec: [(String, String)] = [
            ("Restore", "Refresh"),
            ("Copy", "Copy"),
            ("Edit", "Pen"),
            ("Pin", "Pin"),
            ("Delete", "Trash")
        ]
        overlayButtons = spec.enumerated().map { index, entry in
            let button = HistoryOverlayButton(title: entry.0, glyph: entry.1) { [weak self] in
                if let self, actions.indices.contains(index) { actions[index]() }
            }
            overlay.addSubview(button)
            return button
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
        shimmerLayer.frame = thumbnail.bounds
        let labelX: CGFloat = list ? 100 : 10
        let labelWidth = max(0, size.width - labelX - (list ? 260 : 10))
        caption.frame = CGRect(x: labelX, y: list ? 29 : 21, width: labelWidth, height: 16)
        metadataLabel.frame = CGRect(x: labelX, y: list ? 12 : 5, width: labelWidth, height: 15)
        let overlayWidth: CGFloat = list ? 250 : size.width
        overlay?.frame = list ? CGRect(x: max(0, size.width - overlayWidth), y: 5, width: overlayWidth, height: 50) :
            CGRect(x: 0, y: 41, width: size.width, height: 50)
        layoutOverlayButtons()
        layoutSourceBadge()
        check?.frame.origin = CGPoint(x: size.width - 30, y: size.height - 30)
    }

    private func layoutOverlayButtons() {
        guard let overlay else { return }
        let visible = overlayButtons.filter { !$0.isHidden }
        guard !visible.isEmpty else { return }
        let gap: CGFloat = 4
        let btnW = min(46, floor((overlay.bounds.width - 12 - gap * CGFloat(visible.count - 1)) / CGFloat(visible.count)))
        let btnH: CGFloat = 42
        let totalW = CGFloat(visible.count) * btnW + CGFloat(visible.count - 1) * gap
        let startX = ((overlay.bounds.width - totalW) / 2).rounded()
        let y = ((overlay.bounds.height - btnH) / 2).rounded()
        for (i, btn) in visible.enumerated() {
            btn.frame = CGRect(x: startX + CGFloat(i) * (btnW + gap), y: y, width: btnW, height: btnH)
        }
    }

    private func layoutSourceBadge() {
        guard !sourceBadge.isHidden, !list else {
            sourceBadge.isHidden = list || sourceBadgeLabel.stringValue.isEmpty
            return
        }
        let labelSize = sourceBadgeLabel.fittingSize
        let textW = ceil(labelSize.width)
        let textH = ceil(labelSize.height)
        let hasIcon = sourceBadgeIcon.image != nil
        let iconW: CGFloat = hasIcon ? 14 : 0
        let padL: CGFloat = hasIcon ? 6 : 8
        let gap: CGFloat = hasIcon ? 4 : 0
        let padR: CGFloat = 8
        let maxW = max(48, view.bounds.width - 44)
        let width = min(maxW, ceil(padL + iconW + gap + textW + padR))
        let height: CGFloat = 22
        sourceBadge.frame = CGRect(x: 8, y: view.bounds.height - height - 8, width: width, height: height)
        sourceBadge.layer?.cornerRadius = height / 2
        if hasIcon {
            sourceBadgeIcon.isHidden = false
            sourceBadgeIcon.frame = CGRect(x: padL, y: ((height - 14) / 2).rounded(), width: 14, height: 14)
        } else {
            sourceBadgeIcon.isHidden = true
        }
        sourceBadgeLabel.frame = CGRect(x: padL + iconW + gap, y: ((height - textH) / 2).rounded(),
                                        width: max(0, width - padL - iconW - gap - padR), height: textH)
    }

    func setShimmering(_ active: Bool) {
        shimmerLayer.isHidden = !active
        shimmerLayer.removeAnimation(forKey: "shimmer")
        guard active, WinShotMotion.enabled else { return }
        let anim = CABasicAnimation(keyPath: "locations")
        anim.fromValue = [-1.0, -0.5, 0.0]
        anim.toValue = [1.0, 1.5, 2.0]
        anim.duration = 1.2
        anim.repeatCount = .infinity
        shimmerLayer.add(anim, forKey: "shimmer")
    }

    func setThumbnail(_ image: NSImage) {
        setShimmering(false)
        thumbnail.image = image
    }

    func configure(id: UUID, bulk: Bool, list: Bool, still: Bool = true, label: String, details: String,
                   icon: String, sourceApp: String? = nil, sourceAppIcon: NSImage? = nil) {
        captureID = id
        self.bulk = bulk
        self.list = list
        self.still = still
        caption.stringValue = label
        thumbnail.image = ShippedGlyph.image(icon, size: 28)
        metadataLabel.stringValue = details
        if let sourceApp, !sourceApp.isEmpty {
            sourceBadgeLabel.stringValue = sourceApp
            sourceBadgeIcon.image = sourceAppIcon
            if sourceBadge.superview == nil { view.addSubview(sourceBadge, positioned: .above, relativeTo: thumbnail) }
            sourceBadge.isHidden = list
        } else {
            sourceBadgeLabel.stringValue = ""
            sourceBadgeIcon.image = nil
            sourceBadge.isHidden = true
            sourceBadge.removeFromSuperview()
        }
        // Hide Restore and Pin for non-still video items; show all 5 for stills.
        if overlayButtons.count == 5 {
            overlayButtons[0].isHidden = !still
            overlayButtons[3].isHidden = !still
        }
        view.needsLayout = true
        hover = false
        updateOverlay()
    }

    func setHoveredForTest(_ value: Bool) {
        hover = value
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
