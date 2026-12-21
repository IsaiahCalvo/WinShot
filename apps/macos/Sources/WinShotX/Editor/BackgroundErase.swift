import CoreGraphics

enum BackgroundErase {
    private typealias Color = SIMD4<Double>

    private struct Sample {
        let x: Int
        let y: Int
        let color: Color
    }

    private struct Edge {
        let near: Sample
        let far: Sample
    }

    static func patch(in source: CGImage, rect: CGRect, excluding masks: [CGRect]) -> CGImage? {
        let margin: CGFloat = 3
        let neighborhood = rect.insetBy(dx: -margin, dy: -margin)
            .intersection(CGRect(x: 0, y: 0, width: source.width, height: source.height))
        guard let crop = source.cropping(to: neighborhood),
              let input = Images.context(crop.width, crop.height), let bytes = input.data else { return nil }
        input.setBlendMode(.copy)
        input.draw(crop, in: CGRect(x: 0, y: 0, width: crop.width, height: crop.height))
        let x0 = Int(rect.minX), x1 = Int(rect.maxX)
        let y0 = Int(rect.minY), y1 = Int(rect.maxY)
        let left = Int(neighborhood.minX), right = Int(neighborhood.maxX)
        let top = Int(neighborhood.minY), bottom = Int(neighborhood.maxY)
        let excluded = masks.filter { $0.intersects(neighborhood) }

        func sample(_ x: Int, _ y: Int) -> Sample? {
            let center = CGPoint(x: CGFloat(x) + 0.5, y: CGFloat(y) + 0.5)
            guard !excluded.contains(where: { $0.contains(center) }) else { return nil }
            let pixel = bytes.assumingMemoryBound(to: UInt8.self)
                .advanced(by: (y - top) * input.bytesPerRow + (x - left) * 4)
            return Sample(x: x, y: y, color: Color(Double(pixel[0]), Double(pixel[1]), Double(pixel[2]), Double(pixel[3])))
        }

        var samples: [Sample] = []
        var horizontal: [Edge?] = []
        var topEdges = Array<Sample?>(repeating: nil, count: right - left)
        var bottomEdges = topEdges
        for y in top..<bottom {
            let west = (left..<x0).compactMap { sample($0, y) }
            let east = (x1..<right).compactMap { sample($0, y) }
            horizontal.append(edge(west.last, east.first))
            samples += west
            samples += east
            if y < y0 || y >= y1 {
                for x in left..<right {
                    guard let value = sample(x, y) else { continue }
                    if x >= x0 && x < x1 { samples.append(value) }
                    if y < y0 { topEdges[x - left] = value }
                    else if bottomEdges[x - left] == nil { bottomEdges[x - left] = value }
                }
            }
        }
        guard !samples.isEmpty else { return nil }
        let vertical = zip(topEdges, bottomEdges).map(edge)
        let median = Color((0..<4).map { channel in
            samples.map { $0.color[channel] }.sorted()[samples.count / 2]
        })
        let uniform: (Int, Int) -> Color = { _, _ in median }
        let plane = gradient(samples)
        let across = { (x: Int, y: Int) in horizontal[y - top].map { interpolate($0, x, alongX: true) } ?? plane(x, y) }
        let down = { (x: Int, y: Int) in vertical[x - left].map { interpolate($0, y, alongX: false) } ?? plane(x, y) }

        // Interpolation can fit its own edge samples by construction. Require
        // clean samples on the other two sides before considering that model.
        var models = [uniform, plane]
        if top < y0, y1 < bottom, horizontal.contains(where: { $0 != nil }) { models.append(across) }
        if left < x0, x1 < right, vertical.contains(where: { $0 != nil }) { models.append(down) }
        func error(_ model: (Int, Int) -> Color) -> Double {
            samples.reduce(0) { sum, point in
                let difference = model(point.x, point.y) - point.color
                return sum + (difference * difference).sum()
            }
        }
        let fill = models.dropFirst().reduce((uniform, error(uniform))) { best, model in
            let score = error(model)
            return score + 0.001 < best.1 ? (model, score) : best
        }.0

        guard let output = Images.context(x1 - x0, y1 - y0), let data = output.data else { return nil }
        for y in y0..<y1 {
            let row = data.assumingMemoryBound(to: UInt8.self).advanced(by: (y - y0) * output.bytesPerRow)
            for x in x0..<x1 {
                let color = fill(x, y)
                let pixel = row.advanced(by: (x - x0) * 4)
                pixel[3] = UInt8(clamping: Int(color[3].rounded()))
                for channel in 0..<3 {
                    pixel[channel] = min(pixel[3], UInt8(clamping: Int(color[channel].rounded())))
                }
            }
        }
        return output.makeImage()
    }

    private static func edge(_ near: Sample?, _ far: Sample?) -> Edge? {
        guard let near, let far else { return nil }
        return Edge(near: near, far: far)
    }

    private static func interpolate(_ edge: Edge, _ coordinate: Int, alongX: Bool) -> Color {
        let start = alongX ? edge.near.x : edge.near.y
        let end = alongX ? edge.far.x : edge.far.y
        let t = min(1, max(0, Double(coordinate - start) / Double(end - start)))
        return edge.near.color + (edge.far.color - edge.near.color) * t
    }

    private static func gradient(_ samples: [Sample]) -> (Int, Int) -> Color {
        let count = Double(samples.count)
        let meanX = samples.reduce(0.0) { $0 + Double($1.x) } / count
        let meanY = samples.reduce(0.0) { $0 + Double($1.y) } / count
        let mean = samples.reduce(Color.zero) { $0 + $1.color } / count
        var xx = 0.0, yy = 0.0, xy = 0.0
        var xc = Color.zero, yc = Color.zero
        for sample in samples {
            let x = Double(sample.x) - meanX, y = Double(sample.y) - meanY
            let color = sample.color - mean
            xx += x * x
            yy += y * y
            xy += x * y
            xc += x * color
            yc += y * color
        }
        let determinant = xx * yy - xy * xy
        let dx: Color, dy: Color
        if determinant > 0.001 {
            dx = (xc * yy - yc * xy) / determinant
            dy = (yc * xx - xc * xy) / determinant
        } else {
            dx = xx > yy ? xc / xx : .zero
            dy = yy >= xx && yy > 0 ? yc / yy : .zero
        }
        return { x, y in mean + dx * (Double(x) - meanX) + dy * (Double(y) - meanY) }
    }
}
