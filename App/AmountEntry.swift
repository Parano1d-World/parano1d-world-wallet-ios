import SwiftUI

/// Build 75 (owner, 7 Dec: "more like the normal send screen with a note field below", "needs to match theme color",
/// "always show available amt when sending"). One amount entry for every screen that asks for a NOID amount,
/// laid out like Send's Quick layout. Colours come from the current look (Theme.mint: orange in Parano1d mode).
/// Build 130 (owner, 22 Dec: "entering a sending amount such as 1.045767878 the full amount is not displayed"). Long
/// amounts get a smaller font (and the right-aligned field a wider frame) so every digit stays visible.
enum AmountFont {
    static func size(_ text: String, base: CGFloat) -> CGFloat {
        let count = text.count
        guard count > 7 else { return base }
        return max(16, (base * 7 / CGFloat(count)).rounded(.down) + 4)
    }
    static func width(_ text: String) -> CGFloat { text.count > 6 ? 220 : 135 }
    /// NOID has six decimal places; more can't be sent.
    static func tooManyDecimals(_ text: String) -> Bool {
        guard let dot = text.firstIndex(where: { $0 == "." || $0 == "," }) else { return false }
        return text[text.index(after: dot)...].filter(\.isNumber).count > 6
    }
}

struct AmountEntry: View {
    enum Mode { case pay, receive }
    let mode: Mode
    @Binding var amount: String
    /// Optional note under the amount. Pass nil to hide it.
    var note: Binding<String>? = nil
    var noteLimit: Int = 60
    /// Unit shown beside the amount ("NOID" or "USD").
    var unit: String = "NOID"
    var placeholder: String = "0"
    var accessibility: String = "Amount"
    /// A balance other than this wallet's (the cold wallet's), in micronoid. nil uses this wallet's verified balance.
    var balanceMicro: String? = nil
    /// True for a wallet other than this one: a missing balanceMicro then means "not checked yet", never this wallet's.
    var otherWallet: Bool = false
    /// Receive mode can still show "X NOID available" (gift cards typed in dollars).
    var showsAvailable: Bool = false
    @EnvironmentObject private var wallet: WalletState
    @EnvironmentObject private var node: DeviceNode
    @EnvironmentObject private var quotes: PriceFeed
    @AppStorage("send.lastFee.noid") private var lastNoidFee = ""
    @FocusState private var typing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if unit == "USD" { Text("$").font(Theme.editorial(34)).foregroundStyle(Theme.mint) }
                TextField(L10n.t(placeholder), text: $amount)
                    .font(Theme.editorial(AmountFont.size(amount, base: 38))).foregroundStyle(Theme.mint)
                    .keyboardType(.decimalPad).focused($typing)
                    .accessibilityLabel(L10n.t(accessibility))
                if unit != "USD" {
                    Text(unit).font(Theme.caption.weight(.semibold))
                        .padding(.horizontal, 10).padding(.vertical, 3)
                        .background(Capsule().fill(Theme.mint.opacity(0.18)))
                        .foregroundStyle(Theme.mint)
                }
            }
            if unit == "NOID", let usd = usdEstimate {
                Text("≈ " + wallet.amount(usd)).font(Theme.caption).foregroundStyle(Theme.secondary)
            }
            if mode == .receive && showsAvailable {
                Text(availableLine).font(Theme.caption).foregroundStyle(Theme.secondary).lineLimit(2)
            }
            if mode == .pay {
                Text(availableLine).font(Theme.caption).foregroundStyle(Theme.secondary).lineLimit(2)
                HStack(spacing: 8) {
                    ForEach([25, 50, 75, 100], id: \.self) { percent in
                        Button(percent == 100 ? L10n.t("Max") : "\(percent)%") { set(percent) }
                            .disabled(availableMicro == nil)
                            .frame(maxWidth: .infinity)
                    }
                }.buttonStyle(ThemedButtonStyle()).font(Theme.control)
                if let fee = feeText {
                    HStack { Text("Network fee"); Spacer(); Text("≈ " + fee + " NOID") }
                        .font(Theme.caption).foregroundStyle(Theme.secondary)
                }
            }
            if let note {
                TextField(L10n.t("Note (optional)"), text: note, axis: .vertical)
                    .lineLimit(1...3).textInputAutocapitalization(.sentences)
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.mint.opacity(0.07)))
                    .onChange(of: note.wrappedValue) { _, value in
                        if value.count > noteLimit { note.wrappedValue = String(value.prefix(noteLimit)) }
                    }
            }
        }
    }

    // MARK: - Numbers

    private var availableMicro: UInt64? {
        if otherWallet || balanceMicro != nil { return balanceMicro.flatMap { UInt64($0) } }
        let shown = node.balance(for: wallet.address) ?? node.freshSavedBalance(for: wallet.address).flatMap { Amounts.format($0.micronoid) }
        return shown.flatMap(Amounts.parse).flatMap { UInt64($0) }
    }
    private var availableLine: String {
        guard let raw = availableMicro, let shown = Amounts.format(String(raw)) else { return L10n.t(otherWallet ? "Check the balance to see what's available" : "Waiting for your verified balance") }
        return wallet.amount(shown + " NOID available")
    }
    private var feeMicro: UInt64? {
        guard let value = UInt64(lastNoidFee), value > 0, value <= 100_000 else { return nil }
        return value
    }
    private var feeText: String? { feeMicro.flatMap { Amounts.format(String($0)) } }
    private var usdEstimate: String? {
        guard let raw = Amounts.parse(amount), let display = Amounts.format(raw) else { return nil }
        return quotes.usd(display)
    }
    /// 25/50/75% of what's available; Max is everything minus the estimated fee (the review shows the exact fee).
    private func set(_ percent: Int) {
        guard let available = availableMicro else { return }
        var raw = (available / 100) * UInt64(percent) + (available % 100) * UInt64(percent) / 100
        if percent == 100 { let fee = feeMicro ?? 0; raw = available > fee ? available - fee : 0 }
        amount = Amounts.format(String(raw)) ?? ""
    }
}

/// "X NOID available" on its own, for paying screens whose amount isn't typed (gift card amount chips).
struct AvailableBalanceLine: View {
    @EnvironmentObject private var wallet: WalletState
    @EnvironmentObject private var node: DeviceNode
    var body: some View {
        let shown = node.balance(for: wallet.address) ?? node.freshSavedBalance(for: wallet.address).flatMap { Amounts.format($0.micronoid) }
        Text(shown.map { wallet.amount($0 + " NOID available") } ?? L10n.t("Waiting for your verified balance"))
            .font(Theme.caption).foregroundStyle(Theme.secondary)
    }
}
