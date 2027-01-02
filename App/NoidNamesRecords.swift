import SwiftUI
import CryptoKit

// Build 120 (website handoff 19 Dec, kit 0116; owner: "maximize this functionality"): Parano1d Names records, profiles,
// subnames and badges. Display first: a record is shown as proved, or used for a payment, only after this phone has
// checked the name's holder on its own node and the records' proof payment came from that holder and is in a block.
// This edition shows names, profiles and records and lets holders edit records; it never sells names or shows prices.

// MARK: - Chain address format checks (port of sdk/noid-names-records.js checkAddress)

enum ChainAddress {
    static let chains: [(key: String, label: String)] = [("btc", "Bitcoin"), ("eth", "Ethereum & EVM chains"), ("sol", "Solana"),
                                                         ("trx", "Tron"), ("ltc", "Litecoin"), ("doge", "Dogecoin"), ("xrp", "XRP")]
    static func label(_ chain: String) -> String { chains.first { $0.key == chain }?.label ?? chain }

    private static let b58 = Array("123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz")
    private static let xrp58 = Array("rpshnaf39wBUDNEGHJKLM4PQRST7VWXYZ2bcdeCg65jkm8oFqi1tuvAxyz")
    private static let bech = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l")

    static func sha256(_ d: [UInt8]) -> [UInt8] { Array(SHA256.hash(data: Data(d))) }

    static func base58Decode(_ s: String, alphabet: [Character] = b58) -> [UInt8]? {
        guard !s.isEmpty, s.count <= 120 else { return nil }
        var bytes: [UInt8] = []                       // big number, little-endian base 256
        for c in s {
            guard let digit = alphabet.firstIndex(of: c) else { return nil }
            var carry = digit
            for i in 0..<bytes.count { carry += Int(bytes[i]) * 58; bytes[i] = UInt8(carry & 0xff); carry >>= 8 }
            while carry > 0 { bytes.append(UInt8(carry & 0xff)); carry >>= 8 }
        }
        let zeros = s.prefix { $0 == alphabet[0] }.count
        return [UInt8](repeating: 0, count: zeros) + bytes.reversed()
    }
    static func base58Check(_ s: String, alphabet: [Character] = b58) -> [UInt8]? {
        guard let d = base58Decode(s, alphabet: alphabet), d.count >= 5 else { return nil }
        let body = Array(d.dropLast(4))
        return Array(sha256(sha256(body)).prefix(4)) == Array(d.suffix(4)) ? body : nil
    }
    private static func bech32Decode(_ input: String) -> (hrp: String, data: [Int], kind: String)? {
        guard input == input.lowercased() || input == input.uppercased() else { return nil }
        let s = input.lowercased()
        guard let pos = s.lastIndex(of: "1") else { return nil }
        let p = s.distance(from: s.startIndex, to: pos)
        guard p >= 1, p + 7 <= s.count, s.count <= 90 else { return nil }
        let hrp = String(s[..<pos])
        var data: [Int] = []
        for c in s[s.index(after: pos)...] { guard let i = bech.firstIndex(of: c) else { return nil }; data.append(i) }
        let gen: [UInt32] = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3]
        var chk: UInt32 = 1
        let values = hrp.unicodeScalars.map { Int($0.value >> 5) } + [0] + hrp.unicodeScalars.map { Int($0.value & 31) } + data
        for v in values {
            let top = chk >> 25
            chk = ((chk & 0x1ffffff) << 5) ^ UInt32(v)
            for i in 0..<5 where (top >> UInt32(i)) & 1 == 1 { chk ^= gen[i] }
        }
        let kind = chk == 1 ? "bech32" : chk == 0x2bc830a3 ? "bech32m" : nil
        guard let kind else { return nil }
        return (hrp, Array(data.dropLast(6)), kind)
    }
    private static func segwit(_ s: String, hrp: String) -> String? {
        guard let d = bech32Decode(s), d.hrp == hrp, !d.data.isEmpty else { return nil }
        let version = d.data[0]
        var acc = 0, bits = 0, program: [UInt8] = []
        for v in d.data.dropFirst() {
            acc = (acc << 5) | v; bits += 5
            while bits >= 8 { bits -= 8; program.append(UInt8((acc >> bits) & 0xff)) }
            acc &= (1 << bits) - 1
        }
        if bits >= 5 || (acc & ((1 << bits) - 1)) != 0 { return nil }
        guard version <= 16, (2...40).contains(program.count) else { return nil }
        if version == 0 && (d.kind != "bech32" || (program.count != 20 && program.count != 32)) { return nil }
        if version != 0 && d.kind != "bech32m" { return nil }
        return s.lowercased()
    }
    private static func legacy(_ s: String, versions: [UInt8]) -> String? {
        guard let b = base58Check(s), b.count == 21, versions.contains(b[0]) else { return nil }
        return s
    }

    // Keccak-256 (the Ethereum variant, padding 0x01), for EIP-55 checksums.
    private static let rc: [UInt64] = [0x1, 0x8082, 0x800000000000808a, 0x8000000080008000, 0x808b, 0x80000001, 0x8000000080008081,
        0x8000000000008009, 0x8a, 0x88, 0x80008009, 0x8000000a, 0x8000808b, 0x800000000000008b, 0x8000000000008089, 0x8000000000008003,
        0x8000000000008002, 0x8000000000000080, 0x800a, 0x800000008000000a, 0x8000000080008081, 0x8000000000008080, 0x80000001, 0x8000000080008008]
    private static let rot: [UInt64] = [0, 1, 62, 28, 27, 36, 44, 6, 55, 20, 3, 10, 43, 25, 39, 41, 45, 15, 21, 8, 18, 2, 61, 56, 14]
    static func keccak256(_ input: [UInt8]) -> [UInt8] {
        let rate = 136
        var p = input; p.append(0x01)
        while p.count % rate != 0 { p.append(0) }
        p[p.count - 1] ^= 0x80
        var s = [UInt64](repeating: 0, count: 25)
        func rotl(_ x: UInt64, _ n: UInt64) -> UInt64 { n == 0 ? x : (x << n) | (x >> (64 - n)) }
        for o in stride(from: 0, to: p.count, by: rate) {
            for i in 0..<(rate / 8) {
                var v: UInt64 = 0
                for k in (0..<8).reversed() { v = (v << 8) | UInt64(p[o + 8 * i + k]) }
                s[i] ^= v
            }
            for round in 0..<24 {
                var c = [UInt64](repeating: 0, count: 5)
                for x in 0..<5 { c[x] = s[x] ^ s[x + 5] ^ s[x + 10] ^ s[x + 15] ^ s[x + 20] }
                for x in 0..<5 { let d = c[(x + 4) % 5] ^ rotl(c[(x + 1) % 5], 1); for y in stride(from: 0, to: 25, by: 5) { s[x + y] ^= d } }
                var b = [UInt64](repeating: 0, count: 25)
                for x in 0..<5 { for y in 0..<5 { b[y + 5 * ((2 * x + 3 * y) % 5)] = rotl(s[x + 5 * y], rot[x + 5 * y]) } }
                for x in 0..<5 { for y in 0..<5 { s[x + 5 * y] = b[x + 5 * y] ^ (~b[(x + 1) % 5 + 5 * y] & b[(x + 2) % 5 + 5 * y]) } }
                s[0] ^= rc[round]
            }
        }
        var out: [UInt8] = []
        for i in 0..<4 { var v = s[i]; for _ in 0..<8 { out.append(UInt8(v & 0xff)); v >>= 8 } }
        return out
    }
    static func eip55(_ address: String) -> String {
        let body = String(address.dropFirst(2)).lowercased()
        let hash = keccak256(Array(body.utf8)).map { String(format: "%02x", $0) }.joined()
        let h = Array(hash)
        return "0x" + String(body.enumerated().map { i, c in
            ("a"..."f").contains(c) && Int(String(h[i]), radix: 16)! >= 8 ? Character(c.uppercased()) : c
        })
    }
    /// The address in its checked form, or nil when it isn't a valid address for that chain. A format check only:
    /// nothing is looked up on that chain.
    static func check(_ chain: String, _ input: String) -> String? {
        let s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, s.count <= 100 else { return nil }
        switch chain {
        case "btc": return s.lowercased().hasPrefix("bc1") ? segwit(s, hrp: "bc") : legacy(s, versions: [0x00, 0x05])
        case "ltc": return s.lowercased().hasPrefix("ltc1") ? segwit(s, hrp: "ltc") : legacy(s, versions: [0x30, 0x32, 0x05])
        case "doge": return legacy(s, versions: [0x1e, 0x16])
        case "eth":
            guard s.range(of: "^0x[0-9a-fA-F]{40}$", options: .regularExpression) != nil else { return nil }
            let checked = eip55(s), body = String(s.dropFirst(2))
            return body == body.lowercased() || body == body.uppercased() || s == checked ? checked : nil
        case "sol":
            guard s.range(of: "^[1-9A-HJ-NP-Za-km-z]{32,44}$", options: .regularExpression) != nil,
                  let d = base58Decode(s), d.count == 32 else { return nil }
            return s
        case "trx":
            guard s.hasPrefix("T"), let b = base58Check(s), b.count == 21, b[0] == 0x41 else { return nil }
            return s
        case "xrp":
            guard s.hasPrefix("r"), let b = base58Check(s, alphabet: xrp58), b.count == 21, b[0] == 0 else { return nil }
            return s
        default: return nil
        }
    }
}

// MARK: - Records (port of the rules in cleanRecords for the fields shown and edited here)

enum NameRecordRules {
    static let social: [(key: String, label: String, rule: String)] = [
        ("x", "X", "^[A-Za-z0-9_]{1,15}$"), ("telegram", "Telegram", "^[A-Za-z][A-Za-z0-9_]{4,31}$"),
        ("discord", "Discord", "^[a-z0-9_.]{2,32}$"), ("github", "GitHub", "^[A-Za-z0-9](?:[A-Za-z0-9-]{0,37}[A-Za-z0-9])?$")]
    static func socialOK(_ kind: String, _ value: String) -> Bool {
        guard let rule = social.first(where: { $0.key == kind })?.rule else { return false }
        return value.range(of: rule, options: .regularExpression) != nil
    }
    static func socialLink(_ kind: String, _ user: String) -> URL? {
        guard let u = user.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "_-."))) else { return nil }
        switch kind {
        case "x": return URL(string: "https://x.com/" + u)
        case "telegram": return URL(string: "https://t.me/" + u)
        case "github": return URL(string: "https://github.com/" + u)
        default: return nil
        }
    }
    private static let controls = CharacterSet(charactersIn: Unicode.Scalar(UInt8(0))...Unicode.Scalar(UInt8(0x1f)))
        .union(CharacterSet(charactersIn: Unicode.Scalar(UInt8(0x7f))...Unicode.Scalar(UInt8(0x9f))))
        .union(CharacterSet(charactersIn: "\u{200b}\u{200c}\u{200d}\u{200e}\u{200f}\u{202a}\u{202b}\u{202c}\u{202d}\u{202e}\u{2066}\u{2067}\u{2068}\u{2069}\u{feff}"))
    static func plainText(_ value: String, max: Int) -> String? {
        let t = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.count <= max, t.rangeOfCharacter(from: controls) == nil else { return nil }
        return t
    }
    static func httpsURL(_ value: String) -> String? {
        guard let u = URL(string: value.trimmingCharacters(in: .whitespacesAndNewlines)), u.scheme == "https",
              u.user == nil, u.password == nil, let host = u.host, host.contains("."), u.absoluteString.count <= 200 else { return nil }
        return u.absoluteString
    }
    static func emailOK(_ value: String) -> Bool {
        value.count <= 100 && value.range(of: #"^[^\s@<>"']{1,64}@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$"#, options: .regularExpression) != nil
    }
}

/// The records a resolver answer carries, kept only in their checked form; anything malformed is dropped.
struct NameRecordSet: Equatable {
    var addresses: [String: String] = [:]
    var social: [String: String] = [:]
    var url: String?
    var description: String?
    var location: String?
    var email: String?
    var primary = false
    var subnames: [String: String] = [:]
    var links: [(label: String, url: String)] = []
    var avatar: (collection: String, serial: String)?
    /// Build 124: team splits (`{subname: share}`, whole numbers adding up to 100, at least two of this name's subnames).
    var splits: [String: Int] = [:]
    /// Build 124: the holder's signed chat invitation (`paramo1d://contact/…`). Offered only after the phone checks it.
    var chat: String?
    /// Build 138 (owner, 23 Dec: "allow changing which NFTs you showcase … cap is 4"): the Showcase NFTs, in the holder's
    /// order. The records allow 6; the profile and card show 4, so the editor caps at 4.
    var featured: [(collection: String, serial: String)] = []
    /// Fields this edition doesn't edit (subnames, links, picture, splits, chat and the rest), kept exactly as they are
    /// when the holder saves the fields edited here.
    var untouched: [String: Any] = [:]
    var isEmpty: Bool { addresses.isEmpty && social.isEmpty && url == nil && description == nil && location == nil && email == nil && subnames.isEmpty && links.isEmpty && avatar == nil && splits.isEmpty && chat == nil && featured.isEmpty }

    static func == (a: NameRecordSet, b: NameRecordSet) -> Bool {
        a.addresses == b.addresses && a.social == b.social && a.url == b.url && a.description == b.description && a.location == b.location &&
        a.email == b.email && a.primary == b.primary && a.subnames == b.subnames && a.links.map(\.url) == b.links.map(\.url) &&
        a.avatar?.serial == b.avatar?.serial && a.avatar?.collection == b.avatar?.collection && a.links.map(\.label) == b.links.map(\.label) &&
        a.splits == b.splits && a.chat == b.chat && a.featured.map { $0.collection + ":" + $0.serial } == b.featured.map { $0.collection + ":" + $0.serial }
    }

    init() {}
    init(_ raw: [String: Any]) {
        for (chain, v) in raw["addresses"] as? [String: Any] ?? [:] {
            if let text = v as? String, let ok = ChainAddress.check(chain, text) { addresses[chain] = ok }
        }
        for (kind, v) in raw["social"] as? [String: Any] ?? [:] {
            if let text = v as? String, NameRecordRules.socialOK(kind, text) { social[kind] = text }
        }
        url = (raw["url"] as? String).flatMap(NameRecordRules.httpsURL)
        description = (raw["description"] as? String).flatMap { NameRecordRules.plainText($0, max: 160) }
        location = (raw["location"] as? String).flatMap { NameRecordRules.plainText($0, max: 60) }
        email = (raw["email"] as? String).flatMap { NameRecordRules.emailOK($0) ? $0 : nil }
        primary = raw["primary"] as? Bool == true
        for (label, v) in raw["subnames"] as? [String: Any] ?? [:] {
            if label.range(of: "^[a-z0-9_]{1,20}$", options: .regularExpression) != nil, let a = v as? String, AddressValidator.valid(a) { subnames[label] = a }
        }
        for case let l as [String: Any] in (raw["links"] as? [Any] ?? []).prefix(10) {
            if let label = (l["label"] as? String).flatMap({ NameRecordRules.plainText($0, max: 40) }),
               let u = (l["url"] as? String).flatMap(NameRecordRules.httpsURL) { links.append((label: label, url: u)) }
        }
        func nft(_ v: Any?) -> (collection: String, serial: String)? {
            guard let d = v as? [String: Any], let c = (d["collectionId"] as? String)?.lowercased(), NameRecord.hex64(c) else { return nil }
            let serial = (d["serial"] as? String) ?? (d["serial"] as? NSNumber)?.stringValue ?? ""
            return serial.range(of: "^[0-9]{1,12}$", options: .regularExpression) != nil ? (collection: c, serial: serial) : nil
        }
        avatar = nft(raw["avatar"])
        var seen = Set<String>()
        for entry in (raw["featured"] as? [Any] ?? []).prefix(6) { // data key, not shown
            if let f = nft(entry), seen.insert(f.collection + ":" + f.serial).inserted { featured.append(f) }
        }
        var sp: [String: Int] = [:]
        for (label, v) in raw["splits"] as? [String: Any] ?? [:] {
            guard subnames[label] != nil, let n = (v as? NSNumber)?.intValue, (v as? NSNumber)?.doubleValue == Double(n), (1...100).contains(n) else { sp = [:]; break }
            sp[label] = n
        }
        if sp.count >= 2, sp.values.reduce(0, +) == 100 { splits = sp }
        if let c = raw["chat"] as? String, c.range(of: "^paramo1d://contact/[A-Za-z0-9_-]{40,1600}$", options: .regularExpression) != nil { chat = c }
        let edited: Set<String> = ["addresses", "social", "url", "description", "location", "email", "primary", "links", "avatar", "chat", "featured"] // data key, not shown
        for (key, value) in raw where !edited.contains(key) { untouched[key] = value }
    }
    /// The edited fields plus everything this edition doesn't edit, for `/api/names/records`.
    func payload() -> [String: Any] {
        var out = untouched
        if !addresses.isEmpty { out["addresses"] = addresses }
        if !social.isEmpty { out["social"] = social }
        if let url { out["url"] = url }
        if let description { out["description"] = description }
        if let location { out["location"] = location }
        if let email { out["email"] = email }
        if primary { out["primary"] = true }
        if !links.isEmpty { out["links"] = links.map { ["label": $0.label, "url": $0.url] } }
        if let avatar { out["avatar"] = ["collectionId": avatar.collection, "serial": avatar.serial] }
        if let chat { out["chat"] = chat }
        if !featured.isEmpty { out["featured"] = featured.map { ["collectionId": $0.collection, "serial": $0.serial] } } // data key, not shown
        return out
    }
}

/// The records' proof: a payment from the holding wallet, in a block.
struct NameRecordsProof: Equatable {
    let txid: String
    let height: UInt64
    let from: String
    /// Build 169: proved by the holder's signature instead of a payment; there is no transaction then.
    let signed: Bool
    init?(_ raw: Any?) {
        guard let d = raw as? [String: Any], let txid = (d["txid"] as? String)?.lowercased() else { return nil }
        signed = d["kind"] as? String == "signed" && txid.isEmpty
        guard signed || NameRecord.hex64(txid),
              let from = d["from"] as? String, AddressValidator.valid(from) else { return nil }
        self.txid = txid; self.from = from
        height = (d["height"] as? NSNumber)?.uint64Value ?? 0
    }
}

/// Build 124: one payment per share, the same arithmetic as the website's `splitPayment`: each share gets
/// total × share ÷ 100 (rounded down), and the few micro-NOID left over go to the largest share
/// (on a tie, the first label in alphabetical order).
enum NameSplit {
    struct Part: Equatable { let label: String; let address: String; let share: Int; let micro: UInt64 }
    static func parts(_ records: NameRecordSet, totalMicro: UInt64) -> [Part]? {
        guard totalMicro > 0, records.splits.count >= 2, records.splits.values.reduce(0, +) == 100 else { return nil }
        var parts: [Part] = []
        for label in records.splits.keys.sorted() {
            guard let share = records.splits[label], let address = records.subnames[label], AddressValidator.valid(address) else { return nil }
            let (m, overflow) = totalMicro.multipliedReportingOverflow(by: UInt64(share))
            guard !overflow else { return nil }
            parts.append(Part(label: label, address: address, share: share, micro: m / 100))
        }
        let rest = totalMicro - parts.reduce(0) { $0 + $1.micro }
        if let big = parts.indices.max(by: { parts[$0].share < parts[$1].share || (parts[$0].share == parts[$1].share && $0 > $1) }) {
            parts[big] = Part(label: parts[big].label, address: parts[big].address, share: parts[big].share, micro: parts[big].micro + rest)
        }
        return parts.contains(where: { $0.micro == 0 }) ? nil : parts
    }
}

extension NameResolver {
    /// The resolver's whole answer for a name or a subname (`pay.alex`). Never used without the checks below.
    func body(_ name: String) async throws -> [String: Any] {
        guard let url = URL(string: "https://parano1dworld.com/api/names/" + name) else { throw Failure.unavailable }
        guard !NodeEndpoints.paranoid, !ParanoidNetwork.blocked(url) else { throw Failure.blocked }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10; request.cachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: .ephemeral, delegate: RejectRedirects(), delegateQueue: nil)
        guard let (data, response) = try? await session.data(for: request), let http = response as? HTTPURLResponse else { throw Failure.unavailable }
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        if http.statusCode == 404 { throw Self.missing(contentType: http.value(forHTTPHeaderField: "Content-Type"), body: data) }
        guard http.statusCode == 200, data.count < 128 * 1024, let json else { throw Failure.unavailable }
        return json
    }
}

@MainActor enum NameRecordsCheck {
    /// The proof payment came from `holder` and is in a block this phone has verified.
    /// Records are the current holder's when their proof payment, or their free display save, came from that address.
    /// With neither on the answer there is nothing to attribute, so nothing is hidden.
    nonisolated static func showsRecords(proofFrom: String?, displayFrom: String?, holder: String) -> Bool {
        if proofFrom == nil, displayFrom == nil { return true }
        return proofFrom == holder || displayFrom == holder
    }
    /// The payment details in `records` are the holder's: by the payment above, or (build 169) by a signature over exactly
    /// these details that this phone checks.
    static func proved(_ proof: NameRecordsProof?, name: String, records: [String: Any], holder: String, verifiedHeight: UInt64) async -> Bool {
        guard let proof, proof.from == holder else { return false }
        return proof.signed ? await NameDetailsProof.holds(name: name, holder: holder, records: records)
            : await proofOK(proof, holder: holder, verifiedHeight: verifiedHeight)
    }
    static func proofOK(_ proof: NameRecordsProof?, holder: String, verifiedHeight: UInt64) async -> Bool {
        guard let proof, !proof.signed, proof.from == holder,
              let body = await ExplorerClient.shared.transactionBody(proof.txid), let tx = body["tx"] as? [String: Any],
              tx["inputOwner"] as? String == holder,
              let height = (tx["height"] as? NSNumber)?.uint64Value, height > 0, height <= verifiedHeight else { return false }
        return true
    }
}

// MARK: - Subnames (`pay.alex`)

enum SubnameRules {
    /// `pay.alex`, `@pay.alex` → ("pay", "alex").
    static func split(_ input: String) -> (label: String, parent: String)? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text.hasPrefix("@") { text.removeFirst() }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, String(parts[0]).range(of: "^[a-z0-9_]{1,20}$", options: .regularExpression) != nil,
              let parent = NameRules.normalize(String(parts[1])) else { return nil }
        return (String(parts[0]), parent)
    }
}

extension NameCheck {
    /// A subname is paid only when its parent is checked on this phone's node, the subname was set by that parent's
    /// holder (records proof), and it points to a valid address.
    static func verifySubname(_ typed: String, live: LiveData) async throws -> (VerifiedName, parent: VerifiedName) {
        guard let parts = SubnameRules.split(typed) else { throw Problem.notFound }
        let label = parts.label, parentName = parts.parent
        let parent = try await verify(parentName, live: live)
        let body: [String: Any]
        do { body = try await NameResolver.shared.body(label + "." + parentName) }
        catch NameResolver.Failure.notFound { throw Problem.notFound }
        catch NameResolver.Failure.blocked { throw Problem.blocked }
        catch { throw Problem.unavailable }
        guard body["subname"] as? Bool == true, body["parent"] as? String == parentName, body["label"] as? String == label,
              body["holder"] as? String == parent.address,
              let target = body["target"] as? String, AddressValidator.valid(target) else { throw Problem.notHeld }
        let proof = NameRecordsProof(body["records_proof"])
        if proof?.signed == true {
            // The signature covers the parent's own details, so this subname must be in them, paying this very address.
            guard let whole = try? await NameResolver.shared.body(parentName), whole["holder"] as? String == parent.address,
                  let records = whole["records"] as? [String: Any], (records["subnames"] as? [String: Any])?[label] as? String == target,
                  await NameRecordsCheck.proved(NameRecordsProof(whole["records_proof"]), name: parentName, records: records, holder: parent.address, verifiedHeight: parent.height) else { throw Problem.notHeld }
        } else {
            guard await NameRecordsCheck.proofOK(proof, holder: parent.address, verifiedHeight: parent.height) else { throw Problem.notHeld }
        }
        var fields: [String: Any] = ["name": label + "." + parentName, "holder": target, "metadata_hash": parent.record.metadataHash,
                                     "collection_id": parent.record.collectionID, "serial": parent.record.serial,
                                     "since_height": NSNumber(value: parent.record.sinceHeight)]
        if let image = parent.record.imageHash { fields["image"] = image }
        guard let record = NameRecord(fields, asked: label + "." + parentName) else { throw Problem.unavailable }
        return (VerifiedName(record: record, height: parent.height), parent)
    }
}

// MARK: - Profile

/// A name's profile, in the website's order: picture, tier and serial, holder, badges, records, Pay.
struct NameProfileView: View {
    let name: String
    @EnvironmentObject private var live: LiveData
    @EnvironmentObject private var wallet: WalletState
    @AppStorage("externalMedia") private var artwork = true
    @State private var verified: VerifiedName?
    @State private var records = NameRecordSet()
    @State private var proved = false
    /// Build 147 (website kit 0136, owner 25 Dec: display changes are free): the display fields come from the current
    /// holder, by a checked proof payment or by a free save their approved device signed.
    @State private var displayOK = false
    @State private var proofTx: String?
    /// Build 169: the payment details are proved by the holder's signature.
    @State private var signed = false
    @State private var avatarItem: NativeItem?
    /// Build 138: the Showcase NFTs the holder still holds, re-checked on this phone.
    @State private var showcase: [NativeItem] = []
    /// Build 138 (owner: "make sure the image is your selected image"): the name NFT itself, when the names service's
    /// picture can't load; and, for the holder, the other names this wallet holds.
    @State private var nameItem: NativeItem?
    @State private var ownNames: [String] = []
    @State private var displayTick = 0
    @State private var editingPrimary = false
    @State private var picture: UIImage?
    @State private var problem: String?
    @State private var loading = true
    @State private var editing = false
    /// The holder's chat invitation, kept only after this phone checked its signature and that it belongs to the holder.
    @State private var chatInvitation: String?
    @State private var messaging = false
    /// Build 132: badges earned now (before the holder's choices) and the NOID Holder bracket's block.
    @State private var earned: [NameBadge] = []
    @State private var rankHeight: UInt64?
    /// Build 136: the profile's stats blocks (only what the holder switched on) and Verify this profile.
    @State private var stats: ProfileStats?
    @State private var sharing = false
    @State private var verifying = false
    private func short(_ a: String) -> String { String(a.prefix(9)) + "…" + String(a.suffix(6)) }

    var body: some View {
        List {
            if loading { ProgressView("Checking @\(name) on the chain…").themedRow() }
            if let problem { Text(problem).foregroundStyle(.orange).themedRow() }
            if let v = verified {
                Section {
                    HStack(spacing: 14) {
                        Group {
                            if let avatarItem { AssetRowIcon(item: avatarItem, size: 84, enabled: artwork && !wallet.locked, allowNetwork: !wallet.offlineMode) }
                            else if let picture { Image(uiImage: picture).resizable().scaledToFill() }
                            else if let nameItem { AssetRowIcon(item: nameItem, size: 84, enabled: artwork && !wallet.locked, allowNetwork: !wallet.offlineMode) }
                            else { Image(systemName: "at").font(.largeTitle).foregroundStyle(Theme.mint).frame(maxWidth: .infinity, maxHeight: .infinity).background(Theme.soft) }
                        }.frame(width: 84, height: 84).clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 4) {
                                Text("@" + v.record.name).font(.title2.bold())
                                Image(systemName: "checkmark.seal.fill").foregroundStyle(Theme.mint).accessibilityLabel("Checked on the chain")
                            }
                            Text(L10n.t(NameRules.tier(v.record.name)) + " · Parano1d Names #" + v.record.serial).font(Theme.subheadline).foregroundStyle(Theme.secondary)
                            // Build 136 (website kit 0127): the holder can hide the wallet address on the profile.
                            if displayOK && NameProfileLinks.hidesAddress(records.untouched) && v.address != wallet.address {
                                Text("Wallet address hidden by the holder · pay with @name").font(Theme.caption2).foregroundStyle(Theme.secondary)
                            } else {
                                Text(short(v.address)).font(.caption.monospaced()).foregroundStyle(Theme.secondary).textSelection(.enabled)
                            }
                        }
                    }
                    badges(v)
                    if let description = records.description, displayOK { Text(description).font(Theme.body) }
                    if let location = records.location, displayOK { Label(location, systemImage: "mappin.and.ellipse").font(Theme.caption).foregroundStyle(Theme.secondary) }
                    if v.address != wallet.address {
                        if proved, !records.splits.isEmpty {
                            NavigationLink { SplitPayView(name: v.record.name, records: records) } label: {
                                ThemedLabel(L10n.f("Pay @%@ (split %@ ways)", v.record.name, String(records.splits.count)), systemImage: "arrow.triangle.branch")
                            }
                        } else {
                            NavigationLink { SendView(initialRecipient: v.address) } label: { ThemedLabel(L10n.f("Pay @%@", v.record.name), systemImage: "arrow.up.right") }
                        }
                        if chatInvitation != nil {
                            Button { messaging = true } label: { ThemedLabel(L10n.f("Message @%@", v.record.name), systemImage: "bubble.left.and.bubble.right") }
                        }
                    } else {
                        Button { editing = true } label: { ThemedLabel("Edit records", systemImage: "square.and.pencil") }
                        // Build 136 (website kit 0127): the full profile studio opens on the website; the app connects
                        // through Wallet Link and approves the proof payment. No prices, no purchases.
                        if let link = NameProfileLinks.studio(v.record.name) { Link(destination: link) { ThemedLabel("Edit profile on the web", systemImage: "safari") } }
                        if let link = NameProfileLinks.studio(v.record.name, card: true) { Link(destination: link) { ThemedLabel("Card builder on the web", systemImage: "rectangle.on.rectangle.angled") } }
                        if let link = NameProfileLinks.share(v.record.name) { Link(destination: link) { ThemedLabel("Share a picture on the web", systemImage: "photo.on.rectangle") } }
                    }
                    Button { verifying = true } label: { ThemedLabel("Verify this profile", systemImage: "checkmark.seal") }
                    Button { Task { await shareProfile(v) } } label: {
                        HStack { ThemedLabel("Share profile", systemImage: "square.and.arrow.up"); if sharing { Spacer(); ProgressView() } }
                    }.disabled(sharing)
                }.themedRow()
                if v.address == wallet.address, ownNames.count > 1 {
                    Section {
                        let shown: String? = { () -> String? in _ = displayTick; return NameCheck.name(for: wallet.address) }()
                        ForEach(ownNames, id: \.self) { n in
                            HStack(spacing: 10) {
                                NamePictureIcon(name: n, size: 30)
                                NavigationLink { NameProfileView(name: n) } label: { Text("@" + n).font(Theme.subheadline.weight(n == v.record.name ? .bold : .regular)) }
                                Spacer()
                                if shown == n {
                                    Label("Shown", systemImage: "checkmark.circle.fill").labelStyle(.titleAndIcon).font(Theme.caption).foregroundStyle(Theme.mint)
                                } else {
                                    Button("Show this one") {
                                        NameCheck.remember(verified: n, address: wallet.address); displayTick += 1
                                        if n == v.record.name { editingPrimary = true }
                                    }.font(Theme.caption.weight(.semibold)).buttonStyle(.borderless).foregroundStyle(Theme.mint)
                                }
                            }
                        }
                    } header: { Text("Your @names") } footer: {
                        Text("Choose which name this app shows for your wallet. To make it the name everyone sees for your address, open its profile and save it as your primary name.")
                    }.themedRow()
                }
                if displayOK, !showcase.isEmpty, stats?.isPrivate != true {
                    Section {
                        ShowcaseGrid(items: showcase)
                    } header: { Text("Showcase") } footer: { Text("NFTs the holder chose to show. Each is checked on this phone and disappears if it leaves their wallet.") }.themedRow()
                }
                if let stats, !stats.isPrivate, !stats.isEmpty {
                    Section { ProfileStatsBlocks(stats: stats) } header: { Text("On the chain") }.themedRow()
                }
                if proved, !records.addresses.isEmpty {
                    Section {
                        ForEach(ChainAddress.chains.indices, id: \.self) { i in
                            let chain = ChainAddress.chains[i]
                            if let a = records.addresses[chain.key] {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(chain.label).font(Theme.caption).foregroundStyle(Theme.secondary)
                                    Text(a).font(.footnote.monospaced()).textSelection(.enabled)
                                }.contextMenu { Button { UIPasteboard.general.string = a } label: { Label("Copy address", systemImage: "doc.on.doc") } }
                            }
                        }
                    } header: { Text("Other chains") } footer: {
                        Text(L10n.f("Set by the holder of @%@ · checked for the chain's format, not on that chain.", v.record.name))
                    }.themedRow()
                }
                if displayOK, !records.social.isEmpty || records.url != nil || !records.links.isEmpty || (proved && records.email != nil) {
                    Section("Links") {
                        ForEach(NameRecordRules.social.indices, id: \.self) { i in
                            let s = NameRecordRules.social[i]
                            if let user = records.social[s.key] {
                                if let link = NameRecordRules.socialLink(s.key, user) { Link(destination: link) { LabeledContent(s.label, value: "@" + user) } }
                                else { LabeledContent(s.label, value: user) }
                            }
                        }
                        if let url = records.url, let link = URL(string: url) { Link(destination: link) { LabeledContent("Website", value: link.host ?? url) } }
                        ForEach(records.links.indices, id: \.self) { i in
                            if let link = URL(string: records.links[i].url) { Link(destination: link) { LabeledContent(records.links[i].label, value: link.host ?? "") } }
                        }
                        if proved, let email = records.email { LabeledContent("Email", value: email).textSelection(.enabled) }
                    }.themedRow()
                }
                if proved, !records.subnames.isEmpty {
                    Section {
                        ForEach(records.subnames.keys.sorted(), id: \.self) { label in
                            LabeledContent(label + "." + v.record.name + (records.splits[label].map { " · \($0)%" } ?? ""), value: short(records.subnames[label] ?? ""))
                        }
                    } header: { Text("Subnames") } footer: { Text(L10n.f("Set by @%@. Each one pays the address shown.", v.record.name)) }.themedRow()
                }
                Section {
                    if proved, signed {
                        Label("Payment details signed by the holder's wallet", systemImage: "checkmark.shield").font(Theme.caption)
                    } else if proved, let proofTx {
                        Label("Payment details proved by a payment from the holder's wallet", systemImage: "checkmark.shield").font(Theme.caption)
                        Text(proofTx).font(.caption2.monospaced()).foregroundStyle(Theme.secondary).textSelection(.enabled)
                    } else if !records.isEmpty {
                        Label("This name has records, but this phone couldn't confirm they were set by its holder, so they aren't shown.", systemImage: "exclamationmark.shield").font(Theme.caption).foregroundStyle(.orange)
                    } else {
                        Text("No records set.").font(Theme.caption).foregroundStyle(Theme.secondary)
                    }
                }.themedRow()
            }
        }
        .navigationTitle("@" + name).navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden).background(AmbientBackground())
        .task(id: name) { await load() }
        .sheet(isPresented: $editing) {
            if let v = verified { NavigationStack { NameRecordsEditor(name: v.record.name, holder: v.address, current: records, badges: earned, startPrimary: editingPrimary) } }
        }
        .onChange(of: editingPrimary) { _, on in if on { editing = true } }
        .onChange(of: editing) { _, open in if !open { editingPrimary = false; Task { await load() } } }
        .sheet(isPresented: $verifying) {
            if let v = verified { NavigationStack { VerifyProfileSheet(name: v.record.name, holder: v.address, serial: v.record.serial, proofTx: proofTx, proved: proved, signed: signed, avatar: records.avatar).sheetDone() } }
        }
        .sheet(isPresented: $messaging) {
            if let chatInvitation { NavigationStack { MessagingView(initialInvitation: chatInvitation).sheetDone() } }
        }
    }
    /// Shares a card picture drawn on this phone plus the profile link (the link alone if the card can't be drawn).
    private func shareProfile(_ v: VerifiedName) async {
        guard !sharing, let link = URL(string: "https://parano1dworld.com/@" + v.record.name) else { return }
        sharing = true; defer { sharing = false }
        let hidden = stats?.isPrivate == true || NameBadges.choices(records.untouched).isPrivate
        let list = hidden ? [] : NameBadges.visible(earned, records: records.untouched)
        let card = await NameShareCard.render(name: v.record.name, tier: NameRules.tier(v.record.name), serial: v.record.serial,
                                              picture: picture, badges: list, artwork: artwork && !wallet.offlineMode)
        SocialCard.present(card.map { [$0, link] } ?? [link])
    }
    /// Badges read from this phone's own checks only: the tier, the first 100 serials, and records proved.
    @ViewBuilder private func badges(_ v: VerifiedName) -> some View {
        let list = stats?.isPrivate == true ? [] : NameBadges.visible(earned, records: records.untouched)
        if !list.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) { ForEach(list) { b in BadgeTile(badge: b) } }
            }
            if let rankHeight, list.contains(where: { $0.optIn }) {
                Text(L10n.f("NOID Holder rank as of block %@", rankHeight.formatted())).font(Theme.caption2).foregroundStyle(Theme.secondary)
            }
        }
    }
    /// The name NFT's own art from this phone's holdings, and the holder's other names (current collection only).
    private func loadNameArt(_ v: VerifiedName) async {
        guard let held = try? await live.localHoldings(owner: v.address) else { return }
        let names = held.items.filter { $0.type == "nft" && $0.text("owner") == v.address && $0.collection.lowercased() == NameCheck.officialCollectionID }
        nameItem = names.first { $0.text("serial") == v.record.serial }
        guard v.address == wallet.address, names.count > 1 else { return }
        var found: [String] = []
        for item in names.prefix(12) {
            if item.text("serial") == v.record.serial { found.append(v.record.name); continue }
            if let n = await NFTDetail.verifiedName(item) { found.append(n) }
        }
        ownNames = found.sorted()
    }
    /// Holding badges come from this phone's verified node; mining and staking from the explorer (display only).
    private func loadBadges(_ v: VerifiedName) async {
        var f = NameBadges.Facts(name: v.record.name, proved: proved, signed: signed)
        if let held = try? await live.localHoldings(owner: v.address) {
            let mine = held.items.filter { $0.type == "nft" && $0.text("owner") == v.address }
            f.nameSerials = mine.filter { $0.collection.lowercased() == NameCheck.officialCollectionID }.compactMap { UInt64($0.text("serial")) }
            f.noOneSerials = mine.filter { $0.collection.lowercased() == NameBadges.noOneCollection }.compactMap { UInt64($0.text("serial")) }
        }
        if !wallet.offlineMode, !NodeEndpoints.paranoid {
            if let answer = try? await ExplorerClient.shared.address(v.address),
               let list = (answer["activity"] as? [String: Any])?["transactions"] as? [[String: Any]] {
                f.mined = list.contains { $0["coinbase"] as? Bool == true }
            }
            if let staking = await StakingRewards.peek(owner: v.address) {
                f.staked = (staking.lockedUnits ?? 0) > 0 || staking.payoutCount > 0
            }
            let c = NameBadges.choices(records.untouched)
            if c.shown.contains("noid-holder") || v.address == wallet.address, let rank = await NameBadges.bracket(for: v.address) {
                f.bracket = rank.id; rankHeight = rank.height
            }
            async let since = NameBadges.sinceYear(for: v.address)
            async let collector = NameBadges.collectorBracket(for: v.address)
            async let ranked = NameBadges.ranks(for: v.address)
            f.sinceYear = await since; f.collectorBracket = await collector
            let r = await ranked; f.nftCollectorBracket = r.nft
            if c.shown.contains("token-holder") || v.address == wallet.address { f.tokenHolder = r.token }
        }
        if let st = stats {
            if (st.miningBlocks ?? 0) > 0 { f.mined = true }
            if (st.stakingRewards ?? 0) > 0 { f.staked = true }
            f.streakWeeks = max(st.miningStreak ?? 0, st.stakingStreak ?? 0)
        }
        earned = NameBadges.earned(f)
    }
    private func load() async {
        guard !wallet.locked else { return }
        loading = true; problem = nil
        defer { loading = false }
        do {
            let v = try await NameCheck.verify(name, live: live)
            verified = v
            if artwork, !wallet.offlineMode, let hash = v.record.imageHash, let data = await NameResolver.shared.image(hash) { picture = UIImage(data: data) }
            guard let body = try? await NameResolver.shared.body(name), body["holder"] as? String == v.address else { return }
            let proof = NameRecordsProof(body["records_proof"])
            // Build 146: records proved by a different address are the previous holder's. They are not shown, and the
            // new holder's editor starts empty, so links, picture and showcase never carry over with the name.
            let savedBy = (body["display"] as? [String: Any])?["from"] as? String
            let mine = NameRecordsCheck.showsRecords(proofFrom: proof?.from, displayFrom: savedBy, holder: v.address)
            records = mine ? NameRecordSet(body["records"] as? [String: Any] ?? [:]) : NameRecordSet([:])
            var proofOK = false
            if !records.isEmpty { proofOK = await NameRecordsCheck.proved(proof, name: v.record.name, records: body["records"] as? [String: Any] ?? [:], holder: v.address, verifiedHeight: v.height) }
            proved = proofOK
            displayOK = proofOK || (mine && savedBy == v.address)
            signed = proved && proof?.signed == true
            proofTx = proved && !signed ? proof?.txid : nil
            // "Message @name" only for a signed invitation whose address is the holder's.
            if proved, let chat = records.chat, let contact = try? await ConnectedContact.inspect(chat), contact.address == v.address { chatInvitation = chat }
            stats = wallet.offlineMode ? nil : await ProfileStats.load(v.record.name, holder: v.address)
            await loadNameArt(v)
            await loadBadges(v)
            // The picture shows only while the holder still holds that NFT, re-checked here.
            if displayOK, records.avatar != nil || !records.featured.isEmpty, let held = try? await live.localHoldings(owner: v.address) {
                func find(_ c: String, _ s: String) -> NativeItem? {
                    held.items.first { $0.type == "nft" && $0.collection.lowercased() == c && $0.text("serial") == s && $0.text("owner") == v.address }
                }
                if let a = records.avatar { avatarItem = find(a.collection, a.serial) }
                showcase = records.featured.prefix(ShowcaseRules.limit).compactMap { find($0.collection, $0.serial) }
            }
        } catch { problem = error.localizedDescription }
    }
}

struct EditLink: Identifiable { let id = UUID(); var label = ""; var url = "" }

// MARK: - Team splits (build 124)

/// Paying a name that splits payments: one payment per share, each through the normal Send review with its address and
/// amount locked. Shares already sent stay sent if the person stops partway; the screen says so.
struct SplitPayView: View {
    let name: String
    let records: NameRecordSet
    @EnvironmentObject private var wallet: WalletState
    @State private var total = ""
    @State private var paid: [String: String] = [:]       // label → txid
    @State private var paying: NameSplit.Part?
    private var parts: [NameSplit.Part]? { Amounts.parse(total).flatMap(UInt64.init).flatMap { NameSplit.parts(records, totalMicro: $0) } }
    private var started: Bool { !paid.isEmpty }

    var body: some View {
        Form {
            Section {
                Text(L10n.f("@%@ splits every payment between %@ subnames. Each share is its own payment with its own review.", name, String(records.splits.count)))
                    .font(Theme.caption)
                TextField("Total NOID", text: $total).keyboardType(.decimalPad).disabled(started).font(.title3.monospacedDigit())
            }.themedRow()
            if let parts {
                Section("Shares") {
                    ForEach(parts, id: \.label) { part in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(part.label + "." + name + " · \(part.share)%").font(Theme.subheadline)
                                Text(String(part.address.prefix(9)) + "…" + String(part.address.suffix(6))).font(.caption.monospaced()).foregroundStyle(Theme.secondary)
                            }
                            Spacer()
                            Text((Amounts.format(String(part.micro)) ?? "") + " NOID").font(.subheadline.monospacedDigit())
                            if paid[part.label] != nil { Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.mint).accessibilityLabel("Sent") }
                        }
                    }
                }.themedRow()
                if let next = parts.first(where: { paid[$0.label] == nil }) {
                    Button { paying = next } label: {
                        Text(L10n.f("Review share %@ of %@", String(parts.firstIndex(of: next).map { $0 + 1 } ?? 1), String(parts.count))).frame(maxWidth: .infinity)
                    }.buttonStyle(MintButtonStyle()).disabled(wallet.locked || wallet.offlineMode).themedRow()
                } else {
                    Label(L10n.f("All %@ shares sent.", String(parts.count)), systemImage: "checkmark.seal.fill").foregroundStyle(Theme.mint).themedRow()
                }
                if started, parts.contains(where: { paid[$0.label] == nil }) {
                    Text("Shares already sent stay sent if you stop here.").font(Theme.caption).foregroundStyle(.orange).themedRow()
                }
            } else if !total.isEmpty {
                Text("Enter an amount large enough for every share.").font(Theme.caption).foregroundStyle(.orange).themedRow()
            }
        }
        .navigationTitle(L10n.f("Pay @%@", name)).navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden).background(AmbientBackground())
        .sheet(item: Binding(get: { paying.map(SplitPaying.init) }, set: { if $0 == nil { paying = nil } })) { item in
            NavigationStack {
                SendView(initialRecipient: item.part.address, initialAmount: Amounts.format(String(item.part.micro)) ?? "", returnsHome: false,
                         fixedAmount: true, onSent: { txid in paid[item.part.label] = txid; paying = nil }, fixedRecipient: true).sheetDone()
            }
        }
    }
}
private struct SplitPaying: Identifiable { let part: NameSplit.Part; var id: String { part.label } }

// MARK: - Editing records (holder only)

/// The holder edits records, the names service answers with an exact proof amount, and this app's own Send review pays
/// it from this same wallet. The records apply once that payment is in a block. Not a purchase: the proof payment is
/// how the holder shows they hold the name, since a NOID address can't sign messages.
struct NameRecordsEditor: View {
    let name: String
    let holder: String
    let current: NameRecordSet
    /// Build 132: the badges this wallet has now, each with its own switch.
    var badges: [NameBadge] = []
    /// Build 138: opened from "Show this one" to save this name as the wallet's primary name.
    var startPrimary = false
    @State private var badgeOn: [String: Bool] = [:]
    @EnvironmentObject private var wallet: WalletState
    @Environment(\.dismiss) private var dismiss
    @State private var addresses: [String: String] = [:]
    @State private var social: [String: String] = [:]
    @State private var url = ""
    @State private var about = ""
    @State private var location = ""
    @State private var email = ""
    @State private var primary = false
    /// Build 124: links, the profile picture (an NFT this wallet holds) and "Let people message me".
    @State private var linkRows: [EditLink] = []
    @State private var pictureKey = ""                     // "collection:serial", or "" for the name's own picture
    /// Build 138: Showcase NFTs, "collection:serial" in the order picked (max 4).
    @State private var showcaseKeys: [String] = []
    @State private var heldNFTs: [NativeItem] = []
    @State private var chatOn = false
    @State private var ownInvitation: String?
    @EnvironmentObject private var live: LiveData
    @State private var problem: String?
    @State private var sending = false
    @State private var proof: (id: String, payTo: String, amount: String)?
    /// Build 169: the free way. Checked on this phone and shown line by line before it is signed.
    @State private var signing: NameDetailsProof.Ask?
    @State private var unpaid: (id: String, payTo: String, amount: String)?
    /// Build 148: the last save needed no payment.
    @State private var savedFree = false
    @State private var status: String?
    @State private var started = false

    var body: some View {
        Form {
            Section {
                Text("Records are public. Anyone who looks up @\(name) sees them. Other-chain addresses are checked for their format here, not on their chain.")
                    .font(Theme.caption).foregroundStyle(Theme.secondary)
            }.themedRow()
            Section("Other chains") {
                ForEach(ChainAddress.chains.indices, id: \.self) { i in
                    let chain = ChainAddress.chains[i]
                    TextField(chain.label, text: Binding(get: { addresses[chain.key] ?? "" }, set: { addresses[chain.key] = $0 }))
                        .textInputAutocapitalization(.never).autocorrectionDisabled().font(.footnote.monospaced())
                }
            }.themedRow()
            Section("Social") {
                ForEach(NameRecordRules.social.indices, id: \.self) { i in
                    let s = NameRecordRules.social[i]
                    TextField(s.label, text: Binding(get: { social[s.key] ?? "" }, set: { social[s.key] = $0 }))
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                }
            }.themedRow()
            Section("Profile") {
                TextField("Website (https://…)", text: $url).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                TextField("Description (160 characters)", text: $about, axis: .vertical)
                TextField("Location (60 characters)", text: $location)
                TextField("Email (shown publicly)", text: $email).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.emailAddress)
                Toggle("Primary name for this address", isOn: $primary)
            }.themedRow()
            Section {
                ForEach($linkRows) { $row in
                    VStack(spacing: 6) {
                        TextField("Label (40 characters)", text: $row.label)
                        TextField("https://…", text: $row.url).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    }
                }.onDelete { linkRows.remove(atOffsets: $0) }
                if linkRows.count < 10 { Button { linkRows.append(EditLink()) } label: { Label("Add link", systemImage: "plus.circle") } }
            } header: { Text("Links") } footer: { Text("Up to 10 https links. Swipe to remove one.") }.themedRow()
            Section {
                ChoiceRow(title: "Picture", selection: $pictureKey, groups: [ChoiceGroup(title: "", choices: [Choice(value: "", title: "The name's own picture")] + heldNFTs.map { item in
                    Choice(value: item.collection.lowercased() + ":" + item.text("serial"), title: L10n.f("Collection %@ · #%@", String(item.collection.prefix(8)) + "…", item.text("serial")))
                })], fallback: "Picture")
            } header: { Text("Profile picture") } footer: { Text("An NFT this wallet holds. It shows only while you still hold it.") }.themedRow()
            Section {
                ShowcasePicker(held: heldNFTs, selection: $showcaseKeys)
            } header: {
                HStack { Text("Showcase NFTs"); Spacer(); Text(L10n.f("%@ of %@", String(showcaseKeys.count), String(ShowcaseRules.limit))).monospacedDigit() }
            } footer: {
                Text("Tap up to 4 NFTs this wallet holds, in the order you want them shown. Tap one again to remove it. They show on your profile and share card only while you still hold them.")
            }.themedRow()
            if ownInvitation != nil || chatOn {
                Section {
                    Toggle("Let people message me", isOn: $chatOn).disabled(ownInvitation == nil)
                } footer: { Text("Adds your signed chat invitation to the profile, so people can start a private chat with you.") }.themedRow()
            }
            if !badges.isEmpty {
                Section {
                    ForEach(badges) { b in
                        VStack(alignment: .leading, spacing: 3) {
                            Toggle(isOn: Binding(get: { badgeOn[b.id] ?? false }, set: { badgeOn[b.id] = $0 })) { Label(L10n.t(b.label), systemImage: b.icon) }
                            if b.optIn { Text(NameBadges.holderNote).font(Theme.caption).foregroundStyle(Theme.secondary) }
                        }
                    }
                } header: { Text("Badges") } footer: { Text("Badges you have now. Each shows on your profile while you still meet it.") }.themedRow()
            }
            if let problem { Text(problem).foregroundStyle(.orange).themedRow() }
            if let signing {
                Section {
                    NameDetailsRows(rows: signing.rows)
                    Button { Task { await signNow(signing) } } label: { Text(sending ? "Signing…" : "Sign and save · free").frame(maxWidth: .infinity) }
                        .buttonStyle(MintButtonStyle()).disabled(sending || holder != wallet.address)
                    if let unpaid { Button("Use the 0.01 NOID proof instead") { self.signing = nil; proof = unpaid }.disabled(sending) }
                    Button("Change something") { self.signing = nil; self.unpaid = nil }.disabled(sending)
                } header: { Text("You are signing") } footer: {
                    Text(signing.rows.contains { $0.value.hasPrefix("o1") } ? "Your wallet signs these details. Nothing is sent and nothing goes on the chain. App versions before build 169 can't pay a subname saved this way until they are updated."
                         : "Your wallet signs these details. Nothing is sent and nothing goes on the chain.")
                }.themedRow()
            } else if let proof {
                Section {
                    Text(L10n.f("To save, send exactly %@ NOID from this wallet. It proves you hold @%@; the records apply once it's in a block.", proof.amount, name))
                        .font(Theme.caption)
                    NavigationLink { SendView(initialRecipient: proof.payTo, initialAmount: proof.amount, returnsHome: false, fixedAmount: true, fixedRecipient: true) } label: {
                        ThemedLabel("Review proof payment", systemImage: "checkmark.shield")
                    }
                    Button("Check status") { Task { await checkStatus(proof.id) } }
                    if let status { Text(status).font(Theme.caption).foregroundStyle(Theme.secondary) }
                }.themedRow()
            } else {
                Section {
                    Button { Task { await save() } } label: { Text(sending ? "Preparing…" : "Save records").frame(maxWidth: .infinity) }
                        .buttonStyle(MintButtonStyle()).disabled(sending || holder != wallet.address)
                    if savedFree { Label("Saved. No payment was needed.", systemImage: "checkmark.circle.fill").font(Theme.caption).foregroundStyle(Theme.mint) }
                } footer: {
                    Text("Changes to what your profile shows save without a payment once this phone is approved for your wallet. Payment addresses, your primary name, e-mail and the chat invitation need your wallet's signature, which is free, or the 0.01 NOID proof.")
                }.themedRow()
            }
        }
        .navigationTitle("Records for @" + name).navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        .scrollContentBackground(.hidden).background(AmbientBackground())
        .onAppear {
            guard !started else { return }
            started = true
            addresses = current.addresses; social = current.social; url = current.url ?? ""; about = current.description ?? ""
            location = current.location ?? ""; email = current.email ?? ""; primary = current.primary || startPrimary
            linkRows = current.links.map { EditLink(label: $0.label, url: $0.url) }
            pictureKey = current.avatar.map { $0.collection + ":" + $0.serial } ?? ""
            showcaseKeys = Array(current.featured.map { $0.collection + ":" + $0.serial }.prefix(ShowcaseRules.limit))
            chatOn = current.chat != nil
            let c = NameBadges.choices(current.untouched)
            for b in badges { badgeOn[b.id] = b.optIn ? c.shown.contains(b.id) : !c.hidden.contains(b.id) }
        }
        .task {
            if let held = try? await live.localHoldings(owner: holder) {
                heldNFTs = held.items.filter { $0.type == "nft" && $0.text("owner") == holder && !$0.text("serial").isEmpty }
            }
            // The chat invitation belongs to the wallet's first account; offered only when that account holds the name.
            if let root = wallet.accounts.first(where: { $0.index == 0 })?.address, root == holder,
               let own = try? await MessagingProfileStore.shared.invitation(for: root),
               let checked = try? await ConnectedContact.inspect(own), checked.address == holder { ownInvitation = own }
        }
    }
    /// The same rules as the website's `cleanRecords` for these fields; the first problem is named.
    private func checked() -> NameRecordSet? {
        var out = current
        out.addresses = [:]; out.social = [:]
        for chain in ChainAddress.chains {
            let v = (addresses[chain.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !v.isEmpty else { continue }
            guard let ok = ChainAddress.check(chain.key, v) else { problem = L10n.f("That is not a valid %@ address.", chain.label); return nil }
            out.addresses[chain.key] = ok
        }
        for s in NameRecordRules.social {
            var v = (social[s.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if v.hasPrefix("@") { v.removeFirst() }
            guard !v.isEmpty else { continue }
            guard NameRecordRules.socialOK(s.key, v) else { problem = L10n.f("That is not a valid %@ username.", s.label); return nil }
            out.social[s.key] = v
        }
        let u = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if u.isEmpty { out.url = nil } else if let ok = NameRecordRules.httpsURL(u) { out.url = ok } else { problem = L10n.t("The website must be a plain https:// link, 200 characters at most."); return nil }
        let d = about.trimmingCharacters(in: .whitespacesAndNewlines)
        if d.isEmpty { out.description = nil } else if let ok = NameRecordRules.plainText(d, max: 160) { out.description = ok } else { problem = L10n.t("The description: 160 characters at most, plain text."); return nil }
        let l = location.trimmingCharacters(in: .whitespacesAndNewlines)
        if l.isEmpty { out.location = nil } else if let ok = NameRecordRules.plainText(l, max: 60) { out.location = ok } else { problem = L10n.t("The location: 60 characters at most, plain text."); return nil }
        let e = email.trimmingCharacters(in: .whitespacesAndNewlines)
        if e.isEmpty { out.email = nil } else if NameRecordRules.emailOK(e) { out.email = e } else { problem = L10n.t("That is not a valid email address."); return nil }
        out.primary = primary
        var links: [(label: String, url: String)] = []
        for row in linkRows {
            let label = row.label.trimmingCharacters(in: .whitespacesAndNewlines), u = row.url.trimmingCharacters(in: .whitespacesAndNewlines)
            if label.isEmpty && u.isEmpty { continue }
            guard let okLabel = NameRecordRules.plainText(label, max: 40) else { problem = L10n.t("Each link needs a label of 40 characters at most."); return nil }
            guard let okURL = NameRecordRules.httpsURL(u) else { problem = L10n.t("Each link must be a plain https:// address, 200 characters at most."); return nil }
            links.append((label: okLabel, url: okURL))
        }
        guard links.count <= 10 else { problem = L10n.t("10 links at most."); return nil }
        out.links = links
        if pictureKey.isEmpty { out.avatar = nil }
        else {
            let parts = pictureKey.split(separator: ":").map(String.init)
            guard parts.count == 2, heldNFTs.contains(where: { $0.collection.lowercased() == parts[0] && $0.text("serial") == parts[1] }) else {
                problem = L10n.t("The picture must be an NFT this wallet holds."); return nil
            }
            out.avatar = (collection: parts[0], serial: parts[1])
        }
        // Build 138: Showcase NFTs must be held by this wallet; at most 4, in the chosen order.
        guard showcaseKeys.count <= ShowcaseRules.limit else { problem = L10n.t("You can show up to 4 NFTs. Remove one to add another."); return nil }
        var featured: [(collection: String, serial: String)] = []
        for key in showcaseKeys {
            let parts = key.split(separator: ":").map(String.init)
            guard parts.count == 2, heldNFTs.contains(where: { $0.collection.lowercased() == parts[0] && $0.text("serial") == parts[1] }) else {
                problem = L10n.t("A Showcase NFT is no longer in this wallet. Remove it and try again."); return nil
            }
            featured.append((collection: parts[0], serial: parts[1]))
        }
        out.featured = featured
        if chatOn { guard let ownInvitation else { problem = L10n.t("Your chat invitation isn't ready yet. Open Chat once, then try again."); return nil }; out.chat = ownInvitation }
        else { out.chat = nil }
        // Build 132: badge switches change only the profile's two badge lists; every other key is kept.
        let c = NameBadges.choices(current.untouched)
        for b in badges {
            let was = b.optIn ? c.shown.contains(b.id) : !c.hidden.contains(b.id)
            if let on = badgeOn[b.id], on != was { out.untouched = NameBadges.setting(out.untouched, badge: b, on: on) }
        }
        return out
    }
    private func save() async {
        problem = nil
        guard holder == wallet.address, !wallet.locked, !wallet.offlineMode else { problem = L10n.t("Open the wallet that holds this name to edit its records."); return }
        guard let set = checked() else { return }
        guard let url = URL(string: "https://parano1dworld.com/api/names/records"), !NodeEndpoints.paranoid, !ParanoidNetwork.blocked(url) else {
            problem = L10n.t("Name lookups are off in Parano1d mode. Use the address instead."); return
        }
        sending = true; defer { sending = false }
        savedFree = false
        // Build 148: a save that changes only what the profile shows needs no payment.
        let payload = set.payload()
        if !NameDisplay.needsProof(new: payload, current: current.payload()), let key = NameDisplay.deviceKey(for: holder, create: true) {
            var outcome = await NameDisplay.save(name: name, address: holder, key: key, records: payload)
            if outcome == .needsLink {
                do {
                    let context = try await wallet.requireAuthentication(L10n.t("Approve this phone for your profile. Nothing is sent."), fresh: true)
                    try await NameDisplay.link(address: holder, key: key, context: context)
                    outcome = await NameDisplay.save(name: name, address: holder, key: key, records: payload)
                } catch is CancellationError { return }
                catch { problem = error.localizedDescription; return }
            }
            switch outcome {
            case .saved: savedFree = true; return
            case .needsLink: problem = L10n.t("This phone couldn't be approved for your profile. Nothing was saved."); return
            case .failed(let text): problem = text; return
            case .needsProof: break   // falls through to the proof payment
            }
        }
        var request = URLRequest(url: url); request.httpMethod = "POST"; request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type"); request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["name": name, "holder": holder, "records": payload])
        let session = URLSession(configuration: .ephemeral, delegate: RejectRedirects(), delegateQueue: nil)
        guard let (data, response) = try? await session.data(for: request), let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            problem = L10n.t("Names can't be looked up right now. Try again shortly."); return
        }
        // The service answers either {request: {...}} or, since 24 Dec, the request's fields at the top level with ok: true.
        let req = NameRecordsAnswer.request(body)
        guard (response as? HTTPURLResponse)?.statusCode == 200, let req else {
            // Website kit 0129: a restart of the names service answers 503 with retry: true.
            if body["retry"] as? Bool == true { problem = L10n.t("The names service is restarting. Your edits are kept here; save again in a minute."); return }
            problem = (body["error"] as? String).flatMap { NameRecordRules.plainText($0, max: 200) } ?? L10n.t("The names service refused these records."); return
        }
        // The proof must be paid from this wallet, to a valid address, for 0.01 NOID plus a small tail.
        let amountText = (req["amountMicro"] as? String) ?? (req["amountMicro"] as? NSNumber)?.stringValue ?? ""
        guard let id = req["id"] as? String, (1...80).contains(id.count), id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }),
              let payTo = req["payTo"] as? String, AddressValidator.valid(payTo), payTo != holder,
              req["from"] as? String == holder,
              let micro = UInt64(amountText), (10_000...19_999).contains(micro), let shown = Amounts.format(amountText) else {
            problem = L10n.t("The names service's answer couldn't be checked. Nothing was sent."); return
        }
        if let ask = NameDetailsProof.Ask(answer: req, name: name, holder: holder, records: payload) { signing = ask; unpaid = (id, payTo, shown) }
        else { proof = (id, payTo, shown) }
    }
    private func signNow(_ ask: NameDetailsProof.Ask) async {
        guard !sending else { return }
        sending = true; problem = nil; defer { sending = false }
        do {
            switch try await NameDetailsProof.sign(ask, wallet: wallet) {
            case .saved: signing = nil; unpaid = nil; savedFree = true
            case .payInstead: signing = nil; proof = unpaid
            case .failed(let text): signing = nil; unpaid = nil; problem = L10n.t(text)
            }
        } catch is CancellationError { return }
        catch { problem = error.localizedDescription }
    }
    private func checkStatus(_ id: String) async {
        guard let encoded = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_"))),
              let url = URL(string: "https://parano1dworld.com/api/names/records/" + encoded),
              let body = try? await NameResolver.shared.json(url) else { status = L10n.t("Names can't be looked up right now. Try again shortly."); return }
        switch body["state"] as? String {
        case "applied": status = L10n.t("Saved. The records are now on the profile.")
        case "refused": status = L10n.t("Refused: the payment didn't come from the wallet that holds the name. It is refunded.")
        case "expired": status = L10n.t("This request expired. Save again for a new proof amount.")
        default: status = L10n.t("Waiting for the proof payment to be in a block.")
        }
    }
}

enum NameRecordsAnswer {
    /// The proof request from a records save: {request: {...}}, or (since 24 Dec) its fields at the top level with ok: true.
    static func request(_ body: [String: Any]) -> [String: Any]? {
        if let nested = body["request"] as? [String: Any] { return nested }
        return body["ok"] as? Bool == true && body["id"] is String && body["payTo"] is String ? body : nil
    }
}

extension NameResolver {
    func json(_ url: URL, limit: Int = 128 * 1024) async throws -> [String: Any] {
        guard !NodeEndpoints.paranoid, !ParanoidNetwork.blocked(url) else { throw Failure.blocked }
        var request = URLRequest(url: url); request.timeoutInterval = 10; request.cachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: .ephemeral, delegate: RejectRedirects(), delegateQueue: nil)
        guard let (data, response) = try? await session.data(for: request), (response as? HTTPURLResponse)?.statusCode == 200,
              data.count < limit, let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.unavailable }
        return body
    }
}
