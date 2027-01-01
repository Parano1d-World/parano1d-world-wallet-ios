import XCTest
import CryptoKit
import UIKit
@testable import Paranoid

/// Owner, 8 Dec (17:04): one-tap connect, as convenient as possible without loosening anything. "Back to site" only for
/// a page on exactly the linked origin.
final class WalletLinkConvenienceTests: XCTestCase {
    func testReturnPageMustBeOnTheLinkedOrigin() {
        let origin = "https://parano1dworld.com"
        XCTAssertEqual(WalletLinkProtocol.returnPage("https://parano1dworld.com/markets.html", origin: origin)?.absoluteString, "https://parano1dworld.com/markets.html")
        XCTAssertNil(WalletLinkProtocol.returnPage("https://parano1dworld.com.evil.example/x", origin: origin))
        XCTAssertNil(WalletLinkProtocol.returnPage("https://example-dex.com/", origin: origin))
        XCTAssertNil(WalletLinkProtocol.returnPage("http://parano1dworld.com/", origin: origin), "https only")
        XCTAssertNil(WalletLinkProtocol.returnPage("https://user:pw@parano1dworld.com/", origin: origin))
        XCTAssertNil(WalletLinkProtocol.returnPage("https://parano1dworld.com/" + String(repeating: "a", count: 600), origin: origin))
        XCTAssertNil(WalletLinkProtocol.returnPage(42, origin: origin))
        XCTAssertNil(WalletLinkProtocol.returnPage(nil, origin: origin))
    }

    /// Remembered links (owner 8 Dec): one Keychain item that round-trips and clears.
    func testRememberedLinksRoundTripAndClear() {
        WalletLinkStore.clear()
        XCTAssertTrue(WalletLinkStore.load().isEmpty)
        let saved = WalletLinkStore.Saved(sid: "AAECAwQFBgcICQoLDA0ODw", origin: "https://parano1dworld.com", code: "258999", linkedAt: Date(),
                                          lastActivity: Date(), returnURL: nil, s2w: Data(repeating: 1, count: 32), w2s: Data(repeating: 2, count: 32),
                                          sent: 4, seen: 7, cursor: 9)
        WalletLinkStore.save([saved])
        let back = WalletLinkStore.load()
        XCTAssertEqual(back.count, 1); XCTAssertEqual(back.first?.seen, 7); XCTAssertEqual(back.first?.cursor, 9)
        WalletLinkStore.save([])
        XCTAssertTrue(WalletLinkStore.load().isEmpty, "saving nothing clears the item")
        XCTAssertGreaterThanOrEqual(WalletLinkStore.skipAhead, 1_000_000)
    }

    /// Build 89/287 (website handoff 13 Dec, A4): the site's return page carries its plain route.
    func testReturnPageKeepsTheSiteRoute() {
        let origin = "https://parano1dworld.com"
        let hex = String(repeating: "a1", count: 32)
        XCTAssertEqual(WalletLinkProtocol.returnPage("https://parano1dworld.com/#Swap", origin: origin)?.absoluteString, "https://parano1dworld.com/#Swap")
        XCTAssertEqual(WalletLinkProtocol.returnPage("https://parano1dworld.com/#Swap/\(hex)", origin: origin)?.fragment, "Swap/\(hex)")
        XCTAssertNil(WalletLinkProtocol.returnPage("https://evil.example/#Swap", origin: origin))
    }

    /// Build 89/287 (A5): another account ends the link; a link with no approved address yet, or the same one, stays.
    func testAnotherAccountEndsTheLink() {
        XCTAssertTrue(WalletLinkCenter.accountMoved(approved: "o1aaa", current: "o1bbb"))
        XCTAssertTrue(WalletLinkCenter.accountMoved(approved: "o1aaa", current: ""))
        XCTAssertFalse(WalletLinkCenter.accountMoved(approved: "o1aaa", current: "o1aaa"))
        XCTAssertFalse(WalletLinkCenter.accountMoved(approved: nil, current: "o1bbb"))
        XCTAssertFalse(WalletLinkCenter.accountMoved(approved: "", current: "o1bbb"))
    }

    /// Build 89/287 (A5): the approved address is remembered with the link, and links saved before it still load.
    func testRememberedLinkKeepsItsAddress() throws {
        WalletLinkStore.clear()
        var saved = WalletLinkStore.Saved(sid: "AAECAwQFBgcICQoLDA0ODw", origin: "https://parano1dworld.com", code: "258999", linkedAt: Date(),
                                          lastActivity: Date(), returnURL: nil, s2w: Data(repeating: 1, count: 32), w2s: Data(repeating: 2, count: 32),
                                          sent: 4, seen: 7, cursor: 9)
        saved.address = "o1test"
        WalletLinkStore.save([saved])
        XCTAssertEqual(WalletLinkStore.load().first?.address, "o1test")
        WalletLinkStore.clear()
        var old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as! [String: Any]
        old["address"] = nil
        let decoded = try JSONDecoder().decode(WalletLinkStore.Saved.self, from: JSONSerialization.data(withJSONObject: old))
        XCTAssertNil(decoded.address)
    }

    /// Build 89/287 (ONE staking handoff): a lock request is recognised and refused plainly; other requests are not.
    @MainActor func testStakeLockIsRecognisedAndNotATrade() {
        let lock: [String: Any] = ["action": "lock_token", "asset_id": String(repeating: "d3", count: 32), "units": "12500000", "unlock_height": 652433]
        XCTAssertTrue(SiteTrades.isStakeLock(lock))
        XCTAssertFalse(SiteTrades.isStakeLock(["action": "transfer_token"]))
        XCTAssertFalse(SiteTrades.isStakeLock(nil))
        XCTAssertNil(SiteTrades.clean(lock), "never cleaned into something the wallet would sign")
    }

    /// Build 89/287 (ONE staking): a site's lock request is read exactly, planned as a transfer to the wallet's own
    /// address, and its unlock block must be after the next block and within the longest lock.
    func testStakeRequestIsReadExactlyAndStaysAtTheOwnAddress() {
        let asset = SiteStake.oneAsset
        let good: [String: Any] = ["action": "lock_token", "asset_id": asset, "units": "12500000", "unlock_height": 652433]
        let stake = SiteStake.parse(good)
        XCTAssertEqual(stake?.units, "12500000"); XCTAssertEqual(stake?.unlockHeight, 652433)
        var extra = good; extra["recipient"] = "o1someoneelse"
        XCTAssertNil(SiteStake.parse(extra), "no recipient field: a stake stays at the owner's address")
        XCTAssertNil(SiteStake.parse(good.merging(["units": "0"]) { $1 }))
        XCTAssertNil(SiteStake.parse(good.merging(["units": "012"]) { $1 }))
        XCTAssertNil(SiteStake.parse(good.merging(["units": 12500000]) { $1 }))
        XCTAssertNil(SiteStake.parse(good.merging(["asset_id": asset.uppercased()]) { $1 }))
        XCTAssertNil(SiteStake.parse(good.merging(["unlock_height": 0]) { $1 }))
        let request = stake!.request(owner: "o1me")
        XCTAssertEqual(request["recipient"] as? String, "o1me")
        XCTAssertEqual(request["action"] as? String, "transfer_token")
        XCTAssertEqual(SiteStake.from(request), stake)
        XCTAssertNil(SiteStake.from(["action": "transfer_token", "asset_id": asset, "units": "1", "recipient": "o1x"]), "a plain transfer is not a stake")
        XCTAssertFalse(SiteStake.inRange(1001, tip: 1000), "must be after the block it goes into")
        XCTAssertTrue(SiteStake.inRange(1002, tip: 1000))
        XCTAssertTrue(SiteStake.inRange(1001 + SiteStake.maxBlocks, tip: 1000))
        XCTAssertFalse(SiteStake.inRange(1002 + SiteStake.maxBlocks, tip: 1000))
        XCTAssertEqual(stake!.amountLabel, "12.5 ONE")
    }

    /// Build 96 (owner 14 Dec): stake approvals are on in this edition, with the same review and extra step as the test edition.
    func testStakeApprovalSwitchForThisEdition() {
        XCTAssertTrue(SiteStake.approvalsOn)
    }

    /// Build 94/292 (owner 13 Dec): a swap row shows the quote only with "about" while pending, and afterwards only an
    /// amount verified on this phone, or none.
    func testSwapHistoryShowsOnlyAVerifiedAmount() {
        var row: [String: Any] = ["local_kind": "Swap", "swap_side": "buy", "swap_token_units": "558893998", "swap_noid_micronoid": "50000000",
                                  "swap_token_name": "No One", "local_status": "Submitted · settlement not verified"]
        // Build 101/298 (owner: "Quoted can be there but once we know the actual replace it instantly").
        XCTAssertFalse(HistoryRows.summary(row).contains("about"))
        XCTAssertTrue(HistoryRows.summary(row).contains("558.893998 No One (quoted)"))
        row["local_status"] = "Completed · from your verified balance"
        XCTAssertTrue(HistoryRows.summary(row).contains("(quoted)"))
        row["swap_received_units"] = "558890000"
        XCTAssertTrue(HistoryRows.summary(row).contains("558.89"))
        XCTAssertFalse(HistoryRows.summary(row).contains("about"))
        XCTAssertFalse(HistoryRows.summary(row).contains("quoted"))
    }
    /// Build 101/298: a sell shows its NOID payout only once it is proven, never the quote.
    func testSellShowsOnlyTheProvenPayout() {
        var row: [String: Any] = ["local_kind": "Swap", "swap_side": "sell", "swap_gross_input": "230000000", "swap_noid_micronoid": "12000000",
                                  "swap_token_name": "No One", "local_status": "Submitted · settlement not verified"]
        XCTAssertEqual(HistoryRows.swapLine(row), "230 No One → 12 NOID (quoted)")
        row["swap_received_noid"] = "11987654"
        XCTAssertEqual(HistoryRows.swapLine(row), "230 No One → 11.987654 NOID")
        XCTAssertTrue(TradeReceived.keys.contains("swap_received_noid"))
    }
    /// Build 101/298 (owner: "no clicking try again"): passing states are waited out; real refusals still stop.
    func testPassingStatesAreRetried() {
        XCTAssertTrue(NativeCatchUp.behind(AppFailure("Native State is behind the verified parent")))
        XCTAssertTrue(NativeCatchUp.behind(AppFailure("Token data is catching up: block 8 of 10 (peers busy)")))
        XCTAssertTrue(NativeCatchUp.behind(AppFailure("Reviewed parent is not the device's verified tip. Refresh markets and review again")))
        XCTAssertFalse(NativeCatchUp.behind(AppFailure("Insufficient balance")))
        XCTAssertFalse(NativeCatchUp.behind(AppFailure("A stake is a token transfer to this wallet's own address")))
        XCTAssertTrue(NativeCatchUp.message(AppFailure("Token data is catching up: block 8 of 10 (x)")).hasPrefix("Token data is catching up"))
    }
    /// Build 103/300: dollars become an exact NOID amount (6 decimals) at the shown price; NOID is what is signed.
    func testSendInDollars() {
        XCTAssertEqual(SendUSD.noid(dollars: "15", price: Decimal(string: "0.205")!), "73.170732")
        XCTAssertEqual(SendUSD.noid(dollars: "15.5", price: 2), "7.75")
        XCTAssertNil(SendUSD.noid(dollars: "1.234", price: 2))
        XCTAssertNil(SendUSD.noid(dollars: "0", price: 2))
        XCTAssertNil(SendUSD.noid(dollars: "5", price: 0))
        XCTAssertEqual(SendUSD.dollars(noid: "7.75", price: 2), "15.5")
    }
    /// Build 103/300: a token action known only from the payment ledger is named from its own request.
    func testLedgerRowsAreNamed() {
        let me = "o1me", asset = String(repeating: "d", count: 64)
        let stake = HistoryRows.namedFromLedger(["owner": me, "local_kind": "Native asset operation",
            "journal_request": ["action": "transfer_token", "asset_id": asset, "units": "230000000", "recipient": me]])
        XCTAssertEqual(stake["local_kind"] as? String, "Token sent")   // a stake only once its receipt shows the lock
        XCTAssertEqual(stake["local_amount"] as? String, "230000000")
        XCTAssertNil(stake["journal_request"])
        XCTAssertTrue(SiteTransferCheck.toSelf(["action": "transfer_token", "recipient": me], owner: me))
        XCTAssertFalse(SiteTransferCheck.toSelf(["action": "transfer_token", "recipient": "o1other"], owner: me))
        let sent = HistoryRows.namedFromLedger(["owner": me, "local_kind": "Native asset operation",
            "journal_request": ["action": "transfer_token", "asset_id": asset, "units": "5000000", "recipient": "o1other"]])
        XCTAssertEqual(sent["local_kind"] as? String, "Token sent")
        XCTAssertEqual(sent["local_amount"] as? String, "5000000")
        let kept = HistoryRows.namedFromLedger(["owner": me, "local_kind": "Stake", "journal_request": ["action": "transfer_token"]])
        XCTAssertEqual(kept["local_kind"] as? String, "Stake")
        XCTAssertTrue(TradeReceived.keys.contains("stake_unlock"))
    }
    /// Build 104/301: every stake gets a bar; its start is its own block, or the standard period that has begun.
    func testStakeStartForTheBar() {
        XCTAssertEqual(TokenStakesSection.start(unlock: 418_378, tip: 400_000, known: 398_200)?.block, 398_200)
        XCTAssertEqual(TokenStakesSection.start(unlock: 418_378, tip: 400_000, known: nil)?.block, 418_378 - 20_160)
        XCTAssertEqual(TokenStakesSection.start(unlock: 484_618, tip: 400_000, known: nil)?.block, 484_618 - 86_400)
        XCTAssertNil(TokenStakesSection.start(unlock: 418_378, tip: nil, known: nil))
    }
    /// Build 105/302: the reward estimate follows the website's formula and shows nothing when a part is missing.
    /// iOS 107: the Combine coins map reads the plan's coins and folds State sections into at most 256 cells.
    func testCoinSpaceMap() {
        let plan: [String: Any] = ["coins": [
            ["amount": "9990.000000", "slot": NSNumber(value: 5), "segment": NSNumber(value: 9), "state": "used"],
            ["amount": "961.617320", "slot": NSNumber(value: 70_000), "segment": NSNumber(value: 9), "state": "confirming"],
            ["amount": "bad", "slot": NSNumber(value: 1), "segment": NSNumber(value: 0), "state": "used"]]]
        let coins = CoinSpace.coins(plan)
        XCTAssertEqual(coins.count, 2)
        XCTAssertEqual(coins[0].amount, 9990, accuracy: 0.0001)
        XCTAssertEqual(coins[1].state, "confirming")
        XCTAssertEqual(CoinSpace.cells(Array(repeating: 32_768, count: 256), size: 65_536), Array(repeating: 0.5, count: 256))
        XCTAssertEqual(CoinSpace.cells(Array(repeating: 1, count: 512), size: 1).count, 256)
        XCTAssertEqual(CoinSpace.cells([], size: 65_536), [])
        XCTAssertEqual(CoinSpace.cell(forSegment: 9, segments: 256, cells: 256), 9)
        XCTAssertEqual(CoinSpace.cell(forSegment: 511, segments: 512, cells: 256), 255)
        XCTAssertEqual(CoinSpace.percent(5_000), "50%")
        XCTAssertEqual(CoinSpace.percent(37), "0.37%")
        // A coin held by this wallet's own pending transfer shows as confirming even in an older plan.
        let held = CoinSpace.coins(["coins": [["amount": "33.100000", "slot": NSNumber(value: 42), "segment": NSNumber(value: 9), "state": "used"]]], confirming: [42])
        XCTAssertEqual(held.first?.state, "confirming")
        XCTAssertEqual(CoinSpace.sectionsLine(coins), "Your 2 coins are in section 9.")
        XCTAssertTrue(CombineCoinsIcon.isCombine(["local_kind": "NOID transfer", "recipient": "o1a", "owner": "o1a"]))
        XCTAssertFalse(CombineCoinsIcon.isCombine(["local_kind": "NOID transfer", "recipient": "o1b", "owner": "o1a"]))
        XCTAssertFalse(CombineCoinsIcon.isCombine(["local_kind": "Swap", "recipient": "o1a", "owner": "o1a"]))
    }
    /// Build 109: a stake row gets its quantity from the signed request; a buy's amount from the token's total.
    func testStakeQuantityAndTradeTotal() {
        let staked = HistoryRows.namedFromLedger(["txid": "a", "owner": "o1me", "local_kind": "Stake",
            "journal_request": ["action": "transfer_token", "asset_id": "aa", "units": "230000000", "recipient": "o1me"]])
        XCTAssertEqual(staked["stake_units"] as? String, "230000000")
        XCTAssertEqual(staked["stake_asset"] as? String, "aa")
        let other = HistoryRows.namedFromLedger(["txid": "b", "owner": "o1me", "local_kind": "Stake",
            "journal_request": ["action": "transfer_token", "asset_id": "aa", "units": "5", "recipient": "o1you"]])
        XCTAssertNil(other["stake_units"])
        let item = { (units: String) in NativeItem(fields: ["type": "token", "asset_id": "aa", "owner": "o1me", "units": units, "root": units]) }
        let buy: [String: Any] = ["txid": "t", "timestamp": 1_000.0, "swap_prior_units": "100"]
        let stake: [String: Any] = ["txid": "s", "timestamp": 2_000.0, "local_kind": "Stake", "stake_asset": "aa"]
        // 100 held before; bought 586; then staked 230 of it (total unchanged) → 586.
        XCTAssertEqual(TradeReceived.method2b(row: buy, rows: [buy, stake], asset: "aa", owner: "o1me",
                                              items: [item("456"), item("230")], now: 10_000), "586")
        // Too soon after the order: no amount yet.
        XCTAssertNil(TradeReceived.method2b(row: buy, rows: [buy], asset: "aa", owner: "o1me", items: [item("686")], now: 2_000))
        // Another buy of the same token since: ambiguous.
        let second: [String: Any] = ["txid": "u", "timestamp": 3_000.0, "swap_asset": "aa", "local_kind": "Swap"]
        XCTAssertNil(TradeReceived.method2b(row: buy, rows: [buy, second], asset: "aa", owner: "o1me", items: [item("686")], now: 10_000))
    }

    func testStakingEstimate() {
        let e = StakingRewards.estimateMicro(avg: 230_400_000, weight: 36, total: 10_000)!
        XCTAssertEqual(NSDecimalNumber(decimal: e.daily).doubleValue, 829_440, accuracy: 0.5)
        XCTAssertNil(StakingRewards.estimateMicro(avg: nil, weight: 36, total: 10_000))
        XCTAssertNil(StakingRewards.estimateMicro(avg: 230_400_000, weight: 36, total: 0))
        XCTAssertNil(StakingRewards.estimateMicro(avg: 230_400_000, weight: 0, total: 10_000))
        let preview = StakingRewards.estimateMicro(avg: 100, weight: 10, total: 90, preview: true)!
        XCTAssertEqual(NSDecimalNumber(decimal: preview.daily).doubleValue, 10, accuracy: 0.0001)
        XCTAssertTrue(StakingRewards.estimateLine(daily: 819_000, share: Decimal(string: "0.0036")!, avg: 230_400_000).contains("0.36%"))
        XCTAssertEqual(StakingRewards.dailyText(819_000), "≈ 0.819")
        // One "%" only (Android's catch: "0.02%%"), with and without the website's day count, in every language.
        let line = StakingRewards.estimateLine(daily: 819_000, share: Decimal(string: "0.0036")!, avg: 230_400_000)
        XCTAssertTrue(line.contains("0.36% of all locked ONE")); XCTAssertFalse(line.contains("%%"))
        let dated = StakingRewards.estimateLine(daily: 819_000, share: Decimal(string: "0.0036")!, avg: 230_400_000, days: 14)
        XCTAssertTrue(dated.contains("0.36%") && dated.contains("last 14 days")); XCTAssertFalse(dated.contains("%%"))
        for key in ["Estimated ≈ %@ NOID a day · %@% of all locked ONE × the fund's recent average of %@ NOID a day. An estimate, not a promise: the fund decides each payout.",
                    "Estimated ≈ %@ NOID a day · %@% of all locked ONE × the fund's average of %@ NOID a day over the last %@ days. An estimate, not a promise: the fund decides each payout."] {
            for lang in ["en", "es", "zh-Hans", "zh-Hant"] {
                let text = L10n.f(key, lang: lang, "0.819", "0.36", "230.4", "14")
                XCTAssertTrue(text.contains("0.36%"), lang); XCTAssertFalse(text.contains("%%"), lang); XCTAssertFalse(text.contains("%@"), lang)
            }
        }
        // By locked ONE (website handoff 15 Dec): 230 + 100 ONE share 560,000 micro a day as 390,303 and 169,697, whatever the term
        let parts = StakingRewards.split(daily: 560_000, stakes: [(units: 230, days: 90, blocksLeft: 2880 * 10), (units: 100, days: 7, blocksLeft: 2880)])
        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual(NSDecimalNumber(decimal: parts[0].daily).doubleValue, 390_303, accuracy: 1)
        XCTAssertEqual(NSDecimalNumber(decimal: parts[0].toUnlock).doubleValue, 3_903_030, accuracy: 10)
        XCTAssertEqual(NSDecimalNumber(decimal: parts[1].daily).doubleValue, 169_697, accuracy: 1)
        XCTAssertEqual(StakingRewards.termBps(days: 30), 15_000)
        XCTAssertTrue(StakingRewards.split(daily: 0, stakes: [(units: 1, days: 7, blocksLeft: 1)]).isEmpty)
        let parsed = StakingRewards.parse(mine: ["weight": "36", "payouts": ["count": 2, "totalMicro": "1500000",
            "recent": [["txid": String(repeating: "a", count: 64), "height": 400_000, "ts": 1_797_000_000, "amountMicro": "750000"]]]],
            network: ["totalWeight": "10000", "fund": ["avgDailyMicro": "230400000"]])
        XCTAssertEqual(parsed.payoutCount, 2)
        XCTAssertEqual(parsed.recent.first?.micro, 750_000)
        XCTAssertNotNil(StakingRewards.estimateMicro(avg: parsed.avgDailyMicro, weight: parsed.weight, total: parsed.totalWeight))
    }
    func testOwnWalletIcons() {
        XCTAssertEqual(CounterpartyBadge.ownIcon("Game wallet"), "gamecontroller.fill")
        XCTAssertEqual(CounterpartyBadge.ownIcon("Mining"), "cpu.fill")
        XCTAssertEqual(CounterpartyBadge.ownIcon("Main"), "wallet.pass.fill")
    }
    func testAnExecutionMustSpendEveryFundingInputInsideTheWindow() {
        let funding = TradeReceived.Funding(inputs: ["3:77", "4:78"], validFrom: 100, validUntil: 103)
        let both: [[String: Any]] = [["slot_index": 3, "creation_id": "77"], ["slot_index": 4, "creation_id": "78"], ["slot_index": 9, "creation_id": "5"]]
        XCTAssertTrue(TradeReceived.isExecution(of: funding, inputs: both, height: 101))
        XCTAssertFalse(TradeReceived.isExecution(of: funding, inputs: Array(both.prefix(1)), height: 101))
        XCTAssertFalse(TradeReceived.isExecution(of: funding, inputs: both, height: 104))
    }

    /// Build 95/293: the optional 4th tab shows only when chosen, offered and not already one of the three.
    func testOptionalFourthTab() {
        let raw = TabLayout.encoded(TabLayout.defaults)
        XCTAssertEqual(TabLayout.all(raw, "").count, 3)
        XCTAssertEqual(TabLayout.all(raw, WalletTab.social.rawValue).last, .social)
        XCTAssertEqual(TabLayout.all(raw, TabLayout.defaults[0].rawValue).count, 3)
        XCTAssertEqual(TabLayout.all(raw, "nonsense").count, 3)
        XCTAssertTrue(WalletTab.everyday.contains(.send) && WalletTab.walletTools.contains(.receipts) && WalletTab.community.contains(.social))
    }
    @MainActor func testSocialFilterAndPostParsing() {
        XCTAssertTrue(SocialFeed.clean("Native receipts are verifiable on phones"))
        XCTAssertFalse(SocialFeed.clean(String(data: Data(base64Encoded: "c2hpdA==")!, encoding: .utf8)!))
        XCTAssertNotNil(SocialPost(["id": "2131833880680255975", "handle": "parano1d_chain", "text": "hello"]))
        XCTAssertNil(SocialPost(["id": "1", "handle": "bad handle!", "text": "x"]))
        XCTAssertEqual(SocialPost(["id": "12", "handle": "a_b", "text": "t"])?.link?.absoluteString, "https://x.com/a_b/status/12")
        // Build 111: full text, the truncated flag, topics, accounts and profiles open on X.
        XCTAssertEqual(SocialPost(["id": "12", "handle": "a_b", "text": "long", "truncated": true])?.shownText, "long…")
        XCTAssertEqual(SocialPost(["id": "12", "handle": "a_b", "text": String(repeating: "a", count: 300)])?.shownText.count, 300)
        XCTAssertEqual(SocialTopic(["tag": "@parano1d_chain", "posts": 3])?.link?.absoluteString, "https://x.com/parano1d_chain")
        XCTAssertEqual(SocialTopic(["tag": "$NOID"])?.link?.host, "x.com")
        XCTAssertEqual(URLComponents(url: SocialTopic(["tag": "$NOID"])!.link!, resolvingAgainstBaseURL: false)?.queryItems?.first?.value, "$NOID")
        XCTAssertNil(SocialTopic(["tag": "<script>"]))
        XCTAssertNil(SocialTopic(["tag": "@a b"]))
        XCTAssertEqual(SocialFeed.profileURL("parano1d_chain")?.absoluteString, "https://x.com/parano1d_chain")
        XCTAssertNil(SocialFeed.profileURL("bad/handle"))
        XCTAssertEqual(SocialVoice(["handle": "v1", "influence": 993.5, "reposts": 4])?.value("influence"), 993)
        // The site no longer sends influence: the phone works it out with the website's formula.
        XCTAssertEqual(SocialVoice(["handle": "v2", "likes": 10, "reposts": 2, "replies": 2, "posts": 1])?.influence, 20)
        XCTAssertEqual(SocialVoice(["handle": "v3", "series": ["posts": [1, 0], "likes": [4, 2], "reposts": [1, 0], "replies": [0, 2]]])?.dailyInfluence, [9, 5])
        XCTAssertEqual(SocialAccount(["handle": "x1", "posts": [["id": "5", "handle": "x1", "text": "hi"]]])?.posts.count, 1)
        XCTAssertEqual(SocialFeed.windows, ["1d", "7d", "30d", "90d", "all"]); XCTAssertTrue(SocialFeed.sorts.contains("influence"))
    }

    /// Build 97/294 (owner 14 Dec): a new block between review and signing. The new plan may be signed only with the same
    /// terms and a fee no higher; anything else needs a new review.
    func testReviewRefreshSignsOnlyTheSameTerms() {
        let request: [String: Any] = ["action": "transfer_token", "asset_id": String(repeating: "ab", count: 32), "recipient": "o1me", "amount": "230000000"]
        let approved: [String: Any] = ["request": request, "fee_micronoid": "9800", "noid_debit_micronoid": "9800", "noid_credit_micronoid": "0",
                                       "parent_hash": "aa", "state_root": "bb", "txid": "t1", "candidate_height": 100, "valid_until": 120, "input_count": 2, "output_count": 3]
        var fresh = approved
        fresh["parent_hash"] = "cc"; fresh["state_root"] = "dd"; fresh["txid"] = "t2"; fresh["candidate_height"] = 101; fresh["valid_until"] = 121; fresh["input_count"] = 1
        XCTAssertTrue(ReviewRefresh.sameApprovedTerms(approved, fresh), "only block-bound fields moved")
        var cheaper = fresh; cheaper["fee_micronoid"] = "9000"; cheaper["noid_debit_micronoid"] = "9000"
        XCTAssertTrue(ReviewRefresh.sameApprovedTerms(approved, cheaper), "a lower fee is fine")
        var dearer = fresh; dearer["fee_micronoid"] = "9900"; dearer["noid_debit_micronoid"] = "9900"
        XCTAssertFalse(ReviewRefresh.sameApprovedTerms(approved, dearer), "a higher fee needs a new review")
        var moreDebit = fresh; moreDebit["noid_debit_micronoid"] = "19800"
        XCTAssertFalse(ReviewRefresh.sameApprovedTerms(approved, moreDebit), "more NOID out needs a new review")
        var otherAmount = fresh; var r2 = request; r2["amount"] = "230000001"; otherAmount["request"] = r2
        XCTAssertFalse(ReviewRefresh.sameApprovedTerms(approved, otherAmount), "a different amount needs a new review")
        var otherQuote = fresh; otherQuote["quoted_output"] = "5"
        XCTAssertFalse(ReviewRefresh.sameApprovedTerms(approved, otherQuote), "a new field needs a new review")
        XCTAssertFalse(ReviewRefresh.sameApprovedTerms(nil, fresh))
        struct E: LocalizedError { var errorDescription: String? }
        XCTAssertTrue(ReviewRefresh.tipMoved(E(errorDescription: "Reviewed parent is not the device's verified tip. Refresh markets and review again")))
        XCTAssertFalse(ReviewRefresh.tipMoved(E(errorDescription: "Device node synchronization did not verify a parent")))
    }

    /// Build 98/295 (owner 14 Dec): a stake reads "Locked 230 ONE" with a bar to the unlock block.
    func testStakeHistoryReadsAsALock() {
        let row: [String: Any] = ["local_kind": "Stake", "stake_asset": SiteStake.oneAsset, "stake_units": "230000000", "stake_unlock": "416943"]
        XCTAssertEqual(HistoryRows.summary(row), "Staked 230 ONE")
        XCTAssertEqual(HistoryRows.summary(row, hideAmounts: true), "Staked ONE")
        XCTAssertEqual(StakeHistoryCard.progress(start: 396753, unlock: 416943, tip: 396753), 0)
        XCTAssertEqual(StakeHistoryCard.progress(start: 396753, unlock: 416943, tip: 406848), 0.5, accuracy: 0.001)
        XCTAssertEqual(StakeHistoryCard.progress(start: 396753, unlock: 416943, tip: 500000), 1)
        XCTAssertEqual(StakeHistoryCard.progress(start: nil, unlock: 416943, tip: 400000), 0)
        XCTAssertEqual(StakeHistoryCard.remaining(unlock: 416943, tip: 416943), "Unlocked · spendable again")
        XCTAssertTrue(StakeHistoryCard.remaining(unlock: 416943, tip: 396753).hasPrefix("About 7 days left"))
        XCTAssertNil(TokenNames.name(String(repeating: "ab", count: 32)))
        let stake = SiteStake(asset: SiteStake.oneAsset, units: "230000000", unlockHeight: 416943)
        XCTAssertEqual(stake.historyFields(site: "https://parano1dworld.com")["stake_unlock"], "416943")
        XCTAssertEqual(stake.amountLabel(name: "ONE"), "230 ONE")
    }

    /// Build 98/295 (owner 14 Dec): a link survives a short lock; past the person's setting it ends on both sides.
    func testLinkLockGrace() {
        XCTAssertEqual(LinkLockGrace.defaultSeconds, 900)
        let locked = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertFalse(LinkLockGrace.expired(seconds: 900, lockedAt: locked.timeIntervalSince1970, now: locked.addingTimeInterval(899)))
        XCTAssertTrue(LinkLockGrace.expired(seconds: 900, lockedAt: locked.timeIntervalSince1970, now: locked.addingTimeInterval(901)))
        XCTAssertFalse(LinkLockGrace.expired(seconds: -1, lockedAt: locked.timeIntervalSince1970, now: locked.addingTimeInterval(86_000)))
        XCTAssertFalse(LinkLockGrace.expired(seconds: 900, lockedAt: nil, now: locked))
        XCTAssertEqual(LinkLockGrace.choices, [0, 120, 900, 3600, -1])
    }

    /// Build 99/296 (owner 14 Dec, approved mockup): one-line history rows, swaps as "x → y", day groups, filters.
    func testTokenSendShowsQuantity() {
        let asset = String(repeating: "c", count: 64)
        let row: [String: Any] = ["local_kind": "Token sent", "local_amount": "5000000", "asset_id": asset]
        XCTAssertTrue(TransferHistoryCard.applies(row))
        XCTAssertTrue(HistoryRows.summary(row).hasPrefix("Sent 5"))
        XCTAssertEqual(HistoryRows.summary(row, hideAmounts: true), "Sent native token")
        XCTAssertFalse(TransferHistoryCard.applies(["local_kind": "Token sent"]))
    }
    func testCompactHistoryRows() {
        let one = SiteStake.oneAsset
        let swap: [String: Any] = ["local_kind": "Swap", "swap_side": "buy", "swap_asset": one, "swap_noid_micronoid": "50000000", "swap_received_units": "558893998"]
        XCTAssertEqual(HistoryRows.compact(swap).title, "50 NOID → 558.893998 ONE")
        XCTAssertNil(HistoryRows.compact(swap).amount)
        var unverified = swap; unverified["swap_received_units"] = nil
        XCTAssertEqual(HistoryRows.swapLine(unverified), "50 NOID → ONE")
        XCTAssertEqual(HistoryRows.swapLine(swap, hideAmounts: true), "NOID → ONE")
        XCTAssertTrue(HistoryFilter.swaps.matches(swap))
        XCTAssertFalse(HistoryFilter.sent.matches(swap))
        let stake: [String: Any] = ["local_kind": "Stake", "stake_asset": one, "stake_units": "230000000"]
        XCTAssertTrue(HistoryFilter.stakes.matches(stake))
        let now = Date()
        XCTAssertEqual(HistoryRows.dayLabel(["timestamp": NSNumber(value: now.timeIntervalSince1970)], now: now), "Today")
        XCTAssertEqual(HistoryRows.dayLabel(["timestamp": NSNumber(value: now.timeIntervalSince1970 - 86_400)], now: now), "Yesterday")
        XCTAssertEqual(HistoryRows.dayLabel([:], now: now), "Earlier")
    }

    /// Build 99/296 (owner 14 Dec): an NFT saved as a profile picture is a 400 × 400 centre crop.
    func testProfilePictureIsSquareFor400() {
        XCTAssertEqual(NFTProfilePicture.crop(for: CGSize(width: 1000, height: 600)), CGRect(x: 200, y: 0, width: 600, height: 600))
        XCTAssertEqual(NFTProfilePicture.crop(for: CGSize(width: 500, height: 800)), CGRect(x: 0, y: 150, width: 500, height: 500))
        let art = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 120)).image { c in UIColor.green.setFill(); c.fill(CGRect(x: 0, y: 0, width: 300, height: 120)) }
        let picture = NFTProfilePicture.render(art)
        XCTAssertEqual(picture.size, CGSize(width: 400, height: 400))
        XCTAssertEqual(picture.scale, 1)
    }

    /// Build 115: history candidates after the explorer's spend fix, small deposits, and the transaction explainer.
    /// Parano1d Names: name rules and look-alike folding match the website's names-rules.js; the resolver's answer
    /// is accepted only with every field well formed and the exact name asked.
    func testNamesMediaFallbackOnlyForNamesHashes() {
        let h = String(repeating: "ab", count: 32)
        XCTAssertEqual(AssetMedia.hashIn("metadata/\(h).json"), h)
        XCTAssertEqual(AssetMedia.hashIn("images/\(h).png"), h)
        XCTAssertNil(AssetMedia.hashIn("images/xyz.png"))
        let other = NativeItem(fields: ["type": "nft", "collection_id": String(repeating: "01", count: 32), "metadata_hash": String(repeating: "cd", count: 32)])
        let named = NativeItem(fields: ["type": "nft", "collection_id": NameCheck.officialCollectionID, "metadata_hash": h])
        NamesMediaHashes.shared.note([other, named])
        XCTAssertTrue(NamesMediaHashes.shared.contains(h))
        XCTAssertFalse(NamesMediaHashes.shared.contains(String(repeating: "cd", count: 32)))
    }

    @MainActor func testNameSplitsLinksPictureAndChatRecords() {
        let addrA = "o1mkkwhlqj7hgaljlacl7lgrs7g7vshrectev6cxw3ccuja0up9flsu9hd7m", addrB = "o1alh2vxnxfqa3vxqptx24a2mxn9jugwe9gdas2y4ufgeyu6gjgfhq3s5u00"
        XCTAssertTrue(AddressValidator.valid(addrA)); XCTAssertTrue(AddressValidator.valid(addrB))
        let raw: [String: Any] = [
            "subnames": ["ops": addrA, "art": addrB],
            "splits": ["ops": 60, "art": 40],
            "links": [["label": "Shop", "url": "https://example.com/shop"]],
            "avatar": ["collectionId": String(repeating: "ab", count: 32), "serial": "7"],
            "chat": "paramo1d://contact/" + String(repeating: "A", count: 60),
        ]
        let set = NameRecordSet(raw)
        XCTAssertEqual(set.splits, ["ops": 60, "art": 40])
        XCTAssertEqual(set.links.count, 1); XCTAssertEqual(set.avatar?.serial, "7"); XCTAssertNotNil(set.chat)
        let payload = set.payload()
        XCTAssertNotNil(payload["links"]); XCTAssertNotNil(payload["avatar"]); XCTAssertNotNil(payload["chat"])
        // 1.000001 NOID: 60% and 40%, rounded down, with the 1 micro left over going to the largest share.
        let parts = NameSplit.parts(set, totalMicro: 1_000_001)
        XCTAssertEqual(parts?.map(\.label), ["art", "ops"])
        XCTAssertEqual(parts?.map(\.micro), [400_000, 600_001])
        XCTAssertEqual(parts?.reduce(0) { $0 + $1.micro }, 1_000_001)
        // Invalid splits are ignored: not 100, one subname only, or a label that isn't a subname.
        XCTAssertTrue(NameRecordSet(["subnames": ["ops": addrA, "art": addrB], "splits": ["ops": 60, "art": 30]]).splits.isEmpty)
        XCTAssertTrue(NameRecordSet(["subnames": ["ops": addrA], "splits": ["ops": 100]]).splits.isEmpty)
        XCTAssertTrue(NameRecordSet(["subnames": ["ops": addrA, "art": addrB], "splits": ["ops": 50, "xyz": 50]]).splits.isEmpty)
        XCTAssertNil(NameRecordSet(["chat": "https://evil.example"]).chat)
        XCTAssertNil(NameSplit.parts(set, totalMicro: 1))
    }

    @MainActor func testNameProfileAndPayLinks() {
        let profile = NameLink.parse(URL(string: "https://parano1dworld.com/@noid_fan")!)
        XCTAssertEqual(profile?.address, "@noid_fan"); XCTAssertEqual(profile?.amount, ""); XCTAssertEqual(profile?.fixedAmount, false)
        let pay = NameLink.parse(URL(string: "https://parano1dworld.com/@noid_fan/pay?amount=12.5&note=hi")!)
        XCTAssertEqual(pay?.address, "@noid_fan"); XCTAssertEqual(pay?.amount, "12.5"); XCTAssertEqual(pay?.fixedAmount, true)
        XCTAssertNil(NameLink.parse(URL(string: "https://parano1dworld.com/@noid_fan/pay?amount=abc")!))
        XCTAssertNil(NameLink.parse(URL(string: "https://evil.example/@noid_fan")!))
        XCTAssertNil(NameLink.parse(URL(string: "https://parano1dworld.com/names")!))
        XCTAssertNil(NameLink.parse(URL(string: "https://parano1dworld.com/@noid_fan/send")!))
    }

    @MainActor func testHolderSinceAndTopCollectorBadges() {
        XCTAssertEqual(NameBadges.parseSinceYear(["activity": ["firstTs": 1794623199]]), 2026)
        XCTAssertNil(NameBadges.parseSinceYear(["activity": ["firstTs": NSNull()]]))
        var f = NameBadges.Facts(name: "bcb")
        f.sinceYear = 2026; f.collectorBracket = "top10"; f.nameSerials = [1]
        let earned = NameBadges.earned(f)
        let since = earned.first { $0.id == "since" }
        XCTAssertEqual(since?.label, "Holder since 2026")
        XCTAssertEqual(BadgeCopy.meaning(since!), "First on chain in 2026")
        XCTAssertEqual(BadgeCopy.artID(since!), "since-2026")
        let collector = earned.first { $0.id == "collector" }
        XCTAssertEqual(collector?.label, "Top Collector · Top 10")
        XCTAssertEqual(BadgeCopy.meaning(collector!), "Top 10 by names held")
        XCTAssertEqual(BadgeCopy.artID(collector!), "collector-top10")
        XCTAssertEqual(earned.filter { $0.category == "collector" }.count, 1)
    }

    @MainActor func testNFTCollectorAndTokenHolderBadges() {
        let body: [String: Any] = ["ok": true, "ranks": ["nftCollector": "top50", "token:aa": ["bracket": "top250"], "token:bb": "top10", "token:cc": "top10"],
                                   "tokenLabels": ["aa": "ONE", "bb": "Guardian", "cc": "<script>"]]
        let r = NameBadges.parseRanks(body)
        XCTAssertEqual(r.nft, "top50")
        XCTAssertEqual(r.token?.label, "Guardian"); XCTAssertEqual(r.token?.bracket, "top10")
        var f = NameBadges.Facts(name: "bcb"); f.nftCollectorBracket = r.nft; f.tokenHolder = r.token
        let earned = NameBadges.earned(f)
        let nft = earned.first { $0.id == "nft-collector" }!
        XCTAssertEqual(nft.label, "NFT Collector · Top 50"); XCTAssertFalse(nft.optIn)
        XCTAssertEqual(BadgeCopy.meaning(nft), "Top 50 by NFTs held"); XCTAssertEqual(BadgeCopy.artID(nft), "nft-collector-top50")
        let token = earned.first { $0.id == "token-holder" }!
        XCTAssertEqual(token.label, "Guardian Holder · Top 10"); XCTAssertTrue(token.optIn)
        XCTAssertEqual(BadgeCopy.artID(token), "token-holder-top10")
        XCTAssertTrue(NameBadges.visible(earned, records: [:]).contains { $0.id == "nft-collector" })
        XCTAssertFalse(NameBadges.visible(earned, records: [:]).contains { $0.id == "token-holder" })
        XCTAssertNil(NameBadges.parseRanks(["ranks": [:]]).nft)
    }

    @MainActor func testNameShareCardIsAWideCard() async {
        XCTAssertEqual(NameShareCard.line(tier: "Legendary", serial: "1"), "Legendary · Parano1d Names #1")
        XCTAssertEqual(NameShareCard.line(tier: "", serial: "7"), "Parano1d Names #7")
        let badge = NameBadge(id: "legendary", category: "tier", label: "Legendary", icon: "crown.fill")
        let card = await NameShareCard.render(name: "bcb", tier: "Legendary", serial: "1", picture: nil, badges: [badge], artwork: false)
        XCTAssertEqual(card?.size, CGSize(width: 1200, height: 628))
        let bad = await NameShareCard.render(name: "bad name", tier: "", serial: "1", picture: nil, badges: [], artwork: false)
        XCTAssertNil(bad)
    }

    @MainActor func testATransferredNameShowsOnlyTheNewHoldersData() {
        XCTAssertTrue(NameCheck.stale(cachedFor: "o1old", holder: "o1new"))
        XCTAssertFalse(NameCheck.stale(cachedFor: "o1new", holder: "o1new"))
        XCTAssertTrue(NameRecordsCheck.showsRecords(proofFrom: nil, displayFrom: nil, holder: "o1new"))
        XCTAssertTrue(NameRecordsCheck.showsRecords(proofFrom: "o1new", displayFrom: nil, holder: "o1new"))
        XCTAssertTrue(NameRecordsCheck.showsRecords(proofFrom: nil, displayFrom: "o1new", holder: "o1new"))
        XCTAssertTrue(NameRecordsCheck.showsRecords(proofFrom: "o1old", displayFrom: "o1new", holder: "o1new"))
        XCTAssertFalse(NameRecordsCheck.showsRecords(proofFrom: "o1old", displayFrom: nil, holder: "o1new"))
        XCTAssertFalse(NameRecordsCheck.showsRecords(proofFrom: nil, displayFrom: "o1old", holder: "o1new"))
        let ok: [String: Any] = ["ok": true, "name": "bcb", "holder": "o1new", "activity": ["transactions": 5]]
        XCTAssertEqual(ProfileStats.parse(ok, name: "bcb", holder: "o1new")?.transactions, 5)
        XCTAssertNil(ProfileStats.parse(ok, name: "bcb", holder: "o1other"))
        XCTAssertNotNil(ProfileStats.parse(["ok": true, "name": "bcb"], name: "bcb", holder: "o1new"))
        XCTAssertTrue(NameHolderSeen.due("bcb|o1new"))
    }

    /// Website vectors (names-device-approval-vectors.json, 25 Dec 2026): free display saves.
    @MainActor func testSocialSectionOpensAtItsFirstRow() {
        XCTAssertTrue(SocialView.startsAtTop(offset: -1800)); XCTAssertTrue(SocialView.startsAtTop(offset: -41))
        XCTAssertFalse(SocialView.startsAtTop(offset: 0)); XCTAssertFalse(SocialView.startsAtTop(offset: 60))
        XCTAssertEqual(SocialView.settleDelays.first, 0); XCTAssertGreaterThan(SocialView.settleDelays.count, 1)
    }
    func testSocialPageReloadsAndComparesFullWeeks() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func due(_ w: String?, _ ago: TimeInterval?) -> Bool { SocialFeed.due(loadedWindow: w, loadedAt: ago.map { now.addingTimeInterval(-$0) }, window: "7d", now: now) }
        XCTAssertTrue(due(nil, nil)); XCTAssertTrue(due("7d", 3 * 86_400)); XCTAssertTrue(due("30d", 5)); XCTAssertTrue(due("7d", -500))
        XCTAssertFalse(due("7d", 30))
        XCTAssertNotNil(SocialFeed.time("2026-12-28T01:58:00.123Z")); XCTAssertNotNil(SocialFeed.time("2026-12-28T01:58:00Z")); XCTAssertNil(SocialFeed.time("today"))
        XCTAssertNil(SocialVoice(["handle": "v1", "series": ["likes": [Int](repeating: 5, count: 7)]])?.weekOnWeek)
        let full = SocialVoice(["handle": "v1", "series": ["likes": [Int](repeating: 1, count: 7) + [Int](repeating: 5, count: 7)]])?.weekOnWeek
        XCTAssertEqual(full?.now, 35); XCTAssertEqual(full?.before, 7)
        let site = SocialVoice(["handle": "v1", "rise": ["now": 40, "before": 12]])?.weekOnWeek
        XCTAssertEqual(site?.now, 40); XCTAssertEqual(site?.before, 12)
    }
    /// Build 153 (owner's recording, 31 Dec): a slow link service is asked again; only a final answer is shown at once.
    @MainActor func testLinkingKeepsTryingWhenTheServiceIsSlow() async throws {
        for status in [0, 500, 502, 503, 504] { XCTAssertTrue(WalletLinkRelay.mayRecover(WalletLinkRelay.Failure(status: status, message: "")), "\(status)") }
        for status in [400, 401, 403, 404, 409, 429] { XCTAssertFalse(WalletLinkRelay.mayRecover(WalletLinkRelay.Failure(status: status, message: "")), "\(status)") }
        XCTAssertTrue(WalletLinkRelay.mayRecover(URLError(.timedOut))); XCTAssertFalse(WalletLinkRelay.mayRecover(URLError(.serverCertificateUntrusted)))
        var tries = 0
        let answer: String = try await WalletLinkRelay.patiently(pause: 0) {
            tries += 1
            if tries < 4 { throw WalletLinkRelay.Failure(status: 503, message: "") }
            return "ok"
        }
        XCTAssertEqual(answer, "ok"); XCTAssertEqual(tries, 4)
        tries = 0
        do { _ = try await WalletLinkRelay.patiently(pause: 0) { () async throws -> String in tries += 1; throw WalletLinkRelay.Failure(status: 404, message: "") }; XCTFail("404 is final") }
        catch { XCTAssertEqual(tries, 1) }
        tries = 0
        do { _ = try await WalletLinkRelay.patiently(pause: 0) { () async throws -> String in tries += 1; throw WalletLinkRelay.Failure(status: 503, message: "") }; XCTFail("it must stop") }
        catch { XCTAssertEqual(tries, 8) }
        XCTAssertFalse(WalletLinkRelay.givesUp(tries: 1, seconds: 900), "time in the background doesn't use up the tries")
        XCTAssertTrue(WalletLinkRelay.givesUp(tries: 3, seconds: 31))
        let now = Date()
        XCTAssertTrue(WalletLinkCenter.stillFresh(since: now.addingTimeInterval(-60), now: now))
        XCTAssertFalse(WalletLinkCenter.stillFresh(since: now.addingTimeInterval(-601), now: now)); XCTAssertFalse(WalletLinkCenter.stillFresh(since: nil, now: now))
    }

    /// Build 154: Link shares the address shown on that screen once; anything else is asked as before.
    @MainActor func testTheLinkScreenAnswersTheFirstAddressQuestionOnly() {
        let now = Date()
        let consent = WalletLinkCenter.AddressConsent(address: "o1aaa", until: now.addingTimeInterval(300))
        XCTAssertTrue(WalletLinkCenter.consentCovers(consent, address: "o1aaa", now: now))
        XCTAssertFalse(WalletLinkCenter.consentCovers(consent, address: "o1bbb", now: now), "another account is asked about")
        XCTAssertFalse(WalletLinkCenter.consentCovers(consent, address: "o1aaa", now: now.addingTimeInterval(301)))
        XCTAssertFalse(WalletLinkCenter.consentCovers(nil, address: "o1aaa", now: now)); XCTAssertFalse(WalletLinkCenter.consentCovers(consent, address: "", now: now))
        XCTAssertTrue(WalletLinkCenter.stillAnswered("o1aaa", current: "o1aaa")); XCTAssertFalse(WalletLinkCenter.stillAnswered("o1aaa", current: "o1bbb"))
        XCTAssertFalse(WalletLinkCenter.stillAnswered(nil, current: "o1aaa")); XCTAssertFalse(WalletLinkCenter.stillAnswered("", current: ""))
    }

    /// Build 156: a request the site took back never counts as a rejection, and reopening a live link shows the way back.
    @MainActor func testALiveLinkStaysAndShowsTheWayBack() {
        XCTAssertTrue(WalletLinkCenter.countsAsRejection(code: 4001, takenBack: false))
        XCTAssertFalse(WalletLinkCenter.countsAsRejection(code: 4001, takenBack: true))
        XCTAssertFalse(WalletLinkCenter.countsAsRejection(code: 4100, takenBack: false)); XCTAssertFalse(WalletLinkCenter.countsAsRejection(code: nil, takenBack: false))
        let page = URL(string: "https://parano1dworld.com/#Names")!
        let live = WalletLinkCenter.Session(id: "a", origin: "https://parano1dworld.com", code: "123 456", linkedAt: Date(), returnURL: page)
        XCTAssertEqual(WalletLinkCenter.wayBack(opened: "a", sessions: [live], showing: nil), page)
        XCTAssertNil(WalletLinkCenter.wayBack(opened: "a", sessions: [live], showing: .request), "a waiting request comes first")
        XCTAssertNil(WalletLinkCenter.wayBack(opened: "b", sessions: [live], showing: nil))
    }

    /// Build 155: only Parano1d World, only for the wallet on screen, only one well-formed browser key.
    @MainActor func testApprovingABrowserKeyIsNarrow() {
        let site = "https://parano1dworld.com", me = "o15crrzk2cwvmfsfngnnl9xc64jmnm9lxwa4en4653rj44w6xz76vshvt9ln"
        let key = "d04ab232742bb4ab3a1368bd4615e4e6d0224ab71a016baf8520a332c9778737"
        XCTAssertEqual(WalletLinkCenter.deviceKey([["address": me, "key": key]], origin: site, wallet: me), key)
        XCTAssertNil(WalletLinkCenter.deviceKey([["address": me, "key": key]], origin: "https://example-dex.com", wallet: me))
        XCTAssertNil(WalletLinkCenter.deviceKey([["address": me, "key": key]], origin: "https://parano1dworld.com.evil.example", wallet: me))
        XCTAssertNil(WalletLinkCenter.deviceKey([["address": me, "key": key]], origin: site, wallet: "o1other"))
        XCTAssertNil(WalletLinkCenter.deviceKey([["address": me, "key": key.uppercased()]], origin: site, wallet: me))
        XCTAssertNil(WalletLinkCenter.deviceKey([["address": me, "key": String(repeating: "0", count: 64)]], origin: site, wallet: me))
        XCTAssertNil(WalletLinkCenter.deviceKey([["address": me, "key": key, "amount": "1"]], origin: site, wallet: me))
        XCTAssertNil(WalletLinkCenter.deviceKey([["address": me, "key": key], ["address": me, "key": key]], origin: site, wallet: me))
        XCTAssertNil(WalletLinkCenter.deviceKey(nil, origin: site, wallet: me))
        XCTAssertTrue(WalletLinkCenter.waitsForUnlock("p1w_approveDevice"))
    }

    /// Build 156: a wallet proof is far larger than a link message, so the app saves it itself and answers in a few bytes.
    @MainActor func testABrowserApprovalAnswerFitsALinkMessage() throws {
        let proof: [String: Any] = ["id": "1", "result": ["pages_hex": String(repeating: "a", count: 646), "intent_hex": String(repeating: "b", count: 179_548)]]
        XCTAssertGreaterThan(try JSONSerialization.data(withJSONObject: proof).count, WalletLinkProtocol.maxPlain)
        var reply = WalletLinkCenter.deviceLinked; reply["id"] = "1"
        XCTAssertLessThan(try JSONSerialization.data(withJSONObject: reply).count, 200)
        XCTAssertEqual((reply["result"] as? [String: Any])?.count, 1)
        XCTAssertEqual((reply["result"] as? [String: Any])?["linked"] as? Bool, true)
        XCTAssertTrue(NameDisplay.registered(status: 200, body: ["ok": true, "linked": true]))
        XCTAssertFalse(NameDisplay.registered(status: 200, body: [:]))
        XCTAssertFalse(NameDisplay.registered(status: 200, body: ["ok": false]))
        XCTAssertFalse(NameDisplay.registered(status: 503, body: ["ok": true]))
    }

    /// Build 153: the developer's row and link use the right handle, with nothing from the other account.
    @MainActor func testSocialProjectAccountUsesTheRightHandle() {
        let old: [String: Any] = ["handle": "Ignotus", "name": "Ignotus", "avatar": true, "posts": [["id": "5", "handle": "Ignotus", "text": "hi"]]]
        let chain: [String: Any] = ["handle": "parano1d_chain", "name": "Parano1d", "avatar": true, "posts": [["id": "6", "handle": "parano1d_chain", "text": "hi"]]]
        let fixed = SocialAccount.list([old, chain])
        XCTAssertEqual(fixed.map(\.handle), ["ignotus_nemo", "parano1d_chain"])
        XCTAssertEqual(SocialFeed.profileURL(fixed[0].handle)?.absoluteString, "https://x.com/ignotus_nemo")
        XCTAssertEqual(fixed[0].name, "Ignotus"); XCTAssertFalse(fixed[0].hasAvatar); XCTAssertTrue(fixed[0].posts.isEmpty)
        XCTAssertTrue(fixed[1].hasAvatar); XCTAssertEqual(fixed[1].posts.count, 1)
        // Once the site sends the right one, its picture and posts show, and there is never a second row.
        let new: [String: Any] = ["handle": "ignotus_nemo", "name": "Ignotus", "avatar": true, "posts": [["id": "7", "handle": "ignotus_nemo", "text": "hi"]]]
        for list in [SocialAccount.list([old, new, chain]), SocialAccount.list([new, old, chain])] {
            XCTAssertEqual(list.map(\.handle), ["ignotus_nemo", "parano1d_chain"]); XCTAssertEqual(list[0].posts.count, 1); XCTAssertTrue(list[0].hasAvatar)
        }
        // Someone else's posts and rankings are never put under his name.
        XCTAssertEqual(SocialPost(["id": "5", "handle": "Ignotus", "text": "hi"])?.handle, "Ignotus")
        XCTAssertEqual(SocialVoice(["handle": "Ignotus"])?.handle, "Ignotus")
    }

    func testSlowNamesServiceIsNeverNotRegistered() {
        func answer(_ type: String?, _ text: String) -> NameResolver.Failure { NameResolver.missing(contentType: type, body: Data(text.utf8)) }
        XCTAssertEqual(answer("application/json", #"{"ok":false,"error":"Unknown endpoint"}"#), .unavailable)
        XCTAssertEqual(answer("application/json; charset=utf-8", #"{"ok":false,"error":"This name is not registered."}"#), .notFound)
        XCTAssertEqual(answer("application/json", #"{"ok":false}"#), .unavailable)
        XCTAssertEqual(answer("text/html", "<html>404</html>"), .unavailable)
        XCTAssertEqual(answer(nil, #"{"ok":false,"error":"This name is not registered."}"#), .unavailable)
    }
    func testFreeDisplaySaveSplitAndSignature() throws {
        let records: [String: Any] = ["description": "gm", "links": [["label": "Site", "url": "https://example.com"]], "addresses": ["btc": "x"], "primary": true,
                                      "profile": ["show": ["nfts", "names"], "private": true, "hideAddress": true], "somethingNew": 1]
        let display = NameDisplay.displayPart(records), paid = NameDisplay.paidPart(records)
        XCTAssertEqual(Set(display.keys), ["description", "links", "profile"])
        XCTAssertEqual(Set((display["profile"] as? [String: Any] ?? [:]).keys), ["show", "hideAddress"])
        XCTAssertEqual(Set(paid.keys), ["addresses", "primary", "profile", "somethingNew"])
        XCTAssertEqual(Set((paid["profile"] as? [String: Any] ?? [:]).keys), ["private"])
        var changedBio = records; changedBio["description"] = "hello"
        XCTAssertFalse(NameDisplay.needsProof(new: changedBio, current: records))
        var changedPay = records; changedPay["addresses"] = ["btc": "y"]
        XCTAssertTrue(NameDisplay.needsProof(new: changedPay, current: records))
        var wentPublic = records; wentPublic["profile"] = ["show": ["nfts"]]
        XCTAssertTrue(NameDisplay.needsProof(new: wentPublic, current: records))

        let json = "{\"description\":\"gm\",\"profile\":{\"show\":[\"nfts\",\"names\"]}}"
        XCTAssertEqual(NameDisplay.sha256Hex(json), "9774d04acd58fb01949284349991625a3091fe5b3c07c42d16f19ab25808a6a4")
        let message = NameDisplay.message(name: "vector", at: 1798200000000, json: json)
        XCTAssertEqual(message, "parano1d-world:name-display:vector:1798200000000:9774d04acd58fb01949284349991625a3091fe5b3c07c42d16f19ab25808a6a4")
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x11, count: 32))
        XCTAssertEqual(NameDisplay.hex(key.publicKey.rawRepresentation), "d04ab232742bb4ab3a1368bd4615e4e6d0224ab71a016baf8520a332c9778737")
        let sig = "c2214776c1bbcb9d80370198c38a7e1e7d3fc34591fc69d19b9d0547ed9212270ef1de609eabe56d9765c71c5094f841978af30c8e142c95999258f2acaa0b08"
        var bytes = Data(); var i = sig.startIndex
        while i < sig.endIndex { let j = sig.index(i, offsetBy: 2); bytes.append(UInt8(sig[i..<j], radix: 16)!); i = j }
        XCTAssertTrue(key.publicKey.isValidSignature(bytes, for: Data(message.utf8)))
        // The app's own body: the document it signs is exactly the string it sends.
        let body = try XCTUnwrap(NameDisplay.body(name: "vector", address: "o1x", key: key, at: 1798200000000, records: ["description": "gm", "profile": ["show": ["nfts", "names"]]]))
        XCTAssertEqual(body["json"] as? String, json)
        let mine = try XCTUnwrap(body["sig"] as? String)
        var mineBytes = Data(); i = mine.startIndex
        while i < mine.endIndex { let j = mine.index(i, offsetBy: 2); mineBytes.append(UInt8(mine[i..<j], radix: 16)!); i = j }
        XCTAssertTrue(key.publicKey.isValidSignature(mineBytes, for: Data(message.utf8)))

        XCTAssertEqual(NameDisplay.outcome(status: 200, body: ["ok": true, "saved": true]), .saved)
        XCTAssertEqual(NameDisplay.outcome(status: 401, body: ["code": "link"]), .needsLink)
        XCTAssertEqual(NameDisplay.outcome(status: 400, body: ["code": "needs-proof"]), .needsProof)
        XCTAssertEqual(NameDisplay.outcome(status: 404, body: [:]), .needsProof)
        XCTAssertEqual(NameDisplay.outcome(status: 405, body: [:]), .needsProof)
        if case .failed = NameDisplay.outcome(status: 403, body: [:]) {} else { XCTFail("403 must not save") }
        if case .failed = NameDisplay.outcome(status: 200, body: ["ok": true]) {} else { XCTFail("200 without saved must not count") }
    }

    /// Website vector A: the wallet core's device-approval proof has the website's exact page bytes and txid.
    func testWalletProofMatchesTheWebsiteVector() async throws {
        try XCTSkipUnless(NativeCore.available, "Native core required")
        let address = "o15crrzk2cwvmfsfngnnl9xc64jmnm9lxwa4en4653rj44w6xz76vshvt9ln"
        let device = "d04ab232742bb4ab3a1368bd4615e4e6d0224ab71a016baf8520a332c9778737"
        let request: [String: Any] = ["op": "wallet_proof", "device_key": device, "account_index": 0, "expected_address": address]
        let out = try await NativeCore.shared.call(request, master: Data(repeating: 0x5a, count: 32))
        XCTAssertEqual(out["address"] as? String, address)
        XCTAssertEqual(out["message"] as? String, "parano1d-world:inbox-key:\(address):\(device)")
        XCTAssertEqual(out["anchor_hex"] as? String, "3d5425b94e5851ff222dff1961683dcfe57b91e6f434488dd3b9cb0c95a5c3b0")
        XCTAssertEqual(out["txid"] as? String, "68b2cf60fa437d9397593ddc3338ae7a01e1eb3201bd4ec3297da579503dd0da")
        let pages = try XCTUnwrap(out["pages_hex"] as? String)
        XCTAssertEqual(pages.count, 646); XCTAssertTrue(pages.hasPrefix("3d5425b94e5851ff222dff1961683dcfe57b91e6f434488dd3b9cb0c95a5c3b0")); XCTAssertTrue(pages.hasSuffix("010d00"))
        var wrong = request; wrong["expected_address"] = "o1other"
        do { _ = try await NativeCore.shared.call(wrong, master: Data(repeating: 0x5a, count: 32)); XCTFail("must refuse another wallet") } catch {}
    }

    func testGiftCardNeverSweepsBlind() {
        let ok: [String: Any] = ["ok": true, "address": "o1card", "assets": [[String: Any]](), "more": false, "unreadable": 0]
        XCTAssertEqual(GiftCardNFTs.fallback(card: "o1card", holdings: ok, names: ["ok": true, "name": NSNull()]), .clear)
        XCTAssertEqual(GiftCardNFTs.fallback(card: "o1card", holdings: ok, names: nil), .clear)
        XCTAssertEqual(GiftCardNFTs.fallback(card: "o1card", holdings: nil, names: ["ok": true, "name": NSNull()]), .unknown)
        XCTAssertEqual(GiftCardNFTs.fallback(card: "o1card", holdings: ok, names: ["name": "bcb"]), .holdsNFT)
        var nft = ok; nft["assets"] = [["type": "nft"]]
        XCTAssertEqual(GiftCardNFTs.fallback(card: "o1card", holdings: nft, names: nil), .holdsNFT)
        var partial = ok; partial["more"] = true
        XCTAssertEqual(GiftCardNFTs.fallback(card: "o1card", holdings: partial, names: nil), .unknown)
        XCTAssertEqual(GiftCardNFTs.fallback(card: "o1other", holdings: ok, names: nil), .unknown)
        XCTAssertEqual(GiftCardNFTs.fallback(card: "o1card", holdings: ["ok": true, "address": "o1card"], names: nil), .unknown)
    }

    @MainActor func testGiftCardNFTMoveReviewMustMatch() {
        let item = NativeItem(fields: ["type": "nft", "collection_id": "abf6b83f460d38388ebb04499c82d081aba79f6d6aa97d089eb0ff569449ec23", "serial": "7", "owner": "o1card"])
        XCTAssertTrue(GiftCardNFTs.reviewMatches(["recipient": "o1me", "serial": "7"], item: item, to: "o1me"))
        XCTAssertFalse(GiftCardNFTs.reviewMatches(["recipient": "o1other", "serial": "7"], item: item, to: "o1me"))
        XCTAssertFalse(GiftCardNFTs.reviewMatches(["recipient": "o1me", "serial": "8"], item: item, to: "o1me"))
        XCTAssertFalse(GiftCardNFTs.reviewMatches(["serial": "7"], item: item, to: "o1me"))
    }

    func testEveryWalletGetsItsTurnToSync() {
        let now = Date()
        let wallets = (1...12).map { "w\($0)" }
        var checked: [String: Date] = [:]
        var covered = Set<String>()
        for pass in 0..<2 {
            let due = Array(DeviceNode.dueOrder(wallets, checked: checked, now: now.addingTimeInterval(Double(pass) * 120)).prefix(8))
            for w in due { checked[w] = now.addingTimeInterval(Double(pass) * 120); covered.insert(w) }
        }
        XCTAssertEqual(covered.count, 12)
        XCTAssertEqual(DeviceNode.dueOrder(["a", "a", "b"], checked: [:], now: now), ["a", "b"])
        XCTAssertEqual(DeviceNode.dueOrder(["a", "b"], checked: ["a": now.addingTimeInterval(-10)], now: now), ["b"])
        let key2 = WalletProfile(address: "k2", name: "Savings", hidden: false, accounts: [WalletAccount(index: 0, address: "k2", name: "Wallet 1", knownUsed: true)])
        let hidden = WalletProfile(address: "k3", name: "Old", hidden: true, accounts: [WalletAccount(index: 0, address: "k3", name: "Wallet 1", knownUsed: true)])
        let all = SyncedWallets.list(accounts: [WalletAccount(index: 0, address: "k1", name: "Main", knownUsed: true)], profiles: [key2, hidden])
        XCTAssertEqual(all.map(\.address), ["k1", "k2"]); XCTAssertEqual(all.last?.name, "Savings · Wallet 1")
    }

    func testRecordsSaveAnswerBothShapes() {
        let flat: [String: Any] = ["ok": true, "id": "r5nfhqex6d5s", "payTo": "o1x", "amountMicro": "15084", "from": "o1y"]
        XCTAssertEqual(NameRecordsAnswer.request(flat)?["id"] as? String, "r5nfhqex6d5s")
        XCTAssertEqual(NameRecordsAnswer.request(["request": ["id": "a", "payTo": "b"]])?["id"] as? String, "a")
        XCTAssertNil(NameRecordsAnswer.request(["ok": false, "error": "Unknown record"]))
        XCTAssertNil(NameRecordsAnswer.request(["ok": true]))
    }

    @MainActor func testShareSnapshotLinksOpenTheProfile() {
        let snap = NameLink.parse(URL(string: "https://parano1dworld.com/@noid_fan/s/Ab3dE9xZ")!)
        XCTAssertEqual(snap?.address, "@noid_fan"); XCTAssertEqual(snap?.amount, ""); XCTAssertEqual(snap?.fixedAmount, false)
        XCTAssertNil(NameLink.parse(URL(string: "https://parano1dworld.com/@noid_fan/s/short")!))
        XCTAssertNil(NameLink.parse(URL(string: "https://parano1dworld.com/@noid_fan/s/Ab3d-9xZ")!))
        XCTAssertNil(NameLink.parse(URL(string: "https://parano1dworld.com/@noid_fan/x/Ab3dE9xZ")!))
        XCTAssertEqual(NameProfileLinks.share("noid_fan")?.absoluteString, "https://parano1dworld.com/#Names/studio/noid_fan/share")
        XCTAssertNil(NameProfileLinks.share("bad name"))
    }

    @MainActor func testParano1dNamesCollectionRetiredIDsAndBurn() {
        XCTAssertEqual(NameCheck.officialCollectionID, "abf6b83f460d38388ebb04499c82d081aba79f6d6aa97d089eb0ff569449ec23")
        XCTAssertEqual(NameCheck.officialCollection, NameCheck.officialCollectionID)
        let old = "9226462e7c871481368f5679458d437514fe67b369ce7f76ab3a2cdec2a5d73c"
        let mistake = "212640a5fa1d36102074c4410cbb70017d411ac8337a3fdb06cf84655091849b"
        XCTAssertTrue(NameCheck.retiredCollectionIDs.contains(old))
        XCTAssertTrue(NameCheck.retiredCollectionIDs.contains(mistake))
        XCTAssertFalse(NameCheck.retiredCollectionIDs.contains(NameCheck.officialCollectionID))
        // An item from a retired collection is not a name: no media fallback.
        let h = String(repeating: "ef", count: 32)
        NamesMediaHashes.shared.note([NativeItem(fields: ["type": "nft", "collection_id": old, "metadata_hash": h])])
        XCTAssertFalse(NamesMediaHashes.shared.contains(h))
        // Burn: only names collections, digits-only serial, exact request shape.
        XCTAssertEqual(NameBurn.request(collection: NameCheck.officialCollectionID, serial: "3")?["action"] as? String, "burn_nft")
        XCTAssertNotNil(NameBurn.request(collection: old, serial: "1"))
        XCTAssertNil(NameBurn.request(collection: String(repeating: "01", count: 32), serial: "1"))
        XCTAssertNil(NameBurn.request(collection: NameCheck.officialCollectionID, serial: "1x"))
        // A website may ask to burn only a names NFT.
        XCTAssertNotNil(SiteTrades.clean(["action": "burn_nft", "collection_id": NameCheck.officialCollectionID, "serial": "4"]))
        XCTAssertNil(SiteTrades.clean(["action": "burn_nft", "collection_id": String(repeating: "01", count: 32), "serial": "4"]))
        XCTAssertNil(SiteTrades.clean(["action": "burn_nft", "collection_id": NameCheck.officialCollectionID, "serial": "4", "recipient": "x"]))
        // History card for a burn this wallet made.
        let tx = String(repeating: "9a", count: 32)
        NameBurn.remember(txid: tx, name: "noid_fan", serial: "7")
        let row: [String: Any] = ["txid": tx, "address_spent_micronoid": "1000", "address_received_micronoid": "0"]
        XCTAssertEqual(HistoryInsights.labeled(row), .nameBurned(name: "noid_fan", serial: "7", fee: 1000))
        XCTAssertEqual(HistoryInsightTitle.title(.nameBurned(name: "noid_fan", serial: "7", fee: nil), collectionName: { $0 }), "Burned @noid_fan")
        // Names confirmed in the old collection are forgotten once.
        UserDefaults.standard.removeObject(forKey: NameCheck.migrationKey)
        UserDefaults.standard.set(["o1x": "alex"], forKey: NameCheck.verifiedKey)
        NameCheck.migrateIfNeeded()
        XCTAssertNil(NameCheck.name(for: "o1x"))
    }

    func testNameRecordsChainChecksAndSubnames() {
        let empty = ChainAddress.keccak256([]).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(empty, "c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470")
        XCTAssertEqual(ChainAddress.check("eth", "0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed"), "0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed")
        XCTAssertEqual(ChainAddress.check("eth", "0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed"), "0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed")
        XCTAssertNil(ChainAddress.check("eth", "0x5AAeb6053F3E94C9b9A09f33669435E7Ef1BeAed"))
        XCTAssertNotNil(ChainAddress.check("btc", "1BvBMSEYstWetqTFn5Au4m4GFg7xJaNVN2"))
        XCTAssertNotNil(ChainAddress.check("btc", "3J98t1WpEZ73CNmQviecrnyiWrnqRhWNLy"))
        XCTAssertNotNil(ChainAddress.check("btc", "bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq"))
        XCTAssertNotNil(ChainAddress.check("btc", "bc1p5d7rjq7g6rdk2yhzks9smlaqtedr4dekq08ge8ztwac72sfr9rusxg3297"))
        XCTAssertNil(ChainAddress.check("btc", "1BvBMSEYstWetqTFn5Au4m4GFg7xJaNVN3"))
        XCTAssertNil(ChainAddress.check("btc", "bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdx"))
        XCTAssertNotNil(ChainAddress.check("sol", "11111111111111111111111111111111"))
        XCTAssertNotNil(ChainAddress.check("xrp", "rHb9CJAWyB4rj91VRWn96DkukG4bwdtyTh"))
        XCTAssertNil(ChainAddress.check("xrp", "rHb9CJAWyB4rj91VRWn96DkukG4bwdtyTi"))
        XCTAssertEqual(SubnameRules.split("@Pay.Noid_Fan")?.label, "pay")
        XCTAssertEqual(SubnameRules.split("pay.noid_fan")?.parent, "noid_fan")
        XCTAssertNil(SubnameRules.split("a.b.c"))
        XCTAssertEqual(NameRules.typedName("@pay.noid_fan"), "pay.noid_fan")
        let set = NameRecordSet(["addresses": ["eth": "0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed", "btc": "not-an-address"],
                                 "social": ["x": "noid_fan", "github": "-bad-"], "url": "http://plain.example", "description": "Builder",
                                 "splits": ["a": 50, "b": 50]])
        XCTAssertEqual(set.addresses, ["eth": "0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed"])
        XCTAssertEqual(set.social, ["x": "noid_fan"])
        XCTAssertNil(set.url)
        XCTAssertEqual(set.description, "Builder")
        XCTAssertNotNil(set.payload()["splits"])
    }

    @MainActor func testNamesRowsSitePaymentsAndFundRewards() {
        let id = String(repeating: "cd", count: 32)
        var row: [String: Any] = ["txid": id, "address_received_micronoid": "0", "address_spent_micronoid": "50010000",
                                  "fee_micronoid": NSNumber(value: 10_000), "explorer_kind": "name_order", "explorer_name_tx": ["name": "noid_fan"]]
        XCTAssertEqual(HistoryInsights.labeled(row), .nameOrder(name: "noid_fan", paid: 50_000_000, fee: 10_000, total: 50_010_000))
        let refund: [String: Any] = ["txid": String(repeating: "ce", count: 32), "address_received_micronoid": "4990000", "address_spent_micronoid": "0", "explorer_kind": "name_refund"]
        XCTAssertEqual(HistoryInsights.labeled(refund), .nameRefund(name: nil, amount: 4_990_000))
        let fee: [String: Any] = ["txid": String(repeating: "cf", count: 32), "address_received_micronoid": "300000", "address_spent_micronoid": "0",
                                  "explorer_kind": "name_fee", "explorer_name_tx": ["party": "miners"]]
        XCTAssertEqual(HistoryInsights.labeled(fee), .nameFee(party: "miners", amount: 300_000))
        let got: [String: Any] = ["txid": String(repeating: "d0", count: 32), "address_received_micronoid": "0", "address_spent_micronoid": "0",
                                  "explorer_kind": "name_received", "explorer_name_tx": ["name": "miner", "serial": "12"]]
        XCTAssertEqual(HistoryInsights.labeled(got), .nameReceived(name: "miner", serial: "12"))
        // The money must move the way the kind says: an "order" where money came in is not an order.
        row["address_received_micronoid"] = "60000000"; row["txid"] = String(repeating: "d1", count: 32)
        XCTAssertNil(HistoryInsights.labeled(row))
        // A payment a site asked for, remembered on this device; money coming in never is one.
        let paidID = String(repeating: "d2", count: 32)
        HistoryInsights.rememberSitePayment(txid: paidID, origin: "https://parano1dworld.com")
        let out: [String: Any] = ["txid": paidID, "address_received_micronoid": "0", "address_spent_micronoid": "2010000"]
        if case .sitePaid(let origin, _, _, let total)? = HistoryInsights.labeled(out) {
            XCTAssertEqual(origin, "https://parano1dworld.com"); XCTAssertEqual(total, 2_010_000)
        } else { XCTFail("site payment not labelled") }
        let inID = String(repeating: "d3", count: 32)
        HistoryInsights.rememberSitePayment(txid: inID, origin: "https://parano1dworld.com")
        XCTAssertNil(HistoryInsights.labeled(["txid": inID, "address_received_micronoid": "2000000", "address_spent_micronoid": "0"]))
        // A small payment from the O1 Network Fund is a staking reward, not a small deposit.
        let reward: [String: Any] = ["txid": String(repeating: "d4", count: 32), "address_received_micronoid": "400000", "address_spent_micronoid": "0",
                                     "explorer_with": StakingRewards.fund]
        XCTAssertTrue(StakingRewards.isReward(row: reward))
        XCTAssertFalse(HistoryRows.isDust(reward))
        XCTAssertTrue(AccountsView.isDefaultKeyName("Wallet 3")); XCTAssertFalse(AccountsView.isDefaultKeyName("Savings"))
    }

    @MainActor func testNFTBuyRowCandidate() {
        let id = String(repeating: "ab", count: 32)
        var row: [String: Any] = ["txid": id, "address_received_micronoid": "0", "address_spent_micronoid": "33100000", "explorer_kind": "nft_buy"]
        XCTAssertTrue(HistoryInsights.buyCandidate(row))
        XCTAssertFalse(HistoryInsights.candidate(row))
        row["address_received_micronoid"] = "40000000"
        XCTAssertFalse(HistoryInsights.buyCandidate(row))
        row["address_received_micronoid"] = "0"; row["explorer_kind"] = "nft_sale"
        XCTAssertFalse(HistoryInsights.buyCandidate(row))
        row["explorer_kind"] = "nft_buy"; row["local_kind"] = "Swap"
        XCTAssertFalse(HistoryInsights.buyCandidate(row))
    }

    @MainActor func testSocialShareOnXText() {
        XCTAssertNil(SocialShare.influencer("bad handle!", pct: "1.0", window: "7d"))
        XCTAssertNil(SocialShare.matchup("ok_name", 1, "way_too_long_handle_x", 2, window: "7d"))
        let text = SocialShare.influencer("noid_fan", pct: "12.5", window: "30d")
        XCTAssertEqual(text, "Top $NOID influencer on X in the last 30 days: @noid_fan, 12.5% of all influence. Ranked on Parano1d World.")
        let clipped = SocialShare.clip(String(repeating: "a", count: 400))
        XCTAssertEqual(clipped.count, 256)
        XCTAssertTrue(clipped.hasSuffix("…"))
        let url = SocialShare.url("hello")?.absoluteString ?? ""
        XCTAssertTrue(url.hasPrefix("https://x.com/intent/post?"))
        XCTAssertTrue(url.contains("parano1dworld.com"))
    }

    /// Build 126: Social shares attach a rendered 1200×628 card, and the text ends with the real /social path.
    @MainActor func testSocialShareCardImage() async {
        XCTAssertEqual(SocialShare.withLink("Hi."), "Hi. parano1dworld.com/social")
        XCTAssertEqual(SocialCard.windowLabel("1d"), "24 HOURS")
        XCTAssertEqual(SocialCard.windowLabel("all"), "ALL TIME")
        XCTAssertEqual(SocialCard.windowLabel("other"), "7 DAYS")
        let long = String(repeating: "word ", count: 60)
        let cut = SocialCard.excerpt(long)
        XCTAssertTrue(cut.hasSuffix("…"))
        XCTAssertLessThanOrEqual(cut.count, 121)
        guard let post = SocialPost(["id": "123", "handle": "noid_fan", "name": "Noid Fan", "text": "Hello $NOID", "likes": 3, "reposts": 2]) else { return XCTFail("post") }
        XCTAssertEqual(SocialCard.pill(.post(post), window: "30d"), "TOP POST · 30 DAYS")
        XCTAssertTrue(SocialCardKind.post(post).valid)
        let image = await SocialCard.render(.post(post), window: "7d")
        XCTAssertEqual(image?.size.width, 1200)
        XCTAssertEqual(image?.size.height, 628)
    }

    /// Build 127 (App Review 2.1): the App Store edition declares no background Bluetooth, so the nearby relay asks for no
    /// CoreBluetooth state restoration (asking without the modes stops the app). Adding both modes back restores it.
    @MainActor func testNearbyRelayFollowsDeclaredBackgroundModes() {
        let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
        XCTAssertFalse(modes.contains("bluetooth-central"))
        XCTAssertFalse(modes.contains("bluetooth-peripheral"))
        XCTAssertFalse(NearbyTransport.runsInBackground)
        XCTAssertNil(NearbyTransport.centralOptions(background: NearbyTransport.runsInBackground))
        XCTAssertNil(NearbyTransport.peripheralOptions(background: NearbyTransport.runsInBackground))
        XCTAssertEqual(NearbyTransport.connectedStatus, "Mesh connected · relays while the app is open")
        XCTAssertTrue(NearbyTransport.backgroundBluetooth(["processing", "bluetooth-central", "bluetooth-peripheral"]))
        XCTAssertFalse(NearbyTransport.backgroundBluetooth(["bluetooth-central"]))
        XCTAssertNotNil(NearbyTransport.centralOptions(background: true))
        XCTAssertNotNil(NearbyTransport.peripheralOptions(background: true))
    }

    /// Build 128: an ended stake is marked unlocked in history (same rule as the alert: unlock <= verified tip + 1).
    @MainActor func testStakeMarkedUnlocked() {
        XCTAssertFalse(StakeUnlock.unlocked(unlock: 500, tip: 498))
        XCTAssertTrue(StakeUnlock.unlocked(unlock: 500, tip: 499))
        XCTAssertTrue(StakeUnlock.unlocked(unlock: 500, tip: 900))
        XCTAssertFalse(StakeUnlock.unlocked(unlock: nil, tip: 900))
        XCTAssertFalse(StakeUnlock.unlocked(unlock: 500, tip: nil))
        let row: [String: Any] = ["local_kind": "Stake", "stake_units": "100000000", "stake_unlock": "500", "stake_asset": "aa"]
        let saved = StakeUnlock.tip
        StakeUnlock.tip = 900
        XCTAssertTrue(HistoryRows.summary(row).hasSuffix("· unlocked"))
        StakeUnlock.tip = 100
        XCTAssertFalse(HistoryRows.summary(row).contains("unlocked"))
        if let saved { StakeUnlock.tip = saved } else { UserDefaults.standard.removeObject(forKey: StakeUnlock.key) }
        XCTAssertEqual(StakeHistoryCard.remaining(unlock: 500, tip: 499), "Unlocked · spendable again")
    }

    /// Build 129: an ended stake gets its own "Unlocked" entry at its unlock block; a running one doesn't.
    @MainActor func testStakeUnlockEntries() {
        let stake: [String: Any] = ["txid": String(repeating: "a", count: 64), "local_kind": "Stake", "height": NSNumber(value: 100),
                                    "timestamp": NSNumber(value: 1_000), "stake_unlock": "500", "stake_units": "5", "stake_asset": "aa"]
        let later: [String: Any] = ["txid": String(repeating: "b", count: 64), "height": NSNumber(value: 800)]
        let earlier: [String: Any] = ["txid": String(repeating: "c", count: 64), "height": NSNumber(value: 300)]
        let rows = [later, earlier, stake]
        XCTAssertEqual(StakeUnlock.withUnlockEvents(rows, tip: 400).count, 3)
        let out = StakeUnlock.withUnlockEvents(rows, tip: 900)
        XCTAssertEqual(out.count, 4)
        XCTAssertEqual(out[1][StakeUnlock.eventKey] as? Bool, true)
        XCTAssertEqual((out[1]["timestamp"] as? NSNumber)?.doubleValue, 1_000 + 400 * 30)
        XCTAssertNil(out[1]["txid"])
        XCTAssertTrue(HistoryFilter.stakes.matches(out[1]))
        XCTAssertFalse(HistoryFilter.sent.matches(out[1]))
        XCTAssertFalse(HistoryFilter.received.matches(out[1]))
    }

    /// Build 130: long amounts shrink to stay visible; more than 6 decimals is flagged.
    func testAmountEntryFitsLongAmounts() {
        XCTAssertEqual(AmountFont.size("12.5", base: 32), 32)
        XCTAssertLessThan(AmountFont.size("1.045767878", base: 32), 32)
        XCTAssertGreaterThanOrEqual(AmountFont.size(String(repeating: "9", count: 40), base: 32), 16)
        XCTAssertTrue(AmountFont.tooManyDecimals("1.045767878"))
        XCTAssertFalse(AmountFont.tooManyDecimals("1.045767"))
        XCTAssertFalse(AmountFont.tooManyDecimals("120"))
        XCTAssertEqual(AmountFont.width("1.045767878"), 220)
    }

    /// Build 130: self-sends are off unless allowed in Settings, and an allowed one reads "Sent to yourself".
    func testSelfSendSettingAndHistory() {
        XCTAssertFalse(UserDefaults.standard.bool(forKey: SelfSend.key), "off by default")
        let id = "CD" + String(repeating: "e", count: 62)
        XCTAssertFalse(SelfSend.isSelf(id))
        SelfSend.remember(txid: id)
        XCTAssertTrue(SelfSend.isSelf(id.lowercased()))
        var list = UserDefaults.standard.stringArray(forKey: SelfSend.txKey) ?? []
        list.removeAll { $0 == id.lowercased() }
        UserDefaults.standard.set(list, forKey: SelfSend.txKey)
    }

    /// Build 131: a DEX swap's history id is its order; Explain shows the trade that filled it, or what the order is.
    @MainActor func testExplainSwapOrderIsNotCalledMissing() {
        let order = String(repeating: "6", count: 64), fill = String(repeating: "f", count: 64)
        var row: [String: Any] = ["txid": order, "local_kind": "Swap", "local_status": "Pending"]
        XCTAssertEqual(TransactionExplainView.orderState(row), .waiting)
        XCTAssertNil(TransactionExplainView.fill(of: row))
        row["local_status"] = "Completed · from your verified balance"
        XCTAssertEqual(TransactionExplainView.orderState(row), .filled)
        row["swap_received_txid"] = fill.uppercased()
        XCTAssertEqual(TransactionExplainView.fill(of: row), fill)
        row["swap_received_txid"] = order
        XCTAssertNil(TransactionExplainView.fill(of: row), "an order is never its own fill")
        row["local_status"] = "Didn't go through · the coins are back in your balance"
        row["swap_received_txid"] = nil
        XCTAssertEqual(TransactionExplainView.orderState(row), .expired)
        XCTAssertNil(TransactionExplainView.orderState(["txid": order, "local_kind": "NOID transfer"]))
        XCTAssertNil(TransactionExplainView.orderState(nil))
    }

    /// Build 132: @name badges, one per category, filtered by the holder's choices; nothing when private.
    @MainActor func testNameBadgesRulesAndChoices() {
        var f = NameBadges.Facts(name: "neo", proved: true)
        f.nameSerials = [420, 37, 900]; f.noOneSerials = [12, 1]; f.mined = true; f.staked = true; f.bracket = "top50"
        let earned = NameBadges.earned(f)
        XCTAssertEqual(earned.map(\.id), ["legendary", "proved", "first-100", "flight-deck", "noid-holder", "collector", "miner", "staker"])
        XCTAssertEqual(Set(earned.map(\.category)).count, earned.count, "one badge per category")
        XCTAssertEqual(earned.first { $0.id == "noid-holder" }?.label, "NOID Holder · Top 50")
        let none: [String: Any] = [:]
        XCTAssertFalse(NameBadges.visible(earned, records: none).contains { $0.id == "noid-holder" }, "NOID Holder is opt-in")
        var records = NameBadges.setting(none, badge: earned.first { $0.id == "noid-holder" }!, on: true)
        records = NameBadges.setting(records, badge: earned.first { $0.id == "miner" }!, on: false)
        let profile = records["profile"] as? [String: Any]
        XCTAssertEqual(profile?["shownBadges"] as? [String], ["noid-holder"])
        XCTAssertEqual(profile?["hiddenBadges"] as? [String], ["miner"])
        let shown = NameBadges.visible(earned, records: records).map(\.id)
        XCTAssertTrue(shown.contains("noid-holder")); XCTAssertFalse(shown.contains("miner"))
        var kept = records; var p = kept["profile"] as! [String: Any]; p["layout"] = "stats"; kept["profile"] = p
        kept = NameBadges.setting(kept, badge: earned.first { $0.id == "staker" }!, on: false)
        XCTAssertEqual((kept["profile"] as? [String: Any])?["layout"] as? String, "stats", "other profile keys are kept")
        XCTAssertEqual((kept["profile"] as? [String: Any])?["shownBadges"] as? [String], ["noid-holder"], "shownBadges is kept")
        XCTAssertTrue(NameBadges.visible(earned, records: ["profile": ["private": true]]).isEmpty)
        var later = f; later.nameSerials = [600]; later.noOneSerials = [77]; later.bracket = nil
        XCTAssertEqual(NameBadges.earned(later).map(\.id), ["legendary", "proved", "first-1000", "noone", "miner", "staker"])
        XCTAssertEqual(NameBadges.parseBracket(["ok": true, "provenance": "node-verified", "height": 322512, "bracket": "top50"])?.id, "top50")
        XCTAssertNil(NameBadges.parseBracket(["ok": true, "height": 322512, "bracket": NSNull()]))
        XCTAssertNil(NameBadges.parseBracket(["ok": true, "height": 322512, "bracket": "top3"]))
        XCTAssertTrue(WalletLinkCenter.waitsForUnlock("p1w_nativeRequest"))
        XCTAssertTrue(WalletLinkCenter.waitsForUnlock("p1w_requestAccounts"))
        XCTAssertFalse(WalletLinkCenter.waitsForUnlock("p1w_balanceState"))
        XCTAssertEqual(WalletLinkCenter.unlockFirst, "Unlock the Parano1d Wallet app, then try again.")
    }

    /// Build 133: mining rewards read as rewards with their amount, have their own filter, and a day's run groups.
    @MainActor func testMiningRewardsInHistory() {
        let day = Date().timeIntervalSince1970
        func reward(_ n: Int) -> [String: Any] {
            ["txid": String(format: "%064x", n), "height": NSNumber(value: 421500 + n), "timestamp": NSNumber(value: day - Double(n)),
             "address_received_micronoid": "14400000", "address_spent_micronoid": "0", "coinbase": true]
        }
        let one = reward(1)
        let c = HistoryRows.compact(one)
        XCTAssertEqual(c.title, "Mining reward"); XCTAssertEqual(c.amount, "+14.4 NOID"); XCTAssertTrue(c.incoming)
        XCTAssertTrue(HistoryFilter.mining.matches(one)); XCTAssertTrue(HistoryFilter.received.matches(one)); XCTAssertFalse(HistoryFilter.sent.matches(one))
        XCTAssertFalse(HistoryRows.isDust(one))
        let pay: [String: Any] = ["txid": String(repeating: "b", count: 64), "timestamp": NSNumber(value: day), "address_received_micronoid": "5000000", "address_spent_micronoid": "0"]
        XCTAssertFalse(HistoryFilter.chips([pay]).contains(.mining)); XCTAssertTrue(HistoryFilter.chips([pay, one]).contains(.mining))
        let rows = [pay, reward(1), reward(2), reward(3), reward(4), pay, reward(5), reward(6)]
        let g = MiningRewards.grouped(rows)
        XCTAssertEqual(g.count, 5, "a run of 4 groups; a run of 2 stays")
        XCTAssertEqual(g[1]["mining_count"] as? Int, 4)
        XCTAssertEqual(g[1]["mining_total_micronoid"] as? String, "57600000")
        XCTAssertEqual((g[1]["mining_from"] as? NSNumber)?.intValue, 421501)
        XCTAssertTrue(MiningRewards.isMining(g[3]))
        let mapped = ExplorerClient.fromOwnExplorer(["ok": true, "address": "o1qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqzd5kxq",
            "history": [["txid": String(repeating: "a", count: 64), "height": 421503, "ts": 1798030125, "receivedMicro": "14400000", "spentMicro": "0", "coinbase": true, "feeMicro": 0, "confirmations": 1]]],
            address: "o1qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqzd5kxq")
        let row = ((mapped?["activity"] as? [String: Any])?["transactions"] as? [[String: Any]])?.first
        XCTAssertEqual((row?["timestamp"] as? NSNumber)?.intValue, 1798030125, "the gateway's ts becomes the row's date")
        XCTAssertEqual(row?["coinbase"] as? Bool, true)
    }

    /// Build 134: the review names the part of the fee destroyed for new coin slots, only when there is one.
    @MainActor func testSlotBurnNote() {
        XCTAssertEqual(SendView.slotBurnText(newSlots: 1, burn: "2500"), "Includes 0.0025 NOID for 1 new coin slot. The network destroys this part; it isn't paid to anyone.")
        XCTAssertNotNil(SendView.slotBurnText(newSlots: 2, burn: "5000"))
        XCTAssertNil(SendView.slotBurnText(newSlots: 0, burn: "0"), "combining makes no new slot")
        XCTAssertNil(SendView.slotBurnText(newSlots: nil, burn: nil))
    }

    /// Build 135: a Parano1d Names NFT's metadata name becomes the profile it opens.
    @MainActor func testNameNFTOpensProfile() {
        XCTAssertEqual(NFTDetail.nameFromMetadata("@neo"), "neo")
        XCTAssertEqual(NFTDetail.nameFromMetadata("neo"), "neo")
        XCTAssertEqual(NFTDetail.nameFromMetadata("@Neo · Parano1d Names"), "neo")
        XCTAssertNil(NFTDetail.nameFromMetadata(""))
    }

    /// Build 136: profile stats parse only what arrives; private shows nothing; new badges and captions.
    @MainActor func testNameProfilePlus() {
        let body: [String: Any] = ["ok": true, "name": "grant", "height": 322512, "rounded": true,
            "staking": ["rewardsMicro": "1200000000", "rewards30dMicro": "210000000", "streakWeeks": 4],
            "mining": ["blocks": 147, "blocks30d": 12, "rewardsMicro": "730000000", "streakWeeks": 2]]
        let s = ProfileStats.parse(body, name: "grant")
        XCTAssertEqual(s?.miningBlocks, 147); XCTAssertEqual(s?.stakingRewards, 1_200_000_000); XCTAssertNil(s?.transactions)
        XCTAssertTrue(s?.noid(1_200_000_000).hasPrefix("≈ ") == true)
        XCTAssertNil(ProfileStats.parse(body, name: "neo"), "a different name is refused")
        XCTAssertNil(ProfileStats.parse(["ok": true, "unavailable": true, "name": "grant"], name: "grant"), "unavailable shows nothing")
        XCTAssertEqual(ProfileStats.parse(["ok": true, "name": "grant", "private": true], name: "grant")?.isPrivate, true)
        var f = NameBadges.Facts(name: "grant"); f.nameSerials = [2]; f.streakWeeks = 12
        let ids = NameBadges.earned(f).map(\.id)
        XCTAssertTrue(ids.contains("first-10")); XCTAssertTrue(ids.contains("streak"))
        f.nameSerials = [1]; XCTAssertTrue(NameBadges.earned(f).map(\.id).contains("first-1"))
        let streak = NameBadges.earned(f).first { $0.id == "streak" }!
        XCTAssertEqual(BadgeCopy.artID(streak), "streak-2")
        XCTAssertFalse(BadgeCopy.meaning(streak).isEmpty)
        XCTAssertTrue(NameProfileLinks.hidesAddress(["profile": ["hideAddress": true]]))
        XCTAssertEqual(NameProfileLinks.studio("grant")?.absoluteString, "https://parano1dworld.com/#Names/studio/grant/settings")
    }

    /// Build 137: pool payouts are named by the pool's verified label; fund payouts read as staking rewards; neither is dust.
    @MainActor func testPoolPayoutsAndStakingRewardsInHistory() {
        XCTAssertEqual(PayerLabels.parse(["entity": "LuckyPool", "kind": "pool", "verified": true])?.entity, "LuckyPool")
        XCTAssertNil(PayerLabels.parse(["entity": "LuckyPool", "kind": "pool", "verified": false]), "only verified labels")
        XCTAssertNil(PayerLabels.parse(["entity": "<b>x</b>", "kind": "Pool!", "verified": true]))
        let id = String(repeating: "9", count: 64)
        let row: [String: Any] = ["txid": id, "address_received_micronoid": "250000", "address_spent_micronoid": "0", "timestamp": NSNumber(value: Date().timeIntervalSince1970)]
        XCTAssertTrue(HistoryRows.isDust(row))
        PayerLabels.rememberPool(txid: id, pool: "LuckyPool")
        XCTAssertFalse(HistoryRows.isDust(row), "a pool payout is never folded as a small deposit")
        XCTAssertEqual(HistoryRows.compact(row).title, "Mining payout · LuckyPool")
        XCTAssertTrue(HistoryFilter.mining.matches(row))
        let reward = String(repeating: "8", count: 64)
        StakingRewards.rememberReward(reward)
        XCTAssertEqual(HistoryRows.compact(["txid": reward, "address_received_micronoid": "5000000", "address_spent_micronoid": "0"]).title, "Staking reward")
        var map = UserDefaults.standard.dictionary(forKey: PayerLabels.poolKey) as? [String: String] ?? [:]; map[id] = nil
        UserDefaults.standard.set(map, forKey: PayerLabels.poolKey)
    }

    /// Build 138: Showcase NFTs keep the holder's order, cap at 4, and round-trip through the records.
    @MainActor func testShowcasePickCapsAtFour() {
        var sel: [String] = []
        for k in ["a:1", "a:2", "b:7", "c:9"] { sel = ShowcaseRules.toggle(k, in: sel)! }
        XCTAssertEqual(sel, ["a:1", "a:2", "b:7", "c:9"])
        XCTAssertNil(ShowcaseRules.toggle("d:3", in: sel), "a fifth pick is refused")
        XCTAssertEqual(ShowcaseRules.toggle("a:2", in: sel), ["a:1", "b:7", "c:9"], "tapping again removes it")
        let c = String(repeating: "b", count: 64)
        let rec = NameRecordSet(["featured": [["collectionId": c, "serial": "24"], ["collectionId": c, "serial": "24"], ["collectionId": c, "serial": 3], ["collectionId": "zz", "serial": "1"]]])
        XCTAssertEqual(rec.featured.map(\.serial), ["24", "3"], "duplicates and bad ids dropped, order kept")
        let out = rec.payload()["featured"] as? [[String: String]]
        XCTAssertEqual(out?.first?["serial"], "24"); XCTAssertEqual(out?.count, 2)
        XCTAssertNil(rec.untouched["featured"], "featured is edited, not passed through")
    }

    @MainActor func testNoidNameRulesAndRecord() {
        XCTAssertEqual(NameRules.normalize("@Neo"), "neo")
        XCTAssertEqual(NameRules.normalize("noid_fan"), "noid_fan")
        for bad in ["ab", "_neo", "neo_", "ne__o", "neo!", String(repeating: "a", count: 21), "@"] { XCTAssertNil(NameRules.normalize(bad), bad) }
        XCTAssertNil(NameRules.typedName("o1qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqzd5kxq"))
        XCTAssertEqual(NameRules.typedName("@neo"), "neo")
        XCTAssertEqual(NameRules.fold("rnoon"), NameRules.fold("moon"))
        XCTAssertEqual(NameRules.fold("b0b_1"), NameRules.fold("bob_l"))
        XCTAssertNotEqual(NameRules.fold("neo"), NameRules.fold("leo"))
        XCTAssertEqual(NameRules.tier("neo"), "Legendary"); XCTAssertEqual(NameRules.tier("miner"), "Rare"); XCTAssertEqual(NameRules.tier("blockminer"), "Common")
        let holder = "o1qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqzd5kxq"
        let hash = String(repeating: "a", count: 64), coll = String(repeating: "b", count: 64)
        let good: [String: Any] = ["name": "neo", "serial": "7", "holder": holder, "since_height": 400000, "metadata_hash": hash, "collection_id": coll, "image": String(repeating: "c", count: 64)]
        let record = NameRecord(good, asked: "neo")
        XCTAssertEqual(record?.serial, "7"); XCTAssertEqual(record?.sinceHeight, 400000); XCTAssertEqual(record?.imageHash, String(repeating: "c", count: 64))
        XCTAssertNil(NameRecord(good, asked: "leo"), "a different name than asked is refused")
        var noHolder = good; noHolder["holder"] = "o1bad"; XCTAssertNil(NameRecord(noHolder, asked: "neo"))
        var badHash = good; badHash["metadata_hash"] = "zz"; XCTAssertNil(NameRecord(badHash, asked: "neo"))
        var numSerial = good; numSerial["serial"] = NSNumber(value: 12); XCTAssertEqual(NameRecord(numSerial, asked: "neo")?.serial, "12")
    }
    @MainActor func testHistoryInsightsDustAndExplain() {
        let id = String(repeating: "a", count: 64)
        let buy: [String: Any] = ["txid": id, "address_received_micronoid": "1308122200", "address_spent_micronoid": "1358132000", "explorer_kind": "token_buy"]
        XCTAssertTrue(HistoryInsights.candidate(buy), "rows the explorer marks stay candidates after kit 0108")
        let sale: [String: Any] = ["txid": id, "address_received_micronoid": "33100000", "address_spent_micronoid": "100000"]
        XCTAssertTrue(HistoryInsights.candidate(sale), "a sale where only the listing's small coin left is still checked")
        let pay: [String: Any] = ["txid": id, "address_received_micronoid": "10000000", "address_spent_micronoid": "20000000"]
        XCTAssertFalse(HistoryInsights.candidate(pay))
        let dust: [String: Any] = ["txid": id, "address_received_micronoid": "91000", "address_spent_micronoid": "0"]
        XCTAssertTrue(HistoryRows.isDust(dust))
        var big = dust; big["address_received_micronoid"] = "1000000"
        XCTAssertFalse(HistoryRows.isDust(big), "1 NOID and up is never folded")
        var mined = dust; mined["coinbase"] = true
        XCTAssertFalse(HistoryRows.isDust(mined))
        XCTAssertEqual(HistoryExplain.sentence(["txid": id, "address_received_micronoid": "5000000", "address_spent_micronoid": "0"], insight: nil), "5 NOID arrived in this wallet.")
        XCTAssertTrue(HistoryExplain.sentence(buy, insight: .tokenBuy(paid: 50_000_000, fee: 9_800, change: 1_308_122_200))?.contains("50 NOID") == true)
        let body: [String: Any] = [
            "tx": ["txid": id, "height": 398458, "feeMicro": 9800, "inputOwner": HistoryInsights.marketOwner],
            "inputs": [["amountMicro": 117676311044], ["amountMicro": 1358132000]],
            "outputs": [["owner": "o1mkkwhlqj7hgaljlacl7lgrs7g7vshrectev6cxw3ccuja0up9flsu9hd7m", "amountMicro": 1308122200], ["owner": "o1x", "amountMicro": 0]]]
        let lines = TransactionExplainView.explain(body) ?? []
        XCTAssertEqual(lines.first, "A token trade with the market.")
        XCTAssertTrue(lines.contains { $0.hasPrefix("1308.1222 NOID to o1mkkwhlq") })
        XCTAssertTrue(lines.contains("Network fee: 0.0098 NOID"))
    }

    /// Build 125: a payment blocked only by a confirming payment's coins is queued (never signed on its own), and
    /// Split coins pays half of what's free to this same wallet.
    func testQueuedSendAndSplitCoins() {
        XCTAssertTrue(QueuedSend.heldError("All NOID here is already in a transfer that is confirming (a payment or take-back sent earlier). It finishes on its own; nothing new was signed"))
        XCTAssertTrue(QueuedSend.heldError("Insufficient available NOID. Pending authorizations reserve their inputs until confirmed or expired"))
        XCTAssertFalse(QueuedSend.heldError("Choose a valid recipient other than this wallet."))
        XCTAssertFalse(QueuedSend.heldError(nil))
        // Nothing free yet: keep waiting. Enough free: try. Nothing pending at all: try.
        XCTAssertFalse(QueuedSend.ready(maxSend: false, amount: "5", free: 0, nothingPending: false))
        XCTAssertFalse(QueuedSend.ready(maxSend: false, amount: "5", free: nil, nothingPending: false))
        XCTAssertFalse(QueuedSend.ready(maxSend: false, amount: "5", free: 5_000_000, nothingPending: false))
        XCTAssertTrue(QueuedSend.ready(maxSend: false, amount: "5", free: 1_432_967_796, nothingPending: false))
        XCTAssertTrue(QueuedSend.ready(maxSend: true, amount: "", free: 1, nothingPending: false))
        XCTAssertTrue(QueuedSend.ready(maxSend: false, amount: "5", free: nil, nothingPending: true))
        XCTAssertEqual(CoinSplit.half(ofFree: 1_455_976_796), 727_988_398)
        XCTAssertNil(CoinSplit.half(ofFree: 19_999))
        XCTAssertNil(CoinSplit.half(ofFree: nil))
        let id = "AB" + String(repeating: "c", count: 62)
        XCTAssertFalse(CoinSplit.isSplit(id))
        CoinSplit.remember(txid: id)
        XCTAssertTrue(CoinSplit.isSplit(id.lowercased()))
        var list = UserDefaults.standard.stringArray(forKey: CoinSplit.key) ?? []
        list.removeAll { $0 == id.lowercased() }
        UserDefaults.standard.set(list, forKey: CoinSplit.key)
    }
}
