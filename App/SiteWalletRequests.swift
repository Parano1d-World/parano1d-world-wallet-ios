import SwiftUI

/// Trades and NFT actions that a connected website (through Wallet Link) asks this wallet to approve, the same way MetaMask
/// works with Uniswap. The site never sees a key: it sends a request in one of the exact shapes below (swaps and transfers; NFT buying, selling and listing are refused), this app prepares
/// the transaction itself, the native engine checks the prepared plan does exactly what the request says, the
/// person reviews it and approves with Face ID or the app code, and the site gets back only the transaction id.
@MainActor enum SiteTrades {
    /// Per-site switch. Off until the person turns it on for that site.
    private static func key(_ origin: String) -> String { "siteTrades." + origin }
    static func allowed(_ origin: String) -> Bool { UserDefaults.standard.bool(forKey: key(origin)) }
    static func set(_ on: Bool, for origin: String) {
        if on { UserDefaults.standard.set(true, forKey: key(origin)) } else { UserDefaults.standard.removeObject(forKey: key(origin)) }
    }

    private static func isBool(_ n: NSNumber) -> Bool { CFGetTypeID(n) == CFBooleanGetTypeID() }
    private static func digits(_ v: Any?) -> String? {
        if let s = v as? String { return s }
        if let n = v as? NSNumber, !isBool(n), n.doubleValue == n.doubleValue.rounded(), n.doubleValue >= 0 { return n.stringValue }
        return nil
    }
    static func h64(_ v: Any?) -> Bool { (v as? String).map { $0.count == 64 && $0.allSatisfy { "0123456789abcdef".contains($0) } } ?? false }
    static func uint(_ v: Any?) -> Bool {
        guard let s = digits(v), (1...20).contains(s.count), s.first != "0", s.allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
        return true
    }
    static func serial(_ v: Any?) -> Bool {
        guard let s = digits(v) else { return false }
        return (1...12).contains(s.count) && s.allSatisfy { $0.isASCII && $0.isNumber }
    }
    static func height(_ v: Any?) -> Bool {
        guard let n = v as? NSNumber, !isBool(n), n.doubleValue == n.doubleValue.rounded() else { return false }
        return n.doubleValue > 0 && n.doubleValue <= 9_007_199_254_740_991
    }
    static func address(_ v: Any?) -> Bool { (v as? String).map(AddressValidator.valid) ?? false }
    static func bool(_ v: Any?) -> Bool { (v as? NSNumber).map(isBool) ?? false }
    static func bps(_ v: Any?) -> Bool {
        guard let n = v as? NSNumber, !isBool(n), n.doubleValue == n.doubleValue.rounded() else { return false }
        return (0...5000).contains(n.intValue)
    }
    /// The request shapes sites may send (the same rules as the Chrome extension). Every field is checked;
    /// unknown fields are refused. Creating tokens or collections and minting are not offered.
    /// Price protection a site may ask for: the same 0.5 %, 1 % and 3 % the app's own swap card offers.
    static func protection(_ v: Any?) -> Bool {
        guard let n = v as? NSNumber, !isBool(n), n.doubleValue == n.doubleValue.rounded() else { return false }
        return TokenSwap.protectionOK(n.intValue)
    }
    static func spec(_ action: String, _ r: [String: Any] = [:]) -> [String: (Any?) -> Bool]? {
        switch action {
        // Owner, 8 Dec: the DEX trades on the website and this app only confirms, so a site may ask for a swap
        // ("trade"). The app rebuilds and quotes it on this phone (with other people's pending swaps), shows its
        // own review and needs a fresh unlock. NFT buying, selling and listing stay refused (owner, 29 Nov).
        case "trade":
            if r["minimum_output"] != nil || r["valid_until"] != nil {
                return ["asset_id": h64, "buy": bool, "gross_input": uint, "minimum_output": uint, "valid_until": height]
            }
            return ["asset_id": h64, "buy": bool, "gross_input": uint, "slippage_bps": protection]
        case "transfer_token": return ["asset_id": h64, "units": uint, "recipient": address]
        case "transfer_nft": return ["collection_id": h64, "serial": serial, "recipient": address]
        // Build 122 (website handoff 20 Dec): the names page may ask to burn a name NFT the wallet holds. Only the
        // current Parano1d Names collection and the two retired names collections; every other burn is refused.
        case "burn_nft": return ["collection_id": { h64($0) && NameBurn.burnable(collection: $0 as? String ?? "") }, "serial": serial]
        default: return nil
        }
    }
    /// A clean copy of the site's request, or nil if it isn't exactly one of the allowed shapes.
    /// Build 89/287 (staking handoff, 13 Dec): a website's ONE lock request. This wallet's signing engine can't review a
    /// lock plan yet, so it is refused with a plain message and nothing is signed.
    static func isStakeLock(_ raw: Any?) -> Bool { (raw as? [String: Any])?["action"] as? String == "lock_token" }
    static let stakingOff = "This wallet does not offer staking yet. Nothing was signed."
    static func clean(_ raw: Any?) -> [String: Any]? {
        guard let r = raw as? [String: Any], let action = r["action"] as? String, let spec = spec(action, r) else { return nil }
        guard r.keys.allSatisfy({ $0 == "action" || spec[$0] != nil }) else { return nil }
        var out: [String: Any] = ["action": action]
        for (field, ok) in spec {
            guard let value = r[field], !(value is NSNull) else {
                return nil
            }
            guard ok(value) else { return nil }
            // Numbers the engine expects as strings are passed as strings.
            if ["units", "serial", "gross_input", "minimum_output", "maximum_ask_micronoid", "ask_micronoid"].contains(field), let s = digits(value) { out[field] = s }
            else { out[field] = value }
        }
        return out
    }
}

/// Build 114 (owner, 17 Dec, No1d Swap): a site or desktop app may ask for a plain NOID payment,
/// `{ action: "transfer_noid", recipient: "o1…", amount_micronoid: "…" }`, nothing else. It opens this app's own
/// Send review with that recipient and amount locked; the wallet picks the fee and coins. Off per site until the
/// person allows it, either in Connected sites or when the first request asks (build 119, "ask in the moment").
@MainActor enum SitePayments {
    private static func key(_ origin: String) -> String { "sitePayments." + origin }
    static func allowed(_ origin: String) -> Bool { UserDefaults.standard.bool(forKey: key(origin)) }
    static func set(_ on: Bool, for origin: String) {
        if on { UserDefaults.standard.set(true, forKey: key(origin)) } else { UserDefaults.standard.removeObject(forKey: key(origin)) }
    }
    static let off = "Payment requests from this site are switched off in this wallet (Settings → Security → Connected sites)."
    static func isPayment(_ raw: Any?) -> Bool { (raw as? [String: Any])?["action"] as? String == "transfer_noid" }
    /// Exactly the three fields; amount a whole number of micro-NOID above 0 (digits only, no leading zero).
    static func parse(_ raw: Any?) -> (recipient: String, micro: String)? {
        guard let r = raw as? [String: Any], Set(r.keys) == ["action", "recipient", "amount_micronoid"],
              r["action"] as? String == "transfer_noid",
              let to = r["recipient"] as? String, AddressValidator.valid(to),
              let micro = r["amount_micronoid"] as? String, (1...20).contains(micro.count), micro.first != "0",
              micro.allSatisfy({ $0.isASCII && $0.isNumber }), let n = UInt64(micro), n > 0 else { return nil }
        return (to, micro)
    }
}

/// Per-site "Payment requests" switch, shown for each linked site under the trade switch.
struct SitePaymentsToggle: View {
    let origin: String
    @EnvironmentObject private var wallet: WalletState
    @State private var on = false
    @State private var confirm = false
    var body: some View {
        Toggle(isOn: Binding(get: { on }, set: { value in if value { confirm = true } else { on = false; SitePayments.set(false, for: origin) } })) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Payment requests from this site")
                Text("Off until you allow it here or when the site first asks. When on, the site can ask this wallet to send NOID. You see the full address, amount and fee in the app and approve with Face ID or your app code.")
                    .font(Theme.caption).foregroundStyle(Theme.secondary)
            }
        }
        .disabled(wallet.localWallet?.recoveryVerified != true)
        .onAppear { on = SitePayments.allowed(origin) }
        .confirmationDialog(L10n.f("Allow payment requests from %@?", WalletLinkProtocol.displayName(origin)), isPresented: $confirm, titleVisibility: .visible) {
            Button("Allow payment requests") { on = true; SitePayments.set(true, for: origin) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Each request still opens this app's own Send review. Disconnecting the site turns this off.")
        }
    }
}

/// One request from a site, waiting for the person's decision. Finishes exactly once.
@MainActor final class SiteNativeRequest: Identifiable {
    let id = UUID()
    let origin: String
    let request: [String: Any]
    private var reply: ((String?) -> Void)?
    init(origin: String, request: [String: Any], reply: @escaping (String?) -> Void) {
        self.origin = origin; self.request = request; self.reply = reply
    }
    /// The submitted transaction id, or nil when the person rejected or closed the review.
    func finish(_ txid: String?) { let r = reply; reply = nil; r?(txid) }
}

/// The single place a pending site request waits for the screen showing that site.
@MainActor final class SiteRequestCenter: ObservableObject {
    static let shared = SiteRequestCenter()
    @Published var pending: SiteNativeRequest?
    /// Balance source for `balanceState`, set by the screen that shows the site.
    weak var node: DeviceNode?
}

/// Review sheet for a site's request: who is asking, then the app's own checked review.
struct SiteNativeReview: View {
    let item: SiteNativeRequest
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: WalletLinkProtocol.appName(item.origin) == nil ? "globe" : "desktopcomputer").foregroundStyle(Theme.mint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(WalletLinkProtocol.displayName(item.origin)).font(Theme.headline)
                    Text("asks you to approve this. Checked by this wallet, not by the site. Close to reject.")
                        .font(Theme.caption).foregroundStyle(Theme.secondary)
                    if WalletLinkProtocol.appName(item.origin) != nil {
                        Text("A desktop app: its name isn't checked by a browser.").font(Theme.caption).foregroundStyle(.orange)
                    }
                }
                Spacer()
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            .background(Theme.panel)
            // Build 114: a plain NOID payment opens this app's own Send review, recipient and amount locked.
            if let pay = SitePayments.parse(item.request) {
                NavigationStack {
                    SendView(initialRecipient: pay.recipient, initialAmount: Amounts.format(pay.micro) ?? "", returnsHome: false,
                             fixedAmount: true, onSent: { txid in item.finish(txid) }, fixedRecipient: true)
                }
            } else {
                OperationReview(request: item.request, onSubmitted: { txid in
                    if item.request["action"] as? String == "burn_nft" {
                        let serial = item.request["serial"] as? String ?? ""
                        Task { @MainActor in NameBurn.remember(txid: txid, name: nil, serial: serial) }
                    }
                    item.finish(txid)
                }, siteOrigin: item.origin)
            }
        }
        .onDisappear { item.finish(nil) }
    }
}

/// Per-site "Trade approvals" switch, shown for each linked site.
struct SiteTradesToggle: View {
    let origin: String
    @EnvironmentObject private var wallet: WalletState
    @State private var on = false
    @State private var confirm = false
    var body: some View {
        Toggle(isOn: Binding(get: { on }, set: { value in if value { confirm = true } else { on = false; SiteTrades.set(false, for: origin) } })) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Trade approvals from this site")
                Text("Off by default. When on, the site can ask this wallet to approve trades and NFT actions. You review each one in the app and approve with Face ID or your app code; the site never sees your key.")
                    .font(Theme.caption).foregroundStyle(Theme.secondary)
            }
        }
        .disabled(wallet.localWallet?.recoveryVerified != true)
        .onAppear { on = SiteTrades.allowed(origin) }
        .confirmationDialog("Allow trade approvals from \(URL(string: origin)?.host ?? origin)?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Allow trade approvals") { on = true; SiteTrades.set(true, for: origin) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Only for testing with a small wallet. Each request still opens this app's own review. Disconnecting the site turns this off.")
        }
    }
}

/// Build 89/287 (ONE staking; owner 13 Dec: approvals only, no staking screen on the phone). A website asks to lock
/// tokens: `{ action: "lock_token", asset_id, units, unlock_height }`, nothing else. The phone plans it itself as a
/// transfer to this wallet's own address whose first output is locked until that block, checks the plan's bytes are
/// exactly that lock before signing (Native `verify_lock`), and the site gets only the transaction id.
struct SiteStake: Equatable {
    static let marker = "lock_unlock_height"
    /// Build 90/288 (owner, 13 Dec 13:15): the App Store edition refuses stake requests until a real stake has passed
    /// on a phone with the test edition, the same hold as the Android Play edition.
    static let approvalsOn = true
    static let oneAsset = "d39e112bd3b6fb5bc3d26e9a32676a888850d11de25c8390cd8b5a18e7de4eb8"
    /// The longest published lock (90 days at 2,880 blocks a day) plus the website's margin.
    static let maxBlocks: UInt64 = 90 * 2880 + 64
    let asset: String
    let units: String
    let unlockHeight: UInt64

    static func parse(_ raw: Any?) -> SiteStake? {
        guard let r = raw as? [String: Any], r["action"] as? String == "lock_token",
              Set(r.keys) == ["action", "asset_id", "units", "unlock_height"],
              let asset = r["asset_id"] as? String, asset.count == 64, asset.allSatisfy({ "0123456789abcdef".contains($0) }),
              let units = r["units"] as? String, (1...20).contains(units.count), units.allSatisfy({ $0.isASCII && $0.isNumber }),
              !(units.count > 1 && units.hasPrefix("0")), let amount = UInt64(units), amount > 0,
              let n = r["unlock_height"] as? NSNumber, let h = UInt64(n.stringValue), h > 0, h < (1 << 53) else { return nil }
        return SiteStake(asset: asset, units: units, unlockHeight: h)
    }
    /// The planner's request: a transfer of these units to this wallet's own address, marked with the unlock block.
    func request(owner: String) -> [String: Any] {
        ["action": "transfer_token", "asset_id": asset, "units": units, "recipient": owner, Self.marker: unlockHeight]
    }
    /// A stake carried through the review (`request(owner:)`), or nil for anything else.
    static func from(_ request: [String: Any]) -> SiteStake? {
        guard request["action"] as? String == "transfer_token", let asset = request["asset_id"] as? String,
              let units = request["units"] as? String,
              let h = (request[marker] as? UInt64) ?? (request[marker] as? NSNumber).flatMap({ UInt64($0.stringValue) }) else { return nil }
        return SiteStake(asset: asset, units: units, unlockHeight: h)
    }
    /// The terms the signer checks the plan against.
    var terms: [String: Any] { ["asset_id": asset, "units": units, "unlock_height": unlockHeight] }
    /// After the block the transaction goes into (verified tip + 1), and no further than the longest lock.
    static func inRange(_ h: UInt64, tip: UInt64) -> Bool {
        let candidate = tip &+ 1
        return candidate > tip && h > candidate && h <= candidate &+ maxBlocks
    }
    /// Build 98/295: what the history keeps for a stake, so its card can show the lock and the bar to the unlock block.
    func historyFields(site: String?) -> [String: String] {
        var out = ["stake_asset": asset, "stake_units": units, "stake_unlock": String(unlockHeight)]
        if let site { out["site_origin"] = site }
        return out
    }
    func amountLabel(name: String?) -> String {
        guard let name else { return amountLabel }
        return (Amounts.format(units) ?? units) + " " + name
    }
    var amountLabel: String {
        let shown = Amounts.format(units) ?? units
        return asset == Self.oneAsset ? shown + " ONE" : L10n.f("%@ of token %@", shown, String(asset.prefix(6)) + "…")
    }
    func blockLabel(tip: UInt64?) -> String {
        let block = unlockHeight.formatted(.number)
        guard let tip, unlockHeight > tip else { return block }
        let date = Date().addingTimeInterval(Double(min(unlockHeight - tip, 10_000_000)) * 30).formatted(date: .abbreviated, time: .omitted)
        return L10n.f("%@ · about %@", block, date)
    }
}

/// The stake's terms at the top of the review, in the website's wording.
struct StakeReviewRows: View {
    let stake: SiteStake
    let tip: UInt64?
    @Binding var understood: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Stake ONE (lock tokens)").font(.title3.bold())
            LabeledContent("Lock", value: stake.amountLabel)
            LabeledContent("Unlocks at block", value: stake.blockLabel(tip: tip))
            LabeledContent("Stays at", value: L10n.t("your own address"))
            LabeledContent("Early unlock", value: L10n.t("not possible"))
            Label("A website asked for this. The tokens stay in your wallet but can't be sent or traded until that block.", systemImage: "lock.fill")
                .font(Theme.caption.weight(.semibold)).foregroundStyle(.orange)
            // Build 90/288: the same acknowledgement as the Android wallet, before the approve button turns on.
            Toggle(isOn: $understood) {
                Text(L10n.f("I understand these tokens can't be sent or traded until block %@", stake.unlockHeight.formatted(.number))).font(Theme.subheadline)
            }.tint(Theme.mint).accessibilityIdentifier("stake.understood")
        }
        .padding(14).themedCard(14)
    }
}

/// Build 85: transfers a website asks for (tokens or an NFT leaving the wallet) always get a warning and one extra step.
enum SiteTransferCheck {
    static func applies(_ request: [String: Any]) -> Bool { ["transfer_token", "transfer_nft"].contains(request["action"] as? String ?? "") }
    /// Build 103/300 (owner 15 Dec: "I had to enter last 4 of my wallet address… is that really needed?"): moving
    /// tokens to this same wallet can't send them anywhere, so the type-the-last-4 step is skipped. The review still shows it.
    static func toSelf(_ request: [String: Any], owner: String) -> Bool {
        guard let to = request["recipient"] as? String, !owner.isEmpty else { return false }
        return to == owner
    }
    static func recipientTail(_ request: [String: Any]) -> String? {
        guard applies(request), let to = request["recipient"] as? String, to.count >= 8 else { return nil }
        return String(to.suffix(4))
    }
}

/// Build 85: a site may name the least it will accept for a swap. If that is far under this phone's own quote, the
/// swap could be pushed to a bad price after signing, so it is refused.
enum SiteTradeGuard {
    /// Refused under 85 % of the quote (the same 15 % cap as price protection); warned under 95 %.
    static let floor = 0.85, warnFloor = 0.95
    static func minimumTooLow(request: [String: Any], review: [String: Any]?, floor: Double = SiteTradeGuard.floor) -> Bool {
        guard request["action"] as? String == "trade", let raw = request["minimum_output"] else { return false }
        let minimum = (raw as? String).flatMap(Double.init) ?? (raw as? NSNumber)?.doubleValue
        guard let minimum, let quoted = (review?["quoted_output"] as? String).flatMap(Double.init), quoted > 0 else { return false }
        return minimum < quoted * floor
    }
}
