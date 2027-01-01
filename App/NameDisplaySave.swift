import Foundation
import CryptoKit
import LocalAuthentication

/// Build 148 (owner 25 Dec: "make profile changes free after initial verification"; website kit 0136).
/// What a profile shows can be saved without a payment, signed by a device key this wallet approved once.
/// Payment addresses, splits, subnames, primary name, e-mail, the chat invitation, Private and Allow Pay still need the
/// 0.01 NOID proof: a stolen phone key must never change where money or messages go.
enum NameDisplay {
    static let displayKeys: Set<String> = ["avatar", "social", "url", "description", "location", "links", "featured"] // data key, not shown
    static let displayProfileKeys: Set<String> = ["hideAmounts", "hideBalance", "hideAddress", "showPool", "show", "layout", "slots", "hiddenBadges", "shownBadges"]

    /// The part of a records document that saves free. Unknown keys are never treated as display.
    static func displayPart(_ records: [String: Any]) -> [String: Any] {
        var out: [String: Any] = [:]
        for (key, value) in records where displayKeys.contains(key) { out[key] = value }
        if let profile = records["profile"] as? [String: Any] {
            let shown = profile.filter { displayProfileKeys.contains($0.key) }
            if !shown.isEmpty { out["profile"] = shown }
        }
        return out
    }
    /// Everything else: it needs the proof payment.
    static func paidPart(_ records: [String: Any]) -> [String: Any] {
        var out: [String: Any] = [:]
        for (key, value) in records where !displayKeys.contains(key) && key != "profile" { out[key] = value }
        if let profile = records["profile"] as? [String: Any] {
            let rest = profile.filter { !displayProfileKeys.contains($0.key) }
            if !rest.isEmpty { out["profile"] = rest }
        }
        return out
    }
    static func text(_ value: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
        return String(data: data, encoding: .utf8)
    }
    /// True when the save changes anything outside the display part.
    static func needsProof(new: [String: Any], current: [String: Any]) -> Bool {
        guard let a = text(paidPart(new)), let b = text(paidPart(current)) else { return true }
        return a != b
    }
    static func sha256Hex(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
    static func message(name: String, at: Int64, json: String) -> String { "parano1d-world:name-display:\(name):\(at):\(sha256Hex(json))" }
    static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    // MARK: The device key (this phone only; never backed up, never leaves the phone)

    private static let service = "com.koajent.parano1d.wallet.names-device"
    static func deviceKey(for address: String, create: Bool) -> Curve25519.Signing.PrivateKey? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: address]
        var found: CFTypeRef?
        if SecItemCopyMatching(query.merging([kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]) { $1 } as CFDictionary, &found) == errSecSuccess,
           let data = found as? Data, let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: data) { return key }
        guard create else { return nil }
        let key = Curve25519.Signing.PrivateKey()
        let add = query.merging([kSecValueData as String: key.rawRepresentation,
                                 kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]) { $1 }
        SecItemDelete(query as CFDictionary)
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess ? key : nil
    }

    // MARK: Saving

    enum Outcome: Equatable { case saved, needsLink, needsProof, failed(String) }
    static func body(name: String, address: String, key: Curve25519.Signing.PrivateKey, at: Int64, records: [String: Any]) -> [String: Any]? {
        guard NameRules.typedName(name) == name, let json = text(displayPart(records)), json.count <= 8000,
              let signature = try? key.signature(for: Data(message(name: name, at: at, json: json).utf8)) else { return nil }
        return ["name": name, "address": address, "key": hex(key.publicKey.rawRepresentation), "at": at, "sig": hex(signature), "json": json]
    }
    static func outcome(status: Int, body: [String: Any]) -> Outcome {
        let code = body["code"] as? String
        switch status {
        case 200: return body["saved"] as? Bool == true ? .saved : .failed(L10n.t("The names service's answer couldn't be checked. Nothing was saved."))
        case 401 where code == "link": return .needsLink
        case 400 where code == "needs-proof": return .needsProof
        case 404, 405: return .needsProof   // a names service older than kit 0136: use the proof payment
        case 403: return .failed(L10n.t("This wallet doesn't hold that name any more."))
        case 429: return .failed(L10n.t("Too many saves in the last hour. Try again later."))
        case 503: return .failed(L10n.t("The names service couldn't check the holder. Try again in a minute."))
        default: return .failed((body["error"] as? String).flatMap { NameRecordRules.plainText($0, max: 200) } ?? L10n.t("The names service refused these records."))
        }
    }
    private static func post(_ path: String, _ object: [String: Any]) async -> (Int, [String: Any])? {
        guard !NodeEndpoints.paranoid, let url = URL(string: "https://parano1dworld.com/api/names/" + path), !ParanoidNetwork.blocked(url),
              let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        var request = URLRequest(url: url); request.httpMethod = "POST"; request.timeoutInterval = 20; request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type"); request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = data
        let session = URLSession(configuration: .ephemeral, delegate: RejectRedirects(), delegateQueue: nil)
        guard let (answer, response) = try? await session.data(for: request), let http = response as? HTTPURLResponse else { return nil }
        return (http.statusCode, (try? JSONSerialization.jsonObject(with: answer)) as? [String: Any] ?? [:])
    }
    static func save(name: String, address: String, key: Curve25519.Signing.PrivateKey, records: [String: Any]) async -> Outcome {
        let at = Int64(Date().timeIntervalSince1970 * 1000)
        guard let object = body(name: name, address: address, key: key, at: at, records: records) else { return .needsProof }
        guard let (status, answer) = await post("display", object) else { return .failed(L10n.t("Names can't be looked up right now. Try again shortly.")) }
        return outcome(status: status, body: answer)
    }
    /// Approves this phone's device key for the wallet: a wallet proof made and checked in the wallet core. Nothing is sent
    /// to the chain. The proof names only this wallet's address and this device key.
    static func link(address: String, key: Curve25519.Signing.PrivateKey, context: LAContext) async throws {
        let device = hex(key.publicKey.rawRepresentation)
        try await register(address: address, device: device, proof: approval(address: address, device: device, context: context))
    }
    /// Hands a checked proof to the names service. Build 156: a browser's proof goes this way too. It is about 180,000
    /// characters and a Wallet Link message holds 32 KB, so it could never travel back through the link.
    static func register(address: String, device: String, proof: [String: Any]) async throws {
        guard let (status, answer) = await post("inbox-link", ["address": address, "key": device, "proof": proof]) else {
            throw AppFailure("Names can't be looked up right now. Try again shortly.")
        }
        guard registered(status: status, body: answer) else {
            throw AppFailure((answer["error"] as? String).flatMap { NameRecordRules.plainText($0, max: 200) } ?? "The names service didn't accept this phone's approval.")
        }
    }
    static func registered(status: Int, body: [String: Any]) -> Bool { status == 200 && body["ok"] as? Bool == true }
    /// The wallet proof for one device key, checked before it leaves the wallet core's answer. Build 155: also used for the
    /// key of a browser the person approves on the Wallet Link panel.
    static func approval(address: String, device: String, context: LAContext) async throws -> [String: Any] {
        let proof = try await WalletVault.shared.walletProof(deviceKey: device, context: context)
        guard proof["address"] as? String == address, proof["message"] as? String == "parano1d-world:inbox-key:\(address):\(device)",
              let pages = proof["pages_hex"] as? String, pages.count == 646, let intent = proof["intent_hex"] as? String, !intent.isEmpty else {
            throw AppFailure("The approval couldn't be checked. Nothing was sent.")
        }
        return ["pages_hex": pages, "intent_hex": intent]
    }
}
