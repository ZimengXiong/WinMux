import CoreGraphics

struct WindowIntentZone: Identifiable {
    var id: WindowDropZone { zone }
    let zone: WindowDropZone
    let frame: Rect
}

enum WindowIntentZoneBuilder {
    static let maxOverlaySize = CGSize(width: 640, height: 480)

    static func overlayFrame(in frame: Rect) -> Rect {
        let width = min(frame.width, maxOverlaySize.width)
        let height = min(frame.height, maxOverlaySize.height)
        return Rect(
            topLeftX: frame.minX + (frame.width - width) / 2,
            topLeftY: frame.minY + (frame.height - height) / 2,
            width: width,
            height: height,
        )
    }

    static func zones(in targetFrame: Rect) -> [WindowIntentZone] {
        let frame = overlayFrame(in: targetFrame)
        guard frame.width > 0, frame.height > 0 else { return [] }

        let tabHeight = min(max(frame.height * 0.18, 32), frame.height / 3)
        let body = Rect(
            topLeftX: frame.minX,
            topLeftY: frame.minY + tabHeight,
            width: frame.width,
            height: max(frame.height - tabHeight, 0),
        )
        guard body.width > 0, body.height > 0 else {
            return [WindowIntentZone(zone: .tab, frame: frame)]
        }

        let columnWidth = body.width / 3
        let rowHeight = body.height / 3
        return [
            WindowIntentZone(zone: .tab, frame: Rect(topLeftX: frame.minX, topLeftY: frame.minY, width: frame.width, height: tabHeight)),
            WindowIntentZone(zone: .left, frame: Rect(topLeftX: body.minX, topLeftY: body.minY, width: columnWidth, height: body.height)),
            WindowIntentZone(zone: .right, frame: Rect(topLeftX: body.maxX - columnWidth, topLeftY: body.minY, width: columnWidth, height: body.height)),
            WindowIntentZone(zone: .top, frame: Rect(topLeftX: body.minX + columnWidth, topLeftY: body.minY, width: columnWidth, height: rowHeight)),
            WindowIntentZone(zone: .middle, frame: Rect(topLeftX: body.minX + columnWidth, topLeftY: body.minY + rowHeight, width: columnWidth, height: rowHeight)),
            WindowIntentZone(zone: .bottom, frame: Rect(topLeftX: body.minX + columnWidth, topLeftY: body.maxY - rowHeight, width: columnWidth, height: rowHeight)),
        ].filter { $0.frame.width > 0 && $0.frame.height > 0 }
    }

    static func zone(at point: CGPoint, in frame: Rect) -> WindowDropZone? {
        guard frame.contains(point) else { return nil }
        let candidates = zones(in: frame)
        let hit = candidates.reversed().first { $0.frame.contains(point) }
            ?? candidates.min { $0.frame.squaredDistance(to: point) < $1.frame.squaredDistance(to: point) }
        return hit?.zone
    }
}

extension Rect {
    fileprivate func squaredDistance(to point: CGPoint) -> CGFloat {
        let dx = max(minX - point.x, 0, point.x - maxX)
        let dy = max(minY - point.y, 0, point.y - maxY)
        return dx * dx + dy * dy
    }
}
