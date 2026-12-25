import AppKit
import CoreImage

@MainActor
final class BackgroundComposer: NSViewController, NSTextFieldDelegate {
    struct GradientSpec {
        let name: String
        let stops: [String]
        let mesh: (base: String, glowA: String, glowB: String)?
    }

    /// Exact 20 Windows gradients in BackgroundPresets.All order (including Mesh and Nebula).
    static let gradientSpecs: [GradientSpec] = [
        GradientSpec(name: "Azure", stops: ["#0A84FF", "#6DD5ED"], mesh: nil),
        GradientSpec(name: "Deep Ocean", stops: ["#0F2027", "#203A43", "#2C5364"], mesh: nil),
        GradientSpec(name: "Purple Haze", stops: ["#CC2B5E", "#753A88"], mesh: nil),
        GradientSpec(name: "Lavender", stops: ["#9796F0", "#FBC7D4"], mesh: nil),
        GradientSpec(name: "Sunset", stops: ["#FF512F", "#F09819"], mesh: nil),
        GradientSpec(name: "Dusk", stops: ["#355C7D", "#6C5B7B", "#C06C84"], mesh: nil),
        GradientSpec(name: "Emerald", stops: ["#11998E", "#38EF7D"], mesh: nil),
        GradientSpec(name: "Aurora", stops: ["#43CEA2", "#185A9D"], mesh: nil),
        GradientSpec(name: "Graphite", stops: ["#232526", "#414345"], mesh: nil),
        GradientSpec(name: "Mesh", stops: ["#4158D0", "#C850C0", "#FFCC70"],
                     mesh: (base: "#4158D0", glowA: "#C850C0", glowB: "#FFCC70")),
        GradientSpec(name: "Peach", stops: ["#FFD3A5", "#FD6585"], mesh: nil),
        GradientSpec(name: "Mint", stops: ["#A8FF78", "#78FFD6"], mesh: nil),
        GradientSpec(name: "Cobalt", stops: ["#141E30", "#243B55"], mesh: nil),
        GradientSpec(name: "Blush", stops: ["#F6D5F7", "#FBE9D7"], mesh: nil),
        GradientSpec(name: "Ember", stops: ["#870000", "#190A05"], mesh: nil),
        GradientSpec(name: "Citrus", stops: ["#FDC830", "#F37335"], mesh: nil),
        GradientSpec(name: "Slate", stops: ["#3E5151", "#DECBA4"], mesh: nil),
        GradientSpec(name: "Ultraviolet", stops: ["#654EA3", "#EAAFC8"], mesh: nil),
        GradientSpec(name: "Ice", stops: ["#E0EAFC", "#CFDEF3"], mesh: nil),
        GradientSpec(name: "Nebula", stops: ["#2B1055", "#7597DE", "#FF61A6"],
                     mesh: (base: "#2B1055", glowA: "#7597DE", glowB: "#FF61A6"))
    ]

    static let gradients: [(String, [String])] = gradientSpecs.map { ($0.name, $0.stops) }

    static let solids = "#FFFFFF,#F2F2F7,#D1D1D6,#8E8E93,#3A3A3C,#1E1E1E,#000000,#0A84FF,#5AC8FA,#34C759,#30D158,#FFD60A,#FF9F0A,#FF453A,#FF375F,#AF52DE,#5E5CE6,#64D2FF"
        .split(separator: ",").map(String.init)

    static let alignments: [(code: String, tooltip: String)] = [
        ("TL", "Top left"), ("TC", "Top center"), ("TR", "Top right"),
        ("CL", "Center left"), ("CC", "Center"), ("CR", "Center right"),
        ("BL", "Bottom left"), ("BC", "Bottom center"), ("BR", "Bottom right")
    ]

    static let aspects: [(title: String, tag: String, ratio: Double?)] = [
        ("Auto", "auto", nil),
        ("16:9 (X / Twitter)", "16:9", 16.0 / 9.0),
        ("1.91:1 (Link preview)", "1.91:1", 1.91),
        ("4:3 (Slides)", "4:3", 4.0 / 3.0),
        ("1:1 (Instagram)", "1:1", 1.0),
        ("9:16 (Story)", "9:16", 9.0 / 16.0)
    ]

    private static let defaultWidth: CGFloat = 1060
    private static let defaultHeight: CGFloat = 680
    private static let minWidth: CGFloat = 880
    private static let minHeight: CGFloat = 540
    private static let sidebarWidth: CGFloat = 280
    private static let lastUsedKey = "backgroundComposerLastUsed"
    private static let presetKey = "backgroundComposerPresets"

    private let preview: BackgroundPreview
    private let source: CGImage
    private let apply: ((Project) -> Void)?
    private let close: () -> Void
    private let report: @MainActor (Error) -> Void
    private let saveFolder: URL?
    private let preferences: UserDefaults

    // Exact Windows slider ranges & defaults
    let padding = ChromeSlider(value: 64, minValue: 0, maxValue: 200, target: nil, action: nil)
    let frameWidth = ChromeSlider(value: 0, minValue: 0, maxValue: 64, target: nil, action: nil)
    let radius = ChromeSlider(value: 12, minValue: 0, maxValue: 32, target: nil, action: nil)
    let softness = ChromeSlider(value: 32, minValue: 4, maxValue: 100, target: nil, action: nil)
    let intensity = ChromeSlider(value: 0.55, minValue: 0.2, maxValue: 0.8, target: nil, action: nil)

    private let padValueLabel = ShippedChrome.label("64 px", size: 11, color: ShippedChrome.muted, mono: true)
    private let insetValueLabel = ShippedChrome.label("0 px", size: 11, color: ShippedChrome.muted, mono: true)
    private let blurValueLabel = ShippedChrome.label("32", size: 11, color: ShippedChrome.muted, mono: true)
    private let intensityValueLabel = ShippedChrome.label("55%", size: 11, color: ShippedChrome.muted, mono: true)
    private let radiusValueLabel = ShippedChrome.label("12 px", size: 11, color: ShippedChrome.muted, mono: true)
    private let sizeLabel = ShippedChrome.label("", size: 11, color: ShippedChrome.muted, mono: true)
    private let presetNameHeader = ShippedChrome.label("Azure", size: 12, color: ShippedChrome.muted, weight: .semibold)

    private var selectors: [(ChromeButton, String)] = []
    private var swatches: [(ChromeSwatch, String)] = []
    private var colors: [String]
    private var meshSpec: (base: String, glowA: String, glowB: String)?
    private var isTransparent = false
    private var ratio: Double?
    private var wallpaper: CGImage?
    private var selection: String
    private var hasShadow: Bool
    private var alignment = "CC"
    private var balances = false
    private var contentBounds: CGRect?
    private var imagePath: String?
    private var activePreset: String?
    private var customWallpapers: [(name: String, image: CGImage, path: String?)] = []
    private var blurredImages: [(name: String, image: CGImage)] = []
    private var desktopWallpaperImage: CGImage?

    private weak var presetAnchor: ChromeButton?
    private weak var deleteButton: ChromeButton?
    private weak var previousButton: ChromeButton?
    private weak var shadowButton: ChromeButton?
    private weak var aspectButton: ChromeMenuButton?
    private weak var balanceButton: ChromeButton?
    private weak var hexField: NSTextField?
    private weak var hexInvalidRing: NSView?
    private weak var hexSwatchView: NSView?
    private weak var wallpaperGrid: NSStackView?
    private var alignmentButtons: [ChromeButton] = []

    // Preset glide tween (220 ms WinShotMotion.swap, easeOutCubic)
    private let glideTween = WinShotMotion.Tween()
    private var glideTargetState: [String: Any]?
    private(set) var isGliding = false

    var chooseImage: () -> URL? = {
        let panel = NSOpenPanel()
        panel.title = "Choose background image"
        panel.allowedContentTypes = [.image]
        return panel.runModal() == .OK ? panel.url : nil
    }

    init(project: Project, saveFolder: URL? = nil, preferences: UserDefaults = .standard,
         report: (@MainActor (Error) -> Void)? = nil,
         apply: ((Project) -> Void)? = nil, close: @escaping () -> Void) {
        self.preferences = preferences
        preview = BackgroundPreview(project)
        source = project.source
        self.apply = apply
        self.close = close
        self.report = report ?? { Toast.report($0) }
        self.saveFolder = saveFolder

        let current = project.backdrop
        if let current {
            colors = Self.colors(current)
            if let b = current["meshBase"] as? String, let a = current["meshGlowA"] as? String, let g = current["meshGlowB"] as? String {
                meshSpec = (b, a, g)
            }
            isTransparent = current["transparent"] as? Bool == true
            wallpaper = (current["wallpaper"] as? Int).flatMap { project.images[$0] }
            ratio = current["ratio"] as? Double
            hasShadow = current["shadow"] as? Bool != false
            selection = current["macBackgroundChoice"] as? String ?? (isTransparent ? "Transparent" : "Azure")
            alignment = current["align"] as? String ?? "CC"
            balances = current["autoBalance"] as? Bool == true
            imagePath = current["wallpaperPath"] as? String
            padding.doubleValue = Double(min(200, max(0, current["padding"] as? Int ?? 64)))
            frameWidth.doubleValue = Double(min(64, max(0, current["frameWidth"] as? Int ?? 0)))
            radius.doubleValue = Double(min(32, max(0, current["radius"] as? Int ?? 12)))
            softness.doubleValue = min(100, max(4, current["shadowBlur"] as? Double ?? 32))
            intensity.doubleValue = min(0.8, max(0.2, current["shadowOpacity"] as? Double ?? 0.55))
        } else {
            // Exact Windows BackgroundComposerState.Default: Azure, pad 64, inset 0, shadow on, blur 32, opacity 0.55, radius 12, CC, Auto
            colors = Self.gradientSpecs[0].stops
            meshSpec = nil
            isTransparent = false
            wallpaper = nil
            ratio = nil
            hasShadow = true
            selection = "Azure"
            alignment = "CC"
            balances = false
            imagePath = nil
            padding.doubleValue = 64
            frameWidth.doubleValue = 0
            radius.doubleValue = 12
            softness.doubleValue = 32
            intensity.doubleValue = 0.55
        }
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    static func open(project: Project, parent: NSWindow?, saveFolder: URL? = nil,
                     report: @escaping (Error) -> Void, apply: ((Project) -> Void)? = nil) -> NSWindow {
        let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: defaultWidth, height: defaultHeight),
                            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        panel.title = "WinShot — Background"
        panel.contentMinSize = CGSize(width: minWidth, height: minHeight)
        panel.isReleasedWhenClosed = false
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.titlebarAppearsTransparent = true
        panel.backgroundColor = ShippedChrome.canvas
        let composer = BackgroundComposer(project: project, saveFolder: saveFolder, report: report,
                                          apply: apply, close: { [weak panel] in panel?.close() })
        panel.contentViewController = composer
        panel.setContentSize(CGSize(width: defaultWidth, height: defaultHeight))
        panel.center()
        parent?.addChildWindow(panel, ordered: .above)
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
        return panel
    }

    nonisolated static func colors(_ backdrop: [String: Any]) -> [String] {
        if let stops = backdrop["stops"] as? [String], stops.count >= 2 { return stops }
        return [backdrop["start"] as? String ?? "#0A84FF", backdrop["end"] as? String ?? "#6DD5ED"]
    }

    static func fields(colors: [String], padding: Int, radius: Int, ratio: Double?,
                       shadow: Bool, softness: Double, intensity: Double) -> [String: Any] {
        let opacity = intensity > 1.0 ? intensity / 100.0 : intensity
        var result: [String: Any] = [
            "start": colors.first ?? "#0A84FF",
            "end": colors.last ?? "#6DD5ED",
            "padding": min(200, max(0, padding)),
            "radius": min(32, max(0, radius)),
            "shadow": shadow,
            "shadowBlur": min(100, max(4, softness)),
            "shadowOpacity": min(0.8, max(0.2, opacity))
        ]
        if colors.count > 2 { result["stops"] = colors }
        if let ratio { result["ratio"] = ratio }
        return result
    }

    // MARK: - View Construction (1060×680, 280 px Left Panel with Internal Commit Bar)

    override func loadView() {
        let root = ComposerDropRoot(frame: CGRect(x: 0, y: 0, width: Self.defaultWidth, height: Self.defaultHeight))
        root.wantsLayer = true
        root.layer?.backgroundColor = ShippedChrome.canvas.cgColor
        root.appearance = NSAppearance(named: .darkAqua)
        root.onDropImageURL = { [weak self] url in self?.useImage(url) }
        view = root
        preferredContentSize = CGSize(width: Self.defaultWidth, height: Self.defaultHeight)

        // Left 280 px Panel
        let side = ShippedChrome.surface(ShippedChrome.chrome)
        side.setAccessibilityIdentifier("background-composer-sidebar")
        side.frame = CGRect(x: 0, y: 0, width: Self.sidebarWidth, height: Self.defaultHeight)
        side.autoresizingMask = [.height]
        root.addSubview(side)

        let sideBorder = ShippedChrome.surface(ShippedChrome.line)
        sideBorder.frame = CGRect(x: Self.sidebarWidth - 1, y: 0, width: 1, height: Self.defaultHeight)
        sideBorder.autoresizingMask = [.height]
        side.addSubview(sideBorder)

        // Live Preview (right of 280 px panel, full height, down-only scaling, 24 px margin)
        preview.frame = CGRect(x: Self.sidebarWidth, y: 0,
                               width: Self.defaultWidth - Self.sidebarWidth, height: Self.defaultHeight)
        preview.autoresizingMask = [.width, .height]
        preview.setAccessibilityIdentifier("background-composer-preview")
        root.addSubview(preview)

        // Commit Bar INSIDE the 280 px Left Panel
        let commitHeight: CGFloat = 68
        let commitBar = ShippedChrome.surface(ShippedChrome.chrome)
        commitBar.setAccessibilityIdentifier("background-composer-commit-bar")
        commitBar.frame = CGRect(x: 0, y: 0, width: Self.sidebarWidth - 1, height: commitHeight)
        commitBar.autoresizingMask = [.width]
        side.addSubview(commitBar)

        let commitLine = ShippedChrome.surface(ShippedChrome.line)
        commitLine.frame = CGRect(x: 0, y: commitHeight - 1, width: Self.sidebarWidth - 1, height: 1)
        commitLine.autoresizingMask = [.width]
        commitBar.addSubview(commitLine)

        sizeLabel.toolTip = "Output size in pixels"
        sizeLabel.setAccessibilityLabel("Output size in pixels")
        sizeLabel.frame = CGRect(x: 14, y: commitHeight - 24, width: Self.sidebarWidth - 28, height: 16)
        commitBar.addSubview(sizeLabel)

        let standalone = apply == nil
        let copyBtn = ChromeButton("Copy", width: standalone ? 123 : 64, height: 28) { [weak self] in
            guard let self else { return }
            do { try Images.copyPNG(Images.png(Renderer.flattened(preview.project)), to: .general) }
            catch { report(error) }
        }
        copyBtn.face = ShippedChrome.raised
        copyBtn.edge = ShippedChrome.line
        copyBtn.font = ShippedChrome.font(12, weight: .semibold)
        copyBtn.radius = 6

        let saveBtn = ChromeButton("Save as…", width: standalone ? 123 : 88, height: 28) { [weak self] in
            guard let self else { return }
            do { try CaptureFileActions.saveAs(Renderer.flattened(preview.project), folder: saveFolder, named: "WinShot Capture") }
            catch { report(error) }
        }
        saveBtn.makePrimary()
        saveBtn.font = ShippedChrome.font(12, weight: .semibold)
        saveBtn.radius = 6

        var commitButtons: [NSView] = []
        if let onApply = apply {
            let applyBtn = ChromeButton("Apply", width: 58, height: 28) { [weak self] in
                guard let self else { return }
                finishGlideImmediately()
                rememberLastUsed()
                onApply(preview.project)
                close()
            }
            applyBtn.face = ShippedChrome.raised
            applyBtn.edge = ShippedChrome.line
            applyBtn.font = ShippedChrome.font(12, weight: .semibold)
            applyBtn.radius = 6
            commitButtons.append(applyBtn)
        }
        commitButtons.append(contentsOf: [copyBtn, saveBtn])

        let commitActions = NSStackView(views: commitButtons)
        commitActions.spacing = 6
        commitActions.frame = CGRect(x: 14, y: 10, width: Self.sidebarWidth - 28, height: 28)
        commitBar.addSubview(commitActions)

        // Scrollable controls column inside the 280 px left panel (exact 11-section Windows order)
        let innerWidth: CGFloat = Self.sidebarWidth - 28 // 252 px
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 16, right: 14)

        func sectionHeader(_ title: String) {
            let lbl = ShippedChrome.label(title, size: 12, color: ShippedChrome.muted, weight: .semibold)
            stack.addArrangedSubview(lbl)
        }

        // (1) Presets combo ("Presets…" first) + conditional Delete + Save "+" button
        let presetTarget = ChromeButton("Presets…", width: 184, height: 28) { [weak self] in self?.showPresets() }
        presetTarget.setAccessibilityLabel("Presets")
        presetTarget.face = ShippedChrome.raised
        presetTarget.edge = ShippedChrome.color(0x33FFFFFF)
        presetTarget.textLeft = true
        presetTarget.trailingHint = "⌄"
        presetTarget.font = ShippedChrome.font(12)
        presetAnchor = presetTarget

        let removeBtn = ChromeButton("Delete preset", glyph: "Trash", width: 28, height: 28, glyphOnly: true) { [weak self] in
            self?.deletePreset()
        }
        removeBtn.fallbackSymbol = "trash"
        removeBtn.toolTip = "Delete this preset"
        removeBtn.isHidden = true
        deleteButton = removeBtn

        let addBtn = ChromeButton("Save preset", glyph: "Plus", width: 28, height: 28, glyphOnly: true) { [weak self] in
            self?.addPreset()
        }
        addBtn.toolTip = "Save these settings as a preset"

        let presetRow = NSStackView(views: [presetTarget, removeBtn, addBtn])
        presetRow.spacing = 6
        stack.addArrangedSubview(presetRow)

        // (2) Conditional "Apply previous settings" button (only when last-used exists)
        if preferences.dictionary(forKey: Self.lastUsedKey) != nil {
            let previous = ChromeButton("Apply previous settings", width: innerWidth, height: 28) { [weak self] in
                self?.applyPrevious()
            }
            previous.face = ShippedChrome.raised
            previous.edge = ShippedChrome.line
            previous.font = ShippedChrome.font(12, weight: .semibold)
            previous.toolTip = "Reuse the composition from the last time this was open"
            previousButton = previous
            stack.addArrangedSubview(previous)
        }

        // (3) PresetNameHeader
        presetNameHeader.setAccessibilityIdentifier("background-preset-name-header")
        stack.addArrangedSubview(presetNameHeader)

        // (4) Full-width "None" row
        let noneBtn = ChromeButton("None", width: innerWidth, height: 30) { [weak self] in
            self?.selectBackdrop("None")
        }
        noneBtn.face = ShippedChrome.raised
        noneBtn.edge = ShippedChrome.line
        noneBtn.selectedEdge = .white
        noneBtn.font = ShippedChrome.font(12)
        noneBtn.toolTip = "No backdrop — the shot keeps its own edges"
        selectors.append((noneBtn, "None"))
        stack.addArrangedSubview(noneBtn)

        // (5) Gradients — all 20 including Mesh & Nebula, 38×26 inside 2px ring (44×32 cells, 5 per row)
        sectionHeader("Gradients")
        let gradientTiles = Self.gradientSpecs.map { spec -> ChromeButton in
            let tile = ComposerThumbTile(spec.name, gradient: spec) { [weak self] in
                self?.selectGradient(spec)
            }
            selectors.append((tile, spec.name))
            return tile
        }
        for rowStart in stride(from: 0, to: gradientTiles.count, by: 5) {
            let row = NSStackView(views: Array(gradientTiles[rowStart..<min(rowStart + 5, gradientTiles.count)]))
            row.spacing = 6
            stack.addArrangedSubview(row)
        }

        // (6) Wallpapers (desktop wallpaper thumb + added/dropped thumbs + "+" choose-image tile at end)
        sectionHeader("Wallpapers")
        let wpGrid = NSStackView()
        wpGrid.orientation = .vertical
        wpGrid.alignment = .leading
        wpGrid.spacing = 6
        wallpaperGrid = wpGrid
        loadDesktopWallpaperThumb()
        rebuildWallpaperSection()
        stack.addArrangedSubview(wpGrid)

        // (7) Blurred (all 3 variants: "Blurred", "Blurred · light", "Blurred · dark")
        sectionHeader("Blurred")
        buildBlurredVariants()
        if !blurredImages.isEmpty {
            let blurTiles = blurredImages.map { variant -> ChromeButton in
                let tile = ComposerThumbTile(variant.name, image: variant.image) { [weak self] in
                    self?.selectBlurred(variant.name, image: variant.image)
                }
                selectors.append((tile, variant.name))
                return tile
            }
            let blurRow = NSStackView(views: blurTiles)
            blurRow.spacing = 6
            stack.addArrangedSubview(blurRow)
        }

        // (8) Plain color (18 solids + Transparent checkerboard tile + hex input with red invalid ring + 30×30 preview chip)
        sectionHeader("Plain color")
        swatches = Self.solids.map { hex in
            let sw = ChromeSwatch(hex, color: Renderer.color(hex), size: 24) { [weak self] in
                self?.selectSolid(hex)
            }
            sw.toolTip = hex
            return (sw, hex)
        }
        let transparentTile = ChromeSwatch("Transparent", color: .clear, size: 24) { [weak self] in
            self?.selectTransparent()
        }
        transparentTile.checkerboard = true
        transparentTile.toolTip = "Transparent"
        swatches.append((transparentTile, "Transparent"))

        for rowStart in stride(from: 0, to: swatches.count, by: 9) {
            let row = NSStackView(views: swatches[rowStart..<min(rowStart + 9, swatches.count)].map { $0.0 })
            row.spacing = 4
            row.edgeInsets = NSEdgeInsets(top: 2, left: 2, bottom: 2, right: 2)
            stack.addArrangedSubview(row)
        }

        // Hex input + red invalid-hex ring + 30×30 live color preview chip
        let ring = ShippedChrome.surface(.clear, radius: 6, border: .clear)
        ring.translatesAutoresizingMaskIntoConstraints = false
        ring.widthAnchor.constraint(equalToConstant: innerWidth - 36).isActive = true
        ring.heightAnchor.constraint(equalToConstant: 30).isActive = true
        hexInvalidRing = ring

        let hex = NSTextField(string: "")
        hex.placeholderString = "#1E1E2E"
        hex.font = ShippedChrome.font(12)
        hex.textColor = ShippedChrome.ink
        hex.drawsBackground = true
        hex.backgroundColor = ShippedChrome.field
        hex.isBordered = false
        hex.wantsLayer = true
        hex.layer?.cornerRadius = 5
        hex.setAccessibilityLabel("Background hex color")
        hex.toolTip = "Hex color, e.g. #1E1E2E"
        hex.target = self
        hex.action = #selector(typeHex(_:))
        hex.delegate = self
        hex.frame = CGRect(x: 2, y: 4, width: innerWidth - 40, height: 22)
        ring.addSubview(hex)
        hexField = hex

        let previewOuter = ShippedChrome.surface(.clear, radius: 6, border: ShippedChrome.line)
        previewOuter.translatesAutoresizingMaskIntoConstraints = false
        previewOuter.widthAnchor.constraint(equalToConstant: 30).isActive = true
        previewOuter.heightAnchor.constraint(equalToConstant: 30).isActive = true
        let previewInner = ShippedChrome.surface(.clear, radius: 4)
        previewInner.frame = CGRect(x: 2, y: 2, width: 26, height: 26)
        previewOuter.addSubview(previewInner)
        hexSwatchView = previewInner

        let hexRow = NSStackView(views: [ring, previewOuter])
        hexRow.alignment = .centerY
        hexRow.spacing = 6
        stack.addArrangedSubview(hexRow)

        // (9) Layout sliders with "N px" / "N%" value labels (exact Windows order)
        sectionHeader("Layout")

        func addSliderBlock(_ title: String, slider: ChromeSlider, readout: NSTextField) {
            let lbl = ShippedChrome.label(title, size: 12, color: ShippedChrome.muted)
            readout.alignment = .right
            let spacer = NSView()
            let header = NSStackView(views: [lbl, spacer, readout])
            header.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true
            slider.setAccessibilityLabel(title)
            slider.isContinuous = true
            slider.target = self
            slider.action = #selector(layoutChanged)
            slider.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true
            stack.addArrangedSubview(header)
            stack.addArrangedSubview(slider)
        }

        addSliderBlock("Padding", slider: padding, readout: padValueLabel)
        addSliderBlock("Inset", slider: frameWidth, readout: insetValueLabel)

        let balance = ChromeCheckbox("Auto-balance margins")
        balance.toolTip = "Even the gutters up around what the shot actually shows"
        balance.state = balances ? .on : .off
        balance.target = self
        balance.action = #selector(toggleBalance(_:))
        balanceButton = balance
        stack.addArrangedSubview(balance)

        let shadowCheck = ChromeCheckbox("Drop shadow")
        shadowCheck.state = hasShadow ? .on : .off
        shadowCheck.target = self
        shadowCheck.action = #selector(toggleShadow(_:))
        shadowButton = shadowCheck
        stack.addArrangedSubview(shadowCheck)

        addSliderBlock("Softness", slider: softness, readout: blurValueLabel)
        addSliderBlock("Intensity", slider: intensity, readout: intensityValueLabel)
        addSliderBlock("Corners", slider: radius, readout: radiusValueLabel)

        // (10) Alignment: 126 px-wide 3×3 dot grid (18 px inner cell, 6 px directional dot, ALWAYS ENABLED!)
        sectionHeader("Alignment")
        alignmentButtons = Self.alignments.map { entry in
            let code = entry.code
            let btn = ChromeButton("Align \(entry.tooltip.lowercased())", width: 38, height: 32, glyphOnly: true) { [weak self] in
                self?.alignment = code
                self?.refresh()
            }
            btn.toolTip = entry.tooltip
            btn.setAccessibilityLabel("Align \(entry.tooltip.lowercased())")
            btn.radius = 6
            btn.customGlyphDraw = { rect, _ in
                let box = CGRect(x: rect.midX - 9, y: rect.midY - 9, width: 18, height: 18)
                let v = code.first ?? "C"
                let h = code.last ?? "C"
                let dx: CGFloat = h == "L" ? box.minX + 3 : h == "R" ? box.maxX - 3 : box.midX
                // AppKit non-flipped: top is maxY, bottom is minY
                let dy: CGFloat = v == "T" ? box.maxY - 3 : v == "B" ? box.minY + 3 : box.midY
                (btn.selected ? NSColor.white : ShippedChrome.muted).setFill()
                NSBezierPath(ovalIn: CGRect(x: dx - 3, y: dy - 3, width: 6, height: 6)).fill()
            }
            return btn
        }
        let alignGrid = NSStackView(views: stride(from: 0, to: 9, by: 3).map { start in
            let row = NSStackView(views: Array(alignmentButtons[start..<start + 3]))
            row.spacing = 6
            return row
        })
        alignGrid.orientation = .vertical
        alignGrid.spacing = 4
        alignGrid.setAccessibilityIdentifier("background-alignment-grid")
        alignGrid.widthAnchor.constraint(equalToConstant: 126).isActive = true
        stack.addArrangedSubview(alignGrid)

        // (11) Ratio dropdown
        sectionHeader("Ratio")
        let aspectIdx = Self.aspects.firstIndex {
            if let a = $0.ratio, let b = ratio { return abs(a - b) < 0.01 }
            return $0.ratio == nil && ratio == nil
        } ?? 0
        let aspect = ChromeMenuButton(Self.aspects[aspectIdx].title, choices: Self.aspects.map(\.title),
                                      selected: aspectIdx, width: innerWidth, height: 28) { [weak self] index in
            guard let self else { return }
            ratio = Self.aspects[index].ratio
            refresh()
        }
        aspect.setAccessibilityLabel("Canvas shape")
        aspectButton = aspect
        stack.addArrangedSubview(aspect)

        let scroll = NSScrollView(frame: CGRect(x: 0, y: commitHeight, width: Self.sidebarWidth - 1,
                                                height: Self.defaultHeight - commitHeight))
        scroll.autoresizingMask = [.height]
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        stack.layoutSubtreeIfNeeded()
        let document = BackgroundSidebar(frame: CGRect(x: 0, y: 0, width: Self.sidebarWidth - 1,
                                                       height: max(scroll.bounds.height, stack.fittingSize.height)))
        stack.frame = CGRect(x: 0, y: 0, width: Self.sidebarWidth - 1, height: stack.fittingSize.height)
        document.addSubview(stack)
        scroll.documentView = document
        side.addSubview(scroll)

        refresh()
    }

    // MARK: - Wallpapers & Blurred Variants

    private func loadDesktopWallpaperThumb() {
        guard let screen = view.window?.screen ?? NSScreen.main,
              let url = NSWorkspace.shared.desktopImageURL(for: screen),
              let img = WindowCaptureAppearance.load(url, pixels: 720) else { return }
        desktopWallpaperImage = img
    }

    private func rebuildWallpaperSection() {
        guard let grid = wallpaperGrid else { return }
        for view in grid.arrangedSubviews { grid.removeArrangedSubview(view); view.removeFromSuperview() }
        selectors.removeAll { name in
            name.1 == "Desktop wallpaper" || name.1 == "Wallpaper" || name.1 == "Image"
                || customWallpapers.contains(where: { $0.name == name.1 })
        }

        var tiles: [ChromeButton] = []
        if let wp = desktopWallpaperImage {
            let tile = ComposerThumbTile("Desktop wallpaper", image: wp) { [weak self] in
                guard let self else { return }
                self.selectWallpaperImage(wp, name: "Desktop wallpaper", path: nil)
            }
            selectors.append((tile, "Desktop wallpaper"))
            tiles.append(tile)
        }
        for custom in customWallpapers {
            let tile = ComposerThumbTile(custom.name, image: custom.image) { [weak self] in
                self?.selectWallpaperImage(custom.image, name: custom.name, path: custom.path)
            }
            selectors.append((tile, custom.name))
            tiles.append(tile)
        }
        // "+" Choose image tile at end
        let plusTile = ComposerThumbTile("Choose image…", plus: true) { [weak self] in
            guard let self, let url = chooseImage() else { return }
            useImage(url)
        }
        plusTile.setAccessibilityLabel("Choose image…")
        plusTile.toolTip = "Choose image…"
        tiles.append(plusTile)

        for rowStart in stride(from: 0, to: tiles.count, by: 5) {
            let row = NSStackView(views: Array(tiles[rowStart..<min(rowStart + 5, tiles.count)]))
            row.spacing = 6
            grid.addArrangedSubview(row)
        }
    }

    private func buildBlurredVariants() {
        guard source.width > 1, source.height > 1 else { return }
        let input = CIImage(cgImage: source)
        let scale = min(1, 512 / max(input.extent.width, input.extent.height))
        let small = input.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let blurred = small.clampedToExtent().applyingGaussianBlur(sigma: 20).cropped(to: small.extent)
        let ctx = CIContext()
        guard let base = ctx.createCGImage(blurred, from: small.extent) else { return }

        let variants: [(String, NSColor?)] = [
            ("Blurred", nil),
            ("Blurred · light", ShippedChrome.color(0x4DFFFFFF)),
            ("Blurred · dark", ShippedChrome.color(0x66000000))
        ]
        blurredImages = variants.compactMap { name, tint in
            guard let tint else { return (name, base) }
            guard let cg = Images.context(base.width, base.height) else { return nil }
            let rect = CGRect(x: 0, y: 0, width: base.width, height: base.height)
            cg.draw(base, in: rect)
            cg.setFillColor(tint.cgColor)
            cg.fill(rect)
            return cg.makeImage().map { (name, $0) }
        }
    }

    // MARK: - Backdrop Selection

    private func selectGradient(_ spec: GradientSpec) {
        wallpaper = nil
        isTransparent = false
        colors = spec.stops
        meshSpec = spec.mesh
        selection = spec.name
        refresh()
    }

    private func selectSolid(_ hex: String) {
        wallpaper = nil
        isTransparent = false
        meshSpec = nil
        colors = [hex, hex]
        selection = hex
        hexField?.stringValue = hex
        setHexInvalid(false)
        updateHexSwatch(Renderer.color(hex))
        refresh()
    }

    private func selectTransparent() {
        wallpaper = nil
        isTransparent = true
        meshSpec = nil
        selection = "Transparent"
        refresh()
    }

    private func selectBlurred(_ name: String, image: CGImage) {
        wallpaper = image
        isTransparent = false
        meshSpec = nil
        selection = name
        refresh()
    }

    private func selectWallpaperImage(_ image: CGImage, name: String, path: String?) {
        wallpaper = image
        isTransparent = false
        meshSpec = nil
        imagePath = path
        selection = name
        refresh()
    }

    private func selectBackdrop(_ choice: String) {
        wallpaper = nil
        isTransparent = false
        meshSpec = nil
        selection = choice
        refresh()
    }

    func useImage(_ url: URL) {
        guard let image = WindowCaptureAppearance.load(url, pixels: 4096) else {
            report(WinShotError.message("Could not open this image."))
            refresh()
            return
        }
        let name = url.lastPathComponent
        customWallpapers.removeAll { $0.name == name }
        customWallpapers.append((name: name, image: image, path: url.path))
        rebuildWallpaperSection()
        wallpaper = image
        isTransparent = false
        meshSpec = nil
        imagePath = url.path
        selection = "Image"
        presetNameHeader.stringValue = name
        refresh()
        presetNameHeader.stringValue = name
    }

    // MARK: - Hex Input with Invalid Ring & 30×30 Swatch

    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, field === hexField else { return }
        applyHexText(field.stringValue, live: true)
    }

    @objc private func typeHex(_ sender: NSTextField) {
        applyHexText(sender.stringValue, live: false)
    }

    private func applyHexText(_ raw: String, live: Bool) {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            setHexInvalid(false)
            return
        }
        guard let parsed = ChromeColorPicker.parse(trimmed) else {
            setHexInvalid(true)
            if !live { NSSound.beep() }
            return
        }
        setHexInvalid(false)
        updateHexSwatch(parsed)
        let value = Renderer.hex(parsed)
        let shortHex = "#" + value.suffix(6)
        if !live { hexField?.stringValue = shortHex }
        wallpaper = nil
        isTransparent = false
        meshSpec = nil
        colors = [value, value]
        selection = shortHex
        refresh()
    }

    private func setHexInvalid(_ invalid: Bool) {
        hexInvalidRing?.layer?.borderColor = (invalid ? ShippedChrome.color(0xFFFF453A) : .clear).cgColor
        hexInvalidRing?.layer?.borderWidth = invalid ? 1.5 : 0
    }

    private func updateHexSwatch(_ color: NSColor) {
        hexSwatchView?.layer?.backgroundColor = color.cgColor
    }

    // MARK: - Presets & 220 ms Smooth Slider Glide

    private var presets: [[String: Any]] {
        preferences.array(forKey: Self.presetKey) as? [[String: Any]] ?? []
    }

    private func presetName(_ preset: [String: Any], at index: Int) -> String {
        preset["name"] as? String ?? "Custom \(index + 1)"
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        finishGlideImmediately()
        rememberLastUsed()
    }

    private func finishGlideImmediately() {
        glideTween.cancel()
        isGliding = false
        if let target = glideTargetState {
            glideTargetState = nil
            padding.doubleValue = Double(target["padding"] as? Int ?? 64)
            frameWidth.doubleValue = Double(target["frameWidth"] as? Int ?? 0)
            radius.doubleValue = Double(target["radius"] as? Int ?? 12)
            softness.doubleValue = target["shadowBlur"] as? Double ?? 32
            intensity.doubleValue = target["shadowOpacity"] as? Double ?? 0.55
            refresh()
        }
    }

    private var state: [String: Any] {
        var result = Self.fields(colors: colors, padding: Int(padding.doubleValue.rounded()),
                                 radius: Int(radius.doubleValue.rounded()), ratio: ratio,
                                 shadow: hasShadow, softness: softness.doubleValue,
                                 intensity: intensity.doubleValue)
        result["frameWidth"] = Int(frameWidth.doubleValue.rounded())
        result["macBackgroundChoice"] = selection
        result["align"] = alignment
        result["autoBalance"] = balances
        if isTransparent { result["transparent"] = true }
        if let meshSpec {
            result["meshBase"] = meshSpec.base
            result["meshGlowA"] = meshSpec.glowA
            result["meshGlowB"] = meshSpec.glowB
        }
        if selection == "Image", let imagePath { result["wallpaperPath"] = imagePath }
        return result
    }

    private func rememberLastUsed() {
        let snapshot = glideTargetState ?? state
        let choice = snapshot["macBackgroundChoice"] as? String ?? selection
        guard choice != "None", !(choice == "Image" && imagePath == nil) else { return }
        preferences.set(snapshot, forKey: Self.lastUsedKey)
    }

    /// Applies a saved composition: discrete choices land immediately; the 5 continuous sliders
    /// glide smoothly over WinShotMotion.swap (220 ms, easeOutCubic). A second click cancels any in-flight glide.
    func applyPresetState(_ fields: [String: Any], label: String? = nil) {
        let fromPad = padding.doubleValue
        let fromInset = frameWidth.doubleValue
        let fromBlur = softness.doubleValue
        let fromOpacity = intensity.doubleValue
        let fromRadius = radius.doubleValue

        let toPad = Double(min(200, max(0, fields["padding"] as? Int ?? 64)))
        let toInset = Double(min(64, max(0, fields["frameWidth"] as? Int ?? 0)))
        let toBlur = min(100, max(4, fields["shadowBlur"] as? Double ?? 32))
        let rawOp = fields["shadowOpacity"] as? Double ?? 0.55
        let toOpacity = min(0.8, max(0.2, rawOp > 1.0 ? rawOp / 100.0 : rawOp))
        let toRadius = Double(min(32, max(0, fields["radius"] as? Int ?? 12)))

        // Discrete choices apply immediately
        hasShadow = fields["shadow"] as? Bool != false
        ratio = fields["ratio"] as? Double
        alignment = fields["align"] as? String ?? "CC"
        balances = fields["autoBalance"] as? Bool == true
        colors = Self.colors(fields)
        isTransparent = fields["transparent"] as? Bool == true
        if let b = fields["meshBase"] as? String, let a = fields["meshGlowA"] as? String, let g = fields["meshGlowB"] as? String {
            meshSpec = (b, a, g)
        } else {
            meshSpec = nil
        }

        let aspectIdx = Self.aspects.firstIndex {
            if let a = $0.ratio, let b = ratio { return abs(a - b) < 0.01 }
            return $0.ratio == nil && ratio == nil
        } ?? 0
        aspectButton?.selectItem(at: aspectIdx)
        balanceButton?.state = balances ? .on : .off
        shadowButton?.state = hasShadow ? .on : .off

        let kind = fields["macBackgroundChoice"] as? String ?? label ?? "Azure"
        if kind == "Desktop wallpaper" || kind == "Wallpaper", let wp = desktopWallpaperImage {
            wallpaper = wp; selection = "Desktop wallpaper"
        } else if let blurred = blurredImages.first(where: { $0.name == kind }) {
            wallpaper = blurred.image; selection = blurred.name
        } else if kind == "Image", let path = fields["wallpaperPath"] as? String {
            useImage(URL(fileURLWithPath: path))
        } else if let spec = Self.gradientSpecs.first(where: { $0.name == kind }) {
            wallpaper = nil; colors = spec.stops; meshSpec = spec.mesh; selection = spec.name
        } else {
            wallpaper = nil; selection = kind
        }

        glideTween.cancel()
        var target = fields
        target["padding"] = Int(toPad.rounded())
        target["frameWidth"] = Int(toInset.rounded())
        target["shadowBlur"] = toBlur
        target["shadowOpacity"] = toOpacity
        target["radius"] = Int(toRadius.rounded())
        glideTargetState = target
        isGliding = true

        glideTween.run(WinShotMotion.swap, on: view.window?.screen, ease: WinShotMotion.easeOutCubic) { [weak self] t in
            guard let self else { return }
            let k = Double(t)
            self.padding.doubleValue = fromPad + (toPad - fromPad) * k
            self.frameWidth.doubleValue = fromInset + (toInset - fromInset) * k
            self.softness.doubleValue = fromBlur + (toBlur - fromBlur) * k
            self.intensity.doubleValue = fromOpacity + (toOpacity - fromOpacity) * k
            self.radius.doubleValue = fromRadius + (toRadius - fromRadius) * k
            self.refresh(preserveActivePreset: true)
        } done: { [weak self] in
            self?.isGliding = false
            self?.glideTargetState = nil
        }
    }

    private func applyPrevious() {
        guard let fields = preferences.dictionary(forKey: Self.lastUsedKey) else { return }
        applyPresetState(fields)
        previousButton?.isHidden = true
    }

    private func showPresets() {
        guard let anchor = presetAnchor else { return }
        let menu = NSMenu()
        let placeholder = PropertyMenuItem(title: "Presets…") { [weak self] in
            self?.activePreset = nil
            self?.presetAnchor?.title = "Presets…"
            self?.deleteButton?.isHidden = true
        }
        placeholder.state = activePreset == nil ? .on : .off
        menu.addItem(placeholder)
        for item in presetItems() { menu.addItem(item) }
        menu.popUp(positioning: nil, at: CGPoint(x: 0, y: -3), in: anchor)
    }

    func presetItems() -> [NSMenuItem] {
        presets.enumerated().map { index, fields in
            let title = presetName(fields, at: index)
            let item = PropertyMenuItem(title: title) { [weak self] in
                guard let self else { return }
                activePreset = title
                presetAnchor?.title = title
                deleteButton?.isHidden = false
                applyPresetState(fields, label: title)
                presetNameHeader.stringValue = title
            }
            item.state = title == activePreset ? .on : .off
            return item
        }
    }

    private func addPreset() {
        var fields = state
        let stem = selection.isEmpty ? "Background" : selection
        let taken = Set(presets.enumerated().map { presetName($1, at: $0).lowercased() })
        var title = stem
        var number = 2
        while taken.contains(title.lowercased()) {
            title = "\(stem) \(number)"
            number += 1
        }
        fields["name"] = title
        preferences.set(presets + [fields], forKey: Self.presetKey)
        activePreset = title
        presetAnchor?.title = title
        presetAnchor?.needsDisplay = true
        deleteButton?.isHidden = false
    }

    private func deletePreset() {
        guard let activePreset else { return }
        let remaining = presets.enumerated().compactMap { index, fields -> [String: Any]? in
            let title = presetName(fields, at: index)
            guard title != activePreset else { return nil }
            var kept = fields
            kept["name"] = title
            return kept
        }
        preferences.set(remaining, forKey: Self.presetKey)
        self.activePreset = nil
        deleteButton?.isHidden = true
        presetAnchor?.title = "Presets…"
        presetAnchor?.needsDisplay = true
    }

    @objc private func toggleBalance(_ sender: ChromeButton) {
        balances = sender.state == .on
        refresh()
    }

    @objc private func toggleShadow(_ sender: ChromeButton) {
        hasShadow = sender.state == .on
        refresh()
    }

    @objc private func layoutChanged() {
        if selection == "None" { selection = "Azure" }
        refresh()
    }

    private func refresh(preserveActivePreset: Bool = false) {
        let padInt = Int(padding.doubleValue.rounded())
        let insetInt = Int(frameWidth.doubleValue.rounded())
        let blurInt = Int(softness.doubleValue.rounded())
        let opacityPct = Int((intensity.doubleValue * 100).rounded())
        let radiusInt = Int(radius.doubleValue.rounded())

        padValueLabel.stringValue = "\(padInt) px"
        insetValueLabel.stringValue = "\(insetInt) px"
        blurValueLabel.stringValue = "\(blurInt)"
        intensityValueLabel.stringValue = "\(opacityPct)%"
        radiusValueLabel.stringValue = "\(radiusInt) px"

        if selection == "None" {
            preview.project.applyBackdrop(nil, wallpaper: nil)
        } else {
            var fields = state
            if balances {
                let content = contentBounds ?? BackgroundBalance.contentBounds(of: source)
                contentBounds = content
                fields["margins"] = BackgroundBalance.margins(
                    source: CGSize(width: source.width, height: source.height),
                    content: content, padding: padInt)
            }
            preview.project.applyBackdrop(fields, wallpaper: wallpaper)
        }

        // Alignment 3×3 dot grid is ALWAYS enabled (matching Windows BackgroundComposerWindow.xaml)
        for (index, button) in alignmentButtons.enumerated() {
            button.selected = Self.alignments[index].code == alignment
            button.isEnabled = true
            button.needsDisplay = true
        }
        for (button, name) in selectors {
            button.selected = name == selection
        }
        for (swatch, key) in swatches {
            swatch.checked = (key == selection) || (isTransparent && key == "Transparent")
        }
        if !preserveActivePreset {
            presetNameHeader.stringValue = selection
        }
        shadowButton?.state = hasShadow ? .on : .off
        softness.isEnabled = hasShadow
        intensity.isEnabled = hasShadow

        let bounds = Renderer.canvasBounds(preview.project)
        sizeLabel.stringValue = "\(Int(bounds.width)) × \(Int(bounds.height)) px"
        preview.needsDisplay = true
    }
}

// MARK: - Supporting Views

private final class ComposerDropRoot: NSView {
    var onDropImageURL: ((URL) -> Void)?
    private static let allowedExts: Set<String> = ["png", "jpg", "jpeg", "bmp", "webp", "gif"]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { nil }

    private func droppedImage(_ sender: NSDraggingInfo) -> URL? {
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                         options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return urls.first { Self.allowedExts.contains($0.pathExtension.lowercased()) }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        droppedImage(sender) == nil ? [] : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let url = droppedImage(sender) else { return false }
        onDropImageURL?(url)
        return true
    }
}

private final class BackgroundSidebar: NSView {
    override var isFlipped: Bool { true }
}

/// Exact Windows 38×26 thumbnail inside 2 px ring (radius 8, padding 1, inner radius 5),
/// hover #88FFFFFF, selected white.
private final class ComposerThumbTile: ChromeButton {
    private let gradient: BackgroundComposer.GradientSpec?
    private let thumbImage: CGImage?
    private let isPlus: Bool
    private var hovering = false

    init(_ title: String, gradient: BackgroundComposer.GradientSpec? = nil,
         image: CGImage? = nil, plus: Bool = false, run: @escaping () -> Void) {
        self.gradient = gradient
        self.thumbImage = image
        self.isPlus = plus
        // Outer ring: 38 + 2*(2 border + 1 pad) = 44 wide, 26 + 6 = 32 tall
        super.init(title, width: 44, height: 32, glyphOnly: true, run: run)
        toolTip = title
    }

    required init?(coder: NSCoder) { nil }

    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true; super.mouseEntered(with: event) }
    override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true; super.mouseExited(with: event) }

    override func draw(_ dirtyRect: NSRect) {
        let ringRect = bounds.insetBy(dx: 1, dy: 1)
        let ringPath = NSBezierPath(roundedRect: ringRect, xRadius: 8, yRadius: 8)
        if selected {
            NSColor.white.setStroke()
            ringPath.lineWidth = 2
            ringPath.stroke()
        } else if hovering {
            ShippedChrome.color(0x88FFFFFF).setStroke()
            ringPath.lineWidth = 2
            ringPath.stroke()
        }

        let innerRect = CGRect(x: bounds.midX - 19, y: bounds.midY - 13, width: 38, height: 26)
        let innerPath = NSBezierPath(roundedRect: innerRect, xRadius: 5, yRadius: 5)
        NSGraphicsContext.saveGraphicsState()
        innerPath.addClip()

        if isPlus {
            ShippedChrome.color(0x14FFFFFF).setFill()
            innerRect.fill()
            NSGraphicsContext.restoreGraphicsState()
            let attrs: [NSAttributedString.Key: Any] = [
                .font: ShippedChrome.font(18, weight: .regular),
                .foregroundColor: ShippedChrome.color(0xB3FFFFFF)
            ]
            let s = "+" as NSString
            let sz = s.size(withAttributes: attrs)
            s.draw(at: CGPoint(x: innerRect.midX - sz.width / 2, y: innerRect.midY - sz.height / 2), withAttributes: attrs)
            return
        }

        if let img = thumbImage, let cg = NSGraphicsContext.current?.cgContext {
            let drawRect = WindowCaptureAppearance.cover(img, in: innerRect)
            cg.interpolationQuality = .high
            cg.draw(img, in: drawRect)
        } else if let spec = gradient {
            if let mesh = spec.mesh, let cg = NSGraphicsContext.current?.cgContext {
                Renderer.drawMeshGradient(in: innerRect, base: Renderer.color(mesh.base),
                                          glowA: Renderer.color(mesh.glowA), glowB: Renderer.color(mesh.glowB), cg: cg)
            } else {
                NSGradient(colors: spec.stops.map { Renderer.color($0) })?.draw(in: innerRect, angle: -45)
            }
        }
        NSGraphicsContext.restoreGraphicsState()
    }
}

/// Down-only live preview on #1C1C1E WindowBg with 24 px margin and NO extra fake drop shadow.
private final class BackgroundPreview: NSView {
    var project: Project
    override var isFlipped: Bool { true }

    init(_ project: Project) { self.project = project; super.init(frame: .zero) }
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        ShippedChrome.canvas.setFill()
        bounds.fill()
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        let source = Renderer.canvasBounds(project)
        guard source.width > 0, source.height > 0 else { return }
        let availW = max(1, bounds.width - 48) // 24 px margin each side
        let availH = max(1, bounds.height - 48)
        // StretchDirection="DownOnly": never upscale small captures!
        let scale = min(1.0, min(availW / source.width, availH / source.height))
        guard scale > 0 else { return }
        cg.saveGState()
        cg.translateBy(x: bounds.midX - source.midX * scale, y: bounds.midY - source.midY * scale)
        cg.scaleBy(x: scale, y: scale)
        Renderer.draw(project, showTransparentCheckerboard: true)
        cg.restoreGState()
    }
}
