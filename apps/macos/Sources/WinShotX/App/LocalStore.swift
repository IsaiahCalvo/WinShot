import WinShotCoreBridge
import AppKit
import WinShotStartup
import ImageIO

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
    var filenameTemplate: String?
    var recording: RecordingOptions?
    var recordingAfter: Set<AfterCapture>?
    var checkForUpdates: Bool?
    var playSounds: Bool?
    var shutterSound: ShutterSound?
    var showMenuBar: Bool?
    var hideDesktopIcons: Bool?
    var editorAlwaysOnTop: Bool?
    var inverseArrow: Bool?
    var pinRoundedCorners: Bool?
    var pinShadow: Bool?
    var pinBorder: Bool?
    var ocrJoinLines: Bool?
    var ocrDetectLinks: Bool?
    var historyRetentionDays: Int?
    var imageExportFormat: ImageExportFormat?
    var selector: SelectorPreferences?
    var ocrLanguage: String?
    var smoothPencil: Bool?
    var gifFPS: Int32?
    var gifWidth: Int?
    var gifPaletteSize: Int?
    var optimizeGIFs: Bool?
    var recordingCountdown: Int?
    var showRecordingControls: Bool?
    var showRecordingTimer: Bool?

    static let defaultRecordingActions: Set<AfterCapture> = [.edit]

    func captureFilename(date: Date = .now, id: UUID = UUID(), kind: String = "screenshot") -> String {
        let stamp = date.formatted(.iso8601).replacingOccurrences(of: ":", with: "-")
        let shortID = String(id.uuidString.prefix(8))
        let template = (filenameTemplate ?? "WinShot {date}-{id}").trimmingCharacters(in: .whitespacesAndNewlines)
        let invalid = CharacterSet(charactersIn: "/:").union(.controlCharacters)
        let filled = template.replacingOccurrences(of: "{date}", with: stamp)
            .replacingOccurrences(of: "{time}", with: String(stamp.dropFirst(11).prefix(8)))
            .replacingOccurrences(of: "{kind}", with: kind)
            .replacingOccurrences(of: "{id}", with: shortID)
            .components(separatedBy: invalid).joined(separator: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        let stem = String((filled.isEmpty ? "WinShot" : filled).prefix(55))
        return (stem.contains(shortID) ? stem : "\(stem)-\(shortID)") + "." + (imageExportFormat ?? .png).rawValue
    }
}

enum CrosshairMode: String, Codable, CaseIterable {
    case always = "Always", modifier = "With Control", never = "Never"
}

struct SelectorPreferences: Codable {
    var crosshair: CrosshairMode?
    var showCrosshair: Bool?
    var showMagnifier: Bool?
    var adjustSelection: Bool?
    var rememberAllInOne: Bool?

    static let standard = Self()
}

enum ImageExportFormat: String, Codable, CaseIterable {
    case png, webp

    func encode(_ image: CGImage) throws -> Data {
        switch self {
        case .png: return try FastPNGEncoder.capturePNG(image)
        case .webp: return try RustCore.encodeWebP(image)
        }
    }
}

enum ShutterSound: String, Codable, CaseIterable {
    case `default` = "Default", classic = "Classic", subtle = "Subtle", silent = "Silent"

    func play() {
        switch self {
        case .default: NSSound(named: "Tink")?.play()
        case .classic: NSSound(named: "Pop")?.play()
        case .subtle: NSSound(named: "Morse")?.play()
        case .silent: break
        }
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

struct QuickAccessPreferences: Codable, Equatable {
    var onLeft = false
    var timeout = 15
    var sizePercent: Int?
    var corner: ScreenCorner?
    var followPointerDisplay: Bool?
    var timeoutAction: QuickAccessTimeoutAction?
    var closeAfterDrag: Bool?

    var placement: ScreenCorner { corner ?? (onLeft ? .bottomLeft : .bottomRight) }

    static let standard = Self()
}

struct HistoryItem: Codable, Identifiable {
    let id: UUID
    let date: Date
    let ext: String
    var kind: String?
}

struct LocalStore {
    let directory: URL

    init(directory: URL = StartupContext.settingsDirectory) {
        self.directory = directory
    }

    private var historyFolder: URL { directory.appendingPathComponent("History", isDirectory: true) }

    func load<T: Decodable>(_ name: String, fallback: T) -> T {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(name)),
              let loaded = try? JSONDecoder().decode(T.self, from: data) else { return fallback }
        return loaded
    }

    func write<T: Encodable>(_ value: T, as name: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(value).write(to: directory.appendingPathComponent(name), options: .atomic)
    }

    func url(for record: HistoryItem) -> URL {
        historyFolder.appendingPathComponent(record.id.uuidString).appendingPathExtension(record.ext)
    }

    func delete(_ record: HistoryItem) throws { try delete([record]) }

    func delete(_ records: [HistoryItem]) throws {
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
    }

    func export(_ records: [HistoryItem], to folder: URL) throws {
        var copied: [URL] = []
        do {
            for record in records {
                let source = url(for: record)
                let stem = "WinShot \(record.id.uuidString)"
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
        guard let days, days > 0 else { return }
        let cutoff = now.addingTimeInterval(-86400 * Double(days))
        let expired = load("history.json", fallback: [HistoryItem]()).filter { $0.date < cutoff }
        if !expired.isEmpty { try delete(expired) }
    }

    func addToHistory(_ ext: String, limit: Int, kind: String? = nil, retentionDays: Int? = nil,
                      save: (URL) throws -> Void) throws {
        try pruneHistory(olderThanDays: retentionDays)
        let record = HistoryItem(id: UUID(), date: .now, ext: ext, kind: kind)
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
    }
}

enum WinShotError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self { case .message(let message): return message }
    }
}

enum Images {
    static func png(_ image: CGImage) throws -> Data {
        try RustCore.encodePNG(image)
    }

    static func decode(_ data: Data, cacheImmediately: Bool = false) -> CGImage? {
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

    static func appKit(_ image: CGImage) -> NSImage {
        NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }

    static func copy(_ image: CGImage) throws {
        copyPNG(try png(image))
    }

    static func copyPNG(_ data: Data, to clipboard: NSPasteboard = .general) {
        clipboard.clearContents()
        clipboard.setData(data, forType: .png)
    }

    static func clipboard() -> CGImage? {
        let clipboard = NSPasteboard.general
        for type in [NSPasteboard.PasteboardType.png, .tiff] {
            if let data = clipboard.data(forType: type), let image = decode(data) { return image }
        }
        return nil
    }

    static func context(_ width: Int, _ height: Int) -> CGContext? {
        guard width > 0, height > 0, width <= 32_768, height <= 32_768,
              width * height <= 134_217_728 else { return nil }
        return CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                         space: CGColorSpace(name: CGColorSpace.sRGB)!,
                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }
}
