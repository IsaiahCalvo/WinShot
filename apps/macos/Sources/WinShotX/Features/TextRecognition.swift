import WinShotCoreBridge
import AppKit
import Vision

struct RecognizedLine {
    let text: String
    let bounds: CGRect
    let confidence: Float
}

struct NothingRecognized: LocalizedError {
    var errorDescription: String? { "No text or QR code was found." }
}

struct TextResult {
    let text: String
    let codes: [String]
    let links: [String]
    let linksEnabled: Bool
    var lines: [String] = []

    /// What goes on the clipboard: the text, then any decoded codes underneath.
    func clipboardText(joined: Bool) -> String {
        let body = lines.joined(separator: joined ? " " : "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return [body, codes.joined(separator: "\n")].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    var copiedTitle: String {
        if !lines.isEmpty && !codes.isEmpty { return codes.count == 1 ? "Text + QR code copied" : "Text + codes copied" }
        if !codes.isEmpty { return codes.count == 1 ? "QR code copied" : "Codes copied" }
        return "Text copied to clipboard"
    }

    /// Offered only when everything copied is one web address.
    static func openableLink(_ text: String) -> URL? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let url = URL(string: value), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil else { return nil }
        return url
    }

    @MainActor func copyView() -> NSTextView {
        let view = NSTextView(frame: CGRect(x: 0, y: 0, width: 460, height: 220))
        view.string = [text, codes.joined(separator: "\n")].filter { !$0.isEmpty }.joined(separator: "\n\n")
        view.isEditable = false
        view.isSelectable = true
        view.isAutomaticLinkDetectionEnabled = false
        view.isVerticallyResizable = true
        if linksEnabled {
            for match in TextRecognition.linkSpans(in: view.string) {
                if let url = URL(string: match.url) { view.textStorage?.addAttribute(.link, value: url, range: match.range) }
            }
        }
        return view
    }
}

enum TextRecognition {
    // Lazy initialization starts one real Vision pass on first OCR selection.
    // The foreground read can always proceed, even on a very short drag.
    private static let warmup = Task.detached(priority: .userInitiated) {
        (try? read(fixture(), rotations: false))?.text.isEmpty == false
    }

    @discardableResult
    static func prewarm() -> Task<Bool, Never> { warmup }

    private static let requestLock = NSLock()
    private static var spareRequests: Requests?
    private struct Requests {
        let text = VNRecognizeTextRequest()
        let fast = VNRecognizeTextRequest()
        let qr = VNDetectBarcodesRequest()
        init() {
            text.recognitionLevel = .accurate
            text.usesLanguageCorrection = false
            fast.recognitionLevel = .fast
            fast.usesLanguageCorrection = false
            qr.symbologies = [.qr]
        }
    }
    private static let concealQueue = DispatchQueue(label: "com.kalvoe.winshotx.conceal-ocr", qos: .userInitiated)
    private static let tokens = try! NSRegularExpression(pattern: #"\S+"#)

    static func textRects(in image: CGImage, region: CGRect) async throws -> [CGRect] {
        try await withCheckedThrowingContinuation { continuation in
            concealQueue.async {
                continuation.resume(with: Result { try textRectsSync(in: image, region: region) })
            }
        }
    }

    static func textRectsSync(in image: CGImage, region: CGRect) throws -> [CGRect] {
        let imageBounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let cropRect = region.integral.intersection(imageBounds)
        guard !cropRect.isEmpty, let crop = image.cropping(to: cropRect) else { return [] }
        let clip = region.intersection(imageBounds)
        var runs: [CGRect] = []
        let size = CGAffineTransform(scaleX: cropRect.width, y: cropRect.height)
        for line in try words(crop) {
            for word in line {
                var pixels = word.bounds.applying(size).offsetBy(dx: cropRect.minX, dy: cropRect.minY).integral
                // Merge overlapping runs before adding the safety margin.
                for index in runs.indices.reversed() {
                    let other = runs[index]
                    let overlap = other.intersection(pixels)
                    if !overlap.isEmpty && overlap.height >= min(other.height, pixels.height) * 0.8 {
                        pixels = pixels.union(runs.remove(at: index))
                    }
                }
                runs.append(pixels)
            }
        }
        return runs.compactMap { pixels in
            let pad = min(4, max(1, ceil(pixels.height * 0.12)))
            let padded = pixels.insetBy(dx: -pad, dy: -pad).intersection(clip)
            return padded.isEmpty ? nil : padded.offsetBy(dx: -region.minX, dy: -region.minY)
        }
    }

    static let availableLanguages = (try? VNRecognizeTextRequest().supportedRecognitionLanguages()) ?? []

    static func configureLanguage(_ language: String, on request: VNRecognizeTextRequest) throws {
        if language == "auto" {
            request.automaticallyDetectsLanguage = true
        } else if try request.supportedRecognitionLanguages().contains(language) {
            request.recognitionLanguages = [language]
        } else {
            throw WinShotError.message("OCR language \(language) is unavailable. Choose Auto or an available language in Settings.")
        }
    }

    private static func requests() -> Requests {
        requestLock.lock()
        let spare = spareRequests
        spareRequests = nil
        requestLock.unlock()
        return spare ?? Requests()
    }

    static func words(_ image: CGImage) throws -> [[RecognizedLine]] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { observation in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            let string = candidate.string
            let range = NSRange(string.startIndex..., in: string)
            return tokens.matches(in: string, range: range).compactMap { match in
                guard let span = Range(match.range, in: string) else { return nil }
                let box = (try? candidate.boundingBox(for: span))?.boundingBox ?? observation.boundingBox
                return RecognizedLine(text: String(string[span]), bounds: CGRect(x: box.minX, y: 1 - box.maxY,
                                      width: box.width, height: box.height), confidence: candidate.confidence)
            }
        }
    }

    private static func recognizedLines(_ request: VNRecognizeTextRequest) -> [RecognizedLine] {
        (request.results ?? []).compactMap { observation in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            let box = observation.boundingBox
            return RecognizedLine(text: candidate.string,
                                  bounds: CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height),
                                  confidence: candidate.confidence)
        }
    }

    static func lines(_ image: CGImage, orientation: CGImagePropertyOrientation = .up,
                      language: String? = nil) throws -> [RecognizedLine] {
        let handler = VNImageRequestHandler(cgImage: image, orientation: orientation)
        func read(_ level: VNRequestTextRecognitionLevel) throws -> [RecognizedLine] {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = level
            request.usesLanguageCorrection = false
            if let language { try configureLanguage(language, on: request) }
            try handler.perform([request])
            return recognizedLines(request)
        }
        if language != nil { return try read(.accurate) }
        let fast = try read(.fast)
        if !fast.isEmpty && fast.allSatisfy({ $0.confidence >= 0.75 }) { return fast }
        return try read(.accurate)
    }

    // Find a smaller work area only when a small image has a large, solid margin.
    private static func textCrop(_ image: CGImage) -> CGImage? {
        let width = image.width, height = image.height
        guard width >= 320, height >= 256, width <= 1024, height <= 1024,
              let context = Images.context(width, height), let data = context.data else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = data.assumingMemoryBound(to: UInt32.self)
        let stride = context.bytesPerRow / MemoryLayout<UInt32>.stride
        let background = pixels[0]
        var left = width, right = 0, top = height, bottom = 0
        let padding = 16
        for y in 0..<height {
            let row = pixels.advanced(by: y * stride)
            var first = 0
            while first < width, row[first] == background { first += 1 }
            guard first < width else { continue }
            var end = width
            while end > first + 1, row[end - 1] == background { end -= 1 }
            left = min(left, first)
            right = max(right, end)
            top = min(top, y)
            bottom = y + 1
            // The crop cannot get smaller as we inspect more rows.
            let paddedWidth = min(width, right + padding) - max(0, left - padding)
            let paddedHeight = min(height, bottom + padding) - max(0, top - padding)
            if paddedWidth > 0, paddedHeight > 0, paddedWidth * paddedHeight >= width * height * 3 / 4 { return nil }
        }
        guard left < right, top < bottom else { return nil }
        let content = CGRect(x: left, y: top, width: right - left, height: bottom - top)
        let padded = content.insetBy(dx: -CGFloat(padding), dy: -CGFloat(padding))
            .intersection(CGRect(x: 0, y: 0, width: width, height: height))
        return image.cropping(to: padded)
    }

    private static func reduced(_ image: CGImage) -> CGImage? {
        guard image.width >= 400, image.height >= 400,
              let context = Images.context(image.width * 7 / 10, image.height * 7 / 10) else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: context.width, height: context.height))
        return context.makeImage()
    }

    static func read(_ image: CGImage, rotations: Bool = true, joined: Bool = false, detectLinks: Bool = true,
                     language: String? = nil, detectQR: Bool = true) throws -> TextResult {
        let pool = language == nil ? requests() : Requests()
        let request = pool.text
        let qr = pool.qr
        defer {
            if language == nil {
                requestLock.lock()
                spareRequests = pool
                requestLock.unlock()
            }
        }
        let handler = VNImageRequestHandler(cgImage: image)
        var barcodes: [VNBarcodeObservation] = []
        if detectQR, (try? handler.perform([qr])) != nil { barcodes = qr.results ?? [] }
        var chosen: [RecognizedLine] = []
        var textError: Error?
        do {
            if let language { try configureLanguage(language, on: request) }
            if language == nil, let crop = textCrop(image), let smaller = reduced(crop) {
                let fast = pool.fast
                try handler.perform([fast])
                try VNImageRequestHandler(cgImage: smaller).perform([request])
                chosen = recognizedLines(request)
                if chosen.isEmpty || !barcodes.isEmpty || chosen.map(\.text) != recognizedLines(fast).map(\.text) {
                    try handler.perform([request])
                    chosen = recognizedLines(request)
                }
            } else {
                try handler.perform([request])
                chosen = recognizedLines(request)
            }
        } catch { textError = error }
        func outsideBarcodes(_ lines: [RecognizedLine], orientation: CGImagePropertyOrientation) -> [RecognizedLine] {
            guard !barcodes.isEmpty else { return lines }
            let regions = barcodes.map { barcode in
                let box = barcode.boundingBox
                switch orientation {
                case .right: return CGRect(x: box.minY, y: box.minX, width: box.height, height: box.width)
                case .down: return CGRect(x: 1 - box.maxX, y: box.minY, width: box.width, height: box.height)
                case .left: return CGRect(x: 1 - box.maxY, y: 1 - box.maxX, width: box.height, height: box.width)
                default: return CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height)
                }
            }
            return lines.filter { line in
                let center = CGPoint(x: line.bounds.midX, y: line.bounds.midY)
                return !regions.contains { $0.contains(center) }
            }
        }
        chosen = outsideBarcodes(chosen, orientation: .up)
        func score(_ lines: [RecognizedLine]) -> Float {
            lines.reduce(0) { $0 + $1.confidence * Float($1.text.count) }
        }
        if textError == nil, rotations && (score(chosen) < 8 || chosen.contains { $0.confidence < 0.65 }) {
            for orientation in [CGImagePropertyOrientation.right, .down, .left] {
                if let alternate = try? lines(image, orientation: orientation, language: language) {
                    let rotated = outsideBarcodes(alternate, orientation: orientation)
                    if score(rotated) > score(chosen) { chosen = rotated }
                }
            }
        }
        let string = chosen.map(\.text).joined(separator: joined ? " " : "\n")
        var codes: [String] = []
        if detectQR, let decoded = try? RustCore.decodeQR(image) { codes.append(decoded) }
        for code in barcodes.compactMap(\.payloadStringValue) where !codes.contains(code) {
            codes.append(code)
        }
        if detectQR, codes.isEmpty, string.isEmpty, let decoded = try? RustCore.decodeQR(image, deep: true) {
            codes.append(decoded)
        }
        if codes.isEmpty, string.isEmpty, let textError { throw textError }
        return TextResult(text: string, codes: codes, links: detectLinks ? linkSpans(in: string).map(\.url) : [],
                          linksEnabled: detectLinks, lines: chosen.map(\.text))
    }

    private static let linkPattern = try! NSRegularExpression(pattern: #"(?i)\b(?:https?://|www\.)[^\s<>()]+"#)

    static func linkSpans(in text: String) -> [(url: String, range: NSRange)] {
        linkPattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            guard let range = Range($0.range, in: text) else { return nil }
            let value = String(text[range]).trimmingCharacters(in: CharacterSet(charactersIn: ".,!;:"))
            let url = value.lowercased().hasPrefix("www.") ? "https://" + value : value
            return (url, NSRange(location: $0.range.location, length: value.utf16.count))
        }
    }

    static let benchmarkLines = [
        "WinShot X offline text", "Export the finished capture", "The quick brown fox", "Jumps over the lazy dog",
        "Check the project settings", "Copy the selected area", "Move the arrow handle", "Capture a window",
        "Save a local image", "Pick a background color", "Draw a new rectangle", "Make the canvas larger"
    ]

    static func fixture(lines: [String] = ["WinShot X offline text"]) -> CGImage {
        let single = lines.count == 1
        let context = Images.context(single ? 1024 : 760, single ? 256 : 32 + lines.count * 47)!
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        for (index, text) in lines.enumerated() {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: single ? 76 : 34, weight: .medium), .foregroundColor: NSColor.black
            ]))
            context.textPosition = CGPoint(x: 32, y: single ? 100 : context.height - 51 - index * 47)
            CTLineDraw(line, context)
        }
        return context.makeImage()!
    }
}
