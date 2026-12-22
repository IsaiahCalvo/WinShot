import AppKit

/// Right-click menus, file drops and trackpad zoom.
extension EditorCanvas {
    static let droppableImageExtensions: Set<String> = ["png", "jpg", "jpeg", "webp", "tif", "tiff", "gif"]

    func markIndex(at point: CGPoint) -> Int? {
        project.marks.lastIndex { $0.contains(point, tolerance: 6 / zoomScale) }
    }

    /// The mark itself, or every member of its group.
    func groupMembers(of index: Int) -> IndexSet {
        guard let group = project.marks[index].fields["macGroup"] as? String else { return IndexSet(integer: index) }
        return IndexSet(project.marks.indices.filter { project.marks[$0].fields["macGroup"] as? String == group })
    }

    private func isLocked(_ index: Int) -> Bool { project.marks[index].fields["macLocked"] as? Bool == true }

    private func canArrange(front: Bool, toEdge: Bool) -> Bool {
        let count = project.marks.count
        guard !selected.contains(where: isLocked), !selected.isEmpty else { return false }
        if toEdge {
            let edge = front ? IndexSet((count - selected.count)..<count) : IndexSet(0..<selected.count)
            return selected != edge
        }
        return selected.contains { index in
            let next = index + (front ? 1 : -1)
            return next >= 0 && next < count && !selected.contains(next)
        }
    }

    private var canPaste: Bool {
        clipboard.data(forType: Self.annotationType) != nil || Images.clipboard(from: clipboard) != nil
            || clipboard.string(forType: .string)?.isEmpty == false
    }

    func markMenu(for index: Int, at point: CGPoint) -> NSMenu {
        if !selected.contains(index) {
            select(groupMembers(of: index))
        }
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, _ enabled: Bool = true, _ run: @escaping () -> Void) {
            let item = PropertyMenuItem(title: title, run: run)
            item.isEnabled = enabled
            menu.addItem(item)
        }
        let editable = selected.contains { !isLocked($0) }
        add("Cut", editable) { [weak self] in
            guard let self else { return }
            _ = copyAnnotations(to: clipboard, cut: true)
        }
        add("Copy") { [weak self] in
            guard let self else { return }
            _ = copyAnnotations(to: clipboard)
        }
        add("Paste", canPaste) { [weak self] in
            guard let self else { return }
            paste(from: clipboard, centeredAt: point)
        }
        add("Duplicate") { [weak self] in self?.duplicateSelection() }
        add("Delete", editable) { [weak self] in self?.deleteSelection() }
        menu.addItem(.separator())
        add(selected.allSatisfy(isLocked) ? "Unlock" : "Lock") { [weak self] in
            self?.toggleLock()
            self?.selectionChanged?()
        }
        menu.addItem(.separator())
        for (title, front, edge) in [("Bring Forward", true, false), ("Bring to Front", true, true),
                                     ("Send Backward", false, false), ("Send to Back", false, true)] {
            add(title, canArrange(front: front, toEdge: edge)) { [weak self] in
                self?.arrangeSelection(front: front, toEdge: edge)
                self?.selectionChanged?()
            }
        }
        menu.addItem(.separator())
        let groups = Set(selected.map { project.marks[$0].fields["macGroup"] as? String })
        let grouped = groups.contains { $0 != nil }
        add("Group", selected.count > 1 && !(groups.count == 1 && grouped)) { [weak self] in self?.groupSelection() }
        add("Ungroup", grouped) { [weak self] in self?.groupSelection(clear: true) }
        return menu
    }

    /// Pastes, then centers what arrived on the point that was right-clicked.
    func paste(from pasteboard: NSPasteboard, centeredAt point: CGPoint) {
        let count = project.marks.count
        paste(from: pasteboard)
        guard project.marks.count > count else { return }
        let added = count..<project.marks.count
        let bounds = added.reduce(CGRect.null) { $0.union(project.marks[$1].bounds) }
        guard !bounds.isNull else { return }
        for index in added { project.marks[index].shift((point.x - bounds.midX).rounded(), (point.y - bounds.midY).rounded()) }
        refresh()
    }

    func textSelectionMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let copy = PropertyMenuItem(title: "Copy") { [weak self] in self?.copyPickedText() }
        copy.isEnabled = hasPickedText
        menu.addItem(copy)
        let all = PropertyMenuItem(title: "Select All") { [weak self] in self?.selectAllText() }
        all.isEnabled = hasRecognizedText
        menu.addItem(all)
        return menu
    }

    override func magnify(with event: NSEvent) {
        setZoom(zoomScale * (1 + event.magnification), at: convert(event.locationInWindow, from: nil))
    }

    private func imageURLs(_ sender: NSDraggingInfo) -> [URL] {
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                         options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return urls.filter { Self.droppableImageExtensions.contains($0.pathExtension.lowercased()) }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        imageURLs(sender).isEmpty ? [] : .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { draggingEntered(sender) }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        insertImages(imageURLs(sender), at: canvasPoint(sender.draggingLocation))
    }

    /// Adds image files to the canvas, stepping each one so they stay visible.
    @discardableResult
    func insertImages(_ urls: [URL], at point: CGPoint) -> Bool {
        var added = 0
        for url in urls {
            guard let data = try? Data(contentsOf: url), let image = Images.decode(data) else { continue }
            let step = CGFloat(added) * 24
            addImage(image, origin: CGPoint(x: (point.x + step).rounded(), y: (point.y + step).rounded()))
            added += 1
        }
        if added > 0 {
            currentTool = .select
            select(IndexSet(integer: project.marks.count - 1))
        }
        return added > 0
    }
}
