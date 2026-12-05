import Foundation

/// How long an approved payment can still confirm (build 55/251).
///
/// A Parano1d payment is only valid inside the chain's current 144-block period (about 72 minutes); that is a network
/// rule the app can't change. Online this is checked live. Offline the phone plans from its last verified block, so
/// a payment could be signed for a period that had already ended and then fail (owner's test, 4 Dec). This estimates
/// the time left from how old that verified block is, so such a payment is refused before anything is signed.
enum PaymentWindow {
    static let periodBlocks: UInt64 = 144
    static let blockSeconds: Double = 30
    /// An offline payment needs at least this long left to be worth signing.
    static let minimumOffline: TimeInterval = 10 * 60
    /// The last block a payment planned at `planHeight` can be included in.
    static func lastBlock(planHeight: UInt64) -> UInt64 { (planHeight / periodBlocks) * periodBlocks + periodBlocks }
    /// Estimated seconds until that last block, given when this phone verified `planHeight`. nil when unknown.
    static func secondsLeft(planHeight: UInt64, verifiedAt: Date?, now: Date = Date()) -> TimeInterval? {
        guard let verifiedAt else { return nil }
        let blocksLeft = Double(lastBlock(planHeight: planHeight) - planHeight)
        return blocksLeft * blockSeconds - max(0, now.timeIntervalSince(verifiedAt))
    }
    /// "about 40 min" for messages.
    static func roughly(_ seconds: TimeInterval) -> String { "about \(max(1, Int((seconds / 60).rounded(.down)))) min" }
}
