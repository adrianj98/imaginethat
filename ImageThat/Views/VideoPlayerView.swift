import SwiftUI
import AVKit

public struct VideoPlayerView: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject private var shortcuts = ShortcutManager.shared
    public let item: MediaItem
    /// Zoom of the picture only; the transport bar is not scaled.
    public var zoomScale: CGFloat
    public var zoomOffset: CGSize
    /// Told about the player so the viewer can copy the frame on screen.
    public var frameGrabber: VideoFrameGrabber?
    /// Rotation and crop to play with; the file is untouched.
    public var edit: EditRecipe?
    /// The video's upright size, needed to place a rotation or crop.
    public var videoSize: CGSize = .zero
    /// Drawn over the picture but under the transport bar (the crop frame),
    /// so the bar's buttons and scrubber still take clicks.
    public var overlay: AnyView? = nil
    @State private var player: AVPlayer?
    /// `player`'s periodic time observer, removed when the player goes.
    @State private var timeObserver: Any?
    @State private var showControls = true
    @State private var hideTask: Task<Void, Never>?
    @State private var currentTime: Double = 0
    @State private var duration: Double = 0
    @State private var cachedRanges: [ClosedRange<Double>] = []
    @State private var bufferedRanges: [ClosedRange<Double>] = []
    @State private var cacheTask: Task<Void, Never>?
    /// Stores the rest of the open video in the network cache.
    @State private var cacheAheadTask: Task<Void, Never>?
    /// The player is stalled waiting for data (shown after a short delay so
    /// quick seeks don't flash the spinner).
    @State private var isBuffering = false
    @State private var bufferingTask: Task<Void, Never>?
    /// Seconds loaded past the playhead, or nil before anything is loaded.
    @State private var bufferedAhead: Double?
    /// Whether the next item has been handed to `AppState.prefetch` yet.
    @State private var prefetchedNext = false

    public init(item: MediaItem, zoomScale: CGFloat = 1, zoomOffset: CGSize = .zero,
                frameGrabber: VideoFrameGrabber? = nil, edit: EditRecipe? = nil, videoSize: CGSize = .zero,
                overlay: AnyView? = nil) {
        self.item = item
        self.overlay = overlay
        self.edit = edit
        self.videoSize = videoSize
        self.zoomScale = zoomScale
        self.zoomOffset = zoomOffset
        self.frameGrabber = frameGrabber
    }

    public var body: some View {
        Group {
            if let player {
                ZStack(alignment: .bottom) {
                    // Not hit-testable, so pinch, drag, double-click and
                    // scroll reach the viewer's stage behind it.
                    VideoPlayerRepresentable(player: player, zoomScale: zoomScale, zoomOffset: zoomOffset,
                                             edit: edit, videoSize: videoSize)
                        // A new layer for each player: one handed a second
                        // player plays it but may never draw its picture.
                        .id(ObjectIdentifier(player))
                        .allowsHitTesting(false)

                    // Mouse tracking overlay for more reliable detection
                    MouseTrackingView(
                        onMouseMoved: {
                            showControls = true
                            resetHideTimer()
                        },
                        onMouseExited: {
                            scheduleHide()
                        }
                    )
                    .allowsHitTesting(false)

                    if let overlay { overlay }

                    if isBuffering {
                        BufferingBadge()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .allowsHitTesting(false)
                            .transition(.opacity)
                    }

                    // Transport bar
                    TransportBarView(player: player, currentTime: $currentTime, duration: $duration,
                                     playRange: playRange,
                                     cached: cachedRanges, buffered: bufferedRanges,
                                     isBuffering: isBuffering, bufferedAhead: bufferedAhead,
                                     willSeek: { frameGrabber?.clock.expectSeek(to: $0) })
                        .opacity(showControls ? 1 : 0)
                        .animation(.easeOut(duration: 0.25), value: showControls)
                }
                .animation(.easeOut(duration: 0.2), value: isBuffering)
                .onReceive(player.publisher(for: \.timeControlStatus).receive(on: RunLoop.main)) { status in
                    updateBuffering(status == .waitingToPlayAtSpecifiedRate)
                }
                .onReceive(player.publisher(for: \.currentItem?.loadedTimeRanges).receive(on: RunLoop.main)) { _ in
                    updateLoadedRanges(player)
                }
            } else {
                ProgressView()
                    .progressViewStyle(.circular)
            }
        }
        .onAppear {
            loadVideo()
        }
        .onDisappear {
            closePlayer()
            hideTask?.cancel()
            cacheTask?.cancel()
            cacheAheadTask?.cancel()
            bufferingTask?.cancel()
        }
        .onChange(of: edit) { _, _ in applyTrim(seekToStart: false) }
        .onChange(of: item) { _, newItem in
            closePlayer()
            hideTask?.cancel()
            cacheAheadTask?.cancel()
            currentTime = 0
            duration = 0
            cachedRanges = []
            bufferedRanges = []
            bufferedAhead = nil
            prefetchedNext = false
            updateBuffering(false)
            loadVideo()
        }
        .focusable()
        .focusEffectDisabled()
        .onKeyPress(phases: .down) { keyPress in
            if shortcuts.matches(keyPress, action: .togglePlayPause) {
                togglePlayPause()
                return .handled
            }
            return .ignored
        }
    }

    private func loadVideo() {
        guard let source = appState.source(for: item) else { return }

        do {
            let avPlayer = try AVPlayer(playerItem: source.createPlayerItem(for: item))
            setupTimeObserver(for: avPlayer)
            frameGrabber?.attach(avPlayer)
            self.player = avPlayer
            applyTrim(seekToStart: true)
            avPlayer.play()
            watchCache(source: source)
            cacheAhead(source: source)
            prefetchNextIfReady()
        } catch {
            self.player = nil
        }
    }

    /// The part of the video that plays, when trimmed.
    private var playRange: ClosedRange<Double>? {
        guard let edit, edit.trimStart != nil || edit.trimEnd != nil else { return nil }
        let start = edit.trimStart ?? 0
        return start...max(start, edit.trimEnd ?? .greatestFiniteMagnitude)
    }

    /// Stops at the trim's end, and starts at its start.
    private func applyTrim(seekToStart: Bool) {
        guard let player, let item = player.currentItem else { return }
        item.forwardPlaybackEndTime = edit?.trimEnd.map { CMTime(seconds: $0, preferredTimescale: 600) } ?? .invalid
        if let start = edit?.trimStart, seekToStart || player.currentTime().seconds < start {
            player.seek(to: CMTime(seconds: start, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
    }

    /// Lets go of the player and its item. The item has to go explicitly: its
    /// loader downloads to the end of the file for as long as the item lives,
    /// and the observer's closure keeps the player, so videos left behind
    /// would take the bandwidth from the one on screen, which stays black.
    private func closePlayer() {
        frameGrabber?.detach()
        guard let player else { return }
        player.pause()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        player.replaceCurrentItem(with: nil)
        self.player = nil
    }

    private func setupTimeObserver(for player: AVPlayer) {
        let interval = CMTime(seconds: 0.5, preferredTimescale: 1000)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak player] time in
            guard let player = player else { return }
            self.currentTime = time.seconds
            if let item = player.currentItem {
                let duration = item.duration.seconds
                if !duration.isNaN && !duration.isInfinite && self.duration != duration {
                    self.duration = duration
                }
            }
            self.updateLoadedRanges(player)
        }
    }

    /// Recomputes the loaded strip and how far ahead of the playhead it reaches.
    private func updateLoadedRanges(_ player: AVPlayer) {
        guard let item = player.currentItem else { return }
        let duration = item.duration.seconds
        let now = player.currentTime().seconds
        let ranges = item.loadedTimeRanges.map { $0.timeRangeValue }
        if duration.isFinite, duration > 0 {
            bufferedRanges = ranges.map { r in
                let start = max(0, r.start.seconds / duration)
                return start...min(1, max(start, (r.start.seconds + r.duration.seconds) / duration))
            }
        }
        if let r = ranges.first(where: { $0.start.seconds <= now + 0.5 && now < $0.end.seconds }) {
            bufferedAhead = max(0, r.end.seconds - now)
        } else {
            bufferedAhead = ranges.isEmpty ? nil : 0
        }
        prefetchNextIfReady()
    }

    /// Prebuffer the next item. A next image is small, so it starts at once;
    /// a next video waits until this one is 15 s ahead (or is fully
    /// loaded) so the two don't fight over the network.
    private func prefetchNextIfReady() {
        guard !prefetchedNext, let next = appState.nextItem else { return }
        if next.mediaType == .video {
            guard playbackIsAhead else { return }
        }
        prefetchedNext = true
        appState.prefetch(next)
    }

    /// Playback has 15 s in hand (or the rest of the video), so other reads
    /// may use the network.
    private var playbackIsAhead: Bool {
        guard let ahead = bufferedAhead else { return false }
        return ahead >= 15 || (duration > 0 && currentTime + ahead >= duration - 0.5)
    }

    /// Stores the video from the playhead to its end while it is open, one
    /// piece at a time, waiting whenever playback needs the network.
    private func cacheAhead(source: any MediaSource) {
        cacheAheadTask?.cancel()
        let item = self.item
        cacheAheadTask = Task {
            while !Task.isCancelled {
                guard playbackIsAhead, duration > 0 else {
                    try? await Task.sleep(for: .seconds(1))
                    continue
                }
                let ranges = await source.cachedRanges(for: item)
                guard let gap = CacheAhead.nextGap(in: ranges, from: currentTime / duration) else {
                    // Held to the end; a seek back may open a gap again.
                    try? await Task.sleep(for: .seconds(2))
                    continue
                }
                do {
                    let size = try await source.fileSize(for: item)
                    guard !Task.isCancelled, CacheAhead.hasRoom(fileSize: size) else { return }
                    guard try await source.cachePiece(of: item, at: gap) else { return }
                } catch {
                    try? await Task.sleep(for: .seconds(5))
                }
            }
        }
    }

    private func updateBuffering(_ waiting: Bool) {
        bufferingTask?.cancel()
        guard waiting else {
            isBuffering = false
            return
        }
        bufferingTask = Task {
            try? await Task.sleep(for: .milliseconds(300))
            if !Task.isCancelled { isBuffering = true }
        }
    }

    /// Refreshes the on-disk cache ranges while the video is open: they grow
    /// as playback and seeks fetch new windows.
    private func watchCache(source: any MediaSource) {
        cacheTask?.cancel()
        let item = self.item
        cacheTask = Task {
            while !Task.isCancelled {
                let ranges = await source.cachedRanges(for: item)
                if Task.isCancelled { return }
                cachedRanges = ranges
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func resetHideTimer() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000) // 3 seconds
            if !Task.isCancelled {
                showControls = false
            }
        }
    }

    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000) // 3 seconds
            if !Task.isCancelled {
                showControls = false
            }
        }
    }

    private func togglePlayPause() {
        guard let player else { return }
        if player.rate > 0 {
            player.pause()
        } else {
            player.play()
        }
    }
}

/// Centered spinner over the video while playback is stalled for data.
private struct BufferingBadge: View {
    var body: some View {
        VStack(spacing: 8) {
            ProgressView()
                .progressViewStyle(.circular)
                .controlSize(.regular)
                .tint(.white)
            Text("Buffering…")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.85))
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .glassCard(dark: true, radius: 16)
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Buffering")
    }
}

public struct VideoPlayerRepresentable: NSViewRepresentable {
    public let player: AVPlayer
    public var zoomScale: CGFloat
    public var zoomOffset: CGSize
    public var edit: EditRecipe?
    public var videoSize: CGSize

    public init(player: AVPlayer, zoomScale: CGFloat = 1, zoomOffset: CGSize = .zero,
                edit: EditRecipe? = nil, videoSize: CGSize = .zero) {
        self.player = player
        self.edit = edit
        self.videoSize = videoSize
        self.zoomScale = zoomScale
        self.zoomOffset = zoomOffset
    }

    public func makeNSView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        view.player = player
        view.setEdit(edit, videoSize: videoSize)
        view.setZoom(scale: zoomScale, offset: zoomOffset)
        return view
    }

    public func updateNSView(_ nsView: PlayerLayerView, context: Context) {
        nsView.player = player
        nsView.setEdit(edit, videoSize: videoSize)
        nsView.setZoom(scale: zoomScale, offset: zoomOffset)
    }
}

/// `AVPlayerLayer` host that uses the standard window background color outside the
/// video frame, instead of `AVPlayerView`'s opaque black letterbox.
public final class PlayerLayerView: NSView {
    private let playerLayer = AVPlayerLayer()
    /// Holds the player layer and cuts it to the crop; zoom moves it.
    private let clip = CALayer()
    private var edit: EditRecipe?
    private var videoSize: CGSize = .zero

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError() }

    private func configure() {
        wantsLayer = true
        let host = CALayer()
        host.backgroundColor = nil
        host.isOpaque = false
        host.masksToBounds = true // a zoomed picture stays inside the stage
        layer = host
        playerLayer.videoGravity = .resizeAspect
        playerLayer.backgroundColor = nil
        playerLayer.isOpaque = false
        clip.masksToBounds = true
        clip.addSublayer(playerLayer)
        host.addSublayer(clip)
    }

    public override var isOpaque: Bool { false }

    /// Clicks, drags and scrolling pass through to the viewer's stage, which
    /// owns zoom and pan; this view has no controls of its own.
    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    public var player: AVPlayer? {
        get { playerLayer.player }
        set { playerLayer.player = newValue }
    }

    private var zoomScale: CGFloat = 1
    private var zoomOffset: CGSize = .zero

    /// Zooms and pans the picture inside this view. `offset` is in SwiftUI
    /// terms: positive height moves the picture down.
    public func setZoom(scale: CGFloat, offset: CGSize) {
        guard scale != zoomScale || offset != zoomOffset else { return }
        zoomScale = scale
        zoomOffset = offset
        applyZoom()
    }

    private func applyZoom() {
        CATransaction.begin()
        CATransaction.setDisableActions(true) // follow the fingers, no lag
        // The layer's y axis points up, the offset's points down.
        clip.setAffineTransform(
            CGAffineTransform(translationX: zoomOffset.width, y: -zoomOffset.height)
                .scaledBy(x: zoomScale, y: zoomScale))
        CATransaction.commit()
    }

    public override func layout() {
        super.layout()
        // `frame` is undefined under a transform; set it at identity.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        clip.setAffineTransform(.identity)
        playerLayer.setAffineTransform(.identity)
        place()
        CATransaction.commit()
        applyZoom()
    }

    public func setEdit(_ edit: EditRecipe?, videoSize: CGSize) {
        var shape = edit?.geometry
        shape?.trimStart = nil
        shape?.trimEnd = nil
        let edit = shape.flatMap { $0.isIdentity ? nil : $0 }
        guard edit != self.edit || videoSize != self.videoSize else { return }
        self.edit = edit
        self.videoSize = videoSize
        needsLayout = true
        updateDisplayLink()
    }

    private var displayLink: CADisplayLink?

    /// A keyframed crop moves with the video, redrawn every screen frame.
    private func updateDisplayLink() {
        let animated = (edit?.cropKeys?.count ?? 0) > 1 && window != nil
        if animated, displayLink == nil {
            let link = displayLink(target: self, selector: #selector(tick))
            link.add(to: .main, forMode: .common)
            displayLink = link
        } else if !animated {
            displayLink?.invalidate()
            displayLink = nil
        }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateDisplayLink()
    }

    @objc private func tick() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        place()
        CATransaction.commit()
    }

    /// Fits the cropped, rotated picture into the view: `clip` is the part
    /// kept, and the video is turned and moved inside it.
    private func place() {
        guard let edit, videoSize.width > 0, videoSize.height > 0, bounds.width > 0, bounds.height > 0 else {
            clip.frame = bounds
            playerLayer.frame = clip.bounds
            return
        }
        let turned = edit.rotation % 180 == 0 ? videoSize : CGSize(width: videoSize.height, height: videoSize.width)
        let time = player?.currentTime().seconds.nonNaN ?? 0
        let crop = edit.crop(at: time) ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        let kept = CGSize(width: turned.width * crop.width, height: turned.height * crop.height)
        let scale = min(bounds.width / kept.width, bounds.height / kept.height)
        clip.bounds = CGRect(x: 0, y: 0, width: kept.width * scale, height: kept.height * scale)
        clip.position = CGPoint(x: bounds.midX, y: bounds.midY)
        // Where the crop's centre is from the turned picture's centre (y down).
        let dx = (crop.midX - 0.5) * turned.width * scale
        let dy = (crop.midY - 0.5) * turned.height * scale
        playerLayer.bounds = CGRect(x: 0, y: 0, width: videoSize.width * scale, height: videoSize.height * scale)
        playerLayer.position = CGPoint(x: clip.bounds.midX - dx, y: clip.bounds.midY + dy)
        // Clockwise on screen; the layer's y axis points up.
        playerLayer.setAffineTransform(CGAffineTransform(rotationAngle: -CGFloat(edit.rotation) * .pi / 180))
    }
}

struct MouseTrackingView: NSViewRepresentable {
    var onMouseMoved: () -> Void
    var onMouseExited: () -> Void

    func makeNSView(context: Context) -> NSView {
        let view = TrackingView(onMouseMoved: onMouseMoved, onMouseExited: onMouseExited)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

class TrackingView: NSView {
    var onMouseMoved: () -> Void
    var onMouseExited: () -> Void
    var trackingArea: NSTrackingArea?

    init(onMouseMoved: @escaping () -> Void, onMouseExited: @escaping () -> Void) {
        self.onMouseMoved = onMouseMoved
        self.onMouseExited = onMouseExited
        super.init(frame: .zero)
        setupTracking()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupTracking() {
        let trackingArea = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .inVisibleRect, .activeInKeyWindow],
            owner: self,
            userInfo: nil
        )
        self.trackingArea = trackingArea
        addTrackingArea(trackingArea)
    }

    override func updateTrackingAreas() {
        if let trackingArea = trackingArea {
            removeTrackingArea(trackingArea)
        }
        setupTracking()
    }

    override func mouseMoved(with event: NSEvent) {
        onMouseMoved()
    }

    override func mouseExited(with event: NSEvent) {
        onMouseExited()
    }
}
