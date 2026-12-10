import Foundation
import CryptoKit
import Security

/// Key passphrase: a second lock on the stored wallet (owner, 6 Dec: "the key wrapped again with a slow password hash
/// (Argon2id), mandatory on a cold signer, even if it makes unlocking and signing slower").
///
/// The wallet record (master keys, accounts) already sits in the device-only Keychain, opened only with Face ID, the
/// device passcode or the app PIN. With a key passphrase it is also sealed with ChaCha20-Poly1305 under a key made from
/// the passphrase by Argon2id (64 MiB, 3 passes). Someone who can read the Keychain item still needs the passphrase,
/// and each guess costs that much memory and time. The passphrase is never stored; only a random salt is, inside the
/// sealed record's header. While the wallet is unlocked the derived key stays in memory, and is wiped when it locks.
///
/// Sealed record: "P1KP" | version 1 | memory KiB (UInt32, big-endian) | passes (UInt8) | salt (32) | nonce+ciphertext+tag.
/// The header is authenticated (it is the additional data), so it can't be changed without the open failing.
enum KeySeal {
    static let magic = Data("P1KP".utf8)
    static let memoryKiB: UInt32 = 65_536
    static let passes: UInt8 = 3
    static let headerLength = 4 + 1 + 4 + 1 + 32
    static let minimumLength = 8
    /// Shown on the lock screen and in Settings. Not a secret, and not trusted: the record itself says whether it is sealed.
    static let enabledKey = "wallet.keyPassphrase.v1"
    static var enabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }
    /// Build 69: optional on an everyday wallet. Every protected approval (payments, revealing the key, …) asks for the
    /// key passphrase too, not only unlocking. A cold signer always asks before each signature, whatever this says.
    static let everyApprovalKey = "wallet.keyPassphrase.everyApproval.v1"
    static var asksEveryApproval: Bool { enabled && UserDefaults.standard.bool(forKey: everyApprovalKey) }
    /// Build 84: turning it off needs `check` (the current key passphrase) to pass first; turning it on needs nothing.
    /// If the check fails or is cancelled, the setting stays on.
    static func setAsksEveryApproval(_ on: Bool, defaults: UserDefaults = .standard, confirmedBy check: () async throws -> Void) async throws {
        if !on && defaults.bool(forKey: everyApprovalKey) { try await check() }
        defaults.set(on, forKey: everyApprovalKey)
    }

    struct Header: Equatable { let memoryKiB: UInt32; let passes: UInt8; let salt: Data }

    /// The derived key while the wallet is unlocked (cleared by `forget()` when it locks).
    private static let lock = NSLock()
    private static var sessionKey: SymmetricKey?
    private static var sessionHeader: Header?
    private static var confirmedAt: Date = .distantPast

    static func isSealed(_ bytes: Data) -> Bool { bytes.count > headerLength + 28 && bytes.prefix(4) == magic }

    static func header(_ bytes: Data) throws -> Header {
        guard isSealed(bytes) else { throw AppFailure("The wallet record isn't sealed.") }
        let b = [UInt8](bytes.prefix(headerLength))
        guard b[4] == 1 else { throw AppFailure("This wallet record needs a newer version of the app.") }
        let memory = UInt32(b[5]) << 24 | UInt32(b[6]) << 16 | UInt32(b[7]) << 8 | UInt32(b[8])
        guard (8_192...262_144).contains(memory), (1...10).contains(b[9]) else { throw AppFailure("The wallet record's passphrase settings are invalid.") }
        return Header(memoryKiB: memory, passes: b[9], salt: Data(b[10..<42]))
    }

    static func encodeHeader(_ header: Header) -> Data {
        var data = magic; data.append(1)
        data.append(contentsOf: [UInt8(header.memoryKiB >> 24 & 0xff), UInt8(header.memoryKiB >> 16 & 0xff), UInt8(header.memoryKiB >> 8 & 0xff), UInt8(header.memoryKiB & 0xff)])
        data.append(header.passes); data.append(header.salt)
        return data
    }

    /// Argon2id in the wallet core (same library as the app code). Slow on purpose.
    static func derive(_ passphrase: String, header: Header) async throws -> SymmetricKey {
        guard passphrase.count >= minimumLength, passphrase.utf8.count <= 1024 else { throw AppFailure("A key passphrase has at least \(minimumLength) characters.") }
        let result = try await NativeCore.shared.call(["op": "key_passphrase_derive", "passphrase": passphrase, "salt": header.salt.map { String(format: "%02x", $0) }.joined(),
                                                      "memory_kib": Int(header.memoryKiB), "passes": Int(header.passes)])
        guard let hex = result["key"] as? String, hex.count == 64 else { throw AppFailure("The key passphrase couldn't be checked.") }
        var bytes = Data(capacity: 32); var index = hex.startIndex
        while index < hex.endIndex { let next = hex.index(index, offsetBy: 2); guard let byte = UInt8(hex[index..<next], radix: 16) else { throw AppFailure("The key passphrase couldn't be checked.") }; bytes.append(byte); index = next }
        defer { bytes.resetBytes(in: 0..<bytes.count) }
        return SymmetricKey(data: bytes)
    }

    static func seal(_ plain: Data, key: SymmetricKey, header: Header) throws -> Data {
        let head = encodeHeader(header)
        let box = try ChaChaPoly.seal(plain, using: key, authenticating: head)
        return head + box.combined
    }

    static func open(_ sealed: Data, key: SymmetricKey) throws -> Data {
        let head = sealed.prefix(headerLength)
        guard let box = try? ChaChaPoly.SealedBox(combined: sealed.dropFirst(headerLength)),
              let plain = try? ChaChaPoly.open(box, using: key, authenticating: head) else { throw AppFailure("Wrong key passphrase.") }
        return plain
    }

    // MARK: session

    /// Called on unlock: derives the key for this record's salt and keeps it until the wallet locks.
    static func start(_ passphrase: String, sealed: Data) async throws {
        let header = try KeySeal.header(sealed)
        let key = try await derive(passphrase, header: header)
        _ = try open(sealed, key: key)
        lock.lock(); sessionKey = key; sessionHeader = header; confirmedAt = Date(); lock.unlock()
    }
    static func remember(_ key: SymmetricKey, header: Header) { lock.lock(); sessionKey = key; sessionHeader = header; confirmedAt = Date(); lock.unlock() }
    static func current(for header: Header) -> SymmetricKey? {
        lock.lock(); defer { lock.unlock() }
        return sessionHeader == header ? sessionKey : nil
    }
    static let requiredMessage = "Enter your key passphrase to open the wallet."
    static func sealing() -> (key: SymmetricKey, header: Header)? {
        lock.lock(); defer { lock.unlock() }
        guard let sessionKey, let sessionHeader else { return nil }
        return (sessionKey, sessionHeader)
    }
    static func forget() { lock.lock(); sessionKey = nil; sessionHeader = nil; confirmedAt = .distantPast; lock.unlock() }
    /// A cold signer asks for the passphrase again before every signature; this proves it was typed in the last minute.
    static func confirm(_ passphrase: String) async throws {
        lock.lock(); let header = sessionHeader; let key = sessionKey; lock.unlock()
        guard let header, let key else { throw AppFailure("Unlock the wallet first.") }
        let fresh = try await derive(passphrase, header: header)
        let a = fresh.withUnsafeBytes { Data($0) }, b = key.withUnsafeBytes { Data($0) }
        guard a.count == b.count, zip(a, b).reduce(UInt8(0), { $0 | ($1.0 ^ $1.1) }) == 0 else { throw AppFailure("Wrong key passphrase.") }
        lock.lock(); confirmedAt = Date(); lock.unlock()
    }
    static var recentlyConfirmed: Bool { lock.lock(); defer { lock.unlock() }; return Date().timeIntervalSince(confirmedAt) < 60 }
    static func spendConfirmation() { lock.lock(); confirmedAt = .distantPast; lock.unlock() }

    static func newHeader() -> Header {
        var salt = Data(count: 32)
        let status = salt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        precondition(status == errSecSuccess, "No secure random bytes")
        return Header(memoryKiB: memoryKiB, passes: passes, salt: salt)
    }
}
