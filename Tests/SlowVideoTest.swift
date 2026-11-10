import Foundation
import AVFoundation
import ImageThatCore

// Large-video playback from a gocryptfs vault on a slow network drive.
//
// The vault is opened through the Go source layer (a folder source and the
// vault in it), and every read the player makes goes through a SlowLink that
// charges latency and bandwidth on top. Everything else is the app's real
// path: GoSource.rangeReader (SourceReadAt), EncryptedResourceLoader and
// AVFoundation. `make slow-video-test` models the link below the vault layer.
//
// The video is written with ffmpeg's default layout, moov atom at the end, so
// AVFoundation has to reach the tail of the file before it can play anything:
// the worst case for a slow link.
//
// Env knobs:
//   IMAGETHAT_SKIP_SLOW_VIDEO=1        skip this section
//   IMAGETHAT_SLOW_VIDEO_SECONDS=20    clip length (≈28 MB/s of noise, so ~550 MB)
//   IMAGETHAT_SLOW_LATENCY_MS=2        latency charged per read call
//   IMAGETHAT_SLOW_MBPS=10             bandwidth in MB/s

enum SlowVideoTest {
    static let fixtureDir = URL(fileURLWithPath: "/tmp/imagethat-test-slowvideo")
    static let password = "slowpass123"
    static let videoName = "big.mp4"

    /// Bound for each AVFoundation step. Generous, but a hang still fails.
    static let stepTimeout: TimeInterval = 90

    static func run(bridge: SourceBridge, check: (String, Bool, String) -> Void) async {
        print("\n--- Slow Drive Large Video Tests ---")

        let env = ProcessInfo.processInfo.environment
        if env["IMAGETHAT_SKIP_SLOW_VIDEO"] == "1" {
            print("  SKIP: IMAGETHAT_SKIP_SLOW_VIDEO=1")
            return
        }
        guard let ffmpeg = which("ffmpeg"), let gocryptfs = which("gocryptfs") else {
            print("  SKIP: needs ffmpeg and gocryptfs on PATH")
            return
        }

        let seconds = Int(env["IMAGETHAT_SLOW_VIDEO_SECONDS"] ?? "") ?? 20
        let latency = (Double(env["IMAGETHAT_SLOW_LATENCY_MS"] ?? "") ?? 2) / 1000
        let bytesPerSecond = (Double(env["IMAGETHAT_SLOW_MBPS"] ?? "") ?? 10) * 1_048_576

        let plainURL = fixtureDir.appendingPathComponent("plain/\(videoName)")
        let folderID: String
        let vault: GoSource
        let video: MediaItem
        do {
            let fresh = try prepareFixture(seconds: seconds, ffmpeg: ffmpeg, gocryptfs: gocryptfs)
            folderID = try await bridge.add(typeID: "folder", values: ["path": fixtureDir.path])
            let vaultID = try await bridge.unlock(sourceID: folderID, root: "vault", password: password, save: false)
            vault = await GoSource.make(sourceID: vaultID, name: "vault", isVault: true)
            if fresh {
                try await vault.writeChunks(fileChunks(plainURL), to: videoName, totalSize: size(of: plainURL))
                FileManager.default.createFile(atPath: marker(seconds).path, contents: nil)
            }
            guard let item = try await vault.listMedia().first(where: { $0.name == videoName }) else {
                check("open the vault through Go", false, "\(videoName) missing")
                return
            }
            video = item
        } catch {
            check("open the vault through Go", false, "\(error)")
            return
        }
        check("open the vault through Go", true, "")

        let link = SlowLink(latency: latency, bytesPerSecond: bytesPerSecond)
        func slowReader() -> SlowReader { SlowReader(base: vault.rangeReader(for: video), link: link) }

        let plainSize = size(of: plainURL)
        let reader = slowReader()
        let fileSize = (try? reader.fileSize(path: videoName)) ?? -1
        check("fileSize over slow drive matches plaintext", fileSize == plainSize && fileSize > 0,
              "got \(fileSize), want \(plainSize)")
        print("  info: \(plainSize / 1_048_576) MB video, \(Int(latency * 1000)) ms/read, \(Int(bytesPerSecond / 1_048_576)) MB/s")

        // Byte-exact reads at the places AVFoundation goes: the head, the moov
        // at the tail, block-straddling offsets and the final short block.
        do {
            let plain = try FileHandle(forReadingFrom: plainURL)
            defer { try? plain.close() }
            let block: Int64 = 4096
            let offsets: [Int64] = [0, block - 7, plainSize / 2 + 123, plainSize - 300_000, plainSize - 10]
            var mismatches: [Int64] = []
            for off in offsets {
                let len = Int32(min(Int64(256 * 1024), plainSize - off))
                let got = try reader.readRange(path: videoName, offset: off, length: len)
                try plain.seek(toOffset: UInt64(off))
                let want = plain.readData(ofLength: Int(len))
                if got != want { mismatches.append(off) }
            }
            check("readRange over slow drive is byte-exact", mismatches.isEmpty, "mismatch at \(mismatches)")
        } catch {
            check("readRange over slow drive is byte-exact", false, "\(error)")
        }

        // Metadata: the moov is at the end of a large file.
        link.resetCounters()
        let loader = EncryptedResourceLoader(bridge: slowReader(), relativePath: videoName, contentType: video.contentType)
        let asset = makeAsset(loader: loader, url: video.url, label: "slowvideo.meta")
        let start = Date()
        let duration: CMTime? = try? await withTimeout(stepTimeout) { try await asset.load(.duration) }
        let dSeconds = duration.map(CMTimeGetSeconds) ?? 0
        check("loads duration of large video (moov at end)", abs(dSeconds - Double(seconds)) < 1,
              "got \(dSeconds)s after \(elapsed(start))")
        let tracks = (try? await withTimeout(stepTimeout) { try await asset.loadTracks(withMediaType: .video) }) ?? []
        check("finds the video track", tracks.count == 1, "got \(tracks.count)")
        print("  info: metadata in \(elapsed(start)), \(link.bytesRead / 1024) KB pulled from drive")

        // Frames at the start and near the end — the app's thumbnail path, and
        // a seek that only works if Range reads land deep in the file.
        for at in [1.0, Double(seconds) - 2] {
            let t0 = Date()
            let frameLoader = EncryptedResourceLoader(bridge: slowReader(), relativePath: videoName, contentType: video.contentType)
            let ok = await frame(at: at, loader: frameLoader, url: video.url)
            check("extracts frame at \(Int(at))s", ok, "after \(elapsed(t0))")
        }

        // Reading a large file must not mean downloading it.
        let pulled = link.bytesRead
        check("metadata + 2 frames read under a third of the file",
              pulled < plainSize / 3,
              "pulled \(pulled / 1_048_576) of \(plainSize / 1_048_576) MB")

        let playLoader = EncryptedResourceLoader(bridge: slowReader(), relativePath: videoName, contentType: video.contentType)
        await playback(loader: playLoader, url: video.url, seconds: seconds, check: check)

        // Closing the video must stop the reads; on a metered or shared link a
        // leaked to-EOF read would keep pulling the rest of the file. By now
        // the player, item and loader are released, as VideoPlayerView does
        // in onDisappear.
        try? await Task.sleep(for: .seconds(2))
        let settled = link.bytesRead
        try? await Task.sleep(for: .seconds(3))
        let leaked = link.bytesRead - settled
        check("reads stop after player is closed", leaked < 1_048_576,
              "\(leaked / 1024) KB read after close")

        try? await bridge.remove(sourceID: folderID)
    }

    // MARK: - Playback

    @MainActor
    static func playback(loader: EncryptedResourceLoader, url: URL, seconds: Int,
                         check: (String, Bool, String) -> Void) async {
        let item = AVPlayerItem(asset: makeAsset(loader: loader, url: url, label: "slowvideo.play"))
        let player = AVPlayer(playerItem: item)
        player.isMuted = true

        let ready = await waitUntil(stepTimeout) { item.status != .unknown }
        check("player item becomes ready over slow drive", ready && item.status == .readyToPlay,
              "status=\(item.status.rawValue) error=\(String(describing: item.error))")
        guard item.status == .readyToPlay else { return }

        player.play()
        let advanced = await waitUntil(stepTimeout) { CMTimeGetSeconds(player.currentTime()) > 0.5 }
        check("playback advances from start", advanced, "t=\(CMTimeGetSeconds(player.currentTime()))")

        // Jump deep into the file, as a user scrubbing would.
        let target = Double(seconds) * 0.75
        let seeked = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                        toleranceBefore: .zero, toleranceAfter: .zero) { c.resume(returning: $0) }
        }
        check("seek to 75% completes", seeked, "")
        player.play()
        let advancedAfterSeek = await waitUntil(stepTimeout) {
            CMTimeGetSeconds(player.currentTime()) > target + 0.5
        }
        check("playback advances after seek", advancedAfterSeek,
              "t=\(CMTimeGetSeconds(player.currentTime())) want > \(target + 0.5)")

        player.pause()
    }

    // MARK: - Helpers

    /// As `GoSource.createPlayerItem` builds it, over the item's own URL.
    static func makeAsset(loader: EncryptedResourceLoader, url: URL, label: String) -> AVURLAsset {
        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(loader, queue: DispatchQueue(label: label))
        return asset
    }

    static func frame(at seconds: Double, loader: EncryptedResourceLoader, url: URL) async -> Bool {
        let asset = makeAsset(loader: loader, url: url, label: "slowvideo.frame")
        let generator = AVAssetImageGenerator(asset: asset)
        generator.maximumSize = CGSize(width: 320, height: 320)
        let time = CMTime(seconds: seconds, preferredTimescale: 600)
        let image = try? await withTimeout(stepTimeout) { try await generator.image(at: time).image }
        return image.map { $0.width > 0 } ?? false
    }

    static func marker(_ seconds: Int) -> URL {
        fixtureDir.appendingPathComponent("fixture-\(seconds)s.ok")
    }

    /// Generates the video and an empty vault once; later runs reuse them
    /// while the parameters match. True when the video still has to be
    /// written into the vault, which the caller does through Go.
    static func prepareFixture(seconds: Int, ffmpeg: String, gocryptfs: String) throws -> Bool {
        let fm = FileManager.default
        let plain = fixtureDir.appendingPathComponent("plain/\(videoName)")
        let vault = fixtureDir.appendingPathComponent("vault")
        if fm.fileExists(atPath: marker(seconds).path) { return false }

        print("  info: building \(seconds)s fixture in \(fixtureDir.path) ...")
        try? fm.removeItem(at: fixtureDir)
        try fm.createDirectory(at: plain.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: vault, withIntermediateDirectories: true)

        // Per-frame noise defeats compression so the file is genuinely large;
        // one keyframe a second keeps seeks honest. No +faststart: moov stays
        // at the end.
        try exec(ffmpeg, ["-hide_banner", "-loglevel", "error", "-y",
                          "-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30:duration=\(seconds)",
                          "-vf", "noise=alls=60:allf=t",
                          "-c:v", "libx264", "-preset", "ultrafast", "-crf", "10", "-g", "30",
                          "-pix_fmt", "yuv420p", plain.path])
        try exec(gocryptfs, ["-init", "-q", "-scryptn", "10", "-extpass", "echo \(password)", vault.path])
        return true
    }

    static func size(of url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int64) ?? 0
    }

    /// A file on disk in 1 MB chunks, for a test write.
    static func fileChunks(_ url: URL) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            do {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
                    continuation.yield(chunk)
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }

    static func exec(_ tool: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw NSError(domain: "SlowVideoTest", code: Int(p.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: "\(tool) exited \(p.terminationStatus)"])
        }
    }

    static func which(_ tool: String) -> String? {
        let dirs = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
            + ["/opt/homebrew/bin", "/usr/local/bin"]
        return dirs.map { "\($0)/\(tool)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func elapsed(_ since: Date) -> String {
        String(format: "%.1fs", Date().timeIntervalSince(since))
    }

    @MainActor
    static func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return condition()
    }

    struct TimedOut: Error {}

    static func withTimeout<T: Sendable>(_ seconds: TimeInterval,
                                         _ body: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await body() }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                throw TimedOut()
            }
            let first = try await group.next()!
            group.cancelAll()
            return first
        }
    }
}

// MARK: - Simulated network link

/// Charges every read a round trip plus the transfer time at the given
/// bandwidth, and counts the bytes.
final class SlowLink: @unchecked Sendable {
    let latency: TimeInterval
    let bytesPerSecond: Double

    private let lock = NSLock()
    private var _bytesRead: Int64 = 0

    init(latency: TimeInterval, bytesPerSecond: Double) {
        self.latency = latency
        self.bytesPerSecond = bytesPerSecond
    }

    var bytesRead: Int64 {
        lock.lock(); defer { lock.unlock() }
        return _bytesRead
    }

    func resetCounters() {
        lock.lock(); _bytesRead = 0; lock.unlock()
    }

    func charge(_ n: Int) {
        Thread.sleep(forTimeInterval: latency + Double(n) / bytesPerSecond)
        lock.lock(); _bytesRead += Int64(n); lock.unlock()
    }
}

/// A GoSource file reader behind a SlowLink.
final class SlowReader: EncryptedRangeReading, @unchecked Sendable {
    private let base: any EncryptedRangeReading
    private let link: SlowLink

    init(base: any EncryptedRangeReading, link: SlowLink) {
        self.base = base
        self.link = link
    }

    func readRange(path: String, offset: Int64, length: Int32) throws -> Data {
        let data = try base.readRange(path: path, offset: offset, length: length)
        link.charge(data.count)
        return data
    }

    func fileSize(path: String) throws -> Int64 {
        link.charge(0)
        return try base.fileSize(path: path)
    }
}
