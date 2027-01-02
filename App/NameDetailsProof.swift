import Foundation
import CryptoKit
import LocalAuthentication
import SwiftUI

/// Build 169 (owner, 1 Jan 2027, in the website chat: free proofs instead of the 0.01 NOID payment; website kit 0149).
/// The payment details of an @name can be proved by a signature of the wallet that holds it. Nothing is sent and nothing
/// goes on the chain. This phone works out what was signed and checks the signature itself: the names service's word that
/// a name is "signed" counts for nothing.
enum NameDetailsProof {
    /// The website's `canonical`: keys in code-unit order, strings as JSON.stringify writes them, whole numbers only.
    /// Written out here because JSONSerialization sorts keys its own way, and one different byte is a different hash.
    static func canonical(_ value: Any) -> String? {
        switch value {
        case let text as String: return quoted(text)
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "true" : "false" }
            let d = number.doubleValue
            return d == d.rounded() && abs(d) <= 9_007_199_254_740_991 ? String(Int64(d)) : nil
        case let list as [Any]:
            let parts = list.compactMap(canonical)
            return parts.count == list.count ? "[" + parts.joined(separator: ",") + "]" : nil
        case let object as [String: Any]:
            var parts: [String] = []
            for key in object.keys.sorted(by: { Array($0.utf16).lexicographicallyPrecedes(Array($1.utf16)) }) {
                guard let v = canonical(object[key]!) else { return nil }
                parts.append(quoted(key) + ":" + v)
            }
            return "{" + parts.joined(separator: ",") + "}"
        default: return value is NSNull ? "null" : nil
        }
    }
    private static func quoted(_ s: String) -> String {
        var out = "\""
        for u in s.unicodeScalars {
            switch u.value {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x08: out += "\\b"
            case 0x0C: out += "\\f"
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            case 0..<0x20: out += String(format: "\\u%04x", u.value)
            default: out.unicodeScalars.append(u)
            }
        }
        return out + "\""
    }
    static func hash(salt: String, records: [String: Any]) -> String? {
        guard isHex(salt, 32), let text = canonical(NameDisplay.paidPart(records)) else { return nil }
        return NameDisplay.sha256Hex(salt + "\n" + text)
    }
    static func isHex(_ s: String, _ n: Int) -> Bool { s.utf8.count == n && s.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) } }
    static func validRequest(_ s: String) -> Bool { s.utf8.count == 12 && s.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 122) } }
    static func message(name: String, holder: String, request: String, hash: String) -> String {
        "parano1d-world:name-payment-details:v1\nName: @\(name)\nWallet: \(holder)\nRequest: \(request)\nDetails: \(hash)"
    }
    /// The request number and hash of a message, when it is exactly this name's and this holder's.
    static func read(_ text: String, name: String, holder: String) -> (request: String, hash: String)? {
        let lines = text.components(separatedBy: "\n")
        guard lines.count == 5, lines[3].hasPrefix("Request: "), lines[4].hasPrefix("Details: ") else { return nil }
        let request = String(lines[3].dropFirst(9)), hash = String(lines[4].dropFirst(9))
        guard validRequest(request), isHex(hash, 64), text == message(name: name, holder: holder, request: request, hash: hash) else { return nil }
        return (request, hash)
    }

    // MARK: Checking someone else's

    private actor Checked { var good = Set<String>(); func has(_ k: String) -> Bool { good.contains(k) }; func add(_ k: String) { if good.count > 200 { good.removeAll() }; good.insert(k) } }
    private static let checked = Checked()
    /// True when `holder`'s wallet signed exactly these payment details for `name`. `records`: what the service shows now.
    static func holds(answer j: [String: Any], name: String, holder: String, records: [String: Any]) async -> Bool {
        guard j["private"] as? Bool != true, j["name"] as? String == name, j["from"] as? String == holder,
              let text = j["message"] as? String, let m = read(text, name: name, holder: holder),
              let salt = j["salt"] as? String, hash(salt: salt, records: records) == m.hash,
              let proof = j["proof"] as? [String: Any], let intent = proof["intent_hex"] as? String, intent.utf8.count <= 400_000 else { return false }
        let key = NameDisplay.sha256Hex(text + "\n" + intent)
        if await checked.has(key) { return true }
        guard let out = try? await NativeCore.shared.call(["op": "wallet_proof_check", "address": holder, "name": name, "request": m.request, "hash": m.hash, "intent_hex": intent]),
              out["valid"] as? Bool == true, out["message"] as? String == text else { return false }
        await checked.add(key); return true
    }
    static func holds(name: String, holder: String, records: [String: Any]) async -> Bool {
        guard NameRules.typedName(name) == name, let url = URL(string: "https://parano1dworld.com/api/names/details-proof/" + name),
              let j = try? await NameResolver.shared.json(url, limit: 512 * 1024) else { return false }
        return await holds(answer: j, name: name, holder: holder, records: records)
    }

    // MARK: Signing our own

    /// Payment details this phone has checked against a service's answer and can sign. nil when anything doesn't match.
    struct Ask: Equatable {
        let name: String, holder: String, request: String, hash: String, rows: [Row]
        struct Row: Equatable { let label: String, value: String }
        init?(name: String, holder: String, request: String, hash: String, salt: String, records: [String: Any]) {
            guard NameRules.typedName(name) == name, AddressValidator.valid(holder), NameDetailsProof.validRequest(request),
                  NameDetailsProof.hash(salt: salt, records: records) == hash else { return nil }
            self.name = name; self.holder = holder; self.request = request; self.hash = hash
            rows = NameDetailsProof.rows(records)
        }
        /// From the answer to a records save. An older service sends no `signMessage`: the payment proof is used then.
        init?(answer: [String: Any], name: String, holder: String, records: [String: Any]) {
            guard let text = answer["signMessage"] as? String, let m = NameDetailsProof.read(text, name: name, holder: holder),
                  answer["id"] as? String == m.request, let salt = answer["salt"] as? String else { return nil }
            self.init(name: name, holder: holder, request: m.request, hash: m.hash, salt: salt, records: records)
        }
    }
    /// Everything that is being signed, in plain words. Addresses are shown whole: they are where money goes.
    static func rows(_ r: [String: Any]) -> [Ask.Row] {
        func pairs(_ key: String) -> [(String, String)] {
            (r[key] as? [String: Any] ?? [:]).sorted { $0.key < $1.key }.map { ($0.key, $0.value as? String ?? ($0.value as? NSNumber)?.stringValue ?? "?") }
        }
        var out: [Ask.Row] = []
        for (k, v) in pairs("addresses") { out.append(.init(label: k.uppercased(), value: v)) }
        for (k, v) in pairs("subnames") { out.append(.init(label: L10n.f("Subname %@ pays", k), value: v)) }
        for (k, v) in pairs("splits") { out.append(.init(label: L10n.f("Share of %@", k), value: v + "%")) }
        if let e = r["email"] as? String { out.append(.init(label: L10n.t("Email"), value: e)) }
        if r["chat"] != nil { out.append(.init(label: L10n.t("Messages"), value: L10n.t("On"))) }
        out.append(.init(label: L10n.t("Primary name"), value: L10n.t(r["primary"] as? Bool == true ? "Yes" : "No")))
        let profile = r["profile"] as? [String: Any] ?? [:]
        out.append(.init(label: L10n.t("Profile"), value: L10n.t(profile["private"] as? Bool == true ? "Private" : "Public")))
        out.append(.init(label: L10n.t("Paying this name"), value: L10n.t(profile["payPaused"] as? Bool == true ? "Paused" : "On")))
        // Anything this app doesn't know by name is still part of what is signed, so it is never left out.
        let known: Set<String> = ["addresses", "subnames", "splits", "email", "chat", "primary", "profile"]
        for (k, v) in NameDisplay.paidPart(r).sorted(by: { $0.key < $1.key }) where !known.contains(k) { out.append(.init(label: k, value: String((canonical(v) ?? "?").prefix(200)))) }
        for (k, v) in profile.sorted(by: { $0.key < $1.key }) where !NameDisplay.displayProfileKeys.contains(k) && k != "private" && k != "payPaused" { out.append(.init(label: k, value: String((canonical(v) ?? "?").prefix(200)))) }
        return out
    }
    enum Outcome: Equatable { case saved, payInstead, failed(String) }
    static func outcome(status: Int, body: [String: Any]) -> Outcome {
        switch status {
        case 200 where body["saved"] as? Bool == true: return .saved
        case 404, 405, 503: return .payInstead
        case 403: return .failed("The names service didn't accept this signature. Nothing was saved.")
        case 409: return .failed("This request ended, or the name left this wallet. Save again.")
        default: return .failed((body["error"] as? String).flatMap { NameRecordRules.plainText($0, max: 200) } ?? "The names service refused these records.")
        }
    }
    /// Signs on this phone and hands the signature to the names service.
    @MainActor static func sign(_ ask: Ask, wallet: WalletState) async throws -> Outcome {
        let context = try await wallet.requireAuthentication(L10n.f("Sign the payment details of @%@. Nothing is sent.", ask.name), fresh: true)
        guard wallet.address == ask.holder else { throw AppFailure("Selected wallet changed; review again.") }
        let proof = try await WalletVault.shared.detailsProof(name: ask.name, request: ask.request, hash: ask.hash, holder: ask.holder, context: context)
        guard proof["address"] as? String == ask.holder, proof["message"] as? String == message(name: ask.name, holder: ask.holder, request: ask.request, hash: ask.hash),
              let pages = proof["pages_hex"] as? String, pages.count == 646, let intent = proof["intent_hex"] as? String, !intent.isEmpty else {
            throw AppFailure("The signature couldn't be checked. Nothing was sent.")
        }
        guard let (status, body) = await NameDisplay.post("records-sign", ["id": ask.request, "proof": ["pages_hex": pages, "intent_hex": intent]]) else {
            throw AppFailure("Names can't be looked up right now. Try again shortly.")
        }
        return outcome(status: status, body: body)
    }

    // MARK: A request from our own site (Wallet Link)

    /// `p1w_signNameDetails`. Only from Parano1d World, only for this wallet, and only when the hash is what this phone
    /// works out from the details shown. The `partial` form (a private name's settings) carries a hash the phone can't
    /// work out, so it could hide a changed payment address. It is never signed here.
    static func request(_ params: Any?, origin: String, wallet: String) -> Ask? {
        guard ["https://parano1dworld.com", "https://www.parano1dworld.com"].contains(origin),
              let list = params as? [Any], list.count == 1, let q = list[0] as? [String: Any], Set(q.keys) == ["address", "name", "request", "hash", "records", "salt"],
              q["address"] as? String == wallet, let name = q["name"] as? String, let request = q["request"] as? String, let hash = q["hash"] as? String,
              let salt = q["salt"] as? String, let records = q["records"] as? [String: Any] else { return nil }
        return Ask(name: name, holder: wallet, request: request, hash: hash, salt: salt, records: records)
    }
}

/// What is about to be signed, line by line.
struct NameDetailsRows: View {
    let rows: [NameDetailsProof.Ask.Row]
    var body: some View {
        ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
            VStack(alignment: .leading, spacing: 3) {
                Text(row.label).font(Theme.caption).foregroundStyle(Theme.secondary)
                Text(row.value).font(row.value.count > 24 ? .footnote.monospaced() : Theme.body).textSelection(.enabled)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
