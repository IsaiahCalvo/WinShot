import AppKit

guard CommandLine.arguments.count == 3 else {
    fatalError("Usage: swift scripts/make-icon.swift <winshot.ico> <AppIcon.iconset>")
}
let source = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
let folder = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

func number(at offset: Int, bytes: Int) -> Int {
    (0..<bytes).reduce(0) { $0 | (Int(source[offset + $1]) << (8 * $1)) }
}
var original: [Int: Data] = [:]
for index in 0..<number(at: 4, bytes: 2) {
    let entry = 6 + index * 16
    let size = source[entry] == 0 ? 256 : Int(source[entry])
    let start = number(at: entry + 12, bytes: 4)
    let end = start + number(at: entry + 8, bytes: 4)
    original[size] = source.subdata(in: start..<end)
}

// Match tools/make-icon.ps1. Use its actual PNG frames wherever available.
func drawIcon(_ size: Int) throws -> Data {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                  colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    let side = CGFloat(size)
    let context = NSGraphicsContext.current!.cgContext
    context.translateBy(x: 0, y: side)
    context.scaleBy(x: side, y: -side)
    let body = CGRect(x: 0.02, y: 0.02, width: 0.96, height: 0.96)
    NSColor(srgbRed: 10.0 / 255, green: 132.0 / 255, blue: 1, alpha: 1).setFill()
    NSBezierPath(roundedRect: body, xRadius: 0.225, yRadius: 0.225).fill()
    NSColor.white.setFill()
    let card = CGRect(x: 0.395, y: 0.395, width: 0.4, height: 0.33)
    NSBezierPath(roundedRect: card, xRadius: 0.065, yRadius: 0.065).fill()
    NSBezierPath.fill(CGRect(x: 0.205, y: 0.205, width: 0.323, height: 0.088))
    NSBezierPath.fill(CGRect(x: 0.205, y: 0.205, width: 0.088, height: 0.323))
    guard let png = bitmap.representation(using: .png, properties: [:]) else {
        throw CocoaError(.fileWriteUnknown)
    }
    return png
}

for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let suffix = scale == 2 ? "@2x" : ""
        let path = folder.appendingPathComponent("icon_\(points)x\(points)\(suffix).png")
        let size = points * scale
        try (original[size] ?? drawIcon(size)).write(to: path)
    }
}
