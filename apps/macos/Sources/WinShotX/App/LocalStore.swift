import WinShotCoreBridge
import AppKit
import WinShotStartup
import ImageIO
import UniformTypeIdentifiers

struct Settings: Codable {
    var shortcuts = Shortcut.defaults
    var after: Set<AfterCapture> = [.copy, .thumbnail]
    var timer = 3
    var keepHistory = true
    var historyLimit = 200
    var saveFolder = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0]
    var recentColors: [ScreenColor] = []
    var previousRegion: CaptureRegion?
    var quickAccess: QuickAccessPreferences?
    var filenameTemplate: String? = CaptureFilename.defaultTemplate
    var filenameCounter: Int32?
    var downscaleHiDPI: Bool?
    var askForFilename: Bool?
    var screenshotBackground: ScreenshotBackground?
    var screenshotBackgroundColor: String?
    var screenshotBackgroundShadow: Bool?
    var screenshotCursor: Bool?
    var windowWallpaper: Bool? = true
    var windowPadding: Int?
    var windowCaptureAppearance: WindowCaptureAppearance {
        WindowCaptureAppearance(wallpaper: windowWallpaper ?? true, padding: windowPadding ?? 48)
    }
    var rememberRecordingSelection: Bool?
    var previousRecordingRegion: CaptureRegion?
    var recording: RecordingOptions?
    var recordingAfter: Set<AfterCapture>?
    var checkForUpdates: Bool?
    var playSounds: Bool? = false
    var shutterSound: ShutterSound? = .default
    var showMenuBar: Bool?
    var hideDesktopIcons: Bool?
    var editorAlwaysOnTop: Bool?
    var inverseArrow: Bool?
    var pinRoundedCorners: Bool? = true
    var pinShadow: Bool? = true
    var pinBorder: Bool? = false
    var ocrJoinLines: Bool? = false
    var ocrDetectLinks: Bool? = true
    var showCopiedText: Bool?
    var ocrAutoCopy: Bool?
    var ocrDetectQR: Bool?
    var ocrDismissSeconds: Int?
    var ocrCardDelay: TimeInterval? {
        switch ocrDismissSeconds {
        case 0: nil
        case 3: 3
        case 8: 8
        default: 5
        }
    }
    var showsOCRCard: Bool {
        // Honor either way older versions let users suppress the preview.
        showCopiedText != false && (notifyOCR == nil || notifyOCR == .inApp)
    }
    var historyRetentionDays: Int?
    var imageExportFormat: ImageExportFormat?
    var selector: SelectorPreferences?
    var ocrLanguage: String?
    var smoothPencil: Bool? = true
    var expandForAddedCapture: Bool?
    var gifFPS: Int32?
    var gifWidth: Int?
    var gifPaletteSize: Int?
    var optimizeGIFs: Bool?
    var recordingCountdown: Int?
    var showRecordingControls: Bool?
    var showRecordingTimer: Bool?
    var measureTolerance: Int?
    var trimWindowShadow: Bool? = true
    var notifyOCR: CaptureNotificationStyle?
    var notifyCopy: CaptureNotificationStyle?
    var notifySave: CaptureNotificationStyle?
    var editorSnapping: Bool?
    var editorDockLeft: Bool?
    var editorZoomMode: EditorCanvas.ZoomMode?
    var launchAtStartup: Bool?
    var morphIcons: Bool? = true
    var windowsSnapshotRemainder: Data?

    // Keep the persisted names in one table instead of generating an enum
    // string switch for every field in the release binary.
    fileprivate enum CodingKeys: Int, CodingKey {
        case shortcuts, after, timer, keepHistory, historyLimit, saveFolder
        case recentColors, previousRegion, quickAccess, filenameTemplate, filenameCounter, downscaleHiDPI
        case askForFilename, screenshotBackground, screenshotBackgroundColor, screenshotBackgroundShadow, screenshotCursor, windowWallpaper
        case windowPadding, rememberRecordingSelection, previousRecordingRegion, recording, recordingAfter, checkForUpdates
        case playSounds, shutterSound, showMenuBar, hideDesktopIcons, editorAlwaysOnTop, inverseArrow
        case pinRoundedCorners, pinShadow, pinBorder, ocrJoinLines, ocrDetectLinks, showCopiedText
        case historyRetentionDays, imageExportFormat, selector, ocrLanguage, smoothPencil, expandForAddedCapture
        case gifFPS, gifWidth, gifPaletteSize, optimizeGIFs, recordingCountdown, showRecordingControls
        case showRecordingTimer, measureTolerance, trimWindowShadow, notifyOCR, notifyCopy, notifySave

        case editorSnapping, editorDockLeft, editorZoomMode, launchAtStartup, morphIcons, windowsSnapshotRemainder

        case ocrAutoCopy, ocrDetectQR, ocrDismissSeconds

        static let names = [
            "shortcuts", "after", "timer", "keepHistory", "historyLimit", "saveFolder",
            "recentColors", "previousRegion", "quickAccess", "filenameTemplate", "filenameCounter", "downscaleHiDPI",
            "askForFilename", "screenshotBackground", "screenshotBackgroundColor", "screenshotBackgroundShadow", "screenshotCursor", "windowWallpaper",
            "windowPadding", "rememberRecordingSelection", "previousRecordingRegion", "recording", "recordingAfter", "checkForUpdates",
            "playSounds", "shutterSound", "showMenuBar", "hideDesktopIcons", "editorAlwaysOnTop", "inverseArrow",
            "pinRoundedCorners", "pinShadow", "pinBorder", "ocrJoinLines", "ocrDetectLinks", "showCopiedText",
            "historyRetentionDays", "imageExportFormat", "selector", "ocrLanguage", "smoothPencil", "expandForAddedCapture",
            "gifFPS", "gifWidth", "gifPaletteSize", "optimizeGIFs", "recordingCountdown", "showRecordingControls",
            "showRecordingTimer", "measureTolerance", "trimWindowShadow", "notifyOCR", "notifyCopy", "notifySave",
            "editorSnapping", "editorDockLeft", "editorZoomMode", "launchAtStartup", "morphIcons", "windowsSnapshotRemainder",
            "ocrAutoCopy", "ocrDetectQR", "ocrDismissSeconds",
        ]

        var stringValue: String { Self.names[rawValue] }
        var intValue: Int? { nil }
        init?(intValue: Int) { return nil }
        init?(stringValue: String) {
            guard let index = Self.names.firstIndex(of: stringValue) else { return nil }
            self.init(rawValue: index)
        }
    }

    static let defaultRecordingActions: Set<AfterCapture> = [.thumbnail]

    func filenameStem(date: Date, id: UUID, kind: String, foreground: CaptureForeground = .desktop,
                      timeZone: TimeZone = .current, counter: inout Int32) -> String {
        let template = filenameTemplate ?? CaptureFilename.defaultTemplate
        if template.contains("{id}") || template.contains("{kind}") {
            // Preserve the timestamp and uniqueness of templates that use the original Mac tokens.
            let stamp = date.formatted(.iso8601).replacingOccurrences(of: ":", with: "-")
            let shortID = String(id.uuidString.prefix(8))
            let value = CaptureFilename.expand(template, date: stamp, time: String(stamp.dropFirst(11).prefix(8)),
                                               app: foreground.app, title: foreground.title,
                                               kind: kind, id: shortID, counter: &counter)
            let stem = String(value.prefix(55)).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
            return stem.contains(shortID) ? stem : "\(stem)-\(shortID)"
        }
        let local = date.formatted(Date.ISO8601FormatStyle(timeZone: timeZone).year().month().day()
            .time(includingFractionalSeconds: false))
        let parts = local.split(separator: "T", maxSplits: 1)
        return CaptureFilename.expand(template, date: String(parts[0]),
                                      time: parts.last.map { String($0.prefix(8)).replacingOccurrences(of: ":", with: ".") } ?? "",
                                      app: foreground.app, title: foreground.title, kind: kind,
                                      id: String(id.uuidString.prefix(8)), counter: &counter)
    }

    /// Automatic shows as PNG until an image is there to judge.
    func captureFilename(date: Date = .now, id: UUID = UUID(), kind: String = "screenshot",
                         for image: CGImage? = nil) -> String {
        var counter = filenameCounter ?? 1
        let stem = filenameStem(date: date, id: id, kind: kind, counter: &counter)
        return stem + "." + exportFormat(for: image).rawValue
    }

    func exportFormat(for image: CGImage?) -> ImageExportFormat {
        let format = imageExportFormat ?? .png
        guard format == .automatic else { return format }
        return image.map(ImageFormatChooser.choose) ?? .png
    }

}

enum CaptureNotificationStyle: String, CaseIterable, Codable {
    case inApp = "In-app", system = "System", off = "Off"
}

struct CaptureForeground {
    let app: String
    let title: String

    static let desktop = CaptureForeground(app: "", title: "")

    @MainActor static func current(includeTitle: Bool) -> Self {
        guard let app = NSWorkspace.shared.frontmostApplication else { return .desktop }
        guard includeTitle else { return Self(app: app.localizedName ?? "", title: "") }
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]]
        let title = windows?.first {
            $0[kCGWindowOwnerPID as String] as? pid_t == app.processIdentifier
                && $0[kCGWindowLayer as String] as? Int == 0
                && ($0[kCGWindowName as String] as? String)?.isEmpty == false
        }?[kCGWindowName as String] as? String
        return Self(app: app.localizedName ?? "", title: title ?? "")
    }
}

enum ScreenshotBackground: String, Codable, CaseIterable {
    case none = "None", solid = "Solid", gradient = "Gradient"

    func render(_ image: CGImage, color: String, shadow: Bool) throws -> CGImage {
        guard self != .none else { return image }
        let end = self == .solid ? color : "#6DD5ED"
        let project = Project(source: image, backdrop: [
            "start": color, "end": end, "padding": 48, "shadow": shadow
        ])
        return try Renderer.flattened(project)
    }
}

enum CrosshairMode: String, Codable, CaseIterable {
    case always = "Always", command = "command", modifier = "With Control", never = "Never"

    func shows(with flags: NSEvent.ModifierFlags) -> Bool {
        switch self {
        case .always: return true
        case .command: return flags.contains(.command)
        case .modifier: return flags.contains(.control)
        case .never: return false
        }
    }
}

struct SelectorPreferences: Codable {
    var crosshair: CrosshairMode?
    var showCrosshair: Bool?
    var showMagnifier: Bool?
    var adjustSelection: Bool?
    var rememberAllInOne: Bool?
    var freezeScreen: Bool?

    var hintSessions: Int?

    static let standard = Self(crosshair: .always, showCrosshair: true, showMagnifier: true,
                               adjustSelection: false, rememberAllInOne: true, freezeScreen: true, hintSessions: 0)
}

enum ImageExportFormat: String, Codable, CaseIterable {
    case png, jpg, webp, automatic

    static let jpegQuality = 0.9

    var title: String {
        switch self {
        case .png: "PNG"
        case .jpg: "JPG"
        case .webp: "WebP"
        case .automatic: "Automatic"
        }
    }

    func encode(_ image: CGImage) throws -> Data {
        switch self {
        case .png: return try FastPNGEncoder.capturePNG(image)
        case .jpg: return try Images.jpeg(image)
        case .webp: return try RustCore.encodeWebP(image)
        case .automatic: return try ImageFormatChooser.choose(image).encode(image)
        }
    }
}

enum ShutterSound: String, Codable, CaseIterable {
    case `default` = "Default", classic = "Classic", subtle = "Subtle", silent = "Silent"

    static let sounds: [Self: NSSound] = Dictionary(uniqueKeysWithValues: allCases.compactMap { sound in
        guard let url = sound.resourceURL, let player = NSSound(contentsOf: url, byReference: false) else { return nil }
        return (sound, player)
    })

    var resourceURL: URL? {
        guard self != .silent else { return nil }
        let name = "shutter-" + rawValue.lowercased()
        if let bundled = Bundle.main.url(forResource: name, withExtension: "wav") { return bundled }
        return Bundle.module.url(forResource: name, withExtension: "wav")
    }

    func play() {
        Self.sounds[self]?.play()
    }
}

enum ScreenCorner: String, Codable, CaseIterable {
    case topLeft, topRight, bottomLeft, bottomRight

    var isLeft: Bool { self == .topLeft || self == .bottomLeft }
    var isTop: Bool { self == .topLeft || self == .topRight }
    var title: String { "\(isTop ? "Top" : "Bottom") \(isLeft ? "left" : "right")" }

    func origin(in bounds: CGRect, size: CGSize, inset: CGFloat, verticalInset: CGFloat? = nil) -> CGPoint {
        let y = verticalInset ?? inset
        return CGPoint(x: isLeft ? bounds.minX + inset : bounds.maxX - size.width - inset,
                       y: isTop ? bounds.maxY - size.height - y : bounds.minY + y)
    }
}

enum QuickAccessTimeoutAction: String, Codable, CaseIterable {
    case close = "Close", copy = "Copy and close", save = "Save and close"
}

enum QuickAccessAnchor: String, Codable, CaseIterable {
    case left, right, top, bottom, topLeft, topRight, bottomLeft, bottomRight

    var isLeft: Bool { self == .left || self == .topLeft || self == .bottomLeft }
    var isTop: Bool { self == .top || self == .topLeft || self == .topRight }
    var isHorizontalEdge: Bool { self == .left || self == .right }

    init(corner: ScreenCorner) {
        switch corner {
        case .topLeft: self = .topLeft
        case .topRight: self = .topRight
        case .bottomLeft: self = .bottomLeft
        case .bottomRight: self = .bottomRight
        }
    }

    func origin(in bounds: CGRect, size: CGSize, inset: CGFloat, verticalInset: CGFloat? = nil) -> CGPoint {
        let offset = verticalInset ?? inset
        switch self {
        case .left:
            return CGPoint(x: bounds.minX + inset,
                           y: bounds.midY - size.height / 2 - (offset - inset))
        case .right:
            return CGPoint(x: bounds.maxX - size.width - inset,
                           y: bounds.midY - size.height / 2 - (offset - inset))
        case .top:
            return CGPoint(x: bounds.midX - size.width / 2,
                           y: bounds.maxY - size.height - offset)
        case .bottom:
            return CGPoint(x: bounds.midX - size.width / 2,
                           y: bounds.minY + offset)
        case .topLeft:
            return CGPoint(x: bounds.minX + inset, y: bounds.maxY - size.height - offset)
        case .topRight:
            return CGPoint(x: bounds.maxX - size.width - inset, y: bounds.maxY - size.height - offset)
        case .bottomLeft:
            return CGPoint(x: bounds.minX + inset, y: bounds.minY + offset)
        case .bottomRight:
            return CGPoint(x: bounds.maxX - size.width - inset, y: bounds.minY + offset)
        }
    }

    /// Entrance starting origin inside the working area: horizontal slide for left/right edge
    /// anchors, vertical slide for top/bottom and corner anchors.
    func enterOrigin(target: CGPoint, size: CGSize, in bounds: CGRect, travel: CGFloat = 12) -> CGPoint {
        switch self {
        case .left:
            return CGPoint(x: max(bounds.minX, target.x - travel), y: target.y)
        case .right:
            return CGPoint(x: min(bounds.maxX - size.width, target.x + travel), y: target.y)
        case .top:
            return CGPoint(x: target.x, y: min(bounds.maxY - size.height, target.y + travel))
        case .bottom, .topLeft, .topRight, .bottomLeft, .bottomRight:
            return CGPoint(x: target.x, y: max(bounds.minY, target.y - travel))
        }
    }
}

struct QuickAccessPreferences: Codable, Equatable {
    var onLeft = false
    var timeout = 0
    var sizePercent: Int?
    var corner: ScreenCorner?
    var anchor: QuickAccessAnchor?
    var followPointerDisplay: Bool?
    var timeoutAction: QuickAccessTimeoutAction?
    var closeAfterDrag: Bool?
    var promptOnSave: Bool?

    var placement: ScreenCorner { corner ?? (onLeft ? .bottomLeft : .bottomRight) }
    var resolvedAnchor: QuickAccessAnchor { anchor ?? QuickAccessAnchor(corner: placement) }

    static let standard = Self(sizePercent: 50, corner: .bottomRight, followPointerDisplay: true,
                               timeoutAction: .save, closeAfterDrag: true)
}

struct HistoryItem: Codable, Identifiable {
    let id: UUID
    let date: Date
    let ext: String
    var kind: String?
    var filename: String? = nil
    var sourceApp: String? = nil
}

struct LocalStore {
    // Capture commits may race a rename, prune or delete from an open History window.
    private static let historyLock = NSRecursiveLock()

    private func notifyHistory() {
        let path = historyPath
        if Thread.isMainThread {
            NotificationCenter.default.post(name: Self.historyChanged, object: path)
        } else {
            DispatchQueue.main.async { NotificationCenter.default.post(name: Self.historyChanged, object: path) }
        }
    }

    let directory: URL

    init(directory: URL = StartupContext.settingsDirectory) {
        self.directory = directory
    }

    @discardableResult
    func saveCapture(_ data: Data, in directory: URL, name: String, extension fileExtension: String,
                     explicit: Bool = false) throws -> URL {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let pending = directory.appendingPathComponent(".winshot-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: pending) }
        try data.write(to: pending, options: .withoutOverwriting)
        return try CaptureFilename.claim(name, extension: fileExtension, explicit: explicit) { candidate in
            let url = directory.appendingPathComponent(candidate)
            do {
                // Publishing a hard link makes the complete file visible in one exclusive step.
                try manager.linkItem(at: pending, to: url)
                return url
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                return nil
            }
        }
    }

    private var historyFolder: URL { directory.appendingPathComponent("History", isDirectory: true) }

    func logError(_ error: Error) {
        // Keep only error codes. Descriptions can include local paths or captured text.
        let failure = error as NSError
        let code = switch failure.domain {
        case NSCocoaErrorDomain: "file"
        case NSOSStatusErrorDomain: "os"
        case NSPOSIXErrorDomain: "posix"
        default: "app"
        }
        let folder = directory.appendingPathComponent("Logs", isDirectory: true)
        let url = folder.appendingPathComponent("errors.log")
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
            let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
            if (size ?? 64 * 1024) >= 64 * 1024 {
                try Data().write(to: url, options: .atomic)
                try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("\(Date().formatted(.iso8601)) \(code) \(failure.code)\n".utf8))
        } catch {
            // Diagnostics must never prevent reporting the original error.
        }
    }

    func load<T: Decodable>(_ name: String, fallback: T) -> T {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(name)),
              let loaded = try? JSONDecoder().decode(T.self, from: data) else { return fallback }
        return loaded
    }

    func write<T: Encodable>(_ value: T, as name: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        let data = try JSONEncoder().encode(value)
        if value is Settings,
           let previous = try? Data(contentsOf: url),
           var unknown = (try? JSONSerialization.jsonObject(with: previous)) as? [String: Any] {
            for key in Settings.CodingKeys.names { unknown.removeValue(forKey: key) }
            if !unknown.isEmpty, let current = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
                unknown.merge(current) { _, new in new }
                try JSONSerialization.data(withJSONObject: unknown).write(to: url, options: .atomic)
                return
            }
        }
        try data.write(to: url, options: .atomic)
    }

    @inline(never) func url(for record: HistoryItem) -> URL {
        if let filename = record.filename, Self.validHistoryName(filename) {
            return historyFolder.appendingPathComponent(filename)
        }
        return historyFolder.appendingPathComponent(record.id.uuidString).appendingPathExtension(record.ext)
    }

    private static func validHistoryName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.contains("/") && !name.contains(":") && !name.contains("\0")
    }

    func rename(_ record: HistoryItem, stem: String) throws {
        Self.historyLock.lock()
        defer { Self.historyLock.unlock() }
        let stem = stem.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.validHistoryName(stem) else { throw WinShotError.message("Enter a valid capture name.") }
        var history = load("history.json", fallback: [HistoryItem]())
        guard let index = history.firstIndex(where: { $0.id == record.id }) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let source = url(for: history[index])
        history[index].filename = stem + "." + record.ext
        let destination = url(for: history[index])
        guard source != destination else { return }
        let manager = FileManager.default
        // Keep the original path valid until the new name is recorded.
        try manager.linkItem(at: source, to: destination)
        do { try write(history, as: "history.json") }
        catch {
            try? manager.removeItem(at: destination)
            throw error
        }
        try? manager.removeItem(at: source)
        notifyHistory()
    }

    func delete(_ record: HistoryItem) throws { try delete([record]) }

    func delete(_ records: [HistoryItem]) throws {
        Self.historyLock.lock()
        defer { Self.historyLock.unlock() }
        let history = load("history.json", fallback: [HistoryItem]())
        let ids = Set(records.map(\.id))
        let manager = FileManager.default
        var moved: [(file: URL, temporary: URL)] = []
        do {
            for record in history where ids.contains(record.id) {
                let file = url(for: record)
                guard manager.fileExists(atPath: file.path) else { continue }
                let temporary = historyFolder.appendingPathComponent(".removed-\(UUID().uuidString)")
                try manager.moveItem(at: file, to: temporary)
                moved.append((file, temporary))
            }
            try write(history.filter { !ids.contains($0.id) }, as: "history.json")
        } catch {
            for (file, temporary) in moved.reversed() { try? manager.moveItem(at: temporary, to: file) }
            throw error
        }
        for entry in moved { try? manager.removeItem(at: entry.temporary) }
        notifyHistory()
    }

    func export(_ records: [HistoryItem], to folder: URL) throws {
        var copied: [URL] = []
        do {
            for record in records {
                let source = url(for: record)
                let stem = record.filename.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent }
                    ?? "WinShot \(record.id.uuidString)"
                var output = folder.appendingPathComponent(stem).appendingPathExtension(record.ext)
                var index = 2
                while FileManager.default.fileExists(atPath: output.path) {
                    output = folder.appendingPathComponent("\(stem) \(index)").appendingPathExtension(record.ext)
                    index += 1
                }
                try FileManager.default.copyItem(at: source, to: output)
                copied.append(output)
            }
        } catch {
            for url in copied { try? FileManager.default.removeItem(at: url) }
            throw error
        }
    }

    func pruneHistory(olderThanDays days: Int?, now: Date = .now) throws {
        Self.historyLock.lock()
        defer { Self.historyLock.unlock() }
        guard let days, days > 0 else { return }
        let cutoff = now.addingTimeInterval(-86400 * Double(days))
        let expired = load("history.json", fallback: [HistoryItem]()).filter { $0.date < cutoff }
        if !expired.isEmpty { try delete(expired) }
    }

    func addToHistory(_ ext: String, limit: Int, kind: String? = nil, retentionDays: Int? = nil,
                      sourceApp: String? = nil, save: (URL) throws -> Void) throws {
        Self.historyLock.lock()
        defer { Self.historyLock.unlock() }
        try pruneHistory(olderThanDays: retentionDays)
        let app = sourceApp?.trimmingCharacters(in: .whitespacesAndNewlines)
        let record = HistoryItem(id: UUID(), date: .now, ext: ext, kind: kind,
                                 sourceApp: (app?.isEmpty == false) ? app : nil)
        try FileManager.default.createDirectory(at: historyFolder, withIntermediateDirectories: true)
        let destination = url(for: record)
        try save(destination)
        let history = [record] + load("history.json", fallback: [HistoryItem]())
        let keep = max(1, limit)
        do { try write(Array(history.prefix(keep)), as: "history.json") }
        catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        for expired in history.dropFirst(keep) { try? FileManager.default.removeItem(at: url(for: expired)) }
        notifyHistory()
    }

    static let historyChanged = Notification.Name("WinShotHistoryChanged")
    var historyPath: String { historyFolder.standardizedFileURL.path }
}

enum WinShotError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self { case .message(let message): return message }
    }
}

enum Images {
    @inline(never) static func png(_ image: CGImage) throws -> Data {
        try RustCore.encodePNG(image)
    }

    /// JPEG has no alpha, so clear pixels become white rather than black.
    static func jpeg(_ image: CGImage) throws -> Data {
        guard let context = context(image.width, image.height) else {
            throw WinShotError.message("This image is too large to save as JPG.")
        }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(bounds)
        context.draw(image, in: bounds)
        let data = NSMutableData()
        guard let flat = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw WinShotError.message("Could not save the JPG.")
        }
        CGImageDestinationAddImage(destination, flat, [
            kCGImageDestinationLossyCompressionQuality: ImageExportFormat.jpegQuality
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw WinShotError.message("Could not save the JPG.") }
        return data as Data
    }

    @inline(never) static func decode(_ data: Data, cacheImmediately: Bool = false) -> CGImage? {
        if data.prefix(4).elementsEqual("RIFF".utf8),
           data.dropFirst(8).prefix(4).elementsEqual("WEBP".utf8),
           let image = try? RustCore.decodeWebP(data) { return image }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 32_768, height <= 32_768,
              width * height <= 134_217_728 else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        if orientation == 1 {
            let eager = cacheImmediately && width * height <= 3840 * 2160
            return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: eager,
                                                               kCGImageSourceShouldCacheImmediately: eager] as CFDictionary)
        }
        // Apply the EXIF orientation for ordinary input files.
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height)
        ] as CFDictionary)
    }

    @inline(never) static func appKit(_ image: CGImage) -> NSImage {
        NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }

    static func copy(_ image: CGImage) throws {
        copyPNG(try png(image))
    }

    @discardableResult @inline(never) static func copyPNG(_ data: Data, to clipboard: NSPasteboard = .general) -> Bool {
        clipboard.clearContents()
        return clipboard.setData(data, forType: .png) && clipboard.data(forType: .png) == data
    }

    @inline(never) static func clipboard(from clipboard: NSPasteboard = .general) -> CGImage? {
        for type in [NSPasteboard.PasteboardType.png, .tiff] {
            if let data = clipboard.data(forType: type), let image = decode(data) { return image }
        }
        return nil
    }

    @inline(never) static func context(_ width: Int, _ height: Int) -> CGContext? {
        guard width > 0, height > 0, width <= 32_768, height <= 32_768,
              width * height <= 134_217_728 else { return nil }
        return CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                         space: CGColorSpace(name: CGColorSpace.sRGB)!,
                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }
}
