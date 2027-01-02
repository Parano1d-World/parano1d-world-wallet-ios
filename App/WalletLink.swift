import Foundation
import CryptoKit
import Security
import SwiftUI
import UIKit

/// Wallet Link: approve or reject requests from websites the person chooses to link.
/// A website (parano1dworld.com, or any site using parano1d-connect.js) shows a QR code or an
/// "Open the Parano1d World app" link. This phone answers through the website's relay, sealed end to end, with the
/// same protocol as the web and Desktop wallets (p1wc1: P-256 ECDH, HKDF-SHA256, AES-256-GCM, counters).
/// The key never leaves the phone: the site can only ask for the address and ask for approvals, and every trade
/// is rebuilt and reviewed by this app's own OperationReview before Face ID or the app code.
enum WalletLinkProtocol {
    static let version = "p1wc1"
    static let linkBase = "https://parano1dworld.com/walletlink#"
    /// The one-tap link a website opens on the same phone. It is on its own host because iOS keeps a link to the
    /// page's own domain in the browser; a different host opens this app directly (like other wallets' link hosts).
    static let directLinkBase = "https://go.parano1dworld.com/walletlink#"
    /// Build 162 (owner, 1 Jan: "it should open the external app and connect with prompt"): the "Open the app" button on the
    /// link page, for browsers that keep web links to themselves. Same contents, same review, same code to compare.
    static let appLinkBase = "paramo1d://walletlink/"
    static let relay = "https://parano1dworld.com/api/wallet-link/"
    static let maxPlain = 32 * 1024, maxBox = 48 * 1024

    struct Link: Equatable { let sid: String; let sitePub: String }
    struct Keys { let s2w: SymmetricKey; let w2s: SymmetricKey; let code: String }

    static func b64u(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    static func unb64u(_ text: String) -> Data? {
        guard text.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else { return nil }
        var s = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        return Data(base64Encoded: s)
    }
    private static func token(_ s: Substring, count: Int) -> Bool {
        s.count == count && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }
    /// Accepts the full link, or the bare "p1wc1.<sid>.<sitePub>" from a QR code. Anything else is refused.
    static func parse(_ text: String) -> Link? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count <= 300 else { return nil }
        let payload = t.hasPrefix(linkBase) ? String(t.dropFirst(linkBase.count))
            : t.hasPrefix(directLinkBase) ? String(t.dropFirst(directLinkBase.count))
            : t.hasPrefix(appLinkBase) ? String(t.dropFirst(appLinkBase.count)) : t
        let parts = payload.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == version, token(parts[1], count: 22), token(parts[2], count: 87),
              let pub = unb64u(String(parts[2])), pub.count == 65, pub.first == 4,
              (try? P256.KeyAgreement.PublicKey(x963Representation: pub)) != nil else { return nil }
        return Link(sid: String(parts[1]), sitePub: String(parts[2]))
    }
    /// Only secure sites (and a local test server) may link, plus desktop apps under their own app id (owner, 17 Dec).
    static func originOK(_ origin: String) -> Bool {
        origin.range(of: #"^(?:https://[a-z0-9.-]{1,200}(?::\d{1,5})?|http://(?:127\.0\.0\.1|localhost):\d{2,5})$"#, options: .regularExpression) != nil
            || appName(origin) != nil
    }
    /// A desktop app's id, `app:<name>` (a–z, 0–9 and -, 3–32 characters). No browser vouches for it.
    static func appName(_ origin: String) -> String? {
        guard origin.range(of: #"^app:[a-z0-9-]{3,32}$"#, options: .regularExpression) != nil else { return nil }
        return String(origin.dropFirst(4))
    }
    /// How a linked site or app is named on screen: a site by its host, an app as "<name> (desktop app)".
    static func displayName(_ origin: String) -> String {
        if let app = appName(origin) { return L10n.f("%@ (desktop app)", app) }
        return URL(string: origin)?.host ?? origin
    }
    /// The site's optional return page (relay `info.return`): https (or the local test server), exactly the linked
    /// origin, no user or password, at most 512 characters. Anything else is ignored.
    static func returnPage(_ raw: Any?, origin: String) -> URL? {
        guard let text = raw as? String, (1...512).contains(text.count), let url = URL(string: text),
              let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(), url.user == nil, url.password == nil else { return nil }
        let own = scheme + "://" + host + (url.port.map { ":\($0)" } ?? "")
        return own == origin && originOK(own) ? url : nil
    }
    /// Same look-alike warnings as the extension and web wallet.
    static func warnings(_ origin: String) -> [String] {
        if let app = appName(origin) {
            var w = ["This is a desktop app. Its name comes from the app itself and isn't checked by a browser. Only link if you opened this app yourself."]
            if app.range(of: "parano1d|paranoid|noid", options: .regularExpression) != nil {
                w.append("This app uses a name like Parano1d World or NOID. Parano1d World never links through a desktop app id.")
            }
            return w
        }
        guard let host = URL(string: origin)?.host?.lowercased() else { return [] }
        var w: [String] = []
        if host.hasPrefix("xn--") || host.contains(".xn--") { w.append("This address uses look-alike characters (punycode). Check it carefully.") }
        if host.range(of: "parano1d|paranoid", options: .regularExpression) != nil,
           !["parano1dworld.com", "www.parano1dworld.com"].contains(host) {
            w.append("This site uses a name like Parano1d World but is not its official address.")
        }
        if host.split(separator: ".").count > 4 { w.append("Unusually long site address.") }
        return w
    }
    static func derive(_ me: P256.KeyAgreement.PrivateKey, sitePub: String, sid: String, origin: String) throws -> Keys {
        guard originOK(origin), let salt = unb64u(sid), salt.count == 16, let pubBytes = unb64u(sitePub) else { throw AppFailure("This link isn't valid.") }
        let peer = try P256.KeyAgreement.PublicKey(x963Representation: pubBytes)
        let shared = try me.sharedSecretFromKeyAgreement(with: peer)
        let ikm = SymmetricKey(data: shared.withUnsafeBytes { Data($0) })
        func key(_ dir: String, _ bytes: Int) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: salt, info: Data("\(version)|\(dir)|\(origin)".utf8), outputByteCount: bytes)
        }
        let codeBytes = key("code", 4).withUnsafeBytes { Array($0) }
        let n = codeBytes.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        var code = String(format: "%06u", n % 1_000_000)
        code.insert(" ", at: code.index(code.startIndex, offsetBy: 3))
        return Keys(s2w: key("s2w", 32), w2s: key("w2s", 32), code: code)
    }
    static func nonce(_ n: UInt64) throws -> AES.GCM.Nonce {
        var bytes = [UInt8](repeating: 0, count: 12)
        for i in 0..<8 { bytes[4 + i] = UInt8((n >> (56 - 8 * UInt64(i))) & 0xff) }
        return try AES.GCM.Nonce(data: bytes)
    }
    static func aad(_ sid: String, _ dir: String, _ n: UInt64) -> Data { Data("\(version)|\(sid)|\(dir)|\(n)".utf8) }

    /// The phone's side of one link: it seals with w2s and opens s2w, and refuses any counter it has already seen.
    struct Channel {
        let keys: Keys, sid: String
        private(set) var sent: UInt64 = 0, seen: UInt64 = 0
        init(keys: Keys, sid: String, sent: UInt64 = 0, seen: UInt64 = 0) { self.keys = keys; self.sid = sid; self.sent = sent; self.seen = seen }
        mutating func seal(_ object: [String: Any]) throws -> String {
            let plain = try JSONSerialization.data(withJSONObject: object)
            guard plain.count <= WalletLinkProtocol.maxPlain else { throw AppFailure("Too large") }
            sent += 1
            let box = try AES.GCM.seal(plain, using: keys.w2s, nonce: WalletLinkProtocol.nonce(sent), authenticating: WalletLinkProtocol.aad(sid, "w2s", sent))
            return "\(sent)." + WalletLinkProtocol.b64u(box.ciphertext + box.tag)
        }
        mutating func open(_ box: String) throws -> [String: Any] {
            guard box.count <= WalletLinkProtocol.maxBox else { throw AppFailure("bad message") }
            let parts = box.split(separator: ".", maxSplits: 1)
            guard parts.count == 2, parts[0].count <= 16, parts[0].first != "0", let n = UInt64(parts[0]), n > seen,
                  let raw = WalletLinkProtocol.unb64u(String(parts[1])), raw.count > 16 else { throw AppFailure("replayed or bad message") }
            let sealed = try AES.GCM.SealedBox(nonce: WalletLinkProtocol.nonce(n), ciphertext: raw.dropLast(16), tag: raw.suffix(16))
            let plain = try AES.GCM.open(sealed, using: keys.s2w, authenticating: WalletLinkProtocol.aad(sid, "s2w", n))
            guard let object = try JSONSerialization.jsonObject(with: plain) as? [String: Any] else { throw AppFailure("bad message") }
            seen = n
            return object
        }
    }
}

/// Talks to the website's relay. It only ever carries sealed boxes; the relay can't read them.
enum WalletLinkRelay {
    struct Failure: Error { let status: Int; let message: String }
    private static func call(_ path: String, body: [String: Any]? = nil, timeout: TimeInterval = 15) async throws -> [String: Any] {
        guard let url = URL(string: WalletLinkProtocol.relay + path) else { throw Failure(status: 0, message: "Wallet Link is not answering.") }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue("parano1d-wallet-ios", forHTTPHeaderField: "x-p1w-client")
        if let body {
            request.httpMethod = "POST"; request.setValue("application/json", forHTTPHeaderField: "content-type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (200..<300).contains(status), json["ok"] as? Bool == true else {
            throw Failure(status: status, message: (json["error"] as? String) ?? "Wallet Link is not answering.")
        }
        return json
    }
    /// Build 153 (owner's recording, 31 Dec: "wallet link connect is not seamless"): the link service answers 503 when its
    /// server is slow for a moment, and that means "ask again", never "failed". Linking now keeps asking by itself for
    /// about half a minute. An expired or already answered code (404, 409) and a refusal are final and shown at once.
    static func mayRecover(_ error: Error) -> Bool {
        if let failure = error as? Failure { return failure.status == 0 || (500...599).contains(failure.status) }
        if let url = error as? URLError {
            return [.networkConnectionLost, .notConnectedToInternet, .timedOut, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed].contains(url.code)
        }
        return false
    }
    /// At least 3 tries, so time the phone spent suspended in the background doesn't use them up.
    static func givesUp(tries: Int, seconds: TimeInterval) -> Bool { tries >= 8 || (tries >= 3 && seconds > 30) }
    static func patiently<T>(pause: TimeInterval = 1, _ work: () async throws -> T) async throws -> T {
        let start = Date()
        var tries = 0
        while true {
            do { return try await work() }
            catch {
                tries += 1
                guard !Task.isCancelled, mayRecover(error), !givesUp(tries: tries, seconds: Date().timeIntervalSince(start)) else { throw error }
                try await Task.sleep(nanoseconds: UInt64(pause * Double(min(tries, 3)) * 1_000_000_000))
            }
        }
    }
    static func info(_ sid: String) async throws -> [String: Any] {
        try await patiently { try await call("info?sid=" + sid, timeout: 12) }
    }
    /// The wallet's hello. The relay takes the same box from the same wallet key again, and the site refuses a repeated
    /// counter, so sending it twice can't link twice.
    static func hello(_ sid: String, box: String, walletPub: String) async throws {
        try await patiently { try await send(sid, box: box, walletPub: walletPub) }
    }
    /// Build 84 (owner, 10 Dec: "not answering" hid the real cause): say what actually went wrong.
    static func describe(_ error: Error) -> String {
        if let failure = error as? Failure {
            switch failure.status {
            case 404: return "This code has expired. Ask the site for a new one."
            case 409: return "Another wallet already answered this code. If that wasn't you, ask the site for a new code."
            case 503: return "Wallet Link is busy. Try again in a moment."
            case 401, 403: return "The site's link service didn't accept this app. Update the app, or ask the site for a new code."
            case 500...599: return "The site's link service had a problem (\(failure.status)). Try again in a moment."
            case 429: return "Too many tries. Wait a few minutes, then try again."
            // Build 85: only this app's own wording is shown, never text supplied by the link service.
            default: return "The site's link service sent an answer this app can't read (\(failure.status)). Ask the site for a new code."
            }
        }
        if let url = error as? URLError {
            switch url.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed: return "No internet connection. Check Wi-Fi or cellular, then try again."
            case .timedOut: return "The site's link service didn't reply in time. Try again."
            case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed: return "Can't reach the site's link service right now. Try again in a moment."
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot, .clientCertificateRejected:
                return "The site's secure connection couldn't be checked, so nothing was sent. Try another network."
            default: return "Can't reach the site's link service (error \(url.code.rawValue)). Try again."
            }
        }
        return "This link couldn't be read. Ask the site for a new code."
    }
    static func send(_ sid: String, box: String, walletPub: String? = nil) async throws {
        var body: [String: Any] = ["sid": sid, "to": "site", "box": box]
        if let walletPub { body["walletPub"] = walletPub }
        _ = try await call("send", body: body)
    }
    static func receive(_ sid: String, after: Int) async throws -> [String: Any] {
        try await call("recv?sid=\(sid)&side=wallet&after=\(after)", timeout: 35)
    }
}

/// A link waiting for the person to check the code and press Link (nothing has been sent yet).
struct WalletLinkOffer: Identifiable {
    let id = UUID()
    let link: WalletLinkProtocol.Link
    let origin: String
    let code: String
    let warnings: [String]
    fileprivate let me: P256.KeyAgreement.PrivateKey
    fileprivate let keys: WalletLinkProtocol.Keys
    /// The site's own page to go back to on the same phone (owner 8 Dec: one-tap connect). Same origin only.
    var returnURL: URL? = nil
}

@MainActor final class WalletLinkCenter: ObservableObject {
    static let shared = WalletLinkCenter()
    struct Session: Identifiable { let id: String; let origin: String; let code: String; let linkedAt: Date; var returnURL: URL? = nil
        /// The address the person approved for this link (build 89/287, A5): another account ends the link.
        var address: String? = nil }
    @Published private(set) var sessions: [Session] = []
    @Published var offer: WalletLinkOffer? { didSet { if offer?.id != oldValue?.id { step = .review } } }
    @Published var pending: SiteNativeRequest?
    /// Build 89/287 (A3): where a link stands after Link is pressed, shown on the same panel until the site's first
    /// address request is answered.
    enum LinkStep: Equatable { case review, sending, connecting, connected(shared: Bool), failed(String) }
    @Published private(set) var step: LinkStep = .review
    /// A linked site asking to see the address; the question is shown on the Wallet Link panel (A3).
    @Published private(set) var asking: String?
    /// What the panel shows, most urgent first (A1).
    enum PanelKind: Equatable { case request, payAsk, device, link, address, checking, message, back }
    /// Build 119 (website handoff 19 Dec, owner: "Ask in the moment"): a payment request from a site or app whose
    /// Payment requests switch is off asks first, instead of failing at once.
    struct PaymentAsk: Identifiable { let id = UUID(); let origin: String; let recipient: String; let micro: String; let reply: (Bool) -> Void }
    @Published var paymentAsk: PaymentAsk?
    func answerPaymentAsk(_ allow: Bool) {
        guard let ask = paymentAsk else { return }
        paymentAsk = nil
        if allow { SitePayments.set(true, for: ask.origin) }
        ask.reply(allow)
    }
    /// Build 155 (owner, 31 Dec: "asking for proof on every save", and Share refused, in a browser linked to this app):
    /// the site asks this wallet to approve the browser's own key, once. The key can save what an @name profile shows, make
    /// share pictures and send offer messages. It can't move money or change where payments go: those still need a payment
    /// from the wallet. Only Parano1d World may ask, only for the wallet on screen, and it always takes Face ID or the code.
    struct DeviceAsk: Identifiable { let id = UUID(); let origin: String; let address: String; let key: String; var details: NameDetailsProof.Ask? = nil; let reply: (Bool) -> Void }
    @Published var deviceAsk: DeviceAsk?
    func answerDeviceAsk(_ approved: Bool) {
        guard let ask = deviceAsk else { return }
        deviceAsk = nil; ask.reply(approved)
    }
    /// What the site hears once the names service has the approval. The proof itself never goes through the relay.
    nonisolated static var deviceLinked: [String: Any] { ["result": ["linked": true]] }
    nonisolated static func deviceKey(_ params: Any?, origin: String, wallet: String) -> String? {
        guard ["https://parano1dworld.com", "https://www.parano1dworld.com"].contains(origin),
              let list = params as? [Any], list.count == 1, let q = list[0] as? [String: Any], Set(q.keys) == ["address", "key"],
              q["address"] as? String == wallet, !wallet.isEmpty, let key = q["key"] as? String,
              key.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil, Set(key).count > 4 else { return nil }
        return key
    }
    var panelKind: PanelKind? {
        if pending != nil { return .request }
        if paymentAsk != nil { return .payAsk }
        if deviceAsk != nil { return .device }
        if offer != nil { return .link }
        if asking != nil { return .address }
        if checking != nil { return .checking }
        if notice != nil { return .message }
        if backTo != nil { return .back }
        return nil
    }
    /// Build 153: the link being looked up right now. The panel shows "Connecting…" from the first moment, so the person
    /// never lands on an app that seems to do nothing. The same link arriving twice is looked up once.
    @Published private(set) var checking: String?
    private var checkingText: String?
    private var checkTask: Task<Void, Never>?
    func cancelCheck() { checkTask?.cancel(); finishCheck() }
    private func finishCheck() { checkTask = nil; checking = nil; checkingText = nil }
    /// Set beside `notice` when the same link can simply be tried again.
    @Published private(set) var retryText: String?
    func tryAgain() { guard let text = retryText else { return }; notice = nil; open(text) }
    /// Links answering a request right now; waking the app leaves them alone.
    private var busy: Set<String> = []
    @Published var notice: String? { didSet { retryText = nil } }
    /// "Back to <site>" after linking or approving, on the same phone only (owner 8 Dec, one-tap connect).
    @Published var backTo: URL?
    /// Build 132 (website handoff 22 Dec, "wallet does not open to connect unless it's unlocked already"): a site whose
    /// request arrived while the app was locked. The lock screen names it; the request waits for the unlock.
    @Published private(set) var waitingUnlock: String?
    nonisolated static let unlockFirst = "Unlock the Parano1d Wallet app, then try again."
    nonisolated static let unlockWait: Double = 120
    /// Where each link's reading left off and when it last did something; kept while the wallet is locked, so the
    /// link resumes quietly after unlock instead of asking for a new code (owner 8 Dec: as convenient as possible).
    private var cursors: [String: Int] = [:]
    private var lastActivity: [String: Date] = [:]
    /// A link opened while the wallet was locked; it opens after unlock.
    @Published private(set) var waiting: String? { didSet { waitingSince = waiting == nil ? nil : Date() } }
    private var waitingSince: Date?
    /// A site's code lives 10 minutes; an older one is not opened after an unlock.
    nonisolated static func stillFresh(since: Date?, now: Date) -> Bool {
        guard let since else { return false }
        return (0..<600).contains(now.timeIntervalSince(since))
    }
    func openWaiting() {
        guard let text = waiting else { return }
        let fresh = Self.stillFresh(since: waitingSince, now: Date())
        waiting = nil
        if fresh { open(text) }
    }
    weak var wallet: WalletState?
    private var tasks: [String: Task<Void, Never>] = [:]
    private var channels: [String: WalletLinkProtocol.Channel] = [:]
    /// Build 85: when the person rejected this link's requests, so a site that keeps asking is disconnected.
    private var rejections: [String: [Date]] = [:]
    nonisolated static func tooManyRejections(_ times: [Date], now: Date) -> Bool { times.filter { now.timeIntervalSince($0) < 120 }.count >= 3 }

    /// Opens a scanned code or a tapped link: reads the site from the relay and shows the code to check.
    func open(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let link = WalletLinkProtocol.parse(text) else { notice = "That isn't a Wallet Link code. Ask the site for a new one."; return }
        guard let wallet, !wallet.locked else { waiting = text; return }
        guard !wallet.offlineMode else { notice = "Turn off Offline mode to link a website."; return }
        // A link this phone already answered (the site's "Open the app" on an approval reuses it): just make sure the link
        // is listening, so the waiting request shows. No new Link screen and no error.
        guard sessions.first(where: { $0.id == link.sid }) == nil else {
            wake()
            // Build 156: nothing waiting means the link is fine and the site just hasn't noticed. Say so and show the way
            // back, instead of an app that seems to do nothing.
            Task {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                guard let back = WalletLinkCenter.wayBack(opened: link.sid, sessions: sessions, showing: panelKind), !wallet.locked else { return }
                backTo = back
            }
            return
        }
        // The same link can arrive twice (the system's link handoff and the URL handler, or a second tap): one check at a
        // time, and a review already showing for it stays as it is.
        guard checking != link.sid, offer?.link.sid != link.sid else { return }
        cancelCheck()
        notice = nil
        // Connect was pressed again on the site: the newest link is the one to answer.
        switch step { case .sending, .connecting: break; default: offer = nil }
        checking = link.sid; checkingText = text
        checkTask = Task { await check(link, text: text) }
    }
    nonisolated static func wayBack(opened sid: String, sessions: [Session], showing: PanelKind?) -> URL? {
        showing == nil ? sessions.first { $0.id == sid }?.returnURL : nil
    }
    private func check(_ link: WalletLinkProtocol.Link, text: String) async {
        do {
            let info = try await WalletLinkRelay.info(link.sid)
            guard !Task.isCancelled, checking == link.sid else { return }
            defer { finishCheck() }
            guard let origin = info["origin"] as? String, WalletLinkProtocol.originOK(origin) else { notice = "Only secure (https) sites can connect."; return }
            if info["paired"] as? Bool == true { notice = "Another wallet already answered this code. If that wasn't you, ask the site for a new code."; return }
            let me = P256.KeyAgreement.PrivateKey()
            let keys = try WalletLinkProtocol.derive(me, sitePub: link.sitePub, sid: link.sid, origin: origin)
            offer = WalletLinkOffer(link: link, origin: origin, code: keys.code, warnings: WalletLinkProtocol.warnings(origin), me: me, keys: keys,
                                    returnURL: WalletLinkProtocol.returnPage(info["return"], origin: origin))
        } catch {
            // Cancelled, replaced by a newer link, or put aside by a lock: nothing to say.
            guard !Task.isCancelled, checking == link.sid || checking == nil else { return }
            finishCheck()
            notice = WalletLinkRelay.describe(error)
            if WalletLinkRelay.mayRecover(error) { retryText = text }
        }
    }

    /// The person pressed Link: only now does anything leave the phone (the hello, sealed).
    /// Build 154 (owner's recording, 31 Dec: linking "needs to be perfect"): one screen instead of two. Link also shares the
    /// address shown on that screen, once, for this link only. Another account, a later question or an older link asks.
    struct AddressConsent: Equatable { let address: String; let until: Date }
    private var consents: [String: AddressConsent] = [:]
    nonisolated static func stillAnswered(_ approved: String?, current: String) -> Bool {
        guard let approved, !approved.isEmpty else { return false }
        return approved == current
    }
    nonisolated static func consentCovers(_ consent: AddressConsent?, address: String, now: Date) -> Bool {
        guard let consent, !address.isEmpty else { return false }
        return consent.address == address && now < consent.until
    }
    /// A browser paused in the background asks only once the person is back on its page. The phone keeps this app running
    /// for a few seconds after that, so the address agreed to on the Link screen still gets there.
    private var finishing = UIBackgroundTaskIdentifier.invalid
    private func finishInBackground() {
        guard finishing == .invalid, !consents.isEmpty else { return }
        finishing = UIApplication.shared.beginBackgroundTask(withName: "wallet-link-finish") { [weak self] in self?.endFinishing() }
        let mine = finishing
        Task { try? await Task.sleep(nanoseconds: 25_000_000_000); if finishing == mine { endFinishing() } }
    }
    private func endFinishing() {
        guard finishing != .invalid else { return }
        UIApplication.shared.endBackgroundTask(finishing); finishing = .invalid
    }

    func accept(_ offer: WalletLinkOffer, allowTrades: Bool, address: String) {
        guard self.offer?.id == offer.id, step == .review else { return }
        step = .sending
        let sid = offer.link.sid, origin = offer.origin
        Task {
            var channel = WalletLinkProtocol.Channel(keys: offer.keys, sid: sid)
            do {
                let hello = try channel.seal(["type": "hello", "app": "ios", "name": "", "v": 1])
                try await WalletLinkRelay.hello(sid, box: hello, walletPub: WalletLinkProtocol.b64u(offer.me.publicKey.x963Representation))
                // Build 85: one link per site name. A new link ends earlier ones and starts with no address access and
                // only the trade setting just chosen, so it can never inherit what an earlier link was allowed.
                for old in sessions.filter({ $0.origin == origin }) { disconnect(old.id) }
                wallet?.disconnect(origin)
                SiteTrades.set(allowTrades, for: origin)
                channels[sid] = channel
                sessions.append(Session(id: sid, origin: origin, code: offer.code, linkedAt: Date(), returnURL: offer.returnURL))
                cursors[sid] = 0; lastActivity[sid] = Date()
                consents[sid] = AddressConsent(address: address, until: Date().addingTimeInterval(300))
                persist()
                tasks[sid] = Task { await listen(sid: sid, origin: origin) }
                // Build 89/287 (A3): stay on "Connecting…" until the site's first address request is answered. If the
                // browser is paused in the background the request comes when the person goes back, and the panel says so.
                guard self.offer?.id == offer.id else { return }
                step = .connecting
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                if self.offer?.id == offer.id, step == .connecting, asking != origin { step = .connected(shared: false) }
            } catch {
                if self.offer?.id == offer.id { step = .failed(WalletLinkRelay.describe(error)) } else { notice = WalletLinkRelay.describe(error) }
            }
        }
    }

    /// Build 89/287 (A3b): when the app comes back to the front, every link asks the relay at once instead of finishing
    /// a long wait the phone may have frozen. A link answering a request right now is left alone.
    /// Build 91/289 (owner 13 Dec: a trade rejected on the phone stayed "Approve on your phone…" on the site).
    /// A reply must reach the site even when the person goes straight back to the browser and iOS suspends this app.
    /// Replies leave in order; one that can't be sent yet waits here and is sent before any later one.
    private var outbox: [String: [String]] = [:]
    private var sending: Set<String> = []
    private func deliver(_ sid: String, _ box: String) async {
        outbox[sid, default: []].append(box)
        await flush(sid)
    }
    private func flush(_ sid: String) async {
        guard !sending.contains(sid) else { return }
        sending.insert(sid)
        defer { sending.remove(sid) }
        let task = UIApplication.shared.beginBackgroundTask(withName: "wallet-link-reply")
        defer { if task != .invalid { UIApplication.shared.endBackgroundTask(task) } }
        while let box = outbox[sid]?.first {
            var sent = false
            for attempt in 0..<4 {
                if (try? await WalletLinkRelay.send(sid, box: box)) != nil { sent = true; break }
                try? await Task.sleep(nanoseconds: UInt64(500_000_000) << UInt64(attempt))
            }
            guard sent, channels[sid] != nil else { break }
            outbox[sid]?.removeFirst()
        }
        if outbox[sid]?.isEmpty == true || channels[sid] == nil { outbox[sid] = nil }
    }

    /// Build 92/290: set when the person starts authorizing a site's request (Face ID, app code, passphrase). From then
    /// on a cancel from the site is ignored, so a request is never reported as rejected while it may be signed.
    static var authorizing = false

    /// Reads the link's later messages without using them up: it opens them on a copy of the channel, so the normal
    /// loop still receives every message in order afterwards. Only a cancel for this request's own id acts.
    private func watchForCancel(sid: String, origin: String, id: String, after: Int) -> Task<Void, Never>? {
        guard let start = channels[sid] else { return nil }
        return Task { [weak self] in
            var peek = start
            var cursor = after
            while !Task.isCancelled {
                guard let got = try? await WalletLinkRelay.receive(sid, after: cursor) else {
                    try? await Task.sleep(nanoseconds: 2_000_000_000); continue
                }
                guard !Task.isCancelled, let self else { return }
                for message in got["msgs"] as? [[String: Any]] ?? [] {
                    guard let n = message["n"] as? Int, n > cursor, let box = message["box"] as? String else { continue }
                    cursor = n
                    guard let object = try? peek.open(box) else { continue }
                    if object["type"] as? String == "cancel", object["id"] as? String == id {
                        self.cancelPending(origin: origin); return
                    }
                }
            }
        }
    }
    /// Build 156: a request the site itself took back. It is answered 4001 like a rejection, but the person rejected nothing,
    /// so it must not count toward ending the link (three quick taps on the site could disconnect it).
    private var takenBack: Set<String> = []
    nonisolated static func countsAsRejection(code: Int?, takenBack: Bool) -> Bool { code == 4001 && !takenBack }
    private func cancelPending(origin: String) {
        takenBack.insert(origin)
        if deviceAsk?.origin == origin, !WalletLinkCenter.authorizing { answerDeviceAsk(false); notice = L10n.f("%@ cancelled the request on the site. Nothing was signed.", WalletLinkProtocol.displayName(origin)); return }
        if paymentAsk?.origin == origin { answerPaymentAsk(false); notice = L10n.f("%@ cancelled the request on the site. Nothing was signed.", WalletLinkProtocol.displayName(origin)); return }
        guard let waiting = pending, waiting.origin == origin, !WalletLinkCenter.authorizing else { return }
        waiting.finish(nil); pending = nil
        notice = L10n.f("%@ cancelled the request on the site. Nothing was signed.", WalletLinkProtocol.displayName(origin))
    }

    /// Build 91/289: when the app last came to the front, and how long a site's request then took to reach the phone.
    static var openedAt: ContinuousClock.Instant?
    static var requestDelay: Duration?

    func wake() {
        guard let wallet, !wallet.locked else { return }
        WalletLinkCenter.openedAt = ContinuousClock().now
        if !restored { restored = true; restore() }
        endIfLockedTooLong()
        for sid in outbox.keys { Task { await flush(sid) } }
        for s in sessions where channels[s.id] != nil && !busy.contains(s.id) {
            tasks[s.id]?.cancel()
            let sid = s.id, origin = s.origin
            tasks[sid] = Task { await listen(sid: sid, origin: origin) }
        }
    }

    /// The person left for another app: "back to the site" and a finished link screen are no longer needed.
    func leftApp() {
        finishInBackground()
        backTo = nil
        if case .connected = step, asking == nil { offer = nil }
        if case .failed = step { offer = nil }
    }

    /// Build 89/287 (A5): a link answers for the account the person approved. If the wallet now shows another account,
    /// the link ends with "bye", so the site asks again.
    nonisolated static func accountMoved(approved: String?, current: String) -> Bool {
        guard let approved, !approved.isEmpty else { return false }
        return approved != current
    }
    func checkAccount() {
        guard let wallet, !wallet.locked else { return }
        let moved = sessions.filter { WalletLinkCenter.accountMoved(approved: $0.address, current: wallet.address) }
        for s in moved { disconnect(s.id) }
        if let first = moved.first {
            notice = L10n.f("You switched accounts, so the link with %@ ended. Connect again on the site.", WalletLinkProtocol.displayName(first.origin))
        }
    }

    /// The panel was swiped closed: a request is rejected, as before; anything else is just put away.
    func closedByPerson(_ kind: PanelKind?) {
        switch kind {
        case .request: if let pending { pending.finish(nil); self.pending = nil }
        case .payAsk: answerPaymentAsk(false)
        case .device: answerDeviceAsk(false)
        case .link: offer = nil
        case .address: if let asking { wallet?.answerSitePrompt(asking, false) }
        case .checking: cancelCheck()
        case .message: notice = nil
        case .back: backTo = nil
        case nil: break
        }
    }

    /// Disconnect: tells the site, forgets the keys and turns trade approvals off for it.
    func disconnect(_ sid: String, tellSite: Bool = true) {
        guard let session = sessions.first(where: { $0.id == sid }) else { return }
        tasks[sid]?.cancel(); tasks[sid] = nil
        if tellSite, var channel = channels[sid], let bye = try? channel.seal(["type": "bye"]) { Task { try? await WalletLinkRelay.send(sid, box: bye) } }
        channels[sid] = nil; cursors[sid] = nil; lastActivity[sid] = nil; rejections[sid] = nil; consents[sid] = nil
        sessions.removeAll { $0.id == sid }
        if !sessions.contains(where: { $0.origin == session.origin }) { SiteTrades.set(false, for: session.origin); SitePayments.set(false, for: session.origin); wallet?.disconnect(session.origin) }
        if pending?.origin == session.origin { pending?.finish(nil); pending = nil }
        if paymentAsk?.origin == session.origin { answerPaymentAsk(false) }
        if deviceAsk?.origin == session.origin { answerDeviceAsk(false) }
        if offer?.link.sid == sid { offer = nil }
        persist()
    }
    /// Build 98/295: one sealed message to the site outside a request (paused / resumed). Sent in order with replies.
    private func tell(_ sid: String, _ message: [String: Any]) {
        guard var out = channels[sid], let sealed = try? out.seal(message) else { return }
        channels[sid] = out
        Task { await deliver(sid, sealed) }
    }
    /// Build 98/295: after unlock, links whose wallet stayed locked longer than the person's setting end, with "bye",
    /// exactly as the site was told when the wallet locked.
    private func endIfLockedTooLong() {
        if LinkLockGrace.expired(), !sessions.isEmpty {
            let host = WalletLinkProtocol.displayName(sessions[0].origin)
            for s in sessions { disconnect(s.id) }
            notice = L10n.f("The link with %@ ended because the wallet stayed locked longer than your setting. Connect again on the site.", host)
        }
        LinkLockGrace.clearLocked()
    }
    /// Delete data, or anything that must end every link now.
    func endAll() { for s in sessions { disconnect(s.id) }; WalletLinkStore.clear() }
    /// Locking the wallet pauses every link: nothing is read or answered while locked, and any waiting request is
    /// closed. Links are remembered in the Keychain (this device only, readable only while the phone is unlocked,
    /// never backed up), so they also carry on after the app is quit, for at most 24 hours idle (owner 8 Dec).
    func pauseAll() {
        // Build 98/295 (owner 14 Dec): the site is told the link is paused and when it ends, so both sides always show
        // the same state. "Right away" ends every link now, with "bye" to each site.
        LinkLockGrace.markLocked()
        let grace = LinkLockGrace.seconds
        if grace == 0 { for s in sessions { disconnect(s.id) } }
        else { for s in sessions where channels[s.id] != nil { tell(s.id, grace > 0 ? ["type": "paused", "ends_after": grace] : ["type": "paused"]) } }
        persist()
        for (sid, task) in tasks { task.cancel(); tasks[sid] = nil }
        if let pending { pending.finish(nil); self.pending = nil }
        answerDeviceAsk(false)
        backTo = nil
        // Build 153: a link not answered yet comes back after the unlock, instead of asking for a new one on the site.
        if let text = checkingText { waiting = text }
        else if let offer, step == .review { waiting = WalletLinkProtocol.version + "." + offer.link.sid + "." + offer.link.sitePub }
        cancelCheck()
        offer = nil
    }
    /// After unlock: each link carries on where it left off, without a new code.
    func resumeAll() {
        if !restored { restored = true; restore() }
        endIfLockedTooLong()
        for s in sessions where channels[s.id] != nil { tell(s.id, ["type": "resumed"]) }
        for s in sessions where tasks[s.id] == nil && channels[s.id] != nil {
            let sid = s.id, origin = s.origin
            tasks[sid] = Task { await listen(sid: sid, origin: origin) }
        }
        checkAccount()
    }

    private var restored = false
    /// Saves every live link: keys, counters and where reading left off.
    func persist() {
        let saved: [WalletLinkStore.Saved] = sessions.compactMap { s in
            guard let ch = channels[s.id] else { return nil }
            return WalletLinkStore.Saved(sid: s.id, origin: s.origin, code: s.code, linkedAt: s.linkedAt, lastActivity: lastActivity[s.id] ?? Date(),
                                         returnURL: s.returnURL?.absoluteString, s2w: ch.keys.s2w.withUnsafeBytes { Data($0) },
                                         w2s: ch.keys.w2s.withUnsafeBytes { Data($0) }, sent: ch.sent, seen: ch.seen, cursor: cursors[s.id] ?? 0,
                                         address: s.address)
        }
        WalletLinkStore.save(saved)
    }
    /// Brings remembered links back after the app was quit. Idle over 24 h, or not for a checked https origin: dropped.
    /// The outgoing counter jumps far ahead so a message sealed just before the app stopped can never reuse a nonce
    /// (the site accepts any higher counter).
    private func restore() {
        for saved in WalletLinkStore.load() where !sessions.contains(where: { $0.id == saved.sid }) {
            guard Date().timeIntervalSince(saved.lastActivity) < 24 * 3600, WalletLinkProtocol.originOK(saved.origin),
                  saved.s2w.count == 32, saved.w2s.count == 32 else { continue }
            let keys = WalletLinkProtocol.Keys(s2w: SymmetricKey(data: saved.s2w), w2s: SymmetricKey(data: saved.w2s), code: saved.code)
            channels[saved.sid] = WalletLinkProtocol.Channel(keys: keys, sid: saved.sid, sent: saved.sent &+ WalletLinkStore.skipAhead, seen: saved.seen)
            sessions.append(Session(id: saved.sid, origin: saved.origin, code: saved.code, linkedAt: saved.linkedAt,
                                    returnURL: saved.returnURL.flatMap { WalletLinkProtocol.returnPage($0, origin: saved.origin) },
                                    address: saved.address))
            cursors[saved.sid] = saved.cursor; lastActivity[saved.sid] = saved.lastActivity
        }
        persist()
    }

    private func listen(sid: String, origin: String) async {
        var fails = 0
        let idleLimit: TimeInterval = 24 * 3600
        while !Task.isCancelled, channels[sid] != nil {
            if Date().timeIntervalSince(lastActivity[sid] ?? Date()) > idleLimit { disconnect(sid); return }
            let got: [String: Any]
            // A relay 503 (main and backup both busy) is "try again", never the end of a link; only 404 ends it.
            do { got = try await WalletLinkRelay.receive(sid, after: cursors[sid] ?? 0); fails = 0 }
            catch let failure as WalletLinkRelay.Failure where failure.status == 404 {
                disconnect(sid, tellSite: false); notice = "The link with \(WalletLinkProtocol.displayName(origin)) has ended."; return
            } catch {
                fails += 1
                try? await Task.sleep(nanoseconds: UInt64(min(30.0, 1.5 * pow(2.0, Double(min(fails, 5) - 1)))) * 1_000_000_000)
                continue
            }
            // Build 89/287: a wait replaced by wake() leaves its messages to the new one (the channel would refuse a
            // repeat anyway).
            guard !Task.isCancelled else { return }
            busy.insert(sid)
            defer { busy.remove(sid); if channels[sid] != nil { persist() } }
            if got["tradeOff"] as? Bool == true { TradingRules.noteRelayOff() }
            for message in got["msgs"] as? [[String: Any]] ?? [] {
                guard let n = message["n"] as? Int, let box = message["box"] as? String else { continue }
                cursors[sid] = max(cursors[sid] ?? 0, n)
                guard var channel = channels[sid], let object = try? channel.open(box) else { continue }
                channels[sid] = channel
                lastActivity[sid] = Date()
                if object["type"] as? String == "bye" {
                    disconnect(sid, tellSite: false); notice = "\(WalletLinkProtocol.displayName(origin)) ended the link."; return
                }
                guard let id = object["id"] as? String, (1...40).contains(id.count), let method = object["method"] as? String else { continue }
                // Build 92/290 (website kit 0094): while a trade or stake waits on this phone, the site's Cancel
                // ({type:"cancel", id}) closes the review if nothing has been authorized yet; the answer is then 4001.
                let watcher = ["p1w_nativeRequest", "p1w_approveDevice", "p1w_signNameDetails"].contains(method) ? watchForCancel(sid: sid, origin: origin, id: id, after: cursors[sid] ?? 0) : nil
                takenBack.remove(origin)
                var reply = await answer(sid: sid, origin: origin, method: method, params: object["params"])
                watcher?.cancel()
                reply["id"] = id
                if WalletLinkCenter.countsAsRejection(code: (reply["error"] as? [String: Any])?["code"] as? Int, takenBack: takenBack.remove(origin) != nil) {
                    let now = Date()
                    rejections[sid] = (rejections[sid] ?? []).filter { now.timeIntervalSince($0) < 120 } + [now]
                }
                guard var out = channels[sid], let sealed = try? out.seal(reply) else { continue }
                channels[sid] = out
                persist()
                await deliver(sid, sealed)
                if method == "p1w_disconnect" { disconnect(sid, tellSite: false); return }
                if WalletLinkCenter.tooManyRejections(rejections[sid] ?? [], now: Date()) {
                    disconnect(sid); notice = "\(WalletLinkProtocol.displayName(origin)) was disconnected: it kept asking after you rejected its requests."; return
                }
            }
        }
    }

    private func error(_ code: Int, _ message: String) -> [String: Any] { ["error": ["code": code, "message": message]] }
    /// Requests the person answers themselves wait for an unlock; quiet reads answer at once.
    nonisolated static func waitsForUnlock(_ method: String) -> Bool { ["p1w_nativeRequest", "p1w_requestAccounts", "p1w_approveDevice", "p1w_signNameDetails"].contains(method) }

    /// Same answers as the in-app browser: the address only after approval, trades only through the app's own review.
    private func answer(sid: String, origin: String, method: String, params: Any?) async -> [String: Any] {
        guard let wallet else { return error(4100, Self.unlockFirst) }
        guard !wallet.offlineMode else { return error(4100, "The wallet is in offline mode. Turn it off, then try again.") }
        if wallet.locked {
            // A request that needs the person waits on the lock screen for up to 2 minutes instead of failing at once.
            guard WalletLinkCenter.waitsForUnlock(method) else { return error(4100, Self.unlockFirst) }
            waitingUnlock = origin
            defer { if waitingUnlock == origin { waitingUnlock = nil } }
            let deadline = Date().addingTimeInterval(Self.unlockWait)
            while wallet.locked, Date() < deadline, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
            guard !wallet.locked else { return error(4100, Self.unlockFirst) }
        }
        // Build 154: the address answer used to run out after 15 minutes and at every lock, so a linked site kept asking for an
        // address it already had. While the link lives, the same account stays answered; another account is asked about, and
        // every request still opens its own review with Face ID or the app code.
        if method != "p1w_disconnect", let known = sessions.first(where: { $0.id == sid })?.address,
           WalletLinkCenter.stillAnswered(known, current: wallet.address) { _ = wallet.allowConnection(origin) }
        let list = params as? [Any] ?? []
        switch method {
        case "p1w_chainId": return ["result": "parano1d:mainnet"]
        case "p1w_accounts": return ["result": wallet.connected(origin) ? [wallet.address] : []]
        case "p1w_requestAccounts":
            let agreed = consents.removeValue(forKey: sid)
            if WalletLinkCenter.consentCovers(agreed, address: wallet.address, now: Date()), wallet.allowConnection(origin) {
                if let i = sessions.firstIndex(where: { $0.id == sid }) { sessions[i].address = wallet.address; persist() }
                if let offer, offer.link.sid == sid { step = .connected(shared: true) }
                return ["result": [wallet.address]]
            }
            if wallet.connected(origin), WalletLinkCenter.stillAnswered(sessions.first(where: { $0.id == sid })?.address, current: wallet.address) {
                if let offer, offer.link.sid == sid { step = .connected(shared: true) }
                return ["result": [wallet.address]]
            }
            // Build 89/287 (A3): the question shows on the Wallet Link panel, above whatever is open.
            let approved = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
                wallet.requestConnection(origin) { done.resume(returning: $0) }
                if wallet.sitePromptOrigin == origin { asking = origin }
            }
            if asking == origin { asking = nil }
            let ok = approved && wallet.connected(origin)
            if ok, let i = sessions.firstIndex(where: { $0.id == sid }) { sessions[i].address = wallet.address; persist() }
            if let offer, offer.link.sid == sid {
                if ok { step = .connected(shared: true) } else { self.offer = nil }
            }
            return ok ? ["result": [wallet.address]] : error(4001, "You rejected the request.")
        case "p1w_balanceState":
            guard wallet.connected(origin) else { return error(4100, "Connect this site to the wallet first (p1w_requestAccounts).") }
            let owner = wallet.address
            guard let node = SiteRequestCenter.shared.node, node.balanceOwner == owner, let raw = node.balanceMicronoid,
                  (1...30).contains(raw.count), raw.allSatisfy({ $0.isASCII && $0.isNumber }) else { return error(4900, "Balance unavailable until this phone verifies it.") }
            return ["result": ["address": owner, "total": raw, "spendable": raw, "pending": "0", "pendingTxs": 0, "readyAtBlock": NSNull(), "stale": node.balance(for: owner) == nil]]
        case "p1w_disconnect":
            wallet.disconnect(origin); SiteTrades.set(false, for: origin); SitePayments.set(false, for: origin)
            return ["result": true]
        case "p1w_approveDevice", "p1w_signNameDetails":
            guard wallet.connected(origin) else { return error(4100, "Connect this site to the wallet first (p1w_requestAccounts).") }
            let details = method == "p1w_signNameDetails" ? NameDetailsProof.request(params, origin: origin, wallet: wallet.address) : nil
            guard let key = details != nil ? "" : method == "p1w_approveDevice" ? WalletLinkCenter.deviceKey(params, origin: origin, wallet: wallet.address) : nil else { return error(-32602, "This request is not one the wallet can check, so it cannot be approved.") }
            guard wallet.localWallet?.recoveryVerified == true else { return error(4100, "This wallet can't sign. Import a signing wallet and verify its backup first.") }
            // The browser asking again (a second tap) replaces its own question; anything else waiting stays first.
            if deviceAsk?.origin == origin, !WalletLinkCenter.authorizing { answerDeviceAsk(false) }
            guard deviceAsk == nil, pending == nil, paymentAsk == nil else { return error(-32002, "A request from this site is already waiting in the wallet.") }
            let approved = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
                WalletLinkCenter.authorizing = false
                deviceAsk = DeviceAsk(origin: origin, address: wallet.address, key: key, details: details) { WalletLinkCenter.authorizing = false; done.resume(returning: $0) }
            }
            if let back = sessions.first(where: { $0.id == sid })?.returnURL { backTo = back }
            if approved, details != nil { return ["result": ["saved": true]] }
            return approved ? WalletLinkCenter.deviceLinked : error(4001, "You rejected the request.")
        case "p1w_nativeRequest":
            guard wallet.connected(origin) else { return error(4100, "Connect this site to the wallet first (p1w_requestAccounts).") }
            // Build 89/287 (ONE staking): a lock is not a trade, so the trade switch doesn't decide it. It is planned on this
            // phone as a transfer to this wallet's own address, and signed only as exactly this lock.
            var stakeRequest: [String: Any]?
            var paymentRequest: [String: Any]?
            if let first = list.first as? [String: Any], SitePayments.isPayment(first["request"]) {
                // Build 114 (owner, 17 Dec): a plain NOID payment. Not a trade, so the trading switch doesn't decide it;
                // its own per-site switch does, and it opens this app's own Send review.
                guard let pay = SitePayments.parse(first["request"]) else { return error(-32602, "This payment request is not one the wallet can check. Nothing was signed.") }
                guard pay.recipient != wallet.address else { return error(-32602, "A payment to this same wallet isn't accepted from a site. Nothing was signed.") }
                if !SitePayments.allowed(origin) {
                    // Ask in the moment (owner, 19 Dec). "Not now" answers 4200 as before; the switch stays off.
                    guard wallet.localWallet?.recoveryVerified == true else { return error(4100, "This wallet can't sign. Import a signing wallet and verify its backup first.") }
                    guard paymentAsk == nil, pending == nil else { return error(-32002, "A request from this site is already waiting in the wallet.") }
                    let allowed = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
                        paymentAsk = PaymentAsk(origin: origin, recipient: pay.recipient, micro: pay.micro) { done.resume(returning: $0) }
                    }
                    guard allowed, SitePayments.allowed(origin) else { return error(4200, SitePayments.off) }
                }
                paymentRequest = ["action": "transfer_noid", "recipient": pay.recipient, "amount_micronoid": pay.micro]
            } else if let first = list.first as? [String: Any], SiteTrades.isStakeLock(first["request"]) {
                guard SiteStake.approvalsOn else { return error(4200, SiteTrades.stakingOff) }
                guard let stake = SiteStake.parse(first["request"]) else { return error(-32602, "This lock request is not one the wallet can check. Nothing was signed.") }
                guard let tip = SiteRequestCenter.shared.node?.verifiedHeight, SiteStake.inRange(stake.unlockHeight, tip: tip) else {
                    return error(4200, "The unlock block is outside the allowed range. Nothing was signed.")
                }
                stakeRequest = stake.request(owner: wallet.address)
            } else {
                guard SiteTrades.allowed(origin) else { return error(4200, "Approving trades from this site is switched off in this wallet (Settings → Security → Connected sites).") }
            }
            guard let first = list.first as? [String: Any], let request = paymentRequest ?? stakeRequest ?? SiteTrades.clean(first["request"]) else {
                return error(-32602, "This request is not one the wallet can check, so it cannot be approved.")
            }
            // Remote trading switch (second lock): a trade can be off for this region; a transfer never is. The link
            // already talks to this same host, so checking its signed rules file here tells it nothing new.
            if TradingRules.gated(request) {
                await TradingRules.refresh()
                guard !(await TradingRules.tradingOff()) else { return error(4200, TradingRules.message) }
            }
            // Build 132: an older request from this same site that is still only waiting (nothing authorized) is
            // replaced, so a site that gave up on it isn't refused with -32002 next time. The older one is answered 4001.
            if let waiting = pending, waiting.origin == origin, !WalletLinkCenter.authorizing {
                waiting.finish(nil); pending = nil
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
            guard pending == nil, SiteRequestCenter.shared.pending == nil else { return error(-32002, "A request from this site is already waiting in the wallet.") }
            guard wallet.localWallet?.recoveryVerified == true else { return error(4100, "This wallet can't sign. Import a signing wallet and verify its backup first.") }
            if let opened = WalletLinkCenter.openedAt { let d = ContinuousClock().now - opened; WalletLinkCenter.requestDelay = d < .seconds(300) ? d : nil }
            let txid = await withCheckedContinuation { (done: CheckedContinuation<String?, Never>) in
                WalletLinkCenter.authorizing = false
                pending = SiteNativeRequest(origin: origin, request: request) { [weak self] txid in
                    WalletLinkCenter.authorizing = false
                    self?.pending = nil; done.resume(returning: txid)
                }
            }
            // "Back to site" after approving or rejecting (website handoff 8 Dec), only for this linked origin's page.
            if let back = sessions.first(where: { $0.origin == origin && $0.returnURL != nil })?.returnURL { backTo = back }
            guard let txid, txid.count == 64, txid.allSatisfy({ "0123456789abcdef".contains($0) }) else { return error(4001, "You rejected the request.") }
            // Build 119: history names who asked for this payment ("Paid parano1dworld.com"), kept on this device only.
            if paymentRequest != nil { HistoryInsights.rememberSitePayment(txid: txid, origin: origin) }
            return ["result": ["txid": txid]]
        default:
            // Signing raw messages or raw transactions from a site is not offered: every approval must be a decoded review.
            return error(4200, "This wallet does not support that method.")
        }
    }
}

/// Screen 1: who is asking, the 6-digit code to match, what linking allows. Nothing is sent until Link.
struct WalletLinkOfferView: View {
    let offer: WalletLinkOffer
    @ObservedObject private var center = WalletLinkCenter.shared
    @EnvironmentObject private var wallet: WalletState
    @State private var allowTrades: Bool
    @State private var allowPayments = false
    @State private var changingLimit = false
    @State private var limit: TradeLimit = .defaultLimit
    init(offer: WalletLinkOffer) {
        self.offer = offer
        // App Store edition: a generic signer. Trade approvals start off for every site; the person turns them on.
        _allowTrades = State(initialValue: false)
    }
    private var host: String { WalletLinkProtocol.displayName(offer.origin) }
    var body: some View {
        Group {
            if center.asking == offer.origin {
                // Build 89/287 (A3): the site's first address request, answered on this same screen.
                WalletLinkAddressQuestion(origin: offer.origin).padding(28)
            } else {
                switch center.step {
                case .review:
                List {
                    Section {
                        VStack(alignment: .leading, spacing: 6) {
                            Label(WalletLinkProtocol.displayName(offer.origin), systemImage: WalletLinkProtocol.appName(offer.origin) == nil ? "globe" : "desktopcomputer").font(Theme.headline)
                            // Build 85 (review 11 Dec): the site name comes from the link, so it is never shown as proven.
                            Label("Only link if you pressed Connect on this site yourself, just now. A link someone sent you can show any site's name.", systemImage: "hand.raised.fill").font(Theme.caption).foregroundStyle(.orange)
                            ForEach(offer.warnings, id: \.self) { Label(L10n.t($0), systemImage: "exclamationmark.triangle.fill").font(Theme.caption).foregroundStyle(.red) }
                        }
                    } header: { Text("Wants to link with this wallet") }.themedRow()
                    Section {
                        Text(offer.code).font(.system(size: 40, weight: .semibold, design: .monospaced)).foregroundStyle(Theme.mint).frame(maxWidth: .infinity)
                        Text("After you press Link, the site shows this same code. If it ever shows a different one, disconnect.").font(Theme.caption).foregroundStyle(Theme.secondary)
                    } header: { Text("Check the code") }.themedRow()
                    Section {
                        VStack(alignment: .leading, spacing: 4) {
                            Label("See this wallet's public address", systemImage: "checkmark")
                            Text(wallet.address).font(.caption.monospaced()).foregroundStyle(Theme.secondary).textSelection(.enabled)
                        }
                        Label("Ask you to approve trades, one at a time, in this app's own review", systemImage: "checkmark")
                        Label("Never gets your key, PIN or anything you don't approve", systemImage: "xmark")
                        Toggle("Allow trade approvals from this site", isOn: $allowTrades)
                        Toggle("Allow payment requests from this site", isOn: $allowPayments)
                        if allowTrades {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(L10n.f("Extra check above %@", limit.label)).font(Theme.subheadline)
                                    Text("One extra step after Face ID for larger trades").font(Theme.caption).foregroundStyle(Theme.secondary)
                                }
                                Spacer()
                                Button("Change") { changingLimit = true }.font(Theme.caption.weight(.semibold))
                            }
                        }
                    } header: { Text("Linking lets this site") } footer: {
                        Text(L10n.f("Keep this app open while you use the site. Locking the wallet pauses the link; it ends %@ (Connected sites).", LinkLockGrace.phrase(LinkLockGrace.seconds)))
                    }.themedRow()
                }
                    .scrollContentBackground(.hidden)
                    // Always in view: the button used to sit below the fold.
                    .safeAreaInset(edge: .bottom) {
                        VStack(spacing: 10) {
                            Button { SitePayments.set(allowPayments, for: offer.origin); center.accept(offer, allowTrades: allowTrades, address: wallet.address) } label: {
                                Text("Link and share address").frame(maxWidth: .infinity)
                            }.buttonStyle(MintButtonStyle())
                            Button("Cancel", role: .cancel) { center.offer = nil }.frame(maxWidth: .infinity)
                        }
                        .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 8).background(.ultraThinMaterial)
                    }
                case .sending, .connecting:
                    VStack(spacing: 18) {
                        ProgressView().controlSize(.large)
                        Text("Connecting…").font(.title3.bold())
                        Text(L10n.f("Waiting for %@ to ask for your address. This usually takes a second.", host))
                            .font(Theme.subheadline).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
                        Text(L10n.f("Code %@", offer.code)).font(.system(.body, design: .monospaced)).foregroundStyle(Theme.mint)
                    }
                    .padding(28).frame(maxHeight: .infinity, alignment: .top)
                case .connected(let shared):
                    VStack(spacing: 16) {
                        Image(systemName: "checkmark.circle.fill").font(.system(size: 44)).foregroundStyle(Theme.mint)
                        Text(L10n.f("Linked with %@", host)).font(.title3.bold())
                        Text(shared ? L10n.f("%@ can see your address. Every request still opens this app's own review.", host)
                                    : L10n.t("Go back to the site and it finishes by itself."))
                            .font(Theme.subheadline).multilineTextAlignment(.center)
                        if let back = offer.returnURL { BackToBrowserView(url: back) { center.offer = nil } }
                        else { Button { center.offer = nil } label: { Text("Done").frame(maxWidth: .infinity) }.buttonStyle(MintButtonStyle()) }
                    }
                    .padding(28).frame(maxHeight: .infinity, alignment: .top)
                case .failed(let message):
                    VStack(spacing: 16) {
                        Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 40)).foregroundStyle(.orange)
                        Text(L10n.t(message)).multilineTextAlignment(.center)
                        Button { center.offer = nil } label: { Text("OK").frame(maxWidth: .infinity) }.buttonStyle(MintButtonStyle())
                    }
                    .padding(28).frame(maxHeight: .infinity, alignment: .top)
                }
            }
        }
        .background(AmbientBackground())
        .navigationTitle("Wallet Link").navigationBarTitleDisplayMode(.inline)
        .interactiveDismissDisabled()
        .onAppear { limit = TradeLimits.limit(for: offer.origin) }
        .sheet(isPresented: $changingLimit, onDismiss: { limit = TradeLimits.limit(for: offer.origin) }) {
            TradeLimitSheet(origin: offer.origin).presentationDetents([.medium, .large])
        }
    }
}

/// Settings › Website sessions › Wallet Link: link with a scanned code or pasted link, and see or end links.
struct WalletLinkSettingsSection: View {
    @ObservedObject private var center = WalletLinkCenter.shared
    @AppStorage(LinkLockGrace.key) private var lockGrace = LinkLockGrace.defaultSeconds
    @State private var scanning = false
    @State private var pasted = ""
    @State private var pasteError: String?
    private var empty: Bool { pasted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    /// Build 89/287 (A2): a link that reads correctly opens the review at once; anything else keeps the text and says why.
    private func submit() {
        let text = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard WalletLinkProtocol.parse(text) != nil else { pasteError = "That isn't a Wallet Link. Copy the whole link from the site, then paste it here."; return }
        pasteError = nil
        center.open(text)
    }
    var body: some View {
        Section {
            Button { scanning = true } label: { Label("Scan a site's code", systemImage: "qrcode.viewfinder").font(Theme.subheadline.weight(.semibold)).foregroundStyle(Theme.mint) }
            // Build 89/287 (A2): the old row's Link button took taps anywhere on the row (a List row with a plain
            // button), so tapping the field to paste cleared it. The button is now its own control.
            HStack {
                TextField("Or paste the link", text: $pasted).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .submitLabel(.go).onSubmit(submit)
                    .onChange(of: pasted) { _, _ in pasteError = nil }
                Button(action: submit) {
                    Text("Link").font(Theme.subheadline.weight(.semibold))
                        .padding(.horizontal, 16).padding(.vertical, 8)
                        .background(Capsule().fill(empty ? Theme.secondary.opacity(0.25) : Theme.mint))
                        .foregroundStyle(empty ? Theme.secondary : Color.black)
                }
                .buttonStyle(.borderless).disabled(empty)
            }
            if let pasteError { Label(L10n.t(pasteError), systemImage: "exclamationmark.circle").font(Theme.caption).foregroundStyle(.red) }
            // Build 98/295 (owner 14 Dec): how long a link survives while the wallet is locked.
            Picker("Disconnect sites when locked", selection: $lockGrace) {
                ForEach(LinkLockGrace.choices, id: \.self) { Text(L10n.t(LinkLockGrace.label($0))).tag($0) }
            }
            // Build 98/295 (owner 14 Dec: "make the disconnect green … a nice refresh of that section"): one aligned
            // row per site with its status, and a green Disconnect.
            ForEach(center.sessions) { session in
                HStack(spacing: 12) {
                    Image(systemName: WalletLinkProtocol.appName(session.origin) == nil ? "globe" : "desktopcomputer").font(.system(size: 17, weight: .semibold)).foregroundStyle(Theme.mint)
                        .frame(width: 36, height: 36).background(Circle().fill(Theme.soft))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(WalletLinkProtocol.displayName(session.origin)).font(Theme.subheadline.weight(.semibold)).lineLimit(1)
                        HStack(spacing: 6) {
                            Circle().fill(Theme.mint).frame(width: 6, height: 6)
                            Text(L10n.f("Linked %@ · code %@", session.linkedAt.formatted(date: .omitted, time: .shortened), session.code))
                                .font(Theme.caption2).foregroundStyle(Theme.secondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 8)
                    Button { center.disconnect(session.id) } label: {
                        Text("Disconnect").font(Theme.caption.weight(.semibold)).foregroundStyle(Theme.mint)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .overlay(Capsule().stroke(Theme.mint, lineWidth: 1))
                    }.buttonStyle(.plain).accessibilityLabel(L10n.f("Disconnect %@", WalletLinkProtocol.displayName(session.origin)))
                }.padding(.vertical, 4)
                SitePaymentsToggle(origin: session.origin).font(Theme.caption)
            }
            if center.sessions.isEmpty {
                Label("No sites linked", systemImage: "link").font(Theme.caption).foregroundStyle(Theme.secondary)
            }
        } header: { Text("Wallet Link") } footer: {
            Text("Connect this wallet to a website such as the Parano1d World DEX: pick iPhone app in the site's Connect wallet, then scan its code here. Every trade opens this app's review; your key never leaves the phone.")
        }
        .themedRow()
        .sheet(isPresented: $scanning) {
            WalletLinkScanner(receive: { text in scanning = false; center.open(text) }, cancel: { scanning = false })
        }
        // The pasted text stays until its review opens, so an expired link can be checked or replaced.
        .onChange(of: center.offer?.id) { _, id in if id != nil { pasted = ""; pasteError = nil } }
    }
}

/// Wallet Link's hooks on the app root, kept in their own modifier so the root view stays quick to type-check.
struct WalletLinkRootModifier: ViewModifier {
    @ObservedObject private var walletLink = WalletLinkCenter.shared
    @EnvironmentObject private var wallet: WalletState
    @EnvironmentObject private var node: DeviceNode
    @EnvironmentObject private var live: LiveData
    @EnvironmentObject private var quotes: PriceFeed
    @EnvironmentObject private var nearby: NearbyTransport
    @EnvironmentObject private var websiteDisplay: WebsiteDisplay
    @Environment(\.scenePhase) private var scenePhase
    func body(content: Content) -> some View {
        content
            .task {
                WalletLinkCenter.shared.wallet = wallet
                if SiteRequestCenter.shared.node == nil { SiteRequestCenter.shared.node = node }
                // Build 89/287 (A1): the panel gets the same shared objects as every other screen.
                WorldGame.shared.dress = { [wallet, node, live, quotes, nearby, websiteDisplay] view in
                    AnyView(view.environmentObject(wallet).environmentObject(node).environmentObject(live).environmentObject(quotes)
                        .environmentObject(nearby).environmentObject(websiteDisplay).tint(Theme.mint).font(Theme.body))
                }
                WalletLinkPresenter.shared.content = { [wallet, node, live, quotes, nearby, websiteDisplay] in
                    AnyView(WalletLinkPanel().environmentObject(wallet).environmentObject(node).environmentObject(live)
                        .environmentObject(quotes).environmentObject(nearby).environmentObject(websiteDisplay)
                        .tint(Theme.mint).font(Theme.body))
                }
                // A link tapped while the app was still starting waits until the wallet is known.
                if !wallet.locked { WalletLinkCenter.shared.openWaiting() }
                WalletLinkPresenter.shared.sync()
            }
            .onChange(of: wallet.locked) { _, locked in
                if locked { WalletLinkCenter.shared.pauseAll() }
                else {
                    WalletLinkCenter.shared.resumeAll()
                    WalletLinkCenter.shared.wake()
                    WalletLinkCenter.shared.openWaiting()
                }
                WalletLinkPresenter.shared.sync()
            }
            .onChange(of: wallet.address) { _, _ in WalletLinkCenter.shared.checkAccount() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { WalletLinkCenter.shared.wake(); WalletLinkPresenter.shared.sync() }
                if phase == .background { WalletLinkCenter.shared.leftApp() }
            }
            .onReceive(walletLink.objectWillChange) { _ in Task { @MainActor in WalletLinkPresenter.shared.sync() } }
            .overlay(alignment: .top) { WalletLinkWaitingBanner() }
    }
}


/// Remembered Wallet Link sessions (owner 8 Dec: one-tap connect). One Keychain item, this device only, readable only
/// while the phone is unlocked, never synced or backed up. Delete data erases it with every other Keychain item.
enum WalletLinkStore {
    struct Saved: Codable {
        let sid: String, origin: String, code: String, linkedAt: Date, lastActivity: Date, returnURL: String?
        let s2w: Data, w2s: Data, sent: UInt64, seen: UInt64, cursor: Int
        /// Build 89/287 (A5): the address approved for the link; older saved links have none.
        var address: String? = nil
    }
    static let skipAhead: UInt64 = 1_000_000
    private static let service = "com.parano1d.walletlink.v1", account = "links"
    private static var query: [String: Any] { [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account] }
    static func load() -> [Saved] {
        var q = query; q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data,
              let saved = try? JSONDecoder().decode([Saved].self, from: data) else { return [] }
        return saved
    }
    static func save(_ saved: [Saved]) {
        guard !saved.isEmpty else { clear(); return }
        guard let data = try? JSONEncoder().encode(saved) else { return }
        if SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecItemNotFound {
            var add = query; add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            _ = SecItemAdd(add as CFDictionary, nil)
        }
    }
    static func clear() { SecItemDelete(query as CFDictionary) }
}

/// Build 98/295 (owner 14 Dec: "if it is going to forget it needs to disconnect on both ends"): how long a website
/// link lasts while the wallet is locked. Requests are never answered while locked; every one still needs Face ID or the
/// app code and its own review. When a link ends, the site is told ("bye"); when it pauses, the site is told how long.
enum LinkLockGrace {
    static let key = "walletLink.lockGrace.v1"
    static let lockedAtKey = "walletLink.lockedAt.v1"
    static let defaultSeconds = 900
    /// 0 = right away, -1 = never (a link still ends after 24 hours unused).
    static let choices = [0, 120, 900, 3600, -1]
    static var seconds: Int {
        let value = UserDefaults.standard.object(forKey: key) as? Int ?? defaultSeconds
        return choices.contains(value) ? value : defaultSeconds
    }
    static func label(_ value: Int) -> String {
        switch value {
        case 0: return "Right away"
        case 120: return "After 2 minutes"
        case 900: return "After 15 minutes"
        case 3600: return "After 1 hour"
        default: return "Never (ends after 24 hours unused)"
        }
    }
    static func phrase(_ value: Int) -> String {
        switch value {
        case 0: return L10n.t("as soon as it locks")
        case 120: return L10n.t("after 2 minutes locked")
        case 900: return L10n.t("after 15 minutes locked")
        case 3600: return L10n.t("after 1 hour locked")
        default: return L10n.t("only after 24 hours unused")
        }
    }
    static func markLocked(now: Date = Date()) {
        if UserDefaults.standard.object(forKey: lockedAtKey) == nil { UserDefaults.standard.set(now.timeIntervalSince1970, forKey: lockedAtKey) }
    }
    static func clearLocked() { UserDefaults.standard.removeObject(forKey: lockedAtKey) }
    static func expired(seconds: Int = seconds, lockedAt: Double? = UserDefaults.standard.object(forKey: lockedAtKey) as? Double, now: Date = Date()) -> Bool {
        guard seconds > 0, let lockedAt else { return false }
        return now.timeIntervalSince1970 - lockedAt > Double(seconds)
    }
}
