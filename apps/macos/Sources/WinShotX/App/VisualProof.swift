import AppKit
import WinShotStartup

@MainActor
enum VisualProof {
    static func write(to folder: URL) throws {
        let previous = NSApp.appearance
        defer { NSApp.appearance = previous }
        try write(to: folder, appearance: .darkAqua)
        try writeFeatures(to: folder)
        let light = folder.appendingPathComponent("Light", isDirectory: true)
        try FileManager.default.createDirectory(at: light, withIntermediateDirectories: true)
        let card = QuickAccess()
        card.show(try fixture(), present: false, light: true, copy: {}, save: {}, edit: {}, pin: {}, text: {})
        if let view = card.panel?.contentView {
            try bitmap(view).write(to: light.appendingPathComponent("QuickAccess.png"), options: .atomic)
        }
    }

    private static func write(to folder: URL, appearance: NSAppearance.Name) throws {
        NSApp.appearance = NSAppearance(named: appearance)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = try fixture()
        let project = Project(source: source, marks: [
            Mark(fields: ["type": "rectangle", "lineStyle": "cloud", "rect": [29, 114, 270, 112],
                          "color": "#E34B62", "thickness": 4]),
            Mark(fields: ["type": "curvedArrow", "points": [[333, 86], [394, 152], [452, 133]],
                          "color": "#2262EC", "thickness": 5]),
            Mark(fields: ["type": "callout", "rect": [385, 200, 194, 50],
                          "points": [[382, 175], [397, 210], [409, 219]],
                          "text": "Review this card", "fontSize": 17, "color": "#2262EC",
                          "fillColor": "#D9E7FF", "fontColor": "#182C59"]),
            Mark(fields: ["type": "redact", "rect": [50, 173, 160, 19], "style": "BlackOut"])
        ])

        let editorWindow = AnnotationEditor.makeWindow()
        let editor = AnnotationEditor(project: project, window: editorWindow, pin: { _ in }, report: { _ in })
        let canvas = editorWindow.scroller.documentView as? EditorCanvas
        let frameZeroWindow = AnnotationEditor.makeWindow()
        let frameZeroEditor = AnnotationEditor(project: Project(source: try fixture(width: 3840, height: 2160)),
                                               window: frameZeroWindow, pin: { _ in }, report: { _ in })
        if let content = frameZeroWindow.contentView {
            try bitmap(content.superview ?? content).write(to: folder.appendingPathComponent("EditorFrame0-4K.png"), options: .atomic)
        }
        withExtendedLifetime(frameZeroEditor) {}
        let quick = QuickAccess()
        quick.show(source, present: false, light: appearance == .aqua, copy: {}, save: {}, edit: {}, pin: {}, text: {})
        let colors = [
            ScreenColor(red: 34, green: 98, blue: 236), ScreenColor(red: 227, green: 75, blue: 98),
            ScreenColor(red: 19, green: 167, blue: 125), ScreenColor(red: 110, green: 70, blue: 194),
            ScreenColor(red: 255, green: 171, blue: 66), ScreenColor(red: 25, green: 45, blue: 90),
            ScreenColor(red: 239, green: 243, blue: 251), ScreenColor(red: 26, green: 27, blue: 32)
        ]
        let color = ColorPickerPanel(color: colors[0], recent: colors, copy: { _ in }, pick: {})
        var fixtureSettings = Settings()
        fixtureSettings.saveFolder = URL(fileURLWithPath: "/Pictures/Screenshots")
        let settings = SettingsWindow(settings: fixtureSettings, conflicts: [], update: { _ in [] })
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let historyStore = LocalStore(directory: scratch)
        for index in 0..<8 {
            try historyStore.addToHistory("png", limit: 10, kind: index % 4 == 0 ? "scrolling" : nil) {
                try Images.png(source).write(to: $0)
            }
        }
        let samples = historyStore.load("history.json", fallback: [HistoryItem]()).enumerated().map { offset, item in
            HistoryItem(id: item.id, date: Date.now.addingTimeInterval(-3600 - Double(offset) * 3600), ext: item.ext, kind: item.kind)
        }
        try historyStore.write(samples, as: "history.json")
        let history = HistoryWindow(store: historyStore, open: { _ in })
        var recording = RecordingOptions.standard
        recording.microphone = true
        let choice = RecordingChoice(pixels: CGSize(width: 1280, height: 720), defaults: recording, preferGIF: false)
        let hud = WinShotApp.makeRecordingHUD(timer: NSTextField(labelWithString: "00:24"), togglePause: {},
                                              stop: {}, restart: {}, discard: {})
        let scrollHUD = ScrollingCapture.makeHUD(status: NSTextField(labelWithString: "Scroll to capture more"),
            buttons: [ChromeButton("Start capture", width: 128, height: 26) {},
                      ChromeButton("Cancel", width: 62, height: 26) {},
                      ChromeButton("Done", width: 62, height: 26) {}])
        let demo = scratch.appendingPathComponent("Preview.mp4")
        let gif = MediaEditor(url: demo, gif: true, proofImage: try fixture(width: 1280, height: 720), settingsStore: historyStore, report: { _ in })
        let video = MediaEditor(url: demo, gif: false, proofImage: source, settingsStore: historyStore, report: { _ in })
        let windows = [("Editor", editor.window), ("QuickAccess", quick.panel), ("ColorPicker", color.window),
                       ("Settings", settings.window), ("RecordingHUD", choice.panel), ("RecordingActive", hud), ("History", history.window),
                       ("GifEditor", gif.window), ("VideoTrimmer", video.window), ("ScrollingHUD", scrollHUD)]
        for (name, candidate) in windows {
            guard let window = candidate, let content = window.contentView else {
                throw WinShotError.message("Could not build the \(name) window.")
            }
            let view = content.superview ?? content
            view.layoutSubtreeIfNeeded()
            try bitmap(view).write(to: folder.appendingPathComponent("\(name).png"), options: .atomic)
        }
        if let card = quick.panel?.contentView as? QuickAccessCard, let menu = card.menu {
            card.setHovered(false, useForcedControls: false)
            try bitmap(card).write(to: folder.appendingPathComponent("QuickAccessIdle.png"), options: .atomic)
            card.setHovered(true)
            try bitmap(card).write(to: folder.appendingPathComponent("QuickAccessHover.png"), options: .atomic)
            let menuPreview = menuView(menu)
            let cardImage = NSImage(data: try bitmap(card))
            let previewBounds = CGRect(x: 0, y: 0, width: menuPreview.bounds.width + card.bounds.width + 32,
                                       height: menuPreview.bounds.height + 24)
            let preview = ShippedChrome.surface(ShippedChrome.canvas)
            preview.frame = previewBounds
            let thumbnail = NSImageView(frame: CGRect(x: previewBounds.maxX - card.bounds.width - 12, y: 12,
                                                       width: card.bounds.width, height: card.bounds.height))
            thumbnail.image = cardImage
            menuPreview.frame.origin = QuickAccessCard.menuOrigin(card: thumbnail.frame, menu: menuPreview.frame.size,
                                                                  screen: previewBounds)
            preview.addSubview(menuPreview)
            preview.addSubview(thumbnail)
            try bitmap(preview).write(to: folder.appendingPathComponent("QuickAccessMenu.png"), options: .atomic)
        }
        let portrait = QuickAccess()
        portrait.show(try fixture(width: 360, height: 640), present: false, light: false,
                      copy: {}, save: {}, edit: {}, pin: {}, text: {})
        if let card = portrait.panel?.contentView as? QuickAccessCard {
            card.setHovered(false, useForcedControls: false)
            try bitmap(card).write(to: folder.appendingPathComponent("QuickAccessPortrait.png"), options: .atomic)
        }
        portrait.dismiss()
        if let content = editorWindow.contentView {
            let root = content.superview ?? content
            for (name, tool) in [("Arrow", EditorTool.arrow), ("Text", .text), ("Cloud", .cloud),
                                 ("Redact", .redact), ("Callout", .callout)] {
                canvas?.currentTool = tool
                root.layoutSubtreeIfNeeded()
                try bitmap(root).write(to: folder.appendingPathComponent("Editor\(name).png"), options: .atomic)
            }
            if let canvas {
                canvas.currentTool = .select
                let point = canvas.convert(canvas.displayRect(CGRect(x: 100, y: 180, width: 1, height: 1)).origin, to: nil)
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                                      windowNumber: editorWindow.windowNumber, context: nil,
                                                      eventNumber: 0, clickCount: 1, pressure: 1) {
                        if type == .leftMouseDown { canvas.mouseDown(with: event) }
                        else { canvas.mouseUp(with: event) }
                    }
                }
                root.layoutSubtreeIfNeeded()
                try bitmap(root).write(to: folder.appendingPathComponent("SelectionQuickBar.png"), options: .atomic)
            }
            editor.shortcuts()
            if let content = editor.shortcutWindow?.contentView {
                let sheet = content.superview ?? content
                sheet.layoutSubtreeIfNeeded()
                try bitmap(sheet).write(to: folder.appendingPathComponent("ShortcutSheet.png"), options: .atomic)
            }
            editor.shortcutWindow?.close()
        }
        let pin = PinSurface(size: CGSize(width: 360, height: 190), image: source, rounded: true)
        pin.installToolbar()
        pin.setHovered(true)
        try bitmap(pin).write(to: folder.appendingPathComponent("PinnedScreenshot.png"), options: .atomic)

        let settingsFolder = folder.appendingPathComponent("Settings", isDirectory: true)
        try FileManager.default.createDirectory(at: settingsFolder, withIntermediateDirectories: true)
        if let view = settings.window?.contentView?.superview {
            for index in 0..<settings.pageCount {
                settings.changeTab(index)
                view.layoutSubtreeIfNeeded()
                let name = settings.selectedPage ?? String(index)
                try bitmap(view).write(to: settingsFolder.appendingPathComponent("\(name).png"), options: .atomic)
            }
        }
        history.toggleSelectMode()
        history.selectAllCaptures()
        if let view = history.window?.contentView?.superview {
            view.layoutSubtreeIfNeeded()
            try bitmap(view).write(to: folder.appendingPathComponent("HistorySelection.png"), options: .atomic)
        }
        let composer = BackgroundComposer(project: project, apply: { _ in }, close: {})
        let composerView = composer.view
        if let sidebar = composerView.subviews.first(where: { $0.frame.width == 260 }),
           let scroll = sidebar.subviews.first as? NSScrollView,
           let stack = scroll.documentView?.subviews.first as? NSStackView,
           let row = stack.arrangedSubviews.compactMap({ $0 as? NSStackView }).first(where: {
               $0.arrangedSubviews.contains { ($0 as? ChromeButton)?.title == "Azure" }
           }) {
            (row.arrangedSubviews.first as? ChromeButton)?.performClick(nil)
        }
        composerView.setFrameSize(composer.preferredContentSize)
        composerView.layoutSubtreeIfNeeded()
        try bitmap(composerView).write(to: folder.appendingPathComponent("BackgroundComposer.png"), options: .atomic)
        if let screen = NSScreen.main {
            let display = FrozenDisplay(screen: screen, id: CGMainDisplayID(), image: source)
            let overlay = SelectorView(frame: CGRect(x: 0, y: 0, width: 960, height: 502), display: display,
                                       color: false, measure: false, windows: [], windowOnly: false, allInOne: true) { _ in }
            overlay.showProofSelection()
            try bitmap(overlay).write(to: folder.appendingPathComponent("AllInOne.png"), options: .atomic)
            let idle = SelectorView(frame: overlay.frame, display: display, color: false, measure: false,
                                    windows: [], windowOnly: false, allInOne: true) { _ in }
            try bitmap(idle).write(to: folder.appendingPathComponent("AllInOneIdle.png"), options: .atomic)
            let size = CGRect(x: 0, y: 0, width: 840, height: 502)
            let region = SelectorView(frame: size, display: display, color: false, measure: false, windows: [], windowOnly: false) { _ in }
            region.showProofSelection(dragging: true)
            try bitmap(region).write(to: folder.appendingPathComponent("RegionSelection.png"), options: .atomic)
            var preferences = SelectorPreferences.standard
            preferences.adjustSelection = true
            let adjust = SelectorView(frame: size, display: display, color: false, measure: false, windows: [],
                                      windowOnly: false, preferences: preferences) { _ in }
            adjust.showProofSelection()
            try bitmap(adjust).write(to: folder.appendingPathComponent("AdjustableSelection.png"), options: .atomic)
            let hover = SelectorView(frame: size, display: display, color: false, measure: false, windows: [], windowOnly: true) { _ in }
            let screenTop = (NSScreen.screens.first?.frame.maxY ?? 0) - screen.frame.maxY
            hover.showProofWindow(CaptureWindow(id: 1, frame: CGRect(x: screen.frame.minX + 240, y: screenTop + 90,
                                                                     width: 360, height: 280), appName: "Preview"))
            try bitmap(hover).write(to: folder.appendingPathComponent("WindowHover.png"), options: .atomic)
            let picks = RegionPicks()
            let combined = SelectorView(frame: size, display: display, color: false, measure: false, windows: [],
                                        windowOnly: false, picks: picks) { _ in }
            picks.toggle(RegionPick(region: CaptureRegion(displayID: display.id, pixels: CGRect(x: 90, y: 86, width: 85, height: 68)),
                                    image: source))
            combined.showProofWindow(CaptureWindow(id: 2, frame: CGRect(x: screen.frame.minX + 335, y: screenTop + 125,
                                                                        width: 280, height: 190)))
            combined.updateCombinedBar(count: picks.items.count)
            try bitmap(combined).write(to: folder.appendingPathComponent("CombinedRegions.png"), options: .atomic)
            let picker = SelectorView(frame: CGRect(x: 0, y: 0, width: 420, height: 221), display: display,
                                       color: true, measure: false, windows: [], windowOnly: false) { _ in }
            let host = NSWindow(contentRect: picker.frame, styleMask: .borderless, backing: .buffered, defer: true)
            host.isReleasedWhenClosed = false
            defer { host.close() }
            host.contentView = picker
            if let motion = NSEvent.mouseEvent(with: .mouseMoved, location: picker.convert(CGPoint(x: 120, y: 61), to: nil),
                                               modifierFlags: [], timestamp: 0, windowNumber: host.windowNumber,
                                               context: nil, eventNumber: 0, clickCount: 0, pressure: 0),
               let tab = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                         windowNumber: host.windowNumber, context: nil, characters: "\t",
                                         charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48) {
                picker.mouseMoved(with: motion)
                for mode in ["Loupe", "Crosshair", "Swatch"] {
                    try bitmap(picker).write(to: folder.appendingPathComponent("ScreenColor\(mode).png"), options: .atomic)
                    picker.keyDown(with: tab)
                }
            }
        }
        withExtendedLifetime([editor, quick, color, settings, history, gif, video, choice] as [AnyObject]) {}
    }

    /// Capture, Measure, recording, scrolling and media surfaces over synthetic pages.
    private static func writeFeatures(to folder: URL) throws {
        func save(_ data: Data, _ name: String) throws {
            try data.write(to: folder.appendingPathComponent("\(name).png"), options: .atomic)
        }
        func host(_ view: NSView) -> NSWindow {
            let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = view
            return window
        }
        func mouse(_ type: NSEvent.EventType, _ point: CGPoint, in view: NSView) throws -> NSEvent {
            guard let event = NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [],
                                                 timestamp: 0, windowNumber: view.window?.windowNumber ?? 0,
                                                 context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else {
                throw WinShotError.message("Could not build a pointer event.")
            }
            return event
        }
        guard let screen = NSScreen.main else { return }
        let id = CGMainDisplayID()

        // Measure: a live reading inside a card, plus guides with their gaps.
        let page = try fixture(width: 1240, height: 652)
        let measurement = MeasurementOverlay(tolerance: 6, magnifier: false) { _ in }
        for (vertical, at) in [(true, 588), (true, 644), (false, 234), (false, 456)] {
            _ = measurement.session.addGuide(.init(display: id, vertical: vertical, at: at))
        }
        let ruler = MeasurementView(frame: CGRect(x: 0, y: 0, width: 620, height: 326),
                                    display: FrozenDisplay(screen: screen, id: id, image: page), overlay: measurement)
        let rulerHost = host(ruler)
        ruler.mouseMoved(with: try mouse(.mouseMoved, CGPoint(x: 214, y: 212), in: ruler))
        try save(bitmap(ruler), "Measure")
        rulerHost.close()

        // Recording setup: the region with its handles and the setup bar under it.
        let stage = CGRect(x: 0, y: 0, width: 960, height: 620)
        let desk = try Images.appKit(fixture(width: 1920, height: 1240))
        let region = CGRect(x: 230, y: 250, width: 500, height: 280)
        let backdrop = NSImageView(frame: stage)
        backdrop.image = desk
        backdrop.imageScaling = .scaleAxesIndependently
        let setup = RecordingChoice(pixels: CGSize(width: 1000, height: 560), defaults: .standard, preferGIF: false)
        var setupLayers: [(Data, CGRect)] = [(try bitmap(backdrop), stage),
            (try bitmap(RecordingRegionView(screen: stage, region: region)), stage)]
        if let bar = setup.panel.contentView {
            let size = bar.bounds.size
            setupLayers.append((try bitmap(bar), CGRect(origin: RecordingPlacement.origin(near: region, size: size, in: stage),
                                                        size: size)))
        }
        setup.close()
        try save(compose(stage.size, setupLayers), "RecordingSetup")

        // Scrolling: the real controls and growing preview around a dimmed region.
        let tall = try longPage(width: 620, height: 1400)
        let view = CGRect(x: 0, y: 0, width: 620, height: 326)
        let area = screen.visibleFrame
        let target = CGRect(x: area.midX - 310, y: area.midY - 130, width: 620, height: 326)
        let scrolling = ScrollingCapture(source: ScrollSource(image: { tall }, isVisible: { true },
                                                              pointerInside: { true }, canAutoScroll: { false },
                                                              post: { _, _ in }),
                                         rect: view, region: target, direction: .down)
        let windows = scrolling.makeChrome()
        func strip(_ offset: Int) throws -> CGImage {
            guard let image = tall.cropping(to: CGRect(x: 0, y: offset, width: 620, height: 326)) else {
                throw WinShotError.message("Could not crop the scrolling fixture.")
            }
            return image
        }
        scrolling.preview.begin(try strip(0), horizontal: false)
        for offset in stride(from: 179, through: 1074, by: 179) { scrolling.preview.add(try strip(offset), displacement: 179) }
        scrolling.start()
        if let controls = scrolling.panel, let side = scrolling.previewPanel, let bar = controls.contentView,
           let card = side.contentView {
            let union = target.union(controls.frame).union(side.frame).insetBy(dx: -40, dy: -40)
            func local(_ rect: CGRect) -> CGRect { rect.offsetBy(dx: -union.minX, dy: -union.minY) }
            let under = NSImageView(frame: CGRect(origin: .zero, size: union.size))
            under.image = desk
            under.imageScaling = .scaleAxesIndependently
            let shot = NSImageView(frame: view)
            shot.image = Images.appKit(try strip(1074))
            let shade = DimProof(frame: under.frame, gap: local(target))
            try save(compose(union.size, [(try bitmap(under), under.frame), (try bitmap(shade), under.frame),
                                          (try bitmap(shot), local(target)), (try bitmap(bar), local(controls.frame)),
                                          (try bitmap(card), local(side.frame))]), "ScrollingCapture")
        }
        scrolling.cancel()
        windows.forEach { $0.orderOut(nil) }
        scrolling.previewPanel?.orderOut(nil)

        // Video trimmer part way through an export.
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let video = MediaEditor(url: scratch.appendingPathComponent("Preview.mp4"), gif: false,
                                proofImage: try fixture(width: 1280, height: 720),
                                settingsStore: LocalStore(directory: scratch), report: { _ in })
        video.progress.isHidden = false
        video.progress.doubleValue = 0.62
        if let content = video.window?.contentView {
            let root = content.superview ?? content
            root.layoutSubtreeIfNeeded()
            try save(bitmap(root), "VideoTrimmerExporting")
        }

        // Editor: the eight selection handles, then a pending crop with its bar.
        let window = AnnotationEditor.makeWindow()
        let editor = AnnotationEditor(project: Project(source: try fixture(), marks: [
            Mark(fields: ["type": "rectangle", "rect": [150, 90, 280, 150], "color": "#E34B62", "thickness": 4])
        ]), window: window, pin: { _ in }, report: { _ in })
        if let content = window.contentView, let canvas = window.scroller.documentView as? EditorCanvas {
            let root = content.superview ?? content
            root.layoutSubtreeIfNeeded()
            func drag(_ from: CGPoint, _ to: CGPoint) throws {
                let a = canvas.displayRect(CGRect(origin: from, size: .zero)).origin
                let b = canvas.displayRect(CGRect(origin: to, size: .zero)).origin
                canvas.mouseDown(with: try mouse(.leftMouseDown, a, in: canvas))
                if from != to { canvas.mouseDragged(with: try mouse(.leftMouseDragged, b, in: canvas)) }
                canvas.mouseUp(with: try mouse(.leftMouseUp, b, in: canvas))
            }
            canvas.currentTool = .select
            try drag(CGPoint(x: 150, y: 165), CGPoint(x: 150, y: 165))
            root.layoutSubtreeIfNeeded()
            try save(bitmap(root), "EditorHandles")
            canvas.currentTool = .crop
            try drag(CGPoint(x: 90, y: 60), CGPoint(x: 520, y: 270))
            root.layoutSubtreeIfNeeded()
            try save(bitmap(root), "EditorCrop")
        }
        withExtendedLifetime(editor) {}

        // Countdown ring and the padded window shot with its shadow.
        let countdown = CountdownRing(seconds: 3)
        if let ring = countdown.panel.contentView {
            (ring as? CountdownRingView)?.fraction = 0.4
            try save(bitmap(ring), "CountdownRing")
        }
        let wallpaper = scratch.appendingPathComponent("wallpaper.png")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        if let cg = Images.context(1200, 800),
           let gradient = CGGradient(colorsSpace: nil, colors: [
               CGColor(srgbRed: 0.16, green: 0.36, blue: 0.86, alpha: 1),
               CGColor(srgbRed: 0.93, green: 0.55, blue: 0.62, alpha: 1)] as CFArray, locations: [0, 1]) {
            cg.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 1200, y: 800), options: [])
            if let image = cg.makeImage() {
                try Images.png(image).write(to: wallpaper)
                try save(Images.png(WindowCaptureAppearance(wallpaper: true, padding: 48)
                    .render(fixture(), scale: 2, wallpaperURL: wallpaper)), "WindowBackdrop")
            }
        }
    }

    /// A page of numbered rows, so stitched progress is easy to read.
    private static func longPage(width: Int, height: Int) throws -> CGImage {
        guard let cg = Images.context(width, height) else { throw WinShotError.message("Could not create the fixture.") }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        cg.translateBy(x: 0, y: CGFloat(height))
        cg.scaleBy(x: 1, y: -1)
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: true)
        NSColor(srgbRed: 0.95, green: 0.96, blue: 0.98, alpha: 1).setFill()
        CGRect(x: 0, y: 0, width: width, height: height).fill()
        let ink = NSColor(srgbRed: 0.11, green: 0.17, blue: 0.30, alpha: 1)
        for row in 0..<(height / 70) {
            let top = CGFloat(row * 70 + 10)
            NSColor.white.setFill()
            NSBezierPath(roundedRect: CGRect(x: 24, y: top, width: CGFloat(width - 48), height: 58),
                         xRadius: 10, yRadius: 10).fill()
            ("Synthetic row \(row + 1)" as NSString).draw(at: CGPoint(x: 44, y: top + 17), withAttributes: [
                .font: NSFont.systemFont(ofSize: 18, weight: .semibold), .foregroundColor: ink
            ])
        }
        guard let image = cg.makeImage() else { throw WinShotError.message("Could not render the fixture.") }
        return image
    }

    private final class DimProof: NSView {
        private let gap: CGRect
        init(frame: CGRect, gap: CGRect) {
            self.gap = gap
            super.init(frame: frame)
        }
        required init?(coder: NSCoder) { nil }
        override func draw(_ dirtyRect: NSRect) {
            let mask = NSBezierPath(rect: bounds)
            mask.appendRect(gap)
            mask.windingRule = .evenOdd
            NSColor.black.withAlphaComponent(110 / 255).setFill()
            mask.fill()
            ShippedChrome.accent.setStroke()
            let outline = NSBezierPath(rect: gap.insetBy(dx: -1, dy: -1))
            outline.lineWidth = 2
            outline.stroke()
        }
    }

    /// Stacks rendered surfaces, bottom first, at 2x.
    private static func compose(_ size: CGSize, _ layers: [(Data, CGRect)]) throws -> Data {
        guard let context = Images.context(Int(size.width * 2), Int(size.height * 2)) else {
            throw WinShotError.message("Could not allocate the proof image.")
        }
        context.scaleBy(x: 2, y: 2)
        for (data, frame) in layers {
            guard let image = NSBitmapImageRep(data: data)?.cgImage else { continue }
            context.draw(image, in: frame)
        }
        guard let image = context.makeImage() else { throw WinShotError.message("Could not render the proof image.") }
        return try Images.png(image)
    }

    private static func menuView(_ menu: NSMenu) -> NSView {
        let width: CGFloat = 248
        let height = menu.items.reduce(CGFloat(12)) { $0 + ($1.isSeparatorItem ? 9 : 21) }
        let panel = ShippedChrome.surface(ShippedChrome.chrome, radius: 8, border: ShippedChrome.line)
        panel.frame.size = CGSize(width: width, height: height)
        var row = height - 6
        for item in menu.items {
            if item.isSeparatorItem {
                row -= 9
                let rule = ShippedChrome.surface(ShippedChrome.line)
                rule.frame = CGRect(x: 8, y: row + 4, width: width - 16, height: 1)
                panel.addSubview(rule)
                continue
            }
            row -= 21
            let title = ShippedChrome.label(item.title, size: 13)
            title.frame = CGRect(x: 34, y: row + 2, width: 182, height: 17)
            panel.addSubview(title)
            if let image = item.image {
                let icon = NSImageView(image: image)
                icon.contentTintColor = ShippedChrome.ink
                icon.frame = CGRect(x: 10, y: row + 3, width: 16, height: 16)
                panel.addSubview(icon)
            }
            if !item.keyEquivalent.isEmpty {
                let chord = (item.keyEquivalentModifierMask.contains(.command) ? "⌘" : "") + item.keyEquivalent.uppercased()
                let label = ShippedChrome.label(chord, size: 12, color: ShippedChrome.muted)
                label.alignment = .right
                label.frame = CGRect(x: width - 50, y: row + 2, width: 38, height: 17)
                panel.addSubview(label)
            }
        }
        return panel
    }

    static func bitmap(_ view: NSView, scale: CGFloat = 2) throws -> Data {
        let size = view.bounds.size
        guard size.width > 0, size.height > 0,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int((size.width * scale).rounded()),
                                         pixelsHigh: Int((size.height * scale).rounded()), bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else {
            throw WinShotError.message("Could not allocate the proof image.")
        }
        rep.size = size
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else {
            throw WinShotError.message("Could not encode the proof image.")
        }
        return data
    }

    private static func fixture(width: Int = 620, height: Int = 326) throws -> CGImage {
        guard let cg = Images.context(width, height) else { throw WinShotError.message("Could not create the fixture.") }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        cg.translateBy(x: 0, y: CGFloat(height))
        cg.scaleBy(x: CGFloat(width) / 620, y: -CGFloat(height) / 326)
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: true)
        NSColor(srgbRed: 0.95, green: 0.96, blue: 0.98, alpha: 1).setFill()
        CGRect(x: 0, y: 0, width: 620, height: 326).fill()
        NSColor(srgbRed: 0.10, green: 0.16, blue: 0.28, alpha: 1).setFill()
        CGRect(x: 0, y: 0, width: 620, height: 42).fill()
        for x in [18, 33, 48] {
            NSColor.white.withAlphaComponent(0.45).setFill()
            NSBezierPath(ovalIn: CGRect(x: x, y: 17, width: 7, height: 7)).fill()
        }
        func text(_ string: String, x: Int, y: Int, size: CGFloat, color: NSColor, bold: Bool = false) {
            (string as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: [
                .font: NSFont.systemFont(ofSize: size, weight: bold ? .semibold : .regular), .foregroundColor: color
            ])
        }
        let ink = NSColor(srgbRed: 0.11, green: 0.17, blue: 0.30, alpha: 1)
        text("Release review", x: 34, y: 65, size: 27, color: ink, bold: true)
        NSColor.white.setFill()
        for x in [34, 322] {
            NSBezierPath(roundedRect: CGRect(x: x, y: 117, width: 260, height: 111), xRadius: 12, yRadius: 12).fill()
        }
        text("Capture quality", x: 49, y: 132, size: 17, color: ink, bold: true)
        text("Internal fixture only", x: 50, y: 174, size: 15, color: ink)
        text("Export options", x: 339, y: 132, size: 17, color: ink, bold: true)
        text("PNG  ·  WebP  ·  WinShot Project", x: 339, y: 163, size: 13, color: ink)
        text("Synthetic example • no screen capture", x: 34, y: 281, size: 13, color: ink)
        guard let image = cg.makeImage() else { throw WinShotError.message("Could not render the fixture.") }
        return image
    }
}
