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
        case .redact: return "b"
        default: return nil
        }
    }
}

@MainActor
final class AnnotationEditor: NSWindowController, NSMenuDelegate {
    private static let toolbarHeight: CGFloat = 44
    private static let footerHeight: CGFloat = 42
    private static let railWidth: CGFloat = 48
    private var hasToolbar = false
    private let canvas: EditorCanvas
    private lazy var groupStrip = NSStackView()
    private var toolButtons: [EditorTool: ChromeButton] = [:]
    private var groupButtons: [ChromeButton] = []
    private var openGroup: Int?
    private lazy var properties = NSStackView()
    private weak var favoritesDock: NSStackView?
    private weak var rail: NSView?
    private weak var footer: NSView?
    private let preferences: UserDefaults
    private let clipboard: NSPasteboard
    private var composer: NSPopover?
    private weak var composerAnchor: NSView?
    private var projectURL: URL?
    private let saveFolder: URL?
    private let report: (Error) -> Void
    var captureRegion: ((@escaping (CGImage, Bool) throws -> Void) -> Void)?
    var applyToCard: ((CGImage) -> Void)?

    final class EditorWindow: NSWindow {
        let scroller = NSScrollView()
    }

    static func makeWindow(url: URL? = nil, profile: EditorProfile? = nil, prepared: Bool = false) -> EditorWindow {
        profile?.mark("window_begin")
        let style: NSWindow.StyleMask = [.titled, .closable, .resizable, .miniaturizable]
        var content = CGRect(x: 0, y: 0, width: 1080, height: 680)
        let screen = NSScreen.main
        if let visible = screen?.visibleFrame {
            let frame = NSWindow.frameRect(forContentRect: content, styleMask: style)
            content.origin.x = (visible.midX - frame.width / 2).rounded()
            content.origin.y = (visible.midY - frame.height / 2).rounded()
        }
        let window = EditorWindow(contentRect: content, styleMask: style, backing: .buffered, defer: !prepared)
        window.title = url?.lastPathComponent ?? "WinShot X — Annotate"
        window.contentMinSize = CGSize(width: 730, height: 520)
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = ShippedChrome.canvas
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        if let root = window.contentView {
            let scroller = window.scroller
            scroller.frame = CGRect(x: 0, y: footerHeight, width: root.bounds.width - railWidth,
                                    height: root.bounds.height - footerHeight - toolbarHeight - 40)
            scroller.autoresizingMask = [.width, .height]
            scroller.contentView = CenteredEditorClip(frame: scroller.bounds)
            scroller.backgroundColor = ShippedChrome.canvas
            scroller.drawsBackground = true
            scroller.contentView.backgroundColor = ShippedChrome.canvas
            scroller.scrollerStyle = .overlay
            scroller.hasHorizontalScroller = true
            scroller.hasVerticalScroller = true
            scroller.autohidesScrollers = true
            root.addSubview(scroller)
        }
        profile?.mark("window_created")
        return window
    }

    init(project: Project, url: URL? = nil, window: EditorWindow, profile: EditorProfile? = nil,
         inverseArrow: Bool = false, smoothPencil: Bool = true, saveFolder: URL? = nil, preferences: UserDefaults = .standard, clipboard: NSPasteboard = .general,
         pin: @escaping (CGImage) -> Void, report: @escaping (Error) -> Void) {
        profile?.mark("canvas_begin")
        canvas = EditorCanvas(project: project, inverseArrow: inverseArrow, smoothPencil: smoothPencil)
        projectURL = url
        self.saveFolder = saveFolder
        self.preferences = preferences
        self.clipboard = clipboard
        canvas.clipboard = clipboard
        self.report = report
        super.init(window: window)
        self.pin = pin
        canvas.refresh()
        window.scroller.documentView = canvas
        window.initialFirstResponder = canvas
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

    func displayCanvas() {
        canvas.displayIfNeeded()
    }

    func installToolbar() {
        guard !hasToolbar, let root = window?.contentView else { return }
        hasToolbar = true
        @inline(never) func place(_ views: [NSView], in parent: NSView, x: CGFloat, y: CGFloat,
                   spacing: CGFloat = 3, mask: NSView.AutoresizingMask = []) -> NSStackView {
            let stack = NSStackView(views: views)
            stack.spacing = spacing
            stack.frame = CGRect(origin: CGPoint(x: x, y: y), size: stack.fittingSize)
            stack.autoresizingMask = mask
            parent.addSubview(stack)
            return stack
        }
        @inline(never) func glyph(_ title: String, _ icon: String, height: CGFloat = 28,
                   _ run: @escaping () -> Void) -> ChromeButton {
            let button = ChromeButton(title, glyph: icon, width: 28, height: height, glyphOnly: true, run: run)
            button.focusRingType = .default
            return button
        }
        @inline(never) func divider() -> NSView {
            let rule = ShippedChrome.surface(ShippedChrome.line)
            rule.widthAnchor.constraint(equalToConstant: 1).isActive = true
            rule.heightAnchor.constraint(equalToConstant: 20).isActive = true
            return rule
        }

        let top = ShippedChrome.surface(ShippedChrome.chrome)
        top.frame = CGRect(x: 0, y: root.bounds.height - Self.toolbarHeight,
                           width: root.bounds.width, height: Self.toolbarHeight)
        top.autoresizingMask = [.width, .minYMargin]
        root.addSubview(top)
        let topLine = ShippedChrome.surface(ShippedChrome.line)
        topLine.frame = CGRect(x: 0, y: 0, width: top.bounds.width, height: 1)
        topLine.autoresizingMask = .width
        top.addSubview(topLine)

        let crop = glyph("Crop and resize", "Crop") { [weak self] in self?.chooseTool(.crop) }
        toolButtons[.crop] = crop
        _ = place([glyph("Undo", "Undo") { [weak self] in self?.undo() },
                   glyph("Redo", "Redo") { [weak self] in self?.redo() }, divider(), crop,
                   glyph("Rotate clockwise", "Rotate") { [weak self] in self?.rotateRight() }],
                  in: top, x: 12, y: 8)

        let groups = [("Draw", "DrawGroup"), ("Shapes", "Shapes"), ("Text", "TextGroup"),
                      ("Counter and effects", "Effects"), ("Image tools", "Photo")]
        groupButtons = groups.enumerated().map { index, entry in
            glyph(entry.0, entry.1) { [weak self] in
                guard let self else { return }
                openGroup = openGroup == index ? nil : index
                updateTools()
            }
        }
        let pan = glyph("Pan", "Pan") { [weak self] in self?.chooseTool(.pan) }
        let select = glyph("Select", "Cursor") { [weak self] in self?.chooseTool(.select) }
        let redact = glyph("Blur, pixelate, blackout, and erase", "Pixelate") { [weak self] in self?.chooseTool(.redact) }
        redact.toolTip = "Blur / Redact (B) • Erase (⌥B)"
        let textSelect = glyph("Text select", "TextSelect") { [weak self] in self?.chooseTool(.textSelect) }
        toolButtons[.pan] = pan
        toolButtons[.select] = select
        toolButtons[.redact] = redact
        toolButtons[.textSelect] = textSelect
        composerAnchor = groupButtons[4]
        let center = place([pan, select, divider(), groupButtons[0], groupButtons[1], redact, groupButtons[2],
                            groupButtons[4], textSelect, groupButtons[3]], in: top, x: 160, y: 8, spacing: 5)
        groupStrip.spacing = 3
        groupStrip.translatesAutoresizingMaskIntoConstraints = false
        top.addSubview(groupStrip)
        NSLayoutConstraint.activate([
            groupStrip.leadingAnchor.constraint(equalTo: center.trailingAnchor, constant: 10),
            groupStrip.bottomAnchor.constraint(equalTo: center.bottomAnchor)
        ])

        let commands = NSMenu()
        commands.addItem(withTitle: "Actions", action: nil, keyEquivalent: "")
        menuNeedsUpdate(commands)
        commands.removeItem(at: 0)
        canvas.menu = commands
        canvas.saveProject = { [weak self] in self?.saveProject() }
        canvas.saveImage = { [weak self] in self?.exportPNG() }
        canvas.copyImage = { [weak self] in self?.copyImage() }

        properties.frame = CGRect(x: 56, y: top.frame.minY - 34, width: root.bounds.width - 112, height: 32)
        properties.autoresizingMask = [.minYMargin, .width]
        properties.setHuggingPriority(.defaultLow, for: .horizontal)
        root.addSubview(properties)

        let footer = ShippedChrome.surface(ShippedChrome.chrome)
        self.footer = footer
        footer.frame = CGRect(x: 0, y: 0, width: root.bounds.width - Self.railWidth, height: Self.footerHeight)
        footer.autoresizingMask = .width
        root.addSubview(footer)
        let footerLine = ShippedChrome.surface(ShippedChrome.line)
        footerLine.frame = CGRect(x: 0, y: footer.bounds.maxY - 1, width: footer.bounds.width, height: 1)
        footerLine.autoresizingMask = .width
        footer.addSubview(footerLine)
        let done = ChromeButton("Done", width: 72, height: 30) { [weak self] in
            guard let self else { return }
            if copyFlattened() { close() }
        }
        done.makePrimary()
        done.focusRingType = .default
        done.radius = 6
        done.font = ShippedChrome.font(13, weight: .semibold)
        _ = place([glyph("Save as", "Download") { [weak self] in self?.exportPNG() }, done],
                  in: footer, x: 12, y: 6, spacing: 6)
        let drag = EditorDragButton(image: { [weak self] in
            guard let self else { return nil }
            do { return try Renderer.flattened(canvas.project) } catch { report(error); return nil }
        })
        let dimensions = ShippedChrome.label("", size: 11, color: ShippedChrome.muted, mono: true)
        dimensions.setAccessibilityLabel("Canvas size in pixels")
        dimensions.alignment = .center
        dimensions.widthAnchor.constraint(equalToConstant: 120).isActive = true
        let readSize: (CGSize) -> Void = { [weak dimensions] size in
            dimensions?.stringValue = "\(Int(size.width)) × \(Int(size.height)) px"
        }
        canvas.canvasSizeChanged = readSize
        readSize(Renderer.canvasBounds(canvas.project).size)
        let dragBar = place([dimensions, drag], in: footer, x: 0, y: 8, mask: [.minXMargin, .maxXMargin])
        dragBar.frame.origin.x = (footer.bounds.width - dragBar.frame.width) / 2
        let right = place([
            glyph("Pin to screen", "Pin") { [weak self] in self?.pinImage() },
            glyph("Copy", "Copy") { [weak self] in self?.copyImage() },
            glyph("Fit and center", "FitScreen") { [weak self] in self?.canvas.fitZoom() }
        ], in: footer, x: 0, y: 8, mask: .minXMargin)
        right.frame.origin.x = footer.bounds.width - right.frame.width - 12

        let rail = ShippedChrome.surface(ShippedChrome.chrome)
        self.rail = rail
        rail.frame = CGRect(x: root.bounds.maxX - Self.railWidth, y: 0, width: Self.railWidth,
                            height: root.bounds.height - Self.toolbarHeight)
        rail.autoresizingMask = [.minXMargin, .height]
        root.addSubview(rail)
        let railLine = ShippedChrome.surface(ShippedChrome.line)
        railLine.frame = CGRect(x: 0, y: 0, width: 1, height: rail.bounds.height)
        railLine.autoresizingMask = .height
        rail.addSubview(railLine)
        let zoom = NSTextField(string: "100%")
        zoom.font = ShippedChrome.font(11)
        zoom.alignment = .center
        zoom.textColor = ShippedChrome.ink
        zoom.isBordered = false
        zoom.drawsBackground = false
        zoom.setAccessibilityLabel("Zoom percentage")
        zoom.target = self
        zoom.action = #selector(changeZoom(_:))
        zoom.widthAnchor.constraint(equalToConstant: 44).isActive = true
        canvas.zoomChanged = { [weak zoom] in zoom?.stringValue = "\(Int(($0 * 100).rounded()))%" }
        let snap = glyph("Snapping", canvas.snaps ? "Snapping" : "SnappingOff") { [weak self] in self?.toggleSnap() }
        canvas.snappingChanged = { [weak snap] in snap?.glyph = $0 ? "Snapping" : "SnappingOff" }
        let fit = glyph("Fit options", "FitPage") { [weak self, weak rail] in
            guard let self, let rail else { return }
            let menu = NSMenu()
            for (index, title) in ["Fit page", "Fit width", "Fit height"].enumerated() {
                menu.addItem(PropertyMenuItem(title: title) { [weak self] in self?.canvas.fitZoom(axis: index) })
            }
            menu.popUp(positioning: nil, at: CGPoint(x: rail.bounds.midX, y: 55), in: rail)
        }
        let railRule = ShippedChrome.surface(ShippedChrome.line)
        railRule.widthAnchor.constraint(equalToConstant: 28).isActive = true
        railRule.heightAnchor.constraint(equalToConstant: 1).isActive = true
        let railButtons = NSStackView(views: [
            glyph("Zoom in", "Plus") { [weak self] in self?.canvas.changeZoom(by: 1.15) }, zoom,
            glyph("Zoom out", "Minus") { [weak self] in self?.canvas.changeZoom(by: 1 / 1.15) }, railRule, fit, snap
        ])
        railButtons.orientation = .vertical
        railButtons.alignment = .centerX
        railButtons.spacing = 4
        railButtons.frame = CGRect(origin: CGPoint(x: 2, y: 8), size: railButtons.fittingSize)
        rail.addSubview(railButtons)
        let favorites = NSStackView()
        favorites.orientation = .vertical
        favorites.alignment = .centerX
        favorites.spacing = 3
        favorites.translatesAutoresizingMaskIntoConstraints = false
        rail.addSubview(favorites)
        favoritesDock = favorites
        NSLayoutConstraint.activate([
            favorites.centerXAnchor.constraint(equalTo: rail.centerXAnchor),
            favorites.topAnchor.constraint(equalTo: rail.topAnchor, constant: 8)
        ])
        placeRail()

        canvas.toolChanged = { [weak self] tool in
            guard let self else { return }
            openGroup = toolGroup(for: tool)
            updateTools()
            refreshProperties()
        }
        canvas.selectionChanged = { [weak self] in self?.refreshProperties() }
        openGroup = toolGroup(for: canvas.currentTool)
        updateTools()
        refreshProperties()
    }

    private var favorites: [String] {
        preferences.stringArray(forKey: "editorFavorites") ?? []
    }

    private func placeRail() {
        guard let rail, let footer, let window = window as? EditorWindow else { return }
        let left = preferences.bool(forKey: "editorDockLeft")
        let x = left ? Self.railWidth : 0
        let scroller = window.scroller
        scroller.frame.origin.x = x
        footer.frame.origin.x = x
        rail.frame.origin.x = left ? 0 : footer.frame.width
        rail.autoresizingMask = left ? [.maxXMargin, .height] : [.minXMargin, .height]
    }

    @inline(never) private func toolButton(_ tool: EditorTool, icon: String) -> ChromeButton {
        let button = ChromeButton(tool.rawValue, glyph: icon, width: 28, height: 28, glyphOnly: true) { [weak self] in
            self?.chooseTool(tool)
        }
        button.focusRingType = .default
        button.selected = canvas.currentTool == tool
        let menu = NSMenu()
        let name = tool.rawValue
        let pinned = favorites.contains(name)
        menu.addItem(PropertyMenuItem(title: pinned ? "Remove from Favorites" : "Add to Favorites") { [weak self] in
            guard let self else { return }
            var next = favorites.filter { $0 != name }
            if !pinned { next.insert(name, at: 0) }
            preferences.set(Array(next.prefix(6)), forKey: "editorFavorites")
            updateTools()
        })
        button.menu = menu
        return button
    }

    private let groupedTools: [[(EditorTool, String)]] = [
        [(.pen, "Pen"), (.highlighter, "Highlighter"), (.eraser, "Eraser")],
        [(.rectangle, "Rect"), (.ellipse, "Ellipse"), (.polygon, "Polygon"), (.cloud, "ShapeCloud"),
         (.polyline, "Polyline"), (.line, "Line"), (.arrow, "Arrow"), (.step, "Counter")],
        [(.text, "TextBox"), (.callout, "Callout")],
        [(.step, "Counter"), (.redact, "Pixelate"), (.spotlight, "Spotlight"), (.magnifier, "Magnifier")],
        [],
        [(.select, "SelectBox"), (.lasso, "Lasso"), (.textSelect, "TextSelect")]
    ]

    private func toolGroup(for tool: EditorTool) -> Int? {
        groupedTools.firstIndex { $0.contains { $0.0 == tool } }
    }

    @inline(never) private func chooseTool(_ tool: EditorTool) {
        if tool == canvas.currentTool, tool == .select {
            openGroup = openGroup == 5 ? nil : 5
            updateTools()
        } else {
            canvas.currentTool = tool
        }
        window?.makeFirstResponder(canvas)
    }

    @inline(never) private func updateTools() {
        for (tool, button) in toolButtons { button.selected = tool == canvas.currentTool }
        for (index, button) in groupButtons.enumerated() { button.selected = openGroup == index }
        for strip in [groupStrip, favoritesDock].compactMap({ $0 }) {
            for view in strip.arrangedSubviews { strip.removeArrangedSubview(view); view.removeFromSuperview() }
        }
        for name in favorites {
            guard let tool = EditorTool(rawValue: name), let group = toolGroup(for: tool),
                  let icon = groupedTools[group].first(where: { $0.0 == tool })?.1 else { continue }
            favoritesDock?.addArrangedSubview(toolButton(tool, icon: icon))
        }
        guard let index = openGroup else { return }
        if index == 4 {
            for (title, icon, action) in [
                ("Add image", "AddImage", #selector(addImage)), ("Add capture", "AddCapture", #selector(addCapture)),
                ("Add background", "Background", #selector(background)),
                ("Extract text", "ExtractText", #selector(selectText)),
                ("Export before/after GIF", "Gif", #selector(exportGIF))
            ] {
                groupStrip.addArrangedSubview(ChromeButton(title, glyph: icon, width: 28, height: 28, glyphOnly: true) { [weak self] in
                    _ = self?.perform(action)
                })
            }
        } else {
            for (tool, icon) in groupedTools[index] {
                groupStrip.addArrangedSubview(toolButton(tool, icon: icon))
            }
        }
    }

    @objc private func changeZoom(_ sender: NSTextField) {
        let input = sender.stringValue.trimmingCharacters(in: CharacterSet(charactersIn: "% "))
        if let value = Double(input), value.isFinite { canvas.setZoomPercent(value) }
        sender.stringValue = "\(Int((canvas.zoomScale * 100).rounded()))%"
        window?.makeFirstResponder(canvas)
    }

    @objc private func selectText() { chooseTool(.textSelect) }

    @objc private func addClipboardImage() {
        guard let data = clipboard.data(forType: .png) ?? clipboard.data(forType: .tiff),
              let image = Images.decode(data) else {
            addImage()
            return
        }
        canvas.addImage(image)
    }

    func menuNeedsUpdate(_ commands: NSMenu) {
        while commands.items.count > 1 { commands.removeItem(at: 1) }
        let swatches = NSMenu()
        for hex in canvas.project.documentFields["macSwatches"] as? [String] ?? [] {
            swatches.addItem(PropertyMenuItem(title: hex) { [weak self] in self?.applyColor(Renderer.color(hex)) })
        }
        if !swatches.items.isEmpty {
            let item = NSMenuItem(title: "Sampled Colors", action: nil, keyEquivalent: "")
            item.submenu = swatches
            commands.addItem(item)
        }
        commands.addItem(PropertyMenuItem(title: "Move Tool Dock to Other Side") { [weak self] in
            guard let self else { return }
            preferences.set(!preferences.bool(forKey: "editorDockLeft"), forKey: "editorDockLeft")
            placeRail()
        })
        commands.addItem(withTitle: "Paste Image", action: #selector(addClipboardImage), keyEquivalent: "").target = self
        if captureRegion != nil { commands.addItem(withTitle: "Add Capture…", action: #selector(addCapture), keyEquivalent: "").target = self }
        if applyToCard != nil { commands.addItem(withTitle: "Apply to Quick Access", action: #selector(applyEdit), keyEquivalent: "").target = self }
        for (title, action) in [("Save project…", #selector(saveProject)), ("Background…", #selector(background)), ("Export Image…", #selector(exportPNG)),
                                ("Irreversible Sanitized Export…", #selector(exportSanitized)),
                                ("Before/After GIF…", #selector(exportGIF)), ("Pin", #selector(pinImage)),
                                ("Insert Emoji…", #selector(insertEmoji)),
                                ("Snap to Edges", #selector(toggleSnap)), ("Ruler", #selector(toggleRuler)),
                                ("Crop Aspect…", #selector(cropAspect)), ("Counter Series…", #selector(counterSeries)),
                                ("Annotation Style…", #selector(annotationStyle)), ("Lock or Unlock", #selector(toggleLock)),
                                ("Rotate Right", #selector(rotateRight)), ("Flip Horizontally", #selector(flipHorizontal)),
                                ("Flip Vertically", #selector(flipVertical)), ("Resize…", #selector(resize)),
                                ("Group", #selector(group)), ("Ungroup", #selector(ungroup)),
                                ("Bring Forward", #selector(forward)), ("Bring to Front", #selector(front)),
                                ("Send Backward", #selector(backward)), ("Send to Back", #selector(back)),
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
        let conceal = NSTextField(labelWithString: "⇧B Blur Text   ⌥B Erase   ⌥⇧B Erase Text")
        let stack = NSStackView(views: [table, info, conceal, controls])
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
        guard let window else { return }
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            do {
                switch response {
                case .alertFirstButtonReturn:
                    var shortcuts = canvas.shortcuts
                    try shortcuts.set(input.stringValue, for: tools[choice.indexOfSelectedItem])
                    canvas.shortcuts = shortcuts
                case .alertThirdButtonReturn:
                    canvas.shortcuts = EditorShortcuts()
                default: break
                }
            } catch { report(error) }
            window.makeFirstResponder(canvas)
        }
    }

    private func applyColor(_ color: NSColor) {
        canvas.color = color
        if !canvas.selected.isEmpty { canvas.setStyle(["color": Renderer.hex(color)]) }
    }

    @inline(never) private func refreshProperties() {
        for view in properties.arrangedSubviews { properties.removeArrangedSubview(view); view.removeFromSuperview() }
        properties.spacing = 5
        properties.alignment = .centerY
        let mark = canvas.selected.first.map { canvas.project.marks[$0] }
        let fields = mark?.fields ?? canvas.styleFields
        let mixed = canvas.selected.contains { canvas.project.marks[$0].kind != mark?.kind }
        let kind = mixed ? "" : mark?.kind ?? canvas.currentTool.rawValue.lowercased()
        @inline(never) func menu(_ label: String, items: [(String, Any)], select: (Any) -> Bool, change: @escaping (Any) -> Void) {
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
        @inline(never) func numbers(_ label: String, key: String, default fallback: Int, values: [Int], suffix: String = "") {
            let current = (fields[key] as? NSNumber)?.intValue ?? fallback
            menu("\(label) \(current)\(suffix)", items: values.map { ("\($0)\(suffix)", $0) },
                 select: { ($0 as? Int) == current }) { [weak self] value in
                self?.canvas.setStyle([key: value])
                self?.refreshProperties()
            }
        }
        @inline(never) func options(_ label: String, key: String, choices: [(String, String)]) {
            let current = fields[key] as? String ?? choices.first?.1
            menu(label, items: choices.map { ($0.0, $0.1) }, select: { ($0 as? String) == current }) { [weak self] in
                self?.canvas.setStyle([key: $0])
                self?.refreshProperties()
            }
        }
        properties.isHidden = ["select", "lasso select", "pan", "text select", "eraser", "partial eraser"].contains(kind) && mark == nil
        guard !properties.isHidden else { return }
        if kind == "crop" {
            properties.addArrangedSubview(ActionButton("Aspect ratio…") { [weak self] in self?.cropAspect() })
            properties.addArrangedSubview(ActionButton("Resize…") { [weak self] in self?.resize() })
            return
        }
        if kind == "redact" {
            let mode = mark.map(ConcealMode.init(mark:)) ?? canvas.concealMode
            menu(mode.rawValue, items: ConcealMode.allCases.map { ($0.rawValue, $0) },
                 select: { $0 as? ConcealMode == mode }) { [weak self] value in
                guard let self, let mode = value as? ConcealMode else { return }
                canvas.setConcealMode(mode)
                window?.makeFirstResponder(canvas)
            }
            if mode.effect == .blur || mode.effect == .pixelate {
                let value = canvas.concealStrength(mode.effect)
                let stops = ConcealEffect.strengths
                let index = stops.indices.min { abs(stops[$0] - value) < abs(stops[$1] - value) } ?? 0
                let label = mode.effect == .blur ? "Blur Strength" : "Pixel Size"
                let readout = NSTextField(labelWithString: "\(value) px")
                readout.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
                readout.widthAnchor.constraint(equalToConstant: 44).isActive = true
                let slider = ConcealStrengthSlider(value: Double(index), minValue: 0, maxValue: Double(stops.count - 1),
                                                   target: nil, action: nil)
                slider.numberOfTickMarks = stops.count
                slider.allowsTickMarkValuesOnly = true
                slider.isContinuous = true
                slider.setAccessibilityLabel(label)
                slider.setAccessibilityValue("\(value) px")
                slider.widthAnchor.constraint(equalToConstant: 154).isActive = true
                slider.onBegin = { [weak canvas] in canvas?.beginConcealStrengthChange() }
                slider.onEnd = { [weak self] in
                    self?.canvas.endConcealStrengthChange()
                    if let self, !canvas.concealStatus.isEmpty { refreshProperties() }
                }
                slider.onChange = { [weak canvas, weak readout] slider in
                    let value = stops[slider.integerValue]
                    canvas?.setConcealStrength(value, effect: mode.effect)
                    readout?.stringValue = "\(value) px"
                    slider.setAccessibilityValue("\(value) px")
                }
                slider.target = slider
                slider.action = #selector(ConcealStrengthSlider.changed(_:))
                slider.isEnabled = mark?.fields["macLocked"] as? Bool != true
                properties.addArrangedSubview(NSTextField(labelWithString: label))
                properties.addArrangedSubview(slider)
                properties.addArrangedSubview(readout)
            }
            let status = NSTextField(labelWithString: canvas.concealStatus)
            status.textColor = .secondaryLabelColor
            properties.addArrangedSubview(status)
            return
        }
        let canStroke = ["rectangle", "ellipse", "line", "arrow", "curvedArrow", "cloud", "revision cloud",
                         "pen", "freehand", "highlighter", "polygon", "polyline"].contains(kind)
        let hasText = ["text", "callout", "emoji"].contains(kind)
        let counter = ["step", "step counter", "counter"].contains(kind)
        if canStroke || hasText || counter {
            for (name, hex) in [("Red", "#FF453A"), ("Orange", "#FF9500"), ("Yellow", "#FFCC00"),
                                ("Green", "#34C759"), ("Blue", "#0A84FF"), ("Purple", "#AF52DE"),
                                ("Black", "#000000"), ("White", "#FFFFFF")] {
                let color = Renderer.color(hex)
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
        }
        if hasText {
            numbers("Font", key: "fontSize", default: 24, values: [12, 16, 20, 24, 32, 48, 64])
        } else if canStroke {
            numbers("Stroke", key: "thickness", default: kind == "highlighter" ? 20 : 4, values: [1, 2, 4, 8, 12, 20, 32])
        }
        let opacity = Int(((fields["macOpacity"] as? NSNumber)?.doubleValue ?? 1) * 100)
        menu("Opacity \(opacity)%", items: [15, 30, 50, 75, 100].map { ("\($0)%", $0) },
             select: { ($0 as? Int) == opacity }) { [weak self] value in
            guard let percent = value as? Int else { return }
            self?.canvas.setStyle(["macOpacity": Double(percent) / 100])
            self?.refreshProperties()
        }
        if kind == "polyline" {
            menu("Path", items: [("Straight", false), ("Curved", true)],
                 select: { $0 as? Bool == (fields["polylineCurved"] as? Bool ?? false) }) { [weak self] value in
                self?.canvas.setStyle(["polylineCurved": value])
                self?.refreshProperties()
            }
        }
        if ["arrow", "curvedArrow"].contains(kind) {
            options("Line style", key: "lineStyle", choices: [("Solid", "solid"), ("Dash", "dashed"), ("Dot", "dotted"),
                                                                ("Long dash", "longDash"), ("Dash-dot", "dashDot")])
            options("Arrowhead", key: "head", choices: [("Solid Triangle", "solidTriangle"), ("Open V", "vShape"),
                    ("Open Triangle", "openTriangle"), ("Circle", "openCircle"), ("Bar", "horizontalLine"), ("None", "none")])
        }
        if counter {
            properties.addArrangedSubview(ChromeButton("Series…", width: 72) { [weak self] in self?.counterSeries() })
            menu("Counter", items: CounterFormat.allCases.map { ($0.rawValue, $0) },
                 select: { ($0 as? CounterFormat) == self.canvas.counterSeries.format }) { [weak self] value in
                if let format = value as? CounterFormat { self?.canvas.setCounterFormat(format) }
            }
        }
    }
    @objc private func undo() { canvas.undoChange() }
    @objc private func redo() { canvas.redoChange() }

    @objc private func insertEmoji() {
        let alert = NSAlert()
        alert.messageText = "Insert Emoji"
        let field = NSTextField(string: "")
        field.frame.size.width = 230
        field.placeholderString = "Choose an emoji with Control–Command–Space"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: "Insert")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn { canvas.insertEmoji(field.stringValue) }
    }

    @objc private func addCapture() {
        guard let captureRegion else { addClipboardImage(); return }
        captureRegion { [weak self] image, expand in
            try self?.canvas.addCapture(image, expand: expand)
        }
    }

    @objc private func applyEdit() {
        do {
            applyToCard?(try Renderer.flattened(canvas.project))
            close()
        } catch { report(error) }
    }

    @objc private func addImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            guard let image = Images.decode(try Data(contentsOf: url)) else { throw WinShotError.message("Could not open this image.") }
            canvas.addImage(image)
        } catch { report(error) }
    }

    @objc func background() {
        installToolbar()
        guard let anchor = composerAnchor else { return }
        if let composer, composer.isShown { composer.performClose(nil); return }
        let popover = NSPopover()
        popover.behavior = .semitransient
        popover.appearance = NSAppearance(named: .darkAqua)
        popover.contentViewController = BackgroundComposer(project: canvas.project, apply: { [weak self] project in
            self?.canvas.applyBackdrop(from: project)
        }, close: { [weak popover] in popover?.performClose(nil) })
        composer = popover
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
    }

    @objc private func saveProject() {
        let panel = NSSavePanel()
        panel.directoryURL = projectURL?.deletingLastPathComponent() ?? saveFolder
        panel.allowedContentTypes = [UTType(filenameExtension: "winshot") ?? .data]
        panel.nameFieldStringValue = projectURL?.lastPathComponent ?? "Capture.winshot"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try canvas.project.write(to: url); projectURL = url; window?.title = url.lastPathComponent }
        catch { report(error) }
    }

    @objc private func exportPNG() {
        let panel = NSSavePanel()
        panel.directoryURL = saveFolder
        panel.allowedContentTypes = [.png, .webP]
        panel.nameFieldStringValue = "Capture.png"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try Renderer.exportImage(canvas.project, to: url) }
        catch { report(error) }
    }

    @objc private func exportSanitized() {
        let alert = NSAlert()
        alert.messageText = "Irreversible Sanitized Export"
        alert.informativeText = "This image replaces concealed pixels with solid black. It contains only flattened pixels."
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let panel = NSSavePanel()
        panel.directoryURL = saveFolder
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
        panel.directoryURL = saveFolder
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
        var rows: [[NSView]] = []
        var read: [(String, () -> Any)] = []
        func append(_ label: String, key: String, view: NSView, value: @escaping () -> Any) {
            rows.append([NSTextField(labelWithString: label), view])
            read.append((key, value))
        }
        for (label, key, base, minValue, maxValue, scale) in [
            ("Stroke width", "thickness", 4.0, 0.5, 256.0, 1.0),
            ("Opacity (%)", "macOpacity", 1, 0.01, 1, 100),
            ("Cloud bump size", "cloudIntensity", 2, 1, 5, 1),
            ("Font size", "fontSize", 24, 4, 512, 1)
        ] {
            let field = NSTextField()
            field.doubleValue = ((values[key] as? NSNumber)?.doubleValue ?? base) * scale
            append(label, key: key, view: field) { min(maxValue, max(minValue, field.doubleValue / scale)) }
        }
        for (label, key, titles, codes) in [
            ("Line style", "lineStyle", ["Solid", "Dashed", "Dotted", "Long Dash", "Dash Dot", "Cloud"],
             ["solid", "dashed", "dotted", "longDash", "dashDot", "cloud"]),
            ("Arrowhead", "head", ["Solid Triangle", "Open V", "Open Triangle", "Circle", "Bar", "None"],
             ["solidTriangle", "vShape", "openTriangle", "openCircle", "horizontalLine", "none"]),
            ("Shape fill", "fill", ["None", "Quarter", "Solid", "Hatch"], ["None", "Quarter", "Solid", "Hatch"]),
            ("Horizontal", "align", ["Left", "Center", "Right"], ["left", "center", "right"]),
            ("Vertical", "verticalAlign", ["Top", "Middle", "Bottom"], ["top", "middle", "bottom"])
        ] {
            let popup = NSPopUpButton()
            popup.addItems(withTitles: titles)
            popup.selectItem(at: codes.firstIndex(of: values[key] as? String ?? "") ?? 0)
            append(label, key: key, view: popup) { codes[max(0, popup.indexOfSelectedItem)] }
        }
        let text = NSTextField(string: values["text"] as? String ?? "")
        rows.append([NSTextField(labelWithString: "Text or caption"), text])
        let family = NSTextField(string: values["fontFamily"] as? String ?? "")
        family.placeholderString = "System font"
        append("Font family", key: "fontFamily", view: family) { family.stringValue }
        let color = NSColorWell()
        color.color = Renderer.color(values["fontColor"] as? String ?? values["color"] as? String)
        append("Font color", key: "fontColor", view: color) { Renderer.hex(color.color) }
        let traits = NSStackView()
        for (title, key) in [("Bold", "bold"), ("Italic", "italic"), ("Underline", "underline"), ("Strike", "strike"),
                             ("Curve polyline segments", "polylineCurved")] {
            let button = NSButton(checkboxWithTitle: title, target: nil, action: nil)
            button.state = values[key] as? Bool == true ? .on : .off
            read.append((key, { button.state == .on }))
            if key == "polylineCurved" { rows.append([NSView(), button]) }
            else { traits.addArrangedSubview(button) }
        }
        rows.append([NSView(), traits])
        let stack = NSGridView(views: rows)
        stack.frame = CGRect(x: 0, y: 0, width: 404, height: 410)
        alert.accessoryView = stack
        alert.addButton(withTitle: "Apply")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        var fields: [String: Any] = [:]
        for (key, value) in read { fields[key] = value() }
        canvas.setStyle(fields, text: text.stringValue)
    }
    @objc private func group() { canvas.groupSelection() }
    @objc private func ungroup() { canvas.groupSelection(clear: true) }
    @objc private func front() { canvas.arrangeSelection(front: true) }
    @objc private func back() { canvas.arrangeSelection(front: false) }
    @objc private func forward() { canvas.arrangeSelection(front: true, toEdge: false) }
    @objc private func backward() { canvas.arrangeSelection(front: false, toEdge: false) }
    @objc private func rotateRight() { transform(.rotation(.pi / 2)) }
    @objc private func flipHorizontal() { transform(.flip(horizontal: true)) }
    @objc private func flipVertical() { transform(.flip(horizontal: false)) }

    @inline(never) private func transform(_ edit: CanvasTransform) {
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

    @objc private func copyImage() { _ = copyFlattened() }

    private func copyFlattened() -> Bool {
        do {
            try Images.copyPNG(Images.png(Renderer.flattened(canvas.project)), to: clipboard)
            return true
        } catch {
            report(error)
            return false
        }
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


final class PropertyMenuItem: NSMenuItem {
    private let run: () -> Void

    init(title: String, run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(choose), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("Property menu items are created in code.") }
    @objc private func choose() { run() }
}

private final class ConcealStrengthSlider: NSSlider {
    var onBegin: (() -> Void)?
    var onEnd: (() -> Void)?
    var onChange: ((NSSlider) -> Void)?

    override func mouseDown(with event: NSEvent) {
        onBegin?()
        defer { onEnd?() }
        super.mouseDown(with: event)
    }

    @objc func changed(_ sender: NSSlider) { onChange?(sender) }
}

final class EditorDragButton: ChromeButton, NSDraggingSource {
    private let render: () -> CGImage?

    init(image: @escaping () -> CGImage?) {
        render = image
        super.init("Drag & Drop", glyph: "Grip", width: 116, height: 30, run: {})
        edge = .clear
        toolTip = "Drag this image into another app"
    }

    required init?(coder: NSCoder) { nil }

    func filePromise() -> NSFilePromiseProvider? { render().map(ImageFilePromise.make) }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        let origin = event.locationInWindow
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            guard next.type == .leftMouseDragged else { return }
            let p = next.locationInWindow
            guard hypot(p.x - origin.x, p.y - origin.y) >= 4 else { continue }
            guard let promise = filePromise() else { return }
            let item = NSDraggingItem(pasteboardWriter: promise)
            item.setDraggingFrame(bounds, contents: ImageFilePromise.preview(promise))
            beginDraggingSession(with: [item], event: next, source: self)
            return
        }
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
}
