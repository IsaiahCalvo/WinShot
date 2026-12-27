import AppKit

/// The eight box handles around a selection or crop, matching the Windows editor.
enum ResizeHandle: CaseIterable {
    case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left

    /// -1, 0 or 1: which side of the box this handle moves. Coordinates are top-down.
    var horizontal: CGFloat {
        switch self {
        case .topLeft, .left, .bottomLeft: -1
        case .topRight, .right, .bottomRight: 1
        case .top, .bottom: 0
        }
    }

    var vertical: CGFloat {
        switch self {
        case .topLeft, .top, .topRight: -1
        case .bottomLeft, .bottom, .bottomRight: 1
        case .left, .right: 0
        }
    }

    func point(in rect: CGRect) -> CGPoint {
        CGPoint(x: rect.midX + horizontal * rect.width / 2, y: rect.midY + vertical * rect.height / 2)
    }

    /// The point that stays still while this handle is dragged.
    func anchor(in rect: CGRect) -> CGPoint {
        CGPoint(x: rect.midX - horizontal * rect.width / 2, y: rect.midY - vertical * rect.height / 2)
    }

    static func hit(_ point: CGPoint, in rect: CGRect, tolerance: CGFloat) -> ResizeHandle? {
        guard !rect.isNull else { return nil }
        // As on Windows, the grab squares shrink on a small box so the picture stays clickable.
        let reach = min(tolerance, max(tolerance * 0.7, min(rect.width, rect.height) / 4))
        // Corners come first so they win on a very small box.
        let order: [ResizeHandle] = [.bottomRight, .topLeft, .topRight, .bottomLeft, .top, .right, .bottom, .left]
        return order.first {
            let handle = $0.point(in: rect)
            return hypot(point.x - handle.x, point.y - handle.y) <= reach
        }
    }

    /// Scale factors for a drag of this handle to `point`.
    func scale(of rect: CGRect, to point: CGPoint, keepRatio: Bool) -> CGSize {
        let anchor = anchor(in: rect), handle = self.point(in: rect)
        func factor(_ side: CGFloat, _ value: CGFloat, _ from: CGFloat, _ to: CGFloat) -> CGFloat {
            guard side != 0, abs(to - from) >= 1 else { return 1 }
            return max(0.03, (value - from) / (to - from))
        }
        var x = factor(horizontal, point.x, anchor.x, handle.x)
        var y = factor(vertical, point.y, anchor.y, handle.y)
        if keepRatio {
            let both = horizontal == 0 ? y : vertical == 0 ? x : min(x, y)
            x = both
            y = both
        }
        return CGSize(width: x, height: y)
    }

    var isCorner: Bool { horizontal != 0 && vertical != 0 }

    func rotated(by angle: CGFloat) -> Self {
        let handles = Self.allCases
        let sector = Int((SelectionFrame.wrap(angle) / (.pi / 4)).rounded())
        return handles[(handles.firstIndex(of: self)! + sector) % handles.count]
    }

    var cursor: NSCursor {
        let position: NSCursor.FrameResizePosition = switch self {
        case .topLeft: .topLeft
        case .top: .top
        case .topRight: .topRight
        case .right: .right
        case .bottomRight: .bottomRight
        case .bottom: .bottom
        case .bottomLeft: .bottomLeft
        case .left: .left
        }
        return .frameResize(position: position, directions: .all)
    }
}

/// A box in the selection's own axes, with a fixed world-space pivot.
struct SelectionFrame: Equatable {
    var rect: CGRect
    var pivot: CGPoint
    var angle: CGFloat
    var cloud = false

    var toWorld: CGAffineTransform {
        CGAffineTransform(translationX: pivot.x, y: pivot.y).rotated(by: angle)
    }

    static func wrap(_ angle: CGFloat) -> CGFloat {
        let remainder = angle.truncatingRemainder(dividingBy: 2 * .pi)
        return remainder < 0 ? remainder + 2 * .pi : remainder
    }

    static func gripScale(zoom: CGFloat) -> CGFloat { sqrt(min(1 / zoom, 3)) }

    func usesCloudEdgeDots(zoom: CGFloat) -> Bool {
        cloud && min(rect.width, rect.height) / sqrt(1 / zoom) < 47
    }

    func handles(zoom: CGFloat) -> [ResizeHandle] {
        let fit = min(rect.width, rect.height) / sqrt(1 / zoom)
        if cloud || fit >= 47 { return ResizeHandle.allCases }
        if fit >= 15 { return ResizeHandle.allCases.filter(\.isCorner) }
        return [.bottomRight]
    }

    func gripPoint(_ handle: ResizeHandle, zoom: CGFloat) -> CGPoint {
        let point = handle.point(in: rect)
        guard usesCloudEdgeDots(zoom: zoom), !handle.isCorner else { return point }
        let scale = Self.gripScale(zoom: zoom)
        let need = ((11 + 8) / 2 + 4) * scale
        let vertical = handle.vertical != 0
        let adjacent = (vertical ? rect.width : rect.height) / 2
        let opposite = vertical ? rect.height : rect.width
        let offset = max(sqrt(max(0, need * need - adjacent * adjacent)), (need - opposite) / 2, 0)
        return CGPoint(x: point.x + handle.horizontal * offset, y: point.y + handle.vertical * offset)
    }

    func gripSize(_ handle: ResizeHandle, zoom: CGFloat) -> CGSize {
        let base: CGSize
        if handle.isCorner {
            base = CGSize(width: 11, height: 11)
        } else if usesCloudEdgeDots(zoom: zoom) {
            base = CGSize(width: 8, height: 8)
        } else {
            base = handle.vertical == 0 ? CGSize(width: 8, height: 28) : CGSize(width: 28, height: 8)
        }
        let scale = Self.gripScale(zoom: zoom)
        return CGSize(width: base.width * scale, height: base.height * scale)
    }

    func hit(_ point: CGPoint, zoom: CGFloat) -> ResizeHandle? {
        let local = point.applying(toWorld.inverted())
        return handles(zoom: zoom).sorted { lhs, rhs in lhs.isCorner && !rhs.isCorner }.first { handle in
            let center = gripPoint(handle, zoom: zoom), size = gripSize(handle, zoom: zoom)
            return abs(local.x - center.x) <= max(size.width / 2, 7 / zoom)
                && abs(local.y - center.y) <= max(size.height / 2, 7 / zoom)
        }
    }

    func rotationGrip(below: Bool, zoom: CGFloat) -> (stem: CGPoint, center: CGPoint) {
        let side: ResizeHandle = below ? .bottom : .top
        let stem = gripPoint(side, zoom: zoom)
        let center = CGPoint(x: stem.x, y: stem.y + side.vertical * max(36, 36 / zoom))
        return (stem.applying(toWorld), center.applying(toWorld))
    }

    func snappedAngle(_ angle: CGFloat, shift: Bool, free: Bool) -> CGFloat {
        guard !free else { return Self.wrap(angle) }
        if shift {
            let increment = CGFloat.pi / 12
            return Self.wrap((angle / increment).rounded() * increment)
        }
        let increment = CGFloat.pi / 4
        let nearest = (angle / increment).rounded() * increment
        return Self.wrap(abs(nearest - angle) <= .pi / 60 + 1e-9 ? nearest : angle)
    }
}

struct SelectionResize {
    let frame: SelectionFrame
    let handle: ResizeHandle
    let press: CGPoint

    func edit(to pointer: CGPoint, symmetric: Bool, proportional: Bool, canFlip: Bool)
        -> (transform: CGAffineTransform, frame: SelectionFrame, scale: CGSize) {
        let inverse = frame.toWorld.inverted()
        let start = press.applying(inverse), end = pointer.applying(inverse)
        let grabbed = handle.point(in: frame.rect)
        let anchor = symmetric ? CGPoint(x: frame.rect.midX, y: frame.rect.midY) : handle.anchor(in: frame.rect)
        let deltaX = end.x - start.x, deltaY = end.y - start.y
        let width = grabbed.x - anchor.x, height = grabbed.y - anchor.y
        var x = handle.horizontal == 0 || abs(width) < 0.001 ? 1 : 1 + deltaX / width
        var y = handle.vertical == 0 || abs(height) < 0.001 ? 1 : 1 + deltaY / height
        if proportional {
            let magnitude = handle.horizontal == 0 ? abs(y) : handle.vertical == 0 ? abs(x) : (abs(x) + abs(y)) / 2
            x = x < 0 ? -magnitude : magnitude
            y = y < 0 ? -magnitude : magnitude
        }
        func clamped(_ value: CGFloat) -> CGFloat {
            if !canFlip { return max(0.1, value) }
            return value < 0 ? min(-0.01, value) : max(0.01, value)
        }
        x = clamped(x)
        y = clamped(y)
        let local = CGAffineTransform(translationX: anchor.x, y: anchor.y)
            .scaledBy(x: x, y: y).translatedBy(x: -anchor.x, y: -anchor.y)
        let transform = inverse.concatenating(local).concatenating(frame.toWorld)
        let rect = frame.rect.applying(local)
        let center = CGPoint(x: rect.midX, y: rect.midY)
        var resized = frame
        resized.pivot = center.applying(frame.toWorld)
        resized.rect = rect.offsetBy(dx: -center.x, dy: -center.y)
        return (transform, resized, CGSize(width: x, height: y))
    }
}

/// Keeps a crop box inside the image and on its chosen shape while it is adjusted.
enum CropGeometry {
    static func move(_ rect: CGRect, by delta: CGSize, in bounds: CGRect) -> CGRect {
        var moved = rect.offsetBy(dx: delta.width.rounded(), dy: delta.height.rounded())
        moved.origin.x = min(max(moved.minX, bounds.minX), max(bounds.minX, bounds.maxX - moved.width))
        moved.origin.y = min(max(moved.minY, bounds.minY), max(bounds.minY, bounds.maxY - moved.height))
        return moved
    }

    static func resize(_ rect: CGRect, handle: ResizeHandle, to point: CGPoint, ratio: Double?,
                       in bounds: CGRect) -> CGRect {
        let p = CGPoint(x: min(max(point.x.rounded(), bounds.minX), bounds.maxX),
                        y: min(max(point.y.rounded(), bounds.minY), bounds.maxY))
        let anchor = handle.anchor(in: rect)
        var minX = rect.minX, maxX = rect.maxX, minY = rect.minY, maxY = rect.maxY
        if handle.horizontal != 0 { minX = min(anchor.x, p.x); maxX = max(anchor.x, p.x) }
        if handle.vertical != 0 { minY = min(anchor.y, p.y); maxY = max(anchor.y, p.y) }
        var width = maxX - minX, height = maxY - minY
        guard let ratio, ratio > 0, ratio.isFinite else {
            return CGRect(x: minX, y: minY, width: width, height: height).integral
        }
        let shape = CGFloat(ratio)
        // Room between the anchor and the image edge on the side the handle points to.
        let roomWidth = handle.horizontal == 0
            ? 2 * min(rect.midX - bounds.minX, bounds.maxX - rect.midX)
            : p.x >= anchor.x ? bounds.maxX - anchor.x : anchor.x - bounds.minX
        let roomHeight = handle.vertical == 0
            ? 2 * min(rect.midY - bounds.minY, bounds.maxY - rect.midY)
            : p.y >= anchor.y ? bounds.maxY - anchor.y : anchor.y - bounds.minY
        if handle.vertical == 0 { height = width / shape }
        else if handle.horizontal == 0 { width = height * shape }
        else if width / max(1, height) > shape { height = width / shape }
        else { width = height * shape }
        let shrink = min(1, roomWidth / max(1, width), roomHeight / max(1, height))
        width = (width * shrink).rounded(.down)
        height = (height * shrink).rounded(.down)
        let x = handle.horizontal == 0 ? (rect.midX - width / 2).rounded() : p.x >= anchor.x ? anchor.x : anchor.x - width
        let y = handle.vertical == 0 ? (rect.midY - height / 2).rounded() : p.y >= anchor.y ? anchor.y : anchor.y - height
        return CGRect(x: x, y: y, width: width, height: height)
    }
}

/// Shift-drag rules shared by the drawing tools.
enum ShapeConstraint {
    static func square(from a: CGPoint, to b: CGPoint) -> CGPoint {
        let side = max(abs(b.x - a.x), abs(b.y - a.y))
        return CGPoint(x: a.x + (b.x < a.x ? -side : side), y: a.y + (b.y < a.y ? -side : side))
    }

    static func snapLine(from a: CGPoint, to b: CGPoint) -> CGPoint {
        let length = hypot(b.x - a.x, b.y - a.y)
        let step = CGFloat.pi / 4
        let angle = (atan2(b.y - a.y, b.x - a.x) / step).rounded() * step
        return CGPoint(x: a.x + cos(angle) * length, y: a.y + sin(angle) * length)
    }
}
