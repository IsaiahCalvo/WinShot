import AppKit
import CoreImage

@MainActor
final class BackgroundComposer: NSViewController {
    static let gradients: [(String, [String])] = """
        Azure|#0A84FF,#6DD5ED
        Deep Ocean|#0F2027,#203A43,#2C5364
        Purple Haze|#CC2B5E,#753A88
        Lavender|#9796F0,#FBC7D4
        Sunset|#FF512F,#F09819
        Dusk|#355C7D,#6C5B7B,#C06C84
        Emerald|#11998E,#38EF7D
        Aurora|#43CEA2,#185A9D
        Graphite|#232526,#414345
        Peach|#FFD3A5,#FD6585
        Mint|#A8FF78,#78FFD6
        Cobalt|#141E30,#243B55
        Blush|#F6D5F7,#FBE9D7
        Ember|#870000,#190A05
        Citrus|#FDC830,#F37335
        Slate|#3E5151,#DECBA4
        Ultraviolet|#654EA3,#EAAFC8
        Ice|#E0EAFC,#CFDEF3
        """.split(separator: "\n").map { row in
            let parts = row.split(separator: "|")
            return (String(parts[0]), parts[1].split(separator: ",").map(String.init))
        }
    static let solids = "#FFFFFF,#F2F2F7,#D1D1D6,#8E8E93,#3A3A3C,#1E1E1E,#000000,#0A84FF,#5AC8FA,#34C759,#30D158,#FFD60A,#FF9F0A,#FF453A,#FF375F,#AF52DE,#5E5CE6,#64D2FF".split(separator: ",").map(String.init)

    private let preview: BackgroundPreview
    private let source: CGImage
    private let apply: (Project) -> Void
    private let close: () -> Void
    private let report: @MainActor (Error) -> Void
    private let saveFolder: URL?
    private let padding = ChromeSlider(value: 48, minValue: 0, maxValue: 240, target: nil, action: nil)
    private let radius = ChromeSlider(value: 14, minValue: 0, maxValue: 80, target: nil, action: nil)
    private let frameWidth = ChromeSlider(value: 0, minValue: 0, maxValue: 64, target: nil, action: nil)
    private let softness = ChromeSlider(value: 24, minValue: 0, maxValue: 64, target: nil, action: nil)
    private let intensity = ChromeSlider(value: 60, minValue: 0, maxValue: 100, target: nil, action: nil)
    private let size = ShippedChrome.label("", size: 11, color: ShippedChrome.muted, mono: true)
    private var selectors: [(ChromeButton, String)] = []
    private var swatches: [(ChromeSwatch, String)] = []
    private var colors: [String]
    private var ratio: Double?
    private var wallpaper: CGImage?
    private var selection: String
    private var hasShadow: Bool
    private var picker: ChromeColorPicker?
    private let preferences: UserDefaults
    private var alignment = "CC"
    private var balances = false
    private var contentBounds: CGRect?
    private var imagePath: String?
    private var activePreset: String?
    var chooseImage: () -> URL? = {
        let panel = NSOpenPanel()
        panel.title = "Choose background image"
        panel.allowedContentTypes = [.image]
        return panel.runModal() == .OK ? panel.url : nil
    }
    static let alignments = ["TL", "TC", "TR", "CL", "CC", "CR", "BL", "BC", "BR"]
    static let aspects: [(title: String, ratio: Double)] =
        AspectPreset.all.map { ($0.title, $0.ratio) } + [("1.91:1", 1.91)]
    private static let lastUsedKey = "backgroundComposerLastUsed"
    private static let presetKey = "backgroundComposerPresets"

    init(project: Project, saveFolder: URL? = nil, preferences: UserDefaults = .standard,
         report: (@MainActor (Error) -> Void)? = nil,
         apply: @escaping (Project) -> Void, close: @escaping () -> Void) {
        self.preferences = preferences
        preview = BackgroundPreview(project)
        source = project.source
        self.apply = apply
        self.close = close
        self.report = report ?? { Toast.report($0) }
        self.saveFolder = saveFolder
        let current = project.backdrop
        colors = Self.colors(current ?? [:])
        wallpaper = (current?["wallpaper"] as? Int).flatMap { project.images[$0] }
        ratio = current?["ratio"] as? Double
        hasShadow = current?["shadow"] as? Bool != false
        selection = current == nil ? "None" : current?["macBackgroundChoice"] as? String ?? "Custom"
        alignment = current?["align"] as? String ?? "CC"
        balances = current?["autoBalance"] as? Bool == true
        imagePath = current?["wallpaperPath"] as? String
        super.init(nibName: nil, bundle: nil)
        for (control, value) in [(padding, current?["padding"] as? Int ?? 48),
                                 (radius, current?["radius"] as? Int ?? 14),
                                 (frameWidth, current?["frameWidth"] as? Int ?? 0)] {
            control.maxValue = max(control.maxValue, Double(value))
            control.integerValue = value
        }
        softness.doubleValue = current?["shadowBlur"] as? Double ?? 24
        intensity.doubleValue = (current?["shadowOpacity"] as? Double ?? 0.6) * 100
    }

    required init?(coder: NSCoder) { nil }

    static func open(project: Project, parent: NSWindow?, saveFolder: URL? = nil,
                     report: @escaping (Error) -> Void, apply: @escaping (Project) -> Void) -> NSWindow {
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = "Background Composer"
        panel.isReleasedWhenClosed = false
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.titlebarAppearsTransparent = true
        panel.backgroundColor = ShippedChrome.chrome
        let composer = BackgroundComposer(project: project, saveFolder: saveFolder, report: report,
                                          apply: apply, close: { [weak panel] in panel?.close() })
        panel.contentViewController = composer
        panel.setContentSize(composer.preferredContentSize)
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
        var result: [String: Any] = ["start": colors.first ?? "#0A84FF", "end": colors.last ?? "#6DD5ED",
                                    "padding": min(512, max(0, padding)), "radius": min(512, max(0, radius)),
                                    "shadow": shadow, "shadowBlur": softness, "shadowOpacity": intensity / 100]
        if colors.count > 2 { result["stops"] = colors }
        if let ratio { result["ratio"] = ratio }
        return result
    }

    override func loadView() {
        let width: CGFloat = 940, height: CGFloat = 690, sidebar: CGFloat = 260, footer: CGFloat = 42
        let root = ShippedChrome.surface(ShippedChrome.canvas)
        root.frame.size = CGSize(width: width, height: height)
        root.appearance = NSAppearance(named: .darkAqua)
        view = root
        preferredContentSize = root.frame.size
        preview.frame = CGRect(x: sidebar, y: footer, width: width - sidebar, height: height - footer)
        root.addSubview(preview)

        let side = ShippedChrome.surface(ShippedChrome.chrome)
        side.frame = CGRect(x: 0, y: footer, width: sidebar, height: height - footer)
        root.addSubview(side)
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        func heading(_ title: String) { stack.addArrangedSubview(ShippedChrome.label(title, size: 12, weight: .semibold)) }

        let presetTarget = ChromeButton("Presets", width: 198, height: 26) { [weak self] in self?.showPresets() }
        presetTarget.face = ShippedChrome.raised
        presetTarget.edge = ShippedChrome.color(0x33FFFFFF)
        presetTarget.textLeft = true
        presetTarget.trailingHint = "⌄"
        presetAnchor = presetTarget
        presetTarget.widthAnchor.constraint(equalToConstant: 164).isActive = true
        let add = ChromeButton("Save preset", glyph: "Plus", width: 26, height: 26, glyphOnly: true) { [weak self] in self?.addPreset() }
        let remove = ChromeButton("Delete preset", glyph: "Trash", width: 26, height: 26, glyphOnly: true) { [weak self] in
            self?.deletePreset()
        }
        remove.fallbackSymbol = "trash"
        remove.isEnabled = false
        deleteButton = remove
        stack.addArrangedSubview(NSStackView(views: [presetTarget, add, remove]))
        if preferences.dictionary(forKey: Self.lastUsedKey) != nil {
            let previous = ChromeButton("Apply previous settings", width: 224, height: 26) { [weak self] in
                self?.applyPrevious()
            }
            previous.face = ShippedChrome.raised
            previousButton = previous
            stack.addArrangedSubview(previous)
        }
        let none = ChromeButton("None", width: 224, height: 26) { [weak self] in self?.select("None") }
        selectors.append((none, "None"))
        stack.addArrangedSubview(none)

        heading("Gradients")
        let gradients = Self.gradients.map { name, stops -> ChromeButton in
            let tile = BackgroundTile(name, colors: stops) { [weak self] in self?.select(name, colors: stops) }
            selectors.append((tile, name))
            return tile
        }
        for start in stride(from: 0, to: gradients.count, by: 4) {
            let row = NSStackView(views: Array(gradients[start..<min(start + 4, gradients.count)]))
            row.spacing = 6
            stack.addArrangedSubview(row)
        }

        heading("Wallpapers")
        let wallpaperButton = ChromeButton("Desktop wallpaper", width: 142, height: 24) { [weak self] in self?.useWallpaper() }
        let blur = ChromeButton("Blurred", width: 76, height: 24) { [weak self] in self?.useBlurred() }
        selectors.append((wallpaperButton, "Wallpaper"))
        selectors.append((blur, "Blurred"))
        stack.addArrangedSubview(NSStackView(views: [wallpaperButton, blur]))
        let file = ChromeButton("Choose image…", width: 224, height: 24) { [weak self] in
            guard let self, let url = chooseImage() else { return }
            useImage(url)
        }
        selectors.append((file, "Image"))
        stack.addArrangedSubview(file)
        heading("Plain")
        swatches = Self.solids.map { hex in
            (ChromeSwatch(hex, color: Renderer.color(hex)) { [weak self] in self?.select(hex, colors: [hex, hex]) }, hex)
        }
        for start in stride(from: 0, to: swatches.count, by: 9) {
            let row = NSStackView(views: swatches[start..<min(start + 9, swatches.count)].map { $0.0 })
            row.spacing = 5
            stack.addArrangedSubview(row)
        }
        let start = ChromeButton("Start color…", width: 108, height: 24) { [weak self] in self?.customColor(first: true) }
        let end = ChromeButton("End color…", width: 108, height: 24) { [weak self] in self?.customColor(first: false) }
        colorAnchors = [start, end]
        stack.addArrangedSubview(NSStackView(views: [start, end]))
        let hex = NSTextField(string: "")
        hex.placeholderString = "Hex color, e.g. #1E90FF"
        hex.font = ShippedChrome.font(12)
        hex.setAccessibilityLabel("Background hex color")
        hex.widthAnchor.constraint(equalToConstant: 224).isActive = true
        hex.target = self
        hex.action = #selector(typeHex(_:))
        stack.addArrangedSubview(hex)

        heading("Layout")
        let selected = Self.aspects.firstIndex { $0.ratio == ratio }.map { $0 + 1 } ?? 0
        let aspectTitles = ["Fit content"] + Self.aspects.map(\.title)
        let aspect = ChromeMenuButton(aspectTitles[selected], choices: aspectTitles, selected: selected, width: 224) { [weak self] index in
            self?.ratio = index > 0 ? Self.aspects[index - 1].ratio : nil
            if self?.selection == "None" { self?.selection = "Custom" }
            self?.refresh()
        }
        aspect.setAccessibilityLabel("Canvas shape")
        aspectButton = aspect
        stack.addArrangedSubview(aspect)
        let names = ["top left", "top", "top right", "left", "center", "right", "bottom left", "bottom", "bottom right"]
        alignmentButtons = zip(Self.alignments, names).map { code, name in
            let button = ChromeButton("Align \(name)", width: 30, height: 22, glyphOnly: true) { [weak self] in
                self?.alignment = code
                self?.layoutChanged()
            }
            button.face = ShippedChrome.raised
            button.fallbackSymbol = "circle.fill"
            button.glyphSize = 5
            button.selectedEdge = ShippedChrome.accent
            return button
        }
        let grid = NSStackView(views: stride(from: 0, to: 9, by: 3).map { start in
            let row = NSStackView(views: Array(alignmentButtons[start..<start + 3]))
            row.spacing = 3
            return row
        })
        grid.orientation = .vertical
        grid.spacing = 3
        let balance = ChromeCheckbox("Auto-balance margins")
        balance.toolTip = "Center what is visible in the capture, not just its edges"
        balance.state = balances ? .on : .off
        balance.target = self
        balance.action = #selector(toggleBalance(_:))
        balanceButton = balance
        stack.addArrangedSubview(grid)
        stack.addArrangedSubview(balance)
        for (label, slider) in [("Padding", padding), ("Corners", radius), ("White frame", frameWidth),
                                ("Shadow softness", softness), ("Shadow opacity", intensity)] {
            if slider === softness {
                let shadow = ChromeButton("Drop shadow", width: 120, height: 24) { [weak self] in
                    self?.hasShadow.toggle()
                    self?.refresh()
                }
                shadow.checkbox = true
                shadow.setButtonType(.pushOnPushOff)
                shadow.state = hasShadow ? .on : .off
                shadowButton = shadow
                stack.addArrangedSubview(shadow)
            }
            let caption = ShippedChrome.label(label, size: 11)
            caption.widthAnchor.constraint(equalToConstant: 96).isActive = true
            slider.setAccessibilityLabel(label)
            slider.isContinuous = true
            slider.target = self
            slider.action = #selector(layoutChanged)
            slider.widthAnchor.constraint(equalToConstant: 120).isActive = true
            stack.addArrangedSubview(NSStackView(views: [caption, slider]))
        }
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: sidebar, height: side.bounds.height))
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        let document = BackgroundSidebar(frame: CGRect(x: 0, y: 0, width: sidebar, height: stack.fittingSize.height))
        stack.frame = document.bounds
        document.addSubview(stack)
        scroll.documentView = document
        side.addSubview(scroll)

        let bottom = ShippedChrome.surface(ShippedChrome.chrome, border: ShippedChrome.line)
        bottom.frame = CGRect(x: 0, y: 0, width: width, height: footer)
        root.addSubview(bottom)
        size.frame = CGRect(x: 15, y: 12, width: 160, height: 18)
        bottom.addSubview(size)
        let copy = ChromeButton("Copy", glyph: "Copy", width: 74) { [weak self] in
            guard let self else { return }
            do { try Images.copyPNG(Images.png(Renderer.flattened(preview.project)), to: .general) }
            catch { report(error) }
        }
        let save = ChromeButton("Save as…", width: 100) { [weak self] in
            guard let self else { return }
            do { try CaptureFileActions.saveAs(Renderer.flattened(preview.project), folder: saveFolder, named: "WinShot Capture") }
            catch { report(error) }
        }
        save.makePrimary()
        let done = ChromeButton("Apply", width: 63) { [weak self] in
            guard let self else { return }
            rememberLastUsed()
            apply(preview.project)
            close()
        }
        let actions = NSStackView(views: [done, copy, save])
        actions.spacing = 6
        actions.frame.size = actions.fittingSize
        actions.frame.origin = CGPoint(x: width - actions.frame.width - 12, y: 6)
        bottom.addSubview(actions)
        refresh()
    }

    private weak var presetAnchor: ChromeButton?
    private weak var shadowButton: ChromeButton?
    private var colorAnchors: [ChromeButton] = []
    private weak var deleteButton: ChromeButton?
    private weak var previousButton: ChromeButton?
    private weak var aspectButton: ChromeMenuButton?
    private weak var balanceButton: ChromeButton?
    private var alignmentButtons: [ChromeButton] = []
    private var presets: [[String: Any]] {
        preferences.array(forKey: Self.presetKey) as? [[String: Any]] ?? []
    }

    private func name(_ preset: [String: Any], at index: Int) -> String {
        preset["name"] as? String ?? "Custom \(index + 1)"
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        rememberLastUsed()
    }

    private var state: [String: Any] {
        var result = Self.fields(colors: colors, padding: padding.integerValue, radius: radius.integerValue,
                                 ratio: ratio, shadow: hasShadow, softness: softness.doubleValue,
                                 intensity: intensity.doubleValue)
        result["frameWidth"] = frameWidth.integerValue
        result["macBackgroundChoice"] = selection
        result["align"] = alignment
        result["autoBalance"] = balances
        if selection == "Image", let imagePath { result["wallpaperPath"] = imagePath }
        return result
    }

    private func rememberLastUsed() {
        // A reopened project has its own picture but no path, so it could not be applied again.
        guard selection != "None", !(selection == "Image" && imagePath == nil) else { return }
        preferences.set(state, forKey: Self.lastUsedKey)
    }

    /// Puts every control back the way a saved composition had it.
    private func restore(_ fields: [String: Any], choice: String) {
        padding.integerValue = fields["padding"] as? Int ?? 48
        radius.integerValue = fields["radius"] as? Int ?? 14
        frameWidth.integerValue = fields["frameWidth"] as? Int ?? 0
        softness.doubleValue = fields["shadowBlur"] as? Double ?? 24
        intensity.doubleValue = 100 * (fields["shadowOpacity"] as? Double ?? 0.6)
        hasShadow = fields["shadow"] as? Bool != false
        ratio = fields["ratio"] as? Double
        alignment = fields["align"] as? String ?? "CC"
        balances = fields["autoBalance"] as? Bool == true
        colors = Self.colors(fields)
        aspectButton?.selectItem(at: Self.aspects.firstIndex { $0.ratio == ratio }.map { $0 + 1 } ?? 0)
        balanceButton?.state = balances ? .on : .off
        let kind = fields["macBackgroundChoice"] as? String
        if kind == "Wallpaper" { useWallpaper() }
        else if kind == "Blurred" { useBlurred() }
        else if kind == "Image", let path = fields["wallpaperPath"] as? String { useImage(URL(fileURLWithPath: path)) }
        else { select(choice) }
    }

    private func applyPrevious() {
        guard let fields = preferences.dictionary(forKey: Self.lastUsedKey) else { return }
        restore(fields, choice: fields["macBackgroundChoice"] as? String ?? "Custom")
        previousButton?.isHidden = true
    }

    func useImage(_ url: URL) {
        guard let image = WindowCaptureAppearance.load(url, pixels: 4096) else {
            report(WinShotError.message("Could not open this image."))
            refresh()
            return
        }
        selection = "Image"
        wallpaper = image
        imagePath = url.path
        refresh()
    }

    @objc private func typeHex(_ sender: NSTextField) {
        guard let color = ChromeColorPicker.parse(sender.stringValue) else { NSSound.beep(); return }
        let value = Renderer.hex(color)
        sender.stringValue = "#" + value.suffix(6)
        select("Custom", colors: [value, value])
    }

    @objc private func toggleBalance(_ sender: ChromeButton) {
        balances = sender.state == .on
        layoutChanged()
    }

    private func showPresets() {
        guard let anchor = presetAnchor else { return }
        let menu = NSMenu()
        for (name, stops) in Self.gradients {
            menu.addItem(PropertyMenuItem(title: name) { [weak self] in self?.select(name, colors: stops) })
        }
        if !presets.isEmpty { menu.addItem(.separator()) }
        for item in presetItems() { menu.addItem(item) }
        menu.popUp(positioning: nil, at: CGPoint(x: 0, y: -3), in: anchor)
    }

    func presetItems() -> [NSMenuItem] {
        presets.enumerated().map { index, fields in
            let title = name(fields, at: index)
            return PropertyMenuItem(title: title) { [weak self] in
                guard let self else { return }
                restore(fields, choice: title)
                activePreset = title
                presetAnchor?.title = title
                deleteButton?.isEnabled = true
            }
        }
    }

    private func addPreset() {
        guard preview.project.backdrop != nil else { NSSound.beep(); return }
        var fields = state
        let taken = Set(presets.enumerated().map { name($1, at: $0) })
        var number = presets.count + 1
        while taken.contains("Custom \(number)") { number += 1 }
        let title = "Custom \(number)"
        fields["name"] = title
        preferences.set(presets + [fields], forKey: Self.presetKey)
        activePreset = title
        presetAnchor?.title = title
        presetAnchor?.needsDisplay = true
        deleteButton?.isEnabled = true
    }

    private func deletePreset() {
        guard let activePreset else { return }
        let remaining = presets.enumerated().compactMap { index, fields -> [String: Any]? in
            let title = name(fields, at: index)
            guard title != activePreset else { return nil }
            var kept = fields
            kept["name"] = title
            return kept
        }
        preferences.set(remaining, forKey: Self.presetKey)
        self.activePreset = nil
        deleteButton?.isEnabled = false
        presetAnchor?.title = selection == "None" ? "Presets" : selection
        presetAnchor?.needsDisplay = true
    }

    private func useWallpaper() {
        guard let screen = view.window?.screen ?? NSScreen.main,
              let url = NSWorkspace.shared.desktopImageURL(for: screen),
              let image = WindowCaptureAppearance.load(url, pixels: 4096) else { NSSound.beep(); return }
        selection = "Wallpaper"
        wallpaper = image
        refresh()
    }

    private func useBlurred() {
        let input = CIImage(cgImage: source)
        let scale = min(1, 512 / max(input.extent.width, input.extent.height))
        let small = input.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let blurred = small.clampedToExtent().applyingGaussianBlur(sigma: 16).cropped(to: small.extent)
        guard let image = CIContext().createCGImage(blurred, from: small.extent) else { NSSound.beep(); return }
        selection = "Blurred"
        wallpaper = image
        refresh()
    }

    private func select(_ choice: String, colors: [String]? = nil) {
        wallpaper = nil
        selection = choice
        if let colors { self.colors = colors }
        refresh()
    }

    private func customColor(first: Bool) {
        let index = first ? 0 : colors.count - 1
        let picker = ChromeColorPicker(color: Renderer.color(colors[index])) { [weak self] color in
            guard let self else { return }
            var next = colors
            next[index] = Renderer.hex(color)
            select("Custom", colors: next)
        }
        self.picker = picker
        let anchor = colorAnchors[first ? 0 : 1]
        picker.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxX)
    }

    @objc private func layoutChanged() {
        if selection == "None" { selection = "Custom" }
        refresh()
    }

    private func refresh() {
        if selection == "None" {
            preview.project.applyBackdrop(nil, wallpaper: nil)
        } else {
            var fields = state
            if balances {
                let content = contentBounds ?? BackgroundBalance.contentBounds(of: source)
                contentBounds = content
                fields["margins"] = BackgroundBalance.margins(source: CGSize(width: source.width, height: source.height),
                                                              content: content, padding: padding.integerValue)
            }
            preview.project.applyBackdrop(fields, wallpaper: wallpaper)
        }
        for (index, button) in alignmentButtons.enumerated() {
            button.selected = Self.alignments[index] == alignment
            // Position only shows where the canvas has spare room.
            button.isEnabled = ratio != nil
        }
        for (button, name) in selectors {
            button.selected = name == selection
            button.selectedEdge = ShippedChrome.accent
        }
        for (swatch, hex) in swatches { swatch.checked = hex == selection }
        activePreset = nil
        deleteButton?.isEnabled = false
        presetAnchor?.title = selection == "None" ? "Presets" : selection
        presetAnchor?.needsDisplay = true
        shadowButton?.state = hasShadow ? .on : .off
        softness.isEnabled = hasShadow
        intensity.isEnabled = hasShadow
        let bounds = Renderer.canvasBounds(preview.project)
        size.stringValue = "\(Int(bounds.width)) × \(Int(bounds.height)) px"
        preview.needsDisplay = true
    }
}

private final class BackgroundSidebar: NSView {
    override var isFlipped: Bool { true }
}

private final class BackgroundTile: ChromeButton {
    private let colors: [String]

    init(_ title: String, colors: [String], run: @escaping () -> Void) {
        self.colors = colors
        super.init(title, width: 51, height: 25, glyphOnly: true, run: run)
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let tile = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 5, yRadius: 5)
        NSGradient(colors: colors.map { Renderer.color($0) })?.draw(in: tile, angle: -35)
        (selected ? ShippedChrome.accent : ShippedChrome.line).setStroke()
        tile.lineWidth = selected ? 2 : 1
        tile.stroke()
    }
}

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
        let scale = min((bounds.width - 84) / source.width, (bounds.height - 84) / source.height)
        guard scale > 0 else { return }
        cg.saveGState()
        cg.translateBy(x: bounds.midX - source.midX * scale, y: bounds.midY - source.midY * scale)
        cg.scaleBy(x: scale, y: scale)
        cg.saveGState()
        cg.setShadow(offset: CGSize(width: 0, height: 5), blur: 22, color: NSColor.black.withAlphaComponent(0.55).cgColor)
        cg.setFillColor(ShippedChrome.chrome.cgColor)
        cg.fill(source)
        cg.restoreGState()
        Renderer.draw(project)
        cg.restoreGState()
    }
}
