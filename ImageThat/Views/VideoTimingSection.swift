import SwiftUI
import AVFoundation

/// The playhead of the video on screen, for the edit panel. Kept apart from
/// the viewer so its frequent ticks redraw only what shows them.
public final class VideoClock: ObservableObject {
    @Published public internal(set) var time: Double = 0
    @Published public internal(set) var duration: Double = 0
    @Published public internal(set) var isPlaying = false
    weak var player: AVPlayer?

    public func seek(to seconds: Double) {
        let t = min(max(seconds, 0), max(duration, 0))
        player?.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        time = t
    }

    public func pause() { player?.pause() }

    /// Plays from the playhead, or from the start when it is at the end.
    public func togglePlay() {
        guard let player else { return }
        if player.rate != 0 {
            player.pause()
        } else {
            if duration > 0, now >= duration - 0.1 { seek(to: 0) }
            player.play()
        }
        isPlaying = player.rate != 0
    }

    /// Where the player really is, between ticks.
    public var now: Double { player?.currentTime().seconds.nonNaN ?? time }
}

extension Double {
    var nonNaN: Double? { isFinite ? self : nil }
}

/// Trim and crop keyframes for a video, in the Crop panel.
struct VideoTimingSection: View {
    @ObservedObject var pipeline: ImageEditingPipeline
    @ObservedObject var clock: VideoClock

    private var keys: [CropKey] { pipeline.cropKeys ?? [] }
    private var keyHere: Bool { keys.contains { abs($0.time - clock.time) < 0.05 } }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeading(title: "Trim")
                HStack(spacing: 8) {
                    Button { setStart() } label: { Label("Start Here", systemImage: "arrow.right.to.line").frame(maxWidth: .infinity) }
                    Button { setEnd() } label: { Label("End Here", systemImage: "arrow.left.to.line").frame(maxWidth: .infinity) }
                }
                .buttonStyle(PillButtonStyle(dark: true, height: 32))
                HStack {
                    Text("\(Self.format(pipeline.trimStart ?? 0)) – \(Self.format(pipeline.trimEnd ?? clock.duration))")
                        .monospacedDigit()
                        .foregroundStyle(Color.white.opacity(0.8))
                    Spacer()
                    if pipeline.trimStart != nil || pipeline.trimEnd != nil {
                        Button("Clear") { pipeline.trimStart = nil; pipeline.trimEnd = nil }
                            .buttonStyle(.plain)
                            .foregroundStyle(Glass.label)
                    }
                }
                .font(.system(size: 12))
            }

            VStack(alignment: .leading, spacing: 10) {
                SectionHeading(title: "Keyframes")
                timeline
                // The crop box covers the video, so playing it is here.
                Button { clock.togglePlay() } label: {
                    Label(clock.isPlaying ? "Pause" : "Play", systemImage: clock.isPlaying ? "pause.fill" : "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(PillButtonStyle(dark: true, height: 32))
                .help("Play the video; the crop box follows its keyframes")
                HStack(spacing: 8) {
                    Button { jump(-1) } label: { Image(systemName: "chevron.left").frame(maxWidth: .infinity) }
                        .disabled(!keys.contains { $0.time < clock.time - 0.05 })
                        .help("Previous keyframe")
                    Button { addKey() } label: { Image(systemName: "plus").frame(maxWidth: .infinity) }
                        .disabled(keyHere)
                        .help("Keyframe the crop at the playhead")
                    Button { pipeline.removeCropKey(near: clock.time) } label: { Image(systemName: "minus").frame(maxWidth: .infinity) }
                        .disabled(!keyHere)
                        .help("Remove the keyframe at the playhead")
                    Button { jump(1) } label: { Image(systemName: "chevron.right").frame(maxWidth: .infinity) }
                        .disabled(!keys.contains { $0.time > clock.time + 0.05 })
                        .help("Next keyframe")
                }
                .buttonStyle(PillButtonStyle(dark: true, height: 32))
                Text(keys.isEmpty
                     ? "Add a keyframe to animate the crop. Then move the playhead and drag a new crop: each one becomes a keyframe, and playback pans and zooms between them."
                     : "Move the playhead and drag a crop to add or change a keyframe. Every keyframe keeps the first one's shape.")
                    .font(.system(size: 11))
                    .foregroundStyle(Glass.label)
                    .fixedSize(horizontal: false, vertical: true)
                if !keys.isEmpty {
                    Button("Remove All Keyframes") {
                        pipeline.cropRect = pipeline.recipe.crop(at: clock.now)
                        pipeline.cropKeys = nil
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(Glass.label)
                }
            }
        }
        // While keyframed, the crop on screen follows the playhead.
        .onChange(of: clock.time) { _, t in follow(t) }
        .onChange(of: pipeline.cropKeys) { _, _ in follow(clock.time) }
    }

    /// The whole video: the trimmed-off parts dimmed, keyframes as diamonds
    /// (click to go there), the playhead as a line. Click elsewhere to seek.
    private var timeline: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let d = max(clock.duration, 0.001)
            let x = { (t: Double) -> CGFloat in CGFloat(min(max(t / d, 0), 1)) * w }
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.12)).frame(height: 6)
                Rectangle().fill(Color.yellow.opacity(0.55))
                    .frame(width: max(1, x(pipeline.trimEnd ?? d) - x(pipeline.trimStart ?? 0)), height: 6)
                    .offset(x: x(pipeline.trimStart ?? 0))
                Rectangle().fill(Color.white).frame(width: 2, height: 22).offset(x: x(clock.time) - 1)
                ForEach(Array(keys.enumerated()), id: \.offset) { _, key in
                    Button { clock.pause(); clock.seek(to: key.time) } label: {
                        Image(systemName: "diamond.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(abs(key.time - clock.time) < 0.05 ? Color.yellow : Color.white)
                            .frame(width: 16, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .offset(x: x(key.time) - 8)
                    .help("Keyframe at \(Self.format(key.time))")
                }
            }
            .frame(height: 22)
            .contentShape(Rectangle())
            .onTapGesture { p in clock.seek(to: Double(p.x / max(w, 1)) * d) }
        }
        .frame(height: 22)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Video timeline with \(keys.count) keyframes")
    }

    private func follow(_ t: Double) {
        guard pipeline.cropKeys != nil else { return }
        let r = pipeline.recipe.crop(at: t)
        if r != pipeline.cropRect { pipeline.cropRect = r }
    }

    private func addKey() {
        clock.pause()
        pipeline.setCropKey(at: clock.now, pipeline.cropRect ?? CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    private func jump(_ direction: Int) {
        let t = clock.time
        let target = direction < 0 ? keys.last { $0.time < t - 0.05 } : keys.first { $0.time > t + 0.05 }
        guard let target else { return }
        clock.pause()
        clock.seek(to: target.time)
    }

    private func setStart() {
        let t = clock.now
        pipeline.trimStart = t < 0.05 ? nil : t
        if let end = pipeline.trimEnd, end <= t + 0.1 { pipeline.trimEnd = nil }
    }

    private func setEnd() {
        let t = clock.now
        pipeline.trimEnd = t > clock.duration - 0.05 ? nil : t
        if let start = pipeline.trimStart, start >= t - 0.1 { pipeline.trimStart = nil }
    }

    static func format(_ seconds: Double) -> String {
        let s = max(0, seconds.isFinite ? seconds : 0)
        return String(format: "%d:%04.1f", Int(s) / 60, s.truncatingRemainder(dividingBy: 60))
    }
}
