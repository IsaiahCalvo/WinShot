import AppKit

@MainActor
final class EditorCanvas: NSView {
    private(set) var project: Project
    private let changes = UndoManager()
    private(set) var selected = IndexSet()
    private var marquee = false
    private var resizeSelection = false
    private var originalSelection = CGRect.null
    private var polygon: [CGPoint] = []
    private var gestureChanged = false
    private var textTask: Task<Void, Never>?
    private var textLines: [RecognizedLine] = []
    private var pickedText = IndexSet()
    private var spaceDown = false
    private var panMouse: CGPoint?
    var snaps = false
    var cropRatio: Double?
    var letterSteps = false
    var showsRulers = false {
        didSet {
            enclosingScrollView?.hasHorizontalRuler = showsRulers
            enclosingScrollView?.hasVerticalRuler = showsRulers
            enclosingScrollView?.rulersVisible = showsRulers
        }
    }
    var selectionBounds: CGRect {
        selected.reduce(.null) { $0.union(project.marks[$1].bounds) }
    }
    private var oldProject: Project?
    private var start: CGPoint?
    private var paths: [CGPoint] = []
    private var draft: Mark?
    private var panStart: CGPoint?
    private var dragBendsArrow = false
    private var dragVertex: Int?
    private(set) var styleFields: [String: Any] = [:]
    private var zoom: CGFloat = 1
    private let margin: CGFloat = 96
    private var visibleBounds: CGRect = .zero
    var color: NSColor = .systemRed
    var toolChanged: ((EditorTool) -> Void)?
    var currentTool: EditorTool = .select {
        didSet {
            guard currentTool != oldValue else { return }
            polygon.removeAll()
            draft = nil
            toolChanged?(currentTool)
            if currentTool == .textSelect { recognizeLines() }
            else { textTask?.cancel() }
            needsDisplay = true
        }
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var undoManager: UndoManager? { changes }

    init(project: Project) {
        self.project = project
        super.init(frame: .zero)
        changes.groupsByEvent = false
    }

    required init?(coder: NSCoder) { nil }

    func refresh() {
        let previous = visibleBounds
        visibleBounds = Renderer.canvasBounds(project).insetBy(dx: -margin, dy: -margin)
        let clip = enclosingScrollView?.contentView
        let scroll = clip?.bounds.origin ?? .zero
        setFrameSize(CGSize(width: visibleBounds.width * zoom, height: visibleBounds.height * zoom))
        if !previous.isEmpty, previous.origin != visibleBounds.origin {
            clip?.scroll(to: CGPoint(x: scroll.x + (previous.minX - visibleBounds.minX) * zoom,
                                   y: scroll.y + (previous.minY - visibleBounds.minY) * zoom))
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: CGRect) {
        NSColor.underPageBackgroundColor.setFill()
        dirtyRect.fill()
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        cg.saveGState()
        defer { cg.restoreGState() }
        cg.scaleBy(x: zoom, y: zoom)
        cg.translateBy(x: -visibleBounds.minX, y: -visibleBounds.minY)
        Renderer.draw(project, draft: draft)
        let selection = selectionBounds
        if currentTool == .textSelect {
            for (index, line) in textLines.enumerated() {
                let box = textRect(line)
                NSColor.controlAccentColor.withAlphaComponent(pickedText.contains(index) ? 0.42 : 0.16).setFill()
                box.fill()
            }
        } else if !selection.isNull {
            outline(selection)
            handle(CGPoint(x: selection.maxX, y: selection.maxY))
            if selected.count == 1, let index = selected.first {
                let mark = project.marks[index]
                if let bend = mark.bend { handle(bend) }
                if mark.kind == "polygon" || mark.kind == "polyline" { mark.points.forEach { handle($0.applying(mark.transform)) } }
            }
        }
        if let start, let last = paths.last {
            if currentTool == .crop { outline(cropRect(start, last)) }
            if marquee { outline(EditorGeometry.area(start, last)) }
        }
    }

    private func outline(_ rect: CGRect) {
        NSColor.controlAccentColor.setStroke()
        let path = NSBezierPath(rect: rect)
        path.lineWidth = 1 / zoom
        path.setLineDash([4 / zoom, 3 / zoom], count: 2, phase: 0)
        path.stroke()
    }

    private func handle(_ point: CGPoint) {
        let radius = 4 / zoom
        NSColor.controlAccentColor.setFill()
        NSBezierPath(ovalIn: CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2)).fill()
    }

    private func textRect(_ line: RecognizedLine) -> CGRect {
        line.bounds.applying(CGAffineTransform(scaleX: project.sourceBounds.width, y: project.sourceBounds.height))
    }

    private func recognizeLines() {
        textTask?.cancel()
        let image = project.source
        textLines = []
        pickedText.removeAll()
        textTask = Task { [weak self] in
            let lines = await Task.detached { (try? TextRecognition.lines(image)) ?? [] }.value
            guard !Task.isCancelled, let self else { return }
            self.textLines = lines
            self.needsDisplay = true
        }
    }

    private func location(_ event: NSEvent) -> CGPoint {
        let p = convert(event.locationInWindow, from: nil)
        return CGPoint(x: p.x / zoom + visibleBounds.minX, y: p.y / zoom + visibleBounds.minY)
    }

    private func snap(_ p: CGPoint) -> CGPoint {
        guard snaps else { return p }
        let bounds = [project.sourceBounds] + project.marks.indices.filter { !selected.contains($0) }.map { project.marks[$0].bounds }
        return EditorGeometry.snap(p, to: bounds.filter { !$0.isNull }, tolerance: 7 / zoom)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let p = location(event)
        if currentTool == .polygon || currentTool == .polyline {
            if !spaceDown {
                if event.clickCount > 1 { commitPolygon() }
                else { polygon.append(snap(p)); updatePolygon() }
                return
            }
        }
        start = p
        paths = [p]
        oldProject = project
        gestureChanged = false
        marquee = false
        resizeSelection = false
        dragBendsArrow = false
        dragVertex = nil
        if currentTool == .pan || spaceDown { beginPan(event); return }
        let tolerance = 8 / zoom
        let hit = project.marks.lastIndex {
            (currentTool == .select || $0.fields["macLocked"] as? Bool != true) && $0.contains(p, tolerance: 3 / zoom)
        }
        switch currentTool {
        case .select:
            let multiple = event.modifierFlags.contains(.shift)
            originalSelection = selectionBounds
            if selected.count == 1, let index = selected.first, ["polygon", "polyline"].contains(project.marks[index].kind),
               let vertex = project.marks[index].points.firstIndex(where: {
                   let q = $0.applying(project.marks[index].transform)
                   return hypot(p.x - q.x, p.y - q.y) <= tolerance
               }) {
                dragVertex = vertex
            } else if selected.count == 1, let bend = selected.first.flatMap({ project.marks[$0].bend }),
               hypot(p.x - bend.x, p.y - bend.y) <= tolerance {
                dragBendsArrow = true
            } else if !originalSelection.isNull,
                      hypot(p.x - originalSelection.maxX, p.y - originalSelection.maxY) <= tolerance {
                resizeSelection = true
            } else if let hit {
                let group = project.marks[hit].fields["macGroup"] as? String
                let indices = group.map { id in IndexSet(project.marks.indices.filter { project.marks[$0].fields["macGroup"] as? String == id }) } ?? IndexSet(integer: hit)
                if multiple {
                    if indices.isSubset(of: selected) { selected.subtract(indices) }
                    else { selected.formUnion(indices) }
                } else if !selected.contains(hit) { selected = indices }
            } else {
                if !multiple { selected.removeAll() }
                marquee = true
            }
        case .eraser:
            if let hit { project.marks.remove(at: hit); gestureChanged = true }
            selected.removeAll()
        case .partialEraser:
            selected.removeAll()
            eraseInk(at: p)
        case .textSelect:
            marquee = true
            pickedText.removeAll()
        default:
            selected.removeAll()
            if currentTool == .crop { start = snap(p) }
            else if currentTool != .pen && currentTool != .highlighter { start = snap(p) }
        }
        needsDisplay = true
    }

    private func eraseInk(at p: CGPoint) {
        project.marks = project.marks.flatMap { mark in
            let pieces = mark.erasingInk(at: p, radius: 12 / zoom)
            if pieces.count != 1 || pieces.first?.points != mark.points { gestureChanged = true }
            return pieces
        }
    }

    private func beginPan(_ event: NSEvent) {
        panStart = enclosingScrollView?.contentView.bounds.origin
        panMouse = event.locationInWindow
    }

    private func pan(_ event: NSEvent) -> Bool {
        guard let origin = panStart, let mouse = panMouse, let scroller = enclosingScrollView else { return false }
        scroller.contentView.scroll(to: CGPoint(x: origin.x + mouse.x - event.locationInWindow.x,
                                              y: origin.y - mouse.y + event.locationInWindow.y))
        scroller.reflectScrolledClipView(scroller.contentView)
        return true
    }

    override func otherMouseDown(with event: NSEvent) {
        if event.buttonNumber == 2 { beginPan(event) } else { super.otherMouseDown(with: event) }
    }

    override func otherMouseDragged(with event: NSEvent) {
        if !pan(event) { super.otherMouseDragged(with: event) }
    }

    override func otherMouseUp(with event: NSEvent) {
        if event.buttonNumber == 2 { panStart = nil; panMouse = nil } else { super.otherMouseUp(with: event) }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start, let oldProject, !pan(event) else { return }
        _ = autoscroll(with: event)
        let p = location(event)
        let last = paths.last ?? start
        paths.append(p)
        switch currentTool {
        case .select where !marquee:
            guard !selected.contains(where: { project.marks[$0].fields["macLocked"] as? Bool == true }) else { return }
            if let vertex = dragVertex, let index = selected.first {
                var mark = oldProject.marks[index]
                var points = mark.points
                let fixed = vertex == 0 ? 1 : 0
                guard points.indices.contains(fixed) else { return }
                let fixedPoint = points[fixed].applying(mark.transform)
                points[vertex] = snap(p).applying(mark.transform.inverted())
                mark.fields["points"] = points.map(Mark.point)
                mark.fields.removeValue(forKey: "polylineCurveControls")
                let shifted = points[fixed].applying(mark.transform)
                mark.shift(fixedPoint.x - shifted.x, fixedPoint.y - shifted.y)
                project.marks[index] = mark
            } else if resizeSelection {
                let anchor = originalSelection.origin
                scaleSelection(oldProject, anchor: anchor, x: max(0.03, (p.x - anchor.x) / max(1, originalSelection.width)),
                               y: max(0.03, (p.y - anchor.y) / max(1, originalSelection.height)))
            } else if dragBendsArrow, let index = selected.first {
                var mark = oldProject.marks[index]
                if let first = mark.points.first, let last = mark.points.last {
                    let transform = mark.transform
                    mark.fields["type"] = "curvedArrow"
                    mark.fields.removeValue(forKey: "mid")
                    mark.fields["points"] = [first, p.applying(transform.inverted()), last].map(Mark.point)
                    let before = first.applying(transform), after = first.applying(mark.transform)
                    mark.shift(before.x - after.x, before.y - after.y)
                    project.marks[index] = mark
                }
            } else {
                let end = snap(p)
                for index in selected {
                    var moved = oldProject.marks[index]
                    moved.shift(end.x - start.x, end.y - start.y)
                    project.marks[index] = moved
                }
            }
            gestureChanged = !selected.isEmpty
        case .eraser:
            if let hit = project.marks.lastIndex(where: { $0.fields["macLocked"] as? Bool != true && $0.contains(p, tolerance: 3 / zoom) }) {
                project.marks.remove(at: hit)
                gestureChanged = true
            }
        case .partialEraser:
            let count = max(1, Int(ceil(hypot(p.x - last.x, p.y - last.y) * zoom / 6)))
            for index in 1...count {
                let t = CGFloat(index) / CGFloat(count)
                eraseInk(at: CGPoint(x: last.x + (p.x - last.x) * t, y: last.y + (p.y - last.y) * t))
            }
        case .crop:
            paths[paths.count - 1] = snap(p)
        case .select, .textSelect, .pan: break
        default:
            draft = makeMark(start, currentTool == .pen || currentTool == .highlighter ? p : snap(p), preview: true)
        }
        needsDisplay = true
    }

    private func cropRect(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        AspectPreset.crop(EditorGeometry.area(a, b), ratio: cropRatio)
    }

    override func mouseUp(with event: NSEvent) {
        guard let start, let previous = oldProject else { return }
        let end = location(event)
        if panStart == nil {
            switch currentTool {
            case .select where marquee:
                let area = EditorGeometry.area(start, end)
                let hits = project.marks.indices.filter { index in
                    let bounds = project.marks[index].bounds
                    return end.x >= start.x ? area.contains(bounds) : area.intersects(bounds)
                }
                let groups = Set(hits.compactMap { project.marks[$0].fields["macGroup"] as? String })
                selected.formUnion(IndexSet(hits))
                selected.formUnion(IndexSet(project.marks.indices.filter { index in
                    (project.marks[index].fields["macGroup"] as? String).map(groups.contains) ?? false
                }))
            case .textSelect:
                let area = EditorGeometry.area(start, end)
                pickedText = IndexSet(textLines.indices.filter { index in
                    let box = textRect(textLines[index])
                    return area.isEmpty ? box.contains(end) : box.intersects(area)
                })
            case .crop:
                let rect = cropRect(start, snap(end)).integral.intersection(project.sourceBounds)
                if !rect.isEmpty, let image = project.source.cropping(to: rect) {
                    project.source = image
                    for index in project.marks.indices { project.marks[index].shift(-rect.minX, -rect.minY) }
                    gestureChanged = true
                }
            case .select, .pan, .eraser, .partialEraser, .polygon, .polyline: break
            default:
                if let mark = makeMark(start, currentTool == .pen || currentTool == .highlighter ? end : snap(end), preview: false) {
                    project.marks.append(mark)
                    gestureChanged = true
                }
            }
        }
        if gestureChanged { register(previous) }
        self.start = nil
        paths = []
        oldProject = nil
        draft = nil
        panStart = nil
        panMouse = nil
        marquee = false
        refresh()
    }

    private func updatePolygon() {
        var fields = styleFields
        fields["type"] = currentTool == .polygon ? "polygon" : "polyline"
        fields["points"] = polygon.map(Mark.point)
        fields["color"] = Renderer.hex(color)
        draft = Mark(fields: fields)
        needsDisplay = true
    }

    private func commitPolygon() {
        let minimum = currentTool == .polygon ? 3 : 2
        if polygon.count >= minimum, let draft {
            register(project)
            project.marks.append(draft)
        }
        polygon.removeAll()
        draft = nil
        refresh()
    }

    private func makeMark(_ a: CGPoint, _ b: CGPoint, preview: Bool) -> Mark? {
        var fields = styleFields
        fields["color"] = Renderer.hex(color)
        fields["thickness"] = fields["thickness"] ?? 4
        var rect = EditorGeometry.area(a, b)
        switch currentTool {
        case .select, .pan, .eraser, .crop, .textSelect, .partialEraser, .polygon, .polyline: return nil
        case .pen, .highlighter:
            fields["type"] = currentTool == .pen ? "freehand" : "highlighter"
            fields["points"] = (paths + [b]).map(Mark.point)
            if currentTool == .highlighter {
                fields["color"] = Renderer.hex(color.withAlphaComponent(0.38))
                fields["thickness"] = styleFields["thickness"] ?? 20
            }
        case .line, .arrow:
            guard hypot(a.x - b.x, a.y - b.y) > 1 else { return nil }
            fields["type"] = currentTool == .line ? "line" : "arrow"
            fields["points"] = [a, b].map(Mark.point)
        case .text, .callout:
            let type = currentTool == .text ? "text" : "callout"
            fields["type"] = type
            if rect.width < 40 || rect.height < 35 { rect = CGRect(origin: a, size: CGSize(width: 210, height: 50)) }
            if currentTool == .callout {
                rect = rect.offsetBy(dx: 18, dy: 16)
                fields["points"] = [a, CGPoint(x: a.x + 8, y: rect.midY), rect.origin].map(Mark.point)
            }
            fields["rect"] = Mark.rectangle(rect)
            fields["fontSize"] = fields["fontSize"] ?? 24
            if preview { fields["text"] = type.capitalized }
            else {
                let alert = NSAlert()
                alert.messageText = "Add \(type.capitalized)"
                let input = NSTextField(frame: CGRect(x: 0, y: 0, width: 250, height: 24))
                alert.accessoryView = input
                alert.window.initialFirstResponder = input
                alert.addButton(withTitle: "Add")
                alert.addButton(withTitle: "Cancel")
                guard alert.runModal() == .alertFirstButtonReturn, !input.stringValue.isEmpty else { return nil }
                fields["text"] = input.stringValue
            }
        case .step:
            fields["type"] = "step"
            fields["points"] = (hypot(a.x - b.x, a.y - b.y) > 5 ? [a, b] : [a]).map(Mark.point)
            fields["macLetters"] = letterSteps
            if letterSteps { fields["seriesId"] = "mac-letters" }
            fields["createdAt"] = Int64(Date().timeIntervalSince1970 * 1_000_000)
            if hypot(a.x - b.x, a.y - b.y) > 5 {
                fields["pointerAngle"] = atan2(b.y - a.y - 17, b.x - a.x - 17) * 180 / .pi
            }
            fields["number"] = (project.marks.filter {
                $0.kind == "step" && ($0.fields["macLetters"] as? Bool ?? false) == letterSteps
            }.map { Int($0.number("number")) }.max() ?? 0) + 1
        default:
            guard rect.width >= 1, rect.height >= 1 else { return nil }
            fields["type"] = currentTool == .cloud ? "rectangle" : currentTool.rawValue.lowercased()
            fields["rect"] = Mark.rectangle(rect)
            if currentTool == .cloud { fields["lineStyle"] = "cloud" }
            if currentTool == .magnifier {
                fields["points"] = [Mark.point(a)]
                fields["zoom"] = 2.5
            }
            if currentTool == .redact && !preview {
                let alert = NSAlert()
                alert.messageText = "Redact Selection"
                alert.informativeText = "Editable projects retain source pixels. Use Irreversible Sanitized Export to share the image safely."
                let styles = NSPopUpButton(frame: CGRect(x: 0, y: 0, width: 220, height: 28))
                styles.addItems(withTitles: ["Black Out", "Pixelate", "Secure Blur", "Smooth Blur"])
                alert.accessoryView = styles
                alert.addButton(withTitle: "Add Redaction")
                alert.addButton(withTitle: "Cancel")
                guard alert.runModal() == .alertFirstButtonReturn else { return nil }
                fields["style"] = ["BlackOut", "Pixelate", "SecureBlur", "SmoothBlur"][styles.indexOfSelectedItem]
            }
        }
        return Mark(fields: fields)
    }

    func addImage(_ image: CGImage) {
        let old = project
        guard let index = (0..<1024).first(where: { project.images[$0] == nil }) else { return }
        project.images[index] = image
        project.marks.append(Mark(fields: ["type": "image", "image": index,
                                          "rect": [project.sourceBounds.width, 0, CGFloat(image.width), CGFloat(image.height)]]))
        register(old)
        refresh()
    }

    func setBackdrop(_ backdrop: [String: Any]?) {
        let old = project
        project.backdrop = backdrop
        register(old)
        refresh()
    }

    func setStyle(_ fields: [String: Any], text: String) {
        if selected.isEmpty { styleFields = fields; return }
        register(project)
        for index in selected where project.marks[index].fields["macLocked"] as? Bool != true {
            let isText = ["text", "callout", "emoji"].contains(project.marks[index].kind)
            project.marks[index].fields.merge(fields) { _, new in new }
            if isText && !text.isEmpty { project.marks[index].fields["text"] = text }
        }
        refresh()
    }

    func toggleLock() {
        guard !selected.isEmpty else { return }
        let lock = !selected.allSatisfy { project.marks[$0].fields["macLocked"] as? Bool == true }
        register(project)
        for index in selected { project.marks[index].fields["macLocked"] = lock }
        needsDisplay = true
    }

    func groupSelection(clear: Bool = false) {
        guard selected.count >= (clear ? 1 : 2) else { return }
        register(project)
        let group = UUID().uuidString
        for index in selected { project.marks[index].fields["macGroup"] = clear ? nil : group }
        needsDisplay = true
    }

    func arrangeSelection(front: Bool) {
        guard !selected.isEmpty else { return }
        register(project)
        let picked = selected.map { project.marks[$0] }
        let rest = project.marks.indices.filter { !selected.contains($0) }.map { project.marks[$0] }
        project.marks = front ? rest + picked : picked + rest
        selected = front ? IndexSet(rest.count..<project.marks.count) : IndexSet(0..<picked.count)
        needsDisplay = true
    }

    private func scaleSelection(_ previous: Project, anchor: CGPoint, x: CGFloat, y: CGFloat) {
        for index in selected {
            var mark = previous.marks[index]
            let center = CGPoint(x: mark.bounds.midX, y: mark.bounds.midY)
            mark.scale(from: center, x: x, y: y)
            mark.shift(anchor.x + (center.x - anchor.x) * x - mark.bounds.midX,
                       anchor.y + (center.y - anchor.y) * y - mark.bounds.midY)
            project.marks[index] = mark
        }
    }

    func transformSelection(_ edit: CanvasTransform) throws {
        var changed = project
        if selected.isEmpty {
            try changed.transform(edit)
        } else {
            let bounds = selectionBounds
            switch edit {
            case let .resize(size):
                guard size.width > 0, size.height > 0, size.width <= 32_768, size.height <= 32_768 else {
                    throw WinShotError.message("Choose a size from 1 to 32,768 pixels.")
                }
                let previous = project
                register(previous)
                scaleSelection(previous, anchor: bounds.origin, x: size.width / bounds.width, y: size.height / bounds.height)
                refresh()
                return
            default:
                let transform = edit.affine(in: bounds, at: CGPoint(x: bounds.midX, y: bounds.midY))
                for index in selected { changed.marks[index].reorient(edit, transform: transform) }
            }
        }
        register(project)
        project = changed
        refresh()
    }

    private func register(_ project: Project) {
        let needsGroup = !changes.isUndoing && !changes.isRedoing
        if needsGroup { changes.beginUndoGrouping() }
        changes.registerUndo(withTarget: self) { owner in owner.restore(project) }
        if needsGroup { changes.endUndoGrouping() }
    }

    private func restore(_ snapshot: Project) {
        register(project)
        project = snapshot
        selected.removeAll()
        if currentTool == .textSelect { recognizeLines() }
        refresh()
    }

    func undoChange() { changes.undo() }
    func redoChange() { changes.redo() }

    private func setZoom(_ newZoom: CGFloat, at local: CGPoint) {
        let point = CGPoint(x: local.x / zoom + visibleBounds.minX, y: local.y / zoom + visibleBounds.minY)
        let clip = enclosingScrollView?.contentView
        let offset = CGPoint(x: local.x - (clip?.bounds.minX ?? 0), y: local.y - (clip?.bounds.minY ?? 0))
        zoom = min(8, max(0.05, newZoom))
        refresh()
        clip?.scroll(to: CGPoint(x: (point.x - visibleBounds.minX) * zoom - offset.x,
                                y: (point.y - visibleBounds.minY) * zoom - offset.y))
        if let scroller = enclosingScrollView, let clip { scroller.reflectScrolledClipView(clip) }
    }

    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.intersection([.command, .control]).isEmpty { super.scrollWheel(with: event) }
        else { setZoom(zoom * exp(event.scrollingDeltaY / 100), at: convert(event.locationInWindow, from: nil)) }
    }

    override func keyUp(with event: NSEvent) {
        if event.keyCode == 49 { spaceDown = false } else { super.keyUp(with: event) }
    }

    override func resignFirstResponder() -> Bool {
        spaceDown = false
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        let key = event.charactersIgnoringModifiers ?? ""
        let viewport = enclosingScrollView?.contentView.bounds ?? bounds
        let center = CGPoint(x: viewport.midX, y: viewport.midY)
        if event.modifierFlags.intersection([.command, .control]).isEmpty == false {
            switch key.lowercased() {
            case "z": event.modifierFlags.contains(.shift) ? redoChange() : undoChange()
            case "y": redoChange()
            case "0": setZoom(1, at: center)
            case "1", "2", "3":
                let fit = Renderer.canvasBounds(project)
                let width = viewport.width / fit.width, height = viewport.height / fit.height
                setZoom(key == "2" ? width : key == "3" ? height : min(width, height), at: center)
                if let clip = enclosingScrollView?.contentView {
                    clip.scroll(to: CGPoint(x: (fit.midX - visibleBounds.minX) * zoom - viewport.width / 2,
                                            y: (fit.midY - visibleBounds.minY) * zoom - viewport.height / 2))
                }
            case "+", "=": setZoom(zoom * 1.25, at: center)
            case "-": setZoom(zoom / 1.25, at: center)
            case "c" where currentTool == .textSelect && !pickedText.isEmpty:
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(pickedText.map { textLines[$0].text }.joined(separator: "\n"), forType: .string)
            case "g": groupSelection(clear: event.modifierFlags.contains(.shift))
            case "d" where !selected.isEmpty:
                register(project)
                let copies = selected.map { index in
                    var mark = project.marks[index]
                    mark.shift(12, 12)
                    mark.fields.removeValue(forKey: "macGroup")
                    return mark
                }
                let begin = project.marks.count
                project.marks += copies
                selected = IndexSet(begin..<project.marks.count)
                refresh()
            default: super.keyDown(with: event)
            }
        } else if event.keyCode == 49 {
            spaceDown = true
        } else if event.keyCode == 36 && !polygon.isEmpty {
            commitPolygon()
        } else if event.keyCode == 53 {
            polygon.removeAll()
            draft = nil
            selected.removeAll()
            pickedText.removeAll()
            needsDisplay = true
        } else if event.keyCode == 51 || event.keyCode == 117 {
            let unlocked = selected.filter { project.marks[$0].fields["macLocked"] as? Bool != true }
            if !unlocked.isEmpty {
                register(project)
                for index in unlocked.reversed() { project.marks.remove(at: index) }
                selected.removeAll()
                refresh()
            }
        } else if (123...126).contains(event.keyCode), !selected.isEmpty {
            register(project)
            let amount: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
            let delta: [(CGFloat, CGFloat)] = [(-amount, 0), (amount, 0), (0, amount), (0, -amount)]
            for index in selected where project.marks[index].fields["macLocked"] as? Bool != true {
                project.marks[index].shift(delta[Int(event.keyCode) - 123].0, delta[Int(event.keyCode) - 123].1)
            }
            refresh()
        } else if key == "S" {
            snaps.toggle()
        } else if let tool = EditorTool.allCases.first(where: { $0.key == key }) {
            currentTool = tool
        } else { super.keyDown(with: event) }
    }
}
