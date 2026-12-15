import XCTest
import UIKit
@testable import Paranoid

/// Locks in the node and send reliability fixes so a later change that undoes one fails the build before any upload.
@MainActor final class WalletRegressionTests: XCTestCase {
    /// A payment waiting to confirm must never stop chain checks once the last verified block is old:
    /// confirmation needs a newer block, so blocking them left the node "Paused" for hours.
    func testOldBoundaryAlwaysLetsChainChecksRun() {
        let node = DeviceNode()
        node.verifiedAt = nil
        XCTAssertTrue(node.boundaryStale)
        node.verifiedAt = Date()
        XCTAssertFalse(node.boundaryStale)
        node.verifiedAt = Date().addingTimeInterval(-300)
        XCTAssertTrue(node.boundaryStale)
        node.verifiedAt = Date().addingTimeInterval(3600)   // a clock change must not freeze checks either
        XCTAssertTrue(node.boundaryStale)
    }
    /// Home's "Available after pending" subtracts only the shown wallet's own unsettled sends.
    func testReservedAmountCountsOnlyTheShownWallet() {
        let ledger: [String: Any] = ["entries": [
            ["txid": "a", "state": "authorized", "owner": "o1one", "local_reserved_total": "2000100"],
            ["txid": "b", "state": "authorized", "owner": "o1one", "local_reserved_total": "2000100"],
            ["txid": "c", "state": "authorized", "owner": "o1two", "local_reserved_total": "9000000"],
            ["txid": "d", "state": "settled", "owner": "o1one", "local_reserved_total": "5000000"],
        ]]
        XCTAssertEqual(PendingLedger.reservedMicronoid(ledger, owner: "o1one"), 4_000_200)
        XCTAssertEqual(PendingLedger.unresolved(ledger, owner: "o1one").count, 2)
        XCTAssertEqual(PendingLedger.reservedMicronoid(ledger, owner: "o1three"), 0)
    }
    /// Sent and received alerts name the NFT or token, not just "an NFT".
    func testAlertsNameTheNFTAndToken() {
        let defaults = UserDefaults.standard
        let savedCollections = defaults.data(forKey: "nft.collectionNames.v1"), savedTokens = defaults.data(forKey: TokenNames.key)
        defer { defaults.set(savedCollections, forKey: "nft.collectionNames.v1"); defaults.set(savedTokens, forKey: TokenNames.key) }
        defaults.set(try? JSONEncoder().encode(["c1": "Paranoid Cat"]), forKey: "nft.collectionNames.v1")
        let t1 = String(repeating: "7a", count: 32)
        // Build 98/295: token names are kept by token ID (TokenNames), not by metadata hash.
        defaults.set(try? JSONEncoder().encode([t1: "NOONE"]), forKey: TokenNames.key)
        XCTAssertEqual(WalletActivityNotifications.itemLabel(["collection_id": "c1", "serial": "7"]), "Paranoid Cat #7")
        XCTAssertEqual(WalletActivityNotifications.itemLabel(["collection_id": "zz", "serial": NSNumber(value: 3)]), "NFT #3")
        XCTAssertTrue(WalletActivityNotifications.itemLabel(["asset_id": t1])?.hasSuffix("NOONE") == true)
        XCTAssertNil(WalletActivityNotifications.itemLabel([:]))
    }
    /// An approved send returns to Home through one shared signal.
    func testSendOutcomeSignalIsStable() {
        XCTAssertEqual(SendOutcome.returnHome.rawValue, "SendOutcomeReturnHome")
    }
    /// The shared picture is the card front; a photo of a printed card's QR code still reads back to the exact link.
    func testGiftCardPictureAndPrintedQR() throws {
        let link = "https://parano1dworld.com/#Claim?k=" + String(repeating: "ab", count: 32) + "&d=gold&t=Sam&f=Al"
        let card = MadeGiftCard(address: "o1x", micro: "5000000", design: "gold", to: "Sam", message: "Hi", created: Date(), from: "Al")
        let picture = try XCTUnwrap(GiftCardShareImage.render(card, link: link))
        XCTAssertEqual(picture.size.width, 1200)
        let printed = try XCTUnwrap(ReceiveView.qr(link)?.pngData())
        XCTAssertEqual(GiftCardPhoto.qrText(printed), link)
        XCTAssertNotNil(GiftCardCodec.parse(link))
    }
    /// The message stays short: one link, no message text repeated inside it.
    func testGiftCardMessageIsShort() {
        let card = MadeGiftCard(address: "o1x", micro: "5000000", design: "christmas", to: "Test", message: "Wishing you a wonderful year ahead.", created: Date(), from: "Test")
        let link = "https://parano1dworld.com/#Claim?v=2&c=abc" + GiftCardMaker.displayParams(design: "christmas", to: "Test", from: "Test", message: "")
        XCTAssertFalse(link.contains("m="))
        let text = GiftCardMessage.text(card, link: link)
        XCTAssertEqual(text.components(separatedBy: "https://").count, 2)
        XCTAssertLessThan(text.count, 300)
    }
    /// The payment step log keeps the last 40 steps, names them plainly and holds no amounts or addresses.
    func testPaymentStepTimesAreKeptAndNamed() {
        let saved = UserDefaults.standard.data(forKey: PaymentTiming.key)
        defer { UserDefaults.standard.set(saved, forKey: PaymentTiming.key) }
        UserDefaults.standard.removeObject(forKey: PaymentTiming.key)
        for _ in 0..<45 { PaymentTiming.record(op: "payment_plan", waited: 0.3, took: 1.2, ok: true) }
        let all = PaymentTiming.all()
        XCTAssertEqual(all.count, 40)
        XCTAssertEqual(all.last?.workMs, 1200)
        XCTAssertEqual(PaymentTiming.name("payment_plan"), "Review")
        XCTAssertEqual(PaymentTiming.name("payment_prefetch"), "Pre-load (Send opened)")
    }
    /// App-link shape (/gift/<design>#…) opens the same card as the classic #Claim? link; old links still work.
    func testGiftAppLinkShapeMatchesClassicLink() {
        let key = String(repeating: "ab", count: 32)
        let classic = "https://parano1dworld.com/#Claim?k=\(key)&t=Sam&f=Al&d=christmas"
        let appLink = "https://parano1dworld.com/gift/christmas#k=\(key)&t=Sam&f=Al"
        XCTAssertEqual(GiftCardCodec.parse(appLink), GiftCardCodec.parse(classic))
        XCTAssertEqual(GiftCardCodec.display(appLink)?.design, "christmas")
        XCTAssertEqual(GiftCardCodec.display(appLink)?.to, "Sam")
        XCTAssertNotNil(GiftCardCodec.parse(classic))
        XCTAssertNil(GiftCardCodec.parse("https://evil.example/gift/christmas#k=\(key)"))
        XCTAssertNil(GiftCardCodec.parse("https://parano1dworld.com/gift/christmas?k=\(key)"))
    }
    /// The claim code can be pasted alone or inside the sender's whole message.
    func testClaimCodeFromPastedMessage() {
        XCTAssertEqual(GiftCardCodec.extractCode("The claim code for your Parano1d gift card from Test: K7MQ-2XWP-9HDR"), "K7MQ2XWP9HDR")
        XCTAssertEqual(GiftCardCodec.extractCode("k7mq 2xwp 9hdr"), "K7MQ2XWP9HDR")
        XCTAssertNil(GiftCardCodec.extractCode("Hi there, no code here"))
    }

    // Gift card links open the app (30 Nov): /gift/<design> with the secret only after "#", and both kinds
    // still parse to exactly the same key, with the design and names shown.
    func testGiftCardTapToOpenLinks() throws {
        let key = Data((0..<32).map { UInt8($0 &* 7 &+ 3) })
        let params = GiftCardMaker.displayParams(design: "christmas", to: "Sam", from: "Al", message: "")
        let sealed = GiftCardMaker.cardLink(try GiftCardMaker.seal(key: key, code: "K7MQ-2XWP-9HDR"), design: "christmas") + params
        XCTAssertTrue(sealed.hasPrefix("https://parano1dworld.com/gift/christmas#v=2&c="), sealed)
        XCTAssertNil(URL(string: sealed)?.query)
        guard case .sealed(let blob)? = GiftCardCodec.parse(sealed) else { return XCTFail("sealed link did not parse") }
        XCTAssertEqual(try GiftCardCodec.open(blob: blob, code: "K7MQ-2XWP-9HDR"), key)
        XCTAssertEqual(GiftCardCodec.display(sealed)?.design, "christmas")
        XCTAssertEqual(GiftCardCodec.display(sealed)?.to, "Sam")
        let plain = GiftCardMaker.cardLink(key: key, design: "christmas") + params
        XCTAssertTrue(plain.hasPrefix("https://parano1dworld.com/gift/christmas#k="), plain)
        guard case .plain(let back)? = GiftCardCodec.parse(plain) else { return XCTFail("one-step link did not parse") }
        XCTAssertEqual(back, key)
        // Old links keep working.
        XCTAssertNotNil(GiftCardCodec.parse(GiftCardMaker.oneStepLink(key)))
    }

    // Owner's 1 Dec test: balance verified at 357,337 with sends mined at 357,342 / 357,353 / 357,360, then verified
    // at 357,367. Pending must cover exactly what the shown balance doesn't include yet, never twice.
    func testPendingFollowsTheShownBalanceHeight() {
        let me = "o1me"
        func entry(_ id: Character, _ state: String, _ total: String, finalized: UInt64? = nil) -> [String: Any] {
            var e: [String: Any] = ["txid": String(repeating: id, count: 64), "owner": me, "state": state, "local_reserved_total": total]
            if let finalized { e["finalized_height"] = NSNumber(value: finalized) }
            return e
        }
        let ledger: [String: Any] = ["entries": [entry("a", "finalized", "5009000", finalized: 357342), entry("b", "authorized", "2009000"), entry("c", "authorized", "2009000")]]
        let mined = [String(repeating: "b", count: 64): UInt64(357353), String(repeating: "c", count: 64): UInt64(357360)]
        // Balance from 357,337: all three still come off (the settled gift card funding too).
        XCTAssertEqual(PendingLedger.total(PendingLedger.outstanding(ledger, owner: me, balanceHeight: 357337, confirmed: mined)), 9_027_000)
        // Balance from 357,367 already includes all three: nothing comes off twice.
        XCTAssertEqual(PendingLedger.outstanding(ledger, owner: me, balanceHeight: 357367, confirmed: mined).count, 0)
        // Not yet in a block: still pending.
        XCTAssertEqual(PendingLedger.total(PendingLedger.outstanding(ledger, owner: me, balanceHeight: 357367, confirmed: [:])), 4_018_000)
        // Another account's payments never count here.
        XCTAssertEqual(PendingLedger.outstanding(ledger, owner: "o1other", balanceHeight: 357337, confirmed: mined).count, 0)
    }

    // Owner, 1 Dec: the Terminal look is in the official app too, with its lock-screen code choice.
    func testTerminalLookIsOffered() {
        XCTAssertEqual(DisplayStyle.read("terminal"), .terminal)
        XCTAssertTrue(AppearanceSettingsView.looks.contains { $0.tag == "terminal" })
        XCTAssertEqual(CodeRain.styleKey, "lock.codeRain.v1")
    }
    /// Fast mode sends to the nodes and straight to peers by default, a closed payment can be settled from its
    /// own coins, and those outcomes count as verified in history.
    func testFastModeDefaultsAndCoinOutcomes() {
        let key = NodeEndpoints.directPeersKey, before = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(before, forKey: key) }
        UserDefaults.standard.removeObject(forKey: key)
        XCTAssertTrue(NodeEndpoints.directPeers)
        UserDefaults.standard.set(false, forKey: key)
        XCTAssertFalse(NodeEndpoints.directPeers)
        XCTAssertTrue(NodeEndpoints.paranoidOperations.contains("payment_outcome"))
        XCTAssertTrue(LocalPaymentHistory.settledOnPhone("Completed · its coins are spent in your verified balance (block 358,300)"))
        XCTAssertTrue(LocalPaymentHistory.settledOnPhone("Didn't go through · the coins are back in your balance"))
        XCTAssertTrue(LocalPaymentHistory.settledOnPhone("In block 358,100 · inside your verified balance (block 358,200)"))
        XCTAssertFalse(LocalPaymentHistory.settledOnPhone("Authorization expired · prior settlement unknown"))
    }
    /// History keeps one stable order: an old unconfirmed payment of this phone sorts by its date, not to the top,
    /// and repeated merges never reorder rows (the list used to flash between two orders).
    func testHistoryOrderIsStable() {
        let ids=(0..<5).map { String(repeating:String("abcde".map{$0}[$0]),count:64) }
        let now=Date().timeIntervalSince1970
        let explorer:[[String:Any]]=[["txid":ids[0],"height":358460],["txid":ids[1],"height":358457],["txid":ids[2],"height":358128]]
        let local:[[String:Any]]=[["txid":ids[3],"timestamp":now-11*86400,"local_status":"Authorization expired · prior settlement unknown"],
                                  ["txid":ids[4],"timestamp":now-20]]
        let first=HistoryRows.merge(explorer,local).map { $0["txid"] as? String ?? "" }
        XCTAssertEqual(first,[ids[4],ids[0],ids[1],ids[2],ids[3]])
        for _ in 0..<20 { XCTAssertEqual(HistoryRows.merge(explorer,local).map { $0["txid"] as? String ?? "" },first) }
        // A transfer still pending stays on top however old it is; a failed one keeps its place and is tagged.
        let stuck:[[String:Any]]=[["txid":ids[3],"timestamp":now-11*86400,"local_status":"Authorized locally · settlement not verified"]]
        XCTAssertEqual(HistoryRows.merge(explorer,stuck).first?["txid"] as? String,ids[3])
        XCTAssertEqual(HistoryRows.phase(stuck[0]),"Pending")
        XCTAssertEqual(HistoryRows.phase(["txid":ids[3],"local_status":"Didn't go through · the coins are back in your balance"]),"Failed")
        XCTAssertNil(HistoryRows.phase(explorer[0]))
    }

    /// Build 230: the large-payment pause is off by default and only applies at or above the chosen amount.
    func testLargePaymentSafeguard() {
        let d = UserDefaults.standard
        let saved = (d.object(forKey: LargePaymentSafeguard.enabledKey), d.object(forKey: LargePaymentSafeguard.thresholdKey))
        defer { d.set(saved.0, forKey: LargePaymentSafeguard.enabledKey); d.set(saved.1, forKey: LargePaymentSafeguard.thresholdKey) }
        d.removeObject(forKey: LargePaymentSafeguard.enabledKey)
        XCTAssertFalse(LargePaymentSafeguard.applies(totalMicronoid: "999999999999"))
        d.set(true, forKey: LargePaymentSafeguard.enabledKey); d.set("10", forKey: LargePaymentSafeguard.thresholdKey)
        let ten = Amounts.parse("10")!
        XCTAssertTrue(LargePaymentSafeguard.applies(totalMicronoid: ten))
        XCTAssertFalse(LargePaymentSafeguard.applies(totalMicronoid: String(UInt64(ten)! - 1)))
        XCTAssertFalse(LargePaymentSafeguard.applies(totalMicronoid: nil))
        d.set("0", forKey: LargePaymentSafeguard.thresholdKey)
        XCTAssertFalse(LargePaymentSafeguard.applies(totalMicronoid: ten), "a zero threshold must not pause every payment")
    }
    /// Build 230: the health summary reports the typical time of successful steps and counts failures.
    func testSpeedSummary() {
        let now = Date()
        let rows = PaymentTiming.summary([
            .init(op: "payment_plan", waitMs: 0, workMs: 1000, ok: true, at: now),
            .init(op: "payment_plan", waitMs: 0, workMs: 3000, ok: true, at: now),
            .init(op: "payment_plan", waitMs: 0, workMs: 9000, ok: false, at: now),
            .init(op: "sync_once", waitMs: 0, workMs: 20000, ok: true, at: now)])
        XCTAssertEqual(rows.first?.op, "sync_once")
        let plan = rows.first { $0.op == "payment_plan" }
        XCTAssertEqual(plan?.failures, 1)
        XCTAssertEqual(plan?.medianSeconds, 3.0)
        XCTAssertEqual(PaymentTiming.name("sync_once"), "Chain check")
    }
    /// Build 235: receipts of every master key saved on this phone are checked, not only the open one.
    func testReceiptChecksCoverEveryLedger() throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent("ledgers-\(UUID().uuidString)",isDirectory:true)
        defer {try? FileManager.default.removeItem(at:base)}
        let open="o1mkkwhlqj7hgaljlacl7lgrs7g7vshrectev6cxw3ccuja0up9flsu9hd7m"
        let other="o1lhhsuqy5d35c3zarhnuj7kpywrke5wwsr8ukc6x8y4dvhe38vs2qzg2759"
        for name in [open,other,"o1lhhsuqy5d35c3zarhnuj7kpywrke5wwsr8ukc6x8y4dvhe38vs2qzg275q","notes",".DS_Store"] {
            try FileManager.default.createDirectory(at:base.appendingPathComponent(name),withIntermediateDirectories:true)
        }
        XCTAssertEqual(PaymentReconciliation.ledgerRoots(in:base,except:open),[other],"other valid key folders only; open key and junk skipped")
        XCTAssertEqual(PaymentReconciliation.ledgerRoots(in:base,except:other),[open])
        XCTAssertEqual(PaymentReconciliation.ledgerRoots(in:base.appendingPathComponent("missing"),except:open),[])
    }
    /// Build 235: a new payment goes before background receipt checks only while it is being filled in, and never for long.
    func testReviewFirstOnlyWhileComposing() {
        let node=DeviceNode()
        node.transactionFlowActive=true
        XCTAssertFalse(node.userTransactionFirst,"nothing filled in: receipt checks run")
        node.composingPayment=true
        if UIApplication.shared.applicationState == .active {XCTAssertTrue(node.userTransactionFirst)}
        node.transactionFlowActive=false
        XCTAssertFalse(node.userTransactionFirst,"Send closed: receipt checks run")
        node.composingPayment=false
        XCTAssertFalse(node.userTransactionFirst)
    }
    /// Build 236: the Send screen shows what is available, and what a pending payment holds, never a blanket 0.
    func testAvailableLineShowsWhatIsHeld() {
        let one=UInt64(Amounts.parse("1")!)!
        XCTAssertEqual(SendView.availableLine(total:5*one,held:0),(Amounts.format(String(5*one)) ?? "")+" available to send")
        XCTAssertEqual(SendView.availableLine(total:5*one,held:2*one),(Amounts.format(String(3*one)) ?? "")+" available to send · "+(Amounts.format(String(2*one)) ?? "")+" held by a pending payment")
        XCTAssertTrue(SendView.availableLine(total:one,held:one).hasPrefix("0 available to send · "))
        XCTAssertTrue(SendView.availableLine(total:one,held:9*one).hasPrefix("0 available to send"))
    }
    /// Build 236: a pause right after a verified block keeps the verified state (no "full sync again" on return),
    /// and the app lock doesn't cancel anything when no chain check is running.
    func testPauseKeepsFreshVerifiedState() {
        let node=DeviceNode()
        node.verifiedHeight=10; node.verifiedAt=Date()
        node.pause()
        XCTAssertEqual(node.phase,"Verified boundary")
        node.verifiedAt=Date().addingTimeInterval(-300)
        node.pause()
        XCTAssertEqual(node.phase,"Paused")
        node.pauseUnlessChainCheck()
        XCTAssertEqual(node.phase,"Paused")
    }
    /// Build 236: a network switch clears a shown failure and retries at once instead of leaving "Needs attention".
    func testNetworkChangeClearsShownFailure() {
        let node=DeviceNode()
        guard node.enabled else {return}
        node.verifiedHeight=10; node.phase="Error"; node.error="No peers"
        node.networkChanged()
        XCTAssertNil(node.error)
        XCTAssertEqual(node.phase,"Verified boundary")
    }
    /// Build 237: the key for sealed verification records is different for every app build and needs a 32-byte secret.
    func testSealKeyDiffersPerBuild() {
        let secret=Data(repeating:7,count:32)
        let first=VerifiedSeal.buildKey(secret:secret,version:"1.0|37")
        XCTAssertEqual(first?.count,64)
        XCTAssertEqual(first,VerifiedSeal.buildKey(secret:secret,version:"1.0|37"))
        XCTAssertNotEqual(first,VerifiedSeal.buildKey(secret:secret,version:"1.0|38"))
        XCTAssertNotEqual(first,VerifiedSeal.buildKey(secret:Data(repeating:8,count:32),version:"1.0|37"))
        XCTAssertNil(VerifiedSeal.buildKey(secret:Data(repeating:7,count:8),version:"1.0|37"))
    }
    /// Build 237: confirmations count up to 18 (the chain's finality depth), and saved statuses read in plain words.
    func testConfirmationCountAndPlainStatus() {
        XCTAssertEqual(PendingLedger.finalityBlocks,18)
        XCTAssertNil(PendingLedger.confirmations(mined:nil,verifiedHeight:100))
        XCTAssertNil(PendingLedger.confirmations(mined:101,verifiedHeight:100))
        XCTAssertEqual(PendingLedger.confirmations(mined:100,verifiedHeight:100),1)
        XCTAssertEqual(PendingLedger.confirmations(mined:100,verifiedHeight:104),5)
        XCTAssertEqual(PendingLedger.confirmations(mined:100,verifiedHeight:500),18)
        XCTAssertEqual(HistoryRows.displayStatus("Authorized locally · settlement not verified",confirmations:nil),"Sent · waiting for its first block")
        XCTAssertEqual(HistoryRows.displayStatus("Authorized locally · settlement not verified",confirmations:"5 of 18 confirmations"),"Confirming · 5 of 18 confirmations")
        XCTAssertEqual(HistoryRows.displayStatus("Finalized · verified on phone",confirmations:nil),"Confirmed · verified on this phone")
        XCTAssertEqual(HistoryRows.displayStatus("Completed · its coins are spent in your verified balance",confirmations:nil),"Completed · its coins are spent in your verified balance")
    }
    /// Build 237: what can be sent now is the verified coins no pending payment is using (Max sends exactly this).
    func testSpendableExcludesCoinsHeldByPendingPayments() {
        let raw:[[Any]]=[[1,"10000000"],[2,"15000000"]]
        let coins=DeviceNode.coins(raw) ?? [:]
        XCTAssertEqual(coins[2],15_000_000)
        XCTAssertEqual(DeviceNode.spendable(coins:coins,excluding:[]),25_000_000)
        XCTAssertEqual(DeviceNode.spendable(coins:coins,excluding:[1]),15_000_000)
        XCTAssertEqual(DeviceNode.spendable(coins:coins,excluding:[1,2]),0)
        let bad:[[Any]]=[[1,"x"]]
        XCTAssertNil(DeviceNode.coins(bad))
        XCTAssertNil(DeviceNode.coins(nil))
        let entries:[[String:Any]]=[["claims":["inputs":[[1,7],[4,9]]]],["claims":["exclusive":true]]]
        XCTAssertEqual(PendingLedger.inputSlots(entries),[1,4])
    }
    /// Build 236: failure reasons shown in Speed and health hide long identities.
    func testFailureReasonIsShortAndHidesIdentities() {
        let id=String(repeating:"ab",count:32)
        let text=PaymentTiming.reason(AppFailure("No pending payment \(id) for o1mkkwhlqj7hgaljlacl7lgrs7g7vshrectev6cxw3ccuja0up9flsu9hd7m"))
        XCTAssertFalse(text.contains(id)); XCTAssertFalse(text.contains("o1mkkwhlqj7"))
        XCTAssertTrue(text.hasPrefix("No pending payment"))
        XCTAssertLessThanOrEqual(PaymentTiming.reason(AppFailure(String(repeating:"x ",count:200))).count,140)
    }
    /// Build 38/237: alerts watch every wallet; an older block's result never replaces a newer one.
    /// Build 43/242: a new block between review and approval re-reviews the payment instead of failing.
    @MainActor func testNewBlockBeforeApprovalIsNotAFailure() {
        XCTAssertTrue(SendView.chainMoved(AppFailure("State advanced; synchronize and retry")))
        XCTAssertTrue(SendView.chainMoved(AppFailure("The payment review expired. Review again before signing.")))
        XCTAssertFalse(SendView.chainMoved(AppFailure("Insufficient spendable NOID")))
        XCTAssertTrue(SendView.noNetwork(AppFailure("Chain sync failed: No mainnet peers answered within 20 seconds")))
        XCTAssertFalse(SendView.noNetwork(AppFailure("State advanced; synchronize and retry")))
    }
    @MainActor func testBalanceAlertIgnoresOlderBlock() {
        let owner="o1mkkwhlqj7hgaljlacl7lgrs7g7vshrectev6cxw3ccuja0up9flsu9hd7m"
        XCTAssertTrue(AddressValidator.valid(owner))
        let d=UserDefaults.standard
        d.removeObject(forKey:"verified-balance-alert-"+owner);d.removeObject(forKey:"verified-balance-alert-height-"+owner)
        WalletActivityNotifications.observeVerifiedBalance(owner:owner,micronoid:"5000000",height:100)
        WalletActivityNotifications.observeVerifiedBalance(owner:owner,micronoid:"1000000",height:99)
        XCTAssertEqual(d.string(forKey:"verified-balance-alert-"+owner),"5000000")
        WalletActivityNotifications.observeVerifiedBalance(owner:owner,micronoid:"7000000",height:101)
        XCTAssertEqual(d.string(forKey:"verified-balance-alert-"+owner),"7000000")
        d.removeObject(forKey:"verified-balance-alert-"+owner);d.removeObject(forKey:"verified-balance-alert-height-"+owner)
    }
    /// Build 40/239: the value signed for a wallet watch list matches the alert service (SHA-256 of "wallet-watch",
    /// the token and the sorted addresses, one per line), and the setting is off by default.
    func testInstantWalletAlertsAreOptInAndSignTheExactList() {
        XCTAssertFalse(UserDefaults.standard.bool(forKey:InstantAlerts.walletEnabledKey))
        let token=String(repeating:"ab",count:32)
        XCTAssertEqual(InstantAlerts.walletTarget(token:token,addresses:[]),"cae88a76e338e95b2a3c57917c6553f968bd83c9d6ae471a9775d5e4a66c884c")
        XCTAssertEqual(InstantAlerts.walletTarget(token:token,addresses:["o1b","o1a"]),"a0a42459b583d5531ba9e8ea4f9c4b5db00110675504123b8e787a3e04ba4e0d")
        XCTAssertEqual(InstantAlerts.walletTarget(token:token,addresses:["o1a","o1b"]),InstantAlerts.walletTarget(token:token,addresses:["o1b","o1a"]))
    }
    /// Build 41/240: the Wallets page total and short address.
    func testWalletsPageTotalAndShortAddress() {
        XCTAssertNil(AccountsView.total([]))
        XCTAssertEqual(AccountsView.total([80_323_196,10_000_000]),90_323_196)
        XCTAssertNil(AccountsView.total([UInt64.max,1]))
        XCTAssertEqual(AccountsView.short("o1alh2vxnxfqa3vxqptx24a2mxn9jugwe9gdas2y4ufgeyu6gjgfhq3s5u00"),"o1alh2vx…3s5u00")
        // Adding a wallet looks for ones already used first: a balance or any history counts, a failed lookup doesn't.
        XCTAssertTrue(AccountsView.isUsed(["balance_micronoid":"1"]))
        XCTAssertTrue(AccountsView.isUsed(["balance_micronoid":"0","activity":["total":2]]))
        XCTAssertFalse(AccountsView.isUsed(["balance_micronoid":"0","activity":["total":0]]))
        XCTAssertFalse(AccountsView.isUsed([:]))
        // Every master key lists its wallets: a key with no saved list has its first wallet, used wallets come first.
        let first: [WalletAccount] = WalletProfile.listed(nil, root: "o1root")
        XCTAssertEqual(first, [WalletAccount(index: 0, address: "o1root", name: "Wallet 1", knownUsed: false)])
        XCTAssertEqual(WalletProfile.listed([], root: "o1root"), first)
        let mixed: [WalletAccount] = [WalletAccount(index: 2, address: "c", name: "C", knownUsed: false),
                                      WalletAccount(index: 0, address: "a", name: "A", knownUsed: false),
                                      WalletAccount(index: 1, address: "b", name: "B", knownUsed: true)]
        XCTAssertEqual(WalletProfile.listed(mixed, root: "a").map(\.index), [1, 0, 2])
        XCTAssertEqual(AccountsView.walletCount(1), "1 wallet")
        XCTAssertEqual(AccountsView.walletCount(3), "3 wallets")
    }
    /// Build 42/241: replies and reactions written by other Parano1d apps are read into one shape; anything else is
    /// left exactly as written.
    func testChatTextReadsRepliesAndReactions() {
        let id=String(repeating:"ab",count:32)
        let reaction="> [Blockchain Bull](paramo1d://message/\(id))\n> ↪ ItwasBlueberry:\n> Gm\n>\n\nReaction: ❤️"
        let r=ChatText.parse(reaction)
        XCTAssertEqual(r.quoteAuthor,"Blockchain Bull"); XCTAssertEqual(r.quotedMessageID,id); XCTAssertEqual(r.reaction,"❤️")
        XCTAssertEqual(r.quote,"ItwasBlueberry:\nGm"); XCTAssertEqual(r.body,""); XCTAssertEqual(r.plain,"Reacted ❤️ to Blockchain Bull")
        let reply=ChatText.parse("> [Sam](paramo1d://message/\(id))\n> hello there\n\nhi back")
        XCTAssertEqual(reply.quoteAuthor,"Sam"); XCTAssertEqual(reply.quote,"hello there"); XCTAssertEqual(reply.body,"hi back"); XCTAssertNil(reply.reaction)
        let own=ChatText.parse("↪ ItwasBlueberry:\nGm\n\nWhats up")
        XCTAssertEqual(own.quoteAuthor,"ItwasBlueberry"); XCTAssertEqual(own.quote,"Gm"); XCTAssertEqual(own.body,"Whats up")
        // Plain text, a sentence that only starts like a reaction, and other links are untouched.
        XCTAssertTrue(ChatText.parse("Just a message").isPlain); XCTAssertEqual(ChatText.parse("Just a message").body,"Just a message")
        XCTAssertNil(ChatText.parse("Reaction: I disagree with this").reaction)
        XCTAssertEqual(ChatText.parse("see [docs](https://example.com) now").body,"see [docs](https://example.com) now")
        XCTAssertEqual(ChatText.parse("as [Sam](paramo1d://message/\(id)) said").body,"as Sam said")
        // A bad message link (wrong length or characters) is never treated as one.
        XCTAssertNil(ChatText.messageLink("[Sam](paramo1d://message/zz)"))
        XCTAssertEqual(ChatText.parse("> quoted only").quote,"quoted only")
    }

    /// Parano1d mode pauses the public room (as upstream Paramo1d) without changing the Private-only choice.
    func testParano1dModePausesPublicRoomAndRestoresIt() {
        let d = UserDefaults.standard
        let oldMode = d.object(forKey: NodeEndpoints.paranoidKey), oldChat = d.object(forKey: ChatPrivacy.storageKey)
        defer { d.set(oldMode, forKey: NodeEndpoints.paranoidKey); d.set(oldChat, forKey: ChatPrivacy.storageKey) }
        d.set(false, forKey: ChatPrivacy.storageKey)
        d.set(true, forKey: NodeEndpoints.paranoidKey)
        XCTAssertTrue(ChatPrivacy.publicPaused)
        XCTAssertFalse(ChatPrivacy.enabled)
        d.set(false, forKey: NodeEndpoints.paranoidKey)
        XCTAssertFalse(ChatPrivacy.publicPaused)
        d.set(true, forKey: ChatPrivacy.storageKey)
        XCTAssertTrue(ChatPrivacy.publicPaused)
    }

    /// Build 55/251: an offline payment's time to confirm is estimated from the age of the phone's last verified block.
    func testChatLanguageIsKnownBeforeTranslating() {
        #if canImport(Translation) && !targetEnvironment(macCatalyst)
        XCTAssertEqual(ChatLanguageGuess.language(of: "デバイス・ノードの同期がエラーになります。iPadを使用しています。"), "ja")
        XCTAssertEqual(ChatLanguageGuess.language(of: "Thank you, I will run some tests on the iPad later today."), "en")
        XCTAssertNil(ChatLanguageGuess.language(of: "👍"))
        XCTAssertNil(ChatLanguageGuess.language(of: "12"))
        XCTAssertEqual(ChatLanguageGuess.base("zh-Hans"), "zh")
        XCTAssertEqual(ChatLanguageGuess.base("en_US"), "en")
        #endif
    }

    func testChatRequestsRoundTripAndRejectLookalikes() {
        let invitation = "paramo1d://contact/eyJ0ZXN0Ijp0cnVlfQ"
        let request = ChatRequest.compose(.request, note: "Hi from #parano1d", invitation: invitation)
        XCTAssertEqual(ChatRequest.parse(request), .init(kind: .request, note: "Hi from #parano1d", invitation: invitation))
        XCTAssertEqual(ChatRequest.parse(ChatRequest.compose(.accepted, invitation: invitation))?.kind, .accepted)
        XCTAssertEqual(ChatRequest.parse(ChatRequest.compose(.request, invitation: invitation))?.note, "")
        XCTAssertNil(ChatRequest.parse("Private chat request\n\nno link here"))
        XCTAssertNil(ChatRequest.parse("Hello\n\n" + invitation))
        XCTAssertNil(ChatRequest.parse("Private chat request"))
        XCTAssertNil(ChatRequest.card(["id": "a", "box_key": "b", "address": "not an address"]))
    }

    func testChatRequestCanBeWithdrawn() {
        let invitation = "paramo1d://contact/eyJ0ZXN0Ijp0cnVlfQ"
        let text = ChatRequest.compose(.withdrawn, invitation: invitation)
        XCTAssertTrue(text.hasPrefix("Private chat request withdrawn"))
        XCTAssertEqual(ChatRequest.parse(text)?.kind, .withdrawn)
        XCTAssertEqual(ChatRequest.parse(ChatRequest.compose(.request, invitation: invitation))?.kind, .request)
        XCTAssertEqual(ChatRequest.title(.withdrawn), ChatRequest.withdrawnTitle)
    }

    func testReplyFindsTheMessageItQuotes() {
        let earlier = [
            ChatText.quoteCandidate(id:"a",author:"Hana",text:"First note"),
            ChatText.quoteCandidate(id:"b",author:"Hana",text:"Device node sync shows an error on my iPad."),
            ChatText.quoteCandidate(id:"c",author:"Bull",text:"Device node sync shows an error on my iPad.")]
        let reply = CommunityReply.compose(quote:CommunityReply.quote(name:"Hana",message:"Device node sync shows an error on my iPad."),draft:"Thanks, testing now")
        XCTAssertEqual(ChatText.quotedTarget(of:reply,in:earlier[...]),"b")
        XCTAssertNil(ChatText.quotedTarget(of:reply,in:earlier[..<1]))
        XCTAssertNil(ChatText.quotedTarget(of:"Plain message",in:earlier[...]))
        let shortened = CommunityReply.compose(quote:CommunityReply.quote(name:"Bull",message:"Device node sync…"),draft:"ok")
        XCTAssertEqual(ChatText.quotedTarget(of:shortened,in:earlier[...]),"c")
    }

    func testTabRowsMoveAndKeepEveryTab() {
        let tabs = TabLayout.defaults
        let moved = TabLayout.moving(tabs, from: IndexSet(integer: 2), to: 0)
        XCTAssertEqual(moved, [tabs[2], tabs[0], tabs[1]])
        XCTAssertEqual(Set(moved), Set(tabs))
        XCTAssertEqual(TabLayout.moving(tabs, from: IndexSet(integer: 5), to: 0), tabs)
        XCTAssertEqual(TabLayout.read(TabLayout.encoded(moved)), moved)
    }

    func testOfflinePaymentWindow() {
        XCTAssertEqual(PaymentWindow.lastBlock(planHeight: 368_050), 368_064)
        XCTAssertEqual(PaymentWindow.lastBlock(planHeight: 368_064), 368_208)
        let now = Date()
        // Verified 8 minutes ago with 14 blocks (7 minutes) left: already over, so it must be refused.
        let late = PaymentWindow.secondsLeft(planHeight: 368_050, verifiedAt: now.addingTimeInterval(-480), now: now)
        XCTAssertEqual(late ?? 0, -60, accuracy: 0.5)
        XCTAssertTrue((late ?? 0) < PaymentWindow.minimumOffline)
        // Verified a minute ago at the start of a period: about 71 minutes left.
        let early = PaymentWindow.secondsLeft(planHeight: 368_064, verifiedAt: now.addingTimeInterval(-60), now: now)
        XCTAssertEqual(early ?? 0, 144 * 30 - 60, accuracy: 0.5)
        XCTAssertNil(PaymentWindow.secondsLeft(planHeight: 368_064, verifiedAt: nil))
        XCTAssertEqual(PaymentWindow.roughly(2_400), "about 40 min")
    }

    /// Auto-translate shows the translation, "Show original" brings the sender's text back, and no translation leaves it unchanged.
    func testChatTranslationDisplay() {
        XCTAssertEqual(ChatTextView.shown("Hola", translation: "Hello", original: false), "Hello")
        XCTAssertEqual(ChatTextView.shown("Hola", translation: "Hello", original: true), "Hola")
        XCTAssertEqual(ChatTextView.shown("Hi", translation: nil, original: false), "Hi")
        XCTAssertEqual(ChatTranslation.autoKey, "chat.autoTranslate.v1")
    }
}
