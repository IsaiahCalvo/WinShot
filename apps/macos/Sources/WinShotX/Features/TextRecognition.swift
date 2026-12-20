import AppKit
import Vision

struct RecognizedLine {
    let text: String
    let bounds: CGRect
    let confidence: Float
}

struct TextResult {
    let text: String
    let codes: [String]
    let links: [String]
}

enum TextRecognition {
    static func lines(_ image: CGImage, orientation: CGImagePropertyOrientation = .up) throws -> [RecognizedLine] {
        let handler = VNImageRequestHandler(cgImage: image, orientation: orientation)
        func read(_ level: VNRequestTextRecognitionLevel) throws -> [RecognizedLine] {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = level
            request.usesLanguageCorrection = false
            try handler.perform([request])
            return (request.results ?? []).compactMap { observation in
                guard let candidate = observation.topCandidates(1).first else { return nil }
                let box = observation.boundingBox
                return RecognizedLine(text: candidate.string,
                                      bounds: CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height),
                                      confidence: candidate.confidence)
            }
        }
        let fast = try read(.fast)
        if !fast.isEmpty && fast.allSatisfy({ $0.confidence >= 0.75 }) { return fast }
        return try read(.accurate)
    }

    static func read(_ image: CGImage, rotations: Bool = true, joined: Bool = false, detectLinks: Bool = true) throws -> TextResult {
        var chosen = try lines(image)
        func score(_ lines: [RecognizedLine]) -> Float {
            lines.reduce(0) { $0 + $1.confidence * Float($1.text.count) }
        }
        if rotations && (score(chosen) < 8 || chosen.contains { $0.confidence < 0.65 }) {
            for orientation in [CGImagePropertyOrientation.right, .down, .left] {
                let rotated = try lines(image, orientation: orientation)
                if score(rotated) > score(chosen) { chosen = rotated }
            }
        }
        let qr = VNDetectBarcodesRequest()
        qr.symbologies = [.qr]
        try VNImageRequestHandler(cgImage: image).perform([qr])
        let string = chosen.map(\.text).joined(separator: joined ? " " : "\n")
        let codes = (qr.results ?? []).compactMap(\.payloadStringValue)
        let pattern = #"(?i)\b(?:https?://|www\.)[^\s<>()]+"#
        let detector = detectLinks ? try NSRegularExpression(pattern: pattern) : nil
        let links: [String] = detector?.matches(in: string, range: NSRange(string.startIndex..., in: string)).compactMap {
            guard let range = Range($0.range, in: string) else { return nil }
            let value = String(string[range]).trimmingCharacters(in: CharacterSet(charactersIn: ".,!;:"))
            return value.lowercased().hasPrefix("www.") ? "https://" + value : value
        } ?? []
        return TextResult(text: string, codes: codes, links: links)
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
