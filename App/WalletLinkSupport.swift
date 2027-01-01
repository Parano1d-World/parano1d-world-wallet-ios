import SwiftUI

// App Store edition (build 77, owner 8 Dec 22:21 "send public", after his phone test): Wallet Link as a generic
// signer. Any website the person links can ask this wallet to approve a request; the wallet rebuilds and checks it
// itself, shows its own review and needs a fresh unlock. The app has no trading screens and no exchange links.

/// A site connection approved for this session (15 minutes).
struct SiteSession: Identifiable {
    let id = UUID()
    let origin: String
    let address: String
    let expires: ContinuousClock.Instant
}

/// Connection state for linked sites. Cleared whenever the wallet locks.
@MainActor final class SiteConnections: ObservableObject {
    static let shared = SiteConnections()
    @Published var sessions: [SiteSession] = []
    @Published var prompt: Prompt?
    struct Prompt: Identifiable { let id = UUID(); let origin: String; let finish: (Bool) -> Void }
    func clear() {
        let pending = prompt; prompt = nil
        sessions.removeAll()
        pending?.finish(false)
    }
}

extension WalletState {
    /// Build 89: the site address question, read and answered from the Wallet Link panel.
    var sitePromptOrigin: String? { SiteConnections.shared.prompt?.origin }
    func answerSitePrompt(_ origin: String, _ yes: Bool) {
        let center = SiteConnections.shared
        guard let prompt = center.prompt, prompt.origin == origin else { return }
        center.prompt = nil; prompt.finish(yes)
    }
    func connected(_ origin: String) -> Bool {
        let now = ContinuousClock().now
        return !locked && !offlineMode && SiteConnections.shared.sessions.contains { $0.origin == origin && $0.address == address && $0.expires > now }
    }
    func disconnect(_ origin: String) {
        let center = SiteConnections.shared
        if let pending = center.prompt, pending.origin == origin { center.prompt = nil; pending.finish(false) }
        center.sessions.removeAll { $0.origin == origin }
    }
    /// Build 154: the person already saw this exact address on the Link screen and pressed Link, so the site's first
    /// question is not asked a second time. Same conditions and same 15 minutes as answering it by hand.
    func allowConnection(_ origin: String) -> Bool {
        guard !locked, !offlineMode, AddressValidator.valid(address), WalletLinkProtocol.originOK(origin),
              localWallet == nil || localWallet?.recoveryVerified == true else { return false }
        if !connected(origin) { SiteConnections.shared.sessions.append(.init(origin: origin, address: address, expires: ContinuousClock().now.advanced(by: .seconds(900)))) }
        return true
    }
    func requestConnection(_ origin: String, finish: @escaping (Bool) -> Void) {
        let center = SiteConnections.shared
        guard !locked, !offlineMode, AddressValidator.valid(address), WalletLinkProtocol.originOK(origin),
              localWallet == nil || localWallet?.recoveryVerified == true, center.prompt == nil else { finish(false); return }
        if connected(origin) { finish(true); return }
        let requestedAddress = address
        var resolved = false
        center.prompt = .init(origin: origin) { [weak self] allowed in
            guard !resolved else { return }
            resolved = true
            guard let self else { finish(false); return }
            if allowed && !self.locked && !self.offlineMode && self.address == requestedAddress {
                center.sessions.append(.init(origin: origin, address: self.address, expires: ContinuousClock().now.advanced(by: .seconds(900))))
                finish(true)
            } else { finish(false) }
        }
    }
}

/// The connection question for a linked site, shown over the whole app.
struct SiteConnectionPromptModifier: ViewModifier {
    @EnvironmentObject private var wallet: WalletState
    @ObservedObject private var center = SiteConnections.shared
    func body(content: Content) -> some View {
        content
            .onChange(of: wallet.locked) { _, locked in if locked { SiteConnections.shared.clear() } }
            // Build 89: a linked site's question shows on the Wallet Link panel instead, above whatever is open.
            .sheet(item: Binding(get: { center.prompt.flatMap { WalletLinkCenter.shared.asking == $0.origin ? nil : $0 } },
                                 set: { center.prompt = $0 })) { prompt in
                VStack(alignment: .leading, spacing: 24) {
                    Text("Connect wallet?").font(.title.bold())
                    Text(prompt.origin).font(Theme.headline).textSelection(.enabled)
                    Text("Share your public address with this site for this session. It can't spend anything: every request it makes opens this app's own review and needs Face ID or your app code.")
                    Text(wallet.address).font(.footnote.monospaced()).textSelection(.enabled)
                    Button("Connect") { center.prompt = nil; prompt.finish(true) }.buttonStyle(ThemedButtonStyle(prominent: true))
                    Button("Cancel", role: .cancel) { center.prompt = nil; prompt.finish(false) }
                }.padding(28).presentationDetents([.medium]).interactiveDismissDisabled()
            }
    }
}

/// Settings › Security › Connected sites: link a site with Wallet Link, see or end links, and trade limits.
struct ConnectedSitesView: View {
    var body: some View {
        Form {
            WalletLinkSettingsSection()
            Section {
                NavigationLink { TradeLimitsSettingsView() } label: { Label("Trade limits", systemImage: "checkmark.shield") }
            } footer: { Text("Requests a site makes above your limit need one extra step after Face ID.") }.themedRow()
        }
        .modifier(WalletSettingsSurface()).navigationTitle("Connected sites")
    }
}

/// Swap request rules (same shapes, same checks as the website expects). No trading screens use them here:
/// they only check and review requests that a linked site sends.
enum TokenSwap {
    static let protections = [50, 100, 300]
    /// Build 85 (owner, 11 Dec: a custom option with a cap, as other wallets have): any price protection from 0.1 % to
    /// 15 % is accepted; above 5 % the review warns.
    static let minProtection = 10, maxProtection = 1500, highProtection = 500
    static func protectionOK(_ bps: Int) -> Bool { (minProtection...maxProtection).contains(bps) }
    /// A typed percentage ("7", "2.5", "7,5") as basis points, or nil when it isn't between 0.1 and 15.
    static func customProtection(_ text: String) -> Int? {
        let t = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".").replacingOccurrences(of: "%", with: "")
        guard t.range(of: "^[0-9]{1,2}(\\.[0-9]{1,2})?$", options: .regularExpression) != nil, let value = Double(t) else { return nil }
        let bps = Int((value * 100).rounded())
        return protectionOK(bps) ? bps : nil
    }
    /// Receipt fields for a swap (owner 8 Dec): buy or sell, NOID paid or received, tokens received or paid, as quoted
    /// on this phone, and the website that asked. Empty for anything that isn't a swap.
    static func receipt(request: [String: Any], review: [String: Any]?, site: String?) -> [String: String] {
        guard request["action"] as? String == "trade", let buy = request["buy"] as? Bool else { return [:] }
        func text(_ v: Any?) -> String? { (v as? String) ?? (v as? NSNumber).map { $0.stringValue } }
        let gross = text(request["gross_input"]), quoted = text(review?["quoted_output"])
        var out = ["swap_side": buy ? "buy" : "sell"]
        if let noid = buy ? gross : quoted { out["swap_noid_micronoid"] = noid }
        if let token = buy ? quoted : gross { out["swap_token_units"] = token }
        if let site { out["site_origin"] = site }
        // What "Get a new price" needs if the network refuses this swap: the token, the side and the amount in.
        if let asset = request["asset_id"] as? String, let gross { out["swap_asset"] = asset; out["swap_gross_input"] = gross }
        out["swap_slippage_bps"] = String((request["slippage_bps"] as? NSNumber)?.intValue ?? 100)
        return out
    }
    /// A fresh swap request for a refused swap (owner 8 Dec): same token, side and amount, with price protection
    /// (a set minimum from the old request has expired). It goes through the full review and Face ID again.
    static func retryRequest(_ row: [String: Any]) -> [String: Any]? {
        guard row["local_kind"] as? String == "Swap", let side = row["swap_side"] as? String, let asset = row["swap_asset"] as? String,
              let gross = row["swap_gross_input"] as? String else { return nil }
        let bps = Int(row["swap_slippage_bps"] as? String ?? "") ?? 100
        return request(asset: asset, buy: side == "buy", raw: gross, slippageBps: protectionOK(bps) ? bps : 100)
    }
    /// Price impact (owner 8 Dec, same rule as the website's DEX): a warning above 5 %, refused above 15 %. Measured
    /// against the market's latest price in this phone's verified data, so a thin pool can't drain anyone by mistake.
    static let impactWarnPercent = 5.0, impactRefusePercent = 15.0
    /// How much worse than the latest market price this quote is, in percent; nil when there is no price to compare.
    static func impactPercent(request: [String: Any], review: [String: Any]?, price: Double?) -> Double? {
        guard request["action"] as? String == "trade", let buy = request["buy"] as? Bool, let price, price > 0, price.isFinite else { return nil }
        let grossRaw: Any? = request["gross_input"]
        let gross = (grossRaw as? String).flatMap(Double.init) ?? (grossRaw as? NSNumber)?.doubleValue
        guard let gross, gross > 0, let quoted = (review?["quoted_output"] as? String).flatMap(Double.init), quoted > 0 else { return nil }
        let ideal = buy ? gross / price : gross * price
        guard ideal.isFinite, ideal > 0 else { return nil }
        return max(0, (1 - quoted / ideal) * 100)
    }
    /// A token whose name copies NOID or Parano1d World. NOID is the chain's own coin, never a token, so any token
    /// using those names is a look-alike.
    static func lookAlikeWarning(name: String?) -> Bool {
        guard let name else { return false }
        let folded = name.lowercased().folding(options: [.diacriticInsensitive, .widthInsensitive], locale: nil)
            .replacingOccurrences(of: "0", with: "o").replacingOccurrences(of: "1", with: "i").replacingOccurrences(of: "l", with: "i")
            .filter { $0.isLetter }
        return folded.contains("noid") || folded.contains("paranoid") || folded.contains("parano1d")
    }
    /// A swap reviewed more than this long ago is quoted again before Face ID (owner 8 Dec 16:37).
    static let recheckAfter: TimeInterval = 15
    static func needsRecheck(preparedAt: Date?, now: Date = Date()) -> Bool {
        guard let preparedAt else { return true }
        return now.timeIntervalSince(preparedAt) > recheckAfter
    }
    static func freshnessText(seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds.rounded(.down)))
        return s < 2 ? "Price checked on this phone just now" : "Price checked on this phone \(s) s ago"
    }
    /// Same terms: the amounts the person sees did not move between two reviews.
    static func sameTerms(_ a: [String: Any]?, _ b: [String: Any]?) -> Bool {
        let keys = ["quoted_output", "minimum_output", "noid_debit_micronoid", "noid_credit_micronoid", "fee_micronoid", "valid_until"]
        guard let a, let b else { return false }
        return keys.allSatisfy { String(describing: a[$0] ?? "-") == String(describing: b[$0] ?? "-") }
    }
    static func request(asset: String, buy: Bool, raw: String, slippageBps: Int) -> [String: Any]? {
        guard asset.count == 64, asset.allSatisfy(\.isHexDigit), let value = UInt64(raw), value > 0,
              protectionOK(slippageBps) else { return nil }
        return ["action": "trade", "asset_id": asset, "buy": buy, "gross_input": String(value), "slippage_bps": slippageBps]
    }
    /// Limit order: the least the swap may return at `price` NOID per whole token. Buying, NOID in
    /// divided by the price (rounded up, so the price is never worse); selling, tokens in times the price (rounded up).
    static func limitMinimum(buy: Bool, raw: String, price: String) -> String? {
        guard let amount = UInt64(raw), amount > 0, let parsed = Amounts.parse(price), let micro = UInt64(parsed), micro > 0 else { return nil }
        let million = Decimal(1_000_000)
        var exact = buy ? Decimal(amount) * million / Decimal(micro) : Decimal(amount) * Decimal(micro) / million
        var rounded = Decimal()
        NSDecimalRound(&rounded, &exact, 0, .up)
        guard rounded >= 1, rounded < Decimal(UInt64.max) else { return nil }
        return NSDecimalNumber(decimal: rounded).stringValue
    }
    /// A limit order is the chain's own trade with a fixed minimum output and the longest expiry the app can state
    /// safely: 20 blocks past the block this phone last verified (the chain allows 30 past the next block).
    static func limitRequest(asset: String, buy: Bool, raw: String, price: String, verifiedHeight: UInt64?) -> [String: Any]? {
        guard asset.count == 64, asset.allSatisfy(\.isHexDigit), let value = UInt64(raw), value > 0, let height = verifiedHeight,
              let minimum = limitMinimum(buy: buy, raw: raw, price: price) else { return nil }
        return ["action": "trade", "asset_id": asset, "buy": buy, "gross_input": String(value), "minimum_output": minimum, "valid_until": height + 20]
    }
    static func covers(held: String?, raw: String?) -> Bool {
        guard let have = held.flatMap({ UInt64($0) }), let want = raw.flatMap({ UInt64($0) }), want > 0 else { return false }
        return want <= have
    }
}
/// Build 97/294 (owner 14 Dec): when a new block arrives between the review and signing, the phone plans again on its
/// new verified tip. It may sign the new plan only if everything the person approved is the same and the fee is no higher.
enum ReviewRefresh {
    /// The node's answer when the reviewed parent is no longer this phone's verified tip.
    static func tipMoved(_ error: Error) -> Bool {
        error.localizedDescription.contains("not the device's verified tip")
    }
    /// Fields that follow the block the plan was made on, not the terms: the parent, its state, the transaction id and
    /// candidate height, the validity window, and how many coins and outputs the planner picked.
    static let blockBound: Set<String> = ["parent_hash", "state_root", "txid", "candidate_height", "valid_until", "input_count", "output_count"]
    static func sameApprovedTerms(_ approved: [String: Any]?, _ fresh: [String: Any]?) -> Bool {
        guard let approved, let fresh,
              let oldFee = UInt64(approved["fee_micronoid"] as? String ?? ""), let newFee = UInt64(fresh["fee_micronoid"] as? String ?? ""),
              let oldDebit = UInt64(approved["noid_debit_micronoid"] as? String ?? ""), let newDebit = UInt64(fresh["noid_debit_micronoid"] as? String ?? ""),
              newFee <= oldFee, oldDebit >= oldFee, newDebit >= newFee, oldDebit - oldFee == newDebit - newFee else { return false }
        let skip = blockBound.union(["fee_micronoid", "noid_debit_micronoid"])
        let keys = Set(approved.keys).union(fresh.keys).subtracting(skip)
        return keys.allSatisfy { canonical(approved[$0]) == canonical(fresh[$0]) }
    }
    private static func canonical(_ value: Any?) -> String {
        guard let value, !(value is NSNull) else { return "null" }
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) { return String(decoding: data, as: UTF8.self) }
        return String(describing: value)
    }
}
