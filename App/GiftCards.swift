import SwiftUI
import CommonCrypto
import CryptoKit
import Network
import UIKit
import LocalAuthentication
import UniformTypeIdentifiers

/// Gift cards and paper wallets (everything except shop credit, which stays on the website).
/// Same designs and formats as parano1dworld.com:
///   • NOID gift cards: each card's key comes from the giver's master key (WalletVault.giftKey, card number n),
///     so the giver can take an unclaimed card back, also after a restore. Two ways to send it:
///       – Two-step: the key sealed into a version-2 link with a separate 12-character claim code (GiftCardCodec).
///       – One-step: the key in the link itself (`#Claim?k=`); quicker, but whoever has the link can claim it.
///     The giver funds the card's address with the normal Send review.
///   • Paper wallets: a key made on this phone, optionally locked with a password
///     (p1wenc1.<salt>.<iv>.<ciphertext+tag>: PBKDF2-SHA256 600,000 rounds, AES-256-GCM), printed, never saved.
/// Keys live only in memory while their screen is open and are cleared on leave, lock or "Done".

// MARK: - Making version-2 gift card links

enum GiftCardMaker {
    static let site = "https://parano1dworld.com"
    /// 32 random bytes: a new wallet key that belongs to the card only.
    static func newKey() throws -> Data {
        var key = Data(count: 32)
        let status = key.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        guard status == errSecSuccess else { throw AppFailure("Secure random generation failed.") }
        return key
    }
    static func randomBytes(_ count: Int) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else { throw AppFailure("Secure random generation failed.") }
        return bytes
    }
    /// 12 characters from the unambiguous alphabet, drawn without bias, shown as XXXX-XXXX-XXXX.
    static func newCode() throws -> String {
        let letters = Array(GiftCardCodec.alphabet), limit = UInt8(256 - 256 % letters.count)
        var code = ""
        while code.count < 12 {
            for byte in try randomBytes(16) where byte < limit && code.count < 12 { code.append(letters[Int(byte) % letters.count]) }
        }
        return code
    }
    static func grouped(_ code: String) -> String { stride(from: 0, to: code.count, by: 4).map { String(code.dropFirst($0).prefix(4)) }.joined(separator: "-") }

    static func pbkdf2(_ secret: String, salt: [UInt8]) throws -> SymmetricKey {
        var derived = [UInt8](repeating: 0, count: 32)
        defer { derived.withUnsafeMutableBytes { $0.initializeMemory(as: UInt8.self, repeating: 0) } }
        let password = Array(secret.utf8CString.dropLast())
        let status = CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), password, password.count, salt, salt.count,
                                          CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), GiftCardCodec.rounds, &derived, derived.count)
        guard status == kCCSuccess else { throw AppFailure("Couldn’t derive the key.") }
        return SymmetricKey(data: Data(derived))
    }
    /// salt(16) ‖ nonce(12) ‖ ciphertext(32) ‖ tag(16): the card key sealed with the claim code.
    static func seal(key: Data, code text: String, salt: [UInt8]? = nil, nonce: [UInt8]? = nil) throws -> Data {
        guard key.count == 32, let code = GiftCardCodec.normalizeCode(text) else { throw AppFailure("Couldn’t seal the card.") }
        let salt = try salt ?? randomBytes(16), nonce = try nonce ?? randomBytes(12)
        let box = try AES.GCM.seal(key, using: pbkdf2(code, salt: salt), nonce: AES.GCM.Nonce(data: Data(nonce)), authenticating: GiftCardCodec.additionalData)
        return Data(salt) + Data(nonce) + box.ciphertext + box.tag
    }
    static func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    static func claimLink(_ blob: Data) -> String { "\(site)/#Claim?v=2&c=\(base64url(blob))" }
    /// One-step card: the key itself is in the link (read by the website, Android and this app as `k=`).
    static func oneStepLink(_ key: Data) -> String { "\(site)/#Claim?k=\(key.map { String(format: "%02x", $0) }.joined())" }
    /// Tap-to-open links (plans/gift-card-links-spec): `/gift/<design>` opens this app through the website's app-link
    /// file, or the claim page without the app. Everything secret stays after `#`, which no server ever receives.
    static func cardLink(_ blob: Data, design: String) -> String { "\(site)/gift/\(GiftCardDesign.from(design).rawValue)#v=2&c=\(base64url(blob))" }
    static func cardLink(key: Data, design: String) -> String { "\(site)/gift/\(GiftCardDesign.from(design).rawValue)#k=\(key.map { String(format: "%02x", $0) }.joined())" }
    /// Display-only fields after `c=` (website kit 0946): theme, to, from, message. The amount always comes from the node.
    static func displayParams(design: String, to: String, from: String, message: String) -> String {
        var parts = ["d=" + GiftCardDesign.from(design).rawValue]
        if !to.isEmpty { parts.append("t=" + GiftCardMessage.encode(String(to.prefix(30)))) }
        if !from.isEmpty { parts.append("f=" + GiftCardMessage.encode(String(from.prefix(30)))) }
        if !message.isEmpty { parts.append("m=" + GiftCardMessage.encode(String(message.prefix(80)))) }
        return "&" + parts.joined(separator: "&")
    }
    /// Shows the balance only; safe to share.
    static func balanceLink(_ address: String) -> String { "\(site)/#Claim?a=\(address)" }
}

// MARK: - Password-protected paper wallets

enum PaperWalletCodec {
    static let prefix = "p1wenc1"
    static func isEncrypted(_ text: String) -> Bool {
        let t = text.filter { !$0.isWhitespace }
        return t.range(of: "^p1wenc1\\.[A-Za-z0-9_-]{22}\\.[A-Za-z0-9_-]{16}\\.[A-Za-z0-9_-]{64}$", options: .regularExpression) != nil
    }
    private static func decode(_ text: String) -> Data? {
        var s = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        return Data(base64Encoded: s)
    }
    static func encrypt(key: Data, password: String) throws -> String {
        guard key.count == 32 else { throw AppFailure("Bad key.") }
        guard password.count >= 10 else { throw AppFailure("Use a password of at least 10 characters.") }
        let salt = try GiftCardMaker.randomBytes(16), iv = try GiftCardMaker.randomBytes(12)
        let box = try AES.GCM.seal(key, using: GiftCardMaker.pbkdf2(password.precomposedStringWithCompatibilityMapping, salt: salt), nonce: AES.GCM.Nonce(data: Data(iv)))
        return [prefix, GiftCardMaker.base64url(Data(salt)), GiftCardMaker.base64url(Data(iv)), GiftCardMaker.base64url(box.ciphertext + box.tag)].joined(separator: ".")
    }
    /// The 32-byte key, or "Wrong password". Any changed character fails the GCM check instead of giving another key.
    static func decrypt(_ text: String, password: String) throws -> Data {
        let t = text.filter { !$0.isWhitespace }
        guard isEncrypted(t) else { throw AppFailure("That isn’t a protected paper-wallet key.") }
        let parts = t.split(separator: ".").map(String.init)
        guard let salt = decode(parts[1]), let iv = decode(parts[2]), let sealed = decode(parts[3]), salt.count == 16, iv.count == 12, sealed.count == 48 else {
            throw AppFailure("That isn’t a protected paper-wallet key.")
        }
        do {
            let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: iv), ciphertext: sealed.prefix(32), tag: sealed.suffix(16))
            let key = try AES.GCM.open(box, using: GiftCardMaker.pbkdf2(password.precomposedStringWithCompatibilityMapping, salt: [UInt8](salt)))
            guard key.count == 32 else { throw AppFailure("Wrong password, or the key text has a typo.") }
            return key
        } catch { throw AppFailure("Wrong password, or the key text has a typo.") }
    }
    /// 64 hex characters, in groups of 4 so it can be typed from paper.
    static func grouped(_ key: Data) -> String {
        let hex = key.map { String(format: "%02x", $0) }.joined()
        return stride(from: 0, to: hex.count, by: 4).map { String(hex.dropFirst($0).prefix(4)) }.joined(separator: " ")
    }
    /// A raw 64-hex key typed or scanned from paper (spaces and dashes ignored).
    static func rawKey(_ text: String) -> Data? {
        let hex = text.lowercased().filter { !$0.isWhitespace && $0 != "-" }
        guard hex.count == 64, let key = Data(hex: hex), key.count == 32 else { return nil }
        return key
    }
}

// MARK: - Cards made on this phone (public facts only, never a key or code)

struct MadeGiftCard: Codable, Identifiable, Equatable {
    var address: String; var micro: String; var design: String; var to: String; var message: String; var created: Date
    /// Added with the website's kit 0946 themes; older saved cards decode without them.
    var from: String? = nil
    var usdCents: Int? = nil
    /// Card number under the wallet `root` (key = WalletVault.giftKey); nil for older cards with a random key.
    var index: UInt32? = nil
    var root: String? = nil
    /// true = One-step (no claim code). nil/false = Two-step.
    var oneStep: Bool? = nil
    /// Build 59/255: the language the card and its message are written in (en, es, zh-Hans, zh-Hant). nil = English.
    var lang: String? = nil
    var id: String { address }
}
/// Peer review 8 Dec (AF-04): names, messages and amounts are kept in the protected file (unlocked phone only,
/// never backed up) rather than app settings. A restored phone gets its cards back with "Find my cards".
enum GiftCardStore {
    static let key = "giftcards.made.v1", limit = 50
    static func all() -> [MadeGiftCard] {
        guard let data = ProtectedStore.shared.data(forKey: key), let list = try? JSONDecoder().decode([MadeGiftCard].self, from: data) else { return [] }
        return list.filter { AddressValidator.valid($0.address) }
    }
    static func add(_ card: MadeGiftCard) {
        let list = [card] + all().filter { $0.address != card.address }
        ProtectedStore.shared.set(try? JSONEncoder().encode(Array(list.prefix(limit))), forKey: key)
    }
    /// Keeps a card's place in the list and updates its amount (after NOID was added to it).
    static func setAmount(_ address: String, micro: String) {
        let list = all().map { var c = $0; if c.address == address { c.micro = micro }; return c }
        ProtectedStore.shared.set(try? JSONEncoder().encode(list), forKey: key)
    }
    static func remove(_ address: String) { ProtectedStore.shared.set(try? JSONEncoder().encode(all().filter { $0.address != address }), forKey: key) }
    static func clear() { ProtectedStore.shared.removeObject(forKey: key); UserDefaults.standard.removeObject(forKey: key) }
}

// MARK: - Card numbers (take-back keys) and the App Store link

/// Card numbers under one wallet. A number is used for one card only, ever:
///   • on this phone the next number is remembered per wallet;
///   • on a phone that hasn't made cards for this wallet (new phone, restore) the explorer is scanned first and
///     new cards start `jump` numbers after the last used one, so a card that was sent but never funded is not
///     given out again; every chosen number is also checked unused on the explorer before it is shown.
/// "Find my cards" scans until `gap` unused numbers in a row (gap > jump, so restored cards are always found).
enum GiftCardNumbers {
    static let jump: Int64 = 20, gap: Int64 = 25
    static func storeKey(_ root: String) -> String { "giftcards.next." + root }
    static func next(root: String) -> UInt32? {
        UserDefaults.standard.object(forKey: storeKey(root)) == nil ? nil : UInt32(clamping: UserDefaults.standard.integer(forKey: storeKey(root)))
    }
    static func setNext(_ n: UInt32, root: String) {
        if (next(root: root) ?? 0) <= n { UserDefaults.standard.set(Int(n), forKey: storeKey(root)) }
    }
    static func clearAll() { for k in UserDefaults.standard.dictionaryRepresentation().keys where k.hasPrefix("giftcards.next.") { UserDefaults.standard.removeObject(forKey: k) } }
    /// After a scan whose last used number is `lastUsed` (-1 = none): where new cards start.
    static func start(afterLastUsed lastUsed: Int64) -> UInt32 { UInt32(lastUsed + 1 + jump) }
    /// A scan is finished once `gap` numbers in a row after the last used one were unused.
    static func scanDone(lastChecked: Int64, lastUsed: Int64) -> Bool { lastChecked - lastUsed >= gap }

    struct Seen { var used: Bool; var balance: UInt64 }
    /// What the explorer knows about a card address: ever used, and its balance.
    static func seen(_ address: String) async throws -> Seen {
        // Always a fresh answer: a card number must never be reused because of a saved reply.
        let r = try await ExplorerClient.shared.address(address, maxAge: 0)
        let balance = UInt64(r["balance_micronoid"] as? String ?? "") ?? 0
        let activity = (r["activity"] as? [String: Any])?["total"] as? Int ?? 0
        let archive = (r["archive"] as? [String: Any])?["tx_count"] as? Int ?? 0
        return Seen(used: balance > 0 || activity > 0 || archive > 0, balance: balance)
    }
    struct Found { var index: UInt32; var address: String; var balance: UInt64 }
    /// Scans card numbers 0… of the wallet `root` until `gap` unused in a row. Keys stay inside this function.
    static func scan(root: String, context: LAContext) async throws -> (found: [Found], lastUsed: Int64) {
        var found: [Found] = [], lastUsed: Int64 = -1, start: UInt32 = 0
        while true {
            let indexes = Array(start..<(start + 25))
            var keys = try await WalletVault.shared.giftCardKeys(indexes, root: root, context: context)
            defer { for i in keys.indices { keys[i].resetBytes(in: 0..<keys[i].count) } }
            var addresses: [String] = []
            for k in keys { addresses.append(try await NativeCore.shared.address(master: k, index: 0)) }
            let checking = addresses
            let results = try await withThrowingTaskGroup(of: (Int, Seen).self) { group in
                for (i, a) in checking.enumerated() { group.addTask { (i, try await seen(a)) } }
                var all = [Seen](repeating: Seen(used: false, balance: 0), count: checking.count)
                for try await (i, s) in group { all[i] = s }
                return all
            }
            for (i, r) in results.enumerated() where r.used {
                lastUsed = Int64(indexes[i]); found.append(Found(index: indexes[i], address: addresses[i], balance: r.balance))
            }
            let lastChecked = Int64(indexes.last!)
            if scanDone(lastChecked: lastChecked, lastUsed: lastUsed) || start >= 1_000 { return (found, lastUsed) }
            start += 25
        }
    }
}

/// The App Store edition's page, once it is live. Asked of Apple's public lookup (only the bundle ID is sent)
/// and remembered; until then nothing is shown, and the card's own link is enough to claim on the website.
enum AppLinks {
    static let bundleID = "com.koajent.parano1d.wallet", key = "applinks.appStore"
    static var appStore: String? { UserDefaults.standard.string(forKey: key) }
    /// The clean App Store URL from a lookup answer, or nil (only apps.apple.com pages for this bundle ID).
    static func storeURL(fromLookup data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let first = (json["results"] as? [[String: Any]])?.first, first["bundleId"] as? String == bundleID,
              let text = first["trackViewUrl"] as? String, var parts = URLComponents(string: text),
              parts.scheme == "https", parts.host == "apps.apple.com", let id = first["trackId"] as? Int, id > 0 else { return nil }
        parts.query = nil; parts.fragment = nil
        return parts.url?.absoluteString
    }
    static func refresh() async {
        guard appStore == nil, let url = URL(string: "https://itunes.apple.com/lookup?bundleId=\(bundleID)") else { return }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.httpShouldHandleCookies = false
        guard let (data, response) = try? await URLSession(configuration: .ephemeral, delegate: RejectRedirects(), delegateQueue: nil).data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200, let store = storeURL(fromLookup: data) else { return }
        UserDefaults.standard.set(store, forKey: key)
    }
}

// MARK: - Card themes (the website's 18 themes from kit 0946, js/features/gift-themes.js)
// The backgrounds are the website's own drawings, rendered at 1200 × 759 into Assets (GiftTheme-<key>).
// Keys match the website and the link field `d`, so a card made anywhere shows the same picture everywhere.

enum GiftCardDesign: String, CaseIterable, Identifiable {
    case christmas, holidays, newyear, birthday, thanks, congrats, love, present, halloween, graduation
    case shield, gold, neon, midnight, paper, noidblack, noidglow
    case arcade
    var id: String { rawValue }
    static let initial: GiftCardDesign = .christmas
    static func from(_ key: String?) -> GiftCardDesign { key.flatMap(GiftCardDesign.init(rawValue:)) ?? .shield }

    enum Group: String, CaseIterable, Identifiable { case occasions = "Occasions", plain = "Plain", game = "Game"; var id: String { rawValue } }
    var group: Group {
        switch self {
        case .shield, .gold, .neon, .midnight, .paper, .noidblack, .noidglow: .plain
        case .arcade: .game
        default: .occasions
        }
    }
    static func inGroup(_ g: Group) -> [GiftCardDesign] { allCases.filter { $0.group == g } }
    var title: String {
        switch self {
        case .christmas: "Christmas tree & snowman"; case .holidays: "Snowy holidays"; case .newyear: "New Year fireworks"
        case .birthday: "Birthday cake & balloons"; case .thanks: "Thank-you bouquet"; case .congrats: "Congrats confetti"
        case .love: "Love letter"; case .present: "Gift box"; case .halloween: "Halloween night"; case .graduation: "Graduation"
        case .shield: "Classic Shield"; case .gold: "Gold"; case .neon: "Cyber"; case .midnight: "Midnight"
        case .paper: "Printer-friendly"; case .noidblack: "NOID Black"; case .noidglow: "NOID Glow"; case .arcade: "Parano1d World game"
        }
    }
    /// The line printed across the card (the website's "ribbon").
    var heading: String? {
        switch self {
        case .christmas: "Merry Christmas"; case .holidays: "Happy Holidays"; case .newyear: "Happy New Year"
        case .birthday: "Happy Birthday"; case .thanks: "Thank You"; case .congrats: "Congratulations"; case .love: "With Love"
        case .present: "A Gift For You"; case .halloween: "Happy Halloween"; case .graduation: "Congrats, Grad"; case .arcade: "Parano1d World"
        default: nil
        }
    }
    var suggestedMessage: String {
        switch self {
        case .christmas: "Wishing you a wonderful year ahead."; case .holidays: "Warm wishes this season."; case .newyear: "Here’s to a great year."
        case .birthday: "Hope it’s your best one yet."; case .thanks: "I really appreciate you."; case .congrats: "You earned it."
        case .love: "Thinking of you."; case .present: "A little something for you!"; case .halloween: "Treat yourself."
        case .graduation: "So proud of you, grad!"; case .arcade: "Coins for your next upgrade!"
        default: ""
        }
    }
    var darkText: Bool { self == .gold || self == .paper || self == .thanks }
    var ink: Color {
        switch self {
        case .gold: Color(red: 0.114, green: 0.078, blue: 0.024)
        case .paper: Color(red: 0.043, green: 0.078, blue: 0.063)
        case .thanks: Color(red: 0.227, green: 0.114, blue: 0.027)
        default: .white
        }
    }
    var headingColor: Color {
        switch self {
        case .arcade: Color(red: 0.243, green: 0.878, blue: 0.498)
        case .neon: Color(red: 0.404, green: 0.910, blue: 0.976)
        case .thanks: Color(red: 0.541, green: 0.239, blue: 0.063)
        default: ink
        }
    }
    var asset: String { "GiftTheme-" + rawValue }
    var background: some View { Image(asset).resizable().scaledToFill().accessibilityHidden(true) }
}

struct GiftCardFace: View {
    let design: GiftCardDesign
    /// nil shows "A NOID gift for you" (the claim screen: the amount always comes from the node).
    let amount: String?
    var to = ""
    var from = ""
    var message = ""
    var address = ""
    var label = "GIFT CARD"
    /// Build 59/255: the card's own language (nil = the app's language).
    var lang: String? = nil
    var body: some View {
        GeometryReader { proxy in
            let s = proxy.size.width / 400
            VStack(alignment: .leading, spacing: 3 * s) {
                HStack(spacing: 10 * s) {
                    Image("NOIDCoin").resizable().scaledToFit().frame(width: 38 * s, height: 38 * s).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("PARANO1D").font(.system(size: 15 * s, weight: .black)).tracking(2.1 * s)
                        Text(L10n.t(label, lang: lang)).font(.system(size: 9.5 * s, weight: .bold)).tracking(3 * s).opacity(0.8)
                    }
                }
                if let heading = design.heading {
                    Text(design == .arcade ? L10n.t(heading, lang: lang).uppercased() : L10n.t(heading, lang: lang)).font(.system(size: 20 * s, weight: .black)).tracking((design == .arcade ? 1.6 : 0.4) * s)
                        .foregroundStyle(design.headingColor).shadow(color: design.darkText ? .clear : .black.opacity(0.4), radius: 2, y: 1)
                        .lineLimit(1).minimumScaleFactor(0.6).padding(.top, 6 * s)
                }
                Spacer(minLength: 4 * s)
                Group {
                    if let amount {
                        // Never wider than the text column, so a long amount shrinks instead of running into the art.
                        HStack(alignment: .firstTextBaseline, spacing: 6 * s) {
                            Text(amount).font(.system(size: 40 * s, weight: .black)).minimumScaleFactor(0.3).lineLimit(1)
                            Text("NOID").font(.system(size: 16 * s, weight: .bold)).tracking(1.6 * s).opacity(0.85).fixedSize()
                        }.frame(maxWidth: proxy.size.width * 0.6, alignment: .leading)
                    } else {
                        Text(L10n.t("A NOID gift for you", lang: lang)).font(.system(size: 24 * s, weight: .black)).lineLimit(1).minimumScaleFactor(0.6)
                    }
                }
                VStack(alignment: .leading, spacing: 1) {
                    if !to.isEmpty { Text(L10n.f("For %@", lang: lang, to)).font(.system(size: 14 * s, weight: .bold)).lineLimit(1) }
                    if !message.isEmpty { Text(message).font(.system(size: 13 * s)).opacity(0.9).lineLimit(2) }
                    if !from.isEmpty { Text(L10n.f("From %@", lang: lang, from)).font(.system(size: 13 * s, weight: .semibold)).lineLimit(1) }
                }.frame(maxWidth: proxy.size.width * 0.6, alignment: .leading)
                HStack {
                    if address.count > 14 { Text("\(address.prefix(8))…\(address.suffix(6))").font(.system(size: 10.5 * s, design: .monospaced)) }
                    Spacer()
                    Text("parano1dworld.com").font(.system(size: 10.5 * s))
                }.opacity(0.75).padding(.top, 3 * s)
            }
            .foregroundStyle(design.ink)
            .padding(.horizontal, 20 * s).padding(.vertical, 18 * s)
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
        }
        .aspectRatio(1.586, contentMode: .fit)
        .frame(maxWidth: 400)
        .background(design.background)
        .overlay(LinearGradient(stops: [.init(color: .clear, location: 0.35), .init(color: .white.opacity(0.15), location: 0.48), .init(color: .clear, location: 0.6)], startPoint: .topLeading, endPoint: .bottomTrailing).allowsHitTesting(false))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(design == .paper ? Color.black.opacity(0.2) : Color.white.opacity(0.12), lineWidth: design == .paper ? 1.5 : 1))
        .shadow(color: .black.opacity(0.35), radius: 18, y: 10)
        .accessibilityElement(children: .combine)
    }
}

/// The website's picker: a named drop-down grouped Occasions / Plain / Game, and a grid of small samples to tap.
/// (The large live sample sits above it, in the form.)
struct GiftThemePicker: View {
    @Binding var design: GiftCardDesign
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("DESIGN").font(Theme.caption).tracking(1.4).foregroundStyle(Theme.secondary)
                Spacer()
                Picker("Card design", selection: $design) {
                    ForEach(GiftCardDesign.Group.allCases) { g in
                        Section(g.rawValue) { ForEach(GiftCardDesign.inGroup(g)) { Text($0.title).tag($0) } }
                    }
                }.pickerStyle(.menu).tint(Theme.mint).accessibilityIdentifier("giftcards.design")
            }
            Text("OR TAP A SAMPLE").font(Theme.caption2).tracking(1.2).foregroundStyle(Theme.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 8)], spacing: 8) {
                ForEach(GiftCardDesign.Group.allCases.flatMap(GiftCardDesign.inGroup)) { option in
                    Button { design = option } label: {
                        ZStack(alignment: .bottomLeading) {
                            option.background.frame(height: 60).frame(maxWidth: .infinity).clipped()
                            Text(option.title).font(.system(size: 10, weight: .bold)).foregroundStyle(option.ink).lineLimit(2).minimumScaleFactor(0.8)
                                .shadow(color: option.darkText ? .clear : .black.opacity(0.6), radius: 2).padding(6)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(design == option ? Theme.mint : (option == .paper ? Color.black.opacity(0.2) : .clear), lineWidth: 2))
                    }.buttonStyle(.plain).accessibilityLabel(option.title).accessibilityAddTraits(design == option ? .isSelected : [])
                }
            }
        }
    }
}

/// Dollar amounts converted at today's price, rounded up like the website (whole NOID from 10, else 0.01).
enum GiftAmounts {
    static let usd = [5, 10, 15, 25, 50, 75, 100, 150, 200, 250]
    static func micro(forUSD dollars: Decimal, usdPerNoid: Decimal) -> UInt64? {
        guard dollars > 0, usdPerNoid > 0 else { return nil }
        let n = NSDecimalNumber(decimal: dollars / usdPerNoid).doubleValue
        guard n.isFinite, n > 0, n < 1e12 else { return nil }
        let step: UInt64 = n >= 10 ? 1_000_000 : 10_000
        let raw = UInt64((n * 1e6).rounded(.up))
        return (raw + step - 1) / step * step
    }
}

/// Build 59/255 (owner: "a toggle on the design selection for change language"): a card is written in one
/// language, chosen when it's made, independent of the phone's language. Its face, its message and its claim
/// code text all use it.
enum GiftCardLanguage {
    static let all: [(code: String, name: String)] = [("en","English"),("es","Español"),("zh-Hans","简体中文"),("zh-Hant","繁體中文")]
    /// The app's own language when it's one of these, otherwise English.
    static var initial: String {
        let app = Bundle.main.preferredLocalizations.first ?? "en"
        return all.first { $0.code == app }?.code ?? (app.hasPrefix("zh") ? "zh-Hans" : app.hasPrefix("es") ? "es" : "en")
    }
}

/// The text a giver sends from their own Mail or Messages app. Built on this phone; nothing passes through Parano1d World.
enum GiftCardMessage {
    static func amountText(_ c: MadeGiftCard) -> String {
        let noid = "\(Amounts.format(c.micro) ?? "0") NOID"
        guard let cents = c.usdCents, cents > 0 else { return noid }
        let dollars = cents % 100 == 0 ? String(cents / 100) : String(format: "%.2f", Double(cents) / 100)
        return noid + " " + L10n.f("(about $%@ when sent)", lang: c.lang, dollars)
    }
    private static func sender(_ c: MadeGiftCard) -> String { (c.from ?? "").isEmpty ? L10n.t("Someone", lang: c.lang) : c.from! }
    static func subject(_ c: MadeGiftCard) -> String { L10n.f("%@ sent you a Parano1d gift card", lang: c.lang, sender(c)) }
    static func lockLine(_ c: MadeGiftCard) -> String {
        if c.oneStep == true { return L10n.t("No code needed: whoever opens this link first can claim it, so claim it soon and don't forward it.", lang: c.lang) }
        let who = (c.from ?? "").isEmpty ? L10n.t("The sender", lang: c.lang) : c.from!
        return L10n.f("It's locked with a claim code. %@ will send you the code separately (it looks like ABCD-EFGH-JKMN).", lang: c.lang, who)
    }
    /// "Get the app" line, only once the App Store edition is live (AppLinks); otherwise the link's own page is enough.
    static func appLine(_ lang: String? = nil) -> String? { AppLinks.appStore.map { L10n.f("Get the Parano1d World Wallet app: %@", lang: lang, $0) } }
    /// Short and clear: who it's from, the amount, the note, one link, and how it opens.
    /// The card picture with its QR code is shared alongside it where the app allows.
    static func text(_ c: MadeGiftCard, link: String) -> String {
        let first = c.to.isEmpty ? L10n.f("%@ sent you a Parano1d gift card: %@.", lang: c.lang, sender(c), amountText(c))
                                 : L10n.f("Hi %@! %@ sent you a Parano1d gift card: %@.", lang: c.lang, c.to, sender(c), amountText(c))
        var lines = ["🎁 " + first]
        if !c.message.isEmpty { lines.append("“\(c.message)”") }
        lines.append(L10n.f("Open it in the Parano1d app or here: %@", lang: c.lang, link))
        lines.append(L10n.t(c.oneStep == true ? "No code needed. Claim it soon and don't forward it." : "Your claim code comes in a separate message.", lang: c.lang))
        if let app = appLine(c.lang) { lines.append(app) }
        return lines.joined(separator: "\n")
    }
    static func email(_ c: MadeGiftCard, link: String) -> String {
        let from = c.from ?? ""
        var lines = [c.to.isEmpty ? L10n.t("Hi,", lang: c.lang) : L10n.f("Hi %@,", lang: c.lang, c.to), ""]
        if !c.message.isEmpty { lines += [c.message, ""] }
        if !from.isEmpty { lines += ["- \(from)", ""] }
        lines += [L10n.f("You've been given a Parano1d gift card: %@.", lang: c.lang, amountText(c)), "",
                  L10n.t("To claim it, open this link and choose your Parano1d wallet:", lang: c.lang), link, "", lockLine(c), "",
                  L10n.t("No wallet yet? The page shows how to make one free.", lang: c.lang)]
        if let app = appLine(c.lang) { lines.append(app) }
        lines.append(L10n.t("Parano1d World never asks for your recovery phrase or keys.", lang: c.lang))
        return lines.joined(separator: "\n")
    }
    static func codeText(_ c: MadeGiftCard, code: String) -> String {
        let from = c.from ?? ""
        return from.isEmpty ? L10n.f("The claim code for your Parano1d gift card: %@", lang: c.lang, GiftCardMaker.grouped(code))
                            : L10n.f("The claim code for your Parano1d gift card from %@: %@", lang: c.lang, from, GiftCardMaker.grouped(code))
    }
    /// Percent-encodes everything except ASCII letters, digits and - _ . so every link passes the website's
    /// strict link check ([A-Za-z0-9_=&%.-]). Apostrophes, "!" and accented letters are encoded too.
    static let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.")
    static func encode(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: allowed) ?? "" }
    static func mailURL(to email: String, subject: String, body: String) -> URL? {
        let address = email.trimmingCharacters(in: .whitespaces)
        let valid = address.range(of: "^[^\\s@<>\"',;]{1,64}@[^\\s@<>\"',;]{1,190}\\.[A-Za-z]{2,24}$", options: .regularExpression) != nil
        return URL(string: "mailto:\(valid ? encode(address) : "")?subject=\(encode(subject))&body=\(encode(body))")
    }
    static func phone(_ text: String) -> String {
        let t = text.filter { $0.isNumber || $0 == "+" }
        return t.range(of: "^\\+?[0-9]{7,15}$", options: .regularExpression) != nil ? t : ""
    }
    static func smsURL(to phone: String, body: String) -> URL? { URL(string: "sms:\(self.phone(phone))?&body=\(encode(body))") }
}

// MARK: - A card's balance, in the app

/// One of your cards: its picture and what is still on it, checked without leaving the app.
struct GiftCardDetailView: View {
    @State var card: MadeGiftCard
    @EnvironmentObject private var node: DeviceNode
    @State private var adding = false
    @State private var addCheck = false
    @State private var addNote: String?
    @State private var added = false
    @State private var balance: UInt64?
    @State private var used = true
    @State private var fundingSent = false
    @EnvironmentObject private var wallet: WalletState
    @State private var checking = false
    @State private var problem: String?
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // Build 89/287: the picture is drawn from the balance just seen, and only while the card holds NOID.
                Group {
                    if let balance, balance > 0 {
                        GiftCardFace(design: GiftCardDesign.from(card.design), amount: Amounts.format(String(balance)), to: card.to, from: card.from ?? "", message: card.message, lang: card.lang)
                    } else {
                        GiftCardLoadingFace(empty: balance == 0 && !checking)
                    }
                }
                .frame(maxWidth: .infinity).aspectRatio(1200.0 / 759.0, contentMode: .fit)
                HStack {
                    Text("Still on the card").font(Theme.subheadline.weight(.semibold))
                    Spacer()
                    if checking { ProgressView() }
                    else if let balance { Text((Amounts.format(String(balance)) ?? "0") + " NOID").font(Theme.subheadline.weight(.semibold)).monospacedDigit() }
                }.padding(14).themedCard(14)
                if let balance, balance == 0, !used, fundingSent {
                    Text("Funding sent from this phone and confirming. It shows here once it’s in a block.").font(Theme.caption).foregroundStyle(Theme.secondary)
                } else if let balance, balance == 0, !used {
                    // Never funded (for example, funding errored or was left): nothing left this wallet.
                    Text("Not funded yet. The link works once you fund it.")
                        .font(Theme.caption).foregroundStyle(Theme.secondary)
                    NavigationLink { SendView(initialRecipient: card.address, initialAmount: Amounts.format(card.micro) ?? "", returnsHome: false, fixedAmount: true) } label: {
                        Label("Fund \(Amounts.format(card.micro) ?? "") NOID", systemImage: "arrow.up.right")
                    }.buttonStyle(MintButtonStyle()).accessibilityIdentifier("giftcard.fundLater")
                    Button("Remove from my cards", role: .destructive) { GiftCardStore.remove(card.address); dismiss() }.font(Theme.subheadline)
                } else if let balance {
                    Text(balance == 0 ? "Claimed or taken back." : "Not claimed yet.").font(Theme.caption).foregroundStyle(Theme.secondary)
                    // Top up: only while the card is unclaimed, and only after this phone's own node confirms it.
                    if balance > 0, !added {
                        Button { Task { await startAdd() } } label: {
                            if addCheck { ProgressView() } else { Label("Add NOID", systemImage: "plus.circle") }
                        }.buttonStyle(MintButtonStyle()).disabled(addCheck || wallet.locked || wallet.offlineMode).accessibilityIdentifier("giftcard.addNOID")
                    }
                    if added { Label("Added · confirming on the network", systemImage: "checkmark.seal.fill").font(Theme.caption.weight(.semibold)).foregroundStyle(Theme.mint) }
                    if let addNote { Text(addNote).font(Theme.caption).foregroundStyle(.orange) }
                }
                if let problem { Text(problem).font(Theme.caption).foregroundStyle(.orange) }
                Button { Task { await check() } } label: { Label("Check again", systemImage: "arrow.clockwise") }.buttonStyle(MintButtonStyle()).disabled(checking)
                Text(card.address).font(.system(.caption, design: .monospaced)).foregroundStyle(Theme.secondary).textSelection(.enabled)
            }.padding(24).frame(maxWidth: 560).frame(maxWidth: .infinity)
        }
        .background(AmbientBackground()).navigationTitle("Gift card").navigationBarTitleDisplayMode(.inline)
        .task { await check() }
        .navigationDestination(isPresented: $adding) {
            SendView(initialRecipient: card.address, returnsHome: false, onSent: { _ in added = true; adding = false })
        }
    }
    private func check() async {
        checking = true; problem = nil; defer { checking = false }
        // A send to this card already made from this phone (still confirming) must never be offered again.
        if let root = wallet.accounts.first(where: { $0.index == 0 })?.address,
           let rows = try? await LocalPaymentHistory.shared.load(root: root, owner: wallet.address) {
            fundingSent = rows.contains { $0["recipient"] as? String == card.address }
        }
        do {
            let seen = try await GiftCardNumbers.seen(card.address); used = seen.used; balance = seen.balance
            // After a top-up confirms, the card's saved amount follows what's on it.
            // Build 89/287 (tester report, 13 Dec): an unclaimed card's picture and saved amount follow what is on it, up
            // after a top-up and down when it was funded with less than its picture said. Never more than it holds.
            if seen.balance > 0, seen.balance != (UInt64(card.micro) ?? 0) { card.micro = String(seen.balance); GiftCardStore.setAmount(card.address, micro: card.micro) }
            if seen.balance == 0 { added = false }
        }
        catch { problem = "Couldn’t check right now. Try again in a moment." }
    }
    /// Asks this phone's node (not the website) whether the card still holds unclaimed NOID that no pending
    /// transfer is already taking. Any doubt means no top-up: a claimed card's link can be used by whoever has it.
    private func startAdd() async {
        addCheck = true; addNote = nil; defer { addCheck = false }
        do {
            let directory = try PaymentStorage.directory(root: card.address).path
            let r = try await node.paymentOperation(["op": "payment_plan", "owner": card.address, "address": wallet.address, "use_cached": false, "send_max": true, "journal_directory": directory])
            guard !wallet.locked, r["owner"] as? String == card.address, let a = r["amount"] as? String, let raw = Amounts.parse(a), (UInt64(raw) ?? 0) > 0 else {
                throw AppFailure("This card isn’t unclaimed any more. Make a new card instead.")
            }
            adding = true
        } catch {
            let text = error.localizedDescription
            if text.contains("isn’t unclaimed") || text.contains("No NOID at this address") || text.contains("already in a transfer") {
                balance = 0
                addNote = "This card is already claimed or taken back. Make a new card."
            } else {
                addNote = "Couldn't check the card right now. Nothing changed. Try again in a moment."
            }
        }
    }
}

/// Build 89/287: shown where the card picture goes until the card holds NOID. No amount is drawn.
struct GiftCardLoadingFace: View {
    var empty = false
    var body: some View {
        RoundedRectangle(cornerRadius: 18).fill(Theme.panel)
            .overlay {
                VStack(spacing: 10) {
                    if empty { Image(systemName: "creditcard").font(.system(size: 30)).foregroundStyle(Theme.secondary) }
                    else { ProgressView() }
                    // Owner, 13 Dec 03:38: a blank card until it is loaded; the words sit under it, not on it.
                    if empty {
                        Text("No NOID on this card. Its picture shows only while it holds NOID.")
                            .font(Theme.caption).foregroundStyle(Theme.secondary).multilineTextAlignment(.center).padding(.horizontal, 24)
                    }
                }
            }
            .aspectRatio(1200.0 / 759.0, contentMode: .fit)
    }
}

// MARK: - Sharing the card picture

/// The card as a picture (front only), shared with the short message. Made in memory only.
@MainActor enum GiftCardShareImage {
    /// The card front only (design, amount, names, note). The claim QR code is kept for printed cards, where
    /// scanning makes sense; on a phone the recipient taps the link instead.
    static func render(_ c: MadeGiftCard, link: String) -> UIImage? {
        let page = GiftCardFace(design: GiftCardDesign.from(c.design), amount: Amounts.format(c.micro), to: c.to, from: c.from ?? "", message: c.message, lang: c.lang)
            .frame(width: 1200, height: 759).environment(\.colorScheme, .light)
        let renderer = ImageRenderer(content: page); renderer.scale = 2
        return renderer.uiImage
    }
}

/// "Share card…": the picture and the short message together (Messages, Mail, WhatsApp, Save Image, AirDrop…).
/// The card picture as PNG data for sharing (in memory only).
struct GiftCardPicture: Transferable {
    let png: Data
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .png) { $0.png }.suggestedFileName("Parano1d gift card.png")
    }
}
struct GiftCardShareButton: View {
    let card: MadeGiftCard
    let link: String
    var onShare: () -> Void = {}
    @State private var picture: UIImage?
    var body: some View {
        Group {
            if let picture, let png = picture.pngData() {
                let image = Image(uiImage: picture)
                // Shared as a full-size PNG (2400 px): Messages and Mail show it large instead of as a small thumbnail.
                ShareLink(item: GiftCardPicture(png: png), subject: Text(GiftCardMessage.subject(card)), message: Text(GiftCardMessage.text(card, link: link)),
                          preview: SharePreview(GiftCardMessage.subject(card), image: image)) { Label("Share card…", systemImage: "square.and.arrow.up") }
            } else {
                ShareLink(item: GiftCardMessage.text(card, link: link), subject: Text(GiftCardMessage.subject(card))) { Label("Share…", systemImage: "square.and.arrow.up") }
            }
        }
        .buttonStyle(MintButtonStyle()).simultaneousGesture(TapGesture().onEnded { onShare() })
        .accessibilityIdentifier("giftcards.share")
        .task(id: link) { picture = GiftCardShareImage.render(card, link: link) }
    }
}

// MARK: - Printing (rendered in memory; nothing is written to Files)

enum GiftCardPrinting {
    /// The card face drawn as a picture first: a PDF page can't draw its artwork, gradients and gloss directly
    /// (they came out as a black card with no text), so the face goes on the page exactly as it looks in the app.
    @MainActor static func face<Face: View>(_ face: Face, width: CGFloat) -> some View {
        let renderer = ImageRenderer(content: face.frame(width: 1200, height: 759).environment(\.colorScheme, .light))
        renderer.scale = 1
        return Group {
            // Fixed width and height (build 50/246): with only a width the page layout could shrink the card to a third of its size.
            if let image = renderer.uiImage { Image(uiImage: image).resizable().frame(width: width, height: (width * 759 / 1200).rounded()).fixedSize() }
        }
    }
    @MainActor static func print<Page: View>(_ page: Page, name: String) {
        let size = CGSize(width: 612, height: 792) // US Letter in points
        let renderer = ImageRenderer(content: page.frame(width: size.width, height: size.height).background(Color.white).environment(\.colorScheme, .light))
        let pdf = NSMutableData()
        renderer.render { _, draw in
            var box = CGRect(origin: .zero, size: size)
            guard let consumer = CGDataConsumer(data: pdf as CFMutableData), let context = CGContext(consumer: consumer, mediaBox: &box, nil) else { return }
            context.beginPDFPage(nil); draw(context); context.endPDFPage(); context.closePDF()
        }
        let info = UIPrintInfo(dictionary: nil); info.outputType = .general; info.jobName = name
        let controller = UIPrintInteractionController.shared
        controller.printInfo = info; controller.printingItem = pdf as Data
        controller.present(animated: true) { _, _, _ in controller.printingItem = nil }
    }
}

private struct PrintQR: View {
    let text: String; var size: CGFloat = 118
    var body: some View {
        if let image = ReceiveView.qr(text) { Image(uiImage: image).interpolation(.none).resizable().frame(width: size, height: size) }
    }
}

private struct FoldSheet<Outside: View, Inside: View>: View {
    let fold: String
    @ViewBuilder var outside: Outside
    @ViewBuilder var inside: Inside
    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 12) { outside }.frame(maxWidth: .infinity, maxHeight: .infinity)
            Text(fold).font(.system(size: 8)).frame(maxWidth: .infinity).padding(3)
                .overlay(Rectangle().frame(height: 1).foregroundStyle(.black.opacity(0.6)), alignment: .top)
            VStack(spacing: 10) { inside }.frame(maxWidth: .infinity, maxHeight: .infinity).rotationEffect(.degrees(180))
        }
        .foregroundStyle(.black).multilineTextAlignment(.center).padding(36)
    }
}

// MARK: - The tab

struct GiftCardsView: View {
    @AppStorage(DisplayStyle.storageKey) private var appDisplayStyle = "system"
    enum Section: String, CaseIterable, Identifiable {
        case gift = "Gift card", paper = "Paper wallet", claim = "Claim"
        var id: String { rawValue }
    }
    @State private var section: Section = .gift
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("WALLET / GIFT CARDS").font(Theme.caption).tracking(1.5).foregroundStyle(Theme.secondary)
                    Text(headline).font(Theme.editorial(30))
                }
                Picker("Gift cards", selection: $section) { ForEach(Section.allCases) { Text(L10n.t($0.rawValue)).tag($0) } }
                    .pickerStyle(.segmented).accessibilityIdentifier("giftcards.section")
                switch section {
                case .gift: MakeGiftCardView()
                case .paper: PaperWalletView()
                case .claim: ClaimEntryView()
                }
            }.padding(20).frame(maxWidth: 620).frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(AmbientBackground()).navigationTitle("Gift Cards").navigationBarTitleDisplayMode(.inline)
    }
    private var headline: String {
        switch section {
        case .gift: "Give NOID as a gift card."
        case .paper: "A paper wallet for the safe."
        case .claim: "Claim a card into this wallet."
        }
    }
}

private struct Steps: View {
    let title: String; let items: [(String, String)]
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.t(title)).font(Theme.caption).tracking(1.4).foregroundStyle(Theme.secondary)
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("\(index + 1)").font(Theme.caption.weight(.bold)).foregroundStyle(Theme.mint).frame(width: 16)
                    Text("\(Text(item.0).bold()) \(item.1)").font(Theme.footnote)
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(16).themedCard(16)
    }
}

// MARK: Gift card

/// A take-back key, held only while the claim screen is open.
struct ReclaimKey: Identifiable { let id = UUID(); let key: Data }

private struct MakeGiftCardView: View {
    @EnvironmentObject private var wallet: WalletState
    @Environment(\.openURL) private var openURL
    @State private var usd: Int? = 25
    @State private var otherUSD = ""
    /// "Other" amount in NOID instead of dollars.
    @State private var otherNOID = false
    @State private var exactNOID = ""
    /// Two-step (link + claim code) or One-step (link only).
    @State private var twoStep = true
    @State private var reclaim: ReclaimKey?
    @State private var finding = false
    @State private var listNote: String?
    @State private var price: Decimal?
    @State private var priceLoaded = false
    @State private var design: GiftCardDesign = .initial
    @State private var to = ""
    @State private var from = ""
    @State private var message = L10n.t(GiftCardDesign.initial.suggestedMessage, lang: GiftCardLanguage.initial)
    @State private var cardLang = GiftCardLanguage.initial
    @State private var messageEdited = false
    @State private var error: String?
    @State private var busy = false
    /// The card being made. Its key exists only here; the link is sealed with the separate claim code.
    @State private var made: Made?
    @State private var saved = false
    @State private var sent = false
    @State private var note: String?
    @State private var email = ""
    @State private var phone = ""
    @State private var cards = GiftCardStore.all()
    @State private var funding = false
    /// A card made but not yet funded when the app locked (for example after sending it in Messages):
    /// only its public details are kept, so it can still be funded after unlocking.
    @State private var unfunded: MadeGiftCard?
    @State private var fundingCard: MadeGiftCard?
    /// Set once this card's funding payment is broadcast; the screen then shows it as funded.
    @State private var fundedTx: String?
    /// What the card's address holds (explorer, fresh). Sending and printing wait for it, and never show more than it.
    @State private var held: UInt64?
    @FocusState private var typing: Bool

    /// `again`: an existing card shown again to reprint or reshare (build 44/243); its funding is not offered again.
    struct Made { var card: MadeGiftCard; var link: String; var code: String; var again = false }
    private var exact: Bool { usd == nil && otherNOID }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let made { madeView(made) } else { form }
            // Simpler screen: the explanations fold away; the card list stays in view.
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 18) {
                    Steps(title: "HOW IT WORKS", items: [
                        ("Make it.", "Pick an amount and a design. The card's key is made on this phone."),
                        ("Send or print it.", "Email, text or print it. Send a Two-step card's code separately."),
                        ("Fund it.", "Send the NOID to the card from your wallet, with the usual review and approval."),
                        ("They claim it.", "They open the link (and enter the code). The NOID moves to their wallet."),
                    ])
                    VStack(alignment: .leading, spacing: 6) {
                        Text("WHICH GIFT CARD IS WHICH?").font(Theme.caption).tracking(1.4).foregroundStyle(Theme.secondary)
                        Text("\(Text("NOID gift card").bold()) (this screen): real NOID coins, claimed into the recipient’s own wallet. Its dollar value moves with the NOID price.").font(Theme.caption)
                    }.foregroundStyle(Theme.secondary)
                    Text("Treat it like cash. Until it’s claimed you can take the NOID back under Your cards, even after restoring this wallet on a new phone. Parano1d World holds nothing and takes no fee.")
                        .font(Theme.caption).foregroundStyle(Theme.secondary)
                }.padding(.top, 8)
            } label: {
                Label("How gift cards work", systemImage: "questionmark.circle").font(Theme.subheadline.weight(.semibold)).foregroundStyle(Theme.mint)
            }.tint(Theme.mint).accessibilityIdentifier("giftcards.howItWorks")
            if made == nil, let card = unfunded {
                VStack(alignment: .leading, spacing: 8) {
                    Text("NOT FUNDED YET").font(Theme.caption).tracking(1.4).foregroundStyle(.orange)
                    Text("The \(Amounts.format(card.micro) ?? "") NOID card\(card.to.isEmpty ? "" : " for \(card.to)") was made but not funded before the app locked. Nothing has left your wallet.")
                        .font(Theme.caption).foregroundStyle(Theme.secondary)
                    Button { fundingCard = card; unfunded = nil; funding = true } label: { Label("Fund \(Amounts.format(card.micro) ?? "") NOID", systemImage: "arrow.up.right") }
                        .buttonStyle(MintButtonStyle()).accessibilityIdentifier("giftcards.fundAfterLock")
                    Button("Not now") { unfunded = nil }.font(Theme.subheadline).foregroundStyle(Theme.secondary)
                }.padding(16).themedCard(16)
            }
            list
        }
        .toolbar { ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("Done") { typing = false }.accessibilityIdentifier("giftcards.keyboardDone") } }
        .navigationDestination(isPresented: $funding) {
            if let card = made?.card ?? fundingCard {
                SendView(initialRecipient: card.address, initialAmount: Amounts.format(card.micro) ?? "", returnsHome: false, fixedAmount: true, onSent: { tx in
                    if made?.card.address == card.address { fundedTx = tx }
                    funding = false
                })
            }
        }
        .task { if !priceLoaded, !wallet.offlineMode { price = await PriceSources.best()?.usd; priceLoaded = true; await AppLinks.refresh() } }
        .sheet(item: $reclaim, onDismiss: { cards = GiftCardStore.all() }) { r in GiftCardClaimView(preset: r.key, takingBack: true) }
        .onChange(of: design) { _, d in if !messageEdited { message = L10n.t(d.suggestedMessage, lang: cardLang) } }
        .onChange(of: cardLang) { _, l in if !messageEdited { message = L10n.t(design.suggestedMessage, lang: l) } }
        .onChange(of: wallet.locked) { _, locked in if locked { if let m = made, fundedTx == nil { unfunded = m.card }; forget() } }
        .onChange(of: funding) { _, open in if open { unfunded = nil } else { fundingCard = nil; cards = GiftCardStore.all() } }
        .onDisappear { if !funding { forget() } }
    }

    // MARK: Amount

    private var dollars: Decimal? {
        if let usd { return Decimal(usd) }
        let t = otherUSD.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "$", with: "").replacingOccurrences(of: ",", with: "")
        guard let d = Decimal(string: t), d >= 1, d <= 10_000 else { return nil }
        return d
    }
    /// The card's amount in micro-NOID, or nil when it can't be worked out yet.
    private var micro: UInt64? {
        if exact { return Amounts.parse(exactNOID.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "")).flatMap(UInt64.init) }
        guard let price, let dollars else { return nil }
        return GiftAmounts.micro(forUSD: dollars, usdPerNoid: price)
    }
    private var conversion: String {
        if exact {
            guard let price, let m = micro else { return "Amount in NOID." }
            return String(format: "≈ $%.2f at today’s price", NSDecimalNumber(decimal: Decimal(m) / 1_000_000 * price).doubleValue)
        }
        guard priceLoaded else { return "Checking today’s NOID price…" }
        guard let price else { return "No NOID price right now: choose Other, then NOID." }
        guard let dollars, let m = micro else { return "Choose an amount." }
        return "$\(dollars) ≈ \(Amounts.format(String(m)) ?? "0") NOID at today’s price ($\(String(format: "%.4f", NSDecimalNumber(decimal: price).doubleValue)) per NOID). The card holds NOID, so its dollar value can change."
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 12) {
            GiftCardFace(design: design, amount: micro.flatMap { Amounts.format(String($0)) }, to: to, from: from, message: message, lang: cardLang)
                .frame(maxWidth: .infinity).accessibilityIdentifier("giftcards.sample")
            GiftThemePicker(design: $design)
            HStack {
                Text("CARD LANGUAGE").font(Theme.caption).tracking(1.4).foregroundStyle(Theme.secondary)
                Spacer()
                Picker("Card language", selection: $cardLang) {
                    ForEach(GiftCardLanguage.all, id: \.code) { Text($0.name).tag($0.code) }
                }.pickerStyle(.menu).tint(Theme.mint).accessibilityIdentifier("giftcards.language")
            }
            Text("AMOUNT").font(Theme.caption).tracking(1.4).foregroundStyle(Theme.secondary).padding(.top, 4)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 64), spacing: 8)], spacing: 8) {
                ForEach(GiftAmounts.usd, id: \.self) { a in chip("$\(a)", on: usd == a) { usd = a } }
                chip("Other", on: usd == nil) { usd = nil }
            }.accessibilityIdentifier("giftcards.amounts")
            if usd == nil {
                // Build 75: the Send-style amount (owner, 7 Dec), with the available balance always shown.
                Picker("Unit", selection: $otherNOID) { Text("USD").tag(false); Text("NOID").tag(true) }
                    .pickerStyle(.segmented).accessibilityIdentifier("giftcards.unit")
                Group {
                    if otherNOID { AmountEntry(mode: .pay, amount: $exactNOID, placeholder: "25", accessibility: "Gift amount in NOID").accessibilityIdentifier("giftcards.amount") }
                    else { AmountEntry(mode: .receive, amount: $otherUSD, unit: "USD", placeholder: "40", accessibility: "Gift amount in dollars", showsAvailable: true).accessibilityIdentifier("giftcards.otherUSD") }
                }
            }
            Text(conversion).font(Theme.caption).foregroundStyle(Theme.secondary)
            if usd != nil { AvailableBalanceLine() }
            field("FOR (OPTIONAL)") { TextField("Their name", text: $to).focused($typing).onChange(of: to) { _, v in if v.count > 30 { to = String(v.prefix(30)) } } }
            field("FROM (OPTIONAL)") { TextField("Your name", text: $from).focused($typing).onChange(of: from) { _, v in if v.count > 30 { from = String(v.prefix(30)) } } }
            field("MESSAGE (OPTIONAL)") {
                TextField("Happy birthday!", text: Binding(get: { message }, set: { message = String($0.prefix(80)); messageEdited = true })).focused($typing)
            }
            Text("HOW IT OPENS").font(Theme.caption).tracking(1.4).foregroundStyle(Theme.secondary).padding(.top, 4)
            Picker("How it opens", selection: $twoStep) { Text("Two-step").tag(true); Text("One-step").tag(false) }
                .pickerStyle(.segmented).accessibilityIdentifier("giftcards.mode")
            Text(twoStep ? "Link plus a code you send separately. Safest."
                         : "Just the link. Quicker, but anyone with the link can claim it.")
                .font(Theme.caption).foregroundStyle(twoStep ? Theme.secondary : .orange).accessibilityIdentifier("giftcards.modeNote")
            if let error { Text(L10n.t(error)).font(Theme.footnote).foregroundStyle(.orange).accessibilityIdentifier("giftcards.error") }
            Button { typing = false; Task { await make() } } label: { if busy { ProgressView() } else { Label("Make the card", systemImage: "gift") } }
                .buttonStyle(MintButtonStyle()).disabled(busy || wallet.locked).accessibilityIdentifier("giftcards.make")
        }
    }

    private func chip(_ title: String, on: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(L10n.t(title)).font(Theme.subheadline.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 40)
                .foregroundStyle(on ? Color.black : Theme.text)
                .background(on ? Theme.mint : Color.clear).clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(on ? Theme.mint : Theme.secondary.opacity(0.35), lineWidth: 1))
        }.buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
    }

    // MARK: After making

    /// The card as it may be shown to others: never more than the card's address holds.
    private func onCard(_ m: Made) -> Made {
        var shown = m
        // Build 89/287 (owner, 13 Dec 03:31): the card shows exactly what its address holds once loaded (0.1 shows as
        // "0.1 NOID"); the dollar estimate made for the typed amount is dropped when the two differ.
        if let held, held > 0, held != (UInt64(m.card.micro) ?? 0) { shown.card.micro = String(held); shown.card.usdCents = nil }
        return shown
    }
    private var fundsReady: Bool { (held ?? 0) > 0 }
    /// Checks the card's balance every 10 s until it holds NOID (owner, 12 Dec: a shared card must never promise
    /// more than it holds).
    private func watchFunds(_ address: String) async {
        held = nil
        while !Task.isCancelled, made?.card.address == address {
            if let seen = try? await GiftCardNumbers.seen(address) {
                held = seen.balance
                if seen.balance > 0 { return }
            }
            try? await Task.sleep(nanoseconds: 10_000_000_000)
        }
    }
    private func madeView(_ m0: Made) -> some View {
        let m = onCard(m0)
        // The amount still to fund (the "Fund … NOID" button); never drawn on the card.
        let shown = Amounts.format(m0.card.micro) ?? "0"
        let oneStep = m.card.oneStep == true
        return VStack(alignment: .leading, spacing: 14) {
            if !oneStep { Text("SAVE THE CLAIM CODE").font(Theme.caption).tracking(1.4).foregroundStyle(Theme.mint) }
            // Build 89/287 (owner, 13 Dec 03:31): no card picture exists until the card is loaded; it is then made from
            // the amount the card's address holds, never the amount typed.
            Group {
                if fundsReady {
                    GiftCardFace(design: GiftCardDesign.from(m.card.design), amount: Amounts.format(m.card.micro) ?? "0", to: m.card.to, from: m.card.from ?? "", message: m.card.message, address: m.card.address, lang: m.card.lang)
                } else {
                    GiftCardLoadingFace()
                }
            }
            .frame(maxWidth: .infinity)
            .task(id: m0.card.address) { await watchFunds(m0.card.address) }
            if m0.again, held == 0 {
                Label("This card is empty: it was claimed or taken back. Make a new card instead.", systemImage: "exclamationmark.circle").font(Theme.caption).foregroundStyle(.orange)
            } else if !fundsReady {
                Label("Waiting for the NOID to reach the card. The card, and the options to send or print it, appear once it's loaded.", systemImage: "hourglass").font(Theme.caption).foregroundStyle(.orange)
            } else if let held, held != (UInt64(m0.card.micro) ?? 0) {
                Text(L10n.f("This card holds %@ NOID, not the amount you entered. The card and its message show %@ NOID.", Amounts.format(String(held)) ?? "0", Amounts.format(String(held)) ?? "0"))
                    .font(Theme.caption.weight(.semibold)).foregroundStyle(.orange)
            }
            if oneStep {
                Text("One-step: the link opens the card, no code. Not claimed? Take it back under Your cards.")
                    .font(Theme.caption).foregroundStyle(Theme.secondary)
            } else {
            VStack(alignment: .leading, spacing: 8) {
                    Text("CLAIM CODE · SHOWN ONLY NOW").font(Theme.caption).tracking(1.4).foregroundStyle(Theme.secondary)
                    Text(GiftCardMaker.grouped(m.code)).font(.system(.title2, design: .monospaced).weight(.bold)).textSelection(.enabled).accessibilityIdentifier("giftcards.code")
                    Text("The card link only opens with this code. The code isn’t saved on this phone, so they need it from you.")
                        .font(Theme.caption).foregroundStyle(Theme.secondary)
                    Toggle("I saved the claim code", isOn: $saved).font(Theme.subheadline.weight(.semibold)).tint(Theme.mint).accessibilityIdentifier("giftcards.saved")
                Text("Not claimed? Take it back any time under Your cards.").font(Theme.caption).foregroundStyle(Theme.secondary)
            }.padding(16).themedCard(16)
            }

            // Owner, 13 Dec 03:38: send and print options appear only once the card is loaded.
            if fundsReady {
                Text("SEND OR PRINT").font(Theme.caption).tracking(1.4).foregroundStyle(Theme.mint)
                VStack(alignment: .leading, spacing: 8) {
                    TextField("Their email (optional)", text: $email).keyboardType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled().focused($typing).padding(12).themedCard(12)
                    TextField("Their mobile number (optional)", text: $phone).keyboardType(.phonePad).focused($typing).padding(12).themedCard(12)
                    Text("Only used to fill in Mail or Messages. Not saved.").font(Theme.caption2).foregroundStyle(Theme.secondary)
                }
                HStack(spacing: 10) {
                    Button { open(GiftCardMessage.mailURL(to: email, subject: GiftCardMessage.subject(m.card), body: GiftCardMessage.email(m.card, link: m.link))) } label: { Label("Email", systemImage: "envelope") }
                        .buttonStyle(MintButtonStyle()).accessibilityIdentifier("giftcards.email")
                    Button { open(GiftCardMessage.smsURL(to: phone, body: GiftCardMessage.text(m.card, link: m.link))) } label: { Label("Text", systemImage: "message") }
                        .buttonStyle(MintButtonStyle()).accessibilityIdentifier("giftcards.text")
                }.disabled(!saved || !fundsReady)
                HStack(spacing: 10) {
                    GiftCardShareButton(card: m.card, link: m.link) { sent = true }
                    Button { printCard(m); sent = true } label: { Label("Print card", systemImage: "printer") }.buttonStyle(MintButtonStyle())
                }.disabled(!saved || !fundsReady)
            }
            if sent && !oneStep {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Now send the claim code a different way, or tell them in person.").font(Theme.footnote.weight(.semibold))
                    HStack(spacing: 10) {
                        Button { open(GiftCardMessage.smsURL(to: phone, body: GiftCardMessage.codeText(m.card, code: m.code))) } label: { Label("Text the claim code", systemImage: "message") }
                            .buttonStyle(MintButtonStyle()).accessibilityIdentifier("giftcards.textCode")
                        Button {
                            UIPasteboard.general.setItems([[UIPasteboard.typeAutomatic: GiftCardMaker.grouped(m.code)]], options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)])
                            note = "Claim code copied for 2 minutes. Send it a different way from the card."
                        } label: { Label("Copy code", systemImage: "doc.on.doc") }.buttonStyle(MintButtonStyle())
                    }
                }.padding(14).themedCard(14)
            }
            if let note { Text(note).font(Theme.caption).foregroundStyle(Theme.secondary) }
            if !oneStep {
                ShareLink(item: GiftCardMaker.balanceLink(m.card.address)) { Label("Share the balance-only link", systemImage: "link") }.font(Theme.caption.weight(.semibold)).foregroundStyle(Theme.mint)
                Text("Send and print unlock once you confirm you saved the code. Never put the link and the code in the same message.")
                    .font(Theme.caption).foregroundStyle(Theme.secondary)
            }

            if m.again {
                Label("Same card, shown again. Its balance doesn't change.", systemImage: "arrow.clockwise").font(Theme.subheadline.weight(.semibold)).foregroundStyle(Theme.mint)
            } else if fundedTx != nil {
                Label("Funded · confirming on the network", systemImage: "checkmark.seal.fill").font(Theme.subheadline.weight(.semibold)).foregroundStyle(Theme.mint)
            } else {
            Text("NOT FUNDED YET").font(Theme.caption).tracking(1.4).foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 4) {
                Text("CARD ADDRESS").font(Theme.caption).foregroundStyle(Theme.secondary)
                AddressEnds(address: m.card.address)
            }.frame(maxWidth: .infinity, alignment: .leading).padding(14).themedCard(14)
            Button { funding = true } label: { Label("Fund \(shown) NOID", systemImage: "arrow.up.right") }
                .buttonStyle(MintButtonStyle()).accessibilityIdentifier("giftcards.fund")
            Text("The card only works once it’s funded. Nothing leaves your wallet until you approve.")
                .font(Theme.caption).foregroundStyle(Theme.secondary)
            }
            Button("Make another card") { forget() }.font(Theme.subheadline).foregroundStyle(Theme.secondary)
        }
    }

    private func open(_ url: URL?) {
        guard let url else { note = "Couldn’t open that app."; return }
        openURL(url); sent = true
        note = made?.card.oneStep == true ? nil : "After sending the card, send the claim code a different way."
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("YOUR CARDS ON THIS PHONE").font(Theme.caption).tracking(1.4).foregroundStyle(Theme.secondary)
            if cards.isEmpty { Text("None yet.").font(Theme.footnote).foregroundStyle(Theme.secondary) }
            ForEach(cards) { card in
                HStack(spacing: 12) {
                    GiftCardDesign.from(card.design).background.frame(width: 44, height: 28).clipShape(RoundedRectangle(cornerRadius: 6))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(Amounts.format(card.micro) ?? "0") NOID\(card.to.isEmpty ? "" : " · for \(card.to)")").font(Theme.subheadline.weight(.semibold))
                        Text("\(card.address.prefix(10))…\(card.address.suffix(6))").font(.system(.caption, design: .monospaced)).foregroundStyle(Theme.secondary)
                    }
                    Spacer()
                    if card.index != nil, card.root == wallet.localWallet?.selectedRoot {
                        Button("Share again") { Task { await showAgain(card) } }.font(Theme.caption.weight(.semibold)).foregroundStyle(Theme.mint).disabled(busy)
                            .accessibilityHint("Shows this card again to reprint or reshare it")
                        Button("Take back") { takeBack(card) }.font(Theme.caption.weight(.semibold)).foregroundStyle(Theme.mint).accessibilityIdentifier("giftcards.takeBack")
                    }
                    NavigationLink { GiftCardDetailView(card: card) } label: { Text("Balance") }.font(Theme.caption.weight(.semibold)).foregroundStyle(Theme.mint)
                }
                .padding(10).themedCard(12)
                .contextMenu { Button("Remove from this list", role: .destructive) { GiftCardStore.remove(card.address); cards = GiftCardStore.all() } }
            }
            Button { Task { await findCards() } } label: {
                if finding { ProgressView() } else { Label("Find unclaimed cards from this wallet", systemImage: "magnifyingglass") }
            }.font(Theme.caption.weight(.semibold)).foregroundStyle(Theme.mint).disabled(finding || wallet.locked || wallet.offlineMode).accessibilityIdentifier("giftcards.find")
            if let listNote { Text(listNote).font(Theme.caption).foregroundStyle(Theme.secondary) }
            Text("Only public facts are kept here: amount, design, names and the card’s address.").font(Theme.caption2).foregroundStyle(Theme.secondary)
        }
    }

    /// Takes an unclaimed card back: its key is made again from this wallet and the claim screen moves
    /// whatever is still on it into this wallet, with the usual review and approval.
    private func takeBack(_ card: MadeGiftCard) {
        guard let index = card.index, let root = card.root else { return }
        Task {
            do {
                let context = try await wallet.requireAuthentication("Take back this gift card")
                var keys = try await WalletVault.shared.giftCardKeys([index], root: root, context: context)
                defer { for i in keys.indices { keys[i].resetBytes(in: 0..<keys[i].count) } }
                guard let key = keys.first, try await NativeCore.shared.address(master: key, index: 0) == card.address else {
                    throw AppFailure("This card wasn’t made from this wallet.")
                }
                reclaim = ReclaimKey(key: Data(key))
            } catch { listNote = error.localizedDescription }
        }
    }

    /// Scans this wallet's card numbers on the explorer and lists every card that still holds NOID.
    private func findCards() async {
        guard let root = wallet.localWallet?.selectedRoot, !root.isEmpty else { listNote = "Unlock your wallet first."; return }
        finding = true; listNote = nil; defer { finding = false }
        do {
            let context = try await wallet.requireAuthentication("Find gift cards made from this wallet")
            let result = try await GiftCardNumbers.scan(root: root, context: context)
            GiftCardNumbers.setNext(GiftCardNumbers.start(afterLastUsed: result.lastUsed), root: root)
            let known = Set(GiftCardStore.all().map(\.address))
            let waiting = result.found.filter { $0.balance > 0 }
            for f in waiting where !known.contains(f.address) {
                GiftCardStore.add(MadeGiftCard(address: f.address, micro: String(f.balance), design: GiftCardDesign.shield.rawValue, to: "", message: "",
                                               created: Date(), index: f.index, root: root))
            }
            cards = GiftCardStore.all()
            listNote = waiting.isEmpty ? "No unclaimed cards found for this wallet." : "\(waiting.count) unclaimed card\(waiting.count == 1 ? "" : "s") from this wallet. Tap Take back to move the NOID home."
        } catch { listNote = error.localizedDescription }
    }

    private func field<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L10n.t(title)).font(Theme.caption).tracking(1.4).foregroundStyle(Theme.secondary)
            // Build 75: the soft note style used under every amount, instead of a boxed card.
            content().textInputAutocapitalization(.sentences).padding(12)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.mint.opacity(0.07)))
        }
    }

    private func make() async {
        error = nil
        if !exact && price == nil { error = "There is no NOID price right now. Choose Other, then NOID."; return }
        if !exact && dollars == nil { error = "Choose an amount from $1 to $10,000."; return }
        guard let value = micro else { error = exact ? "Enter an amount like 25 or 2.5." : "Choose an amount."; return }
        guard value >= 10_000 else { error = "A gift card needs at least 0.01 NOID (the claim pays a small network fee)."; return }
        guard !wallet.offlineMode else { error = "Offline mode is on. Turn it off to make a card (its address is checked as new first)."; return }
        guard let root = wallet.localWallet?.selectedRoot, !root.isEmpty, wallet.localWallet?.recoveryVerified == true else {
            error = "Gift cards are made from a wallet with its master key and a confirmed backup."; return
        }
        busy = true; defer { busy = false }
        do {
            let context = try await wallet.requireAuthentication("Make a gift card")
            // This wallet's next unused card number. A phone that hasn't made cards for this wallet scans first.
            var index: UInt32
            if let next = GiftCardNumbers.next(root: root) { index = next }
            else {
                let scanned: (found: [GiftCardNumbers.Found], lastUsed: Int64)
                do { scanned = try await GiftCardNumbers.scan(root: root, context: context) }
                catch { throw AppFailure("Couldn't reach the network. Nothing was made. Try again in a moment.") }
                index = GiftCardNumbers.start(afterLastUsed: scanned.lastUsed)
            }
            var key = Data(), address = ""
            defer { key.resetBytes(in: 0..<key.count) }
            for _ in 0..<30 {
                var keys = try await WalletVault.shared.giftCardKeys([index], root: root, context: context)
                key = keys[0]; keys[0].resetBytes(in: 0..<32)
                address = try await NativeCore.shared.address(master: key, index: 0)
                guard AddressValidator.valid(address) else { throw AppFailure("Couldn’t make the card. Try again.") }
                let seen: GiftCardNumbers.Seen
                do { seen = try await GiftCardNumbers.seen(address) } catch { throw AppFailure("Couldn’t confirm the card’s address is new. Check your connection and try again.") }
                if !seen.used && !GiftCardStore.all().contains(where: { $0.address == address }) { break }
                key.resetBytes(in: 0..<key.count); address = ""; index += 1
            }
            guard !address.isEmpty else { throw AppFailure("Couldn’t find an unused card number. Try again later.") }
            GiftCardNumbers.setNext(index + 1, root: root)
            var code = "", base: String
            if twoStep {
                code = try GiftCardMaker.newCode()
                let sealedKey = key, sealCode = code
                let blob = try await Task.detached(priority: .userInitiated) { try GiftCardMaker.seal(key: sealedKey, code: sealCode) }.value
                // Self-check: the link must open with the code to exactly this card before anything is shown.
                var opened = try await Task.detached(priority: .userInitiated) { try GiftCardCodec.open(blob: blob, code: sealCode) }.value
                defer { opened.resetBytes(in: 0..<opened.count) }
                guard opened == key else { throw AppFailure("Self-check failed. Nothing was made; try again.") }
                base = GiftCardMaker.cardLink(blob, design: design.rawValue)
            } else {
                base = GiftCardMaker.cardLink(key: key, design: design.rawValue)
                guard case .plain(let back)? = GiftCardCodec.parse(base), back == key else { throw AppFailure("Self-check failed. Nothing was made; try again.") }
            }
            let cents = exact ? nil : dollars.map { NSDecimalNumber(decimal: $0 * 100).intValue }
            let card = MadeGiftCard(address: address, micro: String(value), design: design.rawValue, to: to.trimmingCharacters(in: .whitespaces),
                                    message: message.trimmingCharacters(in: .whitespaces), created: Date(), from: from.trimmingCharacters(in: .whitespaces), usdCents: cents,
                                    index: index, root: root, oneStep: twoStep ? nil : true, lang: cardLang == "en" ? nil : cardLang)
            // The note travels in the message and on the picture, which keeps the link short.
            let link = base + GiftCardMaker.displayParams(design: card.design, to: card.to, from: card.from ?? "", message: "")
            guard GiftCardCodec.parse(link) != nil else { throw AppFailure("Self-check failed. Nothing was made; try again.") }
            GiftCardStore.add(card); cards = GiftCardStore.all()
            made = Made(card: card, link: link, code: code); saved = !twoStep; sent = false; note = nil; fundedTx = nil
            // Funding is part of making the card (owner, 30 Nov): the payment review opens straight away, with the
            // usual approval. Back out and the Fund button below is still there.
            funding = true
        } catch is CancellationError {
        } catch { self.error = error.localizedDescription }
    }

    /// Build 44/243 (owner: "ability on gift cards to reprint, reshare"): rebuilds an existing card's link from this
    /// wallet's master key (Face ID), so it can be printed or sent again. A one-step card gets the same link. A two-step
    /// card gets a new claim code for the same card; the first code keeps working. Only cards made from this wallet.
    private func showAgain(_ card: MadeGiftCard) async {
        guard let index = card.index, let root = card.root, root == wallet.localWallet?.selectedRoot else { return }
        error = nil; busy = true; defer { busy = false }
        do {
            let context = try await wallet.requireAuthentication("Show this gift card again")
            var keys = try await WalletVault.shared.giftCardKeys([index], root: root, context: context)
            var key = keys[0]; keys[0].resetBytes(in: 0..<32)
            defer { key.resetBytes(in: 0..<key.count) }
            guard try await NativeCore.shared.address(master: key, index: 0) == card.address else { throw AppFailure("This card doesn't match this wallet.") }
            var code = "", base: String
            if card.oneStep == true {
                base = GiftCardMaker.cardLink(key: key, design: card.design)
            } else {
                code = try GiftCardMaker.newCode()
                let sealedKey = key, sealCode = code
                let blob = try await Task.detached(priority: .userInitiated) { try GiftCardMaker.seal(key: sealedKey, code: sealCode) }.value
                var opened = try await Task.detached(priority: .userInitiated) { try GiftCardCodec.open(blob: blob, code: sealCode) }.value
                defer { opened.resetBytes(in: 0..<opened.count) }
                guard opened == key else { throw AppFailure("Self-check failed. Try again.") }
                base = GiftCardMaker.cardLink(blob, design: card.design)
            }
            let link = base + GiftCardMaker.displayParams(design: card.design, to: card.to, from: card.from ?? "", message: "")
            guard GiftCardCodec.parse(link) != nil else { throw AppFailure("Self-check failed. Try again.") }
            made = Made(card: card, link: link, code: code, again: true)
            saved = card.oneStep == true; sent = false; fundedTx = nil
            note = card.oneStep == true ? nil : "This is a new claim code for the same card. The first code still works too."
        } catch is CancellationError {
        } catch { self.error = error.localizedDescription }
    }

    private func forget(keepFunding: Bool = false) {
        if !keepFunding { made = nil; email = ""; phone = ""; fundedTx = nil }
        else if var m = made { m.code = ""; m.link = ""; made = m }
        saved = false; sent = false; note = nil
    }

    private func printCard(_ m: Made) {
        let design = GiftCardDesign.from(m.card.design)
        let amount = Amounts.format(m.card.micro) ?? "0"
        GiftCardPrinting.print(FoldSheet(fold: "fold here · claim QR inside") {
            GiftCardPrinting.face(GiftCardFace(design: design, amount: amount, to: m.card.to, from: m.card.from ?? "", message: m.card.message, address: m.card.address, lang: m.card.lang), width: 390)   // build 45/244 (owner chose option B): 5.4 × 3.4 in, about 30% of the page
            HStack(spacing: 10) { PrintQR(text: GiftCardMaker.balanceLink(m.card.address), size: 56); Text("Scan to check the balance").font(.system(size: 10)) }
        } inside: {
            PrintQR(text: m.link, size: 150)
            if m.card.oneStep == true {
                Text("To claim: scan the QR with your phone camera or the Parano1d app. The NOID moves into your own wallet.").font(.system(size: 10)).frame(maxWidth: 380)
                Text("Treat this like cash: anyone who scans this QR can claim it. Claim it right away.").font(.system(size: 8))
            } else {
                VStack(spacing: 4) {
                    Text("CLAIM CODE (under the scratch-off)").font(.system(size: 8, weight: .bold))
                    Text(GiftCardMaker.grouped(m.code)).font(.system(size: 18, weight: .bold, design: .monospaced))
                }.padding(10).overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.black, lineWidth: 2))
                Text("To claim: scan the QR with your phone camera or the Parano1d app, then type the claim code. The NOID moves into your own wallet.").font(.system(size: 10)).frame(maxWidth: 380)
                Text("Treat this like cash. If the fold was opened before it reached you, claim it right away.").font(.system(size: 8))
            }
            Text(AppLinks.appStore != nil ? "No wallet yet? Get Parano1d World Wallet on the App Store, or make one free at parano1dworld.com."
                                          : "No wallet yet? Make one free at parano1dworld.com.").font(.system(size: 8))
        }, name: "Parano1d gift card")
    }
}

// MARK: Paper wallet

@MainActor final class OfflineWatcher: ObservableObject {
    @Published var online = true
    private let monitor = NWPathMonitor()
    init() {
        monitor.pathUpdateHandler = { [weak self] path in Task { @MainActor in self?.online = path.status == .satisfied } }
        monitor.start(queue: DispatchQueue(label: "parano1d.paper.offline"))
    }
    deinit { monitor.cancel() }
}

private struct PaperWalletView: View {
    @EnvironmentObject private var wallet: WalletState
    @StateObject private var network = OfflineWatcher()
    @State private var label = ""
    @State private var protect = true
    @State private var password = ""
    @State private var again = ""
    @State private var busy = false
    @State private var error: String?
    @State private var paper: Paper?
    @State private var test = ""
    @State private var testPassword = ""
    @State private var testResult: String?

    /// Only the address and the printed secret (protected, or the plain key) live here, and only on this screen.
    struct Paper { var address: String; var secret: String; var protected: Bool; var label: String }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let paper { madeView(paper) } else { form }
            Steps(title: "FOR A TRUE COLD WALLET", items: [
                ("Go offline first.", "Turn on Airplane Mode before you press Make. This screen keeps working."),
                ("Use a password.", "If someone finds the paper, they still need the password. Keep it somewhere else, not in the safe."),
                ("Print on a printer you trust,", "or write the code by hand. Printing needs Wi-Fi: in Airplane Mode turn Wi-Fi back on just to print, then off again."),
                ("Check the printout", "below before you load any NOID."),
                ("Load it", "by sending NOID to the address. Check the balance any time with the address."),
                ("Spend it", "with Claim (code, plus password if set): everything moves into your wallet. Then treat the paper as used."),
            ])
        }
        .onChange(of: wallet.locked) { _, locked in if locked { erase() } }
        .onDisappear { erase() }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(network.online ? "This phone is online. For a true cold wallet, turn on Airplane Mode now; this screen keeps working." : "Offline ✓ Nothing can leave this phone while you make the wallet.",
                  systemImage: network.online ? "wifi.exclamationmark" : "airplane")
                .font(Theme.footnote.weight(.semibold)).padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background((network.online ? Color.orange : Theme.mint).opacity(0.16)).clipShape(RoundedRectangle(cornerRadius: 12))
                .accessibilityIdentifier("paper.network")
            VStack(alignment: .leading, spacing: 6) {
                Text("LABEL (OPTIONAL, PRINTED ON THE PUBLIC SIDE)").font(Theme.caption).tracking(1.4).foregroundStyle(Theme.secondary)
                TextField("Safe · 2026", text: $label).padding(14).themedCard(14).onChange(of: label) { _, v in if v.count > 30 { label = String(v.prefix(30)) } }
            }
            Toggle("Protect with a password (recommended)", isOn: $protect).tint(Theme.mint).font(Theme.subheadline.weight(.semibold))
            if protect {
                SecureField("Password (10+ characters)", text: $password).textContentType(.newPassword).padding(14).themedCard(14).accessibilityIdentifier("paper.password")
                SecureField("Type it again", text: $again).textContentType(.newPassword).padding(14).themedCard(14)
                Text("There is no reset: without this password the paper wallet can’t be opened, by you or anyone.").font(Theme.caption).foregroundStyle(.orange)
            }
            if let error { Text(L10n.t(error)).font(Theme.footnote).foregroundStyle(.orange) }
            Button { Task { await make() } } label: {
                if busy { HStack { ProgressView(); Text(protect ? "Locking with your password…" : "Making…") } } else { Label("Make the paper wallet", systemImage: "doc.text") }
            }.buttonStyle(MintButtonStyle()).disabled(busy || wallet.locked).accessibilityIdentifier("paper.make")
        }
    }

    private func madeView(_ w: Paper) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("YOUR PAPER WALLET · SHOWN ONLY NOW").font(Theme.caption).tracking(1.4).foregroundStyle(Theme.mint)
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 14) { publicSide(w); privateSide(w) }
                VStack(spacing: 14) { publicSide(w); privateSide(w) }
            }
            if !network.online {
                Label("To print: open Control Center and tap Wi-Fi on, leaving Airplane Mode on. This page stays open. Or copy the key by hand.", systemImage: "printer")
                    .font(Theme.caption).foregroundStyle(Theme.secondary).accessibilityIdentifier("paper.printHelp")
            }
            HStack(spacing: 10) {
                Button { printPaper(w) } label: { Label("Print", systemImage: "printer") }.buttonStyle(MintButtonStyle()).accessibilityIdentifier("paper.print")
                Button { erase() } label: { Label("Done · erase", systemImage: "trash") }.buttonStyle(MintButtonStyle())
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("CHECK THE PRINTOUT").font(Theme.caption).tracking(1.4).foregroundStyle(Theme.secondary)
                Text(w.protected ? "Type the key from the paper and your password. It must open this wallet before you load any NOID." : "Type the key from the paper. It must open this wallet before you load any NOID.").font(Theme.caption).foregroundStyle(Theme.secondary)
                TextField("Key from the paper", text: $test, axis: .vertical).lineLimit(2...4).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .font(.system(.footnote, design: .monospaced)).padding(12).themedCard(12).accessibilityIdentifier("paper.test")
                if w.protected { SecureField("Password", text: $testPassword).padding(12).themedCard(12) }
                Button { Task { await check(w) } } label: { Label("Check", systemImage: "checkmark.shield") }.buttonStyle(MintButtonStyle())
                if let testResult { Text(L10n.t(testResult)).font(Theme.headline).accessibilityIdentifier("paper.testResult") }
            }.padding(16).themedCard(16)
        }
    }

    private func publicSide(_ w: Paper) -> some View {
        VStack(spacing: 8) {
            Text("PUBLIC · LOAD AND CHECK").font(Theme.caption).tracking(1.2).foregroundStyle(Theme.secondary)
            PrintQR(text: w.address, size: 170).padding(8).background(.white).clipShape(RoundedRectangle(cornerRadius: 10))
            AddressEnds(address: w.address)
        }.frame(maxWidth: .infinity).padding(12).themedCard(14)
    }
    private func privateSide(_ w: Paper) -> some View {
        VStack(spacing: 8) {
            Text(w.protected ? "PRIVATE · PASSWORD-PROTECTED KEY" : "PRIVATE · KEY (ANYONE WITH IT CAN SPEND)").font(Theme.caption).tracking(1.2).foregroundStyle(.orange)
            PrintQR(text: w.secret, size: 170).padding(8).background(.white).clipShape(RoundedRectangle(cornerRadius: 10))
            Text(w.secret).font(.system(size: 12, design: .monospaced)).textSelection(.enabled).multilineTextAlignment(.center)
        }.frame(maxWidth: .infinity).padding(12)
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.orange, style: StrokeStyle(lineWidth: 1.5, dash: [6, 4])))
    }

    private func make() async {
        error = nil
        if protect && password.count < 10 { error = "Use a password of at least 10 characters."; return }
        if protect && password != again { error = "The two passwords don’t match."; return }
        busy = true; defer { busy = false; password = ""; again = "" }
        do {
            var key = try GiftCardMaker.newKey()
            defer { key.resetBytes(in: 0..<key.count) }
            let address = try await NativeCore.shared.address(master: key, index: 0)
            guard AddressValidator.valid(address) else { throw AppFailure("Couldn’t make the wallet. Try again.") }
            let secret: String
            if protect {
                let k = key, p = password
                secret = try await Task.detached(priority: .userInitiated) { try PaperWalletCodec.encrypt(key: k, password: p) }.value
                var back = try await Task.detached(priority: .userInitiated) { try PaperWalletCodec.decrypt(secret, password: p) }.value
                defer { back.resetBytes(in: 0..<back.count) }
                guard back == key else { throw AppFailure("Self-check failed. Nothing was made; try again.") }
            } else { secret = PaperWalletCodec.grouped(key) }
            paper = Paper(address: address, secret: secret, protected: protect, label: label.trimmingCharacters(in: .whitespaces))
            test = ""; testPassword = ""; testResult = nil
        } catch { self.error = error.localizedDescription }
    }

    private func check(_ w: Paper) async {
        testResult = "Checking…"
        let typed = test, pass = testPassword
        do {
            var key: Data
            if let raw = PaperWalletCodec.rawKey(typed) { key = raw }
            else if PaperWalletCodec.isEncrypted(typed) { key = try await Task.detached(priority: .userInitiated) { try PaperWalletCodec.decrypt(typed, password: pass) }.value }
            else { throw AppFailure("That isn’t a 64-character key or a protected key.") }
            defer { key.resetBytes(in: 0..<key.count) }
            let address = try await NativeCore.shared.address(master: key, index: 0)
            testResult = address == w.address ? "✓ Matches this paper wallet. Safe to load." : "✗ Doesn’t match. Check the paper for a typo before loading anything."
        } catch { testResult = error.localizedDescription }
        testPassword = ""
    }

    private func erase() { paper = nil; test = ""; testPassword = ""; testResult = nil; password = ""; again = "" }

    private func printPaper(_ w: Paper) {
        GiftCardPrinting.print(FoldSheet(fold: "fold here · keep the private half hidden") {
            HStack(spacing: 10) {
                Image("NOIDCoin").resizable().frame(width: 40, height: 40)
                Text("PARANO1D PAPER WALLET").font(.system(size: 16, weight: .black))
                if !w.label.isEmpty { Text(w.label).font(.system(size: 11)) }
            }
            PrintQR(text: w.address, size: 130)
            Text(w.address).font(.system(size: 8, design: .monospaced))
            Text("PUBLIC: load and check. Send NOID to this address any time. Check the balance at parano1dworld.com or any NOID explorer.").font(.system(size: 10)).frame(maxWidth: 400)
        } inside: {
            PrintQR(text: w.secret, size: 130)
            Text(w.secret).font(.system(size: 10, weight: .semibold, design: .monospaced)).frame(maxWidth: 420).padding(8)
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.black, lineWidth: 2))
            Text(w.protected
                 ? "PRIVATE · PASSWORD-PROTECTED. You need this code and your password to spend. Use Claim in the Parano1d app or on parano1dworld.com to move the NOID into your wallet."
                 : "PRIVATE. Anyone with this code can spend everything. Use Claim in the Parano1d app or on parano1dworld.com to move the NOID into your wallet.")
                .font(.system(size: 10)).frame(maxWidth: 400)
        }, name: "Parano1d paper wallet")
    }
}

// MARK: Claim

private struct ClaimEntryView: View {
    @State private var open = false
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Move a gift card or paper wallet into this wallet.")
                .font(Theme.subheadline).foregroundStyle(Theme.secondary)
            Button { open = true } label: { Label("Claim a gift card or paper wallet", systemImage: "arrow.down.to.line") }
                .buttonStyle(MintButtonStyle()).accessibilityIdentifier("giftcards.claim")
            Text("Gift card or paper wallet code only, never your own key.")
                .font(Theme.caption).foregroundStyle(Theme.secondary)
        }
        .sheet(isPresented: $open) { GiftCardClaimView() }
    }
}

/// An address with its first and last eight characters highlighted, for checking at a glance.
struct AddressEnds: View {
    let address: String
    var body: some View {
        let head = String(address.prefix(8)), tail = String(address.suffix(8))
        let middle = address.count > 16 ? String(address.dropFirst(8).dropLast(8)) : ""
        (Text(head).foregroundColor(Theme.mint).bold() + Text(middle).foregroundColor(Theme.secondary) + Text(tail).foregroundColor(Theme.mint).bold())
            .font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
            .accessibilityLabel("Address \(address)")
    }
}
