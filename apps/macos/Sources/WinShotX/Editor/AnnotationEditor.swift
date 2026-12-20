import AppKit
import UniformTypeIdentifiers

enum EditorTool: String, CaseIterable {
    case select = "Select", pan = "Pan", pen = "Pen", highlighter = "Highlighter", eraser = "Eraser"
    case rectangle = "Rectangle", ellipse = "Ellipse", line = "Line", arrow = "Arrow", cloud = "Revision Cloud"
    case text = "Text", callout = "Callout", step = "Step Counter", spotlight = "Spotlight", magnifier = "Magnifier"
    case crop = "Crop", redact = "Redact"

    var key: String? {
        switch self {
        case .select: return "v"
        case .pan: return "m"
        case .pen: return "p"
        case .highlighter: return "h"
        case .eraser: return "e"
        case .rectangle: return "r"
        case .ellipse: return "o"
        case .line: return "l"
        case .arrow: return "a"
        case .text: return "t"
        case .callout: return "q"
        case .step: return "c"
        case .crop: return "C"
        case .magnifier: return "M"
        case .redact: return "x"
        default: return nil
        }
    }
}

@MainActor
final class AnnotationEditor: NSWindowController {
    private let canvas: EditorCanvas
    private let tool = NSPopUpButton()
    private var projectURL: URL?
    private let report: (Error) -> Void

    init(project: Project, url: URL? = nil, pin: @escaping (CGImage) -> Void, report: @escaping (Error) -> Void) {
        canvas = EditorCanvas(project: project)
        self.projectURL = url
        self.report = report
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 650),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = url?.lastPathComponent ?? "WinShot X — Annotate"
        window.minSize = CGSize(width: 680, height: 380)
        window.isReleasedWhenClosed = false
        let scroller = NSScrollView()
        scroller.hasHorizontalScroller = true
        scroller.hasVerticalScroller = true
        scroller.autohidesScrollers = true
        scroller.documentView = canvas
        let controls = NSStackView()
        controls.spacing = 8
        tool.addItems(withTitles: EditorTool.allCases.map(\.rawValue))
        tool.target = self
        tool.action = #selector(pickTool)
        controls.addArrangedSubview(tool)
        canvas.toolChanged = { [weak self] in self?.tool.selectItem(withTitle: $0.rawValue) }

        let well = NSColorWell()
        well.color = .systemRed
        well.target = self
        well.action = #selector(pickColor(_:))
        controls.addArrangedSubview(well)
        for (title, action) in [("Undo", #selector(undo)), ("Redo", #selector(redo)),
                                ("Add Image", #selector(addImage)), ("Background", #selector(background)),
                                ("Save Project", #selector(saveProject)), ("Export PNG", #selector(exportPNG)), ("Copy", #selector(copyImage))] {
            controls.addArrangedSubview(NSButton(title: title, target: self, action: action))
        }
        self.pin = pin
        controls.addArrangedSubview(NSButton(title: "Pin", target: self, action: #selector(pinImage)))
        let root = NSStackView(views: [controls, scroller])
        root.orientation = .vertical
        root.spacing = 8
        root.alignment = .leading
        root.edgeInsets = NSEdgeInsets(top: 9, left: 9, bottom: 9, right: 9)
        window.contentView = root
        scroller.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -18).isActive = true
        window.center()
        canvas.refresh()
        window.makeFirstResponder(canvas)
    }

    required init?(coder: NSCoder) { nil }
    private var pin: ((CGImage) -> Void)?

    @objc private func pickTool() {
        canvas.currentTool = EditorTool.allCases[tool.indexOfSelectedItem]
        window?.makeFirstResponder(canvas)
    }
    @objc private func pickColor(_ sender: NSColorWell) { canvas.color = sender.color }
    @objc private func undo() { canvas.undoChange() }
    @objc private func redo() { canvas.redoChange() }

    @objc private func addImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            guard let image = Images.decode(try Data(contentsOf: url)) else { throw WinShotError.message("Could not open this image.") }
            canvas.addImage(image)
        } catch { report(error) }
    }

    @objc private func background() {
        let alert = NSAlert()
        alert.messageText = "Background"
        let padding = NSTextField(string: String(canvas.project.backdrop?["padding"] as? Int ?? 48))
        let start = NSColorWell()
        start.color = Renderer.color(canvas.project.backdrop?["start"] as? String, fallback: .systemIndigo)
        let end = NSColorWell()
        end.color = Renderer.color(canvas.project.backdrop?["end"] as? String, fallback: .systemBlue)
        let ratio = NSPopUpButton()
        ratio.addItems(withTitles: ["Fit content"] + AspectPreset.all.map(\.title))
        let shadow = NSButton(checkboxWithTitle: "Shadow", target: nil, action: nil)
        shadow.state = canvas.project.backdrop?["shadow"] as? Bool == false ? .off : .on
        let stack = NSStackView(views: [NSTextField(labelWithString: "Padding (pixels)"), padding, start, end, ratio, shadow])
        stack.orientation = .vertical
        stack.frame = CGRect(x: 0, y: 0, width: 220, height: 154)
        alert.accessoryView = stack
        alert.addButton(withTitle: "Apply")
        alert.addButton(withTitle: "Remove Background")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            var fields: [String: Any] = ["padding": max(0, min(512, padding.integerValue)),
                                           "start": Renderer.hex(start.color), "end": Renderer.hex(end.color)]
            fields["shadow"] = shadow.state == .on
            if ratio.indexOfSelectedItem > 0 { fields["ratio"] = AspectPreset.all[ratio.indexOfSelectedItem - 1].ratio }
            canvas.setBackdrop(fields)
        case .alertSecondButtonReturn: canvas.setBackdrop(nil)
        default: break
        }
    }

    @objc private func saveProject() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "winshot") ?? .data]
        panel.nameFieldStringValue = projectURL?.lastPathComponent ?? "Capture.winshot"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try canvas.project.write(to: url); projectURL = url; window?.title = url.lastPathComponent }
        catch { report(error) }
    }

    @objc private func exportPNG() {
        let alert = NSAlert()
        alert.messageText = "Export Flattened PNG?"
        alert.informativeText = "The exported PNG merges the source and annotations. Save a WinShot project if you need to edit the layers again."
        alert.addButton(withTitle: "Export PNG")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "Capture.png"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try Images.png(Renderer.flattened(canvas.project)).write(to: url, options: .atomic) }
        catch { report(error) }
    }

    @objc private func copyImage() {
        do { try Images.copy(Renderer.flattened(canvas.project)) } catch { report(error) }
    }

    @objc private func pinImage() {
        do { pin?(try Renderer.flattened(canvas.project)) } catch { report(error) }
    }
}

@MainActor
private final class EditorCanvas: NSView {
    private(set) var project: Project
    private let changes = UndoManager()
    private var selected: Int?
    private var oldProject: Project?
    private var start: CGPoint?
    private var paths: [CGPoint] = []
    private var draft: Mark?
    private var panStart: CGPoint?
    private var dragBendsArrow = false
    private var zoom: CGFloat = 1
    private let margin: CGFloat = 96
    private var visibleBounds: CGRect = .zero
    var color: NSColor = .systemRed
    var toolChanged: ((EditorTool) -> Void)?
    var currentTool: EditorTool = .select { didSet { toolChanged?(currentTool); needsDisplay = true } }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var undoManager: UndoManager? { changes }

    init(project: Project) {
        self.project = project
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    func refresh() {
        visibleBounds = Renderer.canvasBounds(project).insetBy(dx: -margin, dy: -margin)
        setFrameSize(CGSize(width: visibleBounds.width * zoom, height: visibleBounds.height * zoom))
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
        if let selected, project.marks.indices.contains(selected) {
            NSColor.controlAccentColor.setStroke()
            let path = NSBezierPath(rect: project.marks[selected].bounds)
            path.lineWidth = 1 / zoom
            path.setLineDash([4, 3], count: 2, phase: 0)
            path.stroke()
        }
        if currentTool == .crop, let start, let last = paths.last {
            NSColor.white.setStroke()
            NSBezierPath(rect: area(start, last)).stroke()
        }
    }

    private func location(_ event: NSEvent) -> CGPoint {
        let p = convert(event.locationInWindow, from: nil)
        return CGPoint(x: p.x / zoom + visibleBounds.minX, y: p.y / zoom + visibleBounds.minY)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let p = location(event)
        start = p
        paths = [p]
        oldProject = project
        dragBendsArrow = false
        if currentTool == .pan { panStart = enclosingScrollView?.contentView.bounds.origin; return }
        if currentTool == .select || currentTool == .eraser {
            selected = project.marks.lastIndex { $0.bounds.contains(p) }
            if currentTool == .eraser, let selected {
                project.marks.remove(at: selected)
                self.selected = nil
            } else if event.modifierFlags.contains(.option), let selected {
                dragBendsArrow = ["arrow", "curvedArrow"].contains(project.marks[selected].kind)
            }
        }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start else { return }
        let p = location(event)
        if let panStart, let scroller = enclosingScrollView {
            let delta = CGPoint(x: (p.x - start.x) * zoom, y: (p.y - start.y) * zoom)
            scroller.contentView.scroll(to: CGPoint(x: panStart.x - delta.x, y: panStart.y - delta.y))
            scroller.reflectScrolledClipView(scroller.contentView)
            return
        }
        paths.append(p)
        if currentTool == .select, let selected, let original = oldProject?.marks[selected] {
            var mark = original
            if dragBendsArrow, let first = mark.points.first, let last = mark.points.last {
                mark.fields["type"] = "curvedArrow"
                mark.fields["points"] = [first, CGPoint(x: p.x - mark.dx, y: p.y - mark.dy), last].map(Mark.point)
            } else { mark.shift(p.x - start.x, p.y - start.y) }
            project.marks[selected] = mark
        } else {
            draft = makeMark(start, p, preview: true)
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard let start, let previous = oldProject else { return }
        let end = location(event)
        var changed = false
        switch currentTool {
        case .pan: break
        case .select: changed = selected != nil && paths.count > 1
        case .eraser: changed = project.marks.count != previous.marks.count
        case .crop:
            let rect = area(start, end).integral.intersection(project.sourceBounds)
            if !rect.isEmpty, let image = project.source.cropping(to: rect) {
                project.source = image
                for index in project.marks.indices { project.marks[index].shift(-rect.minX, -rect.minY) }
                changed = true
            }
        default:
            if let mark = makeMark(start, end, preview: false) { project.marks.append(mark); changed = true }
        }
        if changed { register(previous) }
        self.start = nil
        oldProject = nil
        draft = nil
        panStart = nil
        refresh()
    }

    private func area(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
    }

    private func makeMark(_ a: CGPoint, _ b: CGPoint, preview: Bool) -> Mark? {
        var fields: [String: Any] = ["color": Renderer.hex(color), "thickness": 4, "tx": 0, "ty": 0]
        var rect = area(a, b)
        switch currentTool {
        case .select, .pan, .eraser, .crop: return nil
        case .pen, .highlighter:
            fields["type"] = currentTool == .pen ? "freehand" : "highlighter"
            fields["points"] = (paths + [b]).map(Mark.point)
            if currentTool == .highlighter {
                fields["color"] = Renderer.hex(color.withAlphaComponent(0.38))
                fields["thickness"] = 20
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
                fields["points"] = [Mark.point(a)]
                rect = rect.offsetBy(dx: 18, dy: 16)
            }
            fields["rect"] = Mark.rectangle(rect)
            fields["fontSize"] = 24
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
            fields["points"] = [Mark.point(a)]
            fields["number"] = project.marks.filter { $0.kind == "step" }.count + 1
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
                alert.informativeText = "An editable mark keeps the original pixels in a project. Apply to Source to replace those pixels. Undo can restore them until this editor closes."
                let styles = NSPopUpButton(frame: CGRect(x: 0, y: 0, width: 220, height: 28))
                styles.addItems(withTitles: ["BlackOut", "Pixelate", "SmoothBlur"])
                alert.accessoryView = styles
                alert.addButton(withTitle: "Keep Editable")
                alert.addButton(withTitle: "Apply to Source")
                alert.addButton(withTitle: "Cancel")
                let response = alert.runModal()
                guard response != .alertThirdButtonReturn else { return nil }
                fields["style"] = styles.titleOfSelectedItem
                if response == .alertSecondButtonReturn {
                    var base = Project(source: project.source)
                    base.marks = [Mark(fields: fields)]
                    let frame = Renderer.canvasBounds(base)
                    if let result = try? Renderer.flattened(base),
                       let image = result.cropping(to: project.sourceBounds.offsetBy(dx: -frame.minX, dy: -frame.minY)) {
                        project.source = image
                        register(oldProject ?? base)
                    }
                    return nil
                }
            }
        }
        return Mark(fields: fields)
    }

    func addImage(_ image: CGImage) {
        let old = project
        let index = (project.images.keys.max() ?? -1) + 1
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

    private func register(_ project: Project) {
        changes.registerUndo(withTarget: self) { owner in owner.restore(project) }
    }

    private func restore(_ snapshot: Project) {
        register(project)
        project = snapshot
        selected = nil
        refresh()
    }

    func undoChange() { changes.undo() }
    func redoChange() { changes.redo() }

    override func keyDown(with event: NSEvent) {
        let key = event.charactersIgnoringModifiers ?? ""
        if event.modifierFlags.contains(.command) || event.modifierFlags.contains(.control) {
            switch key.lowercased() {
            case "z": event.modifierFlags.contains(.shift) ? redoChange() : undoChange()
            case "y": redoChange()
            case "0": zoom = 1; refresh()
            case "+", "=": zoom = min(4, zoom * 1.25); refresh()
            case "-": zoom = max(0.1, zoom / 1.25); refresh()
            default: super.keyDown(with: event)
            }
        } else if event.keyCode == 51 || event.keyCode == 117 {
            if let selected {
                register(project)
                project.marks.remove(at: selected)
                self.selected = nil
                refresh()
            }
        } else if let tool = EditorTool.allCases.first(where: { $0.key == key }) {
            currentTool = tool
        } else { super.keyDown(with: event) }
    }
}
