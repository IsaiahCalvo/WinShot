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
    var filenameTemplate: String?
    var recording: RecordingOptions?

    func captureFilename(date: Date = .now, id: UUID = UUID()) -> String {
        let stamp = date.formatted(.iso8601).replacingOccurrences(of: ":", with: "-")
        let shortID = String(id.uuidString.prefix(8))
        let template = (filenameTemplate ?? "WinShot {date}-{id}").trimmingCharacters(in: .whitespacesAndNewlines)
        let invalid = CharacterSet(charactersIn: "/:").union(.controlCharacters)
        let filled = template.replacingOccurrences(of: "{date}", with: stamp)
            .replacingOccurrences(of: "{id}", with: shortID)
            .components(separatedBy: invalid).joined(separator: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        let stem = String((filled.isEmpty ? "WinShot" : filled).prefix(55))
        return (stem.contains(shortID) ? stem : "\(stem)-\(shortID)") + ".png"
    }
}

struct QuickAccessPreferences: Codable, Equatable {
    var onLeft = false
    var timeout = 15

    static let standard = Self()
}

struct HistoryItem: Codable, Identifiable {
    let id: UUID
    let date: Date
    let ext: String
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

    func delete(_ record: HistoryItem) throws {
        let history = load("history.json", fallback: [HistoryItem]())
        let file = url(for: record)
        let removed = historyFolder.appendingPathComponent(".removed-\(UUID().uuidString)")
        let exists = FileManager.default.fileExists(atPath: file.path)
        if exists { try FileManager.default.moveItem(at: file, to: removed) }
        do { try write(history.filter { $0.id != record.id }, as: "history.json") }
        catch {
            if exists { try? FileManager.default.moveItem(at: removed, to: file) }
            throw error
        }
        if exists { try FileManager.default.removeItem(at: removed) }
    }

    func addToHistory(_ ext: String, limit: Int, save: (URL) throws -> Void) throws {
        let record = HistoryItem(id: UUID(), date: Date(), ext: ext)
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
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw WinShotError.message("Could not create a PNG.")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw WinShotError.message("Could not write the PNG.") }
        return data as Data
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
        let data = try png(image)
        let clipboard = NSPasteboard.general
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
