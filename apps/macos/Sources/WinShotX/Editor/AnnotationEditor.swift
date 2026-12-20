import WinShotCoreBridge
import AppKit
import UniformTypeIdentifiers
import WinShotStartup

enum EditorTool: String, CaseIterable {
    case select = "Select", lasso = "Lasso Select", pan = "Pan", pen = "Pen", highlighter = "Highlighter", eraser = "Eraser"
    case textSelect = "Text Select", partialEraser = "Partial Eraser", polygon = "Polygon", polyline = "Polyline"
    case rectangle = "Rectangle", ellipse = "Ellipse", line = "Line", arrow = "Arrow", cloud = "Revision Cloud"
    case text = "Text", callout = "Callout", step = "Step Counter", spotlight = "Spotlight", magnifier = "Magnifier"
    case crop = "Crop", redact = "Redact"

    var key: String? {
        switch self {
        case .select: return "v"
        case .lasso: return "⌥v"
        case .pan: return "m"
        case .pen: return "p"
        case .highlighter: return "h"
        case .eraser: return "e"
        case .partialEraser: return "E"
        case .textSelect: return "V"
        case .polygon: return "g"
        case .polyline: return "k"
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
final class AnnotationEditor: NSWindowController, NSMenuDelegate {
    private static let toolbarHeight: CGFloat = 82
    private var hasToolbar = false
    private let canvas: EditorCanvas
    private lazy var tool = NSPopUpButton()
    private lazy var properties = NSStackView()
    private var projectURL: URL?
    private let report: (Error) -> Void

    static func makeWindow(url: URL? = nil, profile: EditorProfile? = nil) -> NSWindow {
        profile?.mark("window_begin")
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 650),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = url?.lastPathComponent ?? "WinShot X — Annotate"
        window.minSize = CGSize(width: 680, height: 380)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.center()
        profile?.mark("window_created")
        return window
    }

    init(project: Project, url: URL? = nil, window: NSWindow, profile: EditorProfile? = nil,
         pin: @escaping (CGImage) -> Void, report: @escaping (Error) -> Void) {
        profile?.mark("canvas_begin")
        canvas = EditorCanvas(project: project)
        projectURL = url
        self.report = report
        super.init(window: window)
        let root = window.contentView!
        let inset: CGFloat = 10
        let scroller = NSScrollView(frame: CGRect(x: inset, y: inset, width: root.bounds.width - 2 * inset,
                                                  height: root.bounds.height - inset - Self.toolbarHeight))
        scroller.autoresizingMask = [.width, .height]
        scroller.contentView = CenteredEditorClip(frame: scroller.bounds)
        scroller.drawsBackground = false
        scroller.scrollerStyle = .overlay
        scroller.hasHorizontalScroller = true
        scroller.hasVerticalScroller = true
        scroller.autohidesScrollers = true
        self.pin = pin
        root.addSubview(scroller)
        canvas.refresh()
        scroller.documentView = canvas
        window.makeFirstResponder(canvas)
        canvas.showShortcuts = { [weak self] in self?.shortcuts() }
        profile?.mark("canvas_ready")
        canvas.firstDraw = { [weak self] in
            profile?.mark("image_drawn")
            if let profile {
                DispatchQueue.main.async { profile.mark("display_turn_end") }
            }
            // Leave the first display pass free of toolbar and inspector construction.
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(17)) {
                defer { profile?.finish() }
                profile?.mark("toolbar_begin")
                self?.installToolbar()
                profile?.mark("toolbar_end")
            }
        }
    }

    func installToolbar() {
        guard !hasToolbar, let root = window?.contentView else { return }
        hasToolbar = true
        let controls = makeControls()
        let height = Self.toolbarHeight
        let bar = NSVisualEffectView(frame: CGRect(x: 0, y: root.bounds.height - height,
                                                  width: root.bounds.width, height: height))
        bar.material = .titlebar
        bar.blendingMode = .withinWindow
        bar.autoresizingMask = [.minYMargin, .width]
        let line = NSBox(frame: CGRect(x: 0, y: 0, width: bar.bounds.width, height: 1))
        line.boxType = .separator
        line.autoresizingMask = [.width]
        controls.frame = CGRect(x: 14, y: 44, width: controls.fittingSize.width, height: 30)
        properties.frame = CGRect(x: 14, y: 7, width: bar.bounds.width - 28, height: 30)
        properties.autoresizingMask = [.width]
        bar.addSubview(line)
        bar.addSubview(controls)
        bar.addSubview(properties)
        root.addSubview(bar)
        refreshProperties()
    }

    private func makeControls() -> NSStackView {
        let controls = NSStackView()
        controls.spacing = 8
        tool.addItems(withTitles: EditorTool.allCases.map(\.rawValue))
        tool.target = self
        tool.action = #selector(pickTool)
        tool.selectItem(withTitle: canvas.currentTool.rawValue)
        canvas.toolChanged = { [weak self] tool in
            self?.tool.selectItem(withTitle: tool.rawValue)
            self?.refreshProperties()
        }
        canvas.selectionChanged = { [weak self] in self?.refreshProperties() }
        controls.addArrangedSubview(tool)
        let well = NSColorWell(style: .minimal)
        well.color = canvas.color
        well.target = self
        well.action = #selector(pickColor(_:))
        controls.addArrangedSubview(well)
        for (title, symbol, action) in [("Undo", "arrow.uturn.backward", #selector(undo)),
                                        ("Redo", "arrow.uturn.forward", #selector(redo)),
                                        ("Add Image", "photo.badge.plus", #selector(addImage)),
                                        ("Save Project", "square.and.arrow.down", #selector(saveProject)),
                                        ("Copy", "document.on.document", #selector(copyImage))] {
            let button = NSButton(title: title, target: self, action: action)
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            button.imagePosition = title == "Undo" || title == "Redo" ? .imageOnly : .imageLeading
            button.setAccessibilityLabel(title)
            button.toolTip = title
            controls.addArrangedSubview(button)
        }
        let actions = NSPopUpButton(frame: .zero, pullsDown: true)
        let commands = NSMenu()
        commands.addItem(withTitle: "Actions", action: nil, keyEquivalent: "")
        commands.delegate = self
        actions.menu = commands
        controls.addArrangedSubview(actions)
        return controls
    }

    func menuNeedsUpdate(_ commands: NSMenu) {
        guard commands.items.count == 1 else { return }
        for (title, action) in [("Background…", #selector(background)), ("Export Image…", #selector(exportPNG)),
                                ("Irreversible Sanitized Export…", #selector(exportSanitized)),
                                ("Before/After GIF…", #selector(exportGIF)), ("Pin", #selector(pinImage)),
                                ("Snap to Edges", #selector(toggleSnap)), ("Ruler", #selector(toggleRuler)),
                                ("Crop Aspect…", #selector(cropAspect)), ("Counter Series…", #selector(counterSeries)),
                                ("Annotation Style…", #selector(annotationStyle)), ("Lock or Unlock", #selector(toggleLock)),
                                ("Rotate Right", #selector(rotateRight)), ("Flip Horizontally", #selector(flipHorizontal)),
                                ("Flip Vertically", #selector(flipVertical)), ("Resize…", #selector(resize)),
                                ("Group", #selector(group)), ("Ungroup", #selector(ungroup)),
                                ("Bring to Front", #selector(front)), ("Send to Back", #selector(back)),
                                ("Keyboard Shortcuts…", #selector(shortcuts))] {
            commands.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
    }

    required init?(coder: NSCoder) { nil }
    private var pin: ((CGImage) -> Void)?

    @objc private func shortcuts() {
        let tools = EditorTool.allCases
        let choice = NSPopUpButton()
        choice.addItems(withTitles: tools.map(\.rawValue))
        let input = NSTextField(string: "")
        input.placeholderString = "New shortcut for selected tool"
        let entries = tools.map { "\($0.rawValue)   \(EditorShortcuts.display(canvas.shortcuts.key(for: $0)))" }
        let half = (entries.count + 1) / 2
        let left = NSTextField(labelWithString: entries.prefix(half).joined(separator: "\n"))
        let right = NSTextField(labelWithString: entries.dropFirst(half).joined(separator: "\n"))
        let table = NSStackView(views: [left, right])
        table.spacing = 24
        let controls = NSStackView(views: [choice, input])
        let info = NSTextField(labelWithString: "⌘/ Shortcuts   ⌘Z Undo   ⇧⌘Z Redo   Space Pan   ⇧S Snap")
        let stack = NSStackView(views: [table, info, controls])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.frame = CGRect(x: 0, y: 0, width: 460, height: stack.fittingSize.height)
        let alert = NSAlert()
        alert.messageText = "Keyboard Shortcuts"
        alert.informativeText = "Enter a letter or digit. Use uppercase for Shift and prefix with ⌥ for Option. Leave blank to clear."
        alert.accessoryView = stack
        alert.addButton(withTitle: "Save Shortcut")
        alert.addButton(withTitle: "Done")
        alert.addButton(withTitle: "Restore Defaults")
        do {
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                var shortcuts = canvas.shortcuts
                try shortcuts.set(input.stringValue, for: tools[choice.indexOfSelectedItem])
                canvas.shortcuts = shortcuts
            case .alertThirdButtonReturn:
                canvas.shortcuts = EditorShortcuts()
            default: return
            }
        } catch { report(error) }
        window?.makeFirstResponder(canvas)
    }

    @objc private func pickTool() {
        canvas.currentTool = EditorTool.allCases[tool.indexOfSelectedItem]
        window?.makeFirstResponder(canvas)
    }
    @objc private func pickColor(_ sender: NSColorWell) { applyColor(sender.color) }

    private func applyColor(_ color: NSColor) {
        canvas.color = color
        if !canvas.selected.isEmpty { canvas.setStyle(["color": Renderer.hex(color)]) }
    }

    private func refreshProperties() {
        for view in properties.arrangedSubviews { properties.removeArrangedSubview(view); view.removeFromSuperview() }
        properties.spacing = 5
        properties.alignment = .centerY
        let mark = canvas.selected.first.map { canvas.project.marks[$0] }
        let fields = mark?.fields ?? canvas.styleFields
        let kind = mark?.kind ?? canvas.currentTool.rawValue.lowercased()
        func menu(_ label: String, items: [(String, Any)], select: (Any) -> Bool, change: @escaping (Any) -> Void) {
            let popup = NSPopUpButton(frame: .zero, pullsDown: true)
            popup.addItem(withTitle: label)
            popup.setAccessibilityLabel(label)
            for (title, value) in items {
                let item = PropertyMenuItem(title: title) { change(value) }
                item.state = select(value) ? .on : .off
                popup.menu?.addItem(item)
            }
            properties.addArrangedSubview(popup)
        }
        func numbers(_ label: String, key: String, default fallback: Int, values: [Int], suffix: String = "") {
            let current = (fields[key] as? NSNumber)?.intValue ?? fallback
            menu("\(label) \(current)\(suffix)", items: values.map { ("\($0)\(suffix)", $0) },
                 select: { ($0 as? Int) == current }) { [weak self] value in
                self?.canvas.setStyle([key: value])
                self?.refreshProperties()
            }
        }
        func options(_ label: String, key: String, choices: [(String, String)]) {
            let current = fields[key] as? String ?? choices.first?.1
            menu(label, items: choices.map { ($0.0, $0.1) }, select: { ($0 as? String) == current }) { [weak self] in
                self?.canvas.setStyle([key: $0])
                self?.refreshProperties()
            }
        }
        if ["select", "lasso select", "pan", "text select", "crop", "eraser", "partial eraser"].contains(kind), mark == nil { return }
        if kind == "redact" {
            options("Redaction", key: "style", choices: [("Black Out", "BlackOut"), ("Blur", "BlurSmooth"), ("Mosaic", "Pixelate")])
            numbers("Strength", key: "strength", default: 50, values: [10, 25, 50, 75, 100], suffix: "%")
            return
        }
        for (name, color) in [("Red", NSColor.systemRed), ("Orange", .systemOrange), ("Green", .systemGreen),
                              ("Blue", .systemBlue), ("White", .white), ("Black", .black)] {
            let button = ActionButton("") { [weak self] in self?.applyColor(color) }
            button.image = NSImage(size: CGSize(width: 13, height: 13), flipped: false) { rect in
                color.setFill()
                NSBezierPath(ovalIn: rect).fill()
                NSColor.separatorColor.setStroke()
                NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5)).stroke()
                return true
            }
            button.setAccessibilityLabel(name)
            button.toolTip = name
            properties.addArrangedSubview(button)
        }
        if ["text", "callout"].contains(kind) {
            numbers("Font", key: "fontSize", default: 24, values: [12, 16, 20, 24, 32, 48, 64])
        } else {
            numbers("Stroke", key: "thickness", default: kind == "highlighter" ? 20 : 4, values: [1, 2, 4, 8, 12, 20, 32])
        }
        let opacity = Int(((fields["macOpacity"] as? NSNumber)?.doubleValue ?? 1) * 100)
        menu("Opacity \(opacity)%", items: [15, 30, 50, 75, 100].map { ("\($0)%", $0) },
             select: { ($0 as? Int) == opacity }) { [weak self] value in
            guard let percent = value as? Int else { return }
            self?.canvas.setStyle(["macOpacity": Double(percent) / 100])
            self?.refreshProperties()
        }
        if ["arrow", "curvedArrow"].contains(kind) {
            options("Arrowhead", key: "head", choices: [("Solid Triangle", "solidTriangle"), ("Open V", "vShape"),
                    ("Open Triangle", "openTriangle"), ("Circle", "openCircle"), ("Bar", "horizontalLine"), ("None", "none")])
        }
        if kind == "step" || kind == "step counter" {
            menu("Counter", items: CounterFormat.allCases.map { ($0.rawValue, $0) },
                 select: { ($0 as? CounterFormat) == self.canvas.counterSeries.format }) { [weak self] value in
                if let format = value as? CounterFormat { self?.canvas.setCounterFormat(format) }
            }
        }
    }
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
        let corner = NSTextField(string: String(canvas.project.backdrop?["radius"] as? Int ?? 14))
        let ratio = NSPopUpButton()
        ratio.addItems(withTitles: ["Fit content"] + AspectPreset.all.map(\.title))
        if let current = canvas.project.backdrop?["ratio"] as? Double,
           let index = AspectPreset.all.firstIndex(where: { $0.ratio == current }) { ratio.selectItem(at: index + 1) }
        let shadow = NSButton(checkboxWithTitle: "Shadow", target: nil, action: nil)
        shadow.state = canvas.project.backdrop?["shadow"] as? Bool == false ? .off : .on
        let stack = NSStackView(views: [NSTextField(labelWithString: "Padding (pixels)"), padding, NSTextField(labelWithString: "Corner radius (pixels)"), corner, start, end, ratio, shadow])
        stack.orientation = .vertical
        stack.frame = CGRect(x: 0, y: 0, width: 220, height: 208)
        alert.accessoryView = stack
        alert.addButton(withTitle: "Apply")
        alert.addButton(withTitle: "Remove Background")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            var fields: [String: Any] = ["padding": max(0, min(512, padding.integerValue)),
                                           "start": Renderer.hex(start.color), "end": Renderer.hex(end.color)]
            fields["shadow"] = shadow.state == .on
            fields["radius"] = max(0, min(512, corner.integerValue))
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
        alert.messageText = "Export Flattened Image?"
        alert.informativeText = "The exported image merges the source and annotations. Save a WinShot project if you need to edit the layers again."
        alert.addButton(withTitle: "Export")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png, .webP]
        panel.nameFieldStringValue = "Capture.png"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let image = try Renderer.flattened(canvas.project)
            let data = try url.pathExtension.lowercased() == "webp" ? RustCore.encodeWebP(image) : Images.png(image)
            try data.write(to: url, options: .atomic)
        }
        catch { report(error) }
    }

    @objc private func exportSanitized() {
        let alert = NSAlert()
        alert.messageText = "Irreversible Sanitized Export"
        alert.informativeText = "This image replaces all redactions with solid black, including blur and pixelate. It contains only flattened pixels."
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png, .webP]
        panel.nameFieldStringValue = "Sanitized Capture.png"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try url.pathExtension.lowercased() == "webp" ?
                RustCore.encodeWebP(Renderer.flattened(canvas.project, sanitized: true)) : Renderer.sanitizedPNG(canvas.project)
            try data.write(to: url, options: .atomic)
        }
        catch { report(error) }
    }

    @objc private func exportGIF() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.gif]
        panel.nameFieldStringValue = "Before and After.gif"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try Renderer.beforeAfterGIF(canvas.project).write(to: url, options: .atomic) }
        catch { report(error) }
    }

    @objc private func toggleSnap() { canvas.snaps.toggle() }
    @objc private func toggleRuler() { canvas.showsRulers.toggle() }
    @objc private func counterSeries() {
        var series = CounterSeries.existing(in: canvas.project.marks)
        let active = canvas.counterSeries
        if !series.contains(where: { $0.id == active.id }) { series.append(active) }
        let selectedID = canvas.selected.first.flatMap { index in
            let mark = canvas.project.marks[index]
            return mark.kind == "step" ? mark.fields["seriesId"] as? String : nil
        }
        let seriesPicker = NSPopUpButton()
        for entry in series {
            let count = canvas.project.marks.count { CounterSeries.matches($0, id: entry.id) }
            seriesPicker.addItem(withTitle: "Count \(seriesPicker.numberOfItems + 1) · \(count) pins")
        }
        seriesPicker.selectItem(at: series.firstIndex { $0.id == (selectedID ?? active.id) } ?? 0)
        series.append(CounterSeries())
        seriesPicker.addItem(withTitle: "New Series")
        let format = NSPopUpButton()
        format.addItems(withTitles: CounterFormat.allCases.map(\.rawValue))
        let start = NSTextField()
        let options = NSGridView(views: [
            [NSTextField(labelWithString: "Series"), seriesPicker],
            [NSTextField(labelWithString: "Format"), format],
            [NSTextField(labelWithString: "Start at"), start]
        ])
        start.widthAnchor.constraint(greaterThanOrEqualToConstant: 90).isActive = true
        options.frame.size = options.fittingSize
        let pickerTarget = CounterSeriesPickerTarget {
            let value = series[seriesPicker.indexOfSelectedItem]
            start.integerValue = value.start
            format.selectItem(withTitle: value.format.rawValue)
        }
        seriesPicker.target = pickerTarget
        seriesPicker.action = #selector(CounterSeriesPickerTarget.update)
        pickerTarget.update()
        let alert = NSAlert()
        alert.messageText = "Counter Series"
        alert.accessoryView = options
        alert.addButton(withTitle: "Use Series")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Delete Series")
        let action = withExtendedLifetime(pickerTarget) { alert.runModal() }
        var value = series[seriesPicker.indexOfSelectedItem]
        switch action {
        case .alertFirstButtonReturn:
            guard let number = Int(start.stringValue), (1...999_000).contains(number) else {
                report(WinShotError.message("Enter a start index from 1 to 999,000."))
                return
            }
            value.start = number
            value.format = CounterFormat.allCases[format.indexOfSelectedItem]
            canvas.setCounterSeries(value)
        case .alertThirdButtonReturn:
            canvas.deleteCounterSeries(value.id)
        default: break
        }
        window?.makeFirstResponder(canvas)
    }
    @objc private func toggleLock() { canvas.toggleLock() }

    @objc private func annotationStyle() {
        let values = canvas.selected.first.map { canvas.project.marks[$0].fields } ?? canvas.styleFields
        let alert = NSAlert()
        alert.messageText = "Annotation Style"
        let thickness = NSTextField(string: String(describing: values["thickness"] ?? 4))
        let opacity = NSTextField(string: String(Int((values["macOpacity"] as? Double ?? 1) * 100)))
        let size = NSTextField(string: String(describing: values["fontSize"] ?? 24))
        let text = NSTextField(string: values["text"] as? String ?? "")
        let borders = ["solid", "dashed", "dotted", "longDash", "dashDot", "cloud"]
        let border = NSPopUpButton()
        border.addItems(withTitles: ["Solid", "Dashed", "Dotted", "Long Dash", "Dash Dot", "Cloud"])
        border.selectItem(at: borders.firstIndex(of: values["lineStyle"] as? String ?? "") ?? 0)
        let heads = ["solidTriangle", "vShape", "openTriangle", "openCircle", "horizontalLine", "none"]
        let head = NSPopUpButton()
        head.addItems(withTitles: ["Solid Triangle", "Open V", "Open Triangle", "Circle", "Bar", "None"])
        head.selectItem(at: heads.firstIndex(of: values["head"] as? String ?? "") ?? 0)
        let fills = ["None", "Quarter", "Solid"]
        let fill = NSPopUpButton()
        fill.addItems(withTitles: fills)
        fill.selectItem(at: fills.firstIndex(of: values["fill"] as? String ?? "") ?? 0)
        let smooth = NSButton(checkboxWithTitle: "Curve polyline segments", target: nil, action: nil)
        smooth.state = values["polylineCurved"] as? Bool == true ? .on : .off
        let stack = NSGridView(views: [
            [NSTextField(labelWithString: "Stroke width"), thickness],
            [NSTextField(labelWithString: "Opacity (%)"), opacity],
            [NSTextField(labelWithString: "Line style"), border],
            [NSTextField(labelWithString: "Arrowhead"), head],
            [NSTextField(labelWithString: "Shape fill"), fill],
            [NSTextField(labelWithString: "Font size"), size],
            [NSTextField(labelWithString: "Text or caption"), text],
            [NSView(), smooth]
        ])
        stack.frame = CGRect(x: 0, y: 0, width: 340, height: 235)
        alert.accessoryView = stack
        alert.addButton(withTitle: "Apply")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        canvas.setStyle([
            "thickness": min(256, max(0.5, thickness.doubleValue)),
            "macOpacity": min(1, max(0.01, opacity.doubleValue / 100)),
            "lineStyle": borders[border.indexOfSelectedItem], "head": heads[head.indexOfSelectedItem],
            "fill": fills[fill.indexOfSelectedItem], "fontSize": min(512, max(4, size.doubleValue)),
            "polylineCurved": smooth.state == .on
        ], text: text.stringValue)
    }
    @objc private func group() { canvas.groupSelection() }
    @objc private func ungroup() { canvas.groupSelection(clear: true) }
    @objc private func front() { canvas.arrangeSelection(front: true) }
    @objc private func back() { canvas.arrangeSelection(front: false) }
    @objc private func rotateRight() { transform(.rotation(.pi / 2)) }
    @objc private func flipHorizontal() { transform(.flip(horizontal: true)) }
    @objc private func flipVertical() { transform(.flip(horizontal: false)) }

    private func transform(_ edit: CanvasTransform) {
        do { try canvas.transformSelection(edit) }
        catch { report(error) }
    }

    @objc private func resize() {
        let alert = NSAlert()
        alert.messageText = "Resize in Pixels"
        let bounds = canvas.selectionBounds.isNull ? canvas.project.sourceBounds : canvas.selectionBounds
        let width = NSTextField(string: String(Int(bounds.width.rounded())))
        width.placeholderString = "Width"
        let height = NSTextField(string: String(Int(bounds.height.rounded())))
        height.placeholderString = "Height"
        let inputs = NSStackView(views: [NSTextField(labelWithString: "Width"), width, NSTextField(labelWithString: "Height"), height])
        inputs.frame = CGRect(x: 0, y: 0, width: 310, height: 28)
        alert.accessoryView = inputs
        alert.addButton(withTitle: "Resize")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        transform(.resize(CGSize(width: width.integerValue, height: height.integerValue)))
    }

    @objc private func cropAspect() {
        let alert = NSAlert()
        alert.messageText = "Crop Aspect"
        let ratios = NSPopUpButton(frame: CGRect(x: 0, y: 0, width: 175, height: 28))
        ratios.addItems(withTitles: ["Freeform"] + AspectPreset.all.map(\.title))
        if let ratio = canvas.cropRatio, let index = AspectPreset.all.firstIndex(where: { $0.ratio == ratio }) {
            ratios.selectItem(at: index + 1)
        }
        alert.accessoryView = ratios
        alert.addButton(withTitle: "Set Aspect")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        canvas.cropRatio = ratios.indexOfSelectedItem == 0 ? nil : AspectPreset.all[ratios.indexOfSelectedItem - 1].ratio
        canvas.currentTool = .crop
        window?.makeFirstResponder(canvas)
    }

    @objc private func copyImage() {
        do { try Images.copy(Renderer.flattened(canvas.project)) } catch { report(error) }
    }

    @objc private func pinImage() {
        do { pin?(try Renderer.flattened(canvas.project)) } catch { report(error) }
    }
}

final class CenteredEditorClip: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var bounds = super.constrainBoundsRect(proposedBounds)
        if let documentView {
            let document = documentView.frame
            if document.width < bounds.width { bounds.origin.x = (document.midX - bounds.width / 2).rounded(.down) }
            if document.height < bounds.height { bounds.origin.y = (document.midY - bounds.height / 2).rounded(.down) }
        }
        return bounds
    }
}


@MainActor
private final class CounterSeriesPickerTarget: NSObject {
    private let change: () -> Void

    init(change: @escaping () -> Void) { self.change = change }

    @objc func update() { change() }
}


private final class PropertyMenuItem: NSMenuItem {
    private let run: () -> Void

    init(title: String, run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(choose), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("Property menu items are created in code.") }
    @objc private func choose() { run() }
}
