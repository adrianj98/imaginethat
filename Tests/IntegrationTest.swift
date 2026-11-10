import Foundation
import AppKit
import AVFoundation
import CLibGocryptfs
import ImageThatCore

@main
struct IntegrationTest {
    static func main() async {
        var passed = 0
        var failed = 0

        func check(_ name: String, _ condition: Bool, _ detail: String = "") {
            if condition {
                print("  PASS: \(name)")
                passed += 1
            } else {
                print("  FAIL: \(name) \(detail)")
                failed += 1
            }
        }

        // === Test 1: FolderSource ===
        print("\n--- FolderSource Tests ---")

        let plainDir = URL(fileURLWithPath: "/tmp/imagethat-test-plain")
        let folderSource = FolderSource(rootURL: plainDir)

        do {
            let items = try await folderSource.listMedia()
            check("listMedia returns items", items.count == 3, "got \(items.count)")
            check("all items are images", items.allSatisfy { $0.mediaType == .image })
            check("names are correct", Set(items.map(\.name)) == Set(["red.png", "green.png", "blue.png"]),
                  "got \(items.map(\.name))")

            // Test image loading
            if let redItem = items.first(where: { $0.name == "red.png" }) {
                let image = try await folderSource.loadImage(for: redItem)
                check("loadImage returns NSImage", image.size.width > 0, "size=\(image.size)")

                let thumb = try await folderSource.loadThumbnail(for: redItem, size: CGSize(width: 100, height: 100))
                check("loadThumbnail returns NSImage", thumb.size.width > 0)
            } else {
                check("find red.png", false)
            }
        } catch {
            check("FolderSource operations", false, error.localizedDescription)
        }

        // === Test 2: GocryptfsBridge ===
        print("\n--- GocryptfsBridge Tests ---")

        let vaultDir = URL(fileURLWithPath: "/tmp/imagethat-test/vault")

        // Test wrong password
        do {
            _ = try GocryptfsBridge(vaultPath: vaultDir, password: "wrongpassword")
            check("wrong password rejected", false, "should have thrown")
        } catch let error as GocryptfsError {
            check("wrong password rejected",
                  error.errorDescription?.contains("Wrong") == true || "\(error)" == "wrongPassword",
                  "got: \(error) / \(error.errorDescription ?? "nil")")
        } catch {
            check("wrong password rejected", false, "unexpected error: \(error)")
        }

        // Test correct password
        do {
            let bridge = try GocryptfsBridge(vaultPath: vaultDir, password: "testpass123")
            check("vault opens with correct password", true)

            // List directory
            let entries = try bridge.listDirectory()
            check("listDirectory returns entries", entries.count >= 2, "got \(entries.count)")

            let names = Set(entries.map(\.name))
            check("decrypted filenames correct",
                  names.contains("test_image.png") && names.contains("hello.txt"),
                  "got \(names)")

            // Check file sizes
            if let txtEntry = entries.first(where: { $0.name == "hello.txt" }) {
                check("hello.txt size correct", txtEntry.size == 27, "got \(txtEntry.size)")
            }

            // Decrypt text file
            let txtData = try bridge.decryptFile(path: "hello.txt")
            let txtContent = String(data: txtData, encoding: .utf8) ?? ""
            check("decrypt hello.txt content", txtContent == "Hello from encrypted vault\n",
                  "got '\(txtContent)'")

            // Decrypt image file
            let imgData = try bridge.decryptFile(path: "test_image.png")
            check("decrypt test_image.png non-empty", imgData.count > 0, "got \(imgData.count) bytes")

            // Verify it's a valid PNG
            let isPNG = imgData.count > 8 && imgData[0] == 0x89 && imgData[1] == 0x50 // \x89P
            check("decrypted data is valid PNG", isPNG)

            // Load as NSImage
            let image = NSImage(data: imgData)
            check("decrypted PNG loads as NSImage", image != nil && (image?.size.width ?? 0) > 0,
                  "image=\(String(describing: image))")

            // Test fileSize
            let size = try bridge.fileSize(path: "hello.txt")
            check("fileSize returns correct value", size == 27, "got \(size)")

            // Test readRange
            let rangeData = try bridge.readRange(path: "hello.txt", offset: 0, length: 5)
            let rangeStr = String(data: rangeData, encoding: .utf8) ?? ""
            check("readRange returns correct data", rangeStr == "Hello", "got '\(rangeStr)'")

            // Test readRange with offset
            let rangeData2 = try bridge.readRange(path: "hello.txt", offset: 6, length: 4)
            let rangeStr2 = String(data: rangeData2, encoding: .utf8) ?? ""
            check("readRange with offset", rangeStr2 == "from", "got '\(rangeStr2)'")

        } catch {
            check("GocryptfsBridge operations", false, error.localizedDescription)
        }

        // === Test 2b: streaming import never writes plaintext ===
        print("\n--- Streaming Import Tests ---")

        do {
            let bridge = try GocryptfsBridge(vaultPath: vaultDir, password: "testpass123")
            let vaultSource = VaultSource(bridge: bridge)

            // A marker that cannot occur in ciphertext by accident.
            var payload = Data()
            for i in 0..<(3 * 1024 * 1024 + 123) { payload.append(UInt8((i * 7 + 3) & 0xff)) }
            let marker = payload.subdata(in: 4096..<4160)

            let chunks = AsyncThrowingStream<Data, Error> { continuation in
                var offset = 0
                while offset < payload.count {
                    let end = min(offset + 256 * 1024, payload.count)
                    continuation.yield(payload.subdata(in: offset..<end))
                    offset = end
                }
                continuation.finish()
            }
            try await vaultSource.writeChunks(chunks, to: "imported.bin", totalSize: Int64(payload.count))

            let back = try bridge.decryptFile(path: "imported.bin")
            check("streamed import reads back", back == payload, "got \(back.count) bytes, want \(payload.count)")

            var leaked: [String] = []
            if let walker = FileManager.default.enumerator(at: vaultDir, includingPropertiesForKeys: [.isRegularFileKey]) {
                for case let fileURL as URL in walker.allObjects {
                    guard (try? fileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                          let bytes = try? Data(contentsOf: fileURL) else { continue }
                    if bytes.range(of: marker) != nil { leaked.append(fileURL.lastPathComponent) }
                }
            }
            check("no plaintext in the vault directory after import", leaked.isEmpty, "found in \(leaked)")

            // An import that fails part-way leaves no entry behind.
            let failing = AsyncThrowingStream<Data, Error> { continuation in
                continuation.yield(payload.subdata(in: 0..<70000))
                continuation.finish(throwing: MediaError.failedToSaveImage("simulated source failure"))
            }
            do {
                try await vaultSource.writeChunks(failing, to: "aborted.bin", totalSize: Int64(payload.count))
                check("failed import throws", false)
            } catch {
                check("failed import throws", true)
            }
            let names = Set(try bridge.listDirectory().map(\.name))
            check("aborted import leaves no entry", !names.contains("aborted.bin"), "got \(names)")

            try bridge.deleteFile(path: "imported.bin")
            check("imported file deleted", !(try bridge.listDirectory().map(\.name).contains("imported.bin")))
        } catch {
            check("streaming import", false, error.localizedDescription)
        }

        // === Test 3: VaultSource ===
        print("\n--- VaultSource Tests ---")

        do {
            let bridge = try GocryptfsBridge(vaultPath: vaultDir, password: "testpass123")
            let vaultSource = VaultSource(bridge: bridge)

            let items = try await vaultSource.listMedia()
            check("VaultSource lists media", items.count == 1, "got \(items.count) (only image, txt filtered)")

            if let imgItem = items.first {
                check("VaultSource item is test_image.png", imgItem.name == "test_image.png")

                let image = try await vaultSource.loadImage(for: imgItem)
                check("VaultSource loadImage works", image.size.width > 0)

                let thumb = try await vaultSource.loadThumbnail(for: imgItem, size: CGSize(width: 50, height: 50))
                check("VaultSource loadThumbnail works", thumb.size.width > 0)

                let plainSize = try await vaultSource.fileSize(for: imgItem)
                let existing = await vaultSource.existingFileSize(at: imgItem.url.path)
                let missing = await vaultSource.existingFileSize(at: "not-there.png")
                check("a vault reports the plaintext size of what is there", existing == plainSize,
                      "got \(String(describing: existing)), want \(plainSize)")
                check("a vault reports nothing for a missing file", missing == nil)
            }
        } catch {
            check("VaultSource operations", false, error.localizedDescription)
        }

        // === Test 4: Large video over a slow drive ===
        await SlowVideoTest.run { check($0, $1, $2) }

        // === Test 5: Vaults on an imagethat-web server ===
        await RemoteServerTest.run { check($0, $1, $2) }

        // === Test 6: Copy batches ===
        await TransferCenterTest.run { check($0, $1, $2) }

        // === Test 7: GoSource over the Source bridge ===
        await GoSourceTest.run { check($0, $1, $2) }

        // === Summary ===
        print("\n=== Results: \(passed) passed, \(failed) failed ===")
        if failed > 0 {
            exit(1)
        }
    }
}

// MARK: - GoSource

/// The stub host's secrets, standing in for the Keychain.
private final class StubSecrets: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]

    subscript(key: String) -> String? {
        get { lock.withLock { values[key] } }
        set { lock.withLock { values[key] = newValue } }
    }

    var count: Int { lock.withLock { values.count } }
}

private let stubSecrets = StubSecrets()

private func makeStubHost() -> SourceHost {
    SourceHost(
        ctx: nil,
        secretGet: { _, key in
            var result = DecryptResult()
            guard let key, let value = stubSecrets[String(cString: key)] else { return result }
            result.data = UnsafeMutableRawPointer(strdup(value))
            result.size = Int64(value.utf8.count)
            return result
        },
        secretSet: { _, key, value in
            if let key, let value { stubSecrets[String(cString: key)] = String(cString: value) }
            return nil
        },
        secretDelete: { _, key in
            if let key { stubSecrets[String(cString: key)] = nil }
            return nil
        },
        openURL: { _, _ in },
        emit: { _, json in
            if let json { SourceBridge.shared.emit(String(cString: json)) }
        },
        decodeImage: { _, _, _, _, _ in DecryptResult() },
        decodeVideo: { _, _, _, _ in DecryptResult() }
    )
}

/// `GoSource` and `SourceBridge` through the real library, with a stub host and
/// the fixture folder and vault.
enum GoSourceTest {
    typealias Check = (String, Bool, String) -> Void

    static let scratch = URL(fileURLWithPath: "/tmp/imagethat-test-gosource")

    static func run(check: Check) async {
        print("\n--- GoSource Tests ---")

        checkErrorParsing(check)

        let bridge = SourceBridge.shared
        await expectError("calls before init report an error with no code", code: "", check) {
            _ = try await bridge.loadRows()
        }

        let fm = FileManager.default
        try? fm.removeItem(at: scratch)
        let plain = scratch.appendingPathComponent("plain")
        do {
            try fm.createDirectory(at: scratch.appendingPathComponent("manager"), withIntermediateDirectories: true)
            try fm.copyItem(at: URL(fileURLWithPath: "/tmp/imagethat-test-plain"), to: plain)
            try fm.createDirectory(at: plain.appendingPathComponent("album"), withIntermediateDirectories: true)
            try fm.createDirectory(at: plain.appendingPathComponent(".hidden"), withIntermediateDirectories: true)
            try fm.copyItem(at: plain.appendingPathComponent("red.png"),
                            to: plain.appendingPathComponent("album/odd #1 100%?.png"))
            try Data("not media".utf8).write(to: plain.appendingPathComponent("notes.txt"))

            try await bridge.managerInit(directory: scratch.appendingPathComponent("manager").path, host: makeStubHost())
            try await bridge.configureCache(directory: scratch.appendingPathComponent("cache").path, budgetBytes: 1 << 30)
            await bridge.restore()
        } catch {
            check("set up the source manager", false, "\(error)")
            return
        }
        check("set up the source manager", true, "")

        await expectError("a second init is refused", code: "exists", check) {
            try await bridge.managerInit(directory: scratch.path, host: makeStubHost())
        }

        let folderID: String
        do {
            let types = try await bridge.loadTypes()
            check("types decode with their fields",
                  types.first { $0.id == "folder" }?.fields.first?.kind == .folder, "got \(types)")
            folderID = try await bridge.add(typeID: "folder", values: ["path": plain.path])
        } catch {
            check("add a folder source", false, "\(error)")
            return
        }

        let rowArrived = await eventually { bridge.rows.contains { $0.sourceID == folderID } }
        check("a sidebar event publishes the new row", rowArrived, "")
        let row = await MainActor.run { bridge.rows.first { $0.sourceID == folderID } }
        check("the row decodes", row?.name == "plain" && row?.status == .ready && row?.path == plain.path,
              "got \(String(describing: row))")

        await checkFolder(bridge: bridge, folderID: folderID, plain: plain, check: check)
        await checkVault(bridge: bridge, check: check)
        await checkCacheEvents(bridge: bridge, check: check)
        await checkCacheJob(bridge: bridge, check: check)
    }

    static func checkErrorParsing(_ check: Check) {
        let coded = SourceError(parsing: "not_found: open x: no such file")
        check("an error with a code is split", coded == SourceError(code: "not_found", message: "open x: no such file"),
              "got \(coded)")
        let plain = SourceError(parsing: "source: no source abc")
        check("an error without a code keeps its text", plain == SourceError(code: "", message: "source: no source abc"),
              "got \(plain)")
        check("the message is what the user reads", coded.errorDescription == "open x: no such file", "")

        let dates = [
            ("2026-11-09T12:34:56.123456789+01:00", 1_794_224_096.123),
            ("2026-11-09T11:34:56Z", 1_794_224_096.0),
            ("2026-11-09T11:34:56.5Z", 1_794_224_096.5),
        ]
        for (text, want) in dates {
            let entry = try? JSONDecoder().decode(SourceEntry.self, from: Data(
                #"{"Name":"a.png","Size":1,"ModTime":"\#(text)","Kind":"image","ContentType":"image/png","VaultRoot":false}"#.utf8))
            let got = entry?.modTime.timeIntervalSince1970 ?? 0
            check("Go time \(text) decodes", abs(got - want) < 0.001, "got \(got)")
        }
        let zero = try? JSONDecoder().decode(SourceEntry.self, from: Data(
            #"{"Name":"d","Size":0,"ModTime":"0001-01-01T00:00:00Z","Kind":"dir","ContentType":"","VaultRoot":true}"#.utf8))
        check("the zero Go time decodes", zero?.kind == .dir && zero?.vaultRoot == true, "got \(String(describing: zero))")
    }

    static func checkFolder(bridge: SourceBridge, folderID: String, plain: URL, check: Check) async {
        let source = await GoSource.make(sourceID: folderID, name: "plain")
        do {
            let items = try await source.listMedia()
            check("GoSource lists the fixture folder", items.map(\.name) == ["blue.png", "green.png", "red.png"],
                  "got \(items.map(\.name))")
            check("items are images", items.allSatisfy { $0.mediaType == .image }, "")
            check("item URLs carry the source and path",
                  items.first?.url.absoluteString == "imagethat-source://\(folderID)/blue.png",
                  "got \(String(describing: items.first?.url))")

            let dirs = try await source.listSubdirectories()
            check("listSubdirectories returns the directories, not hidden ones",
                  dirs.map(\.name) == ["album"] && dirs.first?.relativePath == "album", "got \(dirs)")
            check("an ordinary folder is not a vault root", dirs.first?.isVaultRoot == false, "got \(dirs)")

            let album = source.source(at: "album")
            check("a child source keeps its path", album.currentPath == "album", "got \(album.currentPath)")
            let odd = try await album.listMedia()
            check("a child source lists its folder", odd.map(\.name) == ["odd #1 100%?.png"], "got \(odd.map(\.name))")

            guard let red = items.first(where: { $0.name == "red.png" }), let oddItem = odd.first else {
                check("find fixture items", false, "")
                return
            }
            let want = try Data(contentsOf: plain.appendingPathComponent("red.png"))
            let (chunked, sizes) = try await collect(source.readChunks(for: red, chunkSize: 100))
            check("readChunks matches the file bytes", chunked == want, "got \(chunked.count), want \(want.count)")
            check("readChunks honours the chunk size", sizes.allSatisfy { $0 <= 100 } && sizes.count > 1, "got \(sizes)")
            let (oddBytes, _) = try await collect(album.readChunks(for: oddItem, chunkSize: 1 << 18))
            check("a name with URL characters reads back", oddBytes == want, "got \(oddBytes.count)")

            let size = try await source.fileSize(for: red)
            check("fileSize", size == Int64(want.count), "got \(size)")
            let image = try await source.loadImage(for: red)
            check("loadImage", image.size.width > 0, "size=\(image.size)")
            let thumb = try await source.loadThumbnail(for: red, size: CGSize(width: 32, height: 32))
            check("loadThumbnail", thumb.size.width > 0, "size=\(thumb.size)")

            let existing = await source.existingFileSize(at: "red.png")
            let missing = await source.existingFileSize(at: "absent.png")
            check("existingFileSize", existing == Int64(want.count) && missing == nil,
                  "got \(String(describing: existing)), \(String(describing: missing))")

            await checkAbandonedReadCloses(source: source, item: red, check: check)
            await checkWrites(source: source, red: red, want: want, plain: plain, check: check)
        } catch {
            check("GoSource folder operations", false, "\(error)")
        }

        await expectError("a missing folder reports not_found", code: "not_found", check) {
            _ = try await source.source(at: "absent").listMedia()
        }
        check("a folder cannot cache", !source.canCache, "")
        let ranges = await source.cachedRanges(for: MediaItem(name: "red.png",
                                                              url: URL(string: "imagethat-source://\(folderID)/red.png")!,
                                                              mediaType: .image))
        check("a folder has no cached ranges", ranges.isEmpty, "got \(ranges)")
    }

    /// Stopping part-way through a read must close the file behind it.
    static func checkAbandonedReadCloses(source: GoSource, item: MediaItem, check: Check) async {
        func openFiles() -> Int { (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0 }
        let before = openFiles()
        for _ in 0..<20 {
            var iterator = source.readChunks(for: item, chunkSize: 10).makeAsyncIterator()
            _ = try? await iterator.next()
        }
        var after = openFiles()
        for _ in 0..<100 where after > before {
            try? await Task.sleep(for: .milliseconds(20))
            after = openFiles()
        }
        check("an abandoned read closes its file", after <= before, "open files went from \(before) to \(after)")
    }

    static func checkWrites(source: GoSource, red: MediaItem, want: Data, plain: URL, check: Check) async {
        let payload = Data((0..<300_000).map { UInt8(($0 * 7 + 3) & 0xff) })
        do {
            try await source.writeChunks(chunks(of: payload), to: "new/written.bin", totalSize: Int64(payload.count))
            let onDisk = try Data(contentsOf: plain.appendingPathComponent("new/written.bin"))
            check("writeChunks writes the bytes", onDisk == payload, "got \(onDisk.count)")

            let written = MediaItem(name: "written.bin",
                                    url: URL(string: "imagethat-source://\(source.sourceID)/new/written.bin")!,
                                    mediaType: .image)
            try await source.deleteItem(written)
            check("deleteItem removes it",
                  !FileManager.default.fileExists(atPath: plain.appendingPathComponent("new/written.bin").path), "")
        } catch {
            check("writeChunks round trip", false, "\(error)")
        }

        let failing = AsyncThrowingStream<Data, Error> { continuation in
            continuation.yield(payload.subdata(in: 0..<1000))
            continuation.finish(throwing: MediaError.failedToSaveImage("simulated"))
        }
        do {
            try await source.writeChunks(failing, to: "aborted.bin", totalSize: 1000)
            check("a failed write throws", false, "")
        } catch {
            check("a failed write throws its own error", error is MediaError, "got \(error)")
        }
        check("a failed write leaves no file",
              !FileManager.default.fileExists(atPath: plain.appendingPathComponent("aborted.bin").path), "")

        // The stream never ends, so only cancellation can stop this write.
        let (endless, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        continuation.yield(payload.subdata(in: 0..<1000))
        let cancelled = Task {
            try await source.writeChunks(endless, to: "cancelled.bin", totalSize: 1000)
        }
        try? await Task.sleep(for: .milliseconds(100))
        cancelled.cancel()
        do {
            try await cancelled.value
            check("a cancelled write throws", false, "")
        } catch {
            check("a cancelled write throws CancellationError", error is CancellationError, "got \(error)")
        }
        check("a cancelled write leaves no file",
              !FileManager.default.fileExists(atPath: plain.appendingPathComponent("cancelled.bin").path), "")

        do {
            let copy = try await source.saveImageCopy(want, for: red, suffix: "_edited")
            check("saveImageCopy names the copy", copy.name == "red_edited.png", "got \(copy.name)")
            let copyURL = plain.appendingPathComponent("red_edited.png")
            check("saveImageCopy writes the bytes", (try? Data(contentsOf: copyURL)) == want, "")

            let edited = Data("edited bytes".utf8)
            try await source.saveImage(edited, for: copy)
            check("saveImage replaces the file", (try? Data(contentsOf: copyURL)) == edited, "")

            try await source.createDirectory(named: "made")
            try await source.moveItem(copy, to: "made")
            check("moveItem takes a destination folder",
                  FileManager.default.fileExists(atPath: plain.appendingPathComponent("made/red_edited.png").path), "")

            let made = source.source(at: "made")
            guard let writable = made as? GoSource else {
                check("a child is a GoSource", false, "")
                return
            }
            try await writable.deleteCurrentDirectory()
            check("deleteCurrentDirectory removes it",
                  !FileManager.default.fileExists(atPath: plain.appendingPathComponent("made").path), "")
        } catch {
            check("saving and moving", false, "\(error)")
        }
    }

    static func checkVault(bridge: SourceBridge, check: Check) async {
        let vaultDir = URL(fileURLWithPath: "/tmp/imagethat-test/vault")
        do {
            let parentID = try await bridge.add(typeID: "folder", values: ["path": "/tmp/imagethat-test"])
            let entries = try await bridge.list(sourceID: parentID, path: "")
            check("the vault folder is marked", entries.first { $0.name == "vault" }?.vaultRoot == true, "got \(entries)")

            let parent = await GoSource.make(sourceID: parentID, name: "imagethat-test")
            let subdirectories = try await parent.listSubdirectories()
            check("a folder holding a vault lists it as a vault root",
                  subdirectories.first { $0.name == "vault" }?.isVaultRoot == true, "got \(subdirectories)")

            await expectError("a wrong vault password is refused", code: "wrong_password", check) {
                _ = try await bridge.unlock(sourceID: parentID, root: "vault", password: "nope", save: false)
            }

            let vaultID = try await bridge.unlock(sourceID: parentID, root: "vault", password: "testpass123", save: true)
            let vault = await GoSource.make(sourceID: vaultID, name: "vault")
            check("a vault on a local folder cannot cache", !vault.canCache, "")

            let items = try await vault.listMedia()
            check("a vault lists its media", items.map(\.name) == ["test_image.png"], "got \(items.map(\.name))")
            guard let imageItem = items.first else { return }
            let image = try await vault.loadImage(for: imageItem)
            check("a vault image loads", image.size.width > 0, "size=\(image.size)")

            let hello = MediaItem(name: "hello.txt", url: URL(string: "imagethat-source://\(vaultID)/hello.txt")!, mediaType: .image)
            let (bytes, _) = try await collect(vault.readChunks(for: hello, chunkSize: 10))
            check("a vault file reads back decrypted", String(data: bytes, encoding: .utf8) == "Hello from encrypted vault\n",
                  "got \(bytes.count) bytes")

            let marker = Data((0..<4096).map { UInt8(($0 * 11 + 5) & 0xff) })
            try await vault.writeChunks(chunks(of: marker), to: "gosource.bin", totalSize: Int64(marker.count))
            let leaks = filesContaining(marker, under: [vaultDir, scratch])
            check("a vault write leaves no plaintext on disk", leaks.isEmpty, "found in \(leaks)")
            let (back, _) = try await collect(vault.readChunks(
                for: MediaItem(name: "gosource.bin", url: URL(string: "imagethat-source://\(vaultID)/gosource.bin")!, mediaType: .image),
                chunkSize: 1 << 18))
            check("a vault write reads back", back == marker, "got \(back.count)")
            try await vault.deleteItem(MediaItem(name: "gosource.bin", url: URL(string: "imagethat-source://\(vaultID)/gosource.bin")!, mediaType: .image))

            try await bridge.lock(sourceID: vaultID)
            check("save stores the vault password", stubSecrets.count == 1, "got \(stubSecrets.count)")
            let again = try await bridge.unlock(sourceID: parentID, root: "vault", password: "", save: false)
            let reopened = try await bridge.list(sourceID: again, path: "")
            check("an empty password uses the saved one", reopened.contains { $0.name == "hello.txt" }, "got \(reopened)")
            try await bridge.lock(sourceID: again)
        } catch {
            check("GoSource vault operations", false, "\(error)")
        }
    }

    /// A cache job's end, whichever side of the waiter it arrives on.
    static func checkCacheEvents(bridge: SourceBridge, check: Check) async {
        bridge.emit(#"{"Kind":"cache","SourceID":"s","Job":"early","Message":""}"#)
        do {
            try await bridge.waitForCache(job: "early") { _, _ in }
            check("a job that ended before the wait finishes it", true, "")
        } catch {
            check("a job that ended before the wait finishes it", false, "\(error)")
        }

        let late = Task { try await bridge.waitForCache(job: "late") { _, _ in } }
        try? await Task.sleep(for: .milliseconds(50))
        bridge.emit(#"{"Kind":"cache","SourceID":"s","Job":"late","Message":"not_found: gone"}"#)
        do {
            try await late.value
            check("a failed job throws", false, "")
        } catch {
            check("a failed job throws its parsed error",
                  (error as? SourceError) == SourceError(code: "not_found", message: "gone"), "got \(error)")
        }

        let removed = Task { try await bridge.waitForCache(job: "removed") { _, _ in } }
        try? await Task.sleep(for: .milliseconds(50))
        bridge.emit(#"{"Kind":"cache","SourceID":"s","Job":"removed","Message":"cancelled: context canceled"}"#)
        do {
            try await removed.value
            check("a job cancelled by Go throws", false, "")
        } catch {
            check("a job cancelled by Go is a cancellation", error is CancellationError, "got \(error)")
        }
    }

    /// A real job: a vault on a client-decrypt server keeps files on this Mac.
    static func checkCacheJob(bridge: SourceBridge, check: Check) async {
        let serverBin = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("webserver/bin/imagethat-web").path
        let vaultDir = RemoteServerTest.fixtureDir.appendingPathComponent("rw")
        guard FileManager.default.isExecutableFile(atPath: serverBin),
              FileManager.default.fileExists(atPath: vaultDir.appendingPathComponent("gocryptfs.conf").path) else {
            print("  SKIP: the cache job needs the server fixture from the remote tests")
            return
        }

        let accessPassword = "gosource-access-123"
        let server: Process
        let baseURL: URL
        do {
            let hashFile = scratch.appendingPathComponent("access.hash")
            try RemoteServerTest.hashPassword(serverBin, accessPassword).write(to: hashFile)
            (server, baseURL) = try RemoteServerTest.startServer(serverBin, extra: [
                "-mode", "client-decrypt", "-access-password-file", hashFile.path,
            ])
            let local = try GocryptfsBridge(vaultPath: vaultDir, password: RemoteServerTest.password)
            try local.writeFile(path: "gosource-cache.bin", data: Data(repeating: 0x5a, count: 256 << 20))
        } catch {
            check("start a server for the cache job", false, "\(error)")
            return
        }
        defer { server.terminate(); server.waitUntilExit() }

        do {
            let serverID = try await bridge.add(typeID: "server", values: [
                "address": baseURL.absoluteString, "accessPassword": accessPassword,
            ])
            let vaults = try await bridge.list(sourceID: serverID, path: "")
            guard let root = vaults.first(where: { $0.vaultRoot }) else {
                check("the server lists its vault", false, "got \(vaults)")
                return
            }
            let vaultID = try await bridge.unlock(sourceID: serverID, root: root.name, password: RemoteServerTest.password, save: false)
            let source = await GoSource.make(sourceID: vaultID, name: root.name)
            check("make resolves canCache", source.canCache, "")

            let item = MediaItem(name: "gosource-cache.bin",
                                 url: URL(string: "imagethat-source://\(vaultID)/gosource-cache.bin")!, mediaType: .video)

            // Cancelled before it starts, so the job cannot get ahead of the cancel.
            let cancelled = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                try await source.cache(item) { _, _ in }
            }
            do {
                try await cancelled.value
                check("a cancelled cache throws", false, "")
            } catch {
                check("a cancelled cache throws CancellationError", error is CancellationError, "got \(error)")
            }
            let keptAfterCancel = await source.isCached(item)
            check("a cancelled cache keeps nothing whole", !keptAfterCancel, "")

            let reported = Reported()
            try await source.cache(item) { done, total in reported.record(done, total) }
            let cached = await source.isCached(item)
            let ranges = await source.cachedRanges(for: item)
            check("cache keeps the file", cached && ranges == [0.0...1.0], "cached=\(cached) ranges=\(ranges)")
            // The total counts ciphertext, so it is a little over the plaintext size.
            check("cache ends with full progress", reported.last.map { $0.0 == $0.1 && $0.1 > 256 << 20 } == true,
                  "got \(String(describing: reported.last))")

            await source.uncache(item)
            let stillCached = await source.isCached(item)
            check("uncache drops it", !stillCached, "")
            _ = await source.prefetch(item)
            let prefetched = await source.cachedRanges(for: item)
            check("prefetch reads part of it", !prefetched.isEmpty, "got \(prefetched)")
        } catch {
            check("cache job", false, "\(error)")
        }
    }

    final class Reported: @unchecked Sendable {
        private let lock = NSLock()
        private var value: (Int64, Int64)?
        func record(_ done: Int64, _ total: Int64) { lock.withLock { value = (done, total) } }
        var last: (Int64, Int64)? { lock.withLock { value } }
    }

    static func chunks(of data: Data) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            var offset = 0
            while offset < data.count {
                let end = min(offset + 64 * 1024, data.count)
                continuation.yield(data.subdata(in: offset..<end))
                offset = end
            }
            continuation.finish()
        }
    }

    static func collect(_ stream: AsyncThrowingStream<Data, Error>) async throws -> (Data, [Int]) {
        var all = Data()
        var sizes: [Int] = []
        for try await chunk in stream {
            all.append(chunk)
            sizes.append(chunk.count)
        }
        return (all, sizes)
    }

    static func filesContaining(_ marker: Data, under roots: [URL]) -> [String] {
        var found: [String] = []
        for root in roots {
            guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else { continue }
            for case let url as URL in walker.allObjects {
                guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                      let bytes = try? Data(contentsOf: url), bytes.range(of: marker) != nil else { continue }
                found.append(url.path)
            }
        }
        return found
    }

    static func expectError(_ name: String, code: String, _ check: Check,
                            _ body: () async throws -> Void) async {
        do {
            try await body()
            check(name, false, "expected an error")
        } catch let error as SourceError {
            check(name, error.code == code, "got \(error)")
        } catch {
            check(name, false, "got \(error)")
        }
    }

    static func eventually(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<100 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return false
    }
}
