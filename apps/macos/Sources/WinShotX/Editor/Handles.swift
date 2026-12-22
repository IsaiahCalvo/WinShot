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
