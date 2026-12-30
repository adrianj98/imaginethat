import Foundation
import CLibGocryptfs

/// A vault advertised by an imagethat-web server.
public struct RemoteVault: Decodable, Sendable, Hashable {
    public let id: String
    public let name: String
    public let unlocked: Bool
}

/// One entry of a decrypted directory listing from the server.
public struct RemoteEntry: Decodable, Sendable {
    public let name: String
    public let isDir: Bool
    public let size: Int64
}

public enum RemoteServerError: LocalizedError {
    case badResponse
    case invalidServerURL
    case wrongPassword
    case accessPasswordRequired
    case wrongAccessPassword
    case vaultLocked
    case unreachable
    case http(status: Int, message: String)

    public var errorDescription: String? {
        switch self {
        case .badResponse: return "The server sent an unexpected response"
        case .invalidServerURL: return "Enter a server address like https://nas.local:8347"
        case .wrongPassword: return "Wrong password"
        case .accessPasswordRequired: return "This server needs its access password"
        case .wrongAccessPassword: return "Wrong server access password"
        case .vaultLocked: return "The vault is locked"
        case .unreachable: return "The server could not be reached"
        case .http(_, let message): return "Server: \(message)"
        }
    }
}

extension RemoteServerError {
    /// A negative return code of the engine's server calls (see libgocryptfs.h).
    init(code rc: Int32) {
        switch rc {
        case -2: self = .wrongPassword
        case -7: self = .wrongAccessPassword
        case -8: self = .vaultLocked
        default: self = .unreachable
        }
    }
}

/// How an imagethat-web server works (its -mode flag).
public enum RemoteServerMode: Sendable {
    /// The server unlocks vaults and sends plaintext.
    case serverDecrypt
    /// The server sends only ciphertext behind an access password; vaults are
    /// unlocked and decrypted on this Mac.
    case clientDecrypt
}

/// Talks to an imagethat-web server (webserver/ in this repo).
///
/// A server-decrypt server decrypts; this client only ever sees plaintext in
/// memory. The URLSession is ephemeral with no URL cache, so neither responses
/// nor the session cookie that holds the unlocked vaults reach the disk.
///
/// A client-decrypt server never sees a vault password: the client logs in
/// with the server's access password and `unlock` opens the vault here. That
/// side runs in the Go engine, the same code the Android app uses: one
/// engine connection per client (GocryptfsServerNew) asks the server's mode,
/// logs in, lists and logs out, and opens vaults over the server's
/// ciphertext endpoints (GocryptfsServerOpenVault), decrypting in this
/// process. Reads then go to that session; writes are refused.
public final class RemoteServerClient: @unchecked Sendable {
    public let baseURL: URL
    private let session: URLSession
    /// The engine's connection to this server; 0 when it refused the URL.
    let handle: Int32

    private let lock = NSLock()
    // vault ID → password, in memory only. The server locks idle sessions
    // (default 30 min); with this the client re-unlocks instead of failing.
    private var passwords: [String: String] = [:]
    // Client-decrypt servers: whether the engine connection is logged in
    // (it keeps the access password in memory to log in again after the
    // server's idle timeout), and the open vaults.
    private var mode: RemoteServerMode?
    private var loggedIn = false
    private var bridges: [String: GocryptfsBridge] = [:]
    /// When the server last said a file of saved edits isn't there.
    private var noEdits: [String: Date] = [:]
    /// Counts files written, which may be saved edits.
    private var editWrites = 0

    public init(baseURL: URL) {
        self.baseURL = baseURL
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpShouldSetCookies = true
        config.httpCookieAcceptPolicy = .always
        config.timeoutIntervalForRequest = 60
        self.session = URLSession(configuration: config)
        // No certificate pinning on the Mac: the pin is "".
        let id = baseURL.absoluteString.withCString { b in
            "".withCString { pin in GocryptfsServerNew(UnsafeMutablePointer(mutating: b), UnsafeMutablePointer(mutating: pin)) }
        }
        self.handle = max(id, 0)
    }

    deinit {
        session.invalidateAndCancel()
        if handle > 0 { GocryptfsServerFree(handle) }
    }

    /// Runs a blocking engine call with the connection handle, off the caller's thread.
    private func engine<T: Sendable>(_ body: @escaping @Sendable (Int32) throws -> T) async throws -> T {
        let handle = self.handle
        guard handle > 0 else { throw RemoteServerError.invalidServerURL }
        return try await Task.detached { try body(handle) }.value
    }

    // MARK: - Mode and login

    /// Asks the server how it works. Servers older than the mode switch have
    /// no /api/info and decrypt themselves.
    public func serverMode() async throws -> RemoteServerMode {
        if let mode = lock.withLock({ self.mode }) { return mode }
        let rc = try await engine { GocryptfsServerGetMode($0) }
        let mode: RemoteServerMode
        switch rc {
        case 0: mode = .serverDecrypt
        case 1: mode = .clientDecrypt
        default: throw RemoteServerError(code: rc)
        }
        lock.withLock { self.mode = mode }
        return mode
    }

    public var isClientDecrypt: Bool {
        lock.withLock { mode == .clientDecrypt }
    }

    public var hasAccessPassword: Bool {
        lock.withLock { loggedIn }
    }

    /// Logs in to a client-decrypt server with its access password.
    public func login(accessPassword: String) async throws {
        let rc = try await engine { h in
            accessPassword.withCString { GocryptfsServerLogin(h, UnsafeMutablePointer(mutating: $0)) }
        }
        guard rc == 0 else { throw RemoteServerError(code: rc) }
        lock.withLock { loggedIn = true }
    }

    // MARK: - Vaults

    public func listVaults() async throws -> [RemoteVault] {
        if isClientDecrypt { return try await listVaultsLocally() }
        struct Response: Decodable { let vaults: [RemoteVault]? }
        let (data, _) = try await send(request("api/vaults"))
        return try decode(Response.self, data).vaults ?? []
    }

    /// Client-decrypt: the engine connection lists the vaults (logging in
    /// again after the server's idle timeout).
    private func listVaultsLocally() async throws -> [RemoteVault] {
        let data: Data
        do {
            data = try await engine { h in
                let result = GocryptfsServerVaults(h)
                defer { GocryptfsFreeDecryptResult(result) }
                if let errPtr = result.error {
                    // "locked:" means not logged in, or the login no longer works.
                    if String(cString: errPtr).hasPrefix("locked:") { throw RemoteServerError.accessPasswordRequired }
                    throw RemoteServerError.http(status: 0, message: String(cString: errPtr))
                }
                guard let dataPtr = result.data, result.size > 0 else { return Data() }
                return Data(bytes: dataPtr, count: Int(result.size))
            }
        } catch RemoteServerError.accessPasswordRequired {
            lock.withLock { loggedIn = false }
            throw RemoteServerError.accessPasswordRequired
        }
        // The engine reports id and name only; the server holds nothing open
        // here, this client does.
        struct Listed: Decodable { let id: String; let name: String }
        let vaults = try decode([Listed].self, data)
        let open = lock.withLock { Set(bridges.keys) }
        return vaults.map { RemoteVault(id: $0.id, name: $0.name, unlocked: open.contains($0.id)) }
    }

    public func unlock(vaultID: String, password: String) async throws {
        if try await serverMode() == .clientDecrypt {
            try await unlockLocally(vaultID: vaultID, password: password)
            return
        }
        var req = request("api/vaults/\(vaultID)/unlock", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(["password": password])
        let (data, response) = try await session.data(for: req)
        let http = try httpResponse(response)
        if http.statusCode == 401 { throw RemoteServerError.wrongPassword }
        try check(http, data)
        lock.withLock { passwords[vaultID] = password }
        // Copies run in the Go engine on its own connection, so it unlocks
        // the vault too, and unlocks again by itself when the server locks
        // an idle session.
        let rc = try await engine { h in
            vaultID.withCString { v in
                password.withCString { p in
                    GocryptfsServerUnlock(h, UnsafeMutablePointer(mutating: v), UnsafeMutablePointer(mutating: p))
                }
            }
        }
        if rc != 0 { throw RemoteServerError(code: rc) }
    }

    /// Client-decrypt: opens the vault in this process over the logged-in
    /// engine connection, so the vault password goes only to scrypt here.
    private func unlockLocally(vaultID: String, password: String) async throws {
        guard hasAccessPassword else { throw RemoteServerError.accessPasswordRequired }
        do {
            let bridge = try await openVault(vaultID: vaultID, password: password,
                                             cacheDir: GocryptfsNetworkCache.directory)
            lock.withLock { bridges[vaultID] = bridge }
        } catch RemoteServerError.wrongAccessPassword, RemoteServerError.vaultLocked {
            // The server's session expired and logging in again failed.
            lock.withLock { loggedIn = false }
            throw RemoteServerError.wrongAccessPassword
        }
    }

    /// Opens the vault over the server's ciphertext endpoints with the engine
    /// connection and decrypts it here; writes are encrypted here and the
    /// server gets only ciphertext. With a
    /// `cacheDir` (the network cache), what it reads is kept there as
    /// ciphertext. A client-decrypt server needs `login` first; a
    /// server-decrypt one is asked to unlock the vault for the connection.
    /// Blocks on the network and scrypt, off the caller's thread.
    public func openVault(vaultID: String, password: String, cacheDir: URL?) async throws -> GocryptfsBridge {
        let dir = cacheDir?.path ?? ""
        let id = try await engine { h in
            vaultID.withCString { v in
                password.withCString { p in
                    dir.withCString { d in
                        GocryptfsServerOpenVault(h, UnsafeMutablePointer(mutating: v), UnsafeMutablePointer(mutating: p),
                                                 UnsafeMutablePointer(mutating: d))
                    }
                }
            }
        }
        switch id {
        case -1: throw GocryptfsError.configNotFound
        case let id where id > 0: return GocryptfsBridge(sessionID: id, vaultPath: baseURL.appendingPathComponent(vaultID))
        default: throw RemoteServerError(code: id)
        }
    }

    public func lock(vaultID: String) async throws {
        lock.withLock {
            passwords[vaultID] = nil
            bridges[vaultID] = nil
        }
        if isClientDecrypt { return }
        // The engine's connection, which copies use, has its own session.
        _ = try? await engine { h in vaultID.withCString { GocryptfsServerLock(h, UnsafeMutablePointer(mutating: $0)) } }
        _ = try await send(request("api/vaults/\(vaultID)/lock", method: "POST"))
    }

    /// Ends this client's server session, locking every vault it opened.
    public func logout() async throws {
        let clientDecrypt = isClientDecrypt
        let unlocked = lock.withLock { Array(passwords.keys) }
        for vaultID in unlocked {
            _ = try? await engine { h in vaultID.withCString { GocryptfsServerLock(h, UnsafeMutablePointer(mutating: $0)) } }
        }
        lock.withLock {
            passwords.removeAll()
            bridges.removeAll()
            loggedIn = false
        }
        if clientDecrypt {
            let rc = try await engine { GocryptfsServerLogout($0) }
            guard rc == 0 else { throw RemoteServerError(code: rc) }
            return
        }
        _ = try await send(request("api/logout", method: "POST"))
    }

    /// The local session of a vault on a client-decrypt server, or nil on a
    /// server-decrypt server (which decrypts itself).
    private func localVault(_ vaultID: String) throws -> GocryptfsBridge? {
        try lock.withLock {
            guard mode == .clientDecrypt else { return nil }
            guard let bridge = bridges[vaultID] else { throw RemoteServerError.vaultLocked }
            return bridge
        }
    }

    /// The session that encrypts on this Mac, on a client-decrypt server.
    public func engineBridge(vaultID: String) -> GocryptfsBridge? {
        (try? localVault(vaultID)) ?? nil
    }

    /// Runs a blocking Go library call away from the caller's thread.
    private func offThread<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await BlockingReads.run(body)
    }

    // MARK: - Photos without saved edits

    /// How long "no saved edits" is believed. Another device may add some.
    private static let noEditsFor: TimeInterval = 300

    /// Whether the server said a moment ago that there is no file of saved
    /// edits at `path`. The thumbnail asks; opening the photo needn't again.
    private func knownWithoutEdits(vaultID: String, path: String) -> Bool {
        lock.withLock { noEdits["\(vaultID)/\(path)"].map { Date().timeIntervalSince($0) < Self.noEditsFor } ?? false }
    }

    /// A file of saved edits, or nil when the server says there is none.
    /// Throws when it can't be told, such as when the server is out of reach.
    func savedEdits(vaultID: String, path: String) async throws -> Data? {
        if knownWithoutEdits(vaultID: vaultID, path: path) { return nil }
        let before = lock.withLock { editWrites }
        do {
            return try await fileData(vaultID: vaultID, path: path)
        } catch where Self.isNotFound(error) {
            // Unless some were saved while the answer was on its way.
            lock.withLock { if editWrites == before { noEdits["\(vaultID)/\(path)"] = Date() } }
            return nil
        }
    }

    private static func isNotFound(_ error: Error) -> Bool {
        switch error {
        case GocryptfsError.decryptFailed(let message): return message.contains("no such file or directory") || message.contains("not found")
        case RemoteServerError.http(let status, _): return status == 404
        default: return false
        }
    }

    private func forgetWithoutEdits(_ vaultID: String, _ path: String) {
        lock.withLock {
            editWrites += 1
            noEdits["\(vaultID)/\(path)"] = nil
        }
    }

    // MARK: - Reading

    public func list(vaultID: String, path: String) async throws -> [RemoteEntry] {
        if let bridge = try localVault(vaultID) {
            return try await offThread {
                try bridge.listDirectory(path: path).map { RemoteEntry(name: $0.name, isDir: $0.isDirectory, size: $0.size) }
            }
        }
        struct Response: Decodable { let entries: [RemoteEntry]? }
        let (data, _) = try await vaultRequest(vaultID) {
            self.request("api/vaults/\(vaultID)/list", query: ["path": path])
        }
        return try decode(Response.self, data).entries ?? []
    }

    public func fileSize(vaultID: String, path: String) async throws -> Int64 {
        if let bridge = try localVault(vaultID) {
            return try await offThread { try bridge.fileSize(path: path) }
        }
        let (_, response) = try await vaultRequest(vaultID) {
            self.request("api/vaults/\(vaultID)/file", method: "HEAD", query: ["path": path])
        }
        guard response.expectedContentLength >= 0 else { throw RemoteServerError.badResponse }
        return response.expectedContentLength
    }

    public func fileData(vaultID: String, path: String) async throws -> Data {
        if let bridge = try localVault(vaultID) {
            return try await offThread { try bridge.decryptFile(path: path) }
        }
        return try await vaultRequest(vaultID) {
            self.request("api/vaults/\(vaultID)/file", query: ["path": path])
        }.0
    }

    /// Reads up to `length` bytes at `offset`; returns fewer at EOF and none past it.
    public func readRange(vaultID: String, path: String, offset: Int64, length: Int) async throws -> Data {
        guard length > 0 else { return Data() }
        if let bridge = try localVault(vaultID) {
            return try await offThread { try bridge.readRange(path: path, offset: offset, length: Int32(length)) }
        }
        let (data, response) = try await vaultRequest(vaultID, accept: [200, 206, 416]) {
            var req = self.request("api/vaults/\(vaultID)/file", query: ["path": path])
            req.setValue("bytes=\(offset)-\(offset + Int64(length) - 1)", forHTTPHeaderField: "Range")
            return req
        }
        switch response.statusCode {
        case 206: return data
        case 416: return Data()
        default:
            // The server ignored the Range header and sent the whole file.
            guard offset < data.count else { return Data() }
            return data.subdata(in: Int(offset)..<min(data.count, Int(offset) + length))
        }
    }

    /// A server-rendered JPEG thumbnail, or nil when the server has no decoder
    /// for this file (HEIC, RAW, or video without ffmpeg).
    public func thumbnail(vaultID: String, path: String, size: Int) async throws -> Data? {
        // A client-decrypt server has no plaintext to thumbnail; the caller
        // renders one from the decrypted file.
        if try localVault(vaultID) != nil { return nil }
        let (data, response) = try await vaultRequest(vaultID, accept: [200, 204]) {
            self.request("api/vaults/\(vaultID)/thumb", query: ["path": path, "size": String(size)])
        }
        return response.statusCode == 204 || data.isEmpty ? nil : data
    }

    // MARK: - Writing

    // On a client-decrypt server every write goes through the vault's local
    // session: it encrypts here and sends the server only ciphertext (the
    // server's raw write endpoints).

    public func mkdir(vaultID: String, path: String) async throws {
        if let bridge = try localVault(vaultID) {
            return try await offThread { try bridge.mkdir(path: path) }
        }
        _ = try await vaultRequest(vaultID) {
            try self.jsonRequest("api/vaults/\(vaultID)/mkdir", body: ["path": path])
        }
    }

    /// Renames or relocates an entry; `to` is the full destination path.
    public func move(vaultID: String, from: String, to: String) async throws {
        try await moveEntry(vaultID: vaultID, from: from, to: to)
        forgetWithoutEdits(vaultID, to)
    }

    private func moveEntry(vaultID: String, from: String, to: String) async throws {
        if let bridge = try localVault(vaultID) {
            return try await offThread { try bridge.move(from: from, to: to) }
        }
        _ = try await vaultRequest(vaultID) {
            try self.jsonRequest("api/vaults/\(vaultID)/move", body: ["from": from, "to": to])
        }
    }

    /// Deletes a file, or a directory with everything in it.
    public func delete(vaultID: String, path: String) async throws {
        if let bridge = try localVault(vaultID) {
            // The engine's delete takes a file or a whole directory tree.
            return try await offThread { try bridge.deleteDirectory(path: path) }
        }
        _ = try await vaultRequest(vaultID) {
            self.request("api/vaults/\(vaultID)/entry", method: "DELETE", query: ["path": path])
        }
    }

    /// Uploads an in-memory file. The server refuses to overwrite.
    public func upload(vaultID: String, directory: String, name: String, data: Data) async throws {
        try await uploadEntry(vaultID: vaultID, directory: directory, name: name, data: data)
        forgetWithoutEdits(vaultID, Self.join(directory, name))
    }

    private func uploadEntry(vaultID: String, directory: String, name: String, data: Data) async throws {
        if let bridge = try localVault(vaultID) {
            let path = Self.join(directory, name)
            return try await offThread {
                // createFile refuses an existing file, as the server does.
                let writer = try bridge.createFile(path: path)
                defer { writer.abort() }
                try writer.write(data)
                try writer.finish()
            }
        }
        _ = try await vaultRequest(vaultID) {
            var req = self.request("api/vaults/\(vaultID)/upload", method: "POST",
                                   query: ["path": directory, "name": name])
            req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            req.httpBody = data
            return req
        }
    }

    private static func join(_ directory: String, _ name: String) -> String {
        directory.isEmpty ? name : directory + "/" + name
    }

    private static func write(_ chunk: Data, to output: OutputStream) async throws {
        var offset = 0
        while offset < chunk.count {
            try Task.checkCancellation()
            guard output.hasSpaceAvailable else {
                try await Task.sleep(for: .milliseconds(2))
                continue
            }
            let n = chunk.withUnsafeBytes { buf in
                output.write(buf.baseAddress!.assumingMemoryBound(to: UInt8.self).advanced(by: offset),
                             maxLength: chunk.count - offset)
            }
            if n < 0 { throw output.streamError ?? RemoteServerError.badResponse }
            offset += n
        }
    }

    // MARK: - Plumbing

    /// Sends a request against an unlocked vault, re-unlocking once if the
    /// server has expired the session.
    private func vaultRequest(
        _ vaultID: String, accept: Set<Int> = [200],
        _ build: () throws -> URLRequest
    ) async throws -> (Data, HTTPURLResponse) {
        var (data, response) = try await raw(build())
        if response.statusCode == 401, let password = password(for: vaultID) {
            try await unlock(vaultID: vaultID, password: password)
            (data, response) = try await raw(build())
        }
        guard accept.contains(response.statusCode) else {
            try check(response, data)
            throw RemoteServerError.http(status: response.statusCode, message: "unexpected status")
        }
        return (data, response)
    }

    private func password(for vaultID: String) -> String? {
        lock.withLock { passwords[vaultID] }
    }

    private func send(_ req: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await raw(req)
        try check(response, data)
        return (data, response)
    }

    private func raw(_ req: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: req)
        return (data, try httpResponse(response))
    }

    private func httpResponse(_ response: URLResponse) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else { throw RemoteServerError.badResponse }
        return http
    }

    private func check(_ response: HTTPURLResponse, _ data: Data) throws {
        guard (200..<300).contains(response.statusCode) else {
            struct APIError: Decodable { let error: String }
            let message = (try? JSONDecoder().decode(APIError.self, from: data))?.error
                ?? HTTPURLResponse.localizedString(forStatusCode: response.statusCode)
            throw RemoteServerError.http(status: response.statusCode, message: message)
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw RemoteServerError.badResponse
        }
    }

    private func jsonRequest(_ path: String, body: [String: String]) throws -> URLRequest {
        var req = request(path, method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(body)
        return req
    }

    private func request(_ path: String, method: String = "GET", query: [String: String] = [:]) -> URLRequest {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        let basePath = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.percentEncodedPath = basePath + "/" + path
        if !query.isEmpty {
            // Encode strictly: URLComponents leaves "+" alone, which Go's query
            // parser reads as a space, so "a+b.jpg" would name the wrong file.
            components.percentEncodedQuery = query.sorted { $0.key < $1.key }
                .map { "\($0.key)=\(Self.encode($0.value))" }
                .joined(separator: "&")
        }
        var req = URLRequest(url: components.url!)
        req.httpMethod = method
        return req
    }

    private static let unreserved = CharacterSet(charactersIn:
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    private static func encode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? value
    }
}

/// Adapts one remote vault to the synchronous reads EncryptedResourceLoader
/// makes from its background queue.
public final class RemoteRangeReader: EncryptedRangeReading, @unchecked Sendable {
    let client: RemoteServerClient
    let vaultID: String

    public init(client: RemoteServerClient, vaultID: String) {
        self.client = client
        self.vaultID = vaultID
    }

    public func readRange(path: String, offset: Int64, length: Int32) throws -> Data {
        let client = self.client, vaultID = self.vaultID
        return try blocking { try await client.readRange(vaultID: vaultID, path: path, offset: offset, length: Int(length)) }
    }

    public func fileSize(path: String) throws -> Int64 {
        let client = self.client, vaultID = self.vaultID
        return try blocking { try await client.fileSize(vaultID: vaultID, path: path) }
    }

    private func blocking<T>(_ op: @escaping @Sendable () async throws -> T) throws -> T {
        let sema = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: Result<T, Error> = .failure(RemoteServerError.badResponse)
        Task.detached {
            do { result = .success(try await op()) } catch { result = .failure(error) }
            sema.signal()
        }
        sema.wait()
        return try result.get()
    }
}
