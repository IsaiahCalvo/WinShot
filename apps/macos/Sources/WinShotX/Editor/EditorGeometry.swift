import AppKit

extension Mark {
    var origin: CGPoint { CGPoint(x: dx, y: dy) }

    @inline(never) var transform: CGAffineTransform {
        let center = localBounds
        guard !center.isNull else { return .identity }
        let transform = CGAffineTransform(translationX: center.midX + dx, y: center.midY + dy)
            .rotated(by: number("angle") * .pi / 180)
        if let m = fields["macLinearTransform"] as? [CGFloat], m.count == 4,
           m.allSatisfy(\.isFinite), abs(m[0] * m[3] - m[1] * m[2]) > 1e-8 {
            let linear = CGAffineTransform(a: m[0], b: m[1], c: m[2], d: m[3], tx: 0, ty: 0)
            return linear.concatenating(transform).translatedBy(x: -center.midX, y: -center.midY)
        }
        return transform.scaledBy(x: fields["macFlipX"] as? Bool == true ? -1 : 1,
                      y: fields["macFlipY"] as? Bool == true ? -1 : 1)
            .translatedBy(x: -center.midX, y: -center.midY)
    }

    mutating func resize(using affine: CGAffineTransform, scale: CGSize) {
        let box = localBounds
        guard !box.isNull else { return }
        let localCenter = CGPoint(x: box.midX, y: box.midY)
        let mapped = transform.concatenating(affine)
        let target = localCenter.applying(mapped)
        if kind == "step", let first = points.first {
            let oldSize = counterSize
            let center = CGPoint(x: first.x + oldSize / 2, y: first.y + oldSize / 2)
            let pointer = (points.count > 1 ? points.last! : stepPointer(from: center, size: oldSize)).applying(mapped)
            let destination = center.applying(mapped)
            counterSize *= min(abs(scale.width), abs(scale.height))
            fields["points"] = [CGPoint(x: destination.x - counterSize / 2, y: destination.y - counterSize / 2), pointer]
                .map(Mark.point)
            fields["angle"] = 0
            fields["tx"] = 0
            fields["ty"] = 0
            fields["macLinearTransform"] = nil
            return
        }
        let angle = number("angle") * .pi / 180
        let worldAxes = CGAffineTransform(a: mapped.a, b: mapped.b, c: mapped.c, d: mapped.d, tx: 0, ty: 0)
        let axes = worldAxes.concatenating(CGAffineTransform(rotationAngle: -angle))
        let sheared = abs(axes.b) >= 1e-5 || abs(axes.c) >= 1e-5
        if !sheared {
            let sx = axes.a, sy = axes.d
            let ax = abs(sx), ay = abs(sy)
            func mapMagnitude(_ p: CGPoint) -> CGPoint {
                CGPoint(x: localCenter.x + (p.x - localCenter.x) * ax,
                        y: localCenter.y + (p.y - localCenter.y) * ay)
            }
            func mapSigned(_ p: CGPoint) -> CGPoint {
                CGPoint(x: localCenter.x + (p.x - localCenter.x) * sx,
                        y: localCenter.y + (p.y - localCenter.y) * sy)
            }
            fields["macLinearTransform"] = nil
            if let rect {
                let mappedRect = EditorGeometry.area(mapMagnitude(rect.origin),
                                                     mapMagnitude(CGPoint(x: rect.maxX, y: rect.maxY)))
                fields["rect"] = Mark.rectangle(mappedRect)
                if textOnly, let textRects {
                    self.textRects = textRects.map { $0.applying(CGAffineTransform(scaleX: ax, y: ay)) }
                }
                if kind == "callout", !points.isEmpty {
                    fields["points"] = points.map { Mark.point(mapMagnitude($0)) }
                }
                if (kind == "text" || kind == "callout"), abs(ax - 1) > 1e-4, abs(ay - 1) > 1e-4 {
                    fields["fontSize"] = max(4, min(512, number("fontSize", default: 24) * min(ax, ay)))
                }
                fields["macFlipX"] = sx < 0 ? true : nil
                fields["macFlipY"] = sy < 0 ? true : nil
            } else {
                if let mid = controlPoint, kind != "curvedArrow" {
                    fields["mid"] = Mark.point(mapSigned(mid))
                }
                let segments = curve
                if !segments.isEmpty {
                    setCurve(segments.map {
                        PolylineSegment(a: mapSigned($0.a), b: mapSigned($0.b),
                                        out: mapSigned($0.out), incoming: mapSigned($0.incoming))
                    })
                }
                if !points.isEmpty {
                    fields["points"] = points.map { Mark.point(mapSigned($0)) }
                }
                if kind == "freehand" || kind == "highlighter" {
                    let baseThickness = max(0.5, number("thickness", default: 4))
                    let baseAspect = min(1000, max(0.001, number("penAspect", default: 1)))
                    let penX = baseThickness * ax
                    let penY = baseThickness * baseAspect * ay
                    fields["thickness"] = max(0.5, min(512, penX))
                    let aspect = penX > 1e-6 ? penY / penX : 1
                    fields["penAspect"] = abs(aspect - 1) > 1e-6 ? min(1000, max(0.001, aspect)) : nil
                    let oldInkScale = min(1000, max(0.001, number("inkScale", default: 1)))
                    let nextInkScale = min(1000, max(0.001, oldInkScale * ax))
                    fields["inkScale"] = abs(nextInkScale - 1) > 1e-6 ? nextInkScale : nil
                    let cuts = inkCuts
                    if !cuts.isEmpty {
                        fields["inkCuts"] = cuts.map { cut -> [String: Any] in
                            [
                                "points": cut.points.map { Mark.point(mapSigned($0)) },
                                "width": cut.width * ax,
                                "height": cut.height * ay
                            ]
                        }
                        fields["cuts"] = nil
                    }
                }
                if kind == "text" || kind == "emoji" {
                    fields["fontSize"] = max(4, min(512, number("fontSize", default: 24) * min(ax, ay)))
                    fields["macFlipX"] = sx < 0 ? true : nil
                    fields["macFlipY"] = sy < 0 ? true : nil
                } else {
                    fields["macFlipX"] = nil
                    fields["macFlipY"] = nil
                }
            }
        } else {
            fields["macLinearTransform"] = [axes.a, axes.b, axes.c, axes.d]
            fields["macFlipX"] = nil
            fields["macFlipY"] = nil
        }
        fields["tx"] = target.x - localBounds.midX
        fields["ty"] = target.y - localBounds.midY
    }

    var bend: CGPoint? {
        guard ["line", "arrow", "curvedArrow"].contains(kind), let a = points.first, let b = points.last else { return nil }
        if fields["macBendThroughMidpoint"] as? Bool == true, let control = controlPoint {
            return CGPoint(x: (a.x + b.x + 6 * control.x) / 8, y: (a.y + b.y + 6 * control.y) / 8)
                .applying(transform)
        }
        return (controlPoint ?? CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)).applying(transform)
    }

    func stepPointer(from center: CGPoint, size: CGFloat) -> CGPoint {
        let angle = number("pointerAngle", default: 225) * .pi / 180
        return CGPoint(x: center.x + size * 0.7 * cos(angle), y: center.y + size * 0.7 * sin(angle))
    }

    @inline(never) var controlPoint: CGPoint? {
        if kind == "curvedArrow", points.count >= 3 { return points[1] }
        if let values = fields["mid"] as? [CGFloat], values.count == 2, values.allSatisfy(\.isFinite) {
            return CGPoint(x: values[0], y: values[1])
        }
        return nil
    }

    @inline(never) var curve: [PolylineSegment] {
        guard kind == "polyline", fields["polylineCurved"] as? Bool == true else { return [] }
        let vertices = points
        let controls = fields["polylineCurveControls"] as? [[String: NSNumber]] ?? []
        return vertices.dropLast().indices.map { i in
            let a = vertices[i], b = vertices[i + 1]
            let left = vertices[max(0, i - 1)]
            let right = vertices[min(i + 2, vertices.count - 1)]
            let c = i < controls.count ? controls[i] : [:]
            func component(_ key: String) -> CGFloat? {
                guard let n = c[key]?.doubleValue, n.isFinite, abs(n) < 1_000_000 else { return nil }
                return CGFloat(n)
            }
            return PolylineSegment(a: a, b: b,
                out: CGPoint(x: a.x + (component("outX") ?? (b.x - left.x) / 6),
                             y: a.y + (component("outY") ?? (b.y - left.y) / 6)),
                incoming: CGPoint(x: b.x + (component("inX") ?? (a.x - right.x) / 6),
                                  y: b.y + (component("inY") ?? (a.y - right.y) / 6)))
        }
    }

    mutating func setCurve(_ segments: [PolylineSegment]) {
        fields["polylineCurveControls"] = segments.map {
            ["outX": $0.out.x - $0.a.x, "outY": $0.out.y - $0.a.y,
             "inX": $0.incoming.x - $0.b.x, "inY": $0.incoming.y - $0.b.y]
        }
    }

    @inline(never) func contains(_ point: CGPoint, tolerance: CGFloat) -> Bool {
        let p = point.applying(transform.inverted())
        guard localBounds.insetBy(dx: -tolerance, dy: -tolerance).contains(p) else { return false }
        if kind == "rectangle", let rect, (fields["lineStyle"] as? String) != "cloud" {
            let reach = tolerance + max(0.5, number("thickness", default: 4)) / 2
            let hasFill = fields["fillColor"] is String || ["Solid", "Quarter", "Hatch"].contains(fields["fill"] as? String ?? "")
            let interior = rect.insetBy(dx: reach, dy: reach)
            return rect.insetBy(dx: -reach, dy: -reach).contains(p) && (hasFill || interior.isEmpty || !interior.contains(p))
        }
        if rect != nil || kind == "step" || kind == "text" || kind == "emoji" || kind == "polygon" { return true }
        let segments = curve
        if let first = segments.first {
            let path = CGMutablePath()
            path.move(to: first.a)
            for c in segments { path.addCurve(to: c.b, control1: c.out, control2: c.incoming) }
            let hit = path.copy(strokingWithWidth: 2 * tolerance + max(0.5, number("thickness", default: 4)),
                                lineCap: .round, lineJoin: .round, miterLimit: 1)
            return NSBezierPath(cgPath: hit).contains(p)
        }
        var path = points
        if let control = controlPoint, let a = points.first, let b = points.last {
            path = (0...20).map { index -> CGPoint in
                let t: CGFloat = CGFloat(index) / 20
                let u: CGFloat = 1 - t
                let startWeight = u * u * u
                let controlWeight = 3 * u * t
                let endWeight = t * t * t
                let x = startWeight * a.x + controlWeight * control.x + endWeight * b.x
                let y = startWeight * a.y + controlWeight * control.y + endWeight * b.y
                return CGPoint(x: x, y: y)
            }
        }
        let radius = tolerance + max(0.5, number("thickness", default: 4)) / 2
        if path.count == 1 { return hypot(p.x - path[0].x, p.y - path[0].y) <= radius }
        return zip(path, path.dropFirst()).contains { a, b in
            let dx = b.x - a.x, dy = b.y - a.y, length = dx*dx + dy*dy
            let t = length == 0 ? 0 : max(0, min(1, ((p.x - a.x)*dx + (p.y - a.y)*dy) / length))
            return hypot(a.x + t*dx - p.x, a.y + t*dy - p.y) <= radius
        }
    }

    @inline(never) mutating func scale(from anchor: CGPoint, x: CGFloat, y: CGFloat) {
        let localAnchor = anchor.applying(transform.inverted())
        func apply(_ p: CGPoint) -> CGPoint {
            CGPoint(x: localAnchor.x + (p.x - localAnchor.x) * x, y: localAnchor.y + (p.y - localAnchor.y) * y)
        }
        let before = transform
        if let rect { fields["rect"] = Mark.rectangle(EditorGeometry.area(apply(rect.origin), apply(CGPoint(x: rect.maxX, y: rect.maxY)))) }
        if textOnly, let textRects {
            self.textRects = textRects.map { $0.applying(CGAffineTransform(scaleX: x, y: y)) }
        }
        if let mid = controlPoint, kind != "curvedArrow" { fields["mid"] = Mark.point(apply(mid)) }
        let segments = curve
        if !segments.isEmpty {
            setCurve(segments.map { PolylineSegment(a: apply($0.a), b: apply($0.b),
                                                   out: apply($0.out), incoming: apply($0.incoming)) })
        }
        if !points.isEmpty { fields["points"] = points.map { Mark.point(apply($0)) } }
        if kind == "text" || kind == "callout" || kind == "emoji" {
            fields["fontSize"] = max(4, min(512, number("fontSize", default: 24) * min(x, y)))
        }
        if kind == "step" { counterSize *= min(x, y) }
        let old = localAnchor.applying(before), new = localAnchor.applying(transform)
        shift(old.x - new.x, old.y - new.y)
    }

    func erasingInk(at point: CGPoint, radius: CGFloat) -> [Mark] {
        guard !isLocked, kind == "freehand" || kind == "highlighter",
              bounds.insetBy(dx: -radius, dy: -radius).contains(point) else { return [self] }
        let center = point.applying(transform.inverted())
        let reach = radius + number("thickness", default: 4) / 2
        let original = points
        guard original.count > 1 else {
            return original.first.map { hypot($0.x - center.x, $0.y - center.y) < reach } == true ? [] : [self]
        }
        var runs: [[CGPoint]] = [[]]
        var touched = false
        func append(_ point: CGPoint) {
            if runs[runs.count - 1].last != point { runs[runs.count - 1].append(point) }
        }
        for (a, b) in zip(original, original.dropFirst()) {
            let dx = b.x - a.x, dy = b.y - a.y, x = a.x - center.x, y = a.y - center.y
            let length = dx*dx + dy*dy
            guard length > 0 else { continue }
            let dot = x*dx + y*dy
            let discriminant = dot*dot - length * (x*x + y*y - reach*reach)
            let root = sqrt(max(0, discriminant))
            let low = max(0, (-dot - root) / length), high = min(1, (-dot + root) / length)
            guard discriminant > 0, low < high else { append(a); append(b); continue }
            touched = true
            if low > 0 {
                append(a)
                append(CGPoint(x: a.x + low*dx, y: a.y + low*dy))
            }
            if !runs[runs.count - 1].isEmpty { runs.append([]) }
            if high < 1 {
                append(CGPoint(x: a.x + high*dx, y: a.y + high*dy))
                append(b)
            }
        }
        guard touched else { return [self] }
        return runs.filter { $0.count > 1 }.map { run in
            var copy = self
            copy.fields["points"] = run.map(Mark.point)
            let old = run[0].applying(transform), new = run[0].applying(copy.transform)
            copy.shift(old.x - new.x, old.y - new.y)
            return copy
        }
    }
}

enum EditorGeometry {
    @inline(never) static func area(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
    }

    static func snap(_ point: CGPoint, to bounds: [CGRect], tolerance: CGFloat) -> CGPoint {
        func closest(_ value: CGFloat, to guides: [CGFloat]) -> CGFloat {
            guard let guide = guides.min(by: { abs($0 - value) < abs($1 - value) }),
                  abs(guide - value) <= tolerance else { return value }
            return guide
        }
        return CGPoint(x: closest(point.x, to: bounds.flatMap { [$0.minX, $0.midX, $0.maxX] }),
                       y: closest(point.y, to: bounds.flatMap { [$0.minY, $0.midY, $0.maxY] }))
    }

    static func calloutRoute(tip: CGPoint, knee: CGPoint, box: CGRect) -> (join: CGPoint, knee: CGPoint) {
        func border(near point: CGPoint) -> CGPoint {
            let x = min(box.maxX, max(box.minX, point.x)), y = min(box.maxY, max(box.minY, point.y))
            let sides = [CGPoint(x: box.minX, y: y), CGPoint(x: box.maxX, y: y),
                         CGPoint(x: x, y: box.minY), CGPoint(x: x, y: box.maxY)]
            return sides.min { hypot($0.x - point.x, $0.y - point.y) < hypot($1.x - point.x, $1.y - point.y) }!
        }
        let interior = box.insetBy(dx: 0.01, dy: 0.01)
        var lower: CGFloat = 0, upper: CGFloat = 1
        for (origin, delta, minEdge, maxEdge) in [(tip.x, knee.x - tip.x, interior.minX, interior.maxX),
                                                  (tip.y, knee.y - tip.y, interior.minY, interior.maxY)] {
            if abs(delta) < 1e-9 {
                if origin < minEdge || origin > maxEdge { upper = -1; break }
            } else {
                let a = (minEdge - origin) / delta, b = (maxEdge - origin) / delta
                lower = max(lower, min(a, b))
                upper = min(upper, max(a, b))
            }
        }
        guard box.insetBy(dx: -0.01, dy: -0.01).contains(knee) || lower <= upper
                || hypot(knee.x - tip.x, knee.y - tip.y) < 2 else {
            return (border(near: knee), knee)
        }
        let join = border(near: tip)
        let dx = tip.x - join.x, dy = tip.y - join.y
        let distance = hypot(dx, dy)
        guard distance > 0.001 else { return (join, join) }
        let offset = distance >= 16 ? min(distance - 8, max(8, distance / 2)) : distance / 2
        return (join, CGPoint(x: join.x + dx * offset / distance, y: join.y + dy * offset / distance))
    }

    static func snapMove(_ delta: CGPoint, bounds: CGRect, to targets: [CGRect], tolerance: CGFloat)
        -> (delta: CGPoint, guides: (x: CGFloat?, y: CGFloat?)) {
        guard !bounds.isNull else { return (delta, (nil, nil)) }
        let boxes = targets.filter { !$0.isNull }
        func match(_ lines: [CGFloat], _ guides: [CGFloat], _ delta: CGFloat) -> (CGFloat, CGFloat?) {
            var best = tolerance
            var snapped = delta
            var guide: CGFloat?
            for line in lines {
                for next in guides {
                    let distance = abs(next - line - delta)
                    if distance <= best {
                        best = distance
                        snapped = next - line
                        guide = next
                    }
                }
            }
            return (snapped, guide)
        }
        let x = match([bounds.minX, bounds.midX, bounds.maxX], boxes.flatMap { [$0.minX, $0.midX, $0.maxX] }, delta.x)
        let y = match([bounds.minY, bounds.midY, bounds.maxY], boxes.flatMap { [$0.minY, $0.midY, $0.maxY] }, delta.y)
        return (CGPoint(x: x.0, y: y.0), (x.1, y.1))
    }

    static func stepLabel(_ value: Int, letters: Bool) -> String {
        guard letters, value > 0 else { return String(value) }
        var remainder = value
        var label = ""
        while remainder > 0 {
            remainder -= 1
            label.insert(Character(UnicodeScalar(65 + remainder % 26)!), at: label.startIndex)
            remainder /= 26
        }
        return label
    }
}

enum CanvasTransform {
    case rotation(CGFloat)
    case flip(horizontal: Bool)
    case resize(CGSize)

    func affine(in bounds: CGRect, at center: CGPoint) -> CGAffineTransform {
        let shift = CGAffineTransform(translationX: center.x, y: center.y)
        let transform: CGAffineTransform
        switch self {
        case let .rotation(angle): transform = shift.rotated(by: angle)
        case let .flip(horizontal): transform = shift.scaledBy(x: horizontal ? -1 : 1, y: horizontal ? 1 : -1)
        case let .resize(size): transform = shift.scaledBy(x: size.width / bounds.width, y: size.height / bounds.height)
        }
        return transform.translatedBy(x: -bounds.midX, y: -bounds.midY)
    }
}

extension Mark {
    mutating func reorient(_ edit: CanvasTransform, transform: CGAffineTransform) {
        guard !localBounds.isNull else { return }
        let center = CGPoint(x: localBounds.midX + dx, y: localBounds.midY + dy)
        let target = center.applying(transform)
        switch edit {
        case let .rotation(angle):
            fields["angle"] = SelectionFrame.wrap(number("angle") * .pi / 180 + angle) * 180 / .pi
        case let .flip(horizontal):
            if let m = fields["macLinearTransform"] as? [CGFloat], m.count == 4 {
                fields["macLinearTransform"] = horizontal
                    ? [-m[0], m[1], -m[2], m[3]]
                    : [m[0], -m[1], m[2], -m[3]]
            } else {
                let key = horizontal ? "macFlipX" : "macFlipY"
                fields[key] = !(fields[key] as? Bool ?? false)
            }
            fields["angle"] = -number("angle")
        case let .resize(size):
            scale(from: center, x: size.width, y: size.height)
        }
        let adjusted = CGPoint(x: localBounds.midX + dx, y: localBounds.midY + dy)
        shift(target.x - adjusted.x, target.y - adjusted.y)
    }
}

extension Project {
    mutating func transform(_ edit: CanvasTransform) throws {
        let original = sourceBounds
        let raw = original.applying(edit.affine(in: original, at: .zero))
        let width = raw.width.rounded(), height = raw.height.rounded()
        guard width > 0, height > 0, width <= 32_768, height <= 32_768,
              let cg = Images.context(Int(width), Int(height)) else {
            throw WinShotError.message("The new canvas size is out of range.")
        }
        let affine = edit.affine(in: original, at: CGPoint(x: width / 2, y: height / 2))
        cg.translateBy(x: 0, y: height)
        cg.scaleBy(x: 1, y: -1)
        cg.concatenate(affine)
        cg.translateBy(x: 0, y: original.height)
        cg.scaleBy(x: 1, y: -1)
        cg.interpolationQuality = .high
        cg.draw(source, in: original)
        guard let image = cg.makeImage() else { throw WinShotError.message("Could not transform the capture.") }
        source = image
        let markEdit: CanvasTransform
        if case .resize = edit { markEdit = .resize(CGSize(width: width / original.width, height: height / original.height)) }
        else { markEdit = edit }
        for index in marks.indices { marks[index].reorient(markEdit, transform: affine) }
    }
}

extension EditorGeometry {
    static func lassoPath(_ points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        if points.count >= 2 {
            path.addLines(between: points)
            path.closeSubpath()
        }
        return path
    }

    static func lassoCrosses(_ points: [CGPoint], zoom: CGFloat) -> Bool {
        guard let first = points.first,
              let turn = points.dropFirst().first(where: { abs($0.x - first.x) * zoom >= 5 }) else { return false }
        return turn.x < first.x
    }

    static func lassoHits(_ loop: CGPath, _ mark: Mark, crossing: Bool) -> Bool {
        guard loop.boundingBoxOfPath.intersects(mark.bounds) else { return false }
        let shape: CGPath
        if mark.kind == "ellipse", let rect = mark.rect {
            shape = CGPath(ellipseIn: rect, transform: nil)
        } else if mark.rect == nil, ["arrow", "curvedArrow", "line", "freehand", "highlighter", "polygon", "polyline"].contains(mark.kind),
                  let first = mark.points.first, let last = mark.points.last, mark.points.count > 1 {
            let path = CGMutablePath()
            if let control = mark.controlPoint {
                path.move(to: first)
                path.addCurve(to: last, control1: control, control2: control)
            } else { path.addLines(between: mark.points) }
            if mark.kind == "polygon" { path.closeSubpath() }
            shape = mark.kind == "polygon" ? path : path.copy(strokingWithWidth: max(1, mark.number("thickness", default: 4)),
                                                                lineCap: .round, lineJoin: .round, miterLimit: 1)
        } else {
            shape = CGPath(rect: mark.localBounds, transform: nil)
        }
        var transform = mark.transform
        guard let outline = shape.copy(using: &transform) else { return false }
        return crossing ? loop.intersects(outline, using: .winding) : outline.subtracting(loop, using: .winding).isEmpty
    }
}

struct PolylineSegment {
    var a, b, out, incoming: CGPoint

    func split(at t: CGFloat) -> (PolylineSegment, PolylineSegment) {
        func mix(_ p: CGPoint, _ q: CGPoint) -> CGPoint {
            CGPoint(x: p.x + (q.x - p.x) * t, y: p.y + (q.y - p.y) * t)
        }
        let first = mix(a, out), middle = mix(out, incoming), last = mix(incoming, b)
        let left = mix(first, middle), right = mix(middle, last)
        let center = mix(left, right)
        return (PolylineSegment(a: a, b: center, out: first, incoming: left),
                PolylineSegment(a: center, b: b, out: right, incoming: last))
    }
}
