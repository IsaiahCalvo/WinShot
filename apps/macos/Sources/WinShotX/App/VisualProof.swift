import AppKit

@MainActor
enum VisualProof {
    static func write(to folder: URL) throws {
        let previous = NSApp.appearance
        defer { NSApp.appearance = previous }
        try write(to: folder, appearance: .darkAqua)
        try write(to: folder.appendingPathComponent("Light", isDirectory: true), appearance: .aqua)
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
        ], backdrop: ["start": "#152D73", "end": "#508EEE", "radius": 15, "padding": 28, "shadow": true])

        let editorWindow = AnnotationEditor.makeWindow()
        let editor = AnnotationEditor(project: project, window: editorWindow, pin: { _ in }, report: { _ in })
        (editorWindow.firstResponder as? EditorCanvas)?.currentTool = .arrow
        let quick = QuickAccess()
        quick.show(source, present: false, copy: {}, save: {}, edit: {}, pin: {}, text: {})
        let colors = [
            ScreenColor(red: 34, green: 98, blue: 236), ScreenColor(red: 227, green: 75, blue: 98),
            ScreenColor(red: 19, green: 167, blue: 125), ScreenColor(red: 110, green: 70, blue: 194),
            ScreenColor(red: 255, green: 171, blue: 66), ScreenColor(red: 25, green: 45, blue: 90),
            ScreenColor(red: 239, green: 243, blue: 251), ScreenColor(red: 26, green: 27, blue: 32)
        ]
        let color = ColorPickerPanel(color: colors[0], loupe: source.cropping(to: CGRect(x: 20, y: 65, width: 16, height: 16)),
                                     recent: colors, copy: { _ in }, pick: {})
        var fixtureSettings = Settings()
        fixtureSettings.saveFolder = URL(fileURLWithPath: "/Pictures/Screenshots")
        let settings = SettingsWindow(settings: fixtureSettings, conflicts: [], update: { _ in [] })
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let historyStore = LocalStore(directory: scratch)
        for _ in 0..<3 {
            try historyStore.addToHistory("png", limit: 10) { try Images.png(source).write(to: $0) }
        }
        let samples = historyStore.load("history.json", fallback: [HistoryItem]()).enumerated().map { offset, item in
            HistoryItem(id: item.id, date: Date(timeIntervalSince1970: 1_800_000_000 - Double(offset) * 600), ext: item.ext)
        }
        try historyStore.write(samples, as: "history.json")
        let history = HistoryWindow(store: historyStore, open: { _ in })
        let hud = WinShotApp.makeRecordingHUD(timer: NSTextField(labelWithString: "00:24"), togglePause: {},
                                              stop: {}, restart: {}, discard: {})
        let demo = scratch.appendingPathComponent("Preview.mp4")
        let gif = MediaEditor(url: demo, gif: true, proofImage: source, report: { _ in })
        let video = MediaEditor(url: demo, gif: false, proofImage: source, report: { _ in })
        let windows = [("Editor", editor.window), ("QuickAccess", quick.panel), ("ColorPicker", color.window),
                       ("Settings", settings.window), ("RecordingHUD", hud), ("History", history.window),
                       ("GifEditor", gif.window), ("VideoTrimmer", video.window)]
        for (name, candidate) in windows {
            guard let window = candidate, let content = window.contentView else {
                throw WinShotError.message("Could not build the \(name) window.")
            }
            let view = content.superview ?? content
            view.layoutSubtreeIfNeeded()
            if name == "Editor" {
                // The editor adds its controls after the first canvas draw.
                _ = try bitmap(view)
                editor.installToolbar()
                view.layoutSubtreeIfNeeded()
            }
            try bitmap(view).write(to: folder.appendingPathComponent("\(name).png"), options: .atomic)
        }
        withExtendedLifetime([editor, quick, color, settings, history, gif, video] as [AnyObject]) {}
    }

    private static func bitmap(_ view: NSView) throws -> Data {
        guard !view.bounds.isEmpty, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            throw WinShotError.message("Could not allocate the proof image.")
        }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else {
            throw WinShotError.message("Could not encode the proof image.")
        }
        return data
    }

    private static func fixture() throws -> CGImage {
        guard let cg = Images.context(620, 326) else { throw WinShotError.message("Could not create the fixture.") }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        cg.translateBy(x: 0, y: 326)
        cg.scaleBy(x: 1, y: -1)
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
