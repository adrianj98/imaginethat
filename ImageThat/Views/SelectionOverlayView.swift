import SwiftUI

/// Drag out a rectangle over the photo or video to copy just that part.
/// `selection` is fractions (0...1, top-left origin) of the media, so it
/// stays on the same part of the picture whatever the view's size.
struct SelectionOverlayView: View {
    @Binding var selection: CGRect?
    /// Where the media is drawn, in this view's points (can reach past it
    /// when zoomed).
    var mediaRect: CGRect
    /// The media's own pixel size, for the size readout.
    var pixelSize: CGSize

    var body: some View {
        GeometryReader { geo in
            let visible = mediaRect.intersection(CGRect(origin: .zero, size: geo.size))
            ZStack(alignment: .topLeading) {
                if let sel = selection.map(onScreen), !visible.isNull {
                    Path { p in
                        p.addRect(visible)
                        p.addRect(sel)
                    }
                    .fill(Color.black.opacity(0.55), style: FillStyle(eoFill: true))

                    Rectangle()
                        .stroke(Color.white, style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                        .frame(width: sel.width, height: sel.height)
                        .offset(x: sel.minX, y: sel.minY)

                    if let label = sizeLabel {
                        Text(label)
                            .font(.system(size: 11, weight: .medium))
                            .monospacedDigit()
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.black.opacity(0.7)))
                            .foregroundStyle(.white)
                            .fixedSize()
                            .offset(x: sel.minX, y: max(0, sel.minY - 24))
                    }
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { NSCursor.crosshair.push() } else { NSCursor.pop() }
            }
            .gesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { value in
                        guard !visible.isNull else { return }
                        let rect = ViewerSelection.rect(from: value.startLocation, to: value.location, within: visible)
                        if rect.width >= 3, rect.height >= 3 {
                            selection = ViewerSelection.fraction(of: rect, mediaRect: mediaRect)
                        }
                    }
                    .onEnded { value in
                        guard !visible.isNull else { return }
                        let rect = ViewerSelection.rect(from: value.startLocation, to: value.location, within: visible)
                        if rect.width < 3 || rect.height < 3 { selection = nil }
                    }
            )
            .onTapGesture { selection = nil }
            .accessibilityElement()
            .accessibilityLabel("Selection")
            .accessibilityValue(sizeLabel ?? "None, drag to select")
        }
    }

    private func onScreen(_ f: CGRect) -> CGRect {
        CGRect(x: mediaRect.minX + f.minX * mediaRect.width, y: mediaRect.minY + f.minY * mediaRect.height,
               width: f.width * mediaRect.width, height: f.height * mediaRect.height)
    }

    private var sizeLabel: String? {
        guard pixelSize.width > 0, pixelSize.height > 0, let f = selection else { return nil }
        let px = ViewerSelection.pixelRect(f, width: Int(pixelSize.width), height: Int(pixelSize.height))
        return "\(Int(px.width)) × \(Int(px.height))"
    }
}
