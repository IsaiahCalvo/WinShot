import AppKit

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
    private let apply: (Project) -> Void
    private let close: () -> Void
    private let preset = NSPopUpButton()
    private let ratio = NSPopUpButton()
    private let padding = NSTextField()
    private let radius = NSTextField()
    private let frameWidth = NSTextField()
    private var wallpaper: CGImage?
    private let shadow = NSButton(checkboxWithTitle: "Drop shadow", target: nil, action: nil)
    private let softness = NSSlider(value: 24, minValue: 0, maxValue: 64, target: nil, action: nil)
    private let intensity = NSSlider(value: 60, minValue: 0, maxValue: 100, target: nil, action: nil)
    private let start = NSColorWell()
    private let end = NSColorWell()
    private let size = ShippedChrome.label("", size: 11, color: ShippedChrome.muted)
    private var colors: [String]

    init(project: Project, apply: @escaping (Project) -> Void, close: @escaping () -> Void) {
        preview = BackgroundPreview(project)
        self.apply = apply
        self.close = close
        colors = Self.colors(project.backdrop ?? [:])
        super.init(nibName: nil, bundle: nil)
        let current = project.backdrop
        wallpaper = (current?["wallpaper"] as? Int).flatMap { project.images[$0] }
        frameWidth.integerValue = current?["frameWidth"] as? Int ?? 0
        start.color = Renderer.color(colors.first)
        end.color = Renderer.color(colors.last)
        padding.integerValue = current?["padding"] as? Int ?? 48
        radius.integerValue = current?["radius"] as? Int ?? 14
        shadow.state = current?["shadow"] as? Bool == false ? .off : .on
        softness.doubleValue = current?["shadowBlur"] as? Double ?? 24
        intensity.doubleValue = (current?["shadowOpacity"] as? Double ?? 0.6) * 100
        ratio.addItems(withTitles: ["Fit content"] + AspectPreset.all.map(\.title))
        if let prior = current?["ratio"] as? Double,
           let index = AspectPreset.all.firstIndex(where: { $0.ratio == prior }) { ratio.selectItem(at: index + 1) }
    }

    required init?(coder: NSCoder) { nil }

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
        let title = ShippedChrome.label("Background Composer", size: 15)
        title.font = ShippedChrome.font(15, weight: .semibold)
        let stack = NSStackView(views: [title, preview, size])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        preview.widthAnchor.constraint(equalToConstant: 328).isActive = true
        preview.heightAnchor.constraint(equalToConstant: 126).isActive = true
        func row(_ label: String, _ controls: [NSView]) {
            let name = ShippedChrome.label(label, size: 12)
            name.widthAnchor.constraint(equalToConstant: 96).isActive = true
            if let control = controls.first as? NSControl { control.setAccessibilityLabel(label) }
            let row = NSStackView(views: [name] + controls)
            row.spacing = 8
            stack.addArrangedSubview(row)
        }

        preset.addItem(withTitle: "Custom")
        preset.menu?.addItem(PropertyMenuItem(title: "Desktop Wallpaper") { [weak self] in self?.useWallpaper() })
        for (name, stops) in Self.gradients {
            preset.menu?.addItem(PropertyMenuItem(title: name) { [weak self] in self?.choose(stops) })
        }
        preset.menu?.addItem(.separator())
        for hex in Self.solids {
            let item = PropertyMenuItem(title: hex) { [weak self] in self?.choose([hex, hex]) }
            item.image = NSImage(size: CGSize(width: 13, height: 13), flipped: false) { rect in
                Renderer.color(hex).setFill()
                rect.fill()
                return true
            }
            preset.menu?.addItem(item)
        }
        if let gradient = Self.gradients.first(where: { $0.1 == colors }) { preset.selectItem(withTitle: gradient.0) }
        if colors.first == colors.last { preset.selectItem(withTitle: colors[0]) }
        if wallpaper != nil { preset.selectItem(at: 1) }
        for field in [padding, radius, frameWidth] {
            field.widthAnchor.constraint(equalToConstant: 60).isActive = true
            field.delegate = self
        }
        for well in [start, end] {
            well.target = self
            well.action = #selector(changeColor)
            well.widthAnchor.constraint(equalToConstant: 45).isActive = true
        }
        end.setAccessibilityLabel("End color")
        for control in [shadow, softness, intensity, ratio] as [NSControl] {
            control.target = self
            control.action = #selector(refresh)
        }
        for slider in [softness, intensity] { slider.widthAnchor.constraint(equalToConstant: 150).isActive = true }
        row("Preset", [preset])
        row("Colors", [start, end])
        row("Padding", [padding])
        row("Corners", [radius])
        row("White frame", [frameWidth])
        row("Aspect ratio", [ratio])
        stack.addArrangedSubview(shadow)
        row("Shadow softness", [softness])
        row("Shadow opacity", [intensity])
        let remove = ChromeButton("Remove", width: 70) { [weak self] in self?.finish(false) }
        let cancel = ChromeButton("Cancel", width: 68) { [weak self] in self?.close() }
        let done = ChromeButton("Apply", width: 70) { [weak self] in
            guard let self else { return }
            finish(true)
        }
        done.makePrimary()
        cancel.keyEquivalent = "\u{1b}"
        stack.addArrangedSubview(NSStackView(views: [remove, cancel, done]))
        refresh()
        view = windowMaterial(content: stack, fill: ShippedChrome.chrome)
        preferredContentSize = stack.fittingSize
    }

    private func useWallpaper() {
        guard let screen = view.window?.screen ?? NSScreen.main,
              let url = NSWorkspace.shared.desktopImageURL(for: screen),
              let image = WindowCaptureAppearance.load(url, pixels: 4096) else {
            NSSound.beep()
            return
        }
        wallpaper = image
        refresh()
    }

    private func choose(_ stops: [String]) {
        wallpaper = nil
        colors = stops
        start.color = Renderer.color(stops.first)
        end.color = Renderer.color(stops.last)
        refresh()
    }

    @objc private func changeColor() {
        wallpaper = nil
        preset.selectItem(at: 0)
        colors = [Renderer.hex(start.color), Renderer.hex(end.color)]
        refresh()
    }

    @objc private func refresh() {
        let aspect = ratio.indexOfSelectedItem > 0 ? AspectPreset.all[ratio.indexOfSelectedItem - 1].ratio : nil
        var fields = Self.fields(colors: colors, padding: padding.integerValue, radius: radius.integerValue,
                                 ratio: aspect, shadow: shadow.state == .on, softness: softness.doubleValue,
                                 intensity: intensity.doubleValue)
        fields["frameWidth"] = max(0, min(64, frameWidth.integerValue))
        preview.project.applyBackdrop(fields, wallpaper: wallpaper)
        let bounds = Renderer.canvasBounds(preview.project)
        size.stringValue = "\(Int(bounds.width)) × \(Int(bounds.height)) px"
        softness.isEnabled = shadow.state == .on
        intensity.isEnabled = shadow.state == .on
        preview.needsDisplay = true
    }

    private func finish(_ keep: Bool) {
        if keep { refresh() } else { preview.project.applyBackdrop(nil, wallpaper: nil) }
        apply(preview.project)
        close()
    }
}

extension BackgroundComposer: NSTextFieldDelegate {
    func controlTextDidChange(_ obj: Notification) { refresh() }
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
        let scale = min((bounds.width - 12) / source.width, (bounds.height - 12) / source.height)
        guard scale > 0 else { return }
        cg.saveGState()
        cg.translateBy(x: bounds.midX - source.midX * scale, y: bounds.midY - source.midY * scale)
        cg.scaleBy(x: scale, y: scale)
        Renderer.draw(project)
        cg.restoreGState()
    }
}
