import AppKit
import CLibGocryptfs

/// What `SourceSecrets` needs from the Keychain; `KeychainManager` is the app's.
public protocol SourceSecretKeychain: AnyObject, Sendable {
    func hasMasterKey() -> Bool
    func getMasterKey() throws -> Data?
    func saveMasterKey(_ key: Data) throws
    func deleteMasterKey()
    func credential(forKey key: String) throws -> String?
    func saveCredential(_ value: String, forKey key: String) throws
    func deleteCredential(forKey key: String) throws
}

extension KeychainManager: SourceSecretKeychain {}

enum SourceSecretsError: LocalizedError {
    case passwordsLocked

    var errorDescription: String? { "The saved passwords could not be unlocked" }
}

/// Where the Go layer's secrets live, by key. A `source/` or `googleDrive/` key
/// is a connection credential, kept in the Keychain. Anything else is a vault
/// key as `PasswordStore` has always stored them (an absolute path,
/// `gdrive://<id>` or a server URL), so passwords saved by earlier versions
/// keep working.
///
/// Methods run on Go's threads and may wait on Touch ID. Vault password calls
/// run one at a time, so concurrent callers get one prompt and one write.
public final class SourceSecrets: @unchecked Sendable {
    /// The app's, which `SourceHostAdapter.make()` hands to Go.
    public static let shared = SourceSecrets()

    private let passwords: PasswordStore
    private let keychain: any SourceSecretKeychain

    private let lock = NSLock()
    /// Held for the session once Touch ID has given it up.
    private var masterKey: Data?

    public init(passwords: PasswordStore = .shared, keychain: any SourceSecretKeychain = KeychainManager.shared) {
        self.passwords = passwords
        self.keychain = keychain
    }

    private static func isConnectionCredential(_ key: String) -> Bool {
        key.hasPrefix("source/") || key.hasPrefix("googleDrive/")
    }

    /// The secret, or nil if none is saved. Throws if the store cannot be read.
    public func get(_ key: String) throws -> String? {
        if Self.isConnectionCredential(key) {
            return try keychain.credential(forKey: key)
        }
        return try lock.withLock {
            if passwords.isPlaintext {
                return try passwords.loadAll()[key]
            }
            guard passwords.hasPasswords, let masterKey = try existingMasterKey() else { return nil }
            return try passwords.loadAll(masterKey: masterKey)[key]
        }
    }

    public func set(_ value: String, forKey key: String) throws {
        if Self.isConnectionCredential(key) {
            try keychain.saveCredential(value, forKey: key)
            return
        }
        try lock.withLock {
            if passwords.isPlaintext {
                try passwords.save(password: value, forVault: key)
            } else if let masterKey = try existingMasterKey() ?? unflaggedMasterKey() {
                // `save` treats an unreadable file as empty and would replace it.
                _ = try passwords.loadAll(masterKey: masterKey)
                try passwords.save(password: value, forVault: key, masterKey: masterKey)
            } else {
                try passwords.save(password: value, forVault: key, masterKey: try createMasterKey())
            }
        }
    }

    public func delete(_ key: String) throws {
        if Self.isConnectionCredential(key) {
            try keychain.deleteCredential(forKey: key)
            return
        }
        try lock.withLock {
            if passwords.isPlaintext {
                if try passwords.loadAll()[key] != nil {
                    try passwords.delete(vault: key)
                }
                return
            }
            guard passwords.hasPasswords, let masterKey = try existingMasterKey() else { return }
            // `delete` treats an unreadable file as empty and would remove it.
            if try passwords.loadAll(masterKey: masterKey)[key] != nil {
                try passwords.delete(vault: key, masterKey: masterKey)
            }
        }
    }

    /// Settings' Forget All: every saved vault password and the master key,
    /// including the one held for the session, so the next save makes a new key.
    public func forgetAll() {
        lock.withLock {
            passwords.deleteAll()
            keychain.deleteMasterKey()
            masterKey = nil
        }
    }

    /// The master key, asking for Touch ID the first time; nil if there is none.
    private func existingMasterKey() throws -> Data? {
        guard keychain.hasMasterKey() else {
            masterKey = nil
            return nil
        }
        if let masterKey { return masterKey }
        guard let key = try keychain.getMasterKey() else {
            // `getMasterKey` forgets a key that has gone from the Keychain. If
            // it still has one, Touch ID failed or could not run.
            if keychain.hasMasterKey() { throw SourceSecretsError.passwordsLocked }
            return nil
        }
        masterKey = key
        return key
    }

    /// `hasMasterKey` is only a flag in the settings file. With an encrypted
    /// file present, a lost flag must not pass for no key: creating one would
    /// replace the real key and rewrite the file, losing every saved password.
    private func unflaggedMasterKey() throws -> Data? {
        guard passwords.hasEncryptedPasswords else { return nil }
        guard let key = try keychain.getMasterKey() else { throw SourceSecretsError.passwordsLocked }
        return key
    }

    private func createMasterKey() throws -> Data {
        var key = Data(count: 32)
        let status = key.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        guard status == errSecSuccess else { throw PasswordStoreError.encryptionFailed }
        try keychain.saveMasterKey(key)
        masterKey = key
        return key
    }
}

/// The app's side of the Go source layer (see `SourceHost` in libgocryptfs.h).
/// Callbacks run on threads of Go's and may block, so nothing here waits on the
/// main thread.
public enum SourceHostAdapter {
    /// The host is passed to `SourceManagerInit` once and lives for the rest of
    /// the app, so `secrets` is retained for good.
    public static func make(secrets: SourceSecrets = .shared) -> SourceHost {
        SourceHost(
            ctx: Unmanaged.passRetained(secrets).toOpaque(),
            secretGet: { ctx, key in
                do {
                    guard let secret = try SourceHostAdapter.secretStore(ctx).get(String(cString: key!)) else { return DecryptResult() }
                    return DecryptResult(bytes: Data(secret.utf8))
                } catch {
                    return DecryptResult(failure: SourceHostAdapter.errorText(error))
                }
            },
            secretSet: { ctx, key, value in
                SourceHostAdapter.errorResult { try SourceHostAdapter.secretStore(ctx).set(String(cString: value!), forKey: String(cString: key!)) }
            },
            secretDelete: { ctx, key in
                SourceHostAdapter.errorResult { try SourceHostAdapter.secretStore(ctx).delete(String(cString: key!)) }
            },
            openURL: { _, url in
                guard let url = URL(string: String(cString: url!)) else { return }
                DispatchQueue.main.async { NSWorkspace.shared.open(url) }
            },
            emit: { _, json in
                SourceBridge.shared.emit(String(cString: json!))
            },
            decodeImage: { _, data, size, ext, maxEdge in
                guard let data, size > 0 else { return DecryptResult() }
                // Borrowed: valid for this call, and not retained past it.
                let borrowed = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: data), count: Int(size), deallocator: .none)
                return DecryptResult(preview: ThumbDecoderAdapter.decodeImage(borrowed, ext: String(cString: ext!), maxEdge: Int(maxEdge)))
            },
            decodeVideo: { _, file, ext, maxEdge in
                DecryptResult(preview: ThumbDecoderAdapter.decodeVideo(file: file, ext: String(cString: ext!), maxEdge: Int(maxEdge)))
            }
        )
    }

    private static func secretStore(_ ctx: UnsafeMutableRawPointer?) -> SourceSecrets {
        Unmanaged<SourceSecrets>.fromOpaque(ctx!).takeUnretainedValue()
    }

    private static func errorResult(_ body: () throws -> Void) -> UnsafeMutablePointer<CChar>? {
        do {
            try body()
            return nil
        } catch {
            return strdup(errorText(error))
        }
    }

    /// With core/errcode's code in front where one fits, as the bridge's own
    /// errors have, so the app can tell a cancelled Touch ID from a failure.
    private static func errorText(_ error: Error) -> String {
        if case KeychainError.userCancelled = error {
            return "cancelled: \(error.localizedDescription)"
        }
        return error.localizedDescription
    }
}

private extension DecryptResult {
    /// `data` is copied to malloc'd memory, which Go frees.
    init(bytes data: Data) {
        self.init()
        guard !data.isEmpty, let copy = malloc(data.count) else { return }
        data.copyBytes(to: copy.assumingMemoryBound(to: UInt8.self), count: data.count)
        self.data = copy
        size = Int64(data.count)
    }

    init(failure message: String) {
        self.init()
        error = strdup(message)
    }

    /// Size 0 tells Go the file has no preview.
    init(preview: Data?) {
        self.init(bytes: preview ?? Data())
    }
}
