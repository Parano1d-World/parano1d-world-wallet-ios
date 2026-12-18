import Foundation
import CryptoKit
import StoreKit

/// Remote trading switch, the phone's second lock (11 Dec 2026).
///
/// The website is the main lock: it refuses trades by region at its edge. This file makes the phone refuse to approve a
/// site's trade in a switched-off country too, so a copy of the site can't get one signed there.
///
/// What it can switch off: approving a trade a website asks for. What it never touches: the balance, sending,
/// receiving, the node, backups and cold signing.
///
/// The rules are one small signed file. The app accepts it only if an Ed25519 key pinned here signed it, it is not
/// older than the one already accepted, and every field has exactly the expected shape. Anything else is ignored and
/// the last good rules (or the built-in lists) stay. An expired file keeps its lists: it never turns trading back on.
///
/// Where the person is comes from the phone itself: the device's region setting and the App Store country. No location
/// permission, no IP lookup, and nothing about it is sent anywhere.
@MainActor enum TradingRules {
    nonisolated static let message = "Trading isn't available in your region right now. Your wallet, sending and receiving still work."
    nonisolated static let source = URL(string: "https://parano1dworld.com/.well-known/p1w-features.json")!
    /// Ed25519 public keys, 64 lowercase hex each: the owner's trading-rules signing key (made 12 Dec 2026 on the
    /// MacBook; its private half never leaves it). With no key pinned only the built-in lists apply and nothing is fetched.
    nonisolated static let pinnedKeys: [String] = ["08ecdfba93da254899c2e45e5b873b71139fe9a764f12a9bd3320cc5eeb1dec2"]
    /// Always off, whatever the file says.
    nonisolated static let alwaysOff: Set<String> = ["CU", "IR", "KP", "SY"]
    /// Off until a signed file says otherwise.
    nonisolated static let builtInOff: Set<String> = ["CN", "DZ", "BD", "EG", "MA", "IQ", "NP", "QA", "TN", "AF"]
    nonisolated static let maxBytes = 8192

    struct Rules: Equatable, Sendable {
        let issued: Date
        let expires: Date
        let globalOn: Bool
        let countries: [String]
        let states: [String]
    }

    // MARK: Checking a file (pure; used by the tests)

    nonisolated private static func stamp(_ value: Any?) -> (String, Date)? {
        guard let text = value as? String, text.utf8.count == 20 else { return nil }
        let shape = Array("dddd-dd-ddTdd:dd:ddZ")
        for (c, want) in zip(text, shape) {
            if want == "d" { guard c.isASCII, c.isNumber else { return nil } } else { guard c == want else { return nil } }
        }
        let format = ISO8601DateFormatter(); format.formatOptions = [.withInternetDateTime]
        guard let date = format.date(from: text) else { return nil }
        return (text, date)
    }
    nonisolated private static func codes(_ value: Any?, limit: Int) -> [String]? {
        guard let raw = value as? [Any], raw.count <= limit else { return nil }
        var out: [String] = []
        for item in raw {
            guard let code = item as? String, code.utf8.count == 2, code.allSatisfy({ $0.isASCII && $0.isUppercase && $0.isLetter }),
                  !out.contains(code) else { return nil }
            out.append(code)
        }
        return out
    }
    nonisolated private static func bytes(hex: String, count: Int) -> Data? {
        guard hex.utf8.count == count * 2, hex.allSatisfy({ "0123456789abcdef".contains($0) }) else { return nil }
        var data = Data(); var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            data.append(byte); index = next
        }
        return data
    }
    /// The exact text that is signed: the file without its signature, keys sorted at every level, no spaces. Every
    /// value is checked to be plain capitals, digits and date punctuation first, so no escaping is ever needed.
    nonisolated static func canonical(issued: String, expires: String, global: String, countries: [String], states: [String]) -> String {
        func list(_ items: [String]) -> String { "[" + items.map { "\"\($0)\"" }.joined(separator: ",") + "]" }
        return "{\"expires\":\"\(expires)\",\"issued\":\"\(issued)\",\"trading\":{\"global\":\"\(global)\",\"off_countries\":\(list(countries)),\"off_us_states\":\(list(states))},\"v\":1}"
    }
    /// The rules in a file, or nil if anything about it is wrong.
    nonisolated static func parse(_ data: Data, keys: [String], now: Date = Date()) -> Rules? {
        guard !keys.isEmpty, data.count <= maxBytes,
              let file = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              Set(file.keys) == ["v", "issued", "expires", "trading", "sig"],
              let version = file["v"] as? NSNumber, CFGetTypeID(version) != CFBooleanGetTypeID(), version.doubleValue == 1,
              let (issuedText, issued) = stamp(file["issued"]), let (expiresText, expires) = stamp(file["expires"]),
              expires > issued, issued <= now.addingTimeInterval(86_400),
              let trading = file["trading"] as? [String: Any], Set(trading.keys) == ["global", "off_countries", "off_us_states"],
              let global = trading["global"] as? String, global == "on" || global == "off",
              let countries = codes(trading["off_countries"], limit: 250), let states = codes(trading["off_us_states"], limit: 60),
              let sigHex = file["sig"] as? String, let signature = bytes(hex: sigHex, count: 64) else { return nil }
        let signed = Data(canonical(issued: issuedText, expires: expiresText, global: global, countries: countries, states: states).utf8)
        for hex in keys {
            guard let raw = bytes(hex: hex, count: 32), let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw) else { continue }
            if key.isValidSignature(signature, for: signed) {
                return Rules(issued: issued, expires: expires, globalOn: global == "on", countries: countries, states: states)
            }
        }
        return nil
    }
    /// A newer file replaces the current one; an older one never does.
    nonisolated static func replaces(_ candidate: Rules, current: Rules?) -> Bool { current.map { candidate.issued >= $0.issued } ?? true }
    /// Is approving a trade off for someone in these countries? (US states can only be told at the website's edge.)
    nonisolated static func off(_ rules: Rules?, countries: Set<String>) -> Bool {
        if !countries.isDisjoint(with: alwaysOff) { return true }
        guard let rules else { return !countries.isDisjoint(with: builtInOff) }
        if !rules.globalOn { return true }
        return !countries.isDisjoint(with: rules.countries)
    }
    /// Which requests the switch covers: opening a trade or a purchase. Never a transfer, and never getting your own
    /// assets back out (cancelling, withdrawing, removing or claiming), so nobody is locked out of what they own.
    nonisolated static func gated(_ request: [String: Any]) -> Bool {
        guard let action = request["action"] as? String else { return true }
        if ["transfer_token", "transfer_nft", "transfer_noid"].contains(action) { return false }
        return !["cancel", "withdraw", "remove", "claim"].contains { action == $0 || action.hasPrefix($0 + "_") }
    }
    nonisolated private static let alpha3 = "ABWAWAFGAFAGOAOAIAAIALAAXALBALANDADAREAEARGARARMAMASMASATAAQATFTFATGAGAUSAUAUTATAZEAZBDIBIBELBEBENBJBESBQBFABFBGDBDBGRBGBHRBHBHSBSBIHBABLMBLBLRBYBLZBZBMUBMBOLBOBRABRBRBBBBRNBNBTNBTBVTBVBWABWCAFCFCANCACCKCCCHECHCHLCLCHNCNCIVCICMRCMCODCDCOGCGCOKCKCOLCOCOMKMCPVCVCRICRCUBCUCUWCWCXRCXCYMKYCYPCYCZECZDEUDEDJIDJDMADMDNKDKDOMDODZADZECUECEGYEGERIERESHEHESPESESTEEETHETFINFIFJIFJFLKFKFRAFRFROFOFSMFMGABGAGBRGBGEOGEGGYGGGHAGHGIBGIGINGNGLPGPGMBGMGNBGWGNQGQGRCGRGRDGDGRLGLGTMGTGUFGFGUMGUGUYGYHKGHKHMDHMHNDHNHRVHRHTIHTHUNHUIDNIDIMNIMINDINIOTIOIRLIEIRNIRIRQIQISLISISRILITAITJAMJMJEYJEJORJOJPNJPKAZKZKENKEKGZKGKHMKHKIRKIKNAKNKORKRKWTKWLAOLALBNLBLBRLRLBYLYLCALCLIELILKALKLSOLSLTULTLUXLULVALVMACMOMAFMFMARMAMCOMCMDAMDMDGMGMDVMVMEXMXMHLMHMKDMKMLIMLMLTMTMMRMMMNEMEMNGMNMNPMPMOZMZMRTMRMSRMSMTQMQMUSMUMWIMWMYSMYMYTYTNAMNANCLNCNERNENFKNFNGANGNICNINIUNUNLDNLNORNONPLNPNRUNRNZLNZOMNOMPAKPKPANPAPCNPNPERPEPHLPHPLWPWPNGPGPOLPLPRIPRPRKKPPRTPTPRYPYPSEPSPYFPFQATQAREUREROURORUSRURWARWSAUSASDNSDSENSNSGPSGSGSGSSHNSHSJMSJSLBSBSLESLSLVSVSMRSMSOMSOSPMPMSRBRSSSDSSSTPSTSURSRSVKSKSVNSISWESESWZSZSXMSXSYCSCSYRSYTCATCTCDTDTGOTGTHATHTJKTJTKLTKTKMTMTLSTLTONTOTTOTTTUNTNTURTRTUVTVTWNTWTZATZUGAUGUKRUAUMIUMURYUYUSAUSUZBUZVATVAVCTVCVENVEVGBVGVIRVIVNMVNVUTVUWLFWFWSMWSYEMYEZAFZAZMBZMZWEZW"
    /// "USA" to "US". The App Store reports three-letter codes.
    nonisolated static func alpha2(_ three: String) -> String? {
        let want = Array(three.uppercased().utf8); guard want.count == 3 else { return nil }
        let table = Array(alpha3.utf8); var i = 0
        while i + 5 <= table.count {
            if table[i] == want[0], table[i + 1] == want[1], table[i + 2] == want[2] { return String(decoding: table[(i + 3)..<(i + 5)], as: UTF8.self) }
            i += 5
        }
        return nil
    }

    // MARK: This phone's copy

    private static let fileKey = "trading.rules.file.v1"
    private static var loaded = false
    private static var rules: Rules?
    private static var lastAttempt: Date?
    private static var relayOffUntil: Date?
    private static var storeCountry: String?
    private static var storeAsked = false
    private static var storeAnswered = false
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil; config.httpShouldSetCookies = false; config.urlCache = nil
        config.timeoutIntervalForRequest = 6; config.timeoutIntervalForResource = 8
        return URLSession(configuration: config)
    }()

    static var current: Rules? {
        if !loaded {
            loaded = true
            // The saved file is checked again every launch, so editing the saved copy gains nothing.
            if let saved = UserDefaults.standard.data(forKey: fileKey) { rules = parse(saved, keys: pinnedKeys, now: .distantFuture) }
        }
        return rules
    }
    @discardableResult static func accept(_ data: Data, keys: [String] = pinnedKeys, now: Date = Date()) -> Bool {
        guard let candidate = parse(data, keys: keys, now: now), replaces(candidate, current: current) else { return false }
        rules = candidate; UserDefaults.standard.set(data, forKey: fileKey)
        return true
    }
    /// The relay said trading is off for this connection. Only ever switches off, and only for a few minutes.
    static func noteRelayOff() { relayOffUntil = Date().addingTimeInterval(600) }

    /// Fetches the signed file, at most once every `every` seconds. It carries no account or device data.
    static func refresh(every: TimeInterval = 3600) async {
        guard !pinnedKeys.isEmpty else { return }
        if let last = lastAttempt, Date().timeIntervalSince(last) < every { return }
        lastAttempt = Date()
        var request = URLRequest(url: source, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 6)
        request.httpShouldHandleCookies = false
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200, response.url?.host == source.host else { return }
        accept(data)
    }
    /// Routine check while the app is open. Skipped in Offline mode and in Parano1d mode (no gateway calls there).
    static func tick(offline: Bool) {
        warm()
        guard !offline, !UserDefaults.standard.bool(forKey: "node.paranoidMode.v1") else { return }
        Task { await refresh(every: 6 * 3600) }
    }
    /// Asks the App Store for its country once, in the background. An approval never waits on it for long.
    static func warm() {
        guard !storeAsked else { return }
        storeAsked = true
        Task { let code = await Storefront.current.flatMap { alpha2($0.countryCode) }; storeCountry = code; storeAnswered = true }
    }
    static func countries() async -> Set<String> {
        var found = Set<String>()
        if let region = Locale.current.region?.identifier, region.utf8.count == 2 { found.insert(region.uppercased()) }
        warm()
        var waited = 0
        while !storeAnswered, waited < 15 { try? await Task.sleep(nanoseconds: 100_000_000); waited += 1 }
        if let storeCountry { found.insert(storeCountry) }
        return found
    }
    /// True when this phone must not approve a website's trade right now.
    static func tradingOff() async -> Bool {
        if let until = relayOffUntil, until > Date() { return true }
        return off(current, countries: await countries())
    }
}
