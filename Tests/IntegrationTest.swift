import Foundation
import AppKit
import AVFoundation
import ImageThatCore

@main
struct IntegrationTest {
    static func main() async {
        // `IntegrationTest viewer-ui <folder> <output>` drives the viewer in a
        // window instead of running the logic tests.
        if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "viewer-ui" {
            ViewerUITest.run(folder: CommandLine.arguments[2], output: CommandLine.arguments[3])
            exit(0)
        }
        // `IntegrationTest auto-report <photos> <output>` checks Auto on real photos.
        if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "auto-report" {
            AutoReport.run(folder: CommandLine.arguments[2], output: CommandLine.arguments[3])
            exit(0)
        }
        if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "copy-ui" {
            CopyUITest.run(folder: CommandLine.arguments[2], output: CommandLine.arguments[3])
        }

        // `IntegrationTest ai-ui <installed models dir> <output>` saves pictures of the AI panel.
        if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "ai-ui" {
            await AIEditTest.renders(modelsDir: CommandLine.arguments[2], output: CommandLine.arguments[3])
            exit(0)
        }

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

        // `IntegrationTest ai-edit` runs only the AI edit tests; with
        // `<models dir> <photo> <output png>` it also does a real edit.
        if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "ai-edit" {
            await AIEditTest.run { check($0, $1, $2) }
            if CommandLine.arguments.count == 5 {
                await AIEditTest.real(modelsDir: CommandLine.arguments[2], photo: CommandLine.arguments[3],
                                      output: CommandLine.arguments[4]) { check($0, $1, $2) }
            }
            print("\n=== Results: \(passed) passed, \(failed) failed ===")
            exit(failed > 0 ? 1 : 0)
        }

        // `IntegrationTest next-video` runs only the next-video test.
        if CommandLine.arguments.dropFirst() == ["next-video"] {
            await NextVideoTest.run { check($0, $1, $2) }
            exit(failed > 0 ? 1 : 0)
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

            // A marker that cannot occur in ciphertext by accident.
            var payload = Data()
            for i in 0..<(3 * 1024 * 1024 + 123) { payload.append(UInt8((i * 7 + 3) & 0xff)) }
            let marker = payload.subdata(in: 4096..<4160)

            let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("imagethat-import-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: scratch) }
            let sourceFile = scratch.appendingPathComponent("payload.bin")
            try payload.write(to: sourceFile)
            let skippedFirst = try await GocryptfsTransfer.copy(from: .file(sourceFile), to: .vault(bridge, "imported.bin"))
            check("an import is copied, not skipped", !skippedFirst)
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

            // The same file again is left alone; a different one of the same
            // size under that name is a conflict, and the first stays.
            let skippedAgain = try await GocryptfsTransfer.copy(from: .file(sourceFile), to: .vault(bridge, "imported.bin"))
            check("an identical file already there is skipped", skippedAgain)
            var other = payload
            other[100] ^= 0xff
            let otherFile = scratch.appendingPathComponent("other.bin")
            try other.write(to: otherFile)
            do {
                try await GocryptfsTransfer.copy(from: .file(otherFile), to: .vault(bridge, "imported.bin"))
                check("a different file under the same name is a conflict", false, "copied")
            } catch is TransferConflict {
                check("a different file under the same name is a conflict", true)
            }
            check("the file already there is untouched", (try bridge.decryptFile(path: "imported.bin")) == payload)

            // An import whose source can't be read leaves no entry behind.
            do {
                try await GocryptfsTransfer.copy(from: .file(scratch.appendingPathComponent("missing.bin")),
                                                 to: .vault(bridge, "aborted.bin"))
                check("failed import throws", false)
            } catch {
                check("failed import throws", true)
            }
            let names = Set(try bridge.listDirectory().map(\.name))
            check("aborted import leaves no entry", !names.contains("aborted.bin"), "got \(names)")

            // A vault file exported to a plain folder arrives whole.
            let exported = try await GocryptfsTransfer.copy(from: .vault(bridge, "imported.bin"),
                                                            to: .dir(root: scratch, path: "export/imported.bin"))
            check("an export to a plain folder is copied", !exported)
            check("the exported file matches", (try? Data(contentsOf: scratch.appendingPathComponent("export/imported.bin"))) == payload)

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

        // === Test 7: Viewer zoom and pan ===
        ViewerZoomTest.run { check($0, $1, $2) }

        // === Test 8: Copy to the clipboard ===
        await CopyTest.run { check($0, $1, $2) }

        // === Test 9: Edit recipes and looks ===
        await EditRecipeTest.run { check($0, $1, $2) }

        // === Test 10: Auto ===
        await AutoEnhanceTest.run { check($0, $1, $2) }

        // === Test 11: Next video in the viewer ===
        await NextVideoTest.run { check($0, $1, $2) }

        // === Test 12: AI edits (no model needed) ===
        await AIEditTest.run { check($0, $1, $2) }

        // === Summary ===
        print("\n=== Results: \(passed) passed, \(failed) failed ===")
        if failed > 0 {
            exit(1)
        }
    }
}
