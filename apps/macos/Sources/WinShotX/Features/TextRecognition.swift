import AppKit
import Vision

struct TextResult {
    let text: String
    let codes: [String]
    let links: [String]
}

enum TextRecognition {
    static func read(_ image: CGImage, rotations: Bool = true, joined: Bool = false, detectLinks: Bool = true) throws -> TextResult {
        let orientations: [CGImagePropertyOrientation] = rotations ? [.up, .right, .down, .left] : [.up]
        var chosen: [VNRecognizedText] = []
        var best: Float = -1
        let qr = VNDetectBarcodesRequest()
        qr.symbologies = [.qr]
        for orientation in orientations {
            let text = VNRecognizeTextRequest()
            text.recognitionLevel = .accurate
            text.usesLanguageCorrection = false
            let requests: [VNRequest] = orientation == .up ? [text, qr] : [text]
            try VNImageRequestHandler(cgImage: image, orientation: orientation).perform(requests)
            let candidates = (text.results ?? []).compactMap { $0.topCandidates(1).first }
            let score = candidates.reduce(Float(0)) { $0 + $1.confidence * Float($1.string.count) }
            if score > best { best = score; chosen = candidates }
        }
        let lines = chosen.map(\.string)
        let string = lines.joined(separator: joined ? " " : "\n")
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

    static func fixture() -> CGImage {
        let context = Images.context(1024, 256)!
        context.setFillColor(NSColor.white.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 1024, height: 256))
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "WinShot X offline text", attributes: [
            .font: NSFont.systemFont(ofSize: 76, weight: .medium), .foregroundColor: NSColor.black
        ]))
        context.textPosition = CGPoint(x: 32, y: 100)
        CTLineDraw(line, context)
        return context.makeImage()!
    }
}
