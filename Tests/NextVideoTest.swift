import Foundation
import AVFoundation
import AppKit
import SwiftUI
import ImageThatCore

// Stepping to the next video in the real viewer, on a vault across a network
// link. All videos share the link, so a video left behind that keeps
// downloading starves the one on screen: it stays black.
//
// Needs ffmpeg. `IntegrationTest next-video` runs only this.

enum NextVideoTest {
    static let video = URL(fileURLWithPath: "/tmp/imagethat-test-next-video-60s.mp4")
    static let count = 6

    @MainActor
    static func run(check: (String, Bool, String) -> Void) async {
        print("\n--- Next video in the viewer, over a slow link ---")
        guard let ffmpeg = SlowVideoTest.which("ffmpeg") else {
            print("  SKIP: needs ffmpeg")
            return
        }
        _ = NSApplication.shared
        await pictures(ffmpeg: ffmpeg, check: check)
        let link: SlowLink
        do {
            if !FileManager.default.fileExists(atPath: video.path) {
                try SlowVideoTest.exec(ffmpeg, ["-hide_banner", "-loglevel", "error", "-y",
                                                "-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30:duration=60",
                                                "-vf", "noise=alls=30:allf=t",
                                                "-c:v", "libx264", "-preset", "ultrafast", "-b:v", "8M", "-maxrate", "8M",
                                                "-bufsize", "8M", "-g", "30", "-pix_fmt", "yuv420p",
                                                "-movflags", "+faststart", video.path])
            }
            link = SlowLink(data: try Data(contentsOf: video, options: .mappedIfSafe))
        } catch {
            check("next video: fixture", false, "\(error)")
            return
        }

        let source = SlowLinkSource(link: link)
        let appState = AppState()
        appState.mediaSource = source
        appState.mediaItems = (try? await source.listMedia()) ?? []
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 1000, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: DetailView().environmentObject(appState))
        window.contentView = host
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }
        appState.enterDetail(at: 0)

        var stuck: [String] = []
        var leftRunning: [String] = []
        for (i, item) in appState.mediaItems.enumerated() {
            let t0 = Date()
            var status = -1
            let playing = await SlowVideoTest.waitUntil(10) {
                guard let p = find(PlayerLayerView.self, in: host)?.player,
                      (p.currentItem?.asset as? AVURLAsset)?.url.lastPathComponent == item.name else { return false }
                p.isMuted = true
                status = p.currentItem?.status.rawValue ?? -1
                return p.currentTime().seconds > 0.3
            }
            if !playing { stuck.append("\(item.name) status=\(status)") }
            // What is fetched for videos already left, while this one is shown.
            let before = link.bytes
            try? await Task.sleep(for: .seconds(1))
            let old = link.bytes.filter { $0.key != item.name && $0.value > before[$0.key, default: 0] }.keys.sorted()
            if !old.isEmpty { leftRunning.append("\(item.name): \(old)") }
            print("  info: \(item.name) playing=\(playing) after \(SlowVideoTest.elapsed(t0)), " +
                  "still downloading: \(old), players alive: \(source.alive)")
            if i + 1 < appState.mediaItems.count { appState.navigateNext() }
        }
        check("next video: every next video plays", stuck.isEmpty, stuck.joined(separator: "; "))
        check("next video: a video left behind stops downloading", leftRunning.isEmpty, leftRunning.joined(separator: "; "))
        let freed = await SlowVideoTest.waitUntil(5) { source.alive <= 1 }
        check("next video: players left behind are freed", freed, "\(source.alive) alive")
    }

    /// Videos of different sizes with a sound track (which made the bug show
    /// nearly every time), off the local disk: each must be drawn.
    /// Time can advance with nothing on screen, so this asks the picture layer.
    @MainActor
    static func pictures(ffmpeg: String, check: (String, Bool, String) -> Void) async {
        let dir = URL(fileURLWithPath: "/tmp/imagethat-test-next-video-sizes")
        do {
            try? FileManager.default.removeItem(at: dir)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for (i, size) in ["1920x1080", "3840x2160", "640x360", "720x1280"].enumerated() {
                try SlowVideoTest.exec(ffmpeg, ["-hide_banner", "-loglevel", "error", "-y",
                                                "-f", "lavfi", "-i", "testsrc2=size=\(size):rate=30:duration=10",
                                                "-f", "lavfi", "-i", "anullsrc", "-shortest", "-c:a", "aac",
                                                "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
                                                dir.appendingPathComponent("\(i).mp4").path])
            }
        } catch {
            check("next video: sizes fixture", false, "\(error)")
            return
        }
        let source = FolderSource(rootURL: dir)
        let appState = AppState()
        appState.mediaSource = source
        appState.mediaItems = (try? await source.listMedia()) ?? []
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 1000, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: DetailView().environmentObject(appState))
        window.contentView = host
        window.orderFrontRegardless() // nothing is drawn in a covered window
        defer { window.contentView = nil; window.close() }
        appState.enterDetail(at: 0)

        var black: [String] = []
        for (i, item) in appState.mediaItems.enumerated() {
            let drawn = await SlowVideoTest.waitUntil(4) {
                guard let layer = find(PlayerLayerView.self, in: host)?.layer?.sublayers?.first as? AVPlayerLayer,
                      (layer.player?.currentItem?.asset as? AVURLAsset)?.url.lastPathComponent == item.name,
                      let t = layer.player?.currentTime().seconds else { return false }
                // Past the moment the flag may still be the last video's.
                return t > 1 && layer.isReadyForDisplay
            }
            if !drawn { black.append(item.name) }
            if i + 1 < appState.mediaItems.count { appState.navigateNext() }
        }
        check("next video: every next video has a picture", appState.mediaItems.count == 4 && black.isEmpty,
              "black: \(black) of \(appState.mediaItems.count)")
    }

    @MainActor
    static func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let v = view as? T { return v }
        for sub in view.subviews { if let v = find(type, in: sub) { return v } }
        return nil
    }
}

/// One link shared by every read: six requests at a time, as URLSession allows
/// per host, taking turns at 2.5 MB/s (the video needs about 1 MB/s).
final class SlowLink: EncryptedRangeReading, @unchecked Sendable {
    let data: Data
    private let connections = DispatchSemaphore(value: 6)
    private let turn = DispatchQueue(label: "slowlink")
    private let lock = NSLock()
    private var counts: [String: Int] = [:]

    init(data: Data) { self.data = data }

    /// Bytes delivered so far, by file.
    var bytes: [String: Int] { lock.withLock { counts } }

    func readRange(path: String, offset: Int64, length: Int32) throws -> Data {
        guard offset < data.count else { return Data() }
        connections.wait()
        defer { connections.signal() }
        let part = data.subdata(in: Int(offset)..<min(data.count, Int(offset) + Int(length)))
        turn.sync { Thread.sleep(forTimeInterval: Double(part.count) / 2_500_000) }
        lock.withLock { counts[path, default: 0] += part.count }
        return part
    }

    func fileSize(path: String) throws -> Int64 { Int64(data.count) }
}

/// Videos read through `link` the way the vault sources do it.
final class SlowLinkSource: MediaSource, @unchecked Sendable {
    private struct Weak { weak var item: AVPlayerItem? }
    private let link: SlowLink
    private let lock = NSLock()
    private var made: [Weak] = []

    init(link: SlowLink) { self.link = link }

    /// Player items handed out that still exist.
    var alive: Int { lock.withLock { made.filter { $0.item != nil }.count } }

    var rootDisplayName: String { "slow link" }
    var currentPath: String { "" }
    func source(at relativePath: String) -> any MediaSource { self }
    func listMedia() async throws -> [MediaItem] {
        (1...NextVideoTest.count).map { MediaItem(name: "v\($0).mp4", url: URL(string: "v\($0).mp4")!, mediaType: .video) }
    }
    func listSubdirectories() async throws -> [SubdirectoryEntry] { [] }
    func loadImage(for item: MediaItem) async throws -> NSImage { NSImage() }
    func loadThumbnail(for item: MediaItem, size: CGSize) async throws -> NSImage { NSImage() }
    func fileSize(for item: MediaItem) async throws -> Int64 { Int64(link.data.count) }

    func createPlayerItem(for item: MediaItem) throws -> AVPlayerItem {
        let loader = EncryptedResourceLoader(bridge: link, relativePath: item.name)
        let asset = AVURLAsset(url: URL(string: "imagethat-remote://vault/\(item.name)")!)
        asset.resourceLoader.setDelegate(loader, queue: DispatchQueue(label: "slowlink.loader"))
        let playerItem = AVPlayerItem(asset: asset)
        objc_setAssociatedObject(playerItem, "resourceLoader", loader, .OBJC_ASSOCIATION_RETAIN)
        lock.withLock { made.append(Weak(item: playerItem)) }
        return playerItem
    }
}
