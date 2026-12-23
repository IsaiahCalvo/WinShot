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
    private(set) var hasToolbar = false
    private(set) weak var zoomReadout: NSTextField?
    private var viewportSize: CGSize = .zero
    let canvas: EditorCanvas
    private lazy var groupStrip = NSStackView()
    private var toolButtons: [EditorTool: ChromeButton] = [:]
    private var groupButtons: [ChromeButton] = []
    private var openGroup: Int?
    private lazy var properties = NSStackView()
    private weak var propertiesStrip: NSView?
    private let rowIn = WinShotMotion.Tween()
    private let rowOut = WinShotMotion.Tween()
    private var rowSignature: [String] = []
    private weak var rowGhostHost: NSView?
    private weak var selectionBar: NSView?
    private var colorPicker: ChromeColorPicker?
    private(set) var shortcutWindow: NSWindow?
    private var composerWindow: NSWindow?
    private weak var favoritesDock: NSStackView?
    private weak var rail: NSView?
    private var textFormatPopover: NSPopover?
    private let preferences: UserDefaults
    private let clipboard: NSPasteboard
    private var dockLeft: Bool
    private var projectURL: URL?
    private let saveFolder: URL?
    private let report: (Error) -> Void
    var captureRegion: ((@escaping (CGImage, Bool) throws -> Void) -> Void)?
    var applyToCard: ((CGImage) -> Void)?
    var dockSideChanged: ((Bool) -> Void)?

    final class EditorWindow: MotionWindow {
        let scroller = NSScrollView()
        var onClose: (() -> Void)?

        override func motionDidClose() {
            let callback = onClose
            onClose = nil
            callback?()
        }
    }

    static func makeWindow(url: URL? = nil, profile: EditorProfile? = nil, prepared: Bool = false) -> EditorWindow {
        profile?.mark("window_begin")
        let style: NSWindow.StyleMask = [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView]
        var content = CGRect(x: 0, y: 0, width: 1080, height: 680)
        let screen = NSScreen.main
        if let visible = screen?.visibleFrame {
            let frame = NSWindow.frameRect(forContentRect: content, styleMask: style)
            content.origin.x = (visible.midX - frame.width / 2).rounded()
            content.origin.y = (visible.midY - frame.height / 2).rounded()
        }
        let window = EditorWindow(contentRect: content, styleMask: style, backing: .buffered, defer: !prepared)
        window.title = url?.lastPathComponent ?? "WinShot X — Annotate"
        window.contentMinSize = CGSize(width: 980, height: 520)
        window.titleVisibility = .hidden
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = ShippedChrome.canvas
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        if let root = window.contentView {
            let scroller = window.scroller
            scroller.frame = CGRect(x: 0, y: footerHeight, width: root.bounds.width - railWidth,
                                    height: root.bounds.height - footerHeight - toolbarHeight)
            scroller.autoresizingMask = [.width, .height]
            scroller.contentView = CenteredEditorClip(frame: scroller.bounds)
            scroller.backgroundColor = ShippedChrome.canvas
            scroller.drawsBackground = true
            scroller.contentView.backgroundColor = ShippedChrome.canvas
            scroller.automaticallyAdjustsContentInsets = false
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
         inverseArrow: Bool = false, smoothPencil: Bool = true, snaps: Bool = true,
         dockLeft: Bool? = nil, zoomMode: EditorCanvas.ZoomMode = .fit, saveFolder: URL? = nil, preferences: UserDefaults = .standard, clipboard: NSPasteboard = .general,
         pin: @escaping (CGImage) -> Void, report: @escaping (Error) -> Void) {
        profile?.mark("canvas_begin")
        canvas = EditorCanvas(project: project, inverseArrow: inverseArrow, smoothPencil: smoothPencil)
        projectURL = url
        self.saveFolder = saveFolder
        self.preferences = preferences
        self.dockLeft = dockLeft ?? preferences.object(forKey: "editorDockLeft") as? Bool ?? true
        self.clipboard = clipboard
        canvas.clipboard = clipboard
        self.report = report
        super.init(window: window)
        self.pin = pin
        canvas.snaps = snaps
        canvas.refresh()
        window.scroller.documentView = canvas
        window.initialFirstResponder = canvas
        canvas.showShortcuts = { [weak self] in self?.shortcuts() }
        profile?.mark("canvas_ready")
        profile?.mark("toolbar_begin")
        NotificationCenter.default.addObserver(self, selector: #selector(windowWillClose(_:)),
                                               name: NSWindow.willCloseNotification, object: window)
        installToolbar()
        profile?.mark("toolbar_end")
        window.contentView?.layoutSubtreeIfNeeded()
        window.scroller.tile()
        viewportSize = window.scroller.contentView.bounds.size
        canvas.fitZoom(mode: zoomMode == .manual ? .fit : zoomMode)
        canvas.firstDraw = {
            profile?.mark("image_drawn")
            if let profile {
                DispatchQueue.main.async {
                    profile.mark("display_turn_end")
                    profile.finish()
                }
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
                  in: top, x: 78, y: 8)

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
        toolButtons[.pan] = pan
        toolButtons[.select] = select
        let center = NSStackView(views: [pan, select, divider()] + groupButtons)
        center.setAccessibilityIdentifier("editor-tool-cluster")
        center.spacing = 5
        center.translatesAutoresizingMaskIntoConstraints = false
        top.addSubview(center)
        groupStrip.spacing = 3
        groupStrip.translatesAutoresizingMaskIntoConstraints = false
        top.addSubview(groupStrip)
        NSLayoutConstraint.activate([
            center.centerXAnchor.constraint(equalTo: top.centerXAnchor),
            center.centerYAnchor.constraint(equalTo: top.centerYAnchor),
            groupStrip.leadingAnchor.constraint(equalTo: center.trailingAnchor, constant: 10),
            groupStrip.centerYAnchor.constraint(equalTo: top.centerYAnchor)
        ])

        let commands = NSMenu()
        commands.addItem(withTitle: "Actions", action: nil, keyEquivalent: "")
        menuNeedsUpdate(commands)
        commands.removeItem(at: 0)
        commands.delegate = self
        canvas.menu = commands
        canvas.saveProject = { [weak self] in self?.saveProject() }
        canvas.saveImage = { [weak self] in self?.exportPNG() }
        canvas.copyImage = { [weak self] in self?.copyImage() }

        let strip = PropertiesOverlay()
        strip.setAccessibilityIdentifier("editor-properties")
        strip.layer?.masksToBounds = true
        strip.frame = CGRect(x: 0, y: top.frame.minY - 36, width: root.bounds.width, height: 36)
        strip.autoresizingMask = [.width, .minYMargin]
        root.addSubview(strip)
        properties.translatesAutoresizingMaskIntoConstraints = false
        properties.edgeInsets = NSEdgeInsets(top: 3, left: 6, bottom: 3, right: 6)
        ShippedChrome.clipCorners(of: properties, radius: 8)
        properties.layer?.backgroundColor = ShippedChrome.chrome.withAlphaComponent(0.74).cgColor
        strip.addSubview(properties)
        NSLayoutConstraint.activate([
            properties.centerXAnchor.constraint(equalTo: strip.centerXAnchor),
            properties.centerYAnchor.constraint(equalTo: strip.centerYAnchor)
        ])
        propertiesStrip = strip

        let footer = ShippedChrome.surface(ShippedChrome.chrome)
        footer.frame = CGRect(x: 0, y: 0, width: root.bounds.width, height: Self.footerHeight)
        footer.autoresizingMask = .width
        root.addSubview(footer)
        let footerLine = ShippedChrome.surface(ShippedChrome.line)
        footerLine.frame = CGRect(x: 0, y: footer.bounds.maxY - 1, width: footer.bounds.width, height: 1)
        footerLine.autoresizingMask = .width
        footer.addSubview(footerLine)
        let done = ChromeButton("Done", width: 72, height: 30) { [weak self] in
            guard let self else { return }
            if copyFlattened() {
                handBackToCard()
                close()
            }
        }
        done.makePrimary()
        done.focusRingType = .default
        done.radius = 6
        done.font = ShippedChrome.font(13, weight: .semibold)
        _ = place([glyph("Save as", "Download") { [weak self] in self?.exportPNG() }, done],
                  in: footer, x: 12, y: 6, spacing: 6)
        let drag = EditorDragButton(image: { [weak self] in
            guard let self else { return nil }
            canvas.commitInlineText()
            do { return try Renderer.flattened(canvas.project) } catch { report(error); return nil }
        })
        let dragBar = place([drag], in: footer, x: 0, y: 8, mask: [.minXMargin, .maxXMargin])
        dragBar.frame.origin.x = (footer.bounds.width - dragBar.frame.width) / 2
        let right = place([
            glyph("Pin to screen", "Pin") { [weak self] in self?.pinImage() },
            glyph("Copy", "Copy") { [weak self] in self?.copyImage() },
            glyph("Fit and center", "FitScreen") { [weak self] in self?.canvas.fitZoom() }
        ], in: footer, x: 0, y: 8, mask: .minXMargin)
        right.frame.origin.x = footer.bounds.width - right.frame.width - 12

        let rail = ShippedChrome.surface(ShippedChrome.chrome)
        self.rail = rail
        rail.setAccessibilityIdentifier("editor-zoom-rail")
        rail.frame = CGRect(x: root.bounds.maxX - Self.railWidth, y: Self.footerHeight, width: Self.railWidth,
                            height: root.bounds.height - Self.toolbarHeight - Self.footerHeight)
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
        zoomReadout = zoom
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
        favorites.setAccessibilityIdentifier("editor-favorites-dock")
        root.addSubview(favorites, positioned: .above, relativeTo: rail)
        favoritesDock = favorites

        canvas.toolChanged = { [weak self] tool in
            guard let self else { return }
            openGroup = toolGroup(for: tool)
            updateTools()
            refreshProperties()
        }
        canvas.selectionChanged = { [weak self] in self?.refreshProperties() }
        canvas.cropChanged = { [weak self] in self?.refreshProperties() }
        canvas.selectionGeometryChanged = { [weak self] in self?.positionSelectionBar() }
        if let clip = (window as? EditorWindow)?.scroller.contentView {
            clip.postsBoundsChangedNotifications = true
            clip.postsFrameChangedNotifications = true
            for name in [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(viewportChanged(_:)), name: name, object: clip)
            }
        }
        installSelectionBar(in: root)
        openGroup = toolGroup(for: canvas.currentTool)
        updateTools()
        refreshProperties()
    }

    private var favorites: [String] {
        preferences.stringArray(forKey: "editorFavorites") ?? []
    }

    func setDockLeft(_ left: Bool) {
        dockLeft = left
        placeFavoritesDock()
    }

    private func placeFavoritesDock() {
        guard let rail, let dock = favoritesDock, let window = window as? EditorWindow,
              let root = window.contentView else { return }
        let size = dock.fittingSize
        let leftInset = dockLeft && !dock.arrangedSubviews.isEmpty ? Self.railWidth : 0
        dock.frame = CGRect(x: dockLeft ? (Self.railWidth - size.width) / 2 : rail.frame.midX - size.width / 2,
                            y: rail.frame.maxY - size.height - 8, width: size.width, height: size.height)
        dock.autoresizingMask = [dockLeft ? .maxXMargin : .minXMargin, .minYMargin]
        window.scroller.frame = CGRect(x: leftInset, y: Self.footerHeight,
                                        width: root.bounds.width - Self.railWidth - leftInset,
                                        height: root.bounds.height - Self.toolbarHeight - Self.footerHeight)
    }

    @inline(never) private func toolButton(_ tool: EditorTool, icon: String) -> ChromeButton {
        let button = ChromeButton(tool.rawValue, glyph: icon, width: 28, height: 28, glyphOnly: true) { [weak self] in
            self?.chooseTool(tool)
        }
        button.focusRingType = .default
        button.selected = canvas.currentTool == tool
        if tool == .partialEraser { button.fallbackSymbol = "eraser.line.dashed" }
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
        [(.pen, "Pen"), (.highlighter, "Highlighter"), (.eraser, "Eraser"), (.partialEraser, "PartialEraser")],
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
            openGroup = 5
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
        if canvas.currentTool == .select, openGroup == nil { openGroup = 5 }
        placeFavoritesDock()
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
        // Other menus keep their title item. The canvas menu has none.
        let kept = commands === canvas.menu ? 0 : 1
        while commands.items.count > kept { commands.removeItem(at: kept) }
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
            dockLeft.toggle()
            preferences.set(dockLeft, forKey: "editorDockLeft")
            dockSideChanged?(dockLeft)
            placeFavoritesDock()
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

    @objc func shortcuts() {
        if let shortcutWindow, shortcutWindow.isVisible { shortcutWindow.close(); return }
        let tools = EditorTool.allCases
        let sections: [(String, [(String, String)])] = [
            ("Tools", tools.map { (EditorShortcuts.display(canvas.shortcuts.key(for: $0)), $0.rawValue) }),
            ("View", [("⌘= / ⌘−", "Zoom in or out"), ("⌘0", "Actual size"), ("⌘1 / ⌘2 / ⌘3", "Fit page, width, or height"),
                      ("Space (hold)", "Pan"), ("⇧S", "Toggle snapping")]),
            ("Edit", [("⌘Z / ⇧⌘Z", "Undo or redo"), ("⌘C / ⌘X / ⌘V", "Copy, cut, or paste"),
                      ("⌘D", "Duplicate"), ("Delete", "Delete selected marks"), ("Esc", "Deselect or cancel"),
                      ("⌘S / ⇧⌘S", "Save project or export image")]),
            ("Drawing", [("⇧B / ⌥B / ⌥⇧B", "Blur text, erase, or erase text"), ("Return", "Finish polygon or polyline, or apply crop"),
                         ("Shift (drag)", "Square shapes, lines in 45° steps"), ("⌥ drag", "Duplicate while moving"),
                         ("⌘[ / ⌘]", "Send backward or bring forward"), ("⇧⌘[ / ⇧⌘]", "Send to back or bring to front"),
                         ("⌘Return", "Finish typing text")]),
            ("Help", [("? / ⌘/", "Show or hide keyboard shortcuts")])
        ]
        let document = FlippedEditorDocument(frame: CGRect(x: 0, y: 0, width: 520, height: 0))
        var top: CGFloat = 10
        for (title, entries) in sections {
            let heading = ShippedChrome.label(title, size: 13, weight: .semibold)
            heading.frame = CGRect(x: 12, y: top, width: 480, height: 19)
            document.addSubview(heading)
            top += 23
            for (keys, label) in entries {
                let shortcut = ShippedChrome.label(keys, size: 12, color: ShippedChrome.muted, mono: true)
                shortcut.frame = CGRect(x: 12, y: top, width: 144, height: 17)
                shortcut.alignment = .left
                let action = ShippedChrome.label(label, size: 12)
                action.frame = CGRect(x: 168, y: top, width: 326, height: 17)
                action.alignment = .left
                document.addSubview(shortcut)
                document.addSubview(action)
                top += 20
            }
            top += 10
        }
        document.frame.size.height = top
        let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 560, height: 520),
                            styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: false)
        panel.title = "Keyboard Shortcuts"
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.titlebarAppearsTransparent = true
        panel.backgroundColor = ShippedChrome.chrome
        let scroll = NSScrollView(frame: CGRect(x: 12, y: 52, width: 536, height: 454))
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = document
        let root = ShippedChrome.surface(ShippedChrome.chrome)
        root.addSubview(scroll)
        let choose = ChromeMenuButton(tools[0].rawValue, choices: tools.map(\.rawValue), width: 145)
        let input = NSTextField(string: "")
        input.placeholderString = "New shortcut"
        input.toolTip = "Enter a letter or digit. Uppercase adds Shift. Prefix with ⌥ for Option."
        input.widthAnchor.constraint(equalToConstant: 111).isActive = true
        let save = ChromeButton("Save shortcut", width: 104) { [weak self] in
            guard let self else { return }
            do {
                var keys = canvas.shortcuts
                try keys.set(input.stringValue, for: tools[choose.indexOfSelectedItem])
                canvas.shortcuts = keys
                shortcutWindow?.close()
                shortcuts()
            } catch { report(error) }
        }
        let restore = ChromeButton("Restore defaults", width: 116) { [weak self] in
            guard let self else { return }
            canvas.shortcuts = EditorShortcuts()
            shortcutWindow?.close()
            shortcuts()
        }
        let controls = NSStackView(views: [choose, input, save, restore])
        controls.frame = CGRect(origin: CGPoint(x: 20, y: 10), size: controls.fittingSize)
        root.addSubview(controls)
        panel.contentView = root
        if let window { window.addChildWindow(panel, ordered: .above) }
        panel.center()
        shortcutWindow = panel
        panel.makeKeyAndOrderFront(nil)
    }

    private func applyColor(_ color: NSColor) {
        canvas.recolor(color)
        refreshProperties()
    }

    private func swatchPicker(color: NSColor, apply: @escaping (NSColor) -> Void) -> ChromeSwatch {
        let swatch = ChromeSwatch("Custom color", color: color, spectrum: true, run: {})
        swatch.target = self
        swatch.action = #selector(openSwatch(_:))
        swatch.setAccessibilityHelp("Open the color spectrum")
        swatchPickerActions.setObject(ColorChoiceAction(apply), forKey: swatch)
        return swatch
    }

    private let swatchPickerActions = NSMapTable<ChromeSwatch, ColorChoiceAction>.weakToStrongObjects()

    @objc private func openSwatch(_ swatch: ChromeSwatch) {
        guard let apply = swatchPickerActions.object(forKey: swatch)?.apply else { return }
        let picker = ChromeColorPicker(color: swatch.color, preferences: preferences, apply: apply)
        colorPicker = picker
        picker.show(relativeTo: swatch.bounds, of: swatch, preferredEdge: .minY)
    }

    private func installSelectionBar(in root: NSView) {
        let plate = ShippedChrome.surface(ShippedChrome.chrome, radius: 7, border: ShippedChrome.line)
        plate.setAccessibilityIdentifier("editor-selection-quick-bar")
        let buttons: [(String, String, () -> Void)] = [
            ("Stroke and fill", "Palette", { [weak self] in self?.annotationStyle() }),
            ("Line style", "LineStyle", { [weak self] in self?.showLineStyles() }),
            ("Duplicate", "Copy", { [weak self] in self?.canvas.duplicateSelection() }),
            ("Delete", "Trash", { [weak self] in self?.canvas.deleteSelection() }),
            ("Lock or Unlock", "Lock", { [weak self] in self?.toggleLock() }),
            ("More", "More", { [weak self] in self?.showMoreActions() })
        ]
        let strokes = [("Red", "#FF453A"), ("Blue", "#0A84FF"), ("Black", "#000000")].map { name, hex in
            ChromeSwatch(name, color: Renderer.color(hex)) { [weak self] in self?.applyColor(Renderer.color(hex)) }
        }
        let actions = buttons.map { title, glyph, action in
            let button = ChromeButton(title, glyph: glyph, width: 28, height: 26, glyphOnly: true, run: action)
            if glyph == "Palette" { button.fallbackSymbol = "paintpalette" }
            if glyph == "Trash" { button.fallbackSymbol = "trash" }
            if glyph == "LineStyle" { button.fallbackSymbol = "lineweight" }
            if glyph == "More" { button.fallbackSymbol = "ellipsis" }
            return button
        }
        let stack = NSStackView(views: strokes + actions)
        stack.spacing = 5
        stack.frame = CGRect(origin: CGPoint(x: 8, y: 4), size: stack.fittingSize)
        plate.frame.size = CGSize(width: stack.frame.width + 16, height: 34)
        plate.addSubview(stack)
        root.addSubview(plate)
        selectionBar = plate
        positionSelectionBar()
    }

    func lineStyleMenu() -> NSMenu {
        let menu = NSMenu()
        let fields = canvas.selected.first.map { canvas.project.marks[$0].fields } ?? canvas.styleFields
        let width = (fields["thickness"] as? NSNumber)?.intValue ?? 4
        for value in Self.strokeWidths {
            let item = PropertyMenuItem(title: "\(value) pt") { [weak self] in
                self?.canvas.setStyle(["thickness": value])
                self?.refreshProperties()
            }
            item.state = value == width ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let current = fields["lineStyle"] as? String ?? "solid"
        for (title, value) in Self.lineStyles {
            let item = PropertyMenuItem(title: title) { [weak self] in
                self?.canvas.setStyle(["lineStyle": value])
                self?.refreshProperties()
            }
            item.state = value == current ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    private static let strokeWidths = [1, 2, 4, 8, 12, 20, 32]
    private static let lineStyles = [("— Solid", "solid"), ("– Dash", "dashed"), ("⋯ Dot", "dotted"),
                                     ("— Long dash", "longDash"), ("–· Dash-dot", "dashDot")]
    private static let quickColors = [("Red", "#FF453A"), ("Orange", "#FF9500"), ("Yellow", "#FFCC00"),
                                      ("Green", "#34C759"), ("Blue", "#0A84FF"), ("Purple", "#AF52DE"),
                                      ("Black", "#000000"), ("White", "#FFFFFF")]

    private func popUpFromSelectionBar(_ menu: NSMenu) {
        guard let bar = selectionBar else { return }
        menu.popUp(positioning: nil, at: CGPoint(x: bar.bounds.midX, y: 0), in: bar)
    }

    private func showLineStyles() { popUpFromSelectionBar(lineStyleMenu()) }

    private func showMoreActions() {
        guard let index = canvas.selected.first else { return }
        let bounds = canvas.project.marks[index].bounds
        popUpFromSelectionBar(canvas.markMenu(for: index, at: CGPoint(x: bounds.midX, y: bounds.midY)))
    }

    /// Gives the flattened edit back to the Quick Access card the editor was opened from.
    private func handBackToCard() {
        guard let applyToCard else { return }
        canvas.commitInlineText()
        guard canvas.hasChanges else { return }
        do {
            applyToCard(try Renderer.flattened(canvas.project))
            self.applyToCard = nil
        } catch { report(error) }
    }

    @objc private func windowWillClose(_ note: Notification) { handBackToCard() }

    @objc private func viewportChanged(_ note: Notification) {
        if let clip = note.object as? NSClipView, clip.bounds.size != viewportSize {
            viewportSize = clip.bounds.size
            canvas.fitZoom(mode: canvas.zoomMode)
        }
        positionSelectionBar()
    }

    private func positionSelectionBar() {
        guard let bar = selectionBar, let root = window?.contentView,
              let scroll = (window as? EditorWindow)?.scroller else { return }
        let selection = canvas.selectionBounds
        guard canvas.currentTool == .select, !canvas.selectionGestureActive, !selection.isNull else {
            bar.isHidden = true
            return
        }
        let frame = canvas.convert(canvas.displayRect(selection), to: root)
        let viewport = scroll.frame.insetBy(dx: 6, dy: 6)
        guard viewport.intersects(frame.insetBy(dx: -1, dy: -1)),
              viewport.width >= bar.frame.width, viewport.height >= bar.frame.height else {
            bar.isHidden = true
            return
        }
        let w = bar.frame.width, h = bar.frame.height
        let above = frame.maxY + 22, below = frame.minY - h - 8
        bar.frame.origin = CGPoint(x: min(max(viewport.minX, frame.midX - w / 2), viewport.maxX - w),
                                   y: min(max(viewport.minY, above + h <= viewport.maxY ? above : below), viewport.maxY - h))
        let locked = canvas.selected.contains { canvas.project.marks[$0].fields["macLocked"] as? Bool == true }
        for control in bar.subviews.first?.subviews.compactMap({ $0 as? ChromeButton }) ?? [] {
            control.isEnabled = !locked || ["Duplicate", "Lock or Unlock"].contains(control.title)
        }
        bar.isHidden = false
    }

    private final class PropertiesOverlay: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? {
            let hit = super.hitTest(point)
            return hit === self ? nil : hit
        }
    }

    @inline(never) private func refreshProperties() {
        let mark = canvas.selected.first.map { canvas.project.marks[$0] }
        let fields = mark?.fields ?? canvas.styleFields
        let mixed = canvas.selected.contains { canvas.project.marks[$0].kind != mark?.kind }
        let kind = mixed ? "" : mark?.kind ?? canvas.currentTool.rawValue.lowercased()
        let collapsed = ["select", "lasso select", "pan", "text select", "eraser", "partial eraser"].contains(kind)
            && mark == nil
        let canStroke = ["rectangle", "ellipse", "line", "arrow", "curvedArrow", "cloud", "revision cloud",
                         "pen", "freehand", "highlighter", "polygon", "polyline"].contains(kind)
        let hasText = ["text", "callout", "emoji"].contains(kind)
        let counter = ["step", "step counter", "counter"].contains(kind)
        let cloud = kind.contains("cloud") || fields["lineStyle"] as? String == "cloud"
        let arrow = ["arrow", "curvedArrow"].contains(kind)
        let conceal = mark.map(ConcealMode.init(mark:)) ?? canvas.concealMode
        let fills = ["rectangle", "ellipse", "polygon", "cloud", "revision cloud"].contains(kind)
        let dashes = ["rectangle", "ellipse", "line", "arrow", "curvedArrow", "polygon", "polyline"].contains(kind)
        let signature: [String]
        switch kind {
        case _ where collapsed: signature = []
        case "crop": signature = ["Aspect ratio", "Apply crop", "Resize"]
        case "redact":
            signature = ["Conceal", "Status"] + (conceal.effect == .blur ? ["Blur Strength"]
                : conceal.effect == .pixelate ? ["Pixel Size"] : [])
        default:
            signature = (canStroke || hasText || counter ? ["Swatches"] : [])
                + (hasText ? ["Font"] : canStroke ? ["Stroke"] : [])
                + ["Opacity"] + (cloud ? ["Bump size"] : [])
                + (kind == "magnifier" ? ["Zoom"] : []) + (kind == "polyline" ? ["Path"] : [])
                + (fills ? ["Fill"] : [])
                + (arrow ? ["Arrowhead", "Both ends"] : []) + (dashes ? ["Line style"] : [])
                + (counter ? ["Series", "Start", "Counter"] : [])
        }
        let changed = signature != rowSignature
        let canAnimate = changed && !rowSignature.isEmpty && window?.isVisible == true
            && WinShotMotion.enabled && colorPicker?.isShown != true
            && !properties.arrangedSubviews.contains { ($0 as? ChromeMenuButton)?.isMenuOpen == true }
        let oldRow = canAnimate ? snapshotRow(wholeStrip: collapsed) : nil
        rowSignature = signature
        if changed {
            rowIn.cancel()
            applyRowEntrance(1)
        }
        defer {
            if let oldRow { animateRowSwap(oldRow, incoming: !collapsed) }
        }
        for view in properties.arrangedSubviews {
            properties.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        properties.spacing = 5
        properties.alignment = .centerY

        @inline(never) func menu(_ label: String, name: String? = nil, items: [(String, Any)], select: (Any) -> Bool,
                                  change: @escaping (Any) -> Void) {
            let width = max(60, (label as NSString).size(withAttributes: [.font: ShippedChrome.font(12)]).width + 40)
            let popup = ChromeMenuButton(label, choices: items.map { $0.0 },
                                         selected: items.firstIndex { select($0.1) } ?? -1, width: width) { index in
                change(items[index].1)
            }
            popup.radius = 10
            if let name { popup.setAccessibilityLabel(name) }
            properties.addArrangedSubview(popup)
        }
        @inline(never) func numbers(_ label: String, key: String, default fallback: Int, values: [Int], suffix: String = "") {
            let current = (fields[key] as? NSNumber)?.intValue ?? fallback
            let readout = key == "thickness" || key == "fontSize" ? "\(current)\(suffix)" : "\(label) \(current)\(suffix)"
            menu(readout, name: label, items: values.map { ("\($0)\(suffix)", $0) },
                 select: { ($0 as? Int) == current }) { [weak self] value in
                self?.canvas.setStyle([key: value])
                self?.refreshProperties()
            }
        }
        @inline(never) func options(_ label: String, key: String, choices: [(String, String)]) {
            let current = fields[key] as? String ?? choices.first?.1
            let caption = choices.first(where: { $0.1 == current })?.0 ?? choices[0].0
            menu(caption, name: label, items: choices.map { ($0.0, $0.1) }, select: { ($0 as? String) == current }) { [weak self] in
                self?.canvas.setStyle([key: $0])
                self?.refreshProperties()
            }
        }
        propertiesStrip?.isHidden = collapsed
        positionSelectionBar()
        guard !collapsed else { return }
        if kind == "crop" {
            let titles = ["Freeform"] + AspectPreset.all.map(\.title)
            let selected = AspectPreset.all.firstIndex { $0.ratio == canvas.cropRatio }.map { $0 + 1 } ?? 0
            let ratios = ChromeMenuButton(titles[selected], choices: titles, selected: selected, width: 130) { [weak self] index in
                guard let self else { return }
                canvas.cropRatio = index == 0 ? nil : AspectPreset.all[index - 1].ratio
                window?.makeFirstResponder(canvas)
            }
            ratios.setAccessibilityLabel("Aspect ratio")
            let apply = ChromeButton("Apply crop", width: 96, height: 26) { [weak self] in
                guard let self else { return }
                canvas.applyPendingCrop()
                window?.makeFirstResponder(canvas)
            }
            apply.makePrimary()
            let cancel = ChromeButton("Don't crop", width: 92, height: 26) { [weak self] in
                guard let self else { return }
                canvas.cancelCrop()
                chooseTool(.select)
            }
            apply.isEnabled = canvas.pendingCrop != nil
            cancel.isEnabled = canvas.pendingCrop != nil
            for view in [ratios, apply, cancel] { properties.addArrangedSubview(view) }
            properties.addArrangedSubview(ChromeButton("Resize…", width: 78, height: 26) { [weak self] in self?.resize() })
            return
        }
        if kind == "redact" {
            let mode = conceal
            let styles: [ConcealMode] = [.pixelate, .secureBlur, .blur, .blackOut, .erase]
            menu(mode.wholeRegion.redactionTitle, name: "Redaction style", items: styles.map { ($0.redactionTitle, $0) },
                 select: { $0 as? ConcealMode == mode.wholeRegion }) { [weak self] value in
                guard let self, let picked = value as? ConcealMode else { return }
                canvas.setConcealMode(mode.textOnly ? picked.textVariant ?? picked : picked)
                window?.makeFirstResponder(canvas)
                refreshProperties()
            }
            let words = ChromeCheckbox("Text only")
            words.setAccessibilityLabel("Redact text only")
            words.toolTip = "Cover only the words in the region, leaving pictures visible"
            words.state = mode.textOnly ? .on : .off
            words.isEnabled = mode.textVariant != nil && mark?.fields["macLocked"] as? Bool != true
            words.target = self
            words.action = #selector(changeTextOnly(_:))
            properties.addArrangedSubview(words)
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
        if canStroke || hasText || counter {
            let current = mark.map { Renderer.color($0.fields["color"] as? String) } ?? canvas.color
            for view in colorChoices(current: current, apply: { [weak self] in self?.applyColor($0) }) {
                properties.addArrangedSubview(view)
            }
        }
        if hasText {
            numbers("Font size", key: "fontSize", default: 24, values: [12, 16, 20, 24, 32, 48, 64], suffix: " pt")
            let format = ChromeButton("Aa", width: 32, height: 26, run: {})
            format.setAccessibilityLabel("Text formatting")
            format.target = self
            format.action = #selector(showTextFormat(_:))
            properties.addArrangedSubview(format)
        } else if canStroke {
            numbers("Stroke width", key: "thickness", default: mark == nil ? EditorCanvas.defaultStroke(for: canvas.currentTool) : 4,
                    values: Self.strokeWidths, suffix: " pt")
        }
        let opacity = Int(((fields["macOpacity"] as? NSNumber)?.doubleValue ?? 1) * 100)
        menu("Opacity \(opacity)%", items: [15, 30, 50, 75, 100].map { ("\($0)%", $0) },
             select: { ($0 as? Int) == opacity }) { [weak self] value in
            guard let percent = value as? Int else { return }
            self?.canvas.setStyle(["macOpacity": Double(percent) / 100])
            self?.refreshProperties()
        }
        if cloud {
            numbers("Bump size", key: "cloudIntensity", default: 2, values: [1, 2, 3, 4, 5])
        }
        if kind == "magnifier" {
            numbers("Zoom", key: "zoom", default: 2, values: [2, 3, 4], suffix: "×")
        }
        if kind == "polyline" {
            menu("Path", items: [("Straight", false), ("Curved", true)],
                 select: { $0 as? Bool == (fields["polylineCurved"] as? Bool ?? false) }) { [weak self] value in
                self?.canvas.setStyle(["polylineCurved": value])
                self?.refreshProperties()
            }
        }
        if fills {
            let current = fields["fill"] as? String ?? "None"
            let choices = [("No fill", "None"), ("25% fill", "Quarter"), ("Solid fill", "Solid")]
            menu(choices.first { $0.1 == current }?.0 ?? current, name: "Shape fill",
                 items: choices.map { ($0.0, $0.1) }, select: { ($0 as? String) == current }) { [weak self] value in
                self?.canvas.setStyle(["fill": value, "fillColor": NSNull()])
                self?.refreshProperties()
            }
        }
        if arrow {
            let heads = [("→ Filled", "solidTriangle"), ("→ Open V", "vShape"), ("→ Open triangle", "openTriangle"),
                         ("○ Circle", "openCircle"), ("⊣ Bar", "horizontalLine"), ("None", "none")]
            let head = fields["head"] as? String ?? "solidTriangle"
            let both = fields["startHead"] is String
            menu(heads.first { $0.1 == head }?.0 ?? heads[0].0, name: "Arrowhead",
                 items: heads.map { ($0.0, $0.1) }, select: { ($0 as? String) == head }) { [weak self] value in
                guard let value = value as? String else { return }
                self?.canvas.setStyle(["head": value, "startHead": both && value != "none" ? value : NSNull()])
                self?.refreshProperties()
            }
            let ends = ChromeCheckbox("Both ends")
            ends.setAccessibilityLabel("Arrowhead on both ends")
            ends.toolTip = "Put the arrowhead on both ends"
            ends.state = both ? .on : .off
            ends.target = self
            ends.action = #selector(changeBothEnds(_:))
            properties.addArrangedSubview(ends)
        }
        if dashes {
            options("Line style", key: "lineStyle", choices: Self.lineStyles)
        }
        if counter { addCounterControls() }
    }

    private func colorChoices(current: NSColor, apply: @escaping (NSColor) -> Void) -> [ChromeSwatch] {
        let swatches = Self.quickColors.map { name, hex in
            let color = Renderer.color(hex)
            let button = ChromeSwatch(name, color: color) { apply(color) }
            button.checked = Renderer.hex(current) == Renderer.hex(color)
            return button
        }
        let spectrum = swatchPicker(color: current, apply: apply)
        spectrum.checked = !swatches.contains(where: \.checked)
        return swatches + [spectrum]
    }

    private func addCounterControls() {
        let active = canvas.counterSeries
        var series = CounterSeries.existing(in: canvas.project.marks)
        if !series.contains(where: { $0.id == active.id }) { series.append(active) }
        let names = series.enumerated().map { index, entry in
            "Count \(index + 1) · \(canvas.project.marks.count { CounterSeries.matches($0, id: entry.id) }) pins"
        }
        let index = series.firstIndex { $0.id == active.id } ?? 0
        let picker = ChromeMenuButton(names[index], choices: names + ["New series", "Delete series"],
                                      selected: index, width: 150) { [weak self] choice in
            guard let self else { return }
            if choice < series.count { canvas.setCounterSeries(series[choice]) }
            else if choice == series.count { canvas.setCounterSeries(CounterSeries()) }
            else { canvas.deleteCounterSeries(active.id) }
            refreshProperties()
        }
        picker.setAccessibilityLabel("Counter series")
        let label = ShippedChrome.label("Start", size: 12)
        let start = NSTextField(string: String(active.start))
        start.font = ShippedChrome.font(12)
        start.alignment = .center
        start.setAccessibilityLabel("Start number")
        start.cell?.sendsActionOnEndEditing = true
        start.widthAnchor.constraint(equalToConstant: 54).isActive = true
        start.target = self
        start.action = #selector(changeCounterStart(_:))
        let titles = ["Numbers", "Letters", "Small letters"]
        let selected = CounterFormat.allCases.firstIndex(of: active.format) ?? 0
        let format = ChromeMenuButton(titles[selected], choices: titles, selected: selected, width: 110) { [weak self] choice in
            self?.canvas.setCounterFormat(CounterFormat.allCases[choice])
            self?.refreshProperties()
        }
        format.setAccessibilityLabel("Counter")
        for view in [picker, label, start, format] { properties.addArrangedSubview(view) }
    }

    @objc private func changeCounterStart(_ sender: NSTextField) {
        var series = canvas.counterSeries
        guard let number = Int(sender.stringValue.trimmingCharacters(in: .whitespaces)), (1...999_000).contains(number) else {
            sender.stringValue = String(series.start)
            return
        }
        guard number != series.start else { return }
        series.start = number
        canvas.setCounterSeries(series)
    }

    @objc private func changeTextOnly(_ sender: ChromeButton) {
        let mode = canvas.selectedConceal.map(ConcealMode.init(mark:)) ?? canvas.concealMode
        canvas.setConcealMode(sender.state == .on ? mode.textVariant ?? mode : mode.wholeRegion)
        window?.makeFirstResponder(canvas)
        refreshProperties()
    }

    @objc private func changeBothEnds(_ sender: ChromeButton) {
        let fields = canvas.selected.first.map { canvas.project.marks[$0].fields } ?? canvas.styleFields
        var head = fields["head"] as? String ?? "solidTriangle"
        if head == "none" { head = "solidTriangle" }
        canvas.setStyle(sender.state == .on ? ["head": head, "startHead": head] : ["startHead": NSNull()])
        refreshProperties()
    }
    @objc private func showTextFormat(_ sender: ChromeButton) {
        let fields = canvas.selected.first.map { canvas.project.marks[$0].fields } ?? canvas.styleFields
        let controls = [("Bold", "bold"), ("Italic", "italic"), ("Underline", "underline"), ("Strike", "strike")].map { title, key in
            let button = ChromeButton(title, width: 72, height: 26, run: {})
            button.checkbox = true
            button.setButtonType(.pushOnPushOff)
            button.state = fields[key] as? Bool == true ? .on : .off
            button.identifier = NSUserInterfaceItemIdentifier(key)
            button.target = self
            button.action = #selector(changeTextTrait(_:))
            return button
        }
        let traits = NSStackView(views: controls)
        let align = fields["align"] as? String ?? "left"
        let alignments = [("Left", "left", "text.alignleft"), ("Center", "center", "text.aligncenter"),
                          ("Right", "right", "text.alignright")].map { title, value, symbol in
            let button = ChromeButton(title, width: 96, height: 26, run: {})
            button.fallbackSymbol = symbol
            button.selected = align.lowercased() == value
            button.identifier = NSUserInterfaceItemIdentifier(value)
            button.target = self
            button.action = #selector(changeTextAlignment(_:))
            return button
        }
        let textColor = Renderer.color(fields["fontColor"] as? String ?? fields["color"] as? String
                                       ?? Renderer.hex(canvas.color))
        let colors = NSStackView(views: colorChoices(current: textColor) { [weak self] color in
            self?.canvas.setStyle(["fontColor": Renderer.hex(color)])
            self?.textFormatPopover?.close()
        })
        let size = (fields["fontSize"] as? NSNumber)?.intValue ?? 24
        let sizes = [12, 16, 20, 24, 32, 48, 64, 96]
        let sizeMenu = ChromeMenuButton("\(size) pt", choices: sizes.map { "\($0) pt" },
                                        selected: sizes.firstIndex(of: size) ?? -1, width: 90) { [weak self] index in
            self?.canvas.setStyle(["fontSize": sizes[index]])
        }
        sizeMenu.setAccessibilityLabel("Text size")
        let stack = NSStackView(views: [
            traits, NSStackView(views: alignments),
            NSStackView(views: [ShippedChrome.label("Font color", size: 12), colors]),
            NSStackView(views: [ShippedChrome.label("Size", size: 12), sizeMenu])
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        let host = NSViewController()
        host.view = stack
        let popover = NSPopover()
        popover.contentViewController = host
        popover.contentSize = stack.fittingSize
        popover.behavior = .transient
        popover.appearance = NSAppearance(named: .darkAqua)
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        textFormatPopover = popover
    }

    @objc private func changeTextAlignment(_ sender: ChromeButton) {
        guard let value = sender.identifier?.rawValue else { return }
        canvas.setStyle(["align": value])
        for button in sender.superview?.subviews.compactMap({ $0 as? ChromeButton }) ?? [] {
            button.selected = button === sender
        }
    }

    @objc private func changeTextTrait(_ sender: ChromeButton) {
        guard let key = sender.identifier?.rawValue else { return }
        canvas.setStyle([key: sender.state == .on])
    }

    private final class RowGhost: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    private func snapshotRow(wholeStrip: Bool) -> NSImageView? {
        guard let strip = propertiesStrip else { return nil }
        strip.layoutSubtreeIfNeeded()
        let source = wholeStrip ? strip : properties
        guard source.bounds.width > 0, source.bounds.height > 0,
              let bitmap = source.bitmapImageRepForCachingDisplay(in: source.bounds) else { return nil }
        source.cacheDisplay(in: source.bounds, to: bitmap)
        let image = NSImage(size: source.bounds.size)
        image.addRepresentation(bitmap)
        let ghost = NSImageView(image: image)
        ghost.frame = source.convert(source.bounds, to: strip)
        ghost.imageScaling = .scaleAxesIndependently
        return ghost
    }

    private func animateRowSwap(_ ghost: NSImageView, incoming: Bool) {
        guard let strip = propertiesStrip, let root = strip.superview else { return }
        rowOut.cancel()
        rowGhostHost?.removeFromSuperview()
        let host = RowGhost(frame: strip.frame)
        host.wantsLayer = true
        host.layer?.masksToBounds = true
        host.autoresizingMask = strip.autoresizingMask
        rowGhostHost = host
        host.addSubview(ghost)
        root.addSubview(host, positioned: .above, relativeTo: strip)
        let y = ghost.frame.minY
        rowOut.run(120, on: window?.screen, ease: WinShotMotion.rowOutBezier) { [weak ghost] t in
            ghost?.frame.origin.y = y - 7 * t
            ghost?.alphaValue = 1 - t
        } done: { [weak host] in host?.removeFromSuperview() }
        if incoming {
            applyRowEntrance(0)
            rowIn.run(150, on: window?.screen, ease: WinShotMotion.rowInBezier, delay: 35) { [weak self] t in
                self?.applyRowEntrance(t)
            }
        }
    }

    private func applyRowEntrance(_ progress: CGFloat) {
        properties.alphaValue = progress
        if progress < 1 { properties.wantsLayer = true }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        properties.layer?.setAffineTransform(CGAffineTransform(translationX: 0, y: 6 * (1 - progress)))
        CATransaction.commit()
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
        canvas.commitInlineText()
        do {
            applyToCard?(try Renderer.flattened(canvas.project))
            applyToCard = nil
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
        if let composerWindow, composerWindow.isVisible { composerWindow.close(); return }
        canvas.commitInlineText()
        composerWindow = BackgroundComposer.open(project: canvas.project, parent: window, saveFolder: saveFolder, report: report) { [weak self] project in
            self?.canvas.applyBackdrop(from: project)
        }
    }

    @objc private func saveProject() {
        canvas.commitInlineText()
        let panel = NSSavePanel()
        panel.directoryURL = projectURL?.deletingLastPathComponent() ?? saveFolder
        panel.allowedContentTypes = [UTType(filenameExtension: "winshot") ?? .data]
        panel.nameFieldStringValue = projectURL?.lastPathComponent ?? "Capture.winshot"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try canvas.project.write(to: url); projectURL = url; window?.title = url.lastPathComponent }
        catch { report(error) }
    }

    @objc private func exportPNG() {
        canvas.commitInlineText()
        let panel = NSSavePanel()
        panel.directoryURL = saveFolder
        panel.allowedContentTypes = [.png, .jpeg, .webP]
        panel.nameFieldStringValue = "Capture.png"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try Renderer.exportImage(canvas.project, to: url) }
        catch { report(error) }
    }

    @objc private func exportSanitized() {
        canvas.commitInlineText()
        let alert = NSAlert()
        alert.messageText = "Irreversible Sanitized Export"
        alert.informativeText = "This image replaces concealed pixels with solid black. It contains only flattened pixels."
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let panel = NSSavePanel()
        panel.directoryURL = saveFolder
        panel.allowedContentTypes = [.png, .jpeg, .webP]
        panel.nameFieldStringValue = "Sanitized Capture.png"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = switch url.pathExtension.lowercased() {
            case "webp": try RustCore.encodeWebP(Renderer.flattened(canvas.project, sanitized: true))
            case "jpg", "jpeg": try Images.jpeg(Renderer.flattened(canvas.project, sanitized: true))
            default: try Renderer.sanitizedPNG(canvas.project)
            }
            try data.write(to: url, options: .atomic)
        }
        catch { report(error) }
    }

    @objc private func exportGIF() {
        canvas.commitInlineText()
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
        let names = series.enumerated().map { index, entry in
            let count = canvas.project.marks.count { CounterSeries.matches($0, id: entry.id) }
            return "Count \(index + 1) · \(count) pins"
        } + ["New Series"]
        let activeIndex = series.firstIndex { $0.id == (selectedID ?? active.id) } ?? 0
        series.append(CounterSeries())
        let format = ChromeMenuButton("", choices: CounterFormat.allCases.map(\.rawValue))
        let start = NSTextField()
        func loadSeries(_ index: Int) {
            let value = series[index]
            start.integerValue = value.start
            format.selectItem(at: CounterFormat.allCases.firstIndex(of: value.format) ?? 0)
        }
        let seriesPicker = ChromeMenuButton(names[activeIndex], choices: names, selected: activeIndex, width: 160, changed: loadSeries)
        loadSeries(activeIndex)
        let options = NSGridView(views: [
            [NSTextField(labelWithString: "Series"), seriesPicker],
            [NSTextField(labelWithString: "Format"), format],
            [NSTextField(labelWithString: "Start at"), start]
        ])
        start.widthAnchor.constraint(greaterThanOrEqualToConstant: 90).isActive = true
        options.frame.size = options.fittingSize
        let alert = NSAlert()
        alert.messageText = "Counter Series"
        alert.accessoryView = options
        alert.addButton(withTitle: "Use Series")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Delete Series")
        let action = alert.runModal()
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

    /// Remembers which controls were used, so Apply writes nothing else. On a mixed
    /// selection the form only shows the first mark's values.
    private final class StyleEdits: NSObject, NSTextFieldDelegate {
        var keys: Set<String> = []
        func controlTextDidChange(_ note: Notification) {
            if let key = (note.object as? NSTextField)?.identifier?.rawValue { keys.insert(key) }
        }
    }

    struct StyleForm {
        let view: NSView
        /// Only what the user changed.
        let changes: () -> (fields: [String: Any], text: String)
    }

    /// The Annotation Style dialog's controls, apart from the alert that shows them.
    func annotationStyleForm() -> StyleForm {
        let values = canvas.selected.first.map { canvas.project.marks[$0].fields } ?? canvas.styleFields
        let edits = StyleEdits()
        var typed: [(String, NSTextField, String)] = []
        func watch(_ field: NSTextField, _ key: String) {
            field.identifier = NSUserInterfaceItemIdentifier(key)
            field.delegate = edits
            typed.append((key, field, field.stringValue))
        }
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
            watch(field, key)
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
            let selected = codes.firstIndex(of: values[key] as? String ?? "") ?? 0
            let popup = ChromeMenuButton(titles[selected], choices: titles, selected: selected, width: 155) { _ in
                edits.keys.insert(key)
            }
            append(label, key: key, view: popup) { codes[max(0, popup.indexOfSelectedItem)] }
        }
        let text = NSTextField(string: values["text"] as? String ?? "")
        rows.append([NSTextField(labelWithString: "Text or caption"), text])
        let family = NSTextField(string: values["fontFamily"] as? String ?? "")
        family.placeholderString = "System font"
        watch(text, "text")
        watch(family, "fontFamily")
        append("Font family", key: "fontFamily", view: family) { family.stringValue }
        var fontColor = Renderer.color(values["fontColor"] as? String ?? values["color"] as? String)
        let color = swatchPicker(color: fontColor) { fontColor = $0; edits.keys.insert("fontColor") }
        append("Font color", key: "fontColor", view: color) { Renderer.hex(fontColor) }
        let traits = NSStackView()
        for (title, key) in [("Bold", "bold"), ("Italic", "italic"), ("Underline", "underline"), ("Strike", "strike"),
                             ("Curve polyline segments", "polylineCurved")] {
            let button = ChromeButton(title, width: key == "polylineCurved" ? 190 : 76) { edits.keys.insert(key) }
            button.checkbox = true
            button.setButtonType(.pushOnPushOff)
            button.state = values[key] as? Bool == true ? .on : .off
            read.append((key, { button.state == .on }))
            if key == "polylineCurved" { rows.append([NSView(), button]) }
            else { traits.addArrangedSubview(button) }
        }
        rows.append([NSView(), traits])
        let stack = NSGridView(views: rows)
        stack.frame = CGRect(x: 0, y: 0, width: 404, height: 410)
        return StyleForm(view: stack) {
            var changed = edits.keys
            for (key, field, initial) in typed where field.stringValue != initial { changed.insert(key) }
            var fields: [String: Any] = [:]
            for (key, value) in read where changed.contains(key) { fields[key] = value() }
            return (fields, changed.contains("text") ? text.stringValue : "")
        }
    }

    @objc private func annotationStyle() {
        // The dialog applies to finished marks, including the one just being typed.
        if canvas.isEditingText, let typed = canvas.commitInlineText() { canvas.select(IndexSet(integer: typed)) }
        let form = annotationStyleForm()
        let alert = NSAlert()
        alert.messageText = "Annotation Style"
        alert.accessoryView = form.view
        alert.addButton(withTitle: "Apply")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        applyStyle(form)
    }

    func applyStyle(_ form: StyleForm) {
        let edited = form.changes()
        if !edited.fields.isEmpty || !edited.text.isEmpty { canvas.setStyle(edited.fields, text: edited.text) }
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
        let titles = ["Freeform"] + AspectPreset.all.map(\.title)
        let selected = AspectPreset.all.firstIndex { $0.ratio == canvas.cropRatio }.map { $0 + 1 } ?? 0
        let ratios = ChromeMenuButton(titles[selected], choices: titles, selected: selected, width: 175)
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
        canvas.commitInlineText()
        do {
            try Images.copyPNG(Images.png(Renderer.flattened(canvas.project)), to: clipboard)
            return true
        } catch {
            report(error)
            return false
        }
    }

    @objc private func pinImage() {
        canvas.commitInlineText()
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
private final class FlippedEditorDocument: NSView {
    override var isFlipped: Bool { true }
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

private final class ConcealStrengthSlider: ChromeSlider {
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

private final class ColorChoiceAction: NSObject {
    let apply: (NSColor) -> Void
    init(_ apply: @escaping (NSColor) -> Void) { self.apply = apply }
}
