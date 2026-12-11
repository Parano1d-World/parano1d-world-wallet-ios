import SwiftUI

/// Owner, 8 Dec (16:37–16:48): a large-trade limit for website trade approvals, set by the person.
/// Above it, one extra step after Face ID: the key passphrase when one is set, otherwise typing the amount.
/// A trade is never refused for its size, and a cold phone is never required. Lowering the limit is instant;
/// raising it (or choosing Never) needs a fresh unlock first. Kept in the protected file; no site can read it.
enum TradeLimit: Equatable {
    case amount(UInt64)   // NOID micro-units
    case every
    case never

    static let defaultLimit: TradeLimit = .amount(500_000_000)
    static let quickPicks: [TradeLimit] = [.amount(100_000_000), .amount(500_000_000), .amount(1_000_000_000), .amount(5_000_000_000), .every, .never]

    init?(stored: String) {
        switch stored {
        case "every": self = .every
        case "never": self = .never
        default:
            guard !stored.isEmpty, stored.allSatisfy({ ("0"..."9").contains($0) }), let value = UInt64(stored) else { return nil }
            self = .amount(value)
        }
    }
    var stored: String {
        switch self { case .amount(let v): return String(v); case .every: return "every"; case .never: return "never" }
    }
    /// The lowest value that triggers the extra step; `nil` means never.
    private var threshold: UInt64? {
        switch self { case .amount(let v): return v; case .every: return 0; case .never: return nil }
    }
    /// A trade worth `value` micro-NOID needs the extra step.
    func needsExtraStep(_ value: UInt64) -> Bool {
        guard let threshold else { return false }
        return self == .every || value > threshold
    }
    /// Raising: the new limit lets through something the old one would have stopped.
    static func isRaise(from old: TradeLimit, to new: TradeLimit) -> Bool {
        switch (old.threshold, new.threshold) {
        case (_, nil): return old != .never
        case (nil, _): return false
        case (let a?, let b?): return b > a || (old == .every && new != .every)
        }
    }
    var label: String {
        switch self {
        case .amount(let v): return (Amounts.format(String(v)) ?? String(v)) + " NOID"
        case .every: return L10n.t("Every trade")
        case .never: return L10n.t("Never")
        }
    }
    var shortLabel: String {
        switch self {
        case .amount(let v): return Amounts.format(String(v)) ?? String(v)
        case .every: return L10n.t("Every trade")
        case .never: return L10n.t("Never")
        }
    }
}

enum TradeLimits {
    static let storeKey = "trade.limits.v1"
    static let defaultKey = "*"
    private static func load(_ store: KeyValueStore) -> [String: String] {
        guard let data = store.data(forKey: storeKey),
              let map = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return map
    }
    private static func save(_ map: [String: String], _ store: KeyValueStore) {
        store.set(try? JSONEncoder().encode(map), forKey: storeKey)
    }
    static func defaultLimit(store: KeyValueStore = ProtectedStore.shared) -> TradeLimit {
        load(store)[defaultKey].flatMap(TradeLimit.init(stored:)) ?? .defaultLimit
    }
    static func limit(for origin: String, store: KeyValueStore = ProtectedStore.shared) -> TradeLimit {
        let map = load(store)
        return map[origin].flatMap(TradeLimit.init(stored:)) ?? map[defaultKey].flatMap(TradeLimit.init(stored:)) ?? .defaultLimit
    }
    /// `origin` nil sets the default for sites that have no limit of their own.
    static func set(_ limit: TradeLimit, for origin: String?, store: KeyValueStore = ProtectedStore.shared) {
        var map = load(store); map[origin ?? defaultKey] = limit.stored; save(map, store)
    }
    static func sitesWithOwnLimit(store: KeyValueStore = ProtectedStore.shared) -> [String] {
        load(store).keys.filter { $0 != defaultKey }.sorted()
    }
    /// The trade's size in NOID as this phone checked it: NOID paid when buying, the least NOID received when selling.
    static func value(request: [String: Any], review: [String: Any]?) -> UInt64? {
        guard request["action"] as? String == "trade", let buy = request["buy"] as? Bool else { return nil }
        func number(_ raw: Any?) -> UInt64? {
            if let s = raw as? String { return UInt64(s) }
            if let n = raw as? NSNumber { return n.uint64Value }
            return nil
        }
        if buy { return number(request["gross_input"]) }
        // Build 85: a sale is sized by the most NOID this phone expects it to bring, so a site can't dodge the extra
        // step by naming a tiny "least received" amount.
        return [number(review?["quoted_output"]), number(review?["minimum_output"]), number(request["minimum_output"])].compactMap { $0 }.max()
    }
}

/// Typed confirmation of the amount, for a large trade when no key passphrase is set.
@MainActor enum AmountConfirmation {
    private static var completion: ((Bool) -> Void)?
    private static weak var controller: UIViewController?
    static func request(amount: String, title: String = "Large trade", message: String? = nil, text: Bool = false) async throws {
        guard completion == nil else { throw AppFailure("Authentication is already in progress.") }
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first(where: { $0.activationState == .foregroundActive }),
              var presenter = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController else { throw AppFailure("Return to the app to authenticate.") }
        while let presented = presenter.presentedViewController { presenter = presented }
        guard !presenter.isBeingDismissed else { throw AppFailure("Wait for the current screen to close, then try again.") }
        let ok: Bool = await withCheckedContinuation { continuation in
            completion = { continuation.resume(returning: $0) }
            let host = UIHostingController(rootView: AmountConfirmationView(amount: amount, title: title, message: message, text: text) { finish($0) })
            host.modalPresentationStyle = .pageSheet
            host.isModalInPresentation = true
            host.overrideUserInterfaceStyle = AppApprovalView.interfaceStyle
            controller = host
            presenter.present(host, animated: true)
        }
        guard ok else { throw AppFailure("Authentication cancelled.") }
    }
    private static func finish(_ ok: Bool) {
        let done = completion; completion = nil
        let shown = controller; controller = nil
        if let shown, shown.presentingViewController != nil { shown.dismiss(animated: true) { done?(ok) } } else { done?(ok) }
    }
    /// Matches what the person typed against the amount, ignoring spaces and thousands separators.
    static func matches(_ typed: String, amount: String) -> Bool {
        func norm(_ s: String) -> String { s.filter { !$0.isWhitespace && $0 != "," && $0 != "\u{00A0}" && $0 != "'" } }
        let a = norm(typed), b = norm(amount)
        return !a.isEmpty && a == b
    }
}

struct AmountConfirmationView: View {
    let amount: String
    var title = "Large trade"
    var message: String? = nil
    /// Build 85: letters and digits (a recipient's last characters) instead of an amount.
    var text = false
    let finish: (Bool) -> Void
    @State private var typed = ""
    @FocusState private var focused: Bool
    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                Image(systemName: "shield.lefthalf.filled").font(.system(size: 40)).foregroundStyle(Theme.mint).padding(.top, 28).accessibilityHidden(true)
                Text(L10n.t(title)).font(Theme.editorial(26)).accessibilityAddTraits(.isHeader)
                Text(message ?? L10n.f("This trade is above your limit. Type %@ to confirm.", amount)).font(Theme.subheadline).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
                TextField(amount, text: $typed).keyboardType(text ? .asciiCapable : .decimalPad).textInputAutocapitalization(.never).autocorrectionDisabled().focused($focused).padding(14).themedCard(14)
                Button("Confirm") { if AmountConfirmation.matches(typed, amount: amount) { finish(true) } }
                    .buttonStyle(MintButtonStyle()).disabled(!AmountConfirmation.matches(typed, amount: amount))
                Button("Cancel", role: .cancel) { finish(false) }
            }.padding(.horizontal, 24)
        }.background(AmbientBackground()).onAppear { focused = true }
    }
}

/// The limit line on a site's swap review, with the Change shortcut (owner, 8 Dec 16:45).
struct TradeLimitReviewRow: View {
    let origin: String
    let value: UInt64?
    @State private var limit: TradeLimit = .defaultLimit
    @State private var changing = false
    var onChange: () -> Void = {}
    var body: some View {
        let above = value.map { limit.needsExtraStep($0) } ?? false
        HStack(spacing: 10) {
            Image(systemName: "checkmark.shield").foregroundStyle(above ? Color.orange : Theme.mint).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(above ? L10n.f("Above your %@ limit", limit.shortLabel) : (limit == .never ? L10n.t("No extra check for this site") : L10n.f("Within your %@ limit", limit.shortLabel)))
                    .font(Theme.caption.weight(.semibold))
                Text(above ? L10n.t("One extra step after Face ID") : L10n.t("Face ID approves it")).font(Theme.caption).foregroundStyle(Theme.secondary)
            }
            Spacer()
            Button("Change") { changing = true }.font(Theme.caption.weight(.semibold))
        }
        .padding(12).themedCard(12)
        .onAppear { limit = TradeLimits.limit(for: origin) }
        .sheet(isPresented: $changing, onDismiss: { limit = TradeLimits.limit(for: origin); onChange() }) {
            TradeLimitSheet(origin: origin).presentationDetents([.medium, .large])
        }
    }
}

/// Quick picks and any amount. Lowering is instant; raising needs a fresh unlock.
struct TradeLimitSheet: View {
    /// nil edits the default for new sites.
    let origin: String?
    @EnvironmentObject private var wallet: WalletState
    @Environment(\.dismiss) private var dismiss
    @State private var current: TradeLimit = .defaultLimit
    @State private var custom = ""
    @State private var error: String?
    @State private var saving = false
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                        ForEach(TradeLimit.quickPicks, id: \.stored) { pick in
                            Button { choose(pick) } label: {
                                HStack(spacing: 4) {
                                    if pick == current { Image(systemName: "checkmark").accessibilityHidden(true) }
                                    Text(pick.shortLabel)
                                }.frame(maxWidth: .infinity).padding(.vertical, 10)
                                .background(pick == current ? Theme.mint.opacity(0.18) : Theme.panel, in: RoundedRectangle(cornerRadius: 10))
                            }.buttonStyle(.plain).disabled(saving)
                            .accessibilityAddTraits(pick == current ? .isSelected : [])
                        }
                    }
                    HStack {
                        TextField("Other amount", text: $custom).keyboardType(.decimalPad)
                        Text("NOID").foregroundStyle(Theme.secondary)
                        Button("Set") {
                            guard let micro = Amounts.parse(custom).flatMap({ UInt64($0) }) else { error = "Enter an amount in NOID."; return }
                            choose(.amount(micro))
                        }.disabled(custom.isEmpty || saving)
                    }
                } header: { Text(origin.flatMap { URL(string: $0)?.host } ?? L10n.t("Default for new sites")) } footer: {
                    Text("Trades above this need one extra step after Face ID: your key passphrase, or typing the amount. Lowering is instant. Raising needs Face ID.")
                }
                if let error { Text(L10n.t(error)).foregroundStyle(.orange) }
            }
            .navigationTitle("Extra check above").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
        .onAppear { current = origin.map { TradeLimits.limit(for: $0) } ?? TradeLimits.defaultLimit() }
    }
    private func choose(_ new: TradeLimit) {
        error = nil
        guard new != current else { return }
        if !TradeLimit.isRaise(from: current, to: new) { TradeLimits.set(new, for: origin); current = new; custom = ""; return }
        saving = true
        Task { @MainActor in
            defer { saving = false }
            do {
                _ = try await wallet.requireAuthentication("Raise your large-trade limit", fresh: true)
                TradeLimits.set(new, for: origin); current = new; custom = ""
            } catch { self.error = error.localizedDescription }
        }
    }
}

/// Settings → Security → Trade limits, and the same list in Website sessions.
struct TradeLimitsSettingsView: View {
    @ObservedObject private var walletLink = WalletLinkCenter.shared
    @State private var editing: EditTarget?
    @State private var refresh = UUID()
    struct EditTarget: Identifiable { let origin: String?; var id: String { origin ?? "*" } }
    var body: some View {
        Form {
            Section {
                row(nil)
                ForEach(origins, id: \.self) { row($0) }
            } footer: {
                Text("Every trade a site asks for still needs Face ID. Above the limit, one extra step: your key passphrase, or typing the amount. Large trades are never refused for their size.")
            }.themedRow()
        }
        .id(refresh)
        .modifier(WalletSettingsSurface()).navigationTitle("Trade limits")
        .sheet(item: $editing, onDismiss: { refresh = UUID() }) { target in TradeLimitSheet(origin: target.origin).presentationDetents([.medium, .large]) }
    }
    private var origins: [String] {
        Array(Set(walletLink.sessions.map(\.origin) + TradeLimits.sitesWithOwnLimit())).sorted()
    }
    private func row(_ origin: String?) -> some View {
        Button { editing = EditTarget(origin: origin) } label: {
            HStack {
                Text(origin.flatMap { URL(string: $0)?.host } ?? L10n.t("Default for new sites"))
                Spacer()
                Text((origin.map { TradeLimits.limit(for: $0) } ?? TradeLimits.defaultLimit()).label).foregroundStyle(Theme.secondary)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(Theme.secondary).accessibilityHidden(true)
            }
        }.foregroundStyle(Theme.text)
    }
}
