import SwiftUI

/// Crop frame drawn over the fitted image. Dragging sets `pipeline.cropRect`
/// as fractions of the image, so it holds whatever size the image is shown at.
/// A drag from an edge or corner of the frame resizes it, one from inside
/// moves it, and one from outside (or with no crop yet) draws a new frame.
struct CropOverlayView: View {
    /// What a drag does, decided where it starts.
    private enum Grab {
        case draw
        case move
        /// -1 = the left or top edge, 1 = the right or bottom one, 0 = neither.
        case resize(x: Int, y: Int)
    }

    /// The drag under way: what it does, and the frame it started from.
    @State private var grab: (kind: Grab, from: CGRect)?
    /// How near an edge a drag has to start to take hold of it.
    private let grip: CGFloat = 10

    @ObservedObject var pipeline: ImageEditingPipeline
    /// Pixel size of the image under the overlay (rotated, uncropped).
    var imageSize: CGSize
    /// Width / height to hold the selection to; nil = free.
    var aspect: CGFloat?
    /// Told about each new selection.
    var onSelect: ((CGRect) -> Void)? = nil

    var body: some View {
        GeometryReader { geo in
            let frame = fittedRect(in: geo.size)
            let selection = pipeline.cropRect.map { r in
                CGRect(x: frame.minX + r.minX * frame.width, y: frame.minY + r.minY * frame.height,
                       width: r.width * frame.width, height: r.height * frame.height)
            } ?? frame

            ZStack(alignment: .topLeading) {
                Path { p in
                    p.addRect(frame)
                    p.addRect(selection)
                }
                .fill(Color.black.opacity(0.55), style: FillStyle(eoFill: true))

                ZStack {
                    Rectangle().stroke(Color.white, lineWidth: 1.5)
                    thirds
                }
                .frame(width: selection.width, height: selection.height)
                .overlay(alignment: .topLeading) { corner(rotation: 0) }
                .overlay(alignment: .topTrailing) { corner(rotation: 90) }
                .overlay(alignment: .bottomTrailing) { corner(rotation: 180) }
                .overlay(alignment: .bottomLeading) { corner(rotation: 270) }
                .offset(x: selection.minX, y: selection.minY)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 4)
                    .onChanged { value in
                        let grab = self.grab ?? (kind: grabKind(at: value.startLocation, selection: selection, in: frame), from: selection)
                        self.grab = grab
                        drag(grab.kind, from: grab.from, value: value, in: frame)
                    }
                    .onEnded { _ in grab = nil }
            )
        }
    }

    private var thirds: some View {
        GeometryReader { g in
            Path { p in
                for i in 1...2 {
                    let x = g.size.width * CGFloat(i) / 3
                    let y = g.size.height * CGFloat(i) / 3
                    p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: g.size.height))
                    p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: g.size.width, y: y))
                }
            }
            .stroke(Color.white.opacity(0.45), lineWidth: 1)
        }
    }

    private func corner(rotation: Double) -> some View {
        Path { p in
            p.move(to: CGPoint(x: 0, y: 16)); p.addLine(to: .zero); p.addLine(to: CGPoint(x: 16, y: 0))
        }
        .stroke(Color.white, style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
        .frame(width: 16, height: 16)
        .rotationEffect(.degrees(rotation))
        .offset(x: rotation == 90 || rotation == 180 ? 3 : -3, y: rotation >= 180 ? 3 : -3)
    }

    private func fittedRect(in size: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return CGRect(origin: .zero, size: size) }
        let scale = min(size.width / imageSize.width, size.height / imageSize.height)
        let w = imageSize.width * scale, h = imageSize.height * scale
        return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
    }

    private func grabKind(at p: CGPoint, selection s: CGRect, in frame: CGRect) -> Grab {
        guard pipeline.cropRect != nil, s.insetBy(dx: -grip, dy: -grip).contains(p) else { return .draw }
        // A small frame keeps a middle to move it by.
        let gx = min(grip, s.width / 4), gy = min(grip, s.height / 4)
        let x = p.x <= s.minX + gx ? -1 : (p.x >= s.maxX - gx ? 1 : 0)
        let y = p.y <= s.minY + gy ? -1 : (p.y >= s.maxY - gy ? 1 : 0)
        if x == 0 && y == 0 {
            // A frame that takes in the whole picture has nowhere to move to: draw a new one.
            let whole = s.width >= frame.width - 1 && s.height >= frame.height - 1
            return whole ? .draw : .move
        }
        return .resize(x: x, y: y)
    }

    private func drag(_ kind: Grab, from s: CGRect, value: DragGesture.Value, in frame: CGRect) {
        let to = value.location
        switch kind {
        case .draw:
            select(from: value.startLocation, to: to, in: frame)
        case .move:
            let x = min(max(s.minX + value.translation.width, frame.minX), frame.maxX - s.width)
            let y = min(max(s.minY + value.translation.height, frame.minY), frame.maxY - s.height)
            set(CGRect(x: x, y: y, width: s.width, height: s.height), in: frame)
        case .resize(let x, let y) where x != 0 && y != 0:
            // A corner: the opposite corner stays where it is.
            select(from: CGPoint(x: x < 0 ? s.maxX : s.minX, y: y < 0 ? s.maxY : s.minY), to: to, in: frame)
        case .resize(let x, let y):
            guard let aspect, aspect > 0 else {
                // One edge: the opposite edge stays, the other two don't move.
                let from = CGPoint(x: x < 0 ? s.maxX : s.minX, y: y < 0 ? s.maxY : s.minY)
                select(from: from, to: CGPoint(x: x != 0 ? to.x : s.maxX, y: y != 0 ? to.y : s.maxY), in: frame, free: true)
                return
            }
            // One edge with a fixed shape: the frame grows about its middle the other way.
            let clamped = CGPoint(x: min(max(to.x, frame.minX), frame.maxX), y: min(max(to.y, frame.minY), frame.maxY))
            if x != 0 {
                let anchor = x < 0 ? s.maxX : s.minX
                let room = 2 * min(s.midY - frame.minY, frame.maxY - s.midY)
                let w = min(abs(clamped.x - anchor), room * aspect)
                let h = w / aspect
                set(CGRect(x: clamped.x < anchor ? anchor - w : anchor, y: s.midY - h / 2, width: w, height: h), in: frame)
            } else {
                let anchor = y < 0 ? s.maxY : s.minY
                let room = 2 * min(s.midX - frame.minX, frame.maxX - s.midX)
                let h = min(abs(clamped.y - anchor), room / aspect)
                let w = h * aspect
                set(CGRect(x: s.midX - w / 2, y: clamped.y < anchor ? anchor - h : anchor, width: w, height: h), in: frame)
            }
        }
    }

    private func select(from start: CGPoint, to end: CGPoint, in frame: CGRect, free: Bool = false) {
        let a = CGPoint(x: min(max(start.x, frame.minX), frame.maxX), y: min(max(start.y, frame.minY), frame.maxY))
        var w = min(max(end.x, frame.minX), frame.maxX) - a.x
        var h = min(max(end.y, frame.minY), frame.maxY) - a.y
        if !free, let aspect, aspect > 0 {
            // Hold the ratio, then shrink both sides until it fits the image.
            h = abs(w) / aspect * (h < 0 ? -1 : 1)
            let roomX = w < 0 ? a.x - frame.minX : frame.maxX - a.x
            let roomY = h < 0 ? a.y - frame.minY : frame.maxY - a.y
            let shrink = min(1, roomX / max(abs(w), 1), roomY / max(abs(h), 1))
            w *= shrink
            h *= shrink
        }
        set(CGRect(x: a.x, y: a.y, width: w, height: h).standardized, in: frame)
    }

    /// Makes `rect`, in the overlay's points, the crop.
    private func set(_ rect: CGRect, in frame: CGRect) {
        guard rect.width > 4, rect.height > 4 else { return }
        let crop = CGRect(x: (rect.minX - frame.minX) / frame.width,
                          y: (rect.minY - frame.minY) / frame.height,
                          width: rect.width / frame.width,
                          height: rect.height / frame.height)
        pipeline.cropRect = crop
        onSelect?(crop)
    }
}
