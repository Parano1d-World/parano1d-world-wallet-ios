import XCTest
@testable import Paranoid

/// Owner, 8 Dec (16:37–16:45): a large-trade limit the person sets, with one extra step above it and never a refusal
/// for size. Lowering is instant; raising needs a fresh unlock (checked by `isRaise`).
final class TradeLimitTests: XCTestCase {
    private func store() -> UserDefaults {
        let name = "trade-limit-tests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!; d.removePersistentDomain(forName: name); return d
    }
    func testDefaultIsFiveHundredNOIDAndSitesCanHaveTheirOwn() {
        let s = store()
        XCTAssertEqual(TradeLimits.limit(for: "https://parano1dworld.com", store: s), .amount(500_000_000))
        TradeLimits.set(.amount(1_000_000_000), for: nil, store: s)
        XCTAssertEqual(TradeLimits.limit(for: "https://parano1dworld.com", store: s), .amount(1_000_000_000), "a new default applies to sites without their own")
        TradeLimits.set(.every, for: "https://example-dex.com", store: s)
        XCTAssertEqual(TradeLimits.limit(for: "https://example-dex.com", store: s), .every)
        XCTAssertEqual(TradeLimits.sitesWithOwnLimit(store: s), ["https://example-dex.com"])
    }
    func testExtraStepOnlyAboveTheLimitAndNeverWhenOff() {
        XCTAssertFalse(TradeLimit.amount(500_000_000).needsExtraStep(500_000_000))
        XCTAssertTrue(TradeLimit.amount(500_000_000).needsExtraStep(500_000_001))
        XCTAssertTrue(TradeLimit.every.needsExtraStep(1))
        XCTAssertFalse(TradeLimit.never.needsExtraStep(.max))
    }
    func testRaisingIsDetectedSoItNeedsAFreshUnlock() {
        XCTAssertTrue(TradeLimit.isRaise(from: .amount(500), to: .amount(1000)))
        XCTAssertTrue(TradeLimit.isRaise(from: .amount(500), to: .never))
        XCTAssertTrue(TradeLimit.isRaise(from: .every, to: .amount(100)))
        XCTAssertFalse(TradeLimit.isRaise(from: .amount(1000), to: .amount(500)))
        XCTAssertFalse(TradeLimit.isRaise(from: .amount(1000), to: .every))
        XCTAssertFalse(TradeLimit.isRaise(from: .never, to: .amount(100)))
    }
    func testStoredValuesRoundTripAndJunkIsIgnored() {
        for limit in TradeLimit.quickPicks { XCTAssertEqual(TradeLimit(stored: limit.stored), limit) }
        XCTAssertNil(TradeLimit(stored: "-5")); XCTAssertNil(TradeLimit(stored: "")); XCTAssertNil(TradeLimit(stored: "1e9"))
    }
    func testTradeSizeIsNOIDPaidWhenBuyingAndLeastNOIDReceivedWhenSelling() {
        let asset = String(repeating: "ab", count: 32)
        XCTAssertEqual(TradeLimits.value(request: ["action": "trade", "asset_id": asset, "buy": true, "gross_input": "2000000000", "slippage_bps": 100], review: nil), 2_000_000_000)
        XCTAssertEqual(TradeLimits.value(request: ["action": "trade", "asset_id": asset, "buy": false, "gross_input": "40", "slippage_bps": 100], review: ["minimum_output": "750000000"]), 750_000_000)
        XCTAssertNil(TradeLimits.value(request: ["action": "transfer_token"], review: nil))
    }
    @MainActor func testTypedAmountMustMatch() {
        XCTAssertTrue(AmountConfirmation.matches("2,000", amount: "2000"))
        XCTAssertTrue(AmountConfirmation.matches(" 2000.5 ", amount: "2000.5"))
        XCTAssertFalse(AmountConfirmation.matches("200", amount: "2000"))
        XCTAssertFalse(AmountConfirmation.matches("", amount: "2000"))
    }
}
