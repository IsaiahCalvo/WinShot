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
    private static let toolbarHeight: CGFloat = 44
    private static let row2Height: CGFloat = 34
    private static let viewportTopGap: CGFloat = 6
    private static let row2ReservedHeight: CGFloat = row2Height + viewportTopGap
    private static let footerHeight: CGFloat = 42
    private static let railWidth: CGFloat = 48

    private(set) var hasToolbar = false
    private(set) weak var zoomReadout: NSTextField?
    private weak var canvasSizeLabel: NSTextField?
    private weak var canvasFillChip: ChromeButton?
    private(set) weak var copyButton: ChromeButton?
    private let copyMotion = WinShotMotion.Tween()
    private var copyInProgress = false
    private var copyHandoffWorkItem: DispatchWorkItem?
    static let copyConfirmationMilliseconds = 360
    static let copyLandingMilliseconds = 220
    var copyLanding: ((CGImage, NSScreen?) -> (frame: CGRect, reveal: () -> Void)?)?
    var originCardFrame: (() -> CGRect?)?
    var suggestedDragFilename: String?
    private weak var fitMenuButton: ChromeButton?
    private lazy var fitGlyphAnimator = MorphIconAnimator()
    private var currentFitGlyph = "FitPage"
    private var viewportSize: CGSize = .zero
    let canvas: EditorCanvas

    // Row 1 toolbar elements
    private lazy var groupStrip = NSStackView()
    private weak var toolSlotDivider: NSView?
    private var toolButtons: [EditorTool: ChromeButton] = [:]
    private var groupButtons: [ChromeButton] = []

    // Exact Windows group state & last-used tool memory (EditorWindow.xaml.cs:1427-1499)
    private(set) var lastDrawTool: EditorTool = .pen
    private(set) var lastShapeTool: EditorTool = .rectangle
    private(set) var lastTextTool: EditorTool = .text
    private(set) var lastEffectsTool: EditorTool = .redact
    private(set) var imageGroupOpen = false
    private var eraserPartial = false

    // Row 2 settings band
    private lazy var properties = NSStackView()
    private weak var propertiesStrip: NSView?
    private weak var propertiesCenterHost: NSView?
    private let rowIn = WinShotMotion.Tween()
    private let rowOut = WinShotMotion.Tween()
    private var rowSignature: [String] = []
    private weak var rowGhostHost: NSView?

    // Selection Quick Bar (36 px, Windows QuickBar.cs)
    private weak var selectionBar: NSView?
    private weak var qbColorGroup: NSStackView?
    private var qbColorDots: [(ChromeSwatch, NSColor)] = []
    private weak var qbPaintBtn: ChromeSwatch?
    private weak var qbDividerA: NSView?
    private weak var qbLineBtn: ChromeButton?
    private weak var qbDividerB: NSView?
    private weak var qbDuplicateBtn: ChromeButton?
    private weak var qbDeleteBtn: ChromeButton?
    private weak var qbDividerC: NSView?
    private weak var qbMoreBtn: ChromeButton?
    private var quickBarContextMenuOpen = false

    // Popovers
    private(set) var colorPicker: ChromeColorPicker?
    private var sizePopover: SizeCardPopover?
    private var alignPopover: AlignGridPopover?
    private var quickBarLinePopover: QuickBarLineCardPopover?
    private(set) var canvasFillPopover: CanvasFillPopover?
    private var formatOverflowPopover: NSPopover?
    private(set) var shortcutWindow: NSWindow?
    private var composerWindow: NSWindow?
    private weak var rail: NSView?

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
            // Reserve Row 2's 34 px height + 6 px top margin above the canvas viewport (EditorWindow.xaml:389-393).
            scroller.frame = CGRect(x: 0, y: footerHeight, width: root.bounds.width - railWidth,
                                    height: root.bounds.height - footerHeight - toolbarHeight - row2ReservedHeight)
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
         dockLeft: Bool? = nil, zoomMode: EditorCanvas.ZoomMode = .fit, saveFolder: URL? = nil,
         preferences: UserDefaults = .standard, clipboard: NSPasteboard = .general,
         deferToolbar: Bool = false, pin: @escaping (CGImage) -> Void, report: @escaping (Error) -> Void) {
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
        canvas.openBackground = { [weak self] in self?.background() }
        canvas.openAddImage = { [weak self] in self?.addImage() }
        canvas.contextMenuVisibilityChanged = { [weak self] open in
            self?.quickBarContextMenuOpen = open
            self?.positionSelectionBar()
        }
        profile?.mark("canvas_ready")
        NotificationCenter.default.addObserver(self, selector: #selector(windowWillClose(_:)),
                                               name: NSWindow.willCloseNotification, object: window)
        // AppKit may switch to permanent scrollbars as the window appears.
        // Keep the image fitted even before the toolbar is installed.
        let clip = window.scroller.contentView
        clip.postsBoundsChangedNotifications = true
        clip.postsFrameChangedNotifications = true
        for name in [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(viewportChanged(_:)), name: name, object: clip)
        }
        // makeWindow already reserves both rows, the footer and the zoom rail.
        // A caller constructing an offscreen editor still gets all controls synchronously.
        if !deferToolbar {
            profile?.mark("toolbar_begin")
            installToolbar()
            profile?.mark("toolbar_end")
        }
        window.contentView?.layoutSubtreeIfNeeded()
        window.scroller.tile()
        viewportSize = window.scroller.contentView.bounds.size
        canvas.fitZoom(mode: zoomMode == .manual ? .fit : zoomMode)
        canvas.firstDraw = { [weak self] in
            profile?.mark("image_drawn")
            DispatchQueue.main.async { [weak self] in
                if deferToolbar, let self, self.window?.isVisible == true {
                    profile?.mark("toolbar_begin")
                    self.installToolbar()
                    self.canvas.zoomChanged?(self.canvas.zoomScale)
                    self.window?.contentView?.layoutSubtreeIfNeeded()
                    profile?.mark("toolbar_end")
                }
                profile?.mark("display_turn_end")
                profile?.finish()
            }
        }
    }

    func displayCanvas() {
        canvas.displayIfNeeded()
    }

    // MARK: - Group & Tool Mapping (Windows EditorShellContract + EditorWindow.xaml.cs)

    static func groupIndex(for tool: EditorTool) -> Int? {
        switch tool {
        case .pen, .highlighter, .eraser, .partialEraser: return 0
        case .rectangle, .ellipse, .polygon, .cloud, .polyline, .line, .arrow, .step: return 1
        case .text, .callout: return 2
        case .redact, .spotlight, .magnifier: return 3
        default: return nil
        }
    }

    static func toolForAnnotation(_ kind: String) -> EditorTool? {
        switch kind {
        case "freehand": return .pen
        case "highlighter": return .highlighter
        case "rectangle": return .rectangle
        case "ellipse": return .ellipse
        case "polygon": return .polygon
        case "polyline": return .polyline
        case "line": return .line
        case "arrow", "curvedArrow": return .arrow
        case "step": return .step
        case "text": return .text
        case "callout": return .callout
        case "redact": return .redact
        case "spotlight": return .spotlight
        case "magnifier": return .magnifier
        default: return nil
        }
    }

    /// Exact Windows SurveyRow.UsesQuickColourDots: pen, highlighter, arrow, line, polyline.
    static func usesQuickColorDots(_ kind: String) -> Bool {
        ["pen", "freehand", "highlighter", "arrow", "curvedArrow", "line", "polyline"].contains(kind)
    }

    private func rememberGroupTool(_ tool: EditorTool) {
        switch Self.groupIndex(for: tool) {
        case 0:
            lastDrawTool = tool
            if tool == .partialEraser { eraserPartial = true }
            else if tool == .eraser { eraserPartial = false }
        case 1: lastShapeTool = tool
        case 2: lastTextTool = tool
        case 3: lastEffectsTool = tool
        default: break
        }
    }

    /// Exact Windows group-chip click semantics (EditorWindow.xaml.cs:1427-1499).
    func clickGroupChip(_ index: Int) {
        switch index {
        case 0:
            if Self.groupIndex(for: canvas.currentTool) != 0 || imageGroupOpen {
                armTool(lastDrawTool)
            }
            imageGroupOpen = false
        case 1:
            if Self.groupIndex(for: canvas.currentTool) != 1 || imageGroupOpen {
                armTool(lastShapeTool)
            }
            imageGroupOpen = false
        case 2:
            if Self.groupIndex(for: canvas.currentTool) != 2 || imageGroupOpen {
                armTool(lastTextTool)
            }
            imageGroupOpen = false
        case 3:
            if Self.groupIndex(for: canvas.currentTool) != 3 || imageGroupOpen {
                armTool(lastEffectsTool)
            }
            imageGroupOpen = false
        case 4:
            if canvas.currentTool == .crop {
                return
            }
            if canvas.currentTool != .select && canvas.currentTool != .pan {
                canvas.currentTool = .select
            }
            imageGroupOpen.toggle()
        default: break
        }
        updateTools()
        refreshProperties()
        window?.makeFirstResponder(canvas)
    }

    func armTool(_ tool: EditorTool) {
        rememberGroupTool(tool)
        if tool == .select || tool == .pan { imageGroupOpen = false }
        if canvas.currentTool == tool {
            updateTools()
            refreshProperties()
        } else {
            canvas.currentTool = tool
        }
        window?.makeFirstResponder(canvas)
    }

    /// Which group's tools Row 1 shows right of the 5 centered chips (nil for none, 0..4 for groups, 5 for Select modes).
    func activeToolBarGroup() -> Int? {
        if canvas.currentTool == .crop { return 4 }
        if let armed = Self.groupIndex(for: canvas.currentTool) {
            imageGroupOpen = false
            return armed
        }
        if imageGroupOpen { return 4 }
        if canvas.currentTool == .select || canvas.currentTool == .pan || canvas.currentTool == .lasso || canvas.currentTool == .textSelect {
            if let first = canvas.selected.first, !canvas.isEditingText,
               let picked = Self.toolForAnnotation(canvas.project.marks[first].kind),
               let group = Self.groupIndex(for: picked) {
                return group
            }
            if canvas.currentTool == .select || canvas.currentTool == .lasso || canvas.currentTool == .textSelect {
                return 5
            }
        }
        return nil
    }

    // MARK: - Toolbar Installation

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

        @inline(never) func glyph(_ title: String, _ icon: String, width: CGFloat = 28, height: CGFloat = 28,
                                  tooltip: String? = nil, _ run: @escaping () -> Void) -> ChromeButton {
            let button = ChromeButton(title, glyph: icon, width: width, height: height, glyphOnly: true, run: run)
            button.focusRingType = .default
            button.toolTip = tooltip ?? title
            return button
        }

        @inline(never) func divider(height: CGFloat = 22) -> NSView {
            let rule = ShippedChrome.surface(ShippedChrome.line)
            rule.translatesAutoresizingMaskIntoConstraints = false
            rule.widthAnchor.constraint(equalToConstant: 1).isActive = true
            rule.heightAnchor.constraint(equalToConstant: height).isActive = true
            return rule
        }

        // Top toolbar (44 px)
        let top = ShippedChrome.surface(ShippedChrome.chrome)
        top.frame = CGRect(x: 0, y: root.bounds.height - Self.toolbarHeight,
                           width: root.bounds.width, height: Self.toolbarHeight)
        top.autoresizingMask = [.width, .minYMargin]
        root.addSubview(top)
        let topLine = ShippedChrome.surface(ShippedChrome.line)
        topLine.frame = CGRect(x: 0, y: 0, width: top.bounds.width, height: 1)
        topLine.autoresizingMask = .width
        top.addSubview(topLine)

        // Left utility controls: Undo, Redo, divider, Crop, Rotate CW
        let crop = glyph("Crop", "Crop", tooltip: "Crop") { [weak self] in self?.toggleCropTool() }
        crop.accentGlyphOnSelect = true
        crop.selectedFace = ShippedChrome.line // #1FFFFFFF wash (PaintCropChrome)
        crop.selectedEdge = .clear
        crop.selectedInk = ShippedChrome.accent // #0A84FF accent glyph
        crop.setAccessibilityLabel("Crop and resize")
        toolButtons[.crop] = crop
        let rotateCw = glyph("Rotate 90° clockwise", "Rotate", tooltip: "Rotate 90° clockwise") { [weak self] in
            self?.rotateRight()
        }
        rotateCw.setAccessibilityLabel("Rotate clockwise")
        _ = place([
            glyph("Undo", "Undo", tooltip: "Undo") { [weak self] in self?.undo() },
            glyph("Redo", "Redo", tooltip: "Redo") { [weak self] in self?.redo() },
            divider(height: 22),
            crop,
            rotateCw
        ], in: top, x: 78, y: 8)

        // Center ONLY the 5 group chips (36×36, 3px horizontal margin each side -> 6px spacing, 17pt glyph,
        // corner radius 6, transparent background + #0A84FF accent glyph when lit)
        let groups: [(String, String)] = [
            ("Draw", "DrawGroup"),
            ("Shapes", "Shapes"),
            ("Text", "TextGroup"),
            ("Effects", "Effects"),
            ("Image", "Photo")
        ]
        groupButtons = groups.enumerated().map { index, entry in
            let chip = ChromeButton(entry.0, glyph: entry.1, width: 36, height: 36, glyphOnly: true) { [weak self] in
                self?.clickGroupChip(index)
            }
            chip.glyphSize = 17
            chip.radius = 6
            chip.accentGlyphOnSelect = true
            chip.selectedFace = .clear
            chip.selectedEdge = .clear
            chip.selectedInk = ShippedChrome.accent
            chip.focusRingType = .default
            chip.toolTip = entry.0
            chip.setAccessibilityLabel(entry.0)
            return chip
        }
        let centerChips = NSStackView(views: groupButtons)
        centerChips.setAccessibilityIdentifier("editor-tool-cluster")
        centerChips.spacing = 6 // 3px horizontal margin on each side of each 36×36 chip
        centerChips.translatesAutoresizingMaskIntoConstraints = false
        top.addSubview(centerChips)

        // Hang [Pan, Select, left divider (margin 7 left, 4 right)] off the LEFT of the 5 centered chips
        let pan = glyph("Pan", "Pan", tooltip: "Pan") { [weak self] in self?.armTool(.pan) }
        pan.hoverLift = true
        pan.hoverShadow = true
        pan.hoverRing = true
        let select = glyph("Select", "Cursor", tooltip: "Select") { [weak self] in self?.armTool(.select) }
        select.hoverLift = true
        select.hoverShadow = true
        select.hoverRing = true
        toolButtons[.pan] = pan
        toolButtons[.select] = select

        let leftDivider = divider(height: 22)
        leftDivider.setAccessibilityIdentifier("editor-pan-select-divider")
        let panSelectStack = NSStackView(views: [pan, select])
        panSelectStack.spacing = 6
        panSelectStack.translatesAutoresizingMaskIntoConstraints = false
        top.addSubview(panSelectStack)
        top.addSubview(leftDivider)

        // Hang [ToolSlotDivider (1×22, margin 4 left / 6 right), expanded group tools] off the RIGHT of the 5 centered chips
        let slotDivider = divider(height: 22)
        slotDivider.setAccessibilityIdentifier("editor-tool-slot-divider")
        top.addSubview(slotDivider)
        toolSlotDivider = slotDivider

        groupStrip.spacing = 6 // 3px margin each side of strip buttons
        groupStrip.translatesAutoresizingMaskIntoConstraints = false
        groupStrip.setAccessibilityIdentifier("editor-group-tools")
        top.addSubview(groupStrip)

        // Exact Windows margins:
        // Select -> leftDivider = 10px; leftDivider -> first chip = 12px;
        // last chip -> ToolSlotDivider = 7px; ToolSlotDivider -> first tool = 9px.
        NSLayoutConstraint.activate([
            centerChips.centerXAnchor.constraint(equalTo: top.centerXAnchor),
            centerChips.centerYAnchor.constraint(equalTo: top.centerYAnchor),

            leftDivider.trailingAnchor.constraint(equalTo: centerChips.leadingAnchor, constant: -12),
            leftDivider.centerYAnchor.constraint(equalTo: top.centerYAnchor),

            panSelectStack.trailingAnchor.constraint(equalTo: leftDivider.leadingAnchor, constant: -10),
            panSelectStack.centerYAnchor.constraint(equalTo: top.centerYAnchor),

            slotDivider.leadingAnchor.constraint(equalTo: centerChips.trailingAnchor, constant: 7),
            slotDivider.centerYAnchor.constraint(equalTo: top.centerYAnchor),

            groupStrip.leadingAnchor.constraint(equalTo: slotDivider.trailingAnchor, constant: 9),
            groupStrip.centerYAnchor.constraint(equalTo: top.centerYAnchor)
        ])

        // Canvas context menu
        let commands = NSMenu()
        commands.addItem(withTitle: "Actions", action: nil, keyEquivalent: "")
        menuNeedsUpdate(commands)
        commands.removeItem(at: 0)
        commands.delegate = self
        canvas.menu = commands
        canvas.saveProject = { [weak self] in self?.saveProject() }
        canvas.saveImage = { [weak self] in self?.exportPNG() }
        canvas.copyImage = { [weak self] in self?.copyImage() }

        // Row 2: Flat 34 px band with subtle bottom hairline (#1FFFFFFF) and 48 px left inset (centering under the 5 chips!)
        let strip = PropertiesOverlay()
        strip.setAccessibilityIdentifier("editor-properties")
        strip.wantsLayer = true
        strip.layer?.backgroundColor = ShippedChrome.chrome.cgColor
        strip.layer?.masksToBounds = true
        strip.frame = CGRect(x: 0, y: top.frame.minY - Self.row2Height,
                             width: root.bounds.width - Self.railWidth, height: Self.row2Height)
        strip.autoresizingMask = [.width, .minYMargin]
        root.addSubview(strip)

        let stripLine = ShippedChrome.surface(ShippedChrome.line)
        stripLine.frame = CGRect(x: 0, y: 0, width: strip.bounds.width, height: 1)
        stripLine.autoresizingMask = .width
        strip.addSubview(stripLine)

        let centerHost = NSView()
        centerHost.translatesAutoresizingMaskIntoConstraints = false
        strip.addSubview(centerHost)
        propertiesCenterHost = centerHost

        properties.translatesAutoresizingMaskIntoConstraints = false
        properties.setAccessibilityIdentifier("editor-properties-row")
        properties.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        centerHost.addSubview(properties)
        NSLayoutConstraint.activate([
            centerHost.leadingAnchor.constraint(equalTo: strip.leadingAnchor, constant: Self.railWidth),
            centerHost.trailingAnchor.constraint(equalTo: strip.trailingAnchor),
            centerHost.topAnchor.constraint(equalTo: strip.topAnchor),
            centerHost.bottomAnchor.constraint(equalTo: strip.bottomAnchor),
            properties.centerXAnchor.constraint(equalTo: centerHost.centerXAnchor),
            properties.centerYAnchor.constraint(equalTo: centerHost.centerYAnchor)
        ])
        propertiesStrip = strip

        // Footer (42 px, spans Column 0 left of the 48 px Zoom Rail — matching EditorWindow.xaml Grid.Row=2 Grid.Column=0)
        let footer = ShippedChrome.surface(ShippedChrome.chrome)
        footer.setAccessibilityIdentifier("editor-footer")
        footer.frame = CGRect(x: 0, y: 0, width: root.bounds.width - Self.railWidth, height: Self.footerHeight)
        footer.autoresizingMask = .width
        root.addSubview(footer)
        let footerLine = ShippedChrome.surface(ShippedChrome.line)
        footerLine.frame = CGRect(x: 0, y: footer.bounds.maxY - 1, width: footer.bounds.width, height: 1)
        footerLine.autoresizingMask = .width
        footer.addSubview(footerLine)

        let saveBtn = glyph("Save as", "Download", tooltip: "Save as… (⌘⇧S)") { [weak self] in self?.exportPNG() }
        let done = ChromeButton("Done", width: 72, height: 30) { [weak self] in
            guard let self, !copyInProgress, let flattened = copyFlattenedImage() else { return }
            copyInProgress = true
            applyToCard?(flattened)
            applyToCard = nil
            close()
        }
        done.makePrimary()
        done.focusRingType = .default
        done.radius = 6
        done.font = ShippedChrome.font(13, weight: .semibold)
        done.toolTip = "Copy and close"
        _ = place([saveBtn, done], in: footer, x: 12, y: 6, spacing: 6)

        let drag = EditorDragButton(filename: { [weak self] in
            self?.suggestedDragFilename ?? self?.projectURL?.lastPathComponent ?? DragPNG.filename()
        }, report: report, image: { [weak self] in
            guard let self else { return nil }
            canvas.commitInlineText()
            do { return try Renderer.flattened(canvas.project) } catch { report(error); return nil }
        })
        let dragBar = place([drag], in: footer, x: 0, y: 6, mask: [.minXMargin, .maxXMargin])
        dragBar.frame.origin.x = (footer.bounds.width - dragBar.frame.width) / 2

        let sizeReadout = ShippedChrome.label("", size: 12, color: ShippedChrome.muted)
        sizeReadout.setAccessibilityLabel("Canvas size in pixels")
        sizeReadout.toolTip = "Canvas size in pixels"
        canvasSizeLabel = sizeReadout

        let fillChip = ChromeButton("Canvas: Auto", width: 112, height: 26) { [weak self] in
            self?.showCanvasFillPopover()
        }
        fillChip.face = ShippedChrome.raised
        fillChip.edge = ShippedChrome.line
        fillChip.font = ShippedChrome.font(11)
        fillChip.radius = 6
        fillChip.toolTip = "Expanded canvas fill"
        fillChip.setAccessibilityIdentifier("editor-canvas-fill-chip")
        fillChip.isHidden = true
        canvasFillChip = fillChip

        let pinBtn = glyph("Pin to screen", "Pin", tooltip: "Pin to screen") { [weak self] in self?.pinImage() }
        let copyBtn = glyph("Copy", "Copy", tooltip: "Copy to clipboard (⌘C)") { [weak self] in self?.copyImage() }
        copyButton = copyBtn
        let centerBtn = glyph("Fit and center", "FitScreen", tooltip: "Fit & center (⌘0)") { [weak self] in
            self?.canvas.fitZoom()
        }
        let rightStack = NSStackView(views: [sizeReadout, fillChip, pinBtn, copyBtn, centerBtn])
        rightStack.spacing = 6
        rightStack.setCustomSpacing(12, after: sizeReadout)
        rightStack.alignment = .centerY
        rightStack.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(rightStack)
        NSLayoutConstraint.activate([
            rightStack.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -12),
            rightStack.centerYAnchor.constraint(equalTo: footer.centerYAnchor)
        ])

        // Right Zoom Rail (48 px wide, spans rows 1-2 below TopToolbar to bottom of window)
        let rail = ShippedChrome.surface(ShippedChrome.chrome)
        self.rail = rail
        rail.setAccessibilityIdentifier("editor-zoom-rail")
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
        zoom.toolTip = "Zoom level — click to type a percentage"
        zoom.target = self
        zoom.action = #selector(changeZoom(_:))
        zoom.widthAnchor.constraint(equalToConstant: 44).isActive = true
        zoomReadout = zoom
        canvas.zoomChanged = { [weak self, weak zoom] scale in
            zoom?.stringValue = "\(Int((scale * 100).rounded()))%"
            self?.syncFitMenuButton()
        }

        let snap = glyph("Snapping", canvas.snaps ? "Snapping" : "SnappingOff", width: 32, height: 28,
                         tooltip: canvas.snaps ? "Snapping: On (Shift+S)" : "Snapping: Off (Shift+S)") { [weak self] in
            self?.toggleSnap()
        }
        canvas.snappingChanged = { [weak snap] on in
            snap?.setGlyph(on ? "Snapping" : "SnappingOff", morph: true)
            snap?.toolTip = on ? "Snapping: On (Shift+S)" : "Snapping: Off (Shift+S)"
        }

        // FitMenuBtn (36×28): left chevron + dynamic fit-mode icon, tooltip "Page fit: Fit page/width/height"
        let fitBtn = ChromeButton("Fit options", width: 36, height: 28, glyphOnly: true) { [weak self] in
            self?.showFitMenu()
        }
        fitBtn.setAccessibilityIdentifier("editor-fit-menu-btn")
        fitBtn.focusRingType = .default
        fitMenuButton = fitBtn
        syncFitMenuButton()

        let railRule = ShippedChrome.surface(ShippedChrome.line)
        railRule.translatesAutoresizingMaskIntoConstraints = false
        railRule.widthAnchor.constraint(equalToConstant: 24).isActive = true
        railRule.heightAnchor.constraint(equalToConstant: 1).isActive = true

        let zoomInBtn = glyph("Zoom in", "Plus", width: 32, height: 28, tooltip: "Zoom in") { [weak self] in
            self?.canvas.changeZoom(by: 1.15)
        }
        zoomInBtn.glyphSize = 14
        let zoomOutBtn = glyph("Zoom out", "Minus", width: 32, height: 28, tooltip: "Zoom out") { [weak self] in
            self?.canvas.changeZoom(by: 1 / 1.15)
        }
        zoomOutBtn.glyphSize = 14

        let railButtons = NSStackView(views: [zoomInBtn, zoom, zoomOutBtn, railRule, fitBtn, snap])
        railButtons.orientation = .vertical
        railButtons.alignment = .centerX
        railButtons.spacing = 4
        railButtons.translatesAutoresizingMaskIntoConstraints = false
        rail.addSubview(railButtons)
        NSLayoutConstraint.activate([
            railButtons.centerXAnchor.constraint(equalTo: rail.centerXAnchor),
            railButtons.bottomAnchor.constraint(equalTo: rail.bottomAnchor, constant: -8)
        ])

        // Wire canvas callbacks
        canvas.toolChanged = { [weak self] tool in
            guard let self else { return }
            rememberGroupTool(tool)
            if tool == .select || tool == .pan { imageGroupOpen = false }
            updateTools()
            refreshProperties()
        }
        canvas.selectionChanged = { [weak self] in
            self?.updateTools()
            self?.refreshProperties()
        }
        canvas.cropChanged = { [weak self] in self?.refreshProperties() }
        canvas.selectionGeometryChanged = { [weak self] in self?.positionSelectionBar() }
        canvas.canvasSizeChanged = { [weak self] _ in
            self?.updateCanvasSizeReadout()
            self?.updateTools()
        }
        installSelectionBar(in: root)
        updateCanvasSizeReadout()
        updateTools()
        refreshProperties()
    }

    private func syncFitMenuButton() {
        guard let fitBtn = fitMenuButton else { return }
        let (iconName, label): (String, String) = switch canvas.zoomMode {
        case .fitWidth: ("FitWidth", "Page fit: Fit width")
        case .fitHeight: ("FitHeight", "Page fit: Fit height")
        default: ("FitPage", "Page fit: Fit page")
        }
        let previousGlyph = currentFitGlyph
        currentFitGlyph = iconName
        if previousGlyph != iconName {
            _ = fitGlyphAnimator.morph(from: previousGlyph, to: iconName, screen: window?.screen) { [weak fitBtn] in
                fitBtn?.needsDisplay = true
            }
        }
        fitBtn.toolTip = label
        fitBtn.ink = canvas.zoomMode == .manual ? ShippedChrome.muted : ShippedChrome.ink
        fitBtn.customGlyphDraw = { [weak self, weak fitBtn] rect, col in
            // Left chevron (12×12 at 1.25 stroke) + centered 16×16 fit icon
            let chev = NSBezierPath()
            chev.lineWidth = 1.25
            chev.lineCapStyle = .round
            chev.lineJoinStyle = .round
            let cx = rect.minX + 6
            let cy = rect.midY
            chev.move(to: CGPoint(x: cx + 2, y: cy + 3.5))
            chev.line(to: CGPoint(x: cx - 1.5, y: cy))
            chev.line(to: CGPoint(x: cx + 2, y: cy - 3.5))
            col.setStroke()
            chev.stroke()
            let iconRect = CGRect(x: rect.midX - 5, y: rect.midY - 8, width: 16, height: 16)
            if let self, self.fitGlyphAnimator.isAnimating, let cg = NSGraphicsContext.current?.cgContext {
                self.fitGlyphAnimator.draw(in: iconRect, context: cg, color: col, isFlipped: fitBtn?.isFlipped ?? true)
            } else if let img = ShippedGlyph.image(iconName, size: 16, color: col) {
                img.draw(in: iconRect)
            }
        }
    }

    private func showFitMenu() {
        guard let fitBtn = fitMenuButton else { return }
        let menu = NSMenu()
        let entries: [(String, String, EditorCanvas.ZoomMode, Int)] = [
            ("Fit page", "FitPage", .fit, 0),
            ("Fit width", "FitWidth", .fitWidth, 1),
            ("Fit height", "FitHeight", .fitHeight, 2)
        ]
        for (title, glyphName, mode, axis) in entries {
            let item = PropertyMenuItem(title: title) { [weak self] in
                self?.canvas.fitZoom(axis: axis)
                self?.syncFitMenuButton()
            }
            item.image = ShippedGlyph.image(glyphName, size: 16, color: ShippedChrome.ink)
            item.state = canvas.zoomMode == mode ? .on : .off
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: CGPoint(x: -140, y: fitBtn.bounds.maxY), in: fitBtn)
    }

    var canvasFillMode: CanvasFillMode { Renderer.canvasFillMode(for: canvas.project) }

    var canvasFillChipTitle: String {
        let mode = canvasFillMode
        if mode == .custom {
            return "Canvas: \(Renderer.customCanvasFillHex(for: canvas.project).uppercased())"
        }
        return "Canvas: \(mode.rawValue)"
    }

    func setCanvasFillMode(_ mode: CanvasFillMode, customHex: String? = nil) {
        canvas.setCanvasFillMode(mode, customHex: customHex)
        updateCanvasSizeReadout()
    }

    func showCanvasFillPopover() {
        if let existing = canvasFillPopover, existing.isShown {
            existing.performClose(nil)
            return
        }
        guard let anchor = canvasFillChip else { return }
        let autoColor = Renderer.canvasFillColor(for: canvas.project, mode: .auto)
        let customHex = Renderer.customCanvasFillHex(for: canvas.project)
        let popover = CanvasFillPopover(currentMode: canvasFillMode, autoColor: autoColor, customHex: customHex) { [weak self] mode, hex in
            self?.setCanvasFillMode(mode, customHex: hex)
        }
        canvasFillPopover = popover
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
    }

    private func updateCanvasSizeReadout() {
        let bounds = Renderer.canvasBounds(canvas.project)
        let size = bounds.size
        canvasSizeLabel?.stringValue = "\(Int(size.width.rounded())) × \(Int(size.height.rounded())) px"
        let expanded = canvas.project.backdrop == nil && (bounds != canvas.project.sourceBounds
            || canvas.project.documentFields["macPaddedCanvas"] as? Bool == true)
        canvasFillChip?.isHidden = !expanded
        if !expanded {
            canvasFillPopover?.performClose(nil)
            return
        }
        guard let chip = canvasFillChip else { return }
        let title = canvasFillChipTitle
        let swatchColor = Renderer.canvasFillColor(for: canvas.project)
        let font = ShippedChrome.font(11)
        let textW = ceil((title as NSString).size(withAttributes: [.font: font]).width)
        chip.title = title
        chip.setAccessibilityLabel(title)
        chip.setFixedSize(CGSize(width: max(96, 8 + 12 + 6 + textW + 10), height: 26))
        chip.customGlyphDraw = { rect, col in
            let dot = CGRect(x: rect.minX + 8, y: rect.midY - 6, width: 12, height: 12)
            let oval = NSBezierPath(ovalIn: dot)
            NSGraphicsContext.saveGraphicsState()
            oval.addClip()
            if swatchColor.alphaComponent == 0 {
                ChromeSwatch.drawCheckerboard(in: dot, square: 3)
            } else {
                swatchColor.setFill()
                dot.fill()
            }
            NSGraphicsContext.restoreGraphicsState()
            ShippedChrome.color(0x55FFFFFF).setStroke()
            oval.lineWidth = 1
            oval.stroke()
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: col]
            let sz = (title as NSString).size(withAttributes: attrs)
            (title as NSString).draw(at: CGPoint(x: dot.maxX + 6, y: rect.midY - sz.height / 2), withAttributes: attrs)
        }
        chip.needsDisplay = true
    }

    /// Retained as a no-op API for WinShotApp preferences compatibility (non-Windows favorites dock removed).
    func setDockLeft(_ left: Bool) {
        dockLeft = left
    }

    private func toggleCropTool() {
        if canvas.currentTool == .crop {
            canvas.cancelCrop()
            armTool(.select)
        } else {
            armTool(.crop)
        }
    }

    @inline(never) private func stripToolButton(_ tool: EditorTool, title: String, icon: String, tooltip: String) -> ChromeButton {
        let button = ChromeButton(title, glyph: icon, width: 28, height: 28, glyphOnly: true) { [weak self] in
            guard let self else { return }
            if tool == .eraser {
                armTool(eraserPartial ? .partialEraser : .eraser)
            } else {
                armTool(tool)
            }
        }
        button.focusRingType = .default
        button.hoverShadow = true
        button.hoverRing = false
        button.pressFace = ShippedChrome.color(0x2E000000)
        button.toolTip = tooltip
        button.setAccessibilityLabel(title)
        if tool == .eraser {
            button.selected = canvas.currentTool == .eraser || canvas.currentTool == .partialEraser
        } else {
            button.selected = canvas.currentTool == tool
        }
        return button
    }

    // Exact Windows sub-tools in every group (EditorWindow.xaml:228-380)
    // Draw: 3 tools ONLY (Pen, Highlighter, Eraser — NO PartialEraser button!)
    // Shapes: Rectangle, Ellipse, Polygon, Cloud, Polyline, Line, Arrow, Counter
    // Text: Text, Callout
    // Effects: 3 tools ONLY (Redact, Spotlight, Magnifier — NO duplicate Counter!)
    private let groupedTools: [[(tool: EditorTool, title: String, icon: String, tooltip: String)]] = [
        [(.pen, "Pen", "Pen", "Pen"),
         (.highlighter, "Highlighter", "Highlighter", "Highlighter"),
         (.eraser, "Eraser", "Eraser", "Eraser")],
        [(.rectangle, "Rectangle", "Rect", "Rectangle"),
         (.ellipse, "Ellipse", "Ellipse", "Ellipse"),
         (.polygon, "Polygon", "Polygon", "Polygon"),
         (.cloud, "Cloud", "ShapeCloud", "Cloud"),
         (.polyline, "Polyline", "Polyline", "Polyline"),
         (.line, "Line", "Line", "Line"),
         (.arrow, "Arrow", "Arrow", "Arrow"),
         (.step, "Counter", "Counter", "Counter")],
        [(.text, "Text", "TextBox", "Text"),
         (.callout, "Callout", "Callout", "Callout")],
        [(.redact, "Redact", "Pixelate", "Redact (X)"),
         (.spotlight, "Spotlight", "Spotlight", "Spotlight"),
         (.magnifier, "Magnify", "Magnifier", "Magnify (Shift+M)")],
        [],
        [(.select, "Box select", "SelectBox", "Box select"),
         (.lasso, "Lasso select", "Lasso", "Lasso select"),
         (.textSelect, "Text select", "TextSelect", "Text select")]
    ]

    @inline(never) private func updateTools() {
        for (tool, button) in toolButtons {
            if tool == .select {
                button.selected = canvas.currentTool == .select || canvas.currentTool == .lasso || canvas.currentTool == .textSelect
            } else {
                button.selected = tool == canvas.currentTool
            }
        }
        let armedGroup = Self.groupIndex(for: canvas.currentTool)
        for (index, button) in groupButtons.enumerated() {
            if index == 4 {
                button.selected = imageGroupOpen || canvas.currentTool == .crop
            } else {
                button.selected = !imageGroupOpen && armedGroup == index
            }
        }

        for view in groupStrip.arrangedSubviews {
            groupStrip.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        let displayGroup = activeToolBarGroup()
        toolSlotDivider?.isHidden = (displayGroup == nil)
        guard let index = displayGroup else { return }

        if index == 4 {
            let hasAddedImage = canvas.project.marks.contains { $0.kind == "image" }
            var entries: [(String, String, String, Selector)] = [
                ("Add screenshot or image", "AddImage", "Add screenshot or image… (I)", #selector(addImage)),
                ("Add capture", "AddCapture", "Add capture…", #selector(addCapture)),
                ("Add background", "Background", "Add background (B)", #selector(background)),
                ("Extract text", "ExtractText", "Extract text", #selector(selectText))
            ]
            if hasAddedImage {
                entries.append(("Export before/after GIF", "Gif", "Export before/after GIF…", #selector(exportGIF)))
            }
            for (title, icon, tooltip, action) in entries {
                let btn = ChromeButton(title, glyph: icon, width: 28, height: 28, glyphOnly: true) { [weak self] in
                    _ = self?.perform(action)
                }
                btn.focusRingType = .default
                btn.hoverShadow = true
                btn.hoverRing = false
                btn.pressFace = ShippedChrome.color(0x2E000000)
                btn.toolTip = tooltip
                btn.setAccessibilityLabel(title)
                groupStrip.addArrangedSubview(btn)
            }
        } else {
            for entry in groupedTools[index] {
                groupStrip.addArrangedSubview(stripToolButton(entry.tool, title: entry.title, icon: entry.icon, tooltip: entry.tooltip))
            }
        }
    }

    @objc private func changeZoom(_ sender: NSTextField) {
        let input = sender.stringValue.trimmingCharacters(in: CharacterSet(charactersIn: "% "))
        if let value = Double(input), value.isFinite { canvas.setZoomPercent(value) }
        sender.stringValue = "\(Int((canvas.zoomScale * 100).rounded()))%"
        window?.makeFirstResponder(canvas)
    }

    @objc private func selectText() { armTool(.textSelect) }

    @objc private func addClipboardImage() {
        guard let data = clipboard.data(forType: .png) ?? clipboard.data(forType: .tiff),
              let image = Images.decode(data) else {
            addImage()
            return
        }
        canvas.addImage(image)
        updateTools()
    }

    func menuNeedsUpdate(_ commands: NSMenu) {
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
        commands.addItem(withTitle: "Paste Image", action: #selector(addClipboardImage), keyEquivalent: "").target = self
        if captureRegion != nil { commands.addItem(withTitle: "Add Capture…", action: #selector(addCapture), keyEquivalent: "").target = self }
        if applyToCard != nil { commands.addItem(withTitle: "Apply to Quick Access", action: #selector(applyEdit), keyEquivalent: "").target = self }
        for (title, action) in [
            ("Save project…", #selector(saveProject)), ("Background…", #selector(background)), ("Export Image…", #selector(exportPNG)),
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
            ("Keyboard Shortcuts…", #selector(shortcuts))
        ] {
            commands.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
    }

    required init?(coder: NSCoder) { nil }
    private var pin: ((CGImage) -> Void)?

    @objc func shortcuts() {
        if let shortcutWindow, shortcutWindow.isVisible { shortcutWindow.close(); return }
        let tools = EditorTool.allCases
        let sections: [(String, [(String, String)])] = [
            ("Tools", tools.map { (EditorShortcuts.display(canvas.shortcuts.key(for: $0)), $0.rawValue) }
                + [("B", "Add background"), ("I", "Add image")]),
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

    private func applyFillColor(_ color: NSColor) {
        if color.alphaComponent == 0 {
            canvas.setStyle(["fill": "None", "fillColor": NSNull()])
        } else {
            canvas.setStyle(["fill": "Solid", "fillColor": Renderer.hex(color)])
        }
        refreshProperties()
    }

    func openColorPickerPopover(relativeTo anchor: NSView, currentStroke: NSColor, currentFill: NSColor? = nil,
                                showFillBorderTabs: Bool = false, initialWell: ChromeColorPicker.Well = .border,
                                onApplyFill: ((NSColor) -> Void)? = nil, onApply: @escaping (NSColor) -> Void) {
        let picker = ChromeColorPicker(color: currentStroke, fillColor: currentFill,
                                       showFillBorderTabs: showFillBorderTabs, initialWell: initialWell,
                                       preferences: preferences,
                                       eyedropper: { [weak self] done in
                                           guard let self else { done(nil); return }
                                           self.canvas.beginCanvasEyedropper { picked in
                                               done(picked)
                                           }
                                       },
                                       applyFill: onApplyFill,
                                       apply: onApply)
        colorPicker = picker
        picker.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
    }

    // MARK: - Selection Quick Bar (36 px, Windows QuickBar.cs & SelectionQuickBarLayout.cs)

    private static let quickDotColors: [(name: String, hex: String)] = [
        ("Red", "#FF0000"), ("Blue", "#0000FF"), ("Black", "#000000")
    ]

    private func installSelectionBar(in root: NSView) {
        let plate = NSView()
        plate.wantsLayer = true
        plate.layer?.backgroundColor = ShippedChrome.popover.cgColor
        plate.layer?.cornerRadius = 8
        plate.layer?.cornerCurve = .continuous
        plate.layer?.borderColor = ShippedChrome.popoverBorder.cgColor
        plate.layer?.borderWidth = 1
        plate.layer?.masksToBounds = false
        plate.layer?.shadowColor = NSColor.black.cgColor
        plate.layer?.shadowOpacity = 0.3
        plate.layer?.shadowRadius = 6 // blur 12
        plate.layer?.shadowOffset = CGSize(width: 0, height: -4) // depth 4
        plate.setAccessibilityIdentifier("editor-selection-quick-bar")
        plate.setAccessibilityLabel("Selection actions")

        func qbDivider() -> NSView {
            let rule = ShippedChrome.surface(ShippedChrome.line)
            rule.translatesAutoresizingMaskIntoConstraints = false
            rule.widthAnchor.constraint(equalToConstant: 1).isActive = true
            rule.heightAnchor.constraint(equalToConstant: 18).isActive = true
            return rule
        }

        // Color group: 3 quick dots (22×22) + paint button (22×22)
        var dotPairs: [(ChromeSwatch, NSColor)] = []
        var colorViews: [NSView] = []
        for entry in Self.quickDotColors {
            let c = Renderer.color(entry.hex)
            let dot = ChromeSwatch(entry.name, color: c, size: 22) { [weak self] in
                self?.quickBarLinePopover?.performClose(nil)
                self?.applyColor(c)
                self?.positionSelectionBar()
            }
            dot.quickDot = true
            dot.toolTip = entry.name
            dotPairs.append((dot, c))
            colorViews.append(dot)
        }
        qbColorDots = dotPairs

        let paintBtn = ChromeSwatch("Color", color: canvas.color, spectrum: true, size: 22) { [weak self] in
            self?.openQuickBarColorPicker()
        }
        paintBtn.quickDot = true
        paintBtn.toolTip = "Color"
        qbPaintBtn = paintBtn
        colorViews.append(paintBtn)

        let colorGroup = NSStackView(views: colorViews)
        colorGroup.spacing = 4
        colorGroup.edgeInsets = NSEdgeInsets(top: 0, left: 5, bottom: 0, right: 5)
        qbColorGroup = colorGroup

        let divA = qbDivider()
        qbDividerA = divA

        let lineBtn = ChromeButton("Line style", width: 32, height: 32, glyphOnly: true) { [weak self] in
            self?.toggleQuickBarLineCard()
        }
        lineBtn.toolTip = "Line"
        lineBtn.customGlyphDraw = { [weak self] rect, col in
            let style = self?.selectedQuickBarLineStyle() ?? "solid"
            EditorSamples.drawLineSample(style, in: CGRect(x: rect.midX - 10, y: rect.midY - 5, width: 20, height: 10), color: col)
        }
        qbLineBtn = lineBtn

        let divB = qbDivider()
        qbDividerB = divB

        let dupBtn = ChromeButton("Duplicate", glyph: "Duplicate", width: 32, height: 32, glyphOnly: true) { [weak self] in
            self?.canvas.duplicateSelection()
        }
        dupBtn.toolTip = "Duplicate (⌘D)"
        qbDuplicateBtn = dupBtn

        let delBtn = ChromeButton("Delete", glyph: "Trash", width: 32, height: 32, glyphOnly: true) { [weak self] in
            self?.canvas.deleteSelection()
        }
        delBtn.fallbackSymbol = "trash"
        delBtn.toolTip = "Delete (⌫)"
        qbDeleteBtn = delBtn

        let divC = qbDivider()
        qbDividerC = divC

        let moreBtn = ChromeButton("More", glyph: "More", width: 32, height: 32, glyphOnly: true) { [weak self] in
            self?.showMoreActions()
        }
        moreBtn.fallbackSymbol = "ellipsis"
        moreBtn.toolTip = "More"
        qbMoreBtn = moreBtn

        // Exact ordered contents — NO Lock button! (3 px margins on each side of dividers)
        let stack = NSStackView(views: [colorGroup, divA, lineBtn, divB, dupBtn, delBtn, divC, moreBtn])
        stack.spacing = 2
        for (before, divider) in [(colorGroup as NSView, divA), (lineBtn as NSView, divB), (delBtn as NSView, divC)] {
            stack.setCustomSpacing(3, after: before)
            stack.setCustomSpacing(3, after: divider)
        }
        stack.alignment = .centerY
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 2, bottom: 0, right: 2)
        stack.translatesAutoresizingMaskIntoConstraints = false
        plate.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: plate.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: plate.trailingAnchor),
            stack.centerYAnchor.constraint(equalTo: plate.centerYAnchor)
        ])
        plate.frame.size = CGSize(width: stack.fittingSize.width, height: 36)
        root.addSubview(plate)
        selectionBar = plate
        positionSelectionBar()
    }

    private func selectedQuickBarLineStyle() -> String {
        let styles = Set(canvas.selected.map { canvas.project.marks[$0].fields["lineStyle"] as? String ?? "solid" })
        return styles.count == 1 ? (styles.first ?? "solid") : "solid"
    }

    private func openQuickBarColorPicker() {
        quickBarLinePopover?.performClose(nil)
        guard let anchor = qbPaintBtn else { return }
        let mark = canvas.selected.first.map { canvas.project.marks[$0] }
        let stroke = mark.map { Renderer.color($0.fields["color"] as? String) } ?? canvas.color
        let fill = mark.flatMap { ($0.fields["fillColor"] as? String).map { Renderer.color($0) } }
        let hasFillTabs = mark.map { ["rectangle", "ellipse", "polygon", "text", "callout"].contains($0.kind) } ?? false
        openColorPickerPopover(relativeTo: anchor, currentStroke: stroke, currentFill: fill,
                               showFillBorderTabs: hasFillTabs, initialWell: .border,
                               onApplyFill: { [weak self] in self?.applyFillColor($0) },
                               onApply: { [weak self] in self?.applyColor($0) })
    }

    private func toggleQuickBarLineCard() {
        if let existing = quickBarLinePopover, existing.isShown {
            existing.performClose(nil)
            return
        }
        guard let anchor = qbLineBtn else { return }
        let kinds = canvas.selected.map { canvas.project.marks[$0].kind }
        let widthKinds: Set<String> = ["rectangle", "ellipse", "line", "arrow", "curvedArrow", "polyline", "polygon", "freehand", "highlighter", "text", "callout"]
        let styleKinds: Set<String> = ["rectangle", "ellipse", "line", "arrow", "polyline", "polygon", "text", "callout"]
        let cloudKinds: Set<String> = ["rectangle", "ellipse", "polygon", "polyline", "text", "callout"]
        let showWidth = !kinds.isEmpty && kinds.allSatisfy { widthKinds.contains($0) }
        let showStyle = !kinds.isEmpty && kinds.allSatisfy { styleKinds.contains($0) }
        let allowsCloud = !kinds.isEmpty && kinds.allSatisfy { cloudKinds.contains($0) }
        let widths = Set(canvas.selected.map { (canvas.project.marks[$0].fields["thickness"] as? NSNumber)?.intValue ?? 4 })
        let styles = Set(canvas.selected.map { canvas.project.marks[$0].fields["lineStyle"] as? String ?? "solid" })
        let card = QuickBarLineCardPopover(
            currentWidth: widths.count == 1 ? widths.first : nil,
            currentStyle: styles.count == 1 ? styles.first : nil,
            showWidth: showWidth,
            showStyle: showStyle,
            allowsCloud: allowsCloud,
            onWidth: { [weak self] w in
                self?.canvas.setStyle(["thickness": w])
                self?.refreshProperties()
                self?.quickBarLinePopover?.performClose(nil)
            },
            onStyle: { [weak self] s in
                self?.canvas.setStyle(["lineStyle": s])
                self?.refreshProperties()
                self?.qbLineBtn?.needsDisplay = true
                self?.quickBarLinePopover?.performClose(nil)
            }
        )
        quickBarLinePopover = card
        card.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
    }

    func lineStyleMenu() -> NSMenu {
        let menu = NSMenu()
        let fields = canvas.selected.first.map { canvas.project.marks[$0].fields } ?? canvas.styleFields
        let width = (fields["thickness"] as? NSNumber)?.intValue ?? 4
        for value in QuickBarLineCardPopover.widths {
            let item = PropertyMenuItem(title: "\(value) pt") { [weak self] in
                self?.canvas.setStyle(["thickness": value])
                self?.refreshProperties()
            }
            item.state = value == width ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let current = fields["lineStyle"] as? String ?? "solid"
        for (title, value) in EditorSamples.lineStyles {
            let item = PropertyMenuItem(title: title) { [weak self] in
                self?.canvas.setStyle(["lineStyle": value])
                self?.refreshProperties()
            }
            item.image = EditorSamples.lineImage(value)
            item.state = value == current ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    private func popUpFromSelectionBar(_ menu: NSMenu) {
        guard let bar = selectionBar else { return }
        quickBarContextMenuOpen = true
        bar.isHidden = true
        defer {
            quickBarContextMenuOpen = false
            positionSelectionBar()
        }
        menu.popUp(positioning: nil, at: CGPoint(x: bar.bounds.maxX - 16, y: 0), in: bar)
    }

    private func showMoreActions() {
        guard let index = canvas.selected.first else { return }
        let bounds = canvas.project.marks[index].bounds
        popUpFromSelectionBar(canvas.markMenu(for: index, at: CGPoint(x: bounds.midX, y: bounds.midY)))
    }

    private func handBackToCard() {
        guard let applyToCard else { return }
        canvas.commitInlineText()
        guard canvas.hasChanges else { return }
        do {
            applyToCard(try Renderer.flattened(canvas.project))
            self.applyToCard = nil
        } catch { report(error) }
    }

    private func cancelPendingCopyHandoff() {
        copyHandoffWorkItem?.cancel()
        copyHandoffWorkItem = nil
        copyMotion.cancel()
    }

    override func close() {
        cancelPendingCopyHandoff()
        super.close()
    }

    @objc private func windowWillClose(_ note: Notification) {
        cancelPendingCopyHandoff()
        handBackToCard()
    }

    @objc private func viewportChanged(_ note: Notification) {
        canvas.placeRotationPill()
        if let clip = note.object as? NSClipView, clip.bounds.size != viewportSize {
            viewportSize = clip.bounds.size
            canvas.fitZoom(mode: canvas.zoomMode)
        }
        positionSelectionBar()
    }

    /// Positions the 36 px Selection Quick Bar: visible whenever a mark is selected (not only Select tool!),
    /// hides during drags, crop, text editing, or when the context menu is open.
    /// 8 px gap above selection (10 px viewer margin), flipping below when no room or rotate grip is on top.
    private func positionSelectionBar() {
        guard let bar = selectionBar, let root = window?.contentView,
              let scroll = (window as? EditorWindow)?.scroller else { return }
        let selection = canvas.selectionBounds
        guard !canvas.selected.isEmpty,
              !canvas.selectionGestureActive,
              !canvas.isEditingText,
              canvas.currentTool != .crop,
              !quickBarContextMenuOpen,
              !selection.isNull else {
            bar.isHidden = true
            quickBarLinePopover?.performClose(nil)
            return
        }

        let kinds = canvas.selected.map { canvas.project.marks[$0].kind }
        let locked = canvas.selected.contains { canvas.project.marks[$0].isLocked }
        let noPaint: Set<String> = ["image", "emoji", "redact", "spotlight", "magnifier"]
        let widthKinds: Set<String> = ["rectangle", "ellipse", "line", "arrow", "curvedArrow", "polyline", "polygon", "freehand", "highlighter", "text", "callout"]
        let styleKinds: Set<String> = ["rectangle", "ellipse", "line", "arrow", "polyline", "polygon", "text", "callout"]
        let showColor = !locked && !kinds.contains(where: { noPaint.contains($0) })
        let showWidth = !locked && !kinds.contains(where: { noPaint.contains($0) }) && kinds.allSatisfy { widthKinds.contains($0) }
        let showStyle = !locked && !kinds.contains(where: { noPaint.contains($0) }) && kinds.allSatisfy { styleKinds.contains($0) }
        let showLine = showWidth || showStyle
        let showDelete = !locked

        qbColorGroup?.isHidden = !showColor
        qbDividerA?.isHidden = !(showColor && showLine)
        qbLineBtn?.isHidden = !showLine
        qbDividerB?.isHidden = !(showColor || showLine)
        qbDeleteBtn?.isHidden = !showDelete
        qbDeleteBtn?.isEnabled = showDelete
        qbDividerC?.isHidden = false
        qbDuplicateBtn?.isHidden = false
        qbMoreBtn?.isHidden = false

        if showColor {
            let firstColor = canvas.selected.first.map { Renderer.color(canvas.project.marks[$0].fields["color"] as? String) } ?? canvas.color
            let curHex = Renderer.hex(firstColor.withAlphaComponent(1))
            var matchedPreset = false
            for (dot, col) in qbColorDots {
                dot.isHidden = false
                let on = Renderer.hex(col.withAlphaComponent(1)) == curHex
                matchedPreset = matchedPreset || on
                dot.checked = on
            }
            if let paint = qbPaintBtn {
                paint.color = firstColor
                paint.checked = !matchedPreset
            }
        }
        qbLineBtn?.needsDisplay = true

        if let stack = bar.subviews.first as? NSStackView {
            stack.layoutSubtreeIfNeeded()
            bar.frame.size = CGSize(width: max(80, stack.fittingSize.width), height: 36)
        }

        let frame = canvas.convert(canvas.displayRect(selection), to: root)
        let viewerBounds = scroll.frame
        let margin: CGFloat = 10
        let gap: CGFloat = 8
        let viewport = viewerBounds.insetBy(dx: margin, dy: margin)
        guard viewerBounds.intersects(frame.insetBy(dx: -1, dy: -1)),
              viewport.width >= 1, viewport.height >= bar.frame.height else {
            bar.isHidden = true
            return
        }

        // Inflate selection frame by handle radius (11 px)
        let handlePad: CGFloat = 11
        let selFrame = frame.insetBy(dx: -handlePad, dy: -handlePad)
        let w = bar.frame.width, h = bar.frame.height
        let clampedCenterX = (max(selFrame.minX, viewerBounds.minX) + min(selFrame.maxX, viewerBounds.maxX)) / 2
        let x = min(max(viewport.minX, (clampedCenterX - w / 2).rounded()), max(viewport.minX, viewport.maxX - w))

        // In AppKit root (non-flipped, origin bottom-left): visual TOP is maxY, visual BOTTOM is minY.
        // Check if rotate grip sits on top of selection (canvas rotationHandle is in flipped coords: minY = visual top)
        let rotCanvas = canvas.rotationHandlePoint(for: selection)
        let rotOnTop = rotCanvas.y < selection.midY
        let rotInRoot = canvas.convert(canvas.displayRect(CGRect(origin: rotCanvas, size: .zero)), to: root).origin
        let guardTopY = max(selFrame.maxY, rotOnTop ? rotInRoot.y + 10 : selFrame.maxY)
        let guardBotY = min(selFrame.minY, !rotOnTop ? rotInRoot.y - 10 : selFrame.minY)

        let aboveY = (guardTopY + gap).rounded()
        let belowY = (guardBotY - gap - h).rounded()
        let fitsAbove = aboveY + h <= viewport.maxY
        let fitsBelow = belowY >= viewport.minY

        let y: CGFloat
        if rotOnTop {
            // Prefer below when rotate grip is on top (Windows QuickBar.cs)
            if fitsBelow { y = belowY }
            else if fitsAbove { y = aboveY }
            else { y = viewport.minY }
        } else {
            if fitsAbove { y = aboveY }
            else if fitsBelow { y = belowY }
            else { y = viewport.maxY - h }
        }

        bar.frame.origin = CGPoint(x: x, y: min(max(viewport.minY, y), max(viewport.minY, viewport.maxY - h)))
        bar.isHidden = false
    }

    private final class PropertiesOverlay: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? {
            let hit = super.hitTest(point)
            return hit === self ? nil : hit
        }
    }

    // MARK: - Row 2 Contextual Settings Band (34 px flat band, Windows SurveyRow.cs)

    @inline(never) private func refreshProperties() {
        let mark = canvas.selected.first.map { canvas.project.marks[$0] }
        let fields = mark?.fields ?? canvas.styleFields
        let mixed = canvas.selected.contains { canvas.project.marks[$0].kind != mark?.kind }
        let rawToolKind = canvas.currentTool.rawValue.lowercased()
        let kind: String
        if canvas.currentTool == .crop {
            kind = "crop"
        } else if canvas.currentTool == .eraser || canvas.currentTool == .partialEraser {
            kind = "eraser"
        } else if mixed {
            kind = ""
        } else {
            kind = mark?.kind ?? rawToolKind
        }

        let collapsed = ["select", "lasso select", "pan", "text select", "spotlight"].contains(kind) && mark == nil
        let isImageMark = mark?.kind == "image"
        let canStroke = ["rectangle", "ellipse", "line", "arrow", "curvedArrow", "cloud", "revision cloud",
                         "pen", "freehand", "highlighter", "polygon", "polyline"].contains(kind)
        let hasText = ["text", "callout", "emoji"].contains(kind)
        let counter = ["step", "step counter", "counter"].contains(kind)
        let cloudCapable = ["rectangle", "ellipse", "polygon", "polyline", "text", "callout", "cloud", "revision cloud"].contains(kind)
        let isCloudStyle = kind.contains("cloud") || (fields["lineStyle"] as? String)?.lowercased() == "cloud"
        let arrow = ["arrow", "curvedArrow"].contains(kind)
        let hasArrowhead = arrow || kind == "callout"
        let conceal = mark.map(ConcealMode.init(mark:)) ?? canvas.concealMode
        let hasLineStyle = ["rectangle", "ellipse", "line", "arrow", "curvedArrow", "polygon", "polyline", "text", "callout", "cloud", "revision cloud"].contains(kind)
        let hasFillTabs = ["rectangle", "ellipse", "polygon", "cloud", "revision cloud", "text", "callout"].contains(kind)
        let isCounterSelected = mark?.kind == "step"

        let signature: [String]
        switch kind {
        case _ where collapsed: signature = []
        case "crop": signature = ["CropRatio", "CropTools", "CropApply"]
        case "eraser": signature = ["EraserMode", "Size"]
        case "redact":
            signature = ["RedactStyle", "TextOnly"] + (conceal.effect == .blur || conceal.effect == .pixelate ? ["RedactStrength"] : [])
        case _ where isImageMark:
            signature = ["ImageOpacity"]
        default:
            signature = (canStroke || hasText || counter || kind == "magnifier" ? [Self.usesQuickColorDots(kind) ? "QuickDots" : "ColorWell"] : [])
                + (canStroke || counter || kind == "magnifier" || hasText ? ["Size"] : [])
                + (kind == "magnifier" ? ["Magnify"] : [])
                + (hasArrowhead ? ["Arrowhead"] : [])
                + (hasLineStyle ? ["LineStyle"] : [])
                + (kind == "polyline" && !isCloudStyle ? ["Curve"] : [])
                + (cloudCapable && isCloudStyle ? ["Bump"] : [])
                + (hasText ? ["TextRow"] : [])
                + (counter ? (isCounterSelected ? ["Series", "Start"] : ["Series"]) : [])
        }

        let anyPopoverOpen = colorPicker?.isShown == true
            || sizePopover?.isShown == true
            || alignPopover?.isShown == true
            || formatOverflowPopover?.isShown == true
            || properties.arrangedSubviews.contains { ($0 as? ChromeMenuButton)?.isMenuOpen == true }

        let changed = signature != rowSignature
        let canAnimate = changed && !rowSignature.isEmpty && window?.isVisible == true
            && WinShotMotion.enabled && !anyPopoverOpen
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
        properties.spacing = 6
        properties.alignment = .centerY

        func rowDivider() -> NSView {
            let rule = ShippedChrome.surface(ShippedChrome.line)
            rule.translatesAutoresizingMaskIntoConstraints = false
            rule.widthAnchor.constraint(equalToConstant: 1).isActive = true
            rule.heightAnchor.constraint(equalToConstant: 20).isActive = true
            return rule
        }

        @inline(never) func menu(_ label: String, name: String? = nil, width fixedWidth: CGFloat? = nil,
                                 items: [(String, Any)], images: [NSImage?]? = nil,
                                 select: (Any) -> Bool,
                                 footer: (() -> [NSMenuItem])? = nil,
                                 change: @escaping (Any) -> Void) -> ChromeMenuButton {
            let computed = max(66, (label as NSString).size(withAttributes: [.font: ShippedChrome.font(12)]).width + 38)
            let popup = ChromeMenuButton(label, choices: items.map { $0.0 },
                                         selected: items.firstIndex { select($0.1) } ?? -1,
                                         width: fixedWidth ?? computed, height: 22, images: images) { index in
                change(items[index].1)
            }
            popup.radius = 6
            popup.footerItems = footer
            if let name { popup.setAccessibilityLabel(name) }
            properties.addArrangedSubview(popup)
            return popup
        }

        func addSizePill(current: Int, presets: [Int], dots: Bool = false, key: String = "thickness",
                         minValue: Int = 1, maxValue: Int = 100) {
            let pill = ChromeButton("\(current) pt", width: 72, height: 20) { [weak self] in
                guard let self else { return }
                if let existing = sizePopover, existing.isShown { existing.performClose(nil); return }
                guard let anchor = properties.arrangedSubviews.compactMap({ $0 as? ChromeButton })
                    .first(where: { $0.accessibilityIdentifier() == "editor-size-pill" }) else { return }
                let pop = SizeCardPopover(current: current, presets: presets, unit: "pt", dots: dots,
                                          minValue: minValue, maxValue: maxValue) { [weak self] picked in
                    if key == "macStepSize" {
                        self?.canvas.setCounterSize(CGFloat(picked * 2))
                    } else if key == "eraserSize" {
                        self?.canvas.eraserSize = CGFloat(picked)
                    } else {
                        self?.canvas.setStyle([key: picked])
                    }
                    self?.refreshProperties()
                }
                sizePopover = pop
                pop.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
            }
            pill.setAccessibilityIdentifier("editor-size-pill")
            pill.setAccessibilityLabel("Width")
            pill.toolTip = "Width"
            pill.face = ShippedChrome.field
            pill.edge = .clear
            pill.radius = 10
            pill.font = ShippedChrome.font(11, weight: .medium)
            pill.textLeft = true
            pill.trailingHint = "⌄"
            properties.addArrangedSubview(pill)
        }

        propertiesStrip?.isHidden = collapsed
        positionSelectionBar()
        guard !collapsed else { return }

        // --- CROP ROW (Windows left-to-right order: Apply crop, Don't crop [when crop rect exists], Ratio, Rotate CCW, Flip H, Flip V, Image size, Snap) ---
        if kind == "crop" {
            let apply = ChromeButton("Apply crop", width: 88, height: 24) { [weak self] in
                guard let self else { return }
                canvas.applyPendingCrop()
                window?.makeFirstResponder(canvas)
            }
            apply.makePrimary()
            apply.font = ShippedChrome.font(12, weight: .semibold)
            apply.isEnabled = canvas.pendingCrop != nil
            properties.addArrangedSubview(apply)

            let cancel = ChromeButton("Don't crop", width: 84, height: 24) { [weak self] in
                guard let self else { return }
                canvas.cancelCrop()
                armTool(.select)
            }
            cancel.face = ShippedChrome.raised
            cancel.edge = ShippedChrome.line
            cancel.radius = 12
            cancel.font = ShippedChrome.font(12, weight: .semibold)
            cancel.isEnabled = canvas.pendingCrop != nil
            cancel.isHidden = canvas.pendingCrop == nil
            properties.addArrangedSubview(cancel)

            properties.addArrangedSubview(rowDivider())

            let ratioChoices: [(String, Double?)] = [
                ("Free", nil), ("1:1", 1.0), ("4:3", 4.0 / 3.0), ("16:9", 16.0 / 9.0), ("9:16", 9.0 / 16.0)
            ]
            let selIdx = ratioChoices.firstIndex {
                if let a = $0.1, let b = canvas.cropRatio { return abs(a - b) < 0.01 }
                return $0.1 == nil && canvas.cropRatio == nil
            } ?? 0
            _ = menu(ratioChoices[selIdx].0, name: "Aspect ratio", width: 80,
                     items: ratioChoices.map { ($0.0, $0.1 as Any) },
                     select: {
                         if let a = $0 as? Double, let b = canvas.cropRatio { return abs(a - b) < 0.01 }
                         return ($0 as? Double) == nil && canvas.cropRatio == nil
                     }) { [weak self] val in
                guard let self else { return }
                canvas.cropRatio = val as? Double
                window?.makeFirstResponder(canvas)
                refreshProperties()
            }

            let rotCcw = ChromeButton("Rotate counter-clockwise", glyph: "Rotate", width: 26, height: 24, glyphOnly: true) { [weak self] in
                self?.transform(.rotation(-.pi / 2))
            }
            rotCcw.toolTip = "Rotate 90° counter-clockwise"
            rotCcw.customGlyphDraw = { rect, col in
                if let img = ShippedGlyph.image("Rotate", size: 16, color: col) {
                    NSGraphicsContext.saveGraphicsState()
                    let t = NSAffineTransform()
                    t.translateX(by: rect.midX, yBy: rect.midY)
                    t.scaleX(by: -1, yBy: 1)
                    t.concat()
                    img.draw(in: CGRect(x: -8, y: -8, width: 16, height: 16))
                    NSGraphicsContext.restoreGraphicsState()
                }
            }
            let flipH = ChromeButton("Flip horizontal", glyph: "FlipH", width: 26, height: 24, glyphOnly: true) { [weak self] in
                self?.flipHorizontal()
            }
            flipH.toolTip = "Flip horizontal"
            let flipV = ChromeButton("Flip vertical", glyph: "FlipV", width: 26, height: 24, glyphOnly: true) { [weak self] in
                self?.flipVertical()
            }
            flipV.toolTip = "Flip vertical"
            let imageSize = ChromeButton("Image size", width: 82, height: 24) { [weak self] in
                self?.resize()
            }
            imageSize.face = ShippedChrome.raised
            imageSize.edge = ShippedChrome.line
            imageSize.radius = 12
            imageSize.font = ShippedChrome.font(12, weight: .semibold)
            imageSize.toolTip = "Image size…"
            let snapCheck = ChromeCheckbox("Snap")
            snapCheck.setAccessibilityLabel("Snap to edges")
            snapCheck.toolTip = "Snap crop edges to the image edge"
            snapCheck.state = canvas.snaps ? .on : .off
            snapCheck.target = self
            snapCheck.action = #selector(toggleSnap)

            for v in [rotCcw, flipH, flipV, imageSize, snapCheck] {
                properties.addArrangedSubview(v)
            }
            return
        }

        // --- ERASER ROW (Partial / Whole segmented toggle + divider + size pill) ---
        if kind == "eraser" {
            let isPartial = canvas.currentTool == .partialEraser || eraserPartial
            func eraserSeg(_ label: String, name: String, partial: Bool) -> ChromeButton {
                let active = (partial == isPartial)
                let seg = ChromeButton(label, width: 52, height: 24) { [weak self] in
                    guard let self else { return }
                    eraserPartial = partial
                    armTool(partial ? .partialEraser : .eraser)
                }
                seg.setAccessibilityLabel(name)
                seg.setAccessibilityIdentifier(partial ? "editor-eraser-partial" : "editor-eraser-whole")
                seg.toolTip = name
                seg.font = ShippedChrome.font(11, weight: .semibold)
                seg.radius = 6
                seg.face = .clear
                seg.selectedFace = .clear
                seg.selectedEdge = .clear
                seg.ink = active ? ShippedChrome.accent : ShippedChrome.muted
                return seg
            }
            let partialBtn = eraserSeg("Partial", name: "Partial erase", partial: true)
            let wholeBtn = eraserSeg("Whole", name: "Full stroke erase", partial: false)
            properties.addArrangedSubview(partialBtn)
            properties.addArrangedSubview(wholeBtn)
            properties.addArrangedSubview(rowDivider())
            addSizePill(current: Int(canvas.eraserSize.rounded()), presets: [1, 4, 8, 12, 16, 24, 32, 48, 64, 80, 100],
                        dots: true, key: "eraserSize", minValue: 1, maxValue: 100)
            return
        }

        // --- REDACT ROW (Style selector + Text only + 0-7 strength slider with "N px" readout) ---
        if kind == "redact" {
            let mode = conceal
            let styles: [(String, ConcealMode)] = [
                ("Pixelate", .pixelate), ("Blur (secure)", .secureBlur), ("Blur", .blur),
                ("Blackout", .blackOut), ("Erase", .erase)
            ]
            let currentTitle = styles.first { $0.1 == mode.wholeRegion }?.0 ?? mode.wholeRegion.redactionTitle
            _ = menu(currentTitle, name: "Redaction style", width: 120,
                     items: styles.map { ($0.0, $0.1) },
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
            words.isEnabled = mode.textVariant != nil && mark?.isLocked != true
            words.target = self
            words.action = #selector(changeTextOnly(_:))
            properties.addArrangedSubview(words)
            if mode.effect == .blur || mode.effect == .pixelate {
                let value = canvas.concealStrength(mode.effect)
                let stops = ConcealEffect.strengths
                let index = stops.indices.min { abs(stops[$0] - value) < abs(stops[$1] - value) } ?? 0
                let label = mode.effect == .blur ? "Blur Strength" : "Pixel Size"
                let readout = ShippedChrome.label("\(value) px", size: 12, color: ShippedChrome.muted, mono: true)
                readout.alignment = .right
                readout.widthAnchor.constraint(equalToConstant: 42).isActive = true
                let slider = ConcealStrengthSlider(value: Double(index), minValue: 0, maxValue: Double(stops.count - 1),
                                                   target: nil, action: nil)
                slider.numberOfTickMarks = stops.count
                slider.allowsTickMarkValuesOnly = true
                slider.isContinuous = true
                slider.setAccessibilityLabel(label)
                slider.setAccessibilityValue("\(value) px")
                slider.widthAnchor.constraint(equalToConstant: 110).isActive = true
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
                slider.isEnabled = mark?.isLocked != true
                properties.addArrangedSubview(slider)
                properties.addArrangedSubview(readout)
            }
            if !canvas.concealStatus.isEmpty {
                let status = ShippedChrome.label(canvas.concealStatus, size: 11, color: ShippedChrome.muted)
                properties.addArrangedSubview(status)
            }
            return
        }

        // --- IMAGE ANNOTATION OPACITY (ONLY for image marks!) ---
        if isImageMark {
            let opacity = Int(((fields["macOpacity"] as? NSNumber)?.doubleValue ?? 1) * 100)
            properties.addArrangedSubview(ShippedChrome.label("Opacity", size: 12, color: ShippedChrome.muted))
            let slider = ChromeSlider(value: Double(opacity), minValue: 0, maxValue: 100, target: self, action: #selector(changeImageOpacity(_:)))
            slider.isContinuous = true
            slider.setAccessibilityLabel("Annotation opacity")
            slider.widthAnchor.constraint(equalToConstant: 110).isActive = true
            let readout = ShippedChrome.label("\(opacity)%", size: 12, color: ShippedChrome.muted, mono: true)
            readout.widthAnchor.constraint(equalToConstant: 38).isActive = true
            properties.addArrangedSubview(slider)
            properties.addArrangedSubview(readout)
            return
        }

        // --- COLOR CONTROL ---
        if canStroke || hasText || counter || kind == "magnifier" {
            let currentStroke = mark.map { Renderer.color($0.fields["color"] as? String) } ?? canvas.color
            let currentFill: NSColor = {
                if let hex = fields["fillColor"] as? String { return Renderer.color(hex) }
                if fields["fill"] as? String == "Solid" { return currentStroke }
                if fields["fill"] as? String == "Quarter" { return currentStroke.withAlphaComponent(0.25) }
                return NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0)
            }()

            if Self.usesQuickColorDots(kind) {
                // 3 quick dots (#FF0000, #0000FF, #000000, 26×26 cells) + rainbow custom dot
                let curHex = Renderer.hex(currentStroke.withAlphaComponent(1))
                var matched = false
                for entry in Self.quickDotColors {
                    let c = Renderer.color(entry.hex)
                    let on = Renderer.hex(c.withAlphaComponent(1)) == curHex
                    matched = matched || on
                    let dot = ChromeSwatch(entry.name, color: c, size: 26) { [weak self] in
                        self?.applyColor(c)
                    }
                    dot.quickDot = true
                    dot.checked = on
                    dot.toolTip = entry.name
                    properties.addArrangedSubview(dot)
                }
                let custom = ChromeSwatch("Custom color", color: currentStroke, spectrum: true, size: 26) {}
                custom.quickDot = true
                custom.checked = !matched
                custom.toolTip = "Custom color"
                custom.target = self
                custom.action = #selector(openRowColorWell(_:))
                custom.setAccessibilityIdentifier("editor-custom-color-dot")
                properties.addArrangedSubview(custom)
            } else {
                // 24 px color well opening 260 px Windows Color Picker (with Fill/Border tabs where applicable)
                let well = ChromeSwatch("Color", color: hasFillTabs ? currentFill : currentStroke, size: 24) {}
                well.wellMode = true
                well.wellStrokeRing = hasFillTabs ? currentStroke : nil
                well.wellCounterGlyph = counter
                well.toolTip = "Color"
                well.setAccessibilityIdentifier("editor-color-well")
                well.target = self
                well.action = #selector(openRowColorWell(_:))
                properties.addArrangedSubview(well)
            }
            properties.addArrangedSubview(rowDivider())
        }

        // --- SIZE PILL (72×20 "N pt" opening 232 px card) ---
        if canStroke || kind == "magnifier" || hasText {
            let current = (fields["thickness"] as? NSNumber)?.intValue
                ?? (mark == nil ? EditorCanvas.defaultStroke(for: canvas.currentTool) : 2)
            addSizePill(current: current, presets: [1, 2, 3, 4, 6, 8, 10, 12, 16, 20, 32, 50], key: "thickness")
        } else if counter {
            let diameter = mark.map { Double($0.counterSize) } ?? Double(canvas.defaultCounterSize)
            let stepSize = Int((diameter / 2).rounded())
            addSizePill(current: stepSize, presets: [5, 8, 12, 16, 24, 32, 48, 64], dots: true,
                        key: "macStepSize", minValue: 4, maxValue: 76)
        }

        // --- MAGNIFIER SLIDER (1.5–8×, 92 px wide) ---
        if kind == "magnifier" {
            let z = (fields["zoom"] as? NSNumber)?.doubleValue ?? 2.5
            let readout = ShippedChrome.label(String(format: "%.1f×", z), size: 12, color: ShippedChrome.muted, mono: true)
            readout.widthAnchor.constraint(equalToConstant: 34).isActive = true
            let slider = ChromeSlider(value: z, minValue: 1.5, maxValue: 8.0, target: self, action: #selector(changeMagnifierZoom(_:)))
            slider.isContinuous = true
            slider.setAccessibilityLabel("Magnification")
            slider.widthAnchor.constraint(equalToConstant: 92).isActive = true
            slider.toolTip = "How much the callout magnifies"
            properties.addArrangedSubview(readout)
            properties.addArrangedSubview(slider)
        }

        // --- ARROWHEAD (drawn graphic samples + "Both ends" footer inside menu) ---
        if hasArrowhead {
            let head = fields["head"] as? String ?? "solidTriangle"
            let both = fields["startHead"] is String
            let currentLabel = EditorSamples.arrowheads.first { $0.code == head }?.label ?? "Filled"
            let images = EditorSamples.arrowheads.map { EditorSamples.arrowheadImage($0.code) as NSImage? }
            let footer: (() -> [NSMenuItem])? = arrow ? { [weak self] in
                let item = PropertyMenuItem(title: "Both ends") { [weak self] in
                    guard let self else { return }
                    let f = self.canvas.selected.first.map { self.canvas.project.marks[$0].fields } ?? self.canvas.styleFields
                    let curBoth = f["startHead"] is String
                    var h = f["head"] as? String ?? "solidTriangle"
                    if h == "none" { h = "solidTriangle" }
                    self.canvas.setStyle(curBoth ? ["startHead": NSNull()] : ["head": h, "startHead": h])
                    self.refreshProperties()
                }
                item.image = EditorSamples.bothEndsImage()
                item.state = both ? .on : .off
                return [item]
            } : nil
            _ = menu(currentLabel, name: "Arrowhead", width: 92,
                     items: EditorSamples.arrowheads.map { ($0.label, $0.code) },
                     images: images,
                     select: { ($0 as? String) == head },
                     footer: footer) { [weak self] value in
                guard let value = value as? String else { return }
                self?.canvas.setStyle(["head": value, "startHead": both && value != "none" ? value : NSNull()])
                self?.refreshProperties()
            }
        }

        // --- LINE STYLE (Solid, Dashed, Dotted, Cloud with drawn graphic samples) ---
        if hasLineStyle {
            let choices = cloudCapable ? EditorSamples.lineStyles : EditorSamples.lineStyles.filter { $0.code != "cloud" }
            let current = fields["lineStyle"] as? String ?? (kind.contains("cloud") ? "cloud" : "solid")
            let label = choices.first { $0.code == current }?.label ?? "Solid"
            let images = choices.map { EditorSamples.lineImage($0.code) as NSImage? }
            _ = menu(label, name: "Line style", width: 92,
                     items: choices.map { ($0.label, $0.code) },
                     images: images,
                     select: { ($0 as? String) == current }) { [weak self] value in
                self?.canvas.setStyle(["lineStyle": value])
                self?.refreshProperties()
            }
        }

        // --- POLYLINE "Curve" TOGGLE ---
        if kind == "polyline" && !isCloudStyle {
            let curved = fields["polylineCurved"] as? Bool == true
            let curveBtn = ChromeButton("Curve", width: 52, height: 22) { [weak self] in
                self?.canvas.setStyle(["polylineCurved": !curved])
                self?.refreshProperties()
            }
            curveBtn.font = ShippedChrome.font(11, weight: .medium)
            curveBtn.selected = curved
            curveBtn.toolTip = "Draw a curve through the polyline points"
            curveBtn.setAccessibilityLabel("Curve polyline")
            properties.addArrangedSubview(curveBtn)
        }

        // --- CLOUD BUMP NUMERIC FIELD (36×20) ---
        if cloudCapable && isCloudStyle {
            let bumpVal = (fields["cloudIntensity"] as? NSNumber)?.intValue ?? 2
            properties.addArrangedSubview(ShippedChrome.label("Bump", size: 11, color: ShippedChrome.muted))
            let bumpField = NSTextField(string: "\(bumpVal)")
            bumpField.font = ShippedChrome.font(12)
            bumpField.alignment = .center
            bumpField.textColor = ShippedChrome.ink
            bumpField.drawsBackground = true
            bumpField.backgroundColor = ShippedChrome.field
            bumpField.isBordered = false
            bumpField.wantsLayer = true
            bumpField.layer?.cornerRadius = 5
            bumpField.setAccessibilityLabel("Cloud bump size")
            bumpField.toolTip = "Cloud bump size"
            bumpField.cell?.sendsActionOnEndEditing = true
            bumpField.widthAnchor.constraint(equalToConstant: 36).isActive = true
            bumpField.heightAnchor.constraint(equalToConstant: 20).isActive = true
            bumpField.target = self
            bumpField.action = #selector(changeCloudBump(_:))
            properties.addArrangedSubview(bumpField)
        }

        // --- TEXT ROW (Font color, family, size, B/I/U/S, 3×3 align grid, "Aa", "More format") ---
        if hasText {
            let fontColor = Renderer.color(fields["fontColor"] as? String ?? fields["color"] as? String ?? Renderer.hex(canvas.color))
            let fcWell = ChromeSwatch("Font color", color: fontColor, size: 22) {}
            fcWell.wellMode = true
            fcWell.toolTip = "Font color"
            fcWell.target = self
            fcWell.action = #selector(openFontColorWell(_:))
            properties.addArrangedSubview(fcWell)

            let families = ["Segoe UI", "Arial", "Helvetica", "Times New Roman", "Courier New", "Georgia", "Verdana"]
            let curFamily = (fields["fontFamily"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Segoe UI"
            _ = menu(curFamily, name: "Font", width: 98,
                     items: families.map { ($0, $0) },
                     select: { ($0 as? String) == curFamily }) { [weak self] value in
                self?.canvas.setStyle(["fontFamily": value])
                self?.refreshProperties()
            }

            let fontSizes = [8, 9, 10, 11, 12, 14, 16, 18, 20, 24, 28, 32, 36, 40, 48, 56, 64, 72]
            let curSize = (fields["fontSize"] as? NSNumber)?.intValue ?? 16
            _ = menu("\(curSize) pt", name: "Font size", width: 64,
                     items: fontSizes.map { ("\($0) pt", $0) },
                     select: { ($0 as? Int) == curSize }) { [weak self] value in
                self?.canvas.setStyle(["fontSize": value])
                self?.refreshProperties()
            }

            for (letter, key, name) in [("B", "bold", "Bold"), ("I", "italic", "Italic"),
                                        ("U", "underline", "Underline"), ("S", "strike", "Strikethrough")] {
                let on = fields[key] as? Bool == true
                let btn = ChromeButton(letter, width: 24, height: 22) { [weak self] in
                    self?.canvas.setStyle([key: !on])
                    self?.refreshProperties()
                }
                btn.font = ShippedChrome.font(12, weight: letter == "B" ? .bold : .regular)
                btn.selected = on
                btn.toolTip = name
                btn.setAccessibilityLabel(name)
                properties.addArrangedSubview(btn)
            }

            let hAlign = (fields["align"] as? String ?? "left").lowercased()
            let vAlign = (fields["verticalAlign"] as? String ?? "top").lowercased()
            let alignBtn = ChromeButton("Text alignment", width: 26, height: 22, glyphOnly: true) { [weak self] in
                guard let self else { return }
                guard let anchor = properties.arrangedSubviews.compactMap({ $0 as? ChromeButton })
                    .first(where: { $0.accessibilityLabel() == "Text alignment" }) else { return }
                let pop = AlignGridPopover(hAlign: hAlign, vAlign: vAlign) { [weak self] h, v in
                    self?.canvas.setStyle(["align": h, "verticalAlign": v])
                    self?.refreshProperties()
                }
                alignPopover = pop
                pop.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
            }
            alignBtn.toolTip = "Text alignment"
            alignBtn.customGlyphDraw = { rect, col in
                EditorSamples.drawAlignGridIcon(in: rect, hAlign: hAlign, vAlign: vAlign, color: col)
            }
            properties.addArrangedSubview(alignBtn)

            let aa = ChromeButton("Aa", width: 32, height: 24) { [weak self] in
                guard let self else { return }
                if let index = canvas.selected.first, ["text", "callout"].contains(canvas.project.marks[index].kind) {
                    canvas.beginEditingSelectedText()
                }
            }
            aa.face = ShippedChrome.field
            aa.font = ShippedChrome.font(12, weight: .semibold)
            aa.radius = 5
            aa.toolTip = "Edit text"
            aa.setAccessibilityLabel("Edit text")
            aa.isEnabled = mark.map { ["text", "callout"].contains($0.kind) } ?? false
            properties.addArrangedSubview(aa)

            let moreFmt = ChromeButton("More format", glyph: "More", width: 26, height: 22, glyphOnly: true) { [weak self] in
                self?.showMoreFormatOverflow()
            }
            moreFmt.toolTip = "More format"
            properties.addArrangedSubview(moreFmt)
        }

        // --- COUNTER SERIES & START (Start only when a counter is selected!) ---
        if counter {
            addCounterControls(showStart: isCounterSelected)
        }
    }

    @objc private func openRowColorWell(_ sender: ChromeSwatch) {
        let mark = canvas.selected.first.map { canvas.project.marks[$0] }
        let kind = mark?.kind ?? canvas.currentTool.rawValue.lowercased()
        let fields = mark?.fields ?? canvas.styleFields
        let stroke = mark.map { Renderer.color($0.fields["color"] as? String) } ?? canvas.color
        let fill: NSColor = {
            if let hex = fields["fillColor"] as? String { return Renderer.color(hex) }
            if fields["fill"] as? String == "Solid" { return stroke }
            if fields["fill"] as? String == "Quarter" { return stroke.withAlphaComponent(0.25) }
            return NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0)
        }()
        let hasFillTabs = ["rectangle", "ellipse", "polygon", "cloud", "revision cloud", "text", "callout"].contains(kind)
        openColorPickerPopover(relativeTo: sender, currentStroke: stroke, currentFill: fill,
                               showFillBorderTabs: hasFillTabs, initialWell: .border,
                               onApplyFill: { [weak self] in self?.applyFillColor($0) },
                               onApply: { [weak self] in self?.applyColor($0) })
    }

    @objc private func openFontColorWell(_ sender: ChromeSwatch) {
        let mark = canvas.selected.first.map { canvas.project.marks[$0] }
        let fields = mark?.fields ?? canvas.styleFields
        let fontColor = Renderer.color(fields["fontColor"] as? String ?? fields["color"] as? String ?? Renderer.hex(canvas.color))
        openColorPickerPopover(relativeTo: sender, currentStroke: fontColor, showFillBorderTabs: false) { [weak self] color in
            self?.canvas.setStyle(["fontColor": Renderer.hex(color)])
            self?.refreshProperties()
        }
    }

    private func showMoreFormatOverflow() {
        guard let anchor = properties.arrangedSubviews.compactMap({ $0 as? ChromeButton })
            .first(where: { $0.accessibilityLabel() == "More format" }) else { return }
        let stack = NSStackView(views: [
            ChromeButton("Annotation Style…", width: 140, height: 26) { [weak self] in
                self?.formatOverflowPopover?.performClose(nil)
                self?.annotationStyle()
            }
        ])
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
        let vc = NSViewController()
        vc.view = windowMaterial(content: stack, fill: ShippedChrome.popover, border: ShippedChrome.popoverBorder)
        vc.preferredContentSize = stack.fittingSize
        let pop = NSPopover()
        pop.contentViewController = vc
        pop.behavior = .transient
        pop.appearance = NSAppearance(named: .darkAqua)
        formatOverflowPopover = pop
        pop.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
    }

    private func addCounterControls(showStart: Bool) {
        let active = canvas.counterSeries
        var series = CounterSeries.existing(in: canvas.project.marks)
        if !series.contains(where: { $0.id == active.id }) { series.append(active) }
        let names = series.enumerated().map { index, entry in
            "Count \(index + 1) · \(canvas.project.marks.count { CounterSeries.matches($0, id: entry.id) })"
        }
        let index = series.firstIndex { $0.id == active.id } ?? 0
        let picker = ChromeMenuButton(names[index], choices: names + ["New series", "Delete series"],
                                      selected: index, width: 108, height: 22) { [weak self] choice in
            guard let self else { return }
            if choice < series.count { canvas.setCounterSeries(series[choice]) }
            else if choice == series.count { canvas.setCounterSeries(CounterSeries()) }
            else { canvas.deleteCounterSeries(active.id) }
            refreshProperties()
        }
        picker.radius = 6
        picker.setAccessibilityLabel("Counter series")
        properties.addArrangedSubview(picker)

        if showStart {
            let label = ShippedChrome.label("Start", size: 11, color: ShippedChrome.muted)
            let start = NSTextField(string: String(active.start))
            start.font = ShippedChrome.font(12)
            start.alignment = .center
            start.textColor = ShippedChrome.ink
            start.drawsBackground = true
            start.backgroundColor = ShippedChrome.field
            start.isBordered = false
            start.wantsLayer = true
            start.layer?.cornerRadius = 5
            start.setAccessibilityLabel("Start number")
            start.toolTip = "Start number"
            start.cell?.sendsActionOnEndEditing = true
            start.widthAnchor.constraint(equalToConstant: 42).isActive = true
            start.heightAnchor.constraint(equalToConstant: 20).isActive = true
            start.target = self
            start.action = #selector(changeCounterStart(_:))
            properties.addArrangedSubview(label)
            properties.addArrangedSubview(start)
        }
    }

    @objc private func changeCloudBump(_ sender: NSTextField) {
        let value = Int(sender.stringValue.trimmingCharacters(in: .whitespaces)) ?? 2
        let clamped = min(20, max(1, value))
        sender.stringValue = "\(clamped)"
        canvas.setStyle(["cloudIntensity": clamped])
        refreshProperties()
    }

    @objc private func changeMagnifierZoom(_ sender: NSSlider) {
        let value = (sender.doubleValue * 2).rounded() / 2
        canvas.setStyle(["zoom": value])
        if let label = properties.arrangedSubviews.compactMap({ $0 as? NSTextField }).first {
            label.stringValue = String(format: "%.1f×", value)
        }
    }

    @objc private func changeImageOpacity(_ sender: NSSlider) {
        let percent = Int(sender.doubleValue.rounded())
        canvas.setStyle(["macOpacity": Double(percent) / 100])
        if let label = properties.arrangedSubviews.compactMap({ $0 as? NSTextField }).last {
            label.stringValue = "\(percent)%"
        }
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

    // MARK: - Row 2 Swap Motion (34 px clip band, Windows RowMotion.cs)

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
        let host = RowGhost(frame: CGRect(x: strip.frame.minX, y: strip.frame.minY,
                                          width: strip.frame.width, height: Self.row2Height))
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

    // MARK: - Actions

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
            self?.updateTools()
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
            updateTools()
        } catch { report(error) }
    }

    @objc func background() {
        if let composerWindow, composerWindow.isVisible { composerWindow.close(); return }
        canvas.commitInlineText()
        composerWindow = BackgroundComposer.open(project: canvas.project, parent: window, saveFolder: saveFolder, report: report) { [weak self] project in
            self?.canvas.applyBackdrop(from: project)
            self?.updateCanvasSizeReadout()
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

    private final class StyleEdits: NSObject, NSTextFieldDelegate {
        var keys: Set<String> = []
        func controlTextDidChange(_ note: Notification) {
            if let key = (note.object as? NSTextField)?.identifier?.rawValue { keys.insert(key) }
        }
    }

    struct StyleForm {
        let view: NSView
        let changes: () -> (fields: [String: Any], text: String)
    }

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
            ("Cloud bump size", "cloudIntensity", 2, 1, 20, 1),
            ("Font size", "fontSize", 16, 4, 512, 1)
        ] {
            let field = NSTextField()
            field.doubleValue = ((values[key] as? NSNumber)?.doubleValue ?? base) * scale
            watch(field, key)
            append(label, key: key, view: field) { min(maxValue, max(minValue, field.doubleValue / scale)) }
        }
        for (label, key, titles, codes) in [
            ("Line style", "lineStyle", ["Solid", "Dashed", "Dotted", "Cloud"],
             ["solid", "dashed", "dotted", "cloud"]),
            ("Arrowhead", "head", ["None", "Filled", "Open", "Circle", "Square", "Bar"],
             ["none", "solidTriangle", "vShape", "openCircle", "square", "horizontalLine"]),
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
        family.placeholderString = "Segoe UI"
        watch(text, "text")
        watch(family, "fontFamily")
        append("Font family", key: "fontFamily", view: family) { family.stringValue }
        var fontColor = Renderer.color(values["fontColor"] as? String ?? values["color"] as? String)
        let color = ChromeSwatch("Custom color", color: fontColor, spectrum: true, size: 22) {}
        color.target = self
        color.action = #selector(openStyleFormSwatch(_:))
        styleFormSwatchActions.setObject(ColorChoiceAction { fontColor = $0; edits.keys.insert("fontColor") }, forKey: color)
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

    private let styleFormSwatchActions = NSMapTable<ChromeSwatch, ColorChoiceAction>.weakToStrongObjects()

    @objc private func openStyleFormSwatch(_ swatch: ChromeSwatch) {
        guard let apply = styleFormSwatchActions.object(forKey: swatch)?.apply else { return }
        openColorPickerPopover(relativeTo: swatch, currentStroke: swatch.color, onApply: apply)
    }

    @objc private func annotationStyle() {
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
        let controls = ImageResizeControls(size: bounds.size)
        alert.accessoryView = controls
        alert.window.initialFirstResponder = controls.width
        alert.addButton(withTitle: "Resize")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        transform(.resize(controls.targetSize))
    }

    @objc private func cropAspect() {
        let alert = NSAlert()
        alert.messageText = "Crop Aspect"
        let titles = ["Free"] + AspectPreset.all.map(\.title)
        let selected = AspectPreset.all.firstIndex { $0.ratio == canvas.cropRatio }.map { $0 + 1 } ?? 0
        let ratios = ChromeMenuButton(titles[selected], choices: titles, selected: selected, width: 175)
        alert.accessoryView = ratios
        alert.addButton(withTitle: "Set Aspect")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        canvas.cropRatio = ratios.indexOfSelectedItem == 0 ? nil : AspectPreset.all[ratios.indexOfSelectedItem - 1].ratio
        armTool(.crop)
    }

    private func copyFlattenedImage() -> CGImage? {
        canvas.commitInlineText()
        do {
            let flattened = try Renderer.flattened(canvas.project)
            guard try Images.copyPNG(Images.png(flattened), to: clipboard) else {
                throw WinShotError.message("Could not write the image to the clipboard.")
            }
            return flattened
        } catch {
            report(error)
            return nil
        }
    }

    @objc func copyImage() {
        guard !copyInProgress, let flattened = copyFlattenedImage() else { return }
        copyInProgress = true
        cancelPendingCopyHandoff()
        copyButton?.setGlyph("Check", morph: true)
        copyButton?.setAccessibilityLabel("Copied")
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, window?.isVisible == true {
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.copyHandoffWorkItem != nil else { return }
                self.copyHandoffWorkItem = nil
                guard self.window?.isVisible == true else { return }
                self.returnCopyToCard(flattened)
            }
            copyHandoffWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(Self.copyConfirmationMilliseconds), execute: work)
        } else {
            returnCopyToCard(flattened)
        }
    }

    private func returnCopyToCard(_ image: CGImage) {
        guard let window else { return }
        var landing: (frame: CGRect, reveal: () -> Void)?
        let existing = originCardFrame?()
        if let applyToCard, existing != nil || copyLanding == nil {
            applyToCard(image)
            if let existing { landing = (existing, {}) }
        } else {
            landing = copyLanding?(image, window.screen)
        }
        applyToCard = nil
        guard let landing, window.isVisible, WinShotMotion.enabled,
              let content = window.contentView, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else {
            landing?.reveal()
            window.orderOut(nil)
            close()
            return
        }
        content.cacheDisplay(in: content.bounds, to: rep)
        let preview = NSImage(size: content.bounds.size)
        preview.addRepresentation(rep)
        let origin = window.frame
        let snapshot = NSPanel(contentRect: origin, styleMask: [.borderless, .nonactivatingPanel],
                               backing: .buffered, defer: false)
        snapshot.isReleasedWhenClosed = false
        snapshot.animationBehavior = .none
        snapshot.backgroundColor = .clear
        snapshot.isOpaque = false
        snapshot.ignoresMouseEvents = true
        snapshot.level = .floating
        let imageView = NSImageView(image: preview)
        imageView.imageScaling = .scaleAxesIndependently
        imageView.wantsLayer = true
        imageView.layer?.cornerRadius = 10
        imageView.layer?.masksToBounds = true
        snapshot.contentView = imageView
        snapshot.setFrame(origin, display: true)
        let screen = window.screen
        let scale = window.backingScaleFactor
        snapshot.orderFrontRegardless()
        window.orderOut(nil)
        copyMotion.run(Self.copyLandingMilliseconds, on: screen, ease: WinShotMotion.easeInCubic) { progress in
            snapshot.setFrame(WinShotMotion.rect(origin, landing.frame, progress, scale: scale), display: true)
        } done: { [weak self] in
            snapshot.close()
            landing.reveal()
            self?.close()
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
    private let filename: () -> String
    private let report: (Error) -> Void
    private var press: CGPoint?
    private var draggedURL: URL?

    init(filename: @escaping () -> String, report: @escaping (Error) -> Void, image: @escaping () -> CGImage?) {
        render = image
        self.filename = filename
        self.report = report
        super.init("Drag & Drop", glyph: "Grip", width: 116, height: 30, run: {})
        face = .clear
        edge = .clear
        font = ShippedChrome.font(13, weight: .medium)
        toolTip = "Drag this image into another app"
    }

    required init?(coder: NSCoder) { nil }

    func makeDragPayload() throws -> (url: NSURL, image: CGImage)? {
        guard let image = render() else { return nil }
        return (try DragPNG.write(image, filename: filename()) as NSURL, image)
    }

    override func mouseDown(with event: NSEvent) { press = event.locationInWindow }
    override func mouseUp(with event: NSEvent) { press = nil }

    override func mouseDragged(with event: NSEvent) {
        let point = event.locationInWindow
        guard let press, hypot(point.x - press.x, point.y - press.y) >= 4 else { return }
        self.press = nil
        do {
            guard let payload = try makeDragPayload() else { return }
            draggedURL = payload.url as URL
            let item = NSDraggingItem(pasteboardWriter: payload.url)
            let ratio = min(160 / CGFloat(payload.image.width), 120 / CGFloat(payload.image.height), 1)
            let size = CGSize(width: CGFloat(payload.image.width) * ratio, height: CGFloat(payload.image.height) * ratio)
            let localPoint = convert(point, from: nil)
            item.setDraggingFrame(CGRect(x: localPoint.x - size.width / 2, y: localPoint.y - size.height / 2,
                                         width: size.width, height: size.height), contents: Images.appKit(payload.image))
            beginDraggingSession(with: [item], event: event, source: self)
        } catch { report(error) }
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        if let draggedURL { DragPNG.retire(draggedURL) }
        draggedURL = nil
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
}

private final class ColorChoiceAction: NSObject {
    let apply: (NSColor) -> Void
    init(_ apply: @escaping (NSColor) -> Void) { self.apply = apply }
}
