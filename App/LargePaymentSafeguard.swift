import SwiftUI

/// Build 230: an optional pause before large NOID payments are signed. Off by default. When on, a payment at or above
/// the chosen amount waits 10 seconds after Face ID with a Cancel button, then continues. Cancelling signs nothing.
enum LargePaymentSafeguard {
    static let enabledKey = "send.safeguard.enabled"
    static let thresholdKey = "send.safeguard.threshold"
    static let seconds = 10
    static var enabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }
    /// The threshold in micronoid, or nil when it isn't a positive amount.
    static var thresholdMicronoid: UInt64? {
        let text = UserDefaults.standard.string(forKey: thresholdKey) ?? "1000"
        return Amounts.parse(text).flatMap { UInt64($0) }.flatMap { $0 > 0 ? $0 : nil }
    }
    /// True when this payment (amount plus fee, in micronoid) should pause first.
    static func applies(totalMicronoid: String?) -> Bool {
        guard enabled, let limit = thresholdMicronoid, let total = totalMicronoid.flatMap({ UInt64($0) }) else { return false }
        return total >= limit
    }
}

struct LargePaymentSafeguardSettings: View {
    @AppStorage(LargePaymentSafeguard.enabledKey) private var enabled = false
    @AppStorage(LargePaymentSafeguard.thresholdKey) private var threshold = "1000"
    var body: some View {
        Toggle("Pause before large payments", isOn: $enabled)
        if enabled {
            HStack {
                Text("From")
                TextField("1000", text: $threshold).keyboardType(.decimalPad).multilineTextAlignment(.trailing)
                    .accessibilityLabel("Large payment amount in NOID")
                Text("NOID").foregroundStyle(Theme.secondary)
            }
            if LargePaymentSafeguard.thresholdMicronoid == nil {
                Text("Enter an amount above zero.").font(Theme.caption).foregroundStyle(.orange)
            }
        }
        Text("After Face ID, payments of this size or more wait \(LargePaymentSafeguard.seconds) seconds so you can cancel. Nothing is signed until the wait ends.")
            .font(Theme.caption).foregroundStyle(Theme.secondary)
    }
}

/// Shown during the pause. Cancel stops the payment before signing.
struct LargePaymentHoldView: View {
    let amount: String
    let recipient: String
    let remaining: Int
    let cancel: () -> Void
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "hourglass").font(.system(size: 30)).foregroundStyle(Theme.mint).accessibilityHidden(true)
            Text("Sending in \(remaining) s").font(Theme.headline).monospacedDigit()
            Text("\(amount) NOID to \(String(recipient.prefix(7)))…\(String(recipient.suffix(5)))")
                .font(Theme.subheadline.monospaced()).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
            Button(role: .cancel) { cancel() } label: { Text("Cancel payment").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent).tint(.orange)
            Text("Nothing has been signed yet.").font(Theme.caption).foregroundStyle(Theme.secondary)
        }
        .padding(24).frame(maxWidth: .infinity).background(Theme.panel)
        .accessibilityElement(children: .contain)
        .interactiveDismissDisabled()
        .presentationDetents([.height(300)])
    }
}
