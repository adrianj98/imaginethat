import Foundation
import AppKit
import AVFoundation
import CLibGocryptfs
import ImageThatCore

@main
struct IntegrationTest {
    static func main() async {
        setvbuf(stdout, nil, _IOLBF, 0) // so a stalled run shows the check it reached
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

        // === Test 8: Add Source and the sidebar ===
        await SourceUITest.run(bridge: .shared) { check($0, $1, $2) }

        // === Summary ===
        print("\n=== Results: \(passed) passed, \(failed) failed ===")
        if failed > 0 {
            exit(1)
        }
    }
}

// MARK: - GoSource

/// Stands in for the Keychain, so these tests never touch the user's saved
/// passwords or trigger Touch ID.
final class FakeKeychain: SourceSecretKeychain, @unchecked Sendable {
    private let lock = NSLock()
    private var masterKey: Data?
    private var unlockFailure: Error?
    private var unlockRefused = false
    private var flagLost = false
    private var saves = 0
    private var credentials: [String: String] = [:]
    private var reads = 0

    init(masterKey: Data? = nil) {
        self.masterKey = masterKey
    }

    func setMasterKey(_ key: Data?) { lock.withLock { masterKey = key } }
    /// `getMasterKey` throws this, as a cancelled Touch ID does.
    func failUnlock(with error: Error?) { lock.withLock { unlockFailure = error } }
    /// `getMasterKey` returns nil with the key still saved, as a failed Touch ID does.
    func refuseUnlock(_ refused: Bool) { lock.withLock { unlockRefused = refused } }
    /// The settings flag is gone while the Keychain item survives.
    func loseFlag() { lock.withLock { flagLost = true } }
    var masterKeySaves: Int { lock.withLock { saves } }
    var masterKeyReads: Int { lock.withLock { reads } }
    var storedMasterKey: Data? { lock.withLock { masterKey } }
    var credentialKeys: [String] { lock.withLock { Array(credentials.keys) } }

    func hasMasterKey() -> Bool { lock.withLock { masterKey != nil && !flagLost } }

    func getMasterKey() throws -> Data? {
        try lock.withLock {
            reads += 1
            if let unlockFailure { throw unlockFailure }
            return unlockRefused ? nil : masterKey
        }
    }

    func saveMasterKey(_ key: Data) throws {
        lock.withLock {
            saves += 1
            masterKey = key
        }
    }

    func credential(forKey key: String) throws -> String? { lock.withLock { credentials[key] } }

    func saveCredential(_ value: String, forKey key: String) throws { lock.withLock { credentials[key] = value } }

    func deleteCredential(forKey key: String) throws { lock.withLock { credentials[key] = nil } }
}

private let managerMasterKey = Data(repeating: 7, count: 32)
private let managerKeychain = FakeKeychain(masterKey: managerMasterKey)
private let managerPasswords = PasswordStore(directory: GoSourceTest.scratch.appendingPathComponent("manager-passwords"), plaintextMode: { false })

/// The app's real host, over a scratch password file and the fake Keychain.
private func makeTestHost() -> SourceHost {
    SourceHostAdapter.make(secrets: SourceSecrets(passwords: managerPasswords, keychain: managerKeychain))
}

/// `GoSource` and `SourceBridge` through the real library and the real host
/// adapter, over the fixture folder and vault.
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
            try fm.createDirectory(at: scratch.appendingPathComponent("manager-passwords"), withIntermediateDirectories: true)
            try fm.copyItem(at: URL(fileURLWithPath: "/tmp/imagethat-test-plain"), to: plain)
            try fm.createDirectory(at: plain.appendingPathComponent("album"), withIntermediateDirectories: true)
            try fm.createDirectory(at: plain.appendingPathComponent(".hidden"), withIntermediateDirectories: true)
            try fm.copyItem(at: plain.appendingPathComponent("red.png"),
                            to: plain.appendingPathComponent("album/odd #1 100%?.png"))
            try Data("not media".utf8).write(to: plain.appendingPathComponent("notes.txt"))

            try await bridge.managerInit(directory: scratch.appendingPathComponent("manager").path, host: makeTestHost())
            try await bridge.configureCache(directory: scratch.appendingPathComponent("cache").path, budgetBytes: 1 << 30)
            await bridge.restore()
        } catch {
            check("set up the source manager", false, "\(error)")
            return
        }
        check("set up the source manager", true, "")

        await expectError("a second init is refused", code: "exists", check) {
            try await bridge.managerInit(directory: scratch.path, host: makeTestHost())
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
        await SourceAdapterTest.run(bridge: bridge, check: check)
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

            await SourceAdapterTest.checkVaultVideo(bridge: bridge, vault: vault, vaultID: vaultID, vaultDir: vaultDir, check: check)

            try await bridge.lock(sourceID: vaultID)
            let saved = (try? managerPasswords.loadAll(masterKey: managerMasterKey)) ?? [:]
            check("save stores the vault password under its path", saved == [vaultDir.path: "testpass123"], "got \(saved.keys)")
            let again = try await bridge.unlock(sourceID: parentID, root: "vault", password: "", save: false)
            let reopened = try await bridge.list(sourceID: again, path: "")
            check("an empty password uses the saved one", reopened.contains { $0.name == "hello.txt" }, "got \(reopened)")
            try await bridge.lock(sourceID: again)

            await SourceAdapterTest.checkSavedVaultPassword(bridge: bridge, parentID: parentID, vaultDir: vaultDir, check: check)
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

// MARK: - Swift adapters

/// `SourceHostAdapter`, `ThumbDecoderAdapter` and video playback through a
/// `GoSource`. Scratch stores only: nothing here reads the user's passwords.
enum SourceAdapterTest {
    typealias Check = (String, Bool, String) -> Void

    static let scratch = GoSourceTest.scratch.appendingPathComponent("adapters")
    static let videoFolder = URL(fileURLWithPath: "/tmp/imagethat-test-video")
    static let masterKey = Data(repeating: 9, count: 32)

    static func run(bridge: SourceBridge, check: Check) async {
        print("\n--- Swift Adapter Tests ---")
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)

        checkVaultKeys(check)
        checkSecretFailures(check)
        checkSecretWrites(check)
        checkLostMasterKeyFlag(check)
        checkPlaintextMode(check)
        checkConnectionCredentials(check)
        checkRealKeychain(check)
        checkImageDecoding(check)
        await checkFolderVideo(bridge: bridge, check: check)
        await checkContentTypeFromCaller(check)
    }

    static func makeStore(_ name: String, plaintext: Bool = false) -> PasswordStore {
        let dir = scratch.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return PasswordStore(directory: dir, plaintextMode: { plaintext })
    }

    static func makeHost(_ store: PasswordStore, _ keychain: FakeKeychain) -> SourceHost {
        SourceHostAdapter.make(secrets: SourceSecrets(passwords: store, keychain: keychain))
    }

    static func secretGet(_ host: SourceHost, _ key: String) -> (value: String?, error: String?) {
        let result = host.secretGet!(host.ctx, key)
        defer { GocryptfsFreeDecryptResult(result) }
        let value = result.data.flatMap { result.size > 0 ? String(decoding: Data(bytes: $0, count: Int(result.size)), as: UTF8.self) : nil }
        return (value, result.error.map { String(cString: $0) })
    }

    static func secretSet(_ host: SourceHost, _ key: String, _ value: String) -> String? {
        take(host.secretSet!(host.ctx, key, value))
    }

    static func secretDelete(_ host: SourceHost, _ key: String) -> String? {
        take(host.secretDelete!(host.ctx, key))
    }

    static func take(_ error: UnsafeMutablePointer<CChar>?) -> String? {
        guard let error else { return nil }
        defer { free(error) }
        return String(cString: error)
    }

    // MARK: Vault passwords

    /// Every key shape `PasswordStore` already holds comes back unchanged.
    static func checkVaultKeys(_ check: Check) {
        let store = makeStore("keys")
        let keychain = FakeKeychain(masterKey: masterKey)
        let host = makeHost(store, keychain)
        let keys = ["/Users/someone/Vaults/holiday", "gdrive://1AbCdEf", "https://photos.example.com:8443/vault/abc"]
        for key in keys {
            try? store.save(password: "pw for \(key)", forVault: key, masterKey: masterKey)
        }
        for key in keys {
            let got = secretGet(host, key)
            check("secretGet reads the saved password for \(key)", got.value == "pw for \(key)" && got.error == nil, "got \(got)")
        }
        let reads = keychain.masterKeyReads
        check("the master key is read through the Keychain once", reads == 1, "got \(reads)")

        let missing = secretGet(host, "/no/such/vault")
        check("no saved password is empty, not an error", missing.value == nil && missing.error == nil, "got \(missing)")

        let emptyKeychain = FakeKeychain()
        let nothing = secretGet(makeHost(makeStore("empty"), emptyKeychain), "/a/vault")
        check("no saved passwords is empty, not an error", nothing.value == nil && nothing.error == nil, "got \(nothing)")
        check("no saved passwords asks for no Touch ID", emptyKeychain.masterKeyReads == 0, "got \(emptyKeychain.masterKeyReads)")
    }

    /// A store that could not be read is an error, never "nothing saved".
    static func checkSecretFailures(_ check: Check) {
        let store = makeStore("failures")
        try? store.save(password: "pw", forVault: "/a/vault", masterKey: masterKey)

        let cancelling = FakeKeychain(masterKey: masterKey)
        cancelling.failUnlock(with: KeychainError.userCancelled)
        let cancelled = secretGet(makeHost(store, cancelling), "/a/vault")
        check("a cancelled Touch ID is a coded error", cancelled.value == nil && cancelled.error == "cancelled: Authentication cancelled",
              "got \(cancelled)")
        check("the code parses on the Swift side", SourceError(parsing: cancelled.error ?? "").code == "cancelled", "")

        let refusing = FakeKeychain(masterKey: masterKey)
        refusing.refuseUnlock(true)
        let refused = secretGet(makeHost(store, refusing), "/a/vault")
        check("a failed Touch ID is an error", refused.value == nil && refused.error != nil, "got \(refused)")

        let wrongKey = FakeKeychain(masterKey: Data(repeating: 1, count: 32))
        let unreadable = secretGet(makeHost(store, wrongKey), "/a/vault")
        check("an unreadable password file is an error", unreadable.value == nil && unreadable.error != nil, "got \(unreadable)")

        let wrongKeyHost = makeHost(store, wrongKey)
        check("a delete that cannot read the file fails", secretDelete(wrongKeyHost, "/a/vault") != nil, "")
        check("a save that cannot read the file fails", secretSet(wrongKeyHost, "/b/vault", "pw2") != nil, "")
        let kept = (try? store.loadAll(masterKey: masterKey)) ?? [:]
        check("a failed write leaves the password file as it was", kept == ["/a/vault": "pw"], "got \(kept.keys)")

        let cancelDelete = secretDelete(makeHost(store, cancelling), "/a/vault")
        check("a cancelled Touch ID fails a delete", cancelDelete?.hasPrefix("cancelled: ") == true, "got \(String(describing: cancelDelete))")
        let stillThere = (try? store.loadAll(masterKey: masterKey)) ?? [:]
        check("a cancelled delete removes nothing", stillThere == ["/a/vault": "pw"], "got \(stillThere.keys)")
    }

    static func checkSecretWrites(_ check: Check) {
        let store = makeStore("writes")
        let keychain = FakeKeychain()
        let host = makeHost(store, keychain)

        check("secretSet succeeds with no master key yet", secretSet(host, "/a/vault", "first") == nil, "")
        guard let created = keychain.storedMasterKey else {
            check("secretSet creates the master key", false, "")
            return
        }
        check("secretSet creates a 32-byte master key", created.count == 32, "got \(created.count)")
        check("secretSet goes through PasswordStore", (try? store.loadAll(masterKey: created)) == ["/a/vault": "first"], "")
        check("secretSet keeps other passwords", secretSet(host, "gdrive://2", "second") == nil, "")
        check("secretGet reads what secretSet wrote", secretGet(host, "gdrive://2").value == "second", "")

        check("secretDelete on a missing key succeeds", secretDelete(host, "/no/such/vault") == nil, "")
        check("deleting a missing key removes nothing", (try? store.loadAll(masterKey: created))?.count == 2, "")
        check("secretDelete removes the key", secretDelete(host, "gdrive://2") == nil, "")
        let left = (try? store.loadAll(masterKey: created)) ?? [:]
        check("only that key goes", left == ["/a/vault": "first"], "got \(left.keys)")
    }

    /// `hasMasterKey` is only a flag in the settings file, so a saved key and
    /// the password file can outlive it. One `secretSet` must not replace them.
    static func checkLostMasterKeyFlag(_ check: Check) {
        func filledStore(_ name: String) -> (PasswordStore, URL, Data) {
            let store = makeStore(name)
            try? store.save(password: "pw", forVault: "/a/vault", masterKey: masterKey)
            let file = scratch.appendingPathComponent(name).appendingPathComponent("vault-passwords.enc")
            return (store, file, (try? Data(contentsOf: file)) ?? Data())
        }
        func expectRefused(_ name: String, _ store: PasswordStore, _ keychain: FakeKeychain, file: URL, original: Data,
                           itemAfter: Data?, error prefix: String? = nil) {
            let error = secretSet(makeHost(store, keychain), "/b/vault", "pw2")
            check("\(name): the save errors", error != nil && (prefix.map { error?.hasPrefix($0) == true } ?? true),
                  "got \(String(describing: error))")
            check("\(name): the password file is untouched", !original.isEmpty && (try? Data(contentsOf: file)) == original, "")
            check("\(name): the Keychain item is untouched",
                  keychain.masterKeySaves == 0 && keychain.storedMasterKey == itemAfter,
                  "saves=\(keychain.masterKeySaves)")
        }

        let (locked, lockedFile, lockedBytes) = filledStore("lost-flag-locked")
        let refusing = FakeKeychain(masterKey: masterKey)
        refusing.loseFlag()
        refusing.refuseUnlock(true)
        expectRefused("no flag and no key to read", locked, refusing, file: lockedFile, original: lockedBytes, itemAfter: masterKey)

        let (cancelStore, cancelFile, cancelBytes) = filledStore("lost-flag-cancel")
        let cancelling = FakeKeychain(masterKey: masterKey)
        cancelling.loseFlag()
        cancelling.failUnlock(with: KeychainError.userCancelled)
        expectRefused("no flag and Touch ID cancelled", cancelStore, cancelling, file: cancelFile, original: cancelBytes,
                      itemAfter: masterKey, error: "cancelled: ")

        let (gone, goneFile, goneBytes) = filledStore("lost-flag-gone")
        expectRefused("a password file with no key anywhere", gone, FakeKeychain(), file: goneFile, original: goneBytes, itemAfter: nil)

        let (kept, _, _) = filledStore("lost-flag-kept")
        let surviving = FakeKeychain(masterKey: masterKey)
        surviving.loseFlag()
        let error = secretSet(makeHost(kept, surviving), "/b/vault", "pw2")
        check("a lost flag still finds the Keychain item", error == nil, "got \(String(describing: error))")
        check("the saved key is not replaced", surviving.masterKeySaves == 0 && surviving.storedMasterKey == masterKey, "")
        let both = (try? kept.loadAll(masterKey: masterKey)) ?? [:]
        check("earlier passwords survive the save", both == ["/a/vault": "pw", "/b/vault": "pw2"], "got \(both.keys)")
    }

    static func checkPlaintextMode(_ check: Check) {
        let store = makeStore("plaintext", plaintext: true)
        let keychain = FakeKeychain()
        let host = makeHost(store, keychain)
        try? store.save(password: "plain", forVault: "/a/vault")

        check("plaintext mode reads a saved password", secretGet(host, "/a/vault").value == "plain", "")
        check("plaintext mode saves", secretSet(host, "/b/vault", "plain2") == nil && (try? store.loadAll())?["/b/vault"] == "plain2", "")
        check("plaintext mode deletes", secretDelete(host, "/b/vault") == nil && (try? store.loadAll())?["/b/vault"] == nil, "")
        check("plaintext mode needs no master key", keychain.masterKeyReads == 0 && keychain.storedMasterKey == nil, "")
    }

    static func checkConnectionCredentials(_ check: Check) {
        let store = makeStore("credentials")
        let keychain = FakeKeychain(masterKey: masterKey)
        let host = makeHost(store, keychain)
        let keys = ["source/abc/accessPassword", "googleDrive/refreshToken"]

        for key in keys {
            check("secretSet stores \(key)", secretSet(host, key, "token") == nil, "")
            check("secretGet reads \(key)", secretGet(host, key).value == "token", "")
        }
        check("credentials go in the Keychain under the key", Set(keychain.credentialKeys) == Set(keys), "got \(keychain.credentialKeys)")
        check("credentials stay out of the password file", !store.hasPasswords, "")
        check("credentials need no Touch ID", keychain.masterKeyReads == 0, "got \(keychain.masterKeyReads)")
        for key in keys {
            check("secretDelete removes \(key)", secretDelete(host, key) == nil && secretGet(host, key).value == nil, "")
        }
        check("secretDelete on a missing credential succeeds", secretDelete(host, keys[0]) == nil, "")
        check("a missing credential is empty, not an error", secretGet(host, keys[1]).error == nil, "")
    }

    /// One real item, removed again: the Keychain calls behind connection credentials.
    static func checkRealKeychain(_ check: Check) {
        let keychain = KeychainManager.shared
        let key = "source/imagethat-integration-test/token"
        do {
            try keychain.saveCredential("one", forKey: key)
            try keychain.saveCredential("two", forKey: key)
            let read = try keychain.credential(forKey: key)
            check("the Keychain keeps the latest credential", read == "two", "got \(String(describing: read))")
            try keychain.deleteCredential(forKey: key)
            let gone = try keychain.credential(forKey: key)
            check("a deleted credential is gone", gone == nil, "got \(String(describing: gone))")
            try keychain.deleteCredential(forKey: key)
            check("deleting a missing credential succeeds", true, "")
        } catch {
            try? keychain.deleteCredential(forKey: key)
            check("Keychain credentials", false, "\(error)")
        }
    }

    // MARK: Decoding

    static func checkJPEG(_ name: String, _ data: Data?, maxEdge: Int, _ check: Check) {
        guard let data else {
            check(name, false, "no bytes")
            return
        }
        let isJPEG = data.starts(with: [0xFF, 0xD8, 0xFF])
        let properties = CGImageSourceCreateWithData(data as CFData, nil)
            .flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }
        let width = properties?[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = properties?[kCGImagePropertyPixelHeight] as? Int ?? 0
        check(name, isJPEG && width > 0 && height > 0 && max(width, height) <= maxEdge, "jpeg=\(isJPEG) \(width)x\(height)")
    }

    static func checkImageDecoding(_ check: Check) {
        guard let png = try? Data(contentsOf: URL(fileURLWithPath: "/tmp/imagethat-test-plain/red.png")) else {
            check("read the image fixture", false, "")
            return
        }
        checkJPEG("ThumbDecoderAdapter makes a JPEG of an image", ThumbDecoderAdapter.decodeImage(png, ext: "png", maxEdge: 16), maxEdge: 16, check)

        let host = makeHost(makeStore("decode"), FakeKeychain())
        func viaCallback(_ bytes: Data) -> (Data?, String?) {
            let result = bytes.withUnsafeBytes { host.decodeImage!(host.ctx, $0.baseAddress, Int64($0.count), "png", 16) }
            defer { GocryptfsFreeDecryptResult(result) }
            return (result.data.map { Data(bytes: $0, count: Int(result.size)) }, result.error.map { String(cString: $0) })
        }
        checkJPEG("the decodeImage callback returns a JPEG", viaCallback(png).0, maxEdge: 16, check)
        let garbage = viaCallback(Data("not an image".utf8))
        check("an undecodable image has no preview and no error", garbage.0 == nil && garbage.1 == nil, "got \(garbage)")
    }

    static func checkFolderVideo(bridge: SourceBridge, check: Check) async {
        func openFiles() -> Int { (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0 }
        do {
            let folderID = try await bridge.add(typeID: "folder", values: ["path": videoFolder.path])
            let source = await GoSource.make(sourceID: folderID, name: "video")
            let items = try await source.listMedia()
            guard let clip = items.first(where: { $0.name == "clip.mp4" }) else {
                check("the video fixture is listed", false, "got \(items.map(\.name))")
                return
            }
            check("a listed video carries its content type", clip.contentType == "video/mp4", "got \(String(describing: clip.contentType))")

            let file = try await bridge.open(sourceID: folderID, path: clip.name)
            checkJPEG("ThumbDecoderAdapter makes a JPEG of a video", ThumbDecoderAdapter.decodeVideo(file: file, ext: "mp4", maxEdge: 32), maxEdge: 32, check)
            await bridge.closeFile(file)

            let viaGo = try await bridge.thumbnail(sourceID: folderID, path: clip.name, maxEdge: 32)
            checkJPEG("Go gets a video thumbnail through the decodeVideo callback", viaGo, maxEdge: 32, check)

            let before = openFiles()
            await expectReady("createPlayerItem for a fixture video becomes ready", try source.createPlayerItem(for: clip), check)
            let closed = await SlowVideoTest.waitUntil(10) { openFiles() <= before }
            check("the player's file is closed when it is released", closed, "before=\(before) now=\(openFiles())")

            try await bridge.remove(sourceID: folderID)
        } catch {
            check("video through a GoSource", false, "\(error)")
        }
    }

    /// Where AVFoundation or the app would spill media to, if anything did.
    static var videoSpillRoots: [URL] {
        var roots = [URL(fileURLWithPath: NSTemporaryDirectory()), AppPaths.cacheRoot]
        roots += FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
        return roots
    }

    static func allFiles(under roots: [URL]) -> Set<String> {
        var paths = Set<String>()
        for root in roots {
            guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else { continue }
            for case let url as URL in walker.allObjects
            where (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                paths.insert(url.path)
            }
        }
        return paths
    }

    /// Reads only files that were not there before, so other apps' caches stay unread.
    static func newFiles(containing marker: Data, under roots: [URL], excluding existing: Set<String>) -> [String] {
        allFiles(under: roots).subtracting(existing).filter { path in
            guard let bytes = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) else { return false }
            return bytes.range(of: marker) != nil
        }
    }

    /// Plays in the vault as `checkFolderVideo` does on a folder, leaving no plaintext behind.
    static func checkVaultVideo(bridge: SourceBridge, vault: GoSource, vaultID: String, vaultDir: URL, check: Check) async {
        do {
            let bytes = try Data(contentsOf: videoFolder.appendingPathComponent("clip.mp4"))
            let spillRoots = videoSpillRoots
            let existing = allFiles(under: spillRoots)
            try await vault.writeChunks(GoSourceTest.chunks(of: bytes), to: "clip.mp4", totalSize: Int64(bytes.count))
            guard let clip = try await vault.listMedia().first(where: { $0.name == "clip.mp4" }) else {
                check("the vault lists the video", false, "")
                return
            }
            let viaGo = try await bridge.thumbnail(sourceID: vaultID, path: clip.name, maxEdge: 32)
            checkJPEG("a vault video gets a thumbnail through Go", viaGo, maxEdge: 32, check)
            await expectReady("createPlayerItem for a fixture vault video becomes ready", try vault.createPlayerItem(for: clip), check)

            let leaks = GoSourceTest.filesContaining(bytes, under: [vaultDir, GoSourceTest.scratch])
            check("playing a vault video leaves no plaintext on disk", leaks.isEmpty, "found in \(leaks)")

            let spilled = newFiles(containing: bytes, under: spillRoots, excluding: existing)
            check("a vault video adds no plaintext to the temp and cache folders", spilled.isEmpty, "found in \(spilled)")
            let decoy = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("imagethat-spill-check-\(UUID().uuidString)")
            try bytes.write(to: decoy)
            let caught = newFiles(containing: bytes, under: spillRoots, excluding: existing)
            try FileManager.default.removeItem(at: decoy)
            check("the temp folder scan finds a file it should",
                  caught.map { ($0 as NSString).lastPathComponent } == [decoy.lastPathComponent], "got \(caught)")
            try await vault.deleteItem(clip)
        } catch {
            check("video in a vault", false, "\(error)")
        }
    }

    /// Passwords saved before this change, found through the key Go computes.
    static func checkSavedVaultPassword(bridge: SourceBridge, parentID: String, vaultDir: URL, check: Check) async {
        managerPasswords.deleteAll()
        await expectNoSavedPassword(bridge: bridge, parentID: parentID, check: check)

        do {
            try managerPasswords.save(password: "testpass123", forVault: vaultDir.path, masterKey: managerMasterKey)
            let vaultID = try await bridge.unlock(sourceID: parentID, root: "vault", password: "", save: false)
            let entries = try await bridge.list(sourceID: vaultID, path: "")
            check("a password saved through PasswordStore opens the vault", entries.contains { $0.name == "hello.txt" }, "got \(entries.map(\.name))")
            try await bridge.lock(sourceID: vaultID)
        } catch {
            check("a password saved through PasswordStore opens the vault", false, "\(error)")
        }

        managerKeychain.setMasterKey(nil) // drops the key the adapter is holding
        await expectNoSavedPassword(bridge: bridge, parentID: parentID, check: check)
        managerKeychain.setMasterKey(managerMasterKey)
        managerKeychain.failUnlock(with: KeychainError.userCancelled)
        await GoSourceTest.expectError("a cancelled Touch ID reaches the caller with its code", code: "cancelled", check) {
            _ = try await bridge.unlock(sourceID: parentID, root: "vault", password: "", save: false)
        }
        managerKeychain.failUnlock(with: nil)
    }

    static func expectNoSavedPassword(bridge: SourceBridge, parentID: String, check: Check) async {
        await GoSourceTest.expectError("nothing saved asks for the password", code: "wrong_password", check) {
            _ = try await bridge.unlock(sourceID: parentID, root: "vault", password: "", save: false)
        }
    }

    // MARK: Playback

    static func expectReady(_ name: String, _ make: @autoclosure () throws -> AVPlayerItem, _ check: Check) async {
        do {
            let status = await becomesReady(try make())
            check(name, status.0 == .readyToPlay, "status=\(status.0.rawValue) error=\(String(describing: status.1))")
        } catch {
            check(name, false, "\(error)")
        }
    }

    @MainActor
    static func becomesReady(_ item: AVPlayerItem) async -> (AVPlayerItem.Status, Error?) {
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        _ = await SlowVideoTest.waitUntil(30) { item.status != .unknown }
        let result = (item.status, item.error)
        player.replaceCurrentItem(with: nil)
        return result
    }

    /// An extension the system does not know plays on the caller's type alone.
    static func checkContentTypeFromCaller(_ check: Check) async {
        guard let bytes = try? Data(contentsOf: videoFolder.appendingPathComponent("clip.mp4")) else {
            check("read the video fixture", false, "")
            return
        }
        let loader = EncryptedResourceLoader(bridge: MemoryRangeReader(bytes), relativePath: "clip.insv", contentType: "video/mp4")
        let asset = AVURLAsset(url: URL(string: "imagethat-test://memory/clip.insv")!)
        asset.resourceLoader.setDelegate(loader, queue: DispatchQueue(label: "com.imagethat.test.contenttype"))
        await expectReady("the caller's content type plays an unknown extension", AVPlayerItem(asset: asset), check)
        withExtendedLifetime(loader) {}
    }
}

private final class MemoryRangeReader: EncryptedRangeReading, @unchecked Sendable {
    private let bytes: Data

    init(_ bytes: Data) {
        self.bytes = bytes
    }

    func readRange(path: String, offset: Int64, length: Int32) throws -> Data {
        bytes.subdata(in: Int(offset)..<min(Int(offset) + Int(length), bytes.count))
    }

    func fileSize(path: String) throws -> Int64 {
        Int64(bytes.count)
    }
}

// MARK: - Source UI

/// The Add Source and sidebar logic: grouping, setup validation, routing, and
/// `AppState` against the real library over scratch copies of the fixtures.
enum SourceUITest {
    typealias Check = (String, Bool, String) -> Void

    static func run(bridge: SourceBridge, check: Check) async {
        print("\n--- Source UI Tests ---")
        checkGrouping(check)
        checkSetupValidation(check)
        checkRouting(check)
        checkUnlockFailures(check)
        await checkCallLimiter(check)
        await checkAppState(bridge: bridge, check: check)
    }

    static func decodeRows(_ json: String) -> [SourceRow] {
        (try? JSONDecoder().decode([SourceRow].self, from: Data(json.utf8))) ?? []
    }

    static func decodeTypes(_ json: String) -> [SourceTypeView] {
        (try? JSONDecoder().decode([SourceTypeView].self, from: Data(json.utf8))) ?? []
    }

    static func row(_ id: String, section: String, status: String = "ready") -> String {
        #"{"SourceID":"\#(id)","Name":"\#(id)","Path":"","Icon":"folder","Section":"\#(section)","Status":"\#(status)","Removable":true}"#
    }

    static func type(_ id: String, section: String, order: Int, fields: String = "[]") -> String {
        #"{"ID":"\#(id)","Name":"\#(id)","Icon":"","Section":"\#(section)","Order":\#(order),"SingleInstance":false,"Fields":\#(fields),"CanAdd":true}"#
    }

    static func checkGrouping(_ check: Check) {
        // Listed out of order, so only `Order` can put them right.
        let types = decodeTypes("[\(type("server", section: "servers", order: 2)),\(type("folder", section: "folders", order: 0)),\(type("drive", section: "googleDrive", order: 1))]")
        check("the test types decode", types.count == 3, "got \(types)")

        let rows = decodeRows("[\(row("s1", section: "servers")),\(row("d1", section: "googleDrive")),\(row("f1", section: "folders")),\(row("f2", section: "folders"))]")
        let groups = SidebarGroup.groups(rows: rows, types: types)
        check("sections follow each type's Order", groups.map(\.section) == ["folders", "googleDrive", "servers"], "got \(groups.map(\.section))")
        check("section titles come from the section name", groups.map(\.title) == ["Folders", "Google Drive", "Servers"], "got \(groups.map(\.title))")
        check("rows keep their order within a section", groups.first?.items.map(\.sourceID) == ["f1", "f2"], "got \(groups.first?.items.map(\.sourceID) ?? [])")

        let without = SidebarGroup.groups(rows: decodeRows("[\(row("s1", section: "servers"))]"), types: types)
        check("an empty section produces no group", without.map(\.section) == ["servers"], "got \(without.map(\.section))")
        check("no rows produce no groups", SidebarGroup.groups(rows: [], types: types).isEmpty, "")

        let unknown = SidebarGroup.groups(rows: decodeRows("[\(row("x", section: "")),\(row("f1", section: "folders"))]"), types: types)
        check("a source whose type is unknown is listed last so it can be removed",
              unknown.map(\.title) == ["Folders", "Other"], "got \(unknown.map(\.title))")

        let again = SidebarGroup.groups(rows: rows, types: types)
        check("rows keep their identity when the sidebar is rebuilt", again.first?.items.first?.id == groups.first?.items.first?.id, "")
    }

    static func checkSetupValidation(_ check: Check) {
        let fields = decodeTypes("[\(type("t", section: "servers", order: 0, fields: #"[{"ID":"address","Label":"Address","Kind":"text","Required":true},{"ID":"pw","Label":"Password","Kind":"password","Required":false},{"ID":"go","Label":"Sign in","Kind":"signin","Required":false}]"#))]").first?.fields ?? []
        check("the test fields decode", fields.count == 3, "got \(fields)")
        check("an empty required field blocks setup", !SourceSetupForm.isComplete(fields: fields, values: [:]), "")
        check("a blank required field blocks setup", !SourceSetupForm.isComplete(fields: fields, values: ["address": "  "]), "")
        check("a filled required field allows setup", SourceSetupForm.isComplete(fields: fields, values: ["address": "nas.local"]), "")
    }

    static func checkUnlockFailures(_ check: Check) {
        check("a cancelled Touch ID stops without an error",
              UnlockFailureAction.of(SourceError(code: "cancelled", message: "x"), password: "") == .stop, "")
        check("no saved password prompts without an error",
              UnlockFailureAction.of(SourceError(code: "wrong_password", message: "x"), password: "") == .prompt, "")
        check("a wrong typed password reports it and prompts",
              UnlockFailureAction.of(SourceError(code: "wrong_password", message: "x"), password: "typed") == .reportAndPrompt, "")
        check("any other failure is reported",
              UnlockFailureAction.of(SourceError(code: "", message: "x"), password: "") == .report, "")
    }

    static func checkRouting(_ check: Check) {
        func item(_ status: String) -> SidebarItem { SidebarItem(row: decodeRows("[\(row("a", section: "folders", status: status))]")[0]) }
        check("a locked row unlocks", item("locked").route(vaultIsOpen: false) == .unlock, "")
        check("an offline row reports it", item("offline").route(vaultIsOpen: false) == .offline, "")
        check("a ready row browses", item("ready").route(vaultIsOpen: false) == .browse, "")
        check("a connecting row browses", item("connecting").route(vaultIsOpen: false) == .browse, "")
        var vaultFolder = item("ready")
        vaultFolder.isVaultRoot = true
        check("a vault subfolder unlocks instead of listing ciphertext", vaultFolder.route(vaultIsOpen: false) == .unlock, "")
        check("an unlocked vault subfolder browses", vaultFolder.route(vaultIsOpen: true) == .browse, "")
    }

    final class Gauge: @unchecked Sendable {
        private let lock = NSLock()
        private var running = 0
        private(set) var peak = 0
        func enter() { lock.withLock { running += 1; peak = max(peak, running) } }
        func leave() { lock.withLock { running -= 1 } }
    }

    static func checkCallLimiter(_ check: Check) async {
        let limiter = CallLimiter(limit: 8)
        let gauge = Gauge()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<64 {
                group.addTask {
                    _ = try? await limiter.run {
                        gauge.enter()
                        try await Task.sleep(for: .milliseconds(5))
                        gauge.leave()
                    }
                }
            }
        }
        check("at most the limit of calls run at once", gauge.peak == 8, "peak \(gauge.peak)")
        check("thumbnail calls are limited to 8", SourceBridge.thumbnailCallLimit == 8, "")

        let full = CallLimiter(limit: 1)
        let holder = Task { try await full.run { try await Task.sleep(for: .seconds(30)) } }
        try? await Task.sleep(for: .milliseconds(50))
        let waiter = Task { try await full.run { "ran" } }
        try? await Task.sleep(for: .milliseconds(50))
        waiter.cancel()
        let result = await waiter.result
        if case .failure(let error) = result {
            check("a cancelled wait for a slot ends at once", error is CancellationError, "got \(error)")
        } else {
            check("a cancelled wait for a slot ends at once", false, "it ran")
        }
        holder.cancel()
        _ = await holder.result
        let next = try? await full.run { "ran" }
        check("the slot is free again afterwards", next == "ran", "")
    }

    @MainActor
    static func wait(_ what: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<500 {
            if what() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return what()
    }

    @MainActor
    static func checkAppState(bridge: SourceBridge, check: Check) async {
        let fm = FileManager.default
        let scratch = GoSourceTest.scratch.appendingPathComponent("appstate")
        let plain = scratch.appendingPathComponent("plain")
        let vaultFolder = scratch.appendingPathComponent("rootvault")
        let nesting = scratch.appendingPathComponent("nesting")
        let goneLater = scratch.appendingPathComponent("gone-later")
        do {
            try fm.createDirectory(at: nesting, withIntermediateDirectories: true)
            try fm.copyItem(at: URL(fileURLWithPath: "/tmp/imagethat-test-plain"), to: plain)
            try fm.createDirectory(at: plain.appendingPathComponent("album"), withIntermediateDirectories: true)
            try fm.copyItem(at: URL(fileURLWithPath: "/tmp/imagethat-test/vault"), to: vaultFolder)
            try fm.copyItem(at: URL(fileURLWithPath: "/tmp/imagethat-test/vault"), to: nesting.appendingPathComponent("inner"))
            try fm.createDirectory(at: goneLater, withIntermediateDirectories: true)
        } catch {
            check("set up the AppState folders", false, "\(error)")
            return
        }

        let state = AppState()
        var go: GoSource? { state.mediaSource as? GoSource }
        func rowCount() -> Int { bridge.rows.count }
        func row(_ path: String) -> SourceRow? { bridge.rows.first { $0.path == path } }

        do {
            // A folder opens through a GoSource and is selected.
            try await state.addSource(typeID: "folder", values: ["path": plain.path])
            var opened = await wait { go?.rootDisplayName == "plain" && state.mediaItems.count == 3 }
            check("adding a folder opens it", opened, "items \(state.mediaItems.map(\.name))")
            let plainID = go?.sourceID
            check("adding a folder selects its row", state.selectedSidebarItem?.sourceID == plainID && plainID != nil, "")
            check("a folder is not a vault", !state.isVaultOpen, "")
            check("the row is grouped in the sidebar", state.sidebarGroups.first { $0.section == "folders" }?.items.contains { $0.sourceID == plainID } == true,
                  "got \(state.sidebarGroups.map(\.section))")
            check("a source with no actions shows none", state.sourceActions.isEmpty, "")
            let shownRoot = await wait { state.sidebarGroups.flatMap(\.items).first { $0.sourceID == plainID }?.children.map(\.name) == ["album"] }
            check("opening a source lists its subfolders in the sidebar", shownRoot, "")
            let selection = state.selectedSidebarItem

            let before = rowCount()
            try await state.addSource(typeID: "folder", values: ["path": plain.path])
            check("a duplicate add adds no row", rowCount() == before, "got \(rowCount())")
            check("a duplicate add keeps the existing row selected", state.selectedSidebarItem?.id == selection?.id, "")

            // A subfolder inside a known folder is reached without a new row.
            let rowsBefore = rowCount()
            state.openFavorite(url: plain.appendingPathComponent("album"))
            let albumShown = await wait { go?.currentPath == "album" && go?.sourceID == plainID }
            check("a favorite inside a saved folder opens in it", albumShown, "path \(go?.currentPath ?? "nil")")
            check("that favorite adds nothing to the sidebar", rowCount() == rowsBefore, "")

            // A folder that is a vault: a silent try, then the prompt.
            let shownBefore = go?.sourceID
            try await state.addSource(typeID: "folder", values: ["path": vaultFolder.path])
            var prompted = await wait { state.showVaultUnlock }
            check("a vault with no saved password asks for it", prompted, "error \(state.errorMessage ?? "none")")
            check("the silent try shows no error", state.errorMessage == nil, "got \(state.errorMessage ?? "")")
            check("the prompt names the vault", state.pendingVaultDisplayName == "rootvault", "got \(state.pendingVaultDisplayName ?? "nil")")
            check("nothing is listed while it is locked", go?.sourceID == shownBefore, "")
            let vaultRow = row(vaultFolder.path)
            check("a vault folder's row is locked", vaultRow?.status == .locked, "got \(String(describing: vaultRow?.status))")

            state.showVaultUnlock = false
            state.unlockVault(password: "nope", saveToKeychain: false)
            prompted = await wait { state.showVaultUnlock && state.errorMessage != nil }
            check("a wrong password reports it and asks again", prompted, "error \(state.errorMessage ?? "none")")

            state.errorMessage = nil
            state.showVaultUnlock = false
            state.unlockVault(password: "testpass123", saveToKeychain: true)
            opened = await wait { go?.isVault == true && state.mediaItems.map(\.name) == ["test_image.png"] }
            check("the right password opens the vault", opened, "items \(state.mediaItems.map(\.name)) error \(state.errorMessage ?? "none")")
            check("the current source reports a vault", state.isVaultOpen, "")
            let openVault = go?.sourceID
            check("a child of a vault source is a vault", (go?.source(at: "x") as? GoSource)?.isVault == true, "")

            if let vaultRow {
                state.open(row: vaultRow)
                let same = await wait { go?.sourceID == openVault && !state.isLoading }
                check("an unlocked vault reopens without a prompt", same && !state.showVaultUnlock, "")
            }

            // A Finder drop onto the unlocked vault's own row imports into it,
            // from a folder that is not a saved source.
            if let openVault, let unlockedRow = row(vaultFolder.path) {
                var inVault: [String] = []
                func vaultHas(_ name: String) async -> Bool {
                    await wait {
                        Task { inVault = ((try? await bridge.list(sourceID: openVault, path: "")) ?? []).map(\.name) }
                        return inVault.contains(name)
                    }
                }
                let outside = scratch.appendingPathComponent("outside")
                try? fm.createDirectory(at: outside, withIntermediateDirectories: true)
                try? fm.copyItem(at: plain.appendingPathComponent("blue.png"), to: outside.appendingPathComponent("finder.png"))
                let dropped = state.dropFiles([outside.appendingPathComponent("finder.png")], onto: SidebarItem(row: unlockedRow))
                check("a Finder drop onto an unlocked vault row is accepted", dropped, "")
                var arrived = await vaultHas("finder.png")
                check("a Finder drop onto an unlocked vault row imports the file", arrived, "got \(inVault)")
                check("a Finder import runs as a Go batch", state.transfers.batches.contains { $0.files.map(\.name) == ["finder.png"] },
                      "\(state.transfers.batches.map(\.title))")

                // A drag from another source's row is copied in.
                if let plainID, let transfer = MediaTransfer(for: MediaItem(name: "red.png",
                        url: URL(string: "imagethat-source://\(plainID)/red.png")!, mediaType: .image),
                        source: await GoSource.make(sourceID: plainID, name: "plain")) {
                    check("a drag carries its source and path", transfer.sourceID == plainID && transfer.path == "red.png", "")
                    check("a drag onto another source's row is taken",
                          state.handleTransferDrop(transfer, to: SidebarItem(row: unlockedRow)), "")
                    arrived = await vaultHas("red.png")
                    check("a drag between sources copies the file", arrived, "got \(inVault)")
                    check("a copy between sources leaves the original",
                          fm.fileExists(atPath: plain.appendingPathComponent("red.png").path), "")
                } else {
                    check("a GoSource item can be dragged", false, "")
                }
                try? await bridge.delete(sourceID: openVault, path: "red.png")
                try? await bridge.delete(sourceID: openVault, path: "finder.png")

                // Nothing decrypted is dragged onto a plain folder.
                if let plainRow = row(plain.path) {
                    check("a drag out of a vault onto a plain folder is refused",
                          !state.handleTransferDrop(MediaTransfer(sourceID: openVault, path: "test_image.png"),
                                                    to: SidebarItem(row: plainRow)), "")
                }

                // A drag within the vault moves the file.
                try? await bridge.mkdir(sourceID: openVault, path: "sub")
                state.open(row: unlockedRow)
                var sub: SidebarItem? {
                    state.sidebarGroups.flatMap(\.items).first { $0.id == SidebarItem(row: unlockedRow).id }?
                        .children.first { $0.name == "sub" }
                }
                _ = await wait { sub != nil }
                if let sub {
                    let taken = state.handleTransferDrop(MediaTransfer(sourceID: openVault, path: "test_image.png"), to: sub)
                    check("a drag within a vault is taken", taken, "")
                    var inSub: [String] = []
                    let moved = await wait {
                        Task { inSub = ((try? await bridge.list(sourceID: openVault, path: "sub")) ?? []).map(\.name) }
                        return inSub.contains("test_image.png")
                    }
                    check("a drag within a vault moves the file", moved, "got \(inSub)")
                    check("a move is not a copy batch",
                          !state.transfers.batches.contains { $0.files.map(\.name) == ["test_image.png"] }, "")
                    try? await bridge.rename(sourceID: openVault, from: "sub/test_image.png", to: "test_image.png")
                } else {
                    check("a vault subfolder is in the sidebar", false, "")
                }
                try? await bridge.delete(sourceID: openVault, path: "sub")
            }

            // Plain to plain: a copy between sources, a move within one.
            let otherPlain = scratch.appendingPathComponent("other-plain")
            try fm.createDirectory(at: otherPlain, withIntermediateDirectories: true)
            _ = try await bridge.add(typeID: "folder", values: ["path": otherPlain.path])
            _ = try await bridge.loadRows()
            if let plainID, let otherRow = row(otherPlain.path) {
                let taken = state.handleTransferDrop(MediaTransfer(sourceID: plainID, path: "red.png"), to: SidebarItem(row: otherRow))
                check("a drag onto another plain folder is taken", taken, "")
                let copied = await wait { fm.fileExists(atPath: otherPlain.appendingPathComponent("red.png").path) }
                check("a drag between plain folders copies the file",
                      copied && fm.fileExists(atPath: plain.appendingPathComponent("red.png").path), "")
            } else {
                check("a second plain folder is listed", false, "")
            }
            if let plainID, let album = state.sidebarGroups.flatMap(\.items).first(where: { $0.sourceID == plainID })?
                .children.first(where: { $0.name == "album" }) {
                let moved = state.handleTransferDrop(MediaTransfer(sourceID: plainID, path: "green.png"), to: album)
                check("a drag within a plain folder is taken", moved, "")
                let landed = await wait { fm.fileExists(atPath: plain.appendingPathComponent("album/green.png").path) }
                check("a drag within a plain folder moves the file",
                      landed && !fm.fileExists(atPath: plain.appendingPathComponent("green.png").path), "")
                try? fm.moveItem(at: plain.appendingPathComponent("album/green.png"), to: plain.appendingPathComponent("green.png"))
            } else {
                check("the album subfolder is in the sidebar", false, "")
            }

            // A saved password opens silently, once the vault is locked.
            if let openVault { try await bridge.lock(sourceID: openVault) }
            _ = try await bridge.loadRows()
            let quiet = AppState()
            var quietGo: GoSource? { quiet.mediaSource as? GoSource }
            if let locked = row(vaultFolder.path) {
                quiet.open(row: locked)
                let silent = await wait { quietGo?.isVault == true }
                check("a saved password opens the vault silently", silent && !quiet.showVaultUnlock, "error \(quiet.errorMessage ?? "none")")
                if let id = quietGo?.sourceID { try await bridge.lock(sourceID: id) }
            }

            // A subfolder that is a vault unlocks on its parent source.
            try await state.addSource(typeID: "folder", values: ["path": nesting.path])
            let nestingID = row(nesting.path)?.sourceID
            let listed = await wait {
                state.sidebarGroups.flatMap(\.items).first { $0.sourceID == nestingID }?.children.first?.isVaultRoot == true
            }
            check("a vault subfolder is marked in the sidebar", listed, "")
            let child = state.sidebarGroups.flatMap(\.items).first { $0.sourceID == nestingID }?.children.first
            if let child {
                state.navigateToSidebarItem(child)
                prompted = await wait { state.showVaultUnlock }
                check("clicking a vault subfolder asks for its password", prompted, "error \(state.errorMessage ?? "none")")
                state.showVaultUnlock = false
                state.unlockVault(password: "testpass123", saveToKeychain: false)
                opened = await wait { go?.isVault == true && state.mediaItems.map(\.name) == ["test_image.png"] }
                check("a vault subfolder opens through its parent", opened, "error \(state.errorMessage ?? "none")")
            }

            // Offline rows explain themselves, and can still be removed.
            try await state.addSource(typeID: "folder", values: ["path": goneLater.path])
            _ = await wait { go?.rootDisplayName == "gone-later" }
            try fm.removeItem(at: goneLater)
            await bridge.restore()
            _ = try await bridge.loadRows()
            let offline = row(goneLater.path)
            check("a missing folder's row is offline", offline?.status == .offline, "got \(String(describing: offline?.status))")
            if let offline {
                state.open(row: offline)
                let told = await wait { state.errorMessage != nil }
                check("clicking an offline row explains it", told && state.errorMessage == "This folder isn't available right now",
                      "got \(state.errorMessage ?? "none")")
                check("clicking an offline row clears the selection, so it can be clicked again", state.selectedSidebarItem == nil, "")
                state.errorMessage = nil

                try fm.createDirectory(at: goneLater, withIntermediateDirectories: true)
                state.open(row: offline)
                let back = await wait { go?.rootDisplayName == "gone-later" && row(goneLater.path)?.status == .ready }
                check("a folder that came back opens again", back && state.errorMessage == nil, "error \(state.errorMessage ?? "none")")
                try fm.removeItem(at: goneLater)
                await bridge.restore()
                _ = try await bridge.loadRows()

                if let current = row(goneLater.path) {
                    state.removeSource(row: current)
                    let gone = await wait { row(goneLater.path) == nil && state.mediaSource == nil }
                    check("an offline row can be removed, and what it showed goes", gone, "error \(state.errorMessage ?? "none")")
                }
            }

            // Whether a saved place is a vault cannot be told: nothing is listed.
            let stale = scratch.appendingPathComponent("stale")
            try fm.createDirectory(at: stale.appendingPathComponent("sub"), withIntermediateDirectories: true)
            let staleID = try await bridge.add(typeID: "folder", values: ["path": stale.path])
            _ = try await bridge.loadRows()
            try fm.removeItem(at: stale)
            let blind = AppState()
            if let locked = row(vaultFolder.path) {
                let dropped = blind.dropFiles([plain.appendingPathComponent("red.png")], onto: SidebarItem(row: locked))
                check("a Finder drop onto a locked vault row is refused", !dropped, "")
            }
            blind.openFavorite(url: stale.appendingPathComponent("sub"))
            let reported = await wait { blind.errorMessage != nil }
            try? await Task.sleep(for: .milliseconds(200))
            check("a failed vault check is reported", reported, "")
            check("a failed vault check browses nothing", blind.mediaSource == nil && !blind.isLoading && !blind.showVaultUnlock, "")
            try await bridge.remove(sourceID: staleID)

            for path in [plain.path, vaultFolder.path, nesting.path, otherPlain.path] {
                if let leftover = row(path) { try await bridge.remove(sourceID: leftover.sourceID) }
            }
        } catch {
            check("AppState source flow", false, "\(error)")
        }
    }
}
