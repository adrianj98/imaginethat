import CoreGraphics

/// Maps a rectangle dragged on the viewer's stage to the part of the photo or
/// video frame under it, whatever the zoom.
public enum ViewerSelection {
    /// Where media of `mediaSize` is drawn on a stage of `stage`: fitted, then
    /// scaled about the stage centre and moved by the zoom's offset.
    public static func mediaRect(mediaSize: CGSize, stage: CGSize,
                                 scale: CGFloat = 1, offset: CGSize = .zero) -> CGRect {
        guard mediaSize.width > 0, mediaSize.height > 0, stage.width > 0, stage.height > 0 else { return .null }
        let fit = min(stage.width / mediaSize.width, stage.height / mediaSize.height)
        let w = mediaSize.width * fit * scale, h = mediaSize.height * fit * scale
        return CGRect(x: (stage.width - w) / 2 + offset.width,
                      y: (stage.height - h) / 2 + offset.height,
                      width: w, height: h)
    }

    /// The rectangle from `start` to `end`, kept inside `bounds`.
    public static func rect(from start: CGPoint, to end: CGPoint, within bounds: CGRect) -> CGRect {
        func clamp(_ p: CGPoint) -> CGPoint {
            CGPoint(x: min(max(p.x, bounds.minX), bounds.maxX), y: min(max(p.y, bounds.minY), bounds.maxY))
        }
        let a = clamp(start), b = clamp(end)
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
    }

    /// The selection as fractions (0...1, top-left origin) of the media under
    /// it; nil when it doesn't cover any of it.
    public static func fraction(of selection: CGRect, mediaRect: CGRect) -> CGRect? {
        let hit = selection.intersection(mediaRect)
        guard !hit.isNull, hit.width > 0, hit.height > 0 else { return nil }
        return CGRect(x: (hit.minX - mediaRect.minX) / mediaRect.width,
                      y: (hit.minY - mediaRect.minY) / mediaRect.height,
                      width: hit.width / mediaRect.width,
                      height: hit.height / mediaRect.height)
    }

    /// `fraction` in whole pixels of an image `width` × `height`, at least one
    /// pixel each way.
    public static func pixelRect(_ fraction: CGRect, width: Int, height: Int) -> CGRect {
        func span(_ lo: CGFloat, _ hi: CGFloat, _ size: Int) -> (CGFloat, CGFloat) {
            let n = CGFloat(size)
            let start = min(max((lo * n).rounded(), 0), n - 1)
            let end = min(max((hi * n).rounded(), start + 1), n)
            return (start, end - start)
        }
        let (x, w) = span(fraction.minX, fraction.maxX, width)
        let (y, h) = span(fraction.minY, fraction.maxY, height)
        return CGRect(x: x, y: y, width: w, height: h)
    }
}
