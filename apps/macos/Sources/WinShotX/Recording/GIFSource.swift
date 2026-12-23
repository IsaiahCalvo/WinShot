import CoreGraphics
import Foundation
import ImageIO

struct GIFSource {
    private let source: CGImageSource
    private let ends: [Double]
    var duration: Double { ends.last ?? 0 }

    init(url: URL) throws {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw WinShotError.message("Could not open this GIF.")
        }
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { throw WinShotError.message("This GIF has no frames.") }
        self.source = source
        var elapsed = 0.0
        ends = (0..<count).map { index in
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
            let gif = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            let delay = gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double
                ?? gif?[kCGImagePropertyGIFDelayTime] as? Double ?? 0.1
            elapsed += delay.isFinite && delay >= 0.02 ? delay : 0.1
            return elapsed
        }
    }

    var count: Int { ends.count }

    /// When a frame starts.
    func start(of index: Int) -> Double { index <= 0 ? 0 : ends[min(index, ends.count) - 1] }

    func index(at time: Double) -> Int {
        var low = 0
        var high = ends.count - 1
        while low < high {
            let middle = low + (high - low) / 2
            if ends[middle] <= time { low = middle + 1 } else { high = middle }
        }
        return low
    }

    func frame(_ index: Int) throws -> CGImage {
        guard let image = CGImageSourceCreateImageAtIndex(source, index, nil) else {
            throw WinShotError.message("Could not read a GIF frame.")
        }
        return image
    }

    func thumbnail(_ index: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, index, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 160
        ] as CFDictionary)
    }
}
