import Foundation
import Security
import CryptoKit
import Compression

/// Move to another device, protocol version 1 (P1WMV1). Owner, 12 Dec 2026: "securely sync them … hop from device to
/// device and carry over chat, wallets, avatar, settings … our server has no liability and never sees anything".
///
/// Everything goes straight from one device to the other: over the same Wi-Fi (a direct connection), by QR codes on
/// screen, or in an encrypted file the person carries themselves. No server is involved at any step.
///
/// 1. The new device shows an offer QR: a one-time session id and a fresh P-256 public key (never reused, gone after
///    10 minutes or one use).
/// 2. The old device scans it, makes its own one-time key and answers with a hello (over Wi-Fi, or as a QR the new
///    device scans).
/// 3. Both work out the same keys with ECDH and HKDF-SHA256. The new device shows a 6-digit code that the person
///    types on the old device; only then does the old device show its own 6-digit code, which the person types on the
///    new device. Nothing leaves the old device before the first check, and the new device accepts nothing before the
///    second. Someone who photographed the offer, put up a fake one, or sits in the middle ends up with codes that don't match.
/// 4. The old device sends the bundle, compressed and sealed with AES-256-GCM in numbered records. The last record is
///    marked final, so a cut-off transfer is refused rather than half-imported.
///
/// The same records, keyed from a passphrase with Argon2id, make the encrypted backup file. The shared reference
/// implementation and test vectors are in the shared P1WMV1 specification; every platform must match them.
enum DeviceMove {
    static let magic = Data("P1WMV1".utf8)
    static let maxRecord = 65_536
    static let maxStream = 256 * 1024 * 1024
    static let maxBundle = 128 * 1024 * 1024
    static let offerLifetime: TimeInterval = 600

    // MARK: Base64url

    static func b64u(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    static func unb64u(_ text: String) -> Data? {
        guard !text.isEmpty, text.utf8.allSatisfy({ ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 == 45 || $0 == 95 }) else { return nil }
        var s = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        return Data(base64Encoded: s)
    }

    // MARK: Offer and hello

    enum Platform: String, CaseIterable { case ios, android, desktop, web }
    struct Offer: Equatable {
        let sid: Data
        let publicKey: Data
        let canScan: Bool
        let platform: Platform
        let endpoints: [String]
        var canConnect: Bool { !endpoints.isEmpty }
    }
    /// 10/8, 172.16/12, 192.168/16, 169.254/16 and 100.64/10 only: an offer never points at the internet.
    static func privateIPv4(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        var value: UInt32 = 0
        for part in parts {
            guard (1...3).contains(part.count), part.allSatisfy({ $0.isASCII && $0.isNumber }), !(part.count > 1 && part.first == "0"),
                  let byte = UInt32(part), byte <= 255 else { return false }
            value = value << 8 | byte
        }
        let nets: [(UInt32, UInt32)] = [(0x0A00_0000, 8), (0xAC10_0000, 12), (0xC0A8_0000, 16), (0xA9FE_0000, 16), (0x6440_0000, 10)]
        return nets.contains { net, bits in value & (UInt32.max << (32 - bits)) == net }
    }
    static func validPort(_ text: Substring) -> Bool {
        guard (1...5).contains(text.count), text.allSatisfy({ $0.isASCII && $0.isNumber }), !(text.count > 1 && text.first == "0"), let port = Int(text) else { return false }
        return (1024...65535).contains(port)
    }
    static func validPoint(_ data: Data) -> Bool {
        data.count == 65 && data.first == 4 && (try? P256.KeyAgreement.PublicKey(x963Representation: data)) != nil
    }
    static func offerText(_ offer: Offer) -> String? {
        guard offer.sid.count == 16, validPoint(offer.publicKey), offer.endpoints.count <= 4 else { return nil }
        for endpoint in offer.endpoints {
            let parts = endpoint.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2, privateIPv4(String(parts[0])), validPort(parts[1]) else { return nil }
        }
        let caps = (offer.canScan ? "q" : "") + (offer.canConnect ? "t" : "")
        guard !caps.isEmpty else { return nil }
        let text = "P1WMV1:O:\(b64u(offer.sid)):\(b64u(offer.publicKey)):\(caps):\(offer.platform.rawValue):\(offer.endpoints.joined(separator: ","))"
        return text.utf8.count <= 300 ? text : nil
    }
    static func parseOffer(_ text: String) -> Offer? {
        guard text.utf8.count <= 300 else { return nil }
        let f = text.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard f.count >= 7, f[0] == "P1WMV1", f[1] == "O", let sid = unb64u(f[2]), sid.count == 16,
              let key = unb64u(f[3]), validPoint(key), let platform = Platform(rawValue: f[5]) else { return nil }
        let caps = f[4]
        guard ["q", "t", "qt"].contains(caps) else { return nil }
        let rest = f[6...].joined(separator: ":")
        let endpoints = rest.isEmpty ? [] : rest.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        guard caps.contains("t") == !endpoints.isEmpty, endpoints.count <= 4 else { return nil }
        for endpoint in endpoints {
            let parts = endpoint.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2, privateIPv4(String(parts[0])), validPort(parts[1]) else { return nil }
        }
        return Offer(sid: sid, publicKey: key, canScan: caps.contains("q"), platform: platform, endpoints: endpoints)
    }
    /// `P1WMV1:S` (agreed 12 Dec 2026, in the shared P1WMV1 specification): a desktop, which has no camera, sends
    /// and shows the QR; this phone scans it, connects and answers with its hello. Roles, keys and both codes are unchanged.
    struct SenderOffer: Equatable { let sid: Data; let publicKey: Data; let endpoints: [String] }
    static func parseSenderOffer(_ text: String) -> SenderOffer? {
        guard text.utf8.count <= 300 else { return nil }
        let f = text.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard f.count >= 7, f[0] == "P1WMV1", f[1] == "S", let sid = unb64u(f[2]), sid.count == 16,
              let key = unb64u(f[3]), validPoint(key), f[4] == "t", f[5] == Platform.desktop.rawValue else { return nil }
        let rest = f[6...].joined(separator: ":")
        guard !rest.isEmpty else { return nil }
        let endpoints = rest.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        guard endpoints.count <= 4 else { return nil }
        for endpoint in endpoints {
            let parts = endpoint.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2, privateIPv4(String(parts[0])), validPort(parts[1]) else { return nil }
        }
        return SenderOffer(sid: sid, publicKey: key, endpoints: endpoints)
    }
    static func helloText(sid: Data, publicKey: Data) -> String { "P1WMV1:H:\(b64u(sid)):\(b64u(publicKey))" }
    static func parseHello(_ text: String, sid: Data) -> Data? {
        let f = text.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard text.utf8.count <= 200, f.count == 4, f[0] == "P1WMV1", f[1] == "H", let s = unb64u(f[2]), s == sid,
              let key = unb64u(f[3]), validPoint(key) else { return nil }
        return key
    }

    // MARK: Keys and the 6-digit code

    struct Keys {
        let senderToReceiver: SymmetricKey
        let receiverToSender: SymmetricKey
        /// Shown on the new device; the person types it on the old device before anything leaves it.
        let code: String
        /// Shown on the old device only after that check; the person types it on the new device before it accepts
        /// anything. Together they prove both devices see the same session, in both directions.
        let senderCode: String
    }
    /// shared = ECDH x-coordinate; th = SHA-256("P1WMV1" | sid | receiver key | sender key);
    /// 80 bytes = HKDF-SHA256(shared, salt th, info "p1w-move-v1"):
    /// sender→receiver key | receiver→sender key | receiver code (8) | sender code (8), each code = UInt64 BE mod 10^6.
    static func keys(shared: Data, sid: Data, receiverKey: Data, senderKey: Data) -> Keys {
        let th = Data(SHA256.hash(data: magic + sid + receiverKey + senderKey))
        let okm = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: shared), salt: th, info: Data("p1w-move-v1".utf8), outputByteCount: 80)
            .withUnsafeBytes { Data($0) }
        let receiverValue = okm[64..<72].reduce(UInt64(0)) { $0 << 8 | UInt64($1) } % 1_000_000
        let senderValue = okm[72..<80].reduce(UInt64(0)) { $0 << 8 | UInt64($1) } % 1_000_000
        return Keys(senderToReceiver: SymmetricKey(data: okm[0..<32]), receiverToSender: SymmetricKey(data: okm[32..<64]),
                    code: String(format: "%06llu", receiverValue), senderCode: String(format: "%06llu", senderValue))
    }
    static func shared(_ mine: P256.KeyAgreement.PrivateKey, theirs: Data) throws -> Data {
        let key = try P256.KeyAgreement.PublicKey(x963Representation: theirs)
        return try mine.sharedSecretFromKeyAgreement(with: key).withUnsafeBytes { Data($0) }
    }
    /// True when what the person typed is exactly this code (digits only, compared without early exit).
    static func typed(_ text: String, matches code: String) -> Bool {
        let digits = Array(text.filter { $0.isASCII && $0.isNumber }.utf8), want = Array(code.utf8)
        guard digits.count == 6, want.count == 6 else { return false }
        return zip(digits, want).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
    /// "123 456" for display.
    static func spaced(_ code: String) -> String { code.count == 6 ? String(code.prefix(3)) + " " + String(code.suffix(3)) : code }

    // MARK: Records

    /// One record: length of the sealed bytes (UInt32, big-endian) | flags (1 = final) | AES-256-GCM ciphertext and tag.
    /// Nonce = 4 zero bytes | counter (UInt64, big-endian). Additional data = "P1WMV1R" | flags | counter.
    static func record(_ plain: Data, key: SymmetricKey, counter: UInt64, final: Bool) throws -> Data {
        guard plain.count <= maxRecord else { throw AppFailure("Transfer record too large.") }
        let flags: UInt8 = final ? 1 : 0
        let nonce = try AES.GCM.Nonce(data: Data(count: 4) + bigEndian(counter))
        let box = try AES.GCM.seal(plain, using: key, nonce: nonce, authenticating: Data("P1WMV1R".utf8) + Data([flags]) + bigEndian(counter))
        let sealed = box.ciphertext + box.tag
        return bigEndian(UInt32(sealed.count)) + Data([flags]) + sealed
    }
    static func bigEndian(_ value: UInt64) -> Data { Data((0..<8).map { UInt8(value >> (56 - 8 * $0) & 0xff) }) }
    static func bigEndian(_ value: UInt32) -> Data { Data((0..<4).map { UInt8(value >> (24 - 8 * $0) & 0xff) }) }
    static func seal(_ payload: Data, key: SymmetricKey, start: UInt64 = 0) throws -> Data {
        var out = Data(), counter = start, offset = 0
        repeat {
            let end = min(payload.count, offset + maxRecord)
            out += try record(payload.subdata(in: offset..<end), key: key, counter: counter, final: end == payload.count)
            counter += 1; offset = end
        } while offset < payload.count
        return out
    }
    /// Reads records as they arrive. `add` returns the full payload once the final record has been read.
    struct Opener {
        let key: SymmetricKey
        private(set) var counter: UInt64
        private var buffer = Data()
        private(set) var plain = Data()
        private(set) var finished = false
        init(key: SymmetricKey, start: UInt64 = 0) { self.key = key; self.counter = start }
        mutating func add(_ bytes: Data) throws -> Data? {
            guard !finished else { throw AppFailure("The transfer sent data after its end.") }
            buffer += bytes
            while buffer.count >= 5 {
                let b = [UInt8](buffer.prefix(5))
                let length = Int(UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3])), flags = b[4]
                guard (16...DeviceMove.maxRecord + 16).contains(length), flags <= 1 else { throw AppFailure("The transfer is damaged.") }
                guard buffer.count >= 5 + length else { break }
                let sealed = buffer.subdata(in: buffer.startIndex + 5..<buffer.startIndex + 5 + length)
                let nonce = try AES.GCM.Nonce(data: Data(count: 4) + DeviceMove.bigEndian(counter))
                let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: sealed.prefix(length - 16), tag: sealed.suffix(16))
                guard let part = try? AES.GCM.open(box, using: key, authenticating: Data("P1WMV1R".utf8) + Data([flags]) + DeviceMove.bigEndian(counter)) else {
                    throw AppFailure("The transfer didn't check out. Nothing was imported.")
                }
                plain += part; counter += 1
                buffer = buffer.subdata(in: buffer.startIndex + 5 + length..<buffer.endIndex)
                guard plain.count <= DeviceMove.maxStream else { throw AppFailure("The transfer is too large.") }
                if flags == 1 {
                    finished = true
                    guard buffer.isEmpty else { throw AppFailure("The transfer sent data after its end.") }
                    return plain
                }
            }
            return nil
        }
    }
    static func open(_ data: Data, key: SymmetricKey, start: UInt64 = 0) throws -> Data {
        var opener = Opener(key: key, start: start)
        guard let plain = try opener.add(data) else { throw AppFailure("The transfer was cut off. Nothing was imported.") }
        return plain
    }

    // MARK: Compression (raw DEFLATE, RFC 1951)

    static func compress(_ data: Data) throws -> Data {
        var out = Data()
        let filter = try OutputFilter(.compress, using: .zlib) { chunk in if let chunk { out.append(chunk) } }
        try filter.write(data); try filter.finalize()
        return out
    }
    static func decompress(_ data: Data, limit: Int = maxBundle) throws -> Data {
        var out = Data(), over = false
        let filter = try OutputFilter(.decompress, using: .zlib) { chunk in
            if let chunk { if out.count + chunk.count > limit { over = true } else { out.append(chunk) } }
        }
        try filter.write(data); try filter.finalize()
        guard !over else { throw AppFailure("The transfer is too large.") }
        return out
    }

    // MARK: QR frames ("P1M1/<session>/<n>/<count>/<base64>", the first 32 bytes are the SHA-256 of the rest)

    static let qrTag = "P1M1"
    static let qrChunk = 420
    static let qrMaxFrames = 900
    static var qrLimit: Int { qrChunk * qrMaxFrames - 32 }
    static func frames(_ stream: Data, sid: Data) -> [String] {
        let payload = Data(SHA256.hash(data: stream)) + stream
        let count = max(1, (payload.count + qrChunk - 1) / qrChunk)
        guard count <= qrMaxFrames, sid.count == 16 else { return [] }
        let session = sid.prefix(4).map { String(format: "%02x", $0) }.joined()
        return (0..<count).map { index in
            let start = index * qrChunk, end = min(payload.count, start + qrChunk)
            return "\(qrTag)/\(session)/\(index + 1)/\(count)/" + payload.subdata(in: start..<end).base64EncodedString()
        }
    }
    enum Step: Equatable { case ignored, progress, done(Data), failed(String) }
    struct Assembler {
        let session: String
        private(set) var total = 0
        private var parts: [Int: Data] = [:]
        var have: Int { parts.count }
        init(sid: Data) { session = sid.prefix(4).map { String(format: "%02x", $0) }.joined() }
        mutating func add(_ text: String) -> Step {
            let fields = text.split(separator: "/", maxSplits: 4, omittingEmptySubsequences: false)
            guard fields.count == 5, fields[0] == Substring(DeviceMove.qrTag) else { return .ignored }
            guard String(fields[1]) == session else { return .failed("This code is from a different move. Start again on both devices.") }
            guard let index = Int(fields[2]), let count = Int(fields[3]), count >= 1, count <= DeviceMove.qrMaxFrames, index >= 1, index <= count,
                  let data = Data(base64Encoded: String(fields[4])), !data.isEmpty, data.count <= DeviceMove.qrChunk else { return .failed("This QR code is damaged.") }
            if total != 0, count != total { return .failed("This code is from a different move. Start again on both devices.") }
            total = count; parts[index] = data
            guard parts.count == total else { return .progress }
            var payload = Data()
            for i in 1...total { guard let piece = parts[i] else { return .progress }; payload.append(piece) }
            guard payload.count > 32 else { parts = [:]; return .failed("This QR code is damaged.") }
            let body = payload.subdata(in: 32..<payload.count)
            guard Data(SHA256.hash(data: body)) == payload.prefix(32) else { parts = [:]; return .failed("The scan didn't match. Scan again.") }
            return .done(body)
        }
    }

    // MARK: Encrypted file ("P1WB" | 1 | memory KiB | passes | salt 32 | sid 16 | records)

    static let fileMagic = Data("P1WB".utf8)
    static let fileHeaderLength = 58
    static let backupMinimum = 12
    static func fileHeader(memoryKiB: UInt32, passes: UInt8, salt: Data, sid: Data) -> Data {
        fileMagic + Data([1]) + bigEndian(memoryKiB) + Data([passes]) + salt + sid
    }
    struct FileHeader { let memoryKiB: UInt32; let passes: UInt8; let salt: Data; let bytes: Data }
    static func parseFileHeader(_ data: Data) -> FileHeader? {
        guard data.count >= fileHeaderLength + 21, data.prefix(4) == fileMagic else { return nil }
        let b = [UInt8](data.prefix(fileHeaderLength))
        guard b[4] == 1 else { return nil }
        let memory = UInt32(b[5]) << 24 | UInt32(b[6]) << 16 | UInt32(b[7]) << 8 | UInt32(b[8])
        guard (8_192...262_144).contains(memory), (1...10).contains(b[9]) else { return nil }
        return FileHeader(memoryKiB: memory, passes: b[9], salt: Data(b[10..<42]), bytes: Data(b))
    }
    /// Argon2id (same wallet-core code as the key passphrase, one lane, 32 bytes), then
    /// HKDF-SHA256(argon output, salt SHA-256(header), info "p1w-backup-v1", 32 bytes).
    static func fileKey(argon: Data, header: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: argon), salt: Data(SHA256.hash(data: header)), info: Data("p1w-backup-v1".utf8), outputByteCount: 32)
    }
    static func argon(_ passphrase: String, salt: Data, memoryKiB: UInt32, passes: UInt8) async throws -> Data {
        let result = try await NativeCore.shared.call(["op": "key_passphrase_derive", "passphrase": passphrase, "salt": salt.map { String(format: "%02x", $0) }.joined(),
                                                      "memory_kib": Int(memoryKiB), "passes": Int(passes)])
        guard let hex = result["key"] as? String, let key = Data(hex: hex), key.count == 32 else { throw AppFailure("The passphrase couldn't be checked.") }
        return key
    }
    static func random(_ count: Int) -> Data {
        var bytes = Data(count: count)
        let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
        precondition(status == errSecSuccess, "No secure random bytes")
        return bytes
    }
    static func sealFile(bundle: Data, passphrase: String) async throws -> Data {
        guard passphrase.count >= backupMinimum, passphrase.utf8.count <= 1024 else { throw AppFailure("Use a passphrase of at least \(backupMinimum) characters.") }
        let header = fileHeader(memoryKiB: KeySeal.memoryKiB, passes: KeySeal.passes, salt: random(32), sid: random(16))
        var argonKey = try await argon(passphrase, salt: header.subdata(in: 10..<42), memoryKiB: KeySeal.memoryKiB, passes: KeySeal.passes)
        defer { argonKey.resetBytes(in: 0..<argonKey.count) }
        return header + (try seal(try compress(bundle), key: fileKey(argon: argonKey, header: header)))
    }
    static func openFile(_ data: Data, passphrase: String) async throws -> Data {
        guard let header = parseFileHeader(data) else { throw AppFailure("This isn't a Parano1d backup file.") }
        var argonKey = try await argon(passphrase, salt: header.salt, memoryKiB: header.memoryKiB, passes: header.passes)
        defer { argonKey.resetBytes(in: 0..<argonKey.count) }
        let stream: Data
        do { stream = try open(data.subdata(in: fileHeaderLength..<data.count), key: fileKey(argon: argonKey, header: header.bytes)) }
        catch { throw AppFailure("Wrong passphrase, or the file is damaged. Nothing was imported.") }
        return try decompress(stream)
    }
}
