import AppKit

let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

func drawIcon(_ size: Int) throws -> Data {
    let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                 bytesPerRow: 0, bitsPerPixel: 0)!
    let context = NSGraphicsContext(bitmapImageRep: image)!
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = context
    context.cgContext.scaleBy(x: CGFloat(size) / 128, y: CGFloat(size) / 128)
    let tile = NSBezierPath(roundedRect: CGRect(x: 10, y: 10, width: 108, height: 108), xRadius: 25, yRadius: 25)
    NSColor(srgbRed: 0.10, green: 0.20, blue: 0.43, alpha: 1).setFill()
    tile.fill()
    let brackets = NSBezierPath()
    brackets.lineWidth = 7
    brackets.lineCapStyle = .round
    brackets.lineJoinStyle = .round
    for (x, y, dx, dy) in [(34, 34, 16, 16), (94, 34, -16, 16), (94, 94, -16, -16), (34, 94, 16, -16)] {
        brackets.move(to: CGPoint(x: x + dx, y: y))
        brackets.line(to: CGPoint(x: x, y: y))
        brackets.line(to: CGPoint(x: x, y: y + dy))
    }
    NSColor.white.setStroke()
    brackets.stroke()
    NSColor(srgbRed: 0.46, green: 0.76, blue: 1, alpha: 1).setFill()
    NSBezierPath(ovalIn: CGRect(x: 57, y: 57, width: 14, height: 14)).fill()
    guard let png = image.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
    return png
}

for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let suffix = scale == 2 ? "@2x" : ""
        let path = folder.appendingPathComponent("icon_\(points)x\(points)\(suffix).png")
        try drawIcon(points * scale).write(to: path)
    }
}
