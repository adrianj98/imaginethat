import Foundation
import AppKit
import AVFoundation
import ImageThatCore

// Vaults on a real imagethat-web server (webserver/ in this repo) through the
// Go `server` source and GoSource: browse, stream, every write the app makes,
// and offline caching, end to end, in both server modes.
//
// Needs webserver/bin/imagethat-web (make web-build), gocryptfs and ffmpeg.
// IMAGETHAT_SKIP_REMOTE=1 skips the section.

enum RemoteServerTest {
    typealias Check = (String, Bool, String) -> Void

    static let fixtureDir = URL(fileURLWithPath: "/tmp/imagethat-test-server")
    static let videoFixture = URL(fileURLWithPath: "/tmp/imagethat-test-remote-video.mp4")
    static let password = "remotepass123"
    /// Short, so the test can watch the server expire the session.
    static let idleTimeout = 3

    static func run(bridge: SourceBridge, check: Check) async {
        print("\n--- Remote Server (imagethat-web) Tests ---")

        let env = ProcessInfo.processInfo.environment
        if env["IMAGETHAT_SKIP_REMOTE"] == "1" {
            print("  SKIP: IMAGETHAT_SKIP_REMOTE=1")
            return
        }
        let serverBin = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("webserver/bin/imagethat-web").path
        guard FileManager.default.isExecutableFile(atPath: serverBin),
              let gocryptfs = SlowVideoTest.which("gocryptfs"),
              let ffmpeg = SlowVideoTest.which("ffmpeg") else {
            print("  SKIP: needs webserver/bin/imagethat-web (make web-build), gocryptfs and ffmpeg")
            return
        }

        let server: Process
        let baseURL: URL
        do {
            try? FileManager.default.removeItem(at: fixtureDir)
            try FileManager.default.createDirectory(at: fixtureDir.appendingPathComponent("rw"),
                                                    withIntermediateDirectories: true)
            try SlowVideoTest.exec(gocryptfs, ["-init", "-q", "-scryptn", "10", "-extpass", "echo \(password)",
                                               fixtureDir.appendingPathComponent("rw").path])
            if !FileManager.default.fileExists(atPath: videoFixture.path) {
                try SlowVideoTest.exec(ffmpeg, ["-hide_banner", "-loglevel", "error", "-y",
                                                "-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30:duration=6",
                                                "-vf", "noise=alls=60:allf=t",
                                                "-c:v", "libx264", "-preset", "ultrafast", "-crf", "10", "-g", "30",
                                                "-pix_fmt", "yuv420p", videoFixture.path])
            }
            (server, baseURL) = try startServer(serverBin)
        } catch {
            check("start imagethat-web", false, "\(error)")
            return
        }
        defer { server.terminate(); server.waitUntilExit() }
        check("start imagethat-web", true, "")

        // Vault discovery and unlock.
        let serverID: String
        do {
            serverID = try await bridge.add(typeID: "server", values: ["address": baseURL.absoluteString])
            let vaults = try await bridge.list(sourceID: serverID, path: "")
            check("lists the vault, locked", vaults.map(\.name) == ["rw"] && vaults.first?.vaultRoot == true,
                  "got \(vaults)")
        } catch {
            check("connect to the server", false, "\(error)")
            return
        }
        await GoSourceTest.expectError("wrong password rejected", code: "wrong_password", check) {
            _ = try await bridge.unlock(sourceID: serverID, root: "rw", password: "nope", save: false)
        }
        let vaultID: String
        do {
            vaultID = try await bridge.unlock(sourceID: serverID, root: "rw", password: password, save: false)
            check("unlock with password", true, "")
        } catch {
            check("unlock with password", false, "\(error)")
            return
        }

        let root = await GoSource.make(sourceID: vaultID, name: "rw", isVault: true)
        do {
            try await root.createDirectory(named: "Photos")
            let dirs = try await root.listSubdirectories()
            check("createDirectory", dirs.map(\.name) == ["Photos"], "got \(dirs.map(\.name))")

            // Images: upload (streamed), list, load, thumbnail. The name has a
            // '+' and a space to catch query-string encoding slips.
            let photos = root.source(at: "Photos") as! GoSource
            let png = makePNG(width: 640, height: 480, red: true)
            let name = "a+b c.png"
            try await photos.writeChunks(chunked(png), to: "Photos/\(name)", totalSize: Int64(png.count))
            let items = try await photos.listMedia()
            check("upload + listMedia", items.map(\.name) == [name], "got \(items.map(\.name))")
            guard let image = items.first else { return }

            let loaded = try await photos.loadImage(for: image)
            check("loadImage", loaded.size.width == 640, "size=\(loaded.size)")
            let thumb = try await photos.loadThumbnail(for: image, size: CGSize(width: 100, height: 100))
            check("loadThumbnail", thumb.size.width > 0 && thumb.size.width <= 200, "size=\(thumb.size)")
            let size = try await photos.fileSize(for: image)
            check("fileSize", size == Int64(png.count), "got \(size), want \(png.count)")
            let existing = await photos.existingFileSize(at: "Photos/\(name)")
            let missing = await photos.existingFileSize(at: "Photos/not-there.png")
            check("a server reports the size of what is there", existing == Int64(png.count), "got \(String(describing: existing))")
            check("a server reports nothing for a missing file", missing == nil, "got \(String(describing: missing))")

            // Editing: copy and replace.
            let edited = makePNG(width: 320, height: 240, red: false)
            let copy = try await photos.saveImageCopy(edited, for: image, suffix: "-edited")
            let afterCopy = try await photos.listMedia().map(\.name)
            check("saveImageCopy", copy.name == "a+b c-edited.png" && afterCopy.contains(copy.name),
                  "got \(copy.name), listing \(afterCopy)")
            try await photos.saveImage(edited, for: image)
            let replaced = try await photos.loadImage(for: image)
            let afterSave = try await photos.listMedia().map(\.name)
            check("saveImage replaces in place", replaced.size.width == 320 && afterSave.count == 2,
                  "size=\(replaced.size) items=\(afterSave)")

            // Move into the vault root, then delete.
            try await photos.moveItem(copy, to: "")
            let rootNames = try await root.listMedia().map(\.name)
            check("moveItem", rootNames == [copy.name], "root has \(rootNames)")
            let moved = try await root.listMedia()[0]
            try await root.deleteItem(moved)
            check("deleteItem", try await root.listMedia().isEmpty, "")

            // Video: streamed upload of a large file, byte-exact range reads,
            // playback with a seek, thumbnail.
            let videoSize = SlowVideoTest.size(of: videoFixture)
            let t0 = Date()
            try await root.writeChunks(SlowVideoTest.fileChunks(videoFixture), to: "clip.mp4", totalSize: videoSize)
            guard let video = try await root.listMedia().first(where: { $0.name == "clip.mp4" }) else {
                check("upload large video", false, "clip.mp4 missing")
                return
            }
            let remoteSize = try await root.fileSize(for: video)
            check("upload large video", remoteSize == videoSize,
                  "\(remoteSize) vs \(videoSize) bytes, \(SlowVideoTest.elapsed(t0))")
            print("  info: \(videoSize / 1_048_576) MB uploaded in \(SlowVideoTest.elapsed(t0))")

            let mismatches = try rangeMismatches(root.rangeReader(for: video), path: video.name,
                                                 offsets: [0, 4089, videoSize / 2, videoSize - 100_000, videoSize - 10])
            check("range reads byte-exact", mismatches.isEmpty, "mismatch at \(mismatches)")

            await playback(try root.createPlayerItem(for: video), check: check)

            let vthumb = try? await root.loadThumbnail(for: video, size: CGSize(width: 160, height: 160))
            check("video thumbnail", (vthumb?.size.width ?? 0) > 0, "")

            // The server locks idle sessions; the source must unlock again.
            try await Task.sleep(for: .seconds(idleTimeout + 2))
            let afterIdle = try await root.listMedia().map(\.name)
            check("re-unlocks after server idle timeout", afterIdle.contains("clip.mp4"), "got \(afterIdle)")

            try await photos.deleteCurrentDirectory()
            check("deleteCurrentDirectory", try await root.listSubdirectories().isEmpty, "")

            try await bridge.lock(sourceID: vaultID)
            let afterLock = try? await root.listMedia()
            check("lock forgets the vault", afterLock == nil, "list still works")
        } catch {
            check("remote vault operations", false, "\(error)")
        }
        try? await bridge.remove(sourceID: serverID)

        await runClientDecrypt(bridge: bridge, serverBin, check: check)
    }

    /// The same vault served in client-decrypt mode: the source logs in with
    /// the server's access password and decrypts here, through the Go library.
    static func runClientDecrypt(bridge: SourceBridge, _ serverBin: String, check: Check) async {
        print("  -- client-decrypt mode --")
        let accessPassword = "server-access-123"
        let server: Process
        let baseURL: URL
        do {
            let hashFile = fixtureDir.appendingPathComponent("access-hash")
            try hashPassword(serverBin, accessPassword).write(to: hashFile)
            (server, baseURL) = try startServer(serverBin, extra: [
                "-mode", "client-decrypt", "-access-password-file", hashFile.path,
            ])
        } catch {
            check("start client-decrypt server", false, "\(error)")
            return
        }
        defer { server.terminate(); server.waitUntilExit() }

        let address = baseURL.absoluteString
        await GoSourceTest.expectError("a client-decrypt server needs the access password", code: "wrong_access_password", check) {
            _ = try await bridge.add(typeID: "server", values: ["address": address])
        }
        await GoSourceTest.expectError("wrong access password rejected", code: "wrong_access_password", check) {
            _ = try await bridge.add(typeID: "server", values: ["address": address, "accessPassword": "nope"])
        }

        let serverID: String
        do {
            serverID = try await bridge.add(typeID: "server", values: ["address": address, "accessPassword": accessPassword])
            let vaults = try await bridge.list(sourceID: serverID, path: "")
            check("lists the vault after login", vaults.map(\.name) == ["rw"] && vaults.first?.vaultRoot == true,
                  "got \(vaults)")
        } catch {
            check("connect with the access password", false, "\(error)")
            return
        }
        await GoSourceTest.expectError("wrong vault password rejected locally", code: "wrong_password", check) {
            _ = try await bridge.unlock(sourceID: serverID, root: "rw", password: "nope", save: false)
        }

        do {
            let vaultID = try await bridge.unlock(sourceID: serverID, root: "rw", password: password, save: false)
            let root = await GoSource.make(sourceID: vaultID, name: "rw", isVault: true)
            guard let video = try await root.listMedia().first(where: { $0.name == "clip.mp4" }) else {
                check("lists decrypted names", false, "clip.mp4 missing")
                return
            }
            let videoSize = SlowVideoTest.size(of: videoFixture)
            let size = try await root.fileSize(for: video)
            check("lists decrypted names and sizes", size == videoSize, "\(size) vs \(videoSize)")

            let mismatches = try rangeMismatches(root.rangeReader(for: video), path: video.name,
                                                 offsets: [0, 4089, videoSize / 2, videoSize - 10])
            check("range reads decrypted here, byte-exact", mismatches.isEmpty, "mismatch at \(mismatches)")

            await playback(try root.createPlayerItem(for: video), check: check)
            let vthumb = try? await root.loadThumbnail(for: video, size: CGSize(width: 160, height: 160))
            check("video thumbnail rendered here", (vthumb?.size.width ?? 0) > 0, "")

            // Writes are encrypted here and reach the server as ciphertext.
            let payload = Data("written from the Mac".utf8)
            try await root.createDirectory(named: "Uploaded")
            try await root.writeChunks(chunked(payload), to: "Uploaded/note.txt", totalSize: Int64(payload.count))
            let note = MediaItem(name: "note.txt", url: URL(string: "imagethat-source://\(vaultID)/Uploaded/note.txt")!,
                                 mediaType: .image)
            let (back, _) = try await GoSourceTest.collect(root.readChunks(for: note, chunkSize: 1 << 16))
            check("upload round-trips", back == payload, "\(back.count) bytes")
            try await bridge.rename(sourceID: vaultID, from: "Uploaded/note.txt", to: "Uploaded/renamed.txt")
            let names = try await bridge.list(sourceID: vaultID, path: "Uploaded").map(\.name)
            check("rename", names == ["renamed.txt"], "\(names)")
            try await bridge.delete(sourceID: vaultID, path: "Uploaded")
            let top = try await bridge.list(sourceID: vaultID, path: "").map(\.name)
            check("delete directory", !top.contains("Uploaded"), "\(top)")

            await checkCacheJob(bridge: bridge, vault: root, check: check)

            try await bridge.lock(sourceID: vaultID)
            let afterLock = try? await root.listMedia()
            check("lock drops the local vault", afterLock == nil, "list still works")
        } catch {
            check("client-decrypt operations", false, "\(error)")
        }
        try? await bridge.remove(sourceID: serverID)
    }

    /// A real job: a vault on a client-decrypt server keeps files on this Mac.
    static func checkCacheJob(bridge: SourceBridge, vault: GoSource, check: Check) async {
        check("make resolves canCache", vault.canCache, "")
        let name = "gosource-cache.bin"
        do {
            // Written on this Mac, straight into the folder the server serves.
            let folderID = try await bridge.add(typeID: "folder", values: ["path": fixtureDir.path])
            let localID = try await bridge.unlock(sourceID: folderID, root: "rw", password: password, save: false)
            let local = await GoSource.make(sourceID: localID, name: "rw", isVault: true)
            let chunk = Data(repeating: 0x5a, count: 1 << 20)
            let chunks = AsyncThrowingStream<Data, Error> { continuation in
                for _ in 0..<256 { continuation.yield(chunk) }
                continuation.finish()
            }
            try await local.writeChunks(chunks, to: name, totalSize: 256 << 20)
            try? await bridge.remove(sourceID: folderID)
        } catch {
            check("write a large file for the cache job", false, "\(error)")
            return
        }

        let item = MediaItem(name: name, url: URL(string: "imagethat-source://\(vault.sourceID)/\(name)")!, mediaType: .video)
        do {
            // Cancelled before it starts, so the job cannot get ahead of the cancel.
            let cancelled = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                try await vault.cache(item) { _, _ in }
            }
            do {
                try await cancelled.value
                check("a cancelled cache throws", false, "")
            } catch {
                check("a cancelled cache throws CancellationError", error is CancellationError, "got \(error)")
            }
            let keptAfterCancel = await vault.isCached(item)
            check("a cancelled cache keeps nothing whole", !keptAfterCancel, "")

            let reported = GoSourceTest.Reported()
            try await vault.cache(item) { done, total in reported.record(done, total) }
            let cached = await vault.isCached(item)
            let ranges = await vault.cachedRanges(for: item)
            check("cache keeps the file", cached && ranges == [0.0...1.0], "cached=\(cached) ranges=\(ranges)")
            // The total counts ciphertext, so it is a little over the plaintext size.
            check("cache ends with full progress", reported.last.map { $0.0 == $0.1 && $0.1 > 256 << 20 } == true,
                  "got \(String(describing: reported.last))")

            await vault.uncache(item)
            let stillCached = await vault.isCached(item)
            check("uncache drops it", !stillCached, "")
            _ = await vault.prefetch(item)
            let prefetched = await vault.cachedRanges(for: item)
            check("prefetch reads part of it", !prefetched.isEmpty, "got \(prefetched)")
            try await vault.deleteItem(item)
        } catch {
            check("cache job", false, "\(error)")
        }
    }

    /// Offsets where reading through `reader` differs from the local fixture.
    static func rangeMismatches(_ reader: any EncryptedRangeReading, path: String, offsets: [Int64]) throws -> [Int64] {
        let fh = try FileHandle(forReadingFrom: videoFixture)
        defer { try? fh.close() }
        let videoSize = SlowVideoTest.size(of: videoFixture)
        var mismatches: [Int64] = []
        for off in offsets {
            let len = Int32(min(262_144, videoSize - off))
            let got = try reader.readRange(path: path, offset: off, length: len)
            try fh.seek(toOffset: UInt64(off))
            if got != fh.readData(ofLength: Int(len)) { mismatches.append(off) }
        }
        return mismatches
    }

    /// Runs `imagethat-web -hash-password`, feeding the password on stdin.
    static func hashPassword(_ bin: String, _ password: String) throws -> Data {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = ["-hash-password"]
        let input = Pipe(), output = Pipe()
        p.standardInput = input
        p.standardOutput = output
        p.standardError = FileHandle.nullDevice
        try p.run()
        input.fileHandleForWriting.write(Data((password + "\n").utf8))
        try input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0, !data.isEmpty else {
            throw NSError(domain: "RemoteServerTest", code: 3, userInfo: [NSLocalizedDescriptionKey: "hash-password failed"])
        }
        return data
    }

    @MainActor
    static func playback(_ item: AVPlayerItem, check: Check) async {
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        let ready = await SlowVideoTest.waitUntil(30) { item.status != .unknown }
        check("remote video ready to play", ready && item.status == .readyToPlay,
              "status=\(item.status.rawValue) error=\(String(describing: item.error))")
        guard item.status == .readyToPlay else { return }
        player.play()
        let started = await SlowVideoTest.waitUntil(30) { CMTimeGetSeconds(player.currentTime()) > 0.5 }
        let target = CMTimeGetSeconds(item.duration) * 0.75
        _ = await player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                              toleranceBefore: .zero, toleranceAfter: .zero)
        player.play()
        let resumed = await SlowVideoTest.waitUntil(30) { CMTimeGetSeconds(player.currentTime()) > target + 0.5 }
        check("remote video plays and seeks", started && resumed, "t=\(CMTimeGetSeconds(player.currentTime()))")
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    static func startServer(_ bin: String, extra: [String] = []) throws -> (Process, URL) {
        let port = try freePort()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = ["-root", fixtureDir.path, "-addr", "127.0.0.1:\(port)", "-idle-timeout", "\(idleTimeout)s"] + extra
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        let base = URL(string: "http://127.0.0.1:\(port)")!
        // Wait for it to answer.
        for _ in 0..<100 {
            if (try? Data(contentsOf: base.appendingPathComponent("api/info"))) != nil { return (p, base) }
            Thread.sleep(forTimeInterval: 0.1)
        }
        p.terminate()
        throw NSError(domain: "RemoteServerTest", code: 1, userInfo: [NSLocalizedDescriptionKey: "server did not start"])
    }

    static func freePort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, len) == 0 && getsockname(fd, $0, &len) == 0
            }
        }
        guard ok else { throw NSError(domain: "RemoteServerTest", code: 2) }
        return Int(UInt16(bigEndian: addr.sin_port))
    }

    static func makePNG(width: Int, height: Int, red: Bool) -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        (red ? NSColor.red : NSColor.blue).setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])!
    }

    static func chunked(_ data: Data, size: Int = 64 * 1024) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { c in
            var off = 0
            while off < data.count {
                c.yield(data.subdata(in: off..<min(off + size, data.count)))
                off += size
            }
            c.finish()
        }
    }
}
