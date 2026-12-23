import Foundation

/// Build 125 (owner, 20 Dec: "1 & 3"): Split coins and the queued next send.
///
/// A NOID transaction has exactly two outputs (payment and change), so a wallet holding one coin can't start a second
/// payment until the first one's change confirms. Split coins is a payment of half of what's free to this same
/// wallet: afterwards the wallet holds two coins, and a second payment can go out while the first is confirming.
/// It's only ever started by the owner (More > Split coins); nothing splits automatically.
enum CoinSplit {
    static let key = "coins.split.byTx.v1"

    /// Remembers that a signed transfer to this same wallet was a split, so history doesn't call it "Combined coins".
    static func remember(txid: String) {
        var list = UserDefaults.standard.stringArray(forKey: key) ?? []
        let id = txid.lowercased()
        guard !id.isEmpty, !list.contains(id) else { return }
        list.append(id)
        UserDefaults.standard.set(Array(list.suffix(500)), forKey: key)
    }

    static func isSplit(_ txid: String?) -> Bool {
        guard let id = txid?.lowercased(), !id.isEmpty else { return false }
        return (UserDefaults.standard.stringArray(forKey: key) ?? []).contains(id)
    }

    /// Half of what's free to send, in micronoid. Nil when there's too little to make two useful coins (0.02 NOID).
    static func half(ofFree free: UInt64?) -> UInt64? {
        guard let free, free >= 20_000 else { return nil }
        return free / 2
    }
}

/// A payment the owner asked for while every coin was held by a payment that's still confirming. It is never signed
/// on its own: when the coins come back it opens Review, and the owner approves it like any other payment.
struct QueuedSend: Equatable {
    let owner: String
    let to: String
    let amount: String
    let max: Bool
    let since: Date

    /// The planner's answers when every coin is held by a confirming payment (Node/src/payment_plan.rs).
    static func heldError(_ message: String?) -> Bool {
        guard let message else { return false }
        return message.localizedCaseInsensitiveContains("already in a transfer that is confirming")
            || message.localizedCaseInsensitiveContains("Pending authorizations reserve their inputs")
            || message.localizedCaseInsensitiveContains("still using your whole balance")
    }

    /// Whether enough NOID is free again to try planning. `free` is what no pending payment uses (micronoid).
    static func ready(maxSend: Bool, amount: String, free: UInt64?, nothingPending: Bool) -> Bool {
        if nothingPending { return true }
        guard let free, free > 0 else { return false }
        if maxSend { return true }
        guard let want = Amounts.parse(amount).flatMap({ UInt64($0) }) else { return false }
        return free > want
    }

    /// Thirty minutes without the coins coming back cancels the queue (nothing was signed).
    static let limit: TimeInterval = 1800
}

/// Build 130 (tester request via the owner, 22 Dec): an intentional payment to this same wallet, allowed only when
/// Settings > Send screen > "Allow sending to this same wallet" is on. History names it "Sent to yourself".
enum SelfSend {
    static let key = "send.allowSelf.v1"
    static let txKey = "send.selfByTx.v1"
    static func remember(txid: String) {
        var list = UserDefaults.standard.stringArray(forKey: txKey) ?? []
        let id = txid.lowercased()
        guard !id.isEmpty, !list.contains(id) else { return }
        list.append(id)
        UserDefaults.standard.set(Array(list.suffix(500)), forKey: txKey)
    }
    static func isSelf(_ txid: String?) -> Bool {
        guard let id = txid?.lowercased(), !id.isEmpty else { return false }
        return (UserDefaults.standard.stringArray(forKey: txKey) ?? []).contains(id)
    }
}
