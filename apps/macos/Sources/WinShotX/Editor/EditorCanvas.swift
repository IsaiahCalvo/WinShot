import AppKit

@MainActor
final class EditorCanvas: NSView {
    var project: Project
    private let changes = UndoManager()
    private let inverseArrow: Bool
    private let smoothPencil: Bool
    private(set) var selected = IndexSet() {
        didSet {
            if oldValue != selected {
                groupFrame = nil
                if rotationEdit == nil { rotationPill?.isHidden = true }
            }
        }
    }
    private var marquee = false
    private var resizeDrag: SelectionResize?
    private var groupFrame: SelectionFrame?
    private var gestureFrame: SelectionFrame?
    private var rotationSide: Bool?
    private var rotationPill: RotationDegreePill?
    private var rotationHoverTask: Task<Void, Never>?
    private var rotationHideTask: Task<Void, Never>?
    private var rotationEdit: (project: Project, frame: SelectionFrame)?
    private var rotationPreviewChanged = false
    private var rotatesSelection = false
    private var duplicatesOnDrag = false
    private var beforeDuplicate: Project?
    private(set) var inlineView: InlineTextView?
    private(set) var pendingCrop: CGRect?
    private enum CropDrag {
        case draw(CGPoint)
        case move(CGRect, CGPoint)
        case resize(CGRect, ResizeHandle)
    }
    private var cropDrag: CropDrag?
    var cropChanged: (() -> Void)?
    private var tracking: NSTrackingArea?
    private var inlineMark: Mark?
    private var inlineIndex: Int?
    private var polygon: [CGPoint] = []
    private var gestureChanged = false
    private var textTask: Task<Void, Never>?
    private var concealTask: Task<Void, Never>?
    private struct TextRegion: Equatable {
        let rect: CGRect
        let transform: CGAffineTransform

        init?(_ mark: Mark) {
            guard mark.textOnly, mark.textRects == nil, let rect = mark.rect else { return nil }
            self.rect = rect
            transform = mark.transform
        }
    }
    private var scanningRegions: [TextRegion] = []
    private var scanningSource: CGImage?
    private var strengthTracking = false
    private var beforeStrengthChange: Project?
    private(set) var concealMode: ConcealMode = .blur
    private var blurRadius = 16
    private var pixelateSize = 16
    private var textWords: [RecognizedLine] = []
    private var wordNewlines = IndexSet()
    private var textAnchor: Int?
    private var textEnd: Int?
    lazy var clipboard = NSPasteboard.general
    private var pickedText = IndexSet()
    private var spaceDown = false
    private var panMouse: CGPoint?
    var eraserSize: CGFloat = 20 { didSet { needsDisplay = true } }
    private var hoveredMarkIndex: Int?
    private var pointerLocation: CGPoint?
    private var eyedropperCompletion: ((NSColor?) -> Void)?
    var isEyedropperActive: Bool { eyedropperCompletion != nil }
    var openBackground: (() -> Void)?
    var openAddImage: (() -> Void)?
    var contextMenuVisibilityChanged: ((Bool) -> Void)?
    static let selectionBlue = ShippedChrome.color(0xFF4A90E2)
    static let handleDiameterPx: CGFloat = 11
    static let secondaryHandleDiameterPx: CGFloat = 8
    static let rotateButtonDiameterPx: CGFloat = 20
    func setCounterFormat(_ format: CounterFormat) {
        var series = counterSeries
        series.format = format
        setCounterSeries(series)
    }

    var snaps = false {
        didSet {
            if !snaps { snapGuides = (nil, nil); needsDisplay = true }
            snappingChanged?(snaps)
        }
    }
    private(set) var snapGuides: (x: CGFloat?, y: CGFloat?) = (nil, nil)
    var snappingChanged: ((Bool) -> Void)?
    var zoomChanged: ((CGFloat) -> Void)?
    var canvasSizeChanged: ((CGSize) -> Void)?
    var zoomScale: CGFloat { zoom }
    var cropRatio: Double? {
        didSet {
            guard let crop = pendingCrop, cropRatio != oldValue else { return }
            pendingCrop = cropRect(crop.origin, CGPoint(x: crop.maxX, y: crop.maxY))
            needsDisplay = true
        }
    }
    var confirmFlattenedCrop: () -> Bool = {
        let alert = NSAlert()
        alert.messageText = "Flatten annotations to crop?"
        alert.informativeText = "This crop cuts through or excludes annotations. Apply the crop and flatten the visible result? You can undo this."
        alert.addButton(withTitle: "Flatten and Crop")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }
    private var activeSeries = CounterSeries()
    var counterSeries: CounterSeries {
        CounterSeries.existing(in: project.marks).first { $0.id == activeSeries.id } ?? activeSeries
    }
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
    private var dragTangent: Int?
    private(set) var styleFields: [String: Any] = [:]
    private(set) var defaultCounterSize: CGFloat = 34
    static func gripRingWidth(zoom: CGFloat) -> CGFloat { 1 * SelectionFrame.gripScale(zoom: zoom) }
    static func selectionOutlineOpacity(count: Int) -> CGFloat { count > 1 ? 0.6 : 1 }
    enum ZoomMode: String, Codable {
        case fit, fitWidth, fitHeight, manual
    }

    private(set) var zoomMode: ZoomMode = .fit
    private var zoom: CGFloat = 1
    private let margin: CGFloat = 96
    private var visibleBounds: CGRect = .zero
    var color: NSColor = Renderer.color("#FF0000")
    var shortcuts: EditorShortcuts {
        get { EditorShortcuts(overrides: UserDefaults.standard.dictionary(forKey: "editorToolShortcuts") as? [String: String] ?? [:]) }
        set { UserDefaults.standard.set(newValue.overrides, forKey: "editorToolShortcuts") }
    }
    var showShortcuts: (() -> Void)?
    var saveProject: (() -> Void)?
    var saveImage: (() -> Void)?
    var copyImage: (() -> Void)?
    private var selectsMarks: Bool { currentTool == .select || currentTool == .lasso }
    var firstDraw: (() -> Void)?
    var selectionChanged: (() -> Void)?
    var selectionGeometryChanged: (() -> Void)?
    var selectionGestureActive: Bool { start != nil }

    func displayRect(_ rect: CGRect) -> CGRect {
        CGRect(x: (rect.minX - visibleBounds.minX) * zoom, y: (rect.minY - visibleBounds.minY) * zoom,
               width: rect.width * zoom, height: rect.height * zoom)
    }
    var toolChanged: ((EditorTool) -> Void)?
    var currentTool: EditorTool = .select {
        didSet {
            guard currentTool != oldValue else { return }
            commitInlineText()
            if pendingCrop != nil { cancelCrop() }
            if currentTool == .redact, selectedConceal == nil { selected.removeAll() }
            // A selected shape would keep its handles up and hide the crop bar.
            if currentTool == .crop { selected.removeAll() }
            polygon.removeAll()
            draft = nil
            toolChanged?(currentTool)
            if currentTool == .textSelect { recognizeLines() }
            else { textTask?.cancel() }
            needsDisplay = true
        }
    }

    var selectedConceal: Mark? {
        guard let first = selected.first, project.marks[first].kind == "redact" else { return nil }
        return project.marks[first]
    }

    var concealStatus: String {
        guard let mark = selectedConceal, mark.textOnly else { return "" }
        guard let boxes = mark.textRects else { return concealTask == nil ? "Couldn’t read text" : "Finding text…" }
        return boxes.isEmpty ? "No text found" : ""
    }

    func concealStrength(_ effect: ConcealEffect) -> Int {
        selectedConceal?.concealStrength(effect) ?? (effect == .pixelate ? pixelateSize : blurRadius)
    }

    func setConcealMode(_ mode: ConcealMode) {
        concealMode = mode
        let editable = selected.filter { index in
            let mark = project.marks[index]
            return mark.kind == "redact" && !mark.isLocked && ConcealMode(mark: mark) != mode
        }
        if !editable.isEmpty {
            register(project, keepingSelection: true)
            for index in editable { project.marks[index].setConceal(mode) }
            refresh()
        }
        selectionChanged?()
    }

    func beginConcealStrengthChange() { strengthTracking = true }

    func endConcealStrengthChange() {
        strengthTracking = false
        if let beforeStrengthChange { register(beforeStrengthChange, keepingSelection: true) }
        beforeStrengthChange = nil
    }

    func setConcealStrength(_ value: Int, effect: ConcealEffect) {
        if effect == .pixelate { pixelateSize = value } else { blurRadius = value }
        let editable = selected.filter { index in
            let mark = project.marks[index]
            return mark.kind == "redact" && mark.concealEffect == effect && mark.concealStrength(effect) != value &&
                !mark.isLocked
        }
        guard !editable.isEmpty else { return }
        if strengthTracking {
            if beforeStrengthChange == nil { beforeStrengthChange = project }
        } else { register(project, keepingSelection: true) }
        for index in editable {
            let mode = ConcealMode(mark: project.marks[index])
            project.marks[index].setConceal(mode)
            project.marks[index].fields[effect == .pixelate ? "pixelateSize" : "blurRadius"] = value
        }
        needsDisplay = true
    }

    private func scanConcealText() {
        let regions = project.marks.compactMap(TextRegion.init)
        let source = project.source
        guard scanningSource !== source || scanningRegions != regions else { return }
        concealTask?.cancel()
        concealTask = nil
        scanningRegions = regions
        scanningSource = regions.isEmpty ? nil : source
        guard !regions.isEmpty else { return }
        concealTask = Task { [weak self] in
            // A series of keyboard nudges should scan only the last position.
            try? await Task.sleep(for: .milliseconds(60))
            for region in regions {
                guard !Task.isCancelled else { return }
                let area = Mark.concealPixelBounds(region.rect.applying(region.transform))
                let boxes = try? await TextRecognition.textRects(in: source, region: area)
                guard !Task.isCancelled, let self, project.source === source else { return }
                guard let boxes else { continue }
                let inverse = region.transform.inverted()
                let local = boxes.compactMap { box -> CGRect? in
                    let world = box.offsetBy(dx: area.minX, dy: area.minY)
                    let rect = world.applying(inverse).intersection(region.rect)
                    return rect.isEmpty ? nil : rect.offsetBy(dx: -region.rect.minX, dy: -region.rect.minY)
                }
                for index in project.marks.indices where TextRegion(project.marks[index]) == region {
                    project.marks[index].textRects = local
                }
                needsDisplay = true
            }
            self?.concealTask = nil
            if self?.strengthTracking == false { self?.selectionChanged?() }
        }
    }

    private func invalidateMovedText(from previous: Project) {
        for index in selected where previous.marks.indices.contains(index) && project.marks[index].textOnly {
            let mark = project.marks[index], old = previous.marks[index]
            if mark.rect != old.rect || mark.transform != old.transform { project.marks[index].textRects = nil }
        }
    }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var undoManager: UndoManager? { changes }

    init(project: Project, inverseArrow: Bool = false, smoothPencil: Bool = true) {
        self.project = project
        self.inverseArrow = inverseArrow
        self.smoothPencil = smoothPencil
        super.init(frame: .zero)
        changes.groupsByEvent = false
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { nil }

    @inline(never) func refresh() {
        let previous = visibleBounds
        let content = Renderer.canvasBounds(project)
        visibleBounds = content.insetBy(dx: -margin, dy: -margin)
        if previous.size != visibleBounds.size { canvasSizeChanged?(content.size) }
        let clip = enclosingScrollView?.contentView
        let scroll = clip?.bounds.origin ?? .zero
        setFrameSize(CGSize(width: visibleBounds.width * zoom, height: visibleBounds.height * zoom))
        if !previous.isEmpty, previous.origin != visibleBounds.origin {
            clip?.scroll(to: CGPoint(x: scroll.x + (previous.minX - visibleBounds.minX) * zoom,
                                   y: scroll.y + (previous.minY - visibleBounds.minY) * zoom))
        }
        needsDisplay = true
        selectionGeometryChanged?()
        placeRotationPill()
        scanConcealText()
    }

    override func draw(_ dirtyRect: CGRect) {
        ShippedChrome.canvas.setFill()
        dirtyRect.fill()
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        cg.saveGState()
        defer { cg.restoreGState() }
        cg.scaleBy(x: zoom, y: zoom)
        cg.translateBy(x: -visibleBounds.minX, y: -visibleBounds.minY)
        let sheet = Renderer.canvasBounds(project)
        cg.saveGState()
        cg.setShadow(offset: CGSize(width: 0, height: -2), blur: 14, color: NSColor.black.withAlphaComponent(0.45).cgColor)
        cg.setFillColor(ShippedChrome.canvas.cgColor)
        cg.fill(sheet)
        cg.restoreGState()
        Renderer.draw(project, draft: draft, showTransparentCheckerboard: true)
        cg.setStrokeColor(ShippedChrome.line.cgColor)
        cg.setLineWidth(1 / zoom)
        cg.stroke(sheet.insetBy(dx: -0.5 / zoom, dy: -0.5 / zoom))
        if let draft, draft.textOnly { outline(draft.bounds) }
        if currentTool == .crop, let pendingCrop { drawCrop(pendingCrop, sheet: sheet) }
        if let firstDraw {
            self.firstDraw = nil
            firstDraw()
        }
        // 40% hover halo on hovered unselected mark
        if let hovered = hoveredMarkIndex, project.marks.indices.contains(hovered),
           !selected.contains(hovered), start == nil, selectsMarks {
            drawHoverHalo(project.marks[hovered])
        }
        let selection = selectionBounds
        if currentTool == .textSelect {
            for (index, line) in textWords.enumerated() {
                let box = textRect(line)
                NSColor.controlAccentColor.withAlphaComponent(pickedText.contains(index) ? 0.42 : 0.16).setFill()
                box.fill()
            }
        } else if let frame = selectionFrame {
            let locked = selectionLocked
            cg.saveGState()
            cg.concatenate(frame.toWorld)
            outline(frame.rect, opacity: Self.selectionOutlineOpacity(count: selected.count))
            if !resizeBounds.isNull {
                let ring = Self.gripRingWidth(zoom: zoom)
                for grip in frame.handles(zoom: zoom) {
                    let point = frame.gripPoint(grip, zoom: zoom)
                    let size = frame.gripSize(grip, zoom: zoom)
                    drawGrip(at: point, size: size,
                             shadow: grip.isCorner || frame.usesCloudEdgeDots(zoom: zoom) ? (1, 3) : (2, 4),
                             ring: ring, opacity: 0.15)
                }
            }
            cg.restoreGState()
            if !locked {
                let grip = rotationGrip(frame)
                ShippedChrome.color(0xFFD1D1D1).setStroke()
                let stem = NSBezierPath()
                stem.lineWidth = 1.5 / zoom
                stem.move(to: grip.stem)
                stem.line(to: grip.center)
                stem.stroke()
                drawRotateButton(at: grip.center)
            } else {
                drawLockBadge(at: lockBadgeCenter(for: selection))
            }
            if selected.count == 1, let index = selected.first {
                let mark = project.marks[index]
                if let bend = mark.bend { secondaryHandle(bend) }
                let transform = mark.transform
                for segment in mark.curve {
                    for (vertex, tangent) in [(segment.a, segment.out), (segment.b, segment.incoming)] {
                        let target = tangent.applying(transform)
                        Self.selectionBlue.setStroke()
                        let guide = NSBezierPath()
                        guide.lineWidth = 1 / zoom
                        guide.move(to: vertex.applying(transform))
                        guide.line(to: target)
                        guide.stroke()
                        secondaryHandle(target)
                    }
                }
                let vertices = mark.points
                pointHandles(mark).forEach { handle(vertices[$0].applying(transform)) }
            }
        }
        if start != nil {
            Self.selectionBlue.setStroke()
            let guides = NSBezierPath()
            guides.lineWidth = 1 / zoom
            guides.setLineDash([4 / zoom, 3 / zoom], count: 2, phase: 0)
            if let x = snapGuides.x {
                guides.move(to: CGPoint(x: x, y: visibleBounds.minY))
                guides.line(to: CGPoint(x: x, y: visibleBounds.maxY))
            }
            if let y = snapGuides.y {
                guides.move(to: CGPoint(x: visibleBounds.minX, y: y))
                guides.line(to: CGPoint(x: visibleBounds.maxX, y: y))
            }
            guides.stroke()
        }
        if let start, let last = paths.last {
            if marquee, currentTool == .lasso, paths.count > 1 {
                let path = NSBezierPath(cgPath: EditorGeometry.lassoPath(paths))
                let crossing = EditorGeometry.lassoCrosses(paths, zoom: zoom)
                let color: NSColor = crossing ? .systemGreen : Self.selectionBlue
                color.withAlphaComponent(0.13).setFill()
                path.fill()
                color.setStroke()
                path.lineWidth = 1 / zoom
                if crossing { path.setLineDash([5 / zoom, 5 / zoom], count: 2, phase: 0) }
                path.stroke()
            } else if marquee { outline(EditorGeometry.area(start, last)) }
        }
        if let p = pointerLocation {
            if isEyedropperActive {
                drawEyedropperLoupe(at: p, cg: cg)
            } else if currentTool == .eraser || currentTool == .partialEraser {
                drawEraserRing(at: p)
            }
        }
    }

    @inline(never) private func outline(_ rect: CGRect, opacity: CGFloat = 1) {
        Self.selectionBlue.withAlphaComponent(opacity).setStroke()
        let path = NSBezierPath(rect: rect)
        path.lineWidth = 2 / zoom
        path.setLineDash([4 / zoom, 4 / zoom], count: 2, phase: 0)
        path.stroke()
    }

    private func drawHoverHalo(_ mark: Mark) {
        let halo = Self.selectionBlue.withAlphaComponent(0.4)
        halo.setStroke()
        let width = max(4, mark.number("thickness", default: 3) + 4) / zoom
        if let r = mark.rect {
            let path = mark.kind == "ellipse" ? NSBezierPath(ovalIn: r.applying(mark.transform))
                                              : NSBezierPath(rect: r.applying(mark.transform))
            path.lineWidth = width
            path.lineJoinStyle = .round
            path.stroke()
        } else if mark.points.count >= 2 {
            let pts = mark.points.map { $0.applying(mark.transform) }
            let path = NSBezierPath()
            path.move(to: pts[0])
            for pt in pts.dropFirst() { path.line(to: pt) }
            if mark.kind == "polygon" { path.close() }
            path.lineWidth = width
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            path.stroke()
        } else {
            let path = NSBezierPath(rect: mark.bounds)
            path.lineWidth = 3 / zoom
            path.stroke()
        }
    }

    private func drawRotateButton(at point: CGPoint) {
        let scale = SelectionFrame.gripScale(zoom: zoom)
        let diameter = Self.rotateButtonDiameterPx * scale
        drawGrip(at: point, size: CGSize(width: diameter, height: diameter), shadow: (2, 5),
                 ring: Self.gripRingWidth(zoom: zoom), opacity: 0.10)
        let size = 14 * scale
        ShippedGlyph.image("Rotate", size: 14, color: .black)?.draw(
            in: CGRect(x: point.x - size / 2, y: point.y - size / 2, width: size, height: size))
    }

    /// Top-right corner of the locked selection, rotating with the mark (Windows PlaceLockBadge).
    func lockBadgeCenter(for selection: CGRect? = nil) -> CGPoint {
        let fallback = selection ?? selectionBounds
        if selected.count == 1, let idx = selected.first {
            let mark = project.marks[idx]
            let local = mark.localBounds
            if !local.isNull {
                let center = CGPoint(x: local.midX + mark.dx, y: local.midY + mark.dy)
                let topRight = CGPoint(x: local.maxX + mark.dx, y: local.minY + mark.dy)
                let radians = mark.number("angle") * .pi / 180
                if abs(radians) > 0.0001 {
                    let c = cos(radians), s = sin(radians)
                    let vx = topRight.x - center.x, vy = topRight.y - center.y
                    return CGPoint(x: center.x + vx * c - vy * s, y: center.y + vx * s + vy * c)
                }
                return topRight
            }
        }
        return CGPoint(x: fallback.maxX, y: fallback.minY)
    }

    private func drawLockBadge(at point: CGPoint) {
        let r = (Self.rotateButtonDiameterPx / 2) / zoom // 20 px white disc with #0A84FF ring & blue lock glyph
        let rect = CGRect(x: point.x - r, y: point.y - r, width: r * 2, height: r * 2)
        let circle = NSBezierPath(ovalIn: rect)
        NSColor.white.setFill()
        circle.fill()
        Self.selectionBlue.setStroke()
        circle.lineWidth = (r / 7)
        circle.stroke()
        let iconSize = r * 1.25
        if let img = ShippedGlyph.image("Lock", size: 14, color: Self.selectionBlue) {
            img.draw(in: CGRect(x: point.x - iconSize / 2, y: point.y - iconSize / 2, width: iconSize, height: iconSize))
        }
    }

    private func drawEraserRing(at point: CGPoint) {
        let d = max(8, eraserSize)
        let haloRect = CGRect(x: point.x - (d / 2 + 1 / zoom), y: point.y - (d / 2 + 1 / zoom),
                              width: d + 2 / zoom, height: d + 2 / zoom)
        let halo = NSBezierPath(ovalIn: haloRect)
        ShippedChrome.color(0xB8FFFFFF).setStroke()
        halo.lineWidth = 1 / zoom
        halo.stroke()
        let ringRect = CGRect(x: point.x - d / 2, y: point.y - d / 2, width: d, height: d)
        let ring = NSBezierPath(ovalIn: ringRect)
        ShippedChrome.color(0x2EFFFFFF).setFill()
        ring.fill()
        ShippedChrome.color(0xE6000000).setStroke()
        ring.lineWidth = 1 / zoom
        ring.stroke()
    }

    private func drawEyedropperLoupe(at point: CGPoint, cg: CGContext) {
        guard project.sourceBounds.contains(point) else { return }
        let sample = ScreenColor.sample(project.source, x: Int(point.x), y: Int(point.y))
        let loupeSize = 88 / zoom
        let rect = CGRect(x: point.x + 16 / zoom, y: point.y - loupeSize - 12 / zoom, width: loupeSize, height: loupeSize)
        let circle = NSBezierPath(ovalIn: rect)
        cg.saveGState()
        circle.addClip()
        let gridRadius: CGFloat = 5
        let crop = CGRect(x: floor(point.x) - gridRadius, y: floor(point.y) - gridRadius,
                          width: gridRadius * 2 + 1, height: gridRadius * 2 + 1).intersection(project.sourceBounds)
        if !crop.isEmpty, let patch = project.source.cropping(to: crop) {
            cg.saveGState()
            cg.translateBy(x: rect.minX, y: rect.maxY)
            cg.scaleBy(x: 1, y: -1)
            cg.interpolationQuality = .none
            cg.draw(patch, in: CGRect(origin: .zero, size: rect.size))
            cg.restoreGState()
        }
        // Center pixel reticle
        let cell = loupeSize / (gridRadius * 2 + 1)
        let centerBox = CGRect(x: rect.midX - cell / 2, y: rect.midY - cell / 2, width: cell, height: cell)
        NSColor.white.setStroke()
        let ret = NSBezierPath(rect: centerBox)
        ret.lineWidth = 1.5 / zoom
        ret.stroke()
        cg.restoreGState()

        NSColor.black.withAlphaComponent(0.6).setStroke()
        circle.lineWidth = 3 / zoom
        circle.stroke()
        NSColor.white.setStroke()
        circle.lineWidth = 1.5 / zoom
        circle.stroke()

        if let sample {
            let pillH = 22 / zoom, pillW = 84 / zoom
            let pill = CGRect(x: rect.midX - pillW / 2, y: rect.maxY + 4 / zoom, width: pillW, height: pillH)
            let pPath = NSBezierPath(roundedRect: pill, xRadius: 4 / zoom, yRadius: 4 / zoom)
            ShippedChrome.chrome.setFill()
            pPath.fill()
            ShippedChrome.line.setStroke()
            pPath.lineWidth = 1 / zoom
            pPath.stroke()
            let sw = CGRect(x: pill.minX + 5 / zoom, y: pill.midY - 6 / zoom, width: 12 / zoom, height: 12 / zoom)
            sample.appKit.setFill()
            NSBezierPath(roundedRect: sw, xRadius: 2 / zoom, yRadius: 2 / zoom).fill()
            let text = sample.hex as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: ShippedChrome.font(11 / zoom, weight: .medium),
                .foregroundColor: ShippedChrome.ink
            ]
            let sz = text.size(withAttributes: attrs)
            text.draw(at: CGPoint(x: sw.maxX + 5 / zoom, y: pill.midY - sz.height / 2), withAttributes: attrs)
        }
    }

    private static let endpointKinds: Set<String> = ["line", "arrow", "curvedArrow"]

    private func pointHandles(_ mark: Mark) -> [Int] {
        guard !mark.isLocked else { return [] }
        switch mark.kind {
        case "polygon", "polyline": return Array(mark.points.indices)
        case "line", "arrow", "curvedArrow": return mark.points.count > 1 ? [0, mark.points.count - 1] : []
        case "callout", "magnifier": return Array(0..<min(mark.kind == "callout" ? 2 : 1, mark.points.count))
        case "step": return mark.points.count > 1 ? [1] : []
        default: return []
        }
    }

    private var selectionLocked: Bool { selected.contains { project.marks[$0].isLocked } }

    var selectionFrame: SelectionFrame? {
        guard !selected.isEmpty else { return nil }
        if selected.count > 1, let groupFrame {
            var padded = groupFrame
            padded.rect = padded.rect.insetBy(dx: -2, dy: -2)
            return padded
        }
        return makeSelectionFrame(padded: true)
    }

    private func makeSelectionFrame(padded: Bool) -> SelectionFrame? {
        if selected.count == 1, let index = selected.first {
            let mark = project.marks[index]
            let bounds = mark.localBounds
            guard !bounds.isNull else { return nil }
            let angle = mark.number("angle") * .pi / 180
            let localCenter = CGPoint(x: bounds.midX, y: bounds.midY)
            let pivot = localCenter.applying(mark.transform)
            let cloud = (mark.fields["lineStyle"] as? String)?.lowercased() == "cloud"
            let flush = ["rectangle", "ellipse", "image", "redact", "spotlight"].contains(mark.kind)
            let inner = cloud ? Renderer.cloudHull(for: mark) ?? bounds : (mark.rect != nil && flush ? mark.rect! : bounds)
            let frame = SelectionFrame(rect: .zero, pivot: pivot, angle: angle, cloud: cloud)
            let local = inner.applying(mark.transform.concatenating(frame.toWorld.inverted()))
            let pad: CGFloat = padded && !cloud && !flush ? 2 : 0
            return SelectionFrame(rect: local.insetBy(dx: -pad, dy: -pad), pivot: pivot, angle: angle, cloud: cloud)
        }
        let box = selectionBounds
        guard !box.isNull else { return nil }
        let pad: CGFloat = padded ? 2 : 0
        return SelectionFrame(rect: box.offsetBy(dx: -box.midX, dy: -box.midY).insetBy(dx: -pad, dy: -pad),
                              pivot: CGPoint(x: box.midX, y: box.midY), angle: 0)
    }

    /// The box that carries the eight resize handles; null when the selection resizes another way or not at all.
    var resizeBounds: CGRect {
        guard selectsMarks, !selected.isEmpty,
              !selected.contains(where: { project.marks[$0].isLocked }) else { return .null }
        if selected.count == 1, let index = selected.first {
            let kind = project.marks[index].kind
            if Self.endpointKinds.contains(kind) || kind == "polygon" || kind == "polyline" { return .null }
        }
        return selectionBounds
    }

    private func drawCrop(_ rect: CGRect, sheet: CGRect) {
        let shade = NSBezierPath(rect: sheet)
        shade.appendRect(rect)
        shade.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(0.55).setFill()
        shade.fill()

        // Two-tone rule-of-thirds guides (8 lines: 4 shadow hairlines 1 screen px offset under 4 light hairlines)
        let px = 1 / zoom
        let xs = [rect.minX + rect.width / 3, rect.minX + rect.width * 2 / 3]
        let ys = [rect.minY + rect.height / 3, rect.minY + rect.height * 2 / 3]
        let shadowGuides = NSBezierPath()
        let lightGuides = NSBezierPath()
        shadowGuides.lineWidth = px
        lightGuides.lineWidth = px
        for x in xs {
            shadowGuides.move(to: CGPoint(x: x + px, y: rect.minY))
            shadowGuides.line(to: CGPoint(x: x + px, y: rect.maxY))
            lightGuides.move(to: CGPoint(x: x, y: rect.minY))
            lightGuides.line(to: CGPoint(x: x, y: rect.maxY))
        }
        for y in ys {
            shadowGuides.move(to: CGPoint(x: rect.minX, y: y + px))
            shadowGuides.line(to: CGPoint(x: rect.maxX, y: y + px))
            lightGuides.move(to: CGPoint(x: rect.minX, y: y))
            lightGuides.line(to: CGPoint(x: rect.maxX, y: y))
        }
        NSColor.black.withAlphaComponent(0.45).setStroke()
        shadowGuides.stroke()
        NSColor.white.withAlphaComponent(0.75).setStroke()
        lightGuides.stroke()

        outline(rect)
        ResizeHandle.allCases.forEach { handle($0.point(in: rect)) }
        let label = "\(Int(rect.width)) × \(Int(rect.height))" as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11 / zoom, weight: .semibold), .foregroundColor: NSColor.white
        ]
        let size = label.size(withAttributes: attributes)
        let origin = CGPoint(x: rect.minX + 6 / zoom, y: rect.minY + 6 / zoom)
        NSColor.black.withAlphaComponent(0.75).setFill()
        CGRect(origin: origin, size: size).insetBy(dx: -4 / zoom, dy: -2 / zoom).fill()
        label.draw(at: origin, withAttributes: attributes)
    }

    private func beginCrop(at p: CGPoint) {
        if let crop = pendingCrop, let handle = ResizeHandle.hit(p, in: crop, tolerance: 9 / zoom) {
            cropDrag = .resize(crop, handle)
        } else if let crop = pendingCrop, crop.contains(p) {
            cropDrag = .move(crop, p)
        } else {
            pendingCrop = nil
            cropDrag = .draw(snap(p))
        }
        needsDisplay = true
    }

    private func updateCrop(to p: CGPoint) {
        guard let cropDrag else { return }
        switch cropDrag {
        case let .draw(origin):
            let rect = cropRect(origin, snap(p))
            pendingCrop = rect.isEmpty ? nil : rect
        case let .move(crop, grab):
            pendingCrop = CropGeometry.move(crop, by: CGSize(width: p.x - grab.x, height: p.y - grab.y),
                                            in: project.sourceBounds)
        case let .resize(crop, handle):
            pendingCrop = CropGeometry.resize(crop, handle: handle, to: snap(p), ratio: cropRatio,
                                              in: project.sourceBounds)
        }
        needsDisplay = true
    }

    func cancelCrop() {
        pendingCrop = nil
        cropDrag = nil
        snapGuides = (nil, nil)
        needsDisplay = true
        cropChanged?()
    }

    @discardableResult
    func applyPendingCrop() -> Bool {
        guard let rect = pendingCrop else { return false }
        guard rect != project.sourceBounds else { cancelCrop(); return false }
        let previous = project
        do {
            // A declined flatten keeps the box so it can be adjusted.
            guard try applyCrop(rect) else { return false }
        } catch {
            Toast.show("Couldn’t crop", message: error.localizedDescription)
            return false
        }
        if project.marks.count < previous.marks.count { renumberAfterRemoval(previous) }
        register(previous)
        pendingCrop = nil
        refresh()
        selectionChanged?()
        cropChanged?()
        return true
    }

    private func tangentHit(_ mark: Mark, at point: CGPoint, tolerance: CGFloat) -> Int? {
        let p = point.applying(mark.transform.inverted())
        return mark.curve.flatMap { [$0.out, $0.incoming] }.firstIndex {
            hypot(p.x - $0.x, p.y - $0.y) <= tolerance
        }
    }

    func rotationHandlePoint(for rect: CGRect) -> CGPoint {
        selectionFrame.map { rotationGrip($0).center } ?? CGPoint(x: rect.midX, y: rect.minY)
    }

    func beginEditingSelectedText() {
        guard let index = selected.first, project.marks.indices.contains(index),
              ["text", "callout"].contains(project.marks[index].kind),
              !project.marks[index].isLocked else { return }
        editInline(project.marks[index], index: index)
    }

    func beginCanvasEyedropper(completion: @escaping (NSColor?) -> Void) {
        eyedropperCompletion = completion
        window?.makeFirstResponder(self)
        needsDisplay = true
    }

    private func rotationGrip(_ frame: SelectionFrame) -> (stem: CGPoint, center: CGPoint) {
        let top = frame.rotationGrip(below: false, zoom: zoom)
        let viewport = visibleRect.minY / zoom + visibleBounds.minY
        return rotationSide ?? (top.center.y < viewport + 12 / zoom)
            ? frame.rotationGrip(below: true, zoom: zoom) : top
    }

    private func rotationHit(_ point: CGPoint) -> Bool {
        guard selectsMarks, !selectionLocked, let frame = selectionFrame else { return false }
        let center = rotationGrip(frame).center
        let radius = max(10 * SelectionFrame.gripScale(zoom: zoom), 8 / zoom)
        return hypot(point.x - center.x, point.y - center.y) <= radius
    }

    func placeRotationPill() {
        guard let pill = rotationPill, !pill.isHidden, let selection = selectionFrame else { return }
        let grip = rotationGrip(selection).center
        let dx = grip.x - selection.pivot.x, dy = grip.y - selection.pivot.y
        let length = max(1, hypot(dx, dy))
        let reach = (10 * SelectionFrame.gripScale(zoom: zoom)) * zoom + 16 + 30
        let origin = displayRect(CGRect(origin: grip, size: .zero)).origin
        let viewport = visibleRect.insetBy(dx: 4, dy: 4)
        let x = min(max(viewport.minX, origin.x + dx / length * reach - 30), max(viewport.minX, viewport.maxX - 60))
        let y = min(max(viewport.minY, origin.y + dy / length * reach - 14), max(viewport.minY, viewport.maxY - 28))
        pill.frame.origin = CGPoint(x: x.rounded(), y: y.rounded())
    }

    func showRotationPill(focus: Bool = false) {
        guard let frame = selectionFrame, !selectionLocked else { return }
        rotationHoverTask?.cancel()
        rotationHoverTask = nil
        rotationHideTask?.cancel()
        let pill: RotationDegreePill
        if let existing = rotationPill {
            pill = existing
        } else {
            pill = RotationDegreePill()
            pill.begin = { [weak self] in self?.beginRotationEdit() }
            pill.preview = { [weak self] value in self?.previewRotation(value) }
            pill.finish = { [weak self] save in self?.finishRotationEdit(save: save) }
            pill.hover = { [weak self] inside in
                if inside { self?.rotationHideTask?.cancel() } else { self?.scheduleRotationHide() }
            }
            addSubview(pill)
            rotationPill = pill
        }
        pill.shiftStep = selected.count > 1 ? 15 : 45
        pill.isHidden = false
        if rotationEdit == nil { pill.setAngle(frame.angle * 180 / .pi) }
        placeRotationPill()
        if focus {
            window?.makeFirstResponder(pill.field)
            pill.field.selectText(nil)
            pill.markFocused()
            beginRotationEdit()
        }
    }

    private func scheduleRotationHide() {
        rotationHoverTask?.cancel()
        rotationHoverTask = nil
        rotationHideTask?.cancel()
        rotationHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self, !rotatesSelection, rotationEdit == nil,
                  rotationPill?.isHovered != true else { return }
            rotationPill?.isHidden = true
        }
    }

    private func updateRotationHover(at point: CGPoint) {
        guard rotationHit(point) else { scheduleRotationHide(); return }
        rotationHideTask?.cancel()
        guard rotationPill?.isHidden != false, rotationHoverTask == nil else { return }
        rotationHoverTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            self?.showRotationPill()
        }
    }

    private func beginRotationEdit() {
        guard rotationEdit == nil, let frame = groupFrame ?? makeSelectionFrame(padded: false) else { return }
        rotationEdit = (project, frame)
        rotationPreviewChanged = false
        rotationHideTask?.cancel()
    }

    private func previewRotation(_ angle: CGFloat) {
        guard let edit = rotationEdit, angle.isFinite else { return }
        let target = SelectionFrame.wrap(angle.truncatingRemainder(dividingBy: 360) * .pi / 180)
        rotationPreviewChanged = abs(target - SelectionFrame.wrap(edit.frame.angle)) > 1e-9
        applyRotation(target, from: edit.project, frame: edit.frame)
        invalidateMovedText(from: edit.project)
        refresh()
    }

    private func finishRotationEdit(save: Bool) {
        guard let edit = rotationEdit else { return }
        rotationEdit = nil
        if save && rotationPreviewChanged {
            register(edit.project, keepingSelection: true, frame: edit.frame)
        } else {
            project = edit.project
            if selected.count > 1 { groupFrame = edit.frame }
        }
        rotationPreviewChanged = false
        if let frame = selectionFrame { rotationPill?.setAngle(frame.angle * 180 / .pi) }
        refresh()
        scheduleRotationHide()
    }

    private func applyRotation(_ target: CGFloat, from previous: Project, frame: SelectionFrame) {
        let edit = CanvasTransform.rotation(target - frame.angle)
        let atPivot = CGRect(origin: frame.pivot, size: .zero)
        let transform = edit.affine(in: atPivot, at: frame.pivot)
        for index in selected {
            var mark = previous.marks[index]
            mark.reorient(edit, transform: transform)
            project.marks[index] = mark
        }
        if selected.count > 1 {
            var rotated = frame
            rotated.angle = target
            groupFrame = rotated
        }
    }

    private func editInline(_ mark: Mark, index: Int? = nil) {
        guard let box = mark.rect ?? (mark.localBounds.isNull ? nil : mark.localBounds) else { return }
        let origin = box.origin.applying(mark.transform)
        let frame = CGRect(x: (origin.x - visibleBounds.minX) * zoom, y: (origin.y - visibleBounds.minY) * zoom,
                           width: min(720, max(160, box.width * zoom)), height: max(30, box.height * zoom))
        let view = InlineTextView.make(mark.text, frame: frame, font: inlineFont(mark))
        view.alignment = Self.alignment(mark)
        view.setAccessibilityLabel(mark.kind == "callout" ? "Callout text" : "Type here")
        view.finish = { [weak self] save in self?.endInline(save: save) }
        view.resigned = { [weak self] in self?.endInline(save: true, refocus: false) }
        inlineMark = mark
        inlineIndex = index
        inlineView = view
        addSubview(view)
        window?.makeFirstResponder(view)
        view.selectAll(nil)
    }

    private func inlineFont(_ mark: Mark) -> NSFont {
        let size = min(72, max(11, mark.number("fontSize", default: 24) * zoom))
        var font = (mark.fields["fontFamily"] as? String).flatMap { NSFont(name: $0, size: size) } ?? .systemFont(ofSize: size)
        if mark.fields["bold"] as? Bool == true { font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
        if mark.fields["italic"] as? Bool == true { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
        return font
    }

    private static func alignment(_ mark: Mark) -> NSTextAlignment {
        switch (mark.fields["align"] as? String)?.lowercased() {
        case "center": .center
        case "right": .right
        default: .left
        }
    }

    var isEditingText: Bool { inlineView != nil }

    /// Keeps whatever is being typed, for actions that do not move the keyboard focus.
    /// Answers where the typed mark ended up.
    @discardableResult
    func commitInlineText() -> Int? { endInline(save: true) }

    @discardableResult
    private func endInline(save: Bool, refocus: Bool = true) -> Int? {
        guard let view = inlineView, let typed = inlineMark else { return nil }
        let index = inlineIndex
        inlineView = nil
        inlineMark = nil
        inlineIndex = nil
        view.finish = nil
        view.resigned = nil
        let text = view.string
        if refocus { window?.makeFirstResponder(self) }
        view.removeFromSuperview()
        guard save else { return nil }
        let blank = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        // Whatever removes or reorders marks commits first, so the index still names this one.
        let target = index
        if let target {
            guard project.marks.indices.contains(target), project.marks[target].kind == typed.kind else { return nil }
        } else if blank { return nil }
        // A text mark with nothing in it would be invisible. A callout keeps its bubble.
        if let target, blank, typed.kind != "callout" {
            let previous = project
            register(previous)
            project.marks.remove(at: target)
            selected.removeAll()
            refresh()
            selectionChanged?()
            return nil
        }
        var mark = target.map { project.marks[$0] } ?? typed
        mark.fields["text"] = blank ? "" : text
        Renderer.fitHeight(&mark)
        if let target {
            guard !NSDictionary(dictionary: mark.fields).isEqual(to: project.marks[target].fields) else { return target }
            register(project)
            project.marks[target] = mark
        } else {
            register(project)
            project.marks.append(mark)
        }
        refresh()
        selectionChanged?()
        return target ?? project.marks.count - 1
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseExited(with event: NSEvent) {
        scheduleRotationHide()
        if hoveredMarkIndex != nil || pointerLocation != nil {
            hoveredMarkIndex = nil
            pointerLocation = nil
            needsDisplay = true
        }
    }

    override func mouseMoved(with event: NSEvent) {
        if let inlineView, inlineView.frame.contains(convert(event.locationInWindow, from: nil)) { return }
        let p = location(event)
        pointerLocation = p
        let nextHover = selectsMarks ? markIndex(at: p) : nil
        if nextHover != hoveredMarkIndex || currentTool == .eraser || currentTool == .partialEraser || isEyedropperActive {
            hoveredMarkIndex = nextHover
            needsDisplay = true
        }
        updateRotationHover(at: p)
        cursor(at: p).set()
    }

    /// The pointer that tells what a drag here will do.
    func cursor(at p: CGPoint) -> NSCursor {
        if spaceDown || currentTool == .pan { return .openHand }
        if currentTool == .textSelect { return .iBeam }
        if currentTool == .crop {
            guard let crop = pendingCrop else { return .crosshair }
            if let handle = ResizeHandle.hit(p, in: crop, tolerance: 9 / zoom) { return handle.cursor }
            return crop.contains(p) ? .openHand : .crosshair
        }
        guard selectsMarks else { return .crosshair }
        if selected.count == 1, let index = selected.first {
            let mark = project.marks[index]
            if pointHandles(mark).contains(where: {
                let q = mark.points[$0].applying(mark.transform)
                return hypot(p.x - q.x, p.y - q.y) <= 8 / zoom
            }) { return .crosshair }
        }
        if rotationHit(p) { return .crosshair }
        if !resizeBounds.isNull, let frame = selectionFrame, let handle = frame.hit(p, zoom: zoom) {
            return handle.rotated(by: frame.angle).cursor
        }
        return markIndex(at: p) == nil ? .arrow : .openHand
    }

    func select(_ indices: IndexSet) {
        selected = indices
        needsDisplay = true
        selectionChanged?()
    }

    func canvasPoint(_ windowPoint: CGPoint) -> CGPoint {
        let p = convert(windowPoint, from: nil)
        return CGPoint(x: p.x / zoom + visibleBounds.minX, y: p.y / zoom + visibleBounds.minY)
    }

    var hasPickedText: Bool { !pickedText.isEmpty }
    var hasRecognizedText: Bool { !textWords.isEmpty }

    func copyPickedText() {
        guard !pickedText.isEmpty else { return }
        var text = ""
        for i in pickedText {
            if !text.isEmpty { text += wordNewlines.contains(i) ? "\n" : " " }
            text += textWords[i].text
        }
        clipboard.clearContents()
        clipboard.setString(text, forType: .string)
    }

    func selectAllText() {
        guard !textWords.isEmpty else { return }
        selectText(from: 0, to: textWords.count - 1)
    }

    private func drawGrip(at point: CGPoint, size: CGSize, shadow: (CGFloat, CGFloat), ring: CGFloat, opacity: CGFloat) {
        let rect = CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                          width: size.width, height: size.height)
        let radius = min(size.width, size.height) / 2
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        if let cg = NSGraphicsContext.current?.cgContext {
            cg.saveGState()
            cg.setShadow(offset: CGSize(width: 0, height: -shadow.0), blur: shadow.1,
                         color: NSColor.black.withAlphaComponent(opacity).cgColor)
            NSColor.white.setFill()
            path.fill()
            cg.restoreGState()
        }
        Self.selectionBlue.setStroke()
        path.lineWidth = ring
        path.stroke()
    }

    @inline(never) private func handle(_ point: CGPoint) {
        let d = Self.handleDiameterPx * SelectionFrame.gripScale(zoom: zoom)
        drawGrip(at: point, size: CGSize(width: d, height: d), shadow: (1, 3), ring: Self.gripRingWidth(zoom: zoom), opacity: 0.15)
    }

    @inline(never) private func secondaryHandle(_ point: CGPoint) {
        let d = Self.secondaryHandleDiameterPx * SelectionFrame.gripScale(zoom: zoom)
        drawGrip(at: point, size: CGSize(width: d, height: d), shadow: (1, 3), ring: Self.gripRingWidth(zoom: zoom), opacity: 0.15)
    }

    private func textRect(_ line: RecognizedLine) -> CGRect {
        line.bounds.applying(CGAffineTransform(scaleX: project.sourceBounds.width, y: project.sourceBounds.height))
    }

    private func recognizeLines() {
        textTask?.cancel()
        let image = project.source
        textWords = []
        wordNewlines.removeAll()
        pickedText.removeAll()
        textAnchor = nil
        textEnd = nil
        textTask = Task { [weak self] in
            let lines = await Task.detached { (try? TextRecognition.words(image)) ?? [] }.value
            guard !Task.isCancelled, let self else { return }
            for words in lines where !words.isEmpty {
                self.wordNewlines.formUnion(IndexSet(integer: self.textWords.count))
                self.textWords.append(contentsOf: words)
            }
            self.needsDisplay = true
        }
    }

    @inline(never) private func selectText(from a: Int, to b: Int) {
        textAnchor = a
        textEnd = b
        pickedText = IndexSet(min(a, b)...max(a, b))
        needsDisplay = true
    }

    @inline(never) private func location(_ event: NSEvent) -> CGPoint {
        let p = convert(event.locationInWindow, from: nil)
        return CGPoint(x: p.x / zoom + visibleBounds.minX, y: p.y / zoom + visibleBounds.minY)
    }

    private func snappedMove(_ delta: CGPoint, in original: Project) -> CGPoint {
        guard snaps else { return delta }
        let box = selected.reduce(CGRect.null) { $0.union(original.marks[$1].bounds) }
        let targets = [Renderer.canvasBounds(original)] + original.marks.indices
            .filter { !selected.contains($0) }.map { original.marks[$0].bounds }
        let result = EditorGeometry.snapMove(delta, bounds: box, to: targets, tolerance: 7 / zoom)
        snapGuides = result.guides
        return result.delta
    }

    @inline(never) private func snap(_ p: CGPoint) -> CGPoint {
        guard snaps else { return p }
        let bounds = [project.sourceBounds] + project.marks.indices.filter { !selected.contains($0) }.map { project.marks[$0].bounds }
        let point = EditorGeometry.snap(p, to: bounds.filter { !$0.isNull }, tolerance: 7 / zoom)
        snapGuides = (point.x == p.x ? nil : point.x, point.y == p.y ? nil : point.y)
        return point
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        commitInlineText()
        if currentTool == .textSelect { return textSelectionMenu() }
        guard currentTool != .crop, polygon.isEmpty else { return super.menu(for: event) }
        let p = location(event)
        let single = selectsMarks && selected.count == 1 ? selected.first : nil
        let nearby = single.map { vertexItems($0, at: p) } ?? []
        guard let hit = markIndex(at: p) ?? (nearby.isEmpty ? nil : single) else { return super.menu(for: event) }
        if !selectsMarks { currentTool = .select }
        let menu = markMenu(for: hit, at: p)
        let vertex = selected.count == 1 ? vertexItems(hit, at: p) : []
        for (offset, item) in vertex.enumerated() { menu.insertItem(item, at: offset) }
        if !vertex.isEmpty { menu.insertItem(.separator(), at: vertex.count) }
        return menu
    }

    private func vertexItems(_ index: Int, at point: CGPoint) -> [NSMenuItem] {
        let mark = project.marks[index]
        guard ["polygon", "polyline"].contains(mark.kind), !mark.isLocked else { return [] }
        let local = point.applying(mark.transform.inverted())
        let points = mark.points
        let menu = NSMenu()
        let tolerance = 8 / zoom
        if mark.kind == "polyline" {
            var nearest: (Int, CGFloat)?
            var distance = tolerance
            for (i, segment) in mark.curve.enumerated() {
                for step in 1..<32 {
                    let t = CGFloat(step) / 32
                    let point = segment.split(at: t).0.b
                    let delta = hypot(point.x - local.x, point.y - local.y)
                    if delta < distance { nearest = (i, t); distance = delta }
                }
            }
            if let (i, t) = nearest {
                menu.addItem(PropertyMenuItem(title: "Split Curve") { [weak self] in
                    var next = mark
                    var segments = mark.curve
                    let (left, right) = segments[i].split(at: t)
                    segments.replaceSubrange(i...i, with: [left, right])
                    var vertices = points
                    vertices.insert(left.b, at: i + 1)
                    next.fields["points"] = vertices.map(Mark.point)
                    next.setCurve(segments)
                    self?.registerCurrentMark(index, next, anchoredTo: points[0])
                })
            }
        } else if points.count > 3, let vertex = points.firstIndex(where: { hypot($0.x - local.x, $0.y - local.y) <= tolerance }) {
            menu.addItem(PropertyMenuItem(title: "Remove Vertex") { [weak self] in
                var updated = points
                updated.remove(at: vertex)
                self?.changePolygon(index, points: updated, anchor: points[vertex == 0 ? 1 : 0])
            })
        } else {
            for i in points.indices {
                let next = (i + 1) % points.count
                let a = points[i], b = points[next]
                let dx = b.x - a.x, dy = b.y - a.y
                let length = dx * dx + dy * dy
                guard length > 0 else { continue }
                let t = min(1, max(0, ((local.x - a.x) * dx + (local.y - a.y) * dy) / length))
                let anchor = CGPoint(x: a.x + dx * t, y: a.y + dy * t)
                guard hypot(anchor.x - local.x, anchor.y - local.y) <= tolerance else { continue }
                menu.addItem(PropertyMenuItem(title: "Add Vertex") { [weak self] in
                    var updated = points
                    updated.insert(anchor, at: i + 1)
                    self?.changePolygon(index, points: updated, anchor: a)
                })
                break
            }
        }
        let items = menu.items
        menu.removeAllItems()
        return items
    }

    private func changePolygon(_ index: Int, points: [CGPoint], anchor: CGPoint) {
        guard project.marks.indices.contains(index), project.marks[index].kind == "polygon" else { return }
        var mark = project.marks[index]
        mark.fields["points"] = points.map(Mark.point)
        registerCurrentMark(index, mark, anchoredTo: anchor)
    }

    @inline(never) private func registerCurrentMark(_ index: Int, _ next: Mark, anchoredTo anchor: CGPoint) {
        guard project.marks.indices.contains(index) else { return }
        register(project, keepingSelection: true)
        var mark = next
        let old = anchor.applying(project.marks[index].transform)
        let new = anchor.applying(mark.transform)
        mark.shift(old.x - new.x, old.y - new.y)
        project.marks[index] = mark
        refresh()
    }

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        contextMenuVisibilityChanged?(true)
    }

    override func didCloseMenu(_ menu: NSMenu, with event: NSEvent?) {
        super.didCloseMenu(menu, with: event)
        contextMenuVisibilityChanged?(false)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let p = location(event)
        if let completion = eyedropperCompletion {
            eyedropperCompletion = nil
            let picked = project.sourceBounds.contains(p)
                ? ScreenColor.sample(project.source, x: Int(p.x), y: Int(p.y))?.appKit : nil
            completion(picked)
            needsDisplay = true
            return
        }
        if spaceDown || currentTool == .pan { beginPan(event); return }
        if currentTool == .crop { beginCrop(at: p); return }
        if event.modifierFlags.contains(.option), !selectsMarks,
           currentTool != .pan, currentTool != .crop, currentTool != .textSelect,
           project.sourceBounds.contains(p), let sample = ScreenColor.sample(project.source, x: Int(p.x), y: Int(p.y)) {
            color = sample.appKit
            register(project)
            var swatches = project.documentFields["macSwatches"] as? [String] ?? []
            swatches.removeAll { $0 == sample.hex }
            swatches.insert(sample.hex, at: 0)
            project.documentFields["macSwatches"] = Array(swatches.prefix(8))
            selectionChanged?()
            needsDisplay = true
            return
        }
        if currentTool == .polygon || currentTool == .polyline {
            if event.clickCount > 1 { commitPolygon() }
            else { polygon.append(snap(p)); updatePolygon() }
            return
        }
        start = p
        snapGuides = (nil, nil)
        paths = [p]
        oldProject = project
        gestureChanged = false
        selectionGeometryChanged?()
        marquee = false
        resizeDrag = nil
        duplicatesOnDrag = false
        beforeDuplicate = nil
        rotatesSelection = false
        rotationSide = nil
        gestureFrame = nil
        dragBendsArrow = false
        dragVertex = nil
        dragTangent = nil
        let tolerance = 8 / zoom
        let hit = project.marks.lastIndex {
            (selectsMarks || !$0.isLocked) && $0.contains(p, tolerance: 3 / zoom)
        }
        switch currentTool {
        case .select, .lasso:
            let multiple = event.modifierFlags.contains(.shift)
            if event.clickCount == 2, let hit, ["text", "callout"].contains(project.marks[hit].kind),
               !project.marks[hit].isLocked {
                selected = IndexSet(integer: hit)
                oldProject = nil
                start = nil
                editInline(project.marks[hit], index: hit)
                return
            }
            if rotationHit(p), let frame = selectionFrame {
                let top = frame.rotationGrip(below: false, zoom: zoom)
                rotationSide = rotationGrip(frame).center != top.center
                gestureFrame = groupFrame ?? makeSelectionFrame(padded: false)
                rotatesSelection = true
            } else if selected.count == 1, let index = selected.first,
               let vertex = pointHandles(project.marks[index]).first(where: {
                   let q = project.marks[index].points[$0].applying(project.marks[index].transform)
                   return hypot(p.x - q.x, p.y - q.y) <= tolerance
               }) {
                dragVertex = vertex
            } else if selected.count == 1, let index = selected.first,
                      let tangent = tangentHit(project.marks[index], at: p, tolerance: tolerance) {
                dragTangent = tangent
            } else if selected.count == 1, let bend = selected.first.flatMap({ project.marks[$0].bend }),
               hypot(p.x - bend.x, p.y - bend.y) <= tolerance {
                dragBendsArrow = true
            } else if !resizeBounds.isNull, let frame = selectionFrame, let handle = frame.hit(p, zoom: zoom),
                      // Shift- or Command-clicking a neighbouring mark adds it, even beside a handle.
                      !(multiple && hit.map { !selected.contains($0) } == true) {
                if let frame = groupFrame ?? makeSelectionFrame(padded: false) {
                    resizeDrag = SelectionResize(frame: frame, handle: handle, press: p)
                    gestureFrame = frame
                }
            } else if let hit {
                duplicatesOnDrag = event.modifierFlags.contains(.option)
                let group = project.marks[hit].fields["macGroup"] as? String
                let indices = group.map { id in IndexSet(project.marks.indices.filter { project.marks[$0].fields["macGroup"] as? String == id }) } ?? IndexSet(integer: hit)
                if multiple {
                    if indices.isSubset(of: selected) { selected.subtract(indices) }
                    else { selected.formUnion(indices) }
                } else if !selected.contains(hit) { selected = indices }
                gestureFrame = groupFrame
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
            if !event.modifierFlags.contains(.shift) { textAnchor = nil; pickedText.removeAll() }
        default:
            selected.removeAll()
            if currentTool != .pen && currentTool != .highlighter { start = snap(p) }
        }
        needsDisplay = true
    }

    private func eraseInk(at p: CGPoint) {
        let radius = max(4, eraserSize / 2)
        project.marks = project.marks.flatMap { mark in
            guard !mark.isLocked else { return [mark] }
            if mark.kind != "freehand", mark.kind != "highlighter" {
                guard mark.contains(p, tolerance: radius) else { return [mark] }
                gestureChanged = true
                return []
            }
            let pieces = mark.erasingInk(at: p, radius: radius)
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
        if cropDrag != nil {
            _ = autoscroll(with: event)
            updateCrop(to: location(event))
            return
        }
        guard !pan(event), let start, var oldProject else { return }
        _ = autoscroll(with: event)
        let p = location(event)
        if duplicatesOnDrag, hypot(p.x - start.x, p.y - start.y) * zoom >= 3 {
            duplicatesOnDrag = false
            beforeDuplicate = project
            let copies = copiesOfSelection(offset: 0)
            let begin = project.marks.count
            project.marks += copies
            selected = IndexSet(begin..<project.marks.count)
            oldProject = project
            self.oldProject = project
        }
        if duplicatesOnDrag { return }
        let last = paths.last ?? start
        if currentTool != .lasso || hypot(p.x - last.x, p.y - last.y) * zoom >= 2 { paths.append(p) }
        switch currentTool {
        case .select where !marquee, .lasso where !marquee:
            guard !selected.contains(where: { project.marks[$0].isLocked }) else { return }
            if let tangent = dragTangent, let index = selected.first {
                var mark = oldProject.marks[index]
                var segments = mark.curve
                let target = p.applying(mark.transform.inverted())
                let fixed = segments[0].a
                let before = fixed.applying(mark.transform)
                if tangent.isMultiple(of: 2) { segments[tangent / 2].out = target }
                else { segments[tangent / 2].incoming = target }
                mark.setCurve(segments)
                let after = fixed.applying(mark.transform)
                mark.shift(before.x - after.x, before.y - after.y)
                project.marks[index] = mark
            } else if let vertex = dragVertex, let index = selected.first {
                var mark = oldProject.marks[index]
                var points = mark.points
                let fixed = mark.rect?.origin ?? points[vertex == 0 ? 1 : 0]
                let fixedPoint = fixed.applying(mark.transform)
                var target = snap(p)
                if event.modifierFlags.contains(.shift), Self.endpointKinds.contains(mark.kind) {
                    let other = points[vertex == 0 ? points.count - 1 : 0].applying(mark.transform)
                    target = ShapeConstraint.snapLine(from: other, to: target)
                }
                points[vertex] = target.applying(mark.transform.inverted())
                mark.fields["points"] = points.map(Mark.point)
                let shifted = fixed.applying(mark.transform)
                mark.shift(fixedPoint.x - shifted.x, fixedPoint.y - shifted.y)
                project.marks[index] = mark
            } else if rotatesSelection, let frame = gestureFrame {
                guard gestureChanged || hypot(p.x - start.x, p.y - start.y) * zoom >= 2 else { return }
                let center = frame.pivot
                let angle = atan2(p.x - center.x, center.y - p.y) - atan2(start.x - center.x, center.y - start.y)
                let target = frame.snappedAngle(frame.angle + angle,
                                                shift: event.modifierFlags.contains(.shift),
                                                free: event.modifierFlags.contains(.option))
                applyRotation(target, from: oldProject, frame: frame)
                showRotationPill()
            } else if let resizeDrag {
                let canFlip = selected.count == 1 && selected.first.map {
                    ["rectangle", "ellipse"].contains(oldProject.marks[$0].kind)
                } == true
                let edit = resizeDrag.edit(to: p, symmetric: event.modifierFlags.contains(.option),
                                           proportional: event.modifierFlags.contains(.shift), canFlip: canFlip)
                for index in selected {
                    var mark = oldProject.marks[index]
                    mark.resize(using: edit.transform, scale: edit.scale)
                    project.marks[index] = mark
                }
                if selected.count > 1 { groupFrame = edit.frame }
            } else if dragBendsArrow, let index = selected.first {
                var mark = oldProject.marks[index]
                if let first = mark.points.first, let last = mark.points.last {
                    let transform = mark.transform
                    let target = p.applying(transform.inverted())
                    let dx = last.x - first.x, dy = last.y - first.y
                    let distance = abs(dx * (first.y - target.y) - (first.x - target.x) * dy) / max(1, hypot(dx, dy))
                    let curved = distance > 3 / zoom
                    let control = CGPoint(x: (8 * target.x - first.x - last.x) / 6,
                                          y: (8 * target.y - first.y - last.y) / 6)
                    let isLine = mark.kind == "line"
                    mark.fields["type"] = isLine ? "line" : (curved ? "curvedArrow" : "arrow")
                    mark.fields["macBendThroughMidpoint"] = curved ? true : nil
                    mark.fields["mid"] = isLine && curved ? Mark.point(control) : nil
                    mark.fields["points"] = (isLine || !curved ? [first, last] : [first, control, last]).map(Mark.point)
                    let before = first.applying(transform), after = first.applying(mark.transform)
                    mark.shift(before.x - after.x, before.y - after.y)
                    project.marks[index] = mark
                }
            } else {
                let proposed = CGPoint(x: p.x - start.x, y: p.y - start.y)
                let offset = snappedMove(proposed, in: oldProject)
                for index in selected {
                    var moved = oldProject.marks[index]
                    moved.shift(offset.x, offset.y)
                    project.marks[index] = moved
                }
                if var frame = gestureFrame {
                    frame.pivot.x += offset.x
                    frame.pivot.y += offset.y
                    groupFrame = frame
                }
            }
            gestureChanged = !selected.isEmpty
            invalidateMovedText(from: oldProject)
        case .eraser:
            if let hit = project.marks.lastIndex(where: { !$0.isLocked && $0.contains(p, tolerance: 3 / zoom) }) {
                project.marks.remove(at: hit)
                gestureChanged = true
            }
        case .partialEraser:
            let count = max(1, Int(ceil(hypot(p.x - last.x, p.y - last.y) * zoom / 6)))
            for index in 1...count {
                let t = CGFloat(index) / CGFloat(count)
                eraseInk(at: CGPoint(x: last.x + (p.x - last.x) * t, y: last.y + (p.y - last.y) * t))
            }
        case .select, .lasso, .textSelect, .pan, .crop: break
        default:
            draft = makeMark(start, currentTool == .pen || currentTool == .highlighter ? p : snap(p),
                             preview: true, constrain: event.modifierFlags.contains(.shift))
        }
        needsDisplay = true
    }

    private func cropRect(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        let selection = EditorGeometry.area(a, b).integral.intersection(project.sourceBounds)
        guard !selection.isEmpty, let cropRatio else { return selection }
        let crop = AspectPreset.crop(selection, ratio: cropRatio)
        let x = ceil(crop.minX), y = ceil(crop.minY)
        return CGRect(x: x, y: y, width: max(0, floor(crop.maxX) - x),
                      height: max(0, floor(crop.maxY) - y))
    }

    @inline(never) private func applyCrop(_ rect: CGRect) throws -> Bool {
        guard !rect.isEmpty, rect != project.sourceBounds else { return false }
        // Marks cut through or left outside both ask first, as on Windows.
        var retained = project.marks
        let crossesArtwork = retained.contains { !$0.bounds.isNull && !rect.contains($0.bounds) }
        let image: CGImage
        if crossesArtwork {
            guard confirmFlattenedCrop() else { return false }
            image = try Renderer.flattened(project, frame: rect)
            retained.removeAll()
            project.images.removeAll()
            project.backdrop = nil
        } else {
            guard let cropped = project.source.cropping(to: rect) else { return false }
            image = cropped
            for index in retained.indices { retained[index].shift(-rect.minX, -rect.minY) }
        }
        project.source = image
        project.marks = retained
        selected.removeAll()
        return true
    }

    override func mouseUp(with event: NSEvent) {
        if panStart != nil { panStart = nil; panMouse = nil; return }
        if cropDrag != nil {
            cropDrag = nil
            if let crop = pendingCrop, crop.width < 2 || crop.height < 2 { pendingCrop = nil }
            snapGuides = (nil, nil)
            needsDisplay = true
            cropChanged?()
            return
        }
        guard let start, let previous = oldProject else { return }
        let end = location(event)
        var textToEdit: Mark?
        switch currentTool {
        case .select where marquee, .lasso where marquee:
            let trail = paths + [end]
            let loop = currentTool == .lasso ? EditorGeometry.lassoPath(trail) : nil
            let crossing = EditorGeometry.lassoCrosses(trail, zoom: zoom)
            let area = EditorGeometry.area(start, end)
            let hits = project.marks.indices.filter { index in
                let mark = project.marks[index]
                if let loop { return trail.count >= 3 && EditorGeometry.lassoHits(loop, mark, crossing: crossing) }
                let bounds = mark.bounds
                return end.x >= start.x ? area.contains(bounds) : area.intersects(bounds)
            }
            let groups = Set(hits.compactMap { project.marks[$0].fields["macGroup"] as? String })
            selected.formUnion(IndexSet(hits))
            selected.formUnion(IndexSet(project.marks.indices.filter { index in
                (project.marks[index].fields["macGroup"] as? String).map(groups.contains) ?? false
            }))
        case .textSelect:
            let click = hypot(start.x - end.x, start.y - end.y) * zoom < 2
            let area = EditorGeometry.area(start, end).insetBy(dx: -1 / zoom, dy: -1 / zoom)
            let hits = textWords.indices.filter { index in
                let box = textRect(textWords[index])
                return click ? box.contains(end) : box.intersects(area)
            }
            if let first = hits.first, let last = hits.last {
                let reverse = textRect(textWords[first]).contains(end) && hits.count > 1 ||
                    end.y < textRect(textWords[first]).midY - textRect(textWords[first]).height / 2
                selectText(from: textAnchor ?? (reverse ? last : first), to: reverse ? first : last)
            }
        case .select, .lasso, .pan, .eraser, .partialEraser, .polygon, .polyline, .crop: break
        default:
            if let mark = makeMark(start, currentTool == .pen || currentTool == .highlighter ? end : snap(end),
                                   preview: false, constrain: event.modifierFlags.contains(.shift)) {
                if mark.kind == "text" || mark.kind == "callout" { textToEdit = mark }
                else {
                    project.marks.append(mark)
                    if mark.kind == "redact" { selected = IndexSet(integer: project.marks.count - 1) }
                    gestureChanged = true
                }
            }
        }
        if gestureChanged {
            if project.marks.count < previous.marks.count { renumberAfterRemoval(previous) }
            register(beforeDuplicate ?? previous, keepingSelection: resizeDrag != nil || rotatesSelection || groupFrame != nil,
                     frame: gestureFrame)
        }
        beforeDuplicate = nil
        duplicatesOnDrag = false
        resizeDrag = nil
        let rotationClick = rotatesSelection && !gestureChanged
        if rotatesSelection { scheduleRotationHide() }
        rotatesSelection = false
        gestureFrame = nil
        rotationSide = nil
        self.start = nil
        snapGuides = (nil, nil)
        paths = []
        oldProject = nil
        draft = nil
        panStart = nil
        panMouse = nil
        marquee = false
        refresh()
        selectionChanged?()
        if rotationClick { showRotationPill(focus: true) }
        if let textToEdit { editInline(textToEdit) }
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

    static func defaultStroke(for tool: EditorTool) -> Int {
        switch tool {
        case .highlighter: 20
        case .arrow, .line: 2
        case .step: 34
        default: 4
        }
    }

    private func makeMark(_ a: CGPoint, _ b: CGPoint, preview: Bool, constrain: Bool) -> Mark? {
        var fields = styleFields
        fields["color"] = Renderer.hex(color)
        if currentTool != .step {
            fields["thickness"] = fields["thickness"] ?? Self.defaultStroke(for: currentTool)
        }
        var b = b
        if constrain {
            switch currentTool {
            case .rectangle, .ellipse, .cloud: b = ShapeConstraint.square(from: a, to: b)
            case .line, .arrow: b = ShapeConstraint.snapLine(from: a, to: b)
            default: break
            }
        }
        var rect = EditorGeometry.area(a, b)
        switch currentTool {
        case .select, .lasso, .pan, .eraser, .crop, .textSelect, .partialEraser, .polygon, .polyline: return nil
        case .pen, .highlighter:
            fields["type"] = currentTool == .pen ? "freehand" : "highlighter"
            fields["points"] = (paths + [b]).map(Mark.point)
            if currentTool == .pen && !smoothPencil { fields["smooth"] = false }
            if currentTool == .highlighter {
                fields["color"] = Renderer.hex(color.withAlphaComponent(0.38))
                fields["thickness"] = styleFields["thickness"] ?? 20
            }
        case .line, .arrow:
            guard hypot(a.x - b.x, a.y - b.y) > 1 else { return nil }
            fields["type"] = currentTool == .line ? "line" : "arrow"
            fields["points"] = (currentTool == .arrow && inverseArrow ? [b, a] : [a, b]).map(Mark.point)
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
        case .step:
            fields["type"] = "step"
            fields["thickness"] = defaultCounterSize
            fields["macStepSize"] = nil
            fields["points"] = (hypot(a.x - b.x, a.y - b.y) > 5 ? [a, b] : [a]).map(Mark.point)
            let series = counterSeries
            series.apply(to: &fields, index: project.marks.count { CounterSeries.matches($0, id: series.id) })
            fields["createdAt"] = Int64(Date().timeIntervalSince1970 * 1_000)
            if hypot(a.x - b.x, a.y - b.y) > 5 {
                let radius = defaultCounterSize / 2
                fields["pointerAngle"] = atan2(b.y - a.y - radius, b.x - a.x - radius) * 180 / .pi
            }
        default:
            guard rect.width >= 1, rect.height >= 1 else { return nil }
            fields["type"] = currentTool == .cloud ? "rectangle" : currentTool.rawValue.lowercased()
            fields["rect"] = Mark.rectangle(rect)
            if currentTool == .cloud { fields["lineStyle"] = "cloud" }
            if currentTool == .magnifier {
                fields["points"] = [Mark.point(a)]
                fields["zoom"] = 2.5
            }
            if currentTool == .redact {
                let area = rect.integral.intersection(project.sourceBounds)
                guard !area.isEmpty else { return nil }
                var mark = Mark(fields: ["type": "redact", "rect": Mark.rectangle(area),
                                         "blurRadius": blurRadius, "pixelateSize": pixelateSize])
                mark.setConceal(concealMode)
                mark.fields["seed"] = Int.random(in: 0..<1_000_000)
                return mark
            }
        }
        return Mark(fields: fields)
    }

    func addImage(_ image: CGImage, origin: CGPoint? = nil) {
        let old = project
        let origin = origin ?? CGPoint(x: project.sourceBounds.width, y: 0)
        guard let index = (0..<1024).first(where: { project.images[$0] == nil }) else { return }
        project.images[index] = image
        project.marks.append(Mark(fields: ["type": "image", "image": index,
                                          "rect": [origin.x, origin.y, CGFloat(image.width), CGFloat(image.height)]]))
        register(old)
        refresh()
    }

    func insertEmoji(_ text: String) {
        guard !text.isEmpty else { return }
        let mark = Mark(fields: ["type": "emoji", "text": text, "points": [[20, 20]], "fontSize": 32])
        register(project)
        project.marks.append(mark)
        selected = IndexSet(integer: project.marks.count - 1)
        currentTool = .select
        refresh()
        selectionChanged?()
    }

    func addCapture(_ image: CGImage, expand: Bool) throws {
        guard expand else {
            let x = max(0, (project.source.width - image.width) / 2)
            let y = max(0, (project.source.height - image.height) / 2)
            addImage(image, origin: CGPoint(x: x, y: y))
            return
        }
        let source = project.source
        let width = source.width + image.width, height = max(source.height, image.height)
        guard let context = Images.context(width, height) else { throw WinShotError.message("The combined capture is too large.") }
        context.draw(source, in: CGRect(x: 0, y: height - source.height, width: source.width, height: source.height))
        context.draw(image, in: CGRect(x: source.width, y: height - image.height, width: image.width, height: image.height))
        guard let combined = context.makeImage() else { throw WinShotError.message("Could not combine the captures.") }
        register(project)
        project.source = combined
        refresh()
    }

    static let annotationType = NSPasteboard.PasteboardType("com.kalvoe.winshotx.annotations")

    func copyAnnotations(to pasteboard: NSPasteboard, cut: Bool = false) -> Bool {
        let indices = selected.filter { !cut || !project.marks[$0].isLocked }
        guard !indices.isEmpty else { return false }
        let marks = indices.map { project.marks[$0] }
        let ids = Set(marks.compactMap { $0.fields["image"] as? Int })
        let images = project.images.filter { ids.contains($0.key) }
        guard let pixel = Images.context(1, 1)?.makeImage(),
              let data = try? Project(source: pixel, marks: marks, images: images).makeRustProject().save() else { return false }
        pasteboard.clearContents()
        guard pasteboard.setData(data, forType: Self.annotationType) else { return false }
        if cut { deleteSelection() }
        return true
    }

    func paste(from pasteboard: NSPasteboard) {
        if let data = pasteboard.data(forType: Self.annotationType) {
            guard let incoming = try? Project.readArchive(data), !incoming.marks.isEmpty else { return }
            var next = project
            var imageMap: [Int: Int] = [:]
            for (id, image) in incoming.images {
                guard let available = (0..<1024).first(where: { next.images[$0] == nil }) else { return }
                imageMap[id] = available
                next.images[available] = image
            }
            var groups: [String: String] = [:]
            for var mark in incoming.marks {
                if let id = mark.fields["image"] as? Int {
                    guard let mapped = imageMap[id] else { return }
                    mark.fields["image"] = mapped
                }
                if let group = mark.fields["macGroup"] as? String {
                    let mapped = groups[group] ?? UUID().uuidString
                    groups[group] = mapped
                    mark.fields["macGroup"] = mapped
                }
                if mark.textOnly { mark.textRects = nil }
                mark.shift(12, 12)
                next.marks.append(mark)
            }
            register(project)
            let first = project.marks.count
            project = next
            selected = IndexSet(first..<project.marks.count)
        } else if let image = Images.clipboard(from: pasteboard) {
            addImage(image, origin: .zero)
        } else if let string = pasteboard.string(forType: .string), !string.isEmpty {
            register(project)
            project.marks.append(Mark(fields: ["type": "text", "text": string,
                                              "rect": [12, 12, max(100, project.source.width - 24), 110],
                                              "fontSize": 24, "color": Renderer.hex(color)]))
            selected = IndexSet(integer: project.marks.count - 1)
        }
        refresh()
        selectionChanged?()
    }

    func duplicateSelection() {
        guard !selected.isEmpty else { return }
        register(project)
        let copies = copiesOfSelection(offset: 12)
        let begin = project.marks.count
        project.marks += copies
        selected = IndexSet(begin..<project.marks.count)
        refresh()
        selectionChanged?()
    }

    private func copiesOfSelection(offset shift: CGFloat) -> [Mark] {
        selected.map { index in
            var mark = project.marks[index]
            mark.shift(shift, shift)
            if mark.textOnly { mark.textRects = nil }
            mark.fields.removeValue(forKey: "macGroup")
            if mark.kind == "step", let id = mark.fields["seriesId"] as? String {
                let series = CounterSeries.existing(in: project.marks).first { $0.id == id }
                let offset = project.marks.count { CounterSeries.matches($0, id: id) }
                    + selected.prefix(while: { $0 < index }).count { CounterSeries.matches(project.marks[$0], id: id) }
                series?.apply(to: &mark.fields, index: offset)
                mark.fields["createdAt"] = Int64(Date().timeIntervalSince1970 * 1_000)
            }
            return mark
        }
    }

    func deleteSelection() {
        commitInlineText()
        let unlocked = selected.filter { !project.marks[$0].isLocked }
        guard !unlocked.isEmpty else { return }
        let previous = project
        register(previous)
        for index in unlocked.reversed() { project.marks.remove(at: index) }
        renumberAfterRemoval(previous)
        selected.removeAll()
        refresh()
        selectionChanged?()
    }

    func setCounterSeries(_ series: CounterSeries) {
        if let existing = CounterSeries.existing(in: project.marks).first(where: { $0.id == series.id }),
           existing.start != series.start || existing.format != series.format {
            register(project)
            series.renumber(&project.marks)
        }
        activeSeries = series
        currentTool = .step
        needsDisplay = true
    }

    func deleteCounterSeries(_ id: String) {
        commitInlineText()
        guard project.marks.contains(where: { CounterSeries.matches($0, id: id) }) else { return }
        register(project)
        project.marks.removeAll { CounterSeries.matches($0, id: id) }
        if activeSeries.id == id { activeSeries = CounterSeries() }
        selected.removeAll()
        refresh()
    }

    private func renumberAfterRemoval(_ previous: Project) {
        for series in CounterSeries.existing(in: previous.marks) {
            let oldCount = previous.marks.count { CounterSeries.matches($0, id: series.id) }
            let newCount = project.marks.count { CounterSeries.matches($0, id: series.id) }
            if newCount < oldCount { series.renumber(&project.marks) }
        }
    }

    func setBackdrop(_ backdrop: [String: Any]?) {
        let old = project
        project.backdrop = backdrop
        register(old)
        refresh()
    }

    func applyBackdrop(from next: Project) {
        register(project)
        let wallpaper = (next.backdrop?["wallpaper"] as? Int).flatMap { next.images[$0] }
        project.applyBackdrop(next.backdrop, wallpaper: wallpaper)
        refresh()
    }

    /// Recolors what is selected or being typed, and drops any separate text color
    /// that would hide the change.
    func recolor(_ next: NSColor) {
        color = next
        styleFields["fontColor"] = nil
        if isEditingText || !selected.isEmpty { setStyle(["color": Renderer.hex(next), "fontColor": NSNull()]) }
    }

    func setCounterSize(_ diameter: CGFloat) {
        let clamped = max(12, min(512, diameter))
        defaultCounterSize = clamped
        let targets = selected.filter {
            project.marks.indices.contains($0) && project.marks[$0].kind == "step" && !project.marks[$0].isLocked
        }
        guard !targets.isEmpty else { return }
        register(project, keepingSelection: true)
        for index in targets { project.marks[index].counterSize = clamped }
        refresh()
    }

    @inline(never) func setStyle(_ fields: [String: Any], text: String = "") {
        var targets = selected
        // While text is being typed, the controls are aimed at it.
        if var typed = inlineMark, let view = inlineView {
            typed.fields.merge(fields) { _, new in new }
            for (key, value) in fields where value is NSNull { typed.fields[key] = nil }
            inlineMark = typed
            view.font = inlineFont(typed)
            view.alignment = Self.alignment(typed)
            targets = inlineIndex.map { IndexSet(integer: $0) } ?? []
        }
        if targets.isEmpty {
            var remaining = fields
            if let stepSize = (remaining.removeValue(forKey: "macStepSize") as? NSNumber)?.doubleValue {
                defaultCounterSize = max(12, min(512, CGFloat(stepSize)))
            }
            if currentTool == .step,
               let diameter = (remaining.removeValue(forKey: "thickness") as? NSNumber)?.doubleValue {
                defaultCounterSize = max(12, min(512, CGFloat(diameter)))
            }
            styleFields.merge(remaining) { _, new in new }
            for (key, value) in remaining where value is NSNull { styleFields[key] = nil }
            return
        }
        register(project)
        let resizesText = !Set(["fontSize", "fontFamily", "bold", "italic"]).isDisjoint(with: fields.keys)
        for index in targets where project.marks.indices.contains(index)
            && !project.marks[index].isLocked {
            let isText = ["text", "callout", "emoji"].contains(project.marks[index].kind)
            project.marks[index].fields.merge(fields) { _, new in new }
            for (key, value) in fields where value is NSNull { project.marks[index].fields[key] = nil }
            if project.marks[index].kind == "step",
               fields["thickness"] != nil || fields["macStepSize"] != nil {
                project.marks[index].counterSize = project.marks[index].counterSize
            }
            if isText && !text.isEmpty { project.marks[index].fields["text"] = text }
            if isText && resizesText && project.marks[index].rect != nil { Renderer.fitHeight(&project.marks[index]) }
        }
        refresh()
    }

    func toggleLock() {
        guard !selected.isEmpty else { return }
        let lock = !selected.allSatisfy { project.marks[$0].isLocked }
        register(project)
        for index in selected { project.marks[index].isLocked = lock }
        needsDisplay = true
        selectionChanged?()
    }

    func groupSelection(clear: Bool = false) {
        guard selected.count >= (clear ? 1 : 2) else { return }
        register(project)
        let group = UUID().uuidString
        for index in selected { project.marks[index].fields["macGroup"] = clear ? nil : group }
        needsDisplay = true
    }

    func arrangeSelection(front: Bool, toEdge: Bool = true) {
        commitInlineText()
        guard !selected.isEmpty else { return }
        if !toEdge {
            var order = Array(project.marks.indices)
            let direction = front ? 1 : -1
            let indices = front ? Array(selected.reversed()) : Array(selected)
            for index in indices {
                let neighbor = index + direction
                guard order.indices.contains(neighbor), !selected.contains(order[neighbor]) else { continue }
                order.swapAt(index, neighbor)
            }
            guard order != Array(project.marks.indices) else { return }
            register(project)
            project.marks = order.map { project.marks[$0] }
            selected = IndexSet(order.indices.filter { selected.contains(order[$0]) })
            needsDisplay = true
            return
        }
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
            guard !selected.contains(where: { project.marks[$0].isLocked }) else { return }
            let bounds = selectionBounds
            switch edit {
            case let .resize(size):
                guard size.width > 0, size.height > 0, size.width <= 32_768, size.height <= 32_768 else {
                    throw WinShotError.message("Choose a size from 1 to 32,768 pixels.")
                }
                let previous = project
                register(previous)
                scaleSelection(previous, anchor: bounds.origin, x: size.width / bounds.width, y: size.height / bounds.height)
                invalidateMovedText(from: previous)
                refresh()
                return
            case let .rotation(delta):
                if let frame = groupFrame ?? makeSelectionFrame(padded: false) {
                    register(project, keepingSelection: true, frame: frame)
                    applyRotation(SelectionFrame.wrap(frame.angle + delta), from: changed, frame: frame)
                    invalidateMovedText(from: changed)
                    refresh()
                    return
                }
            case .flip:
                let transform = edit.affine(in: bounds, at: CGPoint(x: bounds.midX, y: bounds.midY))
                for index in selected { changed.marks[index].reorient(edit, transform: transform) }
            }
        }
        let previous = project
        register(previous)
        project = changed
        if !selected.isEmpty { invalidateMovedText(from: previous) }
        refresh()
    }

    private func register(_ project: Project, keepingSelection: Bool = false, frame: SelectionFrame? = nil) {
        let selection = keepingSelection ? selected : nil
        let savedFrame = keepingSelection ? frame ?? groupFrame : nil
        let needsGroup = !changes.isUndoing && !changes.isRedoing
        if needsGroup { changes.beginUndoGrouping() }
        changes.registerUndo(withTarget: self) { owner in owner.restore(project, selection: selection, frame: savedFrame) }
        if needsGroup { changes.endUndoGrouping() }
    }

    private func restore(_ snapshot: Project, selection: IndexSet?, frame: SelectionFrame?) {
        register(project, keepingSelection: selection != nil)
        let fillChanged = Renderer.canvasFillMode(for: project) != Renderer.canvasFillMode(for: snapshot)
            || Renderer.customCanvasFillHex(for: project) != Renderer.customCanvasFillHex(for: snapshot)
        project = snapshot
        if fillChanged { canvasSizeChanged?(Renderer.canvasBounds(project).size) }
        selected = IndexSet((selection ?? []).filter { snapshot.marks.indices.contains($0) })
        groupFrame = selected.count > 1 ? frame : nil
        if currentTool == .textSelect { recognizeLines() }
        if pendingCrop != nil { cancelCrop() }
        refresh()
        selectionChanged?()
    }

    func setCanvasFillMode(_ mode: CanvasFillMode, customHex: String?) {
        let currentMode = Renderer.canvasFillMode(for: project)
        let currentHex = Renderer.customCanvasFillHex(for: project)
        guard currentMode != mode || (customHex.map { $0 != currentHex } ?? false) else { return }
        register(project, keepingSelection: true)
        project.documentFields["macCanvasFillMode"] = mode.rawValue
        if let customHex { project.documentFields["macCanvasFillCustom"] = customHex }
        refresh()
    }

    var hasChanges: Bool { changes.canUndo }
    func undoChange() { commitInlineText(); changes.undo() }
    func redoChange() { commitInlineText(); changes.redo() }

    private var viewportCenter: CGPoint {
        let viewport = enclosingScrollView?.contentView.bounds ?? bounds
        return CGPoint(x: viewport.midX, y: viewport.midY)
    }

    func changeZoom(by factor: CGFloat) { setZoom(zoom * factor, at: viewportCenter) }
    func setZoomPercent(_ percent: Double) { setZoom(percent / 100, at: viewportCenter) }

    func fitZoom(axis: Int = 0) {
        fitZoom(mode: axis == 1 ? .fitWidth : axis == 2 ? .fitHeight : .fit)
    }

    func fitZoom(mode: ZoomMode) {
        guard mode != .manual, let scroller = enclosingScrollView else { return }
        let clip = scroller.contentView
        let viewport = clip.bounds.size
        guard viewport.width >= 1, viewport.height >= 1 else { return }
        let fit = Renderer.canvasBounds(project)
        let width = max(1, viewport.width - 40) / fit.width
        let height = viewport.height / (fit.height + 32)
        zoomMode = mode
        zoom = min(2, mode == .fitWidth ? width : mode == .fitHeight ? height : min(width, height))
        refresh()
        clip.scroll(to: CGPoint(x: (fit.midX - visibleBounds.minX) * zoom - viewport.width / 2,
                                y: (fit.midY - visibleBounds.minY) * zoom - viewport.height / 2))
        scroller.reflectScrolledClipView(clip)
        zoomChanged?(zoom)
    }

    func setZoom(_ newZoom: CGFloat, at local: CGPoint) {
        let point = CGPoint(x: local.x / zoom + visibleBounds.minX, y: local.y / zoom + visibleBounds.minY)
        let clip = enclosingScrollView?.contentView
        let offset = CGPoint(x: local.x - (clip?.bounds.minX ?? 0), y: local.y - (clip?.bounds.minY ?? 0))
        zoomMode = .manual
        zoom = min(8, max(0.05, newZoom))
        zoomChanged?(zoom)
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
        if event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command, key == "/" {
            showShortcuts?()
        } else if !event.modifierFlags.intersection([.command, .control]).isEmpty {
            switch key.lowercased() {
            case "z": event.modifierFlags.contains(.shift) ? redoChange() : undoChange()
            case "y": redoChange()
            case "0": setZoom(1, at: center)
            case "1", "2", "3": fitZoom(axis: (Int(key) ?? 1) - 1)
            case "+", "=": setZoom(zoom * 1.25, at: center)
            case "-": setZoom(zoom / 1.25, at: center)
            case "a" where currentTool == .textSelect && !textWords.isEmpty:
                selectAllText()
            case "c" where currentTool == .textSelect:
                copyPickedText()
            case "[", "{", "]", "}":
                arrangeSelection(front: key == "]" || key == "}",
                                 toEdge: key == "{" || key == "}" || event.modifierFlags.contains(.shift))
                selectionChanged?()
            case "c":
                if !copyAnnotations(to: clipboard) { copyImage?() }
            case "x": _ = copyAnnotations(to: clipboard, cut: true)
            case "v": paste(from: clipboard)
            case "s": event.modifierFlags.contains(.shift) ? saveImage?() : saveProject?()
            case "g": groupSelection(clear: event.modifierFlags.contains(.shift))
            case "d" where !selected.isEmpty:
                duplicateSelection()
            default: super.keyDown(with: event)
            }
        } else if event.keyCode == 49 {
            spaceDown = true
        } else if (event.keyCode == 36 || event.keyCode == 76) && pendingCrop != nil {
            applyPendingCrop()
        } else if event.keyCode == 36 && !polygon.isEmpty {
            commitPolygon()
        } else if event.keyCode == 53 && isEyedropperActive {
            let done = eyedropperCompletion
            eyedropperCompletion = nil
            done?(nil)
            needsDisplay = true
        } else if event.keyCode == 53 && pendingCrop != nil {
            cancelCrop()
        } else if event.keyCode == 53 {
            polygon.removeAll()
            draft = nil
            selected.removeAll()
            pickedText.removeAll()
            textAnchor = nil
            textEnd = nil
            needsDisplay = true
            selectionChanged?()
        } else if event.keyCode == 51 || event.keyCode == 117 {
            deleteSelection()
        } else if [123, 124].contains(event.keyCode), currentTool == .textSelect, !textWords.isEmpty {
            let step = event.keyCode == 123 ? -1 : 1
            let next = min(textWords.count - 1, max(0, (textEnd ?? -1) + step))
            selectText(from: event.modifierFlags.contains(.shift) ? textAnchor ?? next : next, to: next)
        } else if (123...126).contains(event.keyCode), !selected.isEmpty {
            let previous = project
            register(previous)
            let amount: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
            let delta: [(CGFloat, CGFloat)] = [(-amount, 0), (amount, 0), (0, amount), (0, -amount)]
            for index in selected where !project.marks[index].isLocked {
                project.marks[index].shift(delta[Int(event.keyCode) - 123].0, delta[Int(event.keyCode) - 123].1)
            }
            invalidateMovedText(from: previous)
            refresh()
        } else if key == "S", !event.modifierFlags.contains(.option) {
            snaps.toggle()
        } else if key == "b", event.modifierFlags.intersection([.shift, .option, .command, .control]).isEmpty {
            openBackground?()
        } else if key == "i", event.modifierFlags.intersection([.shift, .option, .command, .control]).isEmpty {
            openAddImage?()
        } else if let tool = shortcuts.tool(for: (event.modifierFlags.contains(.option) ? "⌥" : "") + key) {
            currentTool = tool
        } else if key.lowercased() == "b", !event.modifierFlags.intersection([.shift, .option]).isEmpty {
            currentTool = .redact
            let erase = event.modifierFlags.contains(.option)
            let text = event.modifierFlags.contains(.shift)
            setConcealMode(erase ? (text ? .eraseText : .erase) : (text ? .blurText : .blur))
        } else { super.keyDown(with: event) }
    }
}
