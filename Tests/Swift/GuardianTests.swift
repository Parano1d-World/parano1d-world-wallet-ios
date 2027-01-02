import XCTest
import PDFKit
@testable import Paranoid

@MainActor final class GuardianTests: XCTestCase {
    private let noid: UInt64 = 1_000_000
    private func limits(_ amount: UInt64 = 1000, hours: UInt64 = 24, cap: UInt64 = 10, pocket: UInt64 = 0, days: Int = 365) -> Result<GuardianRules.Limits, AppFailure> {
        GuardianRules.limits(amount: amount * noid, tip: 450_000, hours: hours, capPercent: cap, pocket: pocket * noid, checkInDays: days)
    }
    private func key(_ n: UInt8) -> Data { Data(repeating: n, count: 32) }
    private func address(_ n: UInt8) async throws -> String { try await NativeCore.shared.address(master: key(n)) }
    /// A vault built by the same core the app uses.
    private func vault(approved: String? = nil) async throws -> GuardianRecord {
        let owner = try await NativeCore.shared.call(["op": "guardian_key", "vault_index": 0], master: key(7))["address"] as? String ?? ""
        let safe = try await address(8)
        guard case .success(let l) = limits() else { throw AppFailure("limits") }
        var terms: [String: Any] = ["vault_key": owner, "safe": safe, "now": 450_000, "deadline": l.deadline, "delay_blocks": l.delay, "pocket": "0", "max_payout": String(l.cap), "max_fee": String(l.fee)]
        if let approved { terms["approved"] = approved }
        let made = try await NativeCore.shared.call(["op": "guardian_create", "terms": terms])
        let opening = made["opening"] as? String ?? "", id = made["vault"] as? String ?? ""
        return GuardianRecord(id: id, name: "Savings é", root: "r", index: 0, first: opening, opening: opening, address: id, safe: safe, heir: nil, approved: approved,
                              deadline: l.deadline, delay: l.delay, pocket: "0", cap: String(l.cap), maxFee: String(l.fee), smallest: String(l.smallest), created: Date())
    }
    func testLimitsAreTheOnesShown() {
        guard case .success(let l) = limits() else { return XCTFail() }
        XCTAssertEqual(l.delay, 2880); XCTAssertEqual(l.deadline, 450_000 + 365 * 2880); XCTAssertEqual(l.cap, 100 * noid); XCTAssertEqual(l.fee, noid)
        XCTAssertEqual(l.smallest, l.deadline + l.delay + 1)
    }
    func testBadSettingsAreRefused() {
        for bad in [limits(hours: 0), limits(hours: 8761), limits(cap: 101), limits(days: 29), limits(days: 1826), limits(1), limits(pocket: 200), limits(cap: 0, pocket: 5), limits(hours: 720, days: 30)] {
            if case .success = bad { XCTFail("accepted") }
        }
        if case .success = GuardianRules.limits(amount: 1000 * noid, tip: 0, hours: 24, capPercent: 10, pocket: 0, checkInDays: 365) { XCTFail("no chain yet") }
    }
    /// Every preset must make a vault the real core accepts, from small to very large.
    func testEveryPresetMakesAVaultTheCoreAccepts() async throws {
        let owner = try await NativeCore.shared.call(["op": "guardian_key", "vault_index": 3], master: key(7))["address"] as? String ?? "", safe = try await address(8)
        for p in GuardianRules.presets { for amount: UInt64 in [5, 50, 1000, 10_000_000] {
            guard case .success(let l) = GuardianRules.limits(amount: amount * noid, tip: 450_000, hours: p.hours, capPercent: p.cap, pocket: 0, checkInDays: p.checkIn) else { return XCTFail("\(p.id) \(amount)") }
            let made = try await NativeCore.shared.call(["op": "guardian_create", "terms": ["vault_key": owner, "safe": safe, "now": 450_000, "deadline": l.deadline, "delay_blocks": l.delay, "pocket": "0", "max_payout": String(l.cap), "max_fee": String(l.fee)]])
            XCTAssertEqual(made["smallest_withdrawal"] as? String, String(l.smallest))
        } }
    }
    func testCardGoesThereAndBackAndFitsItsCode() async throws {
        let other = try await address(9), v = try await vault(approved: other), text = GuardianRules.card(v)
        XCTAssertLessThan(text.utf8.count, 2900); XCTAssertNotNil(GuardianCardFile.qr(text))
        let card = try XCTUnwrap(GuardianRules.read(card: "Some words\n" + text + "\n"))
        XCTAssertEqual(card, GuardianRules.Card(first: v.first, opening: v.opening, name: "Savings é", index: 0, approved: other))
        XCTAssertNil(GuardianRules.read(card: "hello")); XCTAssertNil(GuardianRules.read(card: String(text.dropLast(40)) + "."))
        XCTAssertFalse(text.contains(key(7).map { String(format: "%02x", $0) }.joined()))
        XCTAssertGreaterThan(try Data(contentsOf: GuardianCardFile.pdf(v)).count, 2000)
    }
    func testACountdownThisPhoneDidNotStartRaisesTheAlarm() async throws {
        var v = try await vault(); let thief = try await address(9)
        XCTAssertNil(v.alarm)
        v.state = "countdown"; v.unlock = 453_000; v.tip = 450_200
        v.events = [GuardianEvent(action: "announce", to: thief, amount: "453000", fee: "20000", txid: "aa", height: 450_100, mine: false)]
        XCTAssertEqual(v.alarm?.to, thief); XCTAssertEqual(v.blocksLeft, 2799); XCTAssertEqual(v.destination, thief)
        XCTAssertNotNil(GuardianStore.alertText(v.events[0], vault: v))
        v.confirmed = ["aa"]; XCTAssertNil(v.alarm)
        v.confirmed = []; v.events[0].mine = true; XCTAssertNil(v.alarm); XCTAssertNil(GuardianStore.alertText(v.events[0], vault: v))
    }
    func testVaultsSurviveARestartAndAnUnreadableFileIsNeverOverwritten() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), url = folder.appendingPathComponent("vaults.json")
        let v = try await vault(), store = GuardianStore(file: GuardianFile(url: url))
        try store.add(v); XCTAssertThrowsError(try store.add(v)); try store.change(v.id) { $0.name = "Trip" }
        XCTAssertEqual(GuardianStore(file: GuardianFile(url: url)).vault(v.id)?.name, "Trip")
        try store.change(v.id) { $0.coin = GuardianCoin(slot: 1, amount: "5", creation_id: "2") }; XCTAssertThrowsError(try store.remove(v.id), "never drop a vault with money in it")
        XCTAssertEqual(store.nextIndex(root: "r"), 1); XCTAssertEqual(store.nextIndex(root: "other"), 0)
        try Data("damaged".utf8).write(to: url)
        let broken = GuardianStore(file: GuardianFile(url: url)); XCTAssertThrowsError(try broken.add(v))
        XCTAssertEqual(try Data(contentsOf: url), Data("damaged".utf8))
    }
    func testAVaultCodeIsNeededAndKeptOnlyOnThisPhone() async throws {
        let code = try GuardianCode.make(); XCTAssertEqual(GuardianCode.groups(code).count, 8)
        XCTAssertEqual(GuardianCode.clean(GuardianCode.groups(code).joined(separator: " - ").uppercased()), code)
        XCTAssertNil(GuardianCode.clean("abcd")); XCTAssertNil(GuardianCode.clean(String(repeating: "z", count: 32)))
        func key(_ c: String?) async throws -> String { var r: [String: Any] = ["op": "guardian_key", "vault_index": 0]; if let c { r["vault_code"] = c }; return try await NativeCore.shared.call(r, master: self.key(7))["address"] as? String ?? "" }
        let plain = try await key(nil), coded = try await key(code), other = try await key(try GuardianCode.make())
        XCTAssertEqual(Set([plain, coded, other]).count, 3)
        var v = try await vault(); let same = v; v.lockKind = .typed
        XCTAssertEqual(GuardianRules.read(card: GuardianRules.card(v))?.lock, .typed); XCTAssertEqual(GuardianRules.read(card: GuardianRules.card(v))?.index, 0)
        v.lockKind = .code; XCTAssertEqual(GuardianRules.read(card: GuardianRules.card(v))?.lock, .code); XCTAssertEqual(GuardianRules.read(card: GuardianRules.card(same))?.lock, .wallet)
        XCTAssertFalse(GuardianRules.card(v).contains(code)); XCTAssertGreaterThan(GuardianRules.score(v, alerts: true).value, GuardianRules.score(same, alerts: true).value)
    }
    func testDeepLockLeavesOnlyAClawBack() {
        let p = GuardianRules.presets.first { $0.id == "deep" }!
        guard case .success(let l) = GuardianRules.limits(amount: 1000 * noid, tip: 450_000, hours: p.hours, capPercent: p.cap, pocket: 0, checkInDays: p.checkIn) else { return XCTFail() }
        XCTAssertEqual(l.cap, 0); XCTAssertEqual(l.pocket, 0)
    }
    /// The core itself refuses to plan anything but the claw back, whatever a screen offers.
    func testASealedVaultCannotPayAnyone() async throws {
        let owner = try await NativeCore.shared.call(["op": "guardian_key", "vault_index": 0], master: key(7))["address"] as? String ?? "", safe = try await address(8), thief = try await address(9)
        guard case .success(let l) = limits(cap: 0) else { return XCTFail() }
        let o = try await NativeCore.shared.call(["op": "guardian_create", "terms": ["vault_key": owner, "safe": safe, "now": 450_000, "deadline": l.deadline, "delay_blocks": l.delay, "pocket": "0", "max_payout": String(l.cap), "max_fee": String(l.fee)]])["opening"] as? String ?? ""
        let chain: [String: Any] = ["tip": 450_100, "epoch_anchor": String(repeating: "03", count: 32), "slot": 5, "amount": "1000000000", "creation_id": "9", "free_slots": [6, 7], "fee": "20000"]
        for act in [["action": "announce", "to": thief], ["action": "withdraw", "to": thief, "amount": "1"], ["action": "instant", "amount": "1"]] {
            do { _ = try await NativeCore.shared.call(["op": "guardian_plan", "opening": o, "chain": chain, "do": act]); XCTFail("planned \(act)") } catch {}
        }
        let back = try await NativeCore.shared.call(["op": "guardian_plan", "opening": o, "chain": chain, "do": ["action": "claw_back"]])["review"] as? [String: Any]
        XCTAssertEqual(back?["to"] as? String, safe); XCTAssertEqual(back?["left_in_vault"] as? String, "0")
    }
    func testThePaperSafeIsProvedByTypingIt() async throws {
        let paper = try await PaperSafe.make(); XCTAssertEqual(paper.groups.count, 16); XCTAssertEqual(paper.groups.joined().count, 64)
        let typed = try await PaperSafe.address(typed: paper.groups.joined(separator: "  \n").uppercased()); XCTAssertEqual(typed, paper.address)
        var wrong = paper.groups; wrong[3] = wrong[3] == "0000" ? "1111" : "0000"
        let other = try await PaperSafe.address(typed: wrong.joined()); XCTAssertNotEqual(other, paper.address)
        do { _ = try await PaperSafe.address(typed: "abcd"); XCTFail() } catch {}
    }
    func testAPendingCallLapsesOnlyWhenItCannotLandAnyMore() {
        func p(_ action: String) -> GuardianPending { GuardianPending(action: action, to: "", amount: "0", txid: "", intent: "", height: 100, next: nil) }
        XCTAssertEqual(p("announce").lapsesAt, 122); XCTAssertEqual(p("claw_back").lapsesAt, 240)
    }
    func testTheInvitationCarriesNothingAndItsFileIsInTheApp() throws {
        XCTAssertEqual(GuardianInvitation.page.absoluteString, "https://parano1dworld.com/heir")
        XCTAssertNotNil(GuardianInvitation.file); XCTAssertNotNil(UIImage(named: "GuardianInvite"))
    }
    func testTheVaultTabIsOfferedAndNothingElseMoved() {
        XCTAssertTrue(TabLayout.choices.contains(.vault)); XCTAssertEqual(TabLayout.defaults, [.nfts, .giftCards, .chat]); XCTAssertTrue(WalletTab.walletTools.contains(.vault))
    }
    func testRemindersComeBeforeTheCountdownEndsAndBeforeTheCheckInDate() async throws {
        var v = try await vault(); let now = Date()
        v.tip = 450_000; v.checked = now; v.coin = GuardianCoin(slot: 1, amount: "1000000000", creation_id: "1")
        XCTAssertEqual(GuardianStore.reminders(v, now: now).count, 3, "30, 7 and 1 days before the check-in date")
        v.state = "countdown"; v.unlock = 452_880
        v.events = [GuardianEvent(action: "announce", to: v.safe, amount: "452880", fee: "20000", txid: "aa", height: 450_000, mine: false)]
        let warned = GuardianStore.reminders(v, now: now).filter { $0.id.hasSuffix("h") }
        XCTAssertEqual(warned.map { Int($0.at.timeIntervalSince(now) / 3600) }, [12, 23])
        v.events[0].mine = true
        XCTAssertEqual(GuardianStore.reminders(v, now: now).filter { $0.id.hasSuffix("ready") }.count, 1)
        v.closed = true; XCTAssertTrue(GuardianStore.reminders(v, now: now).isEmpty)
    }
    func testTheWorldOpensWithItsInAppRulesAndNothingFromTheWallet() {
        XCTAssertEqual(WorldGame.address.absoluteString, "https://world.parano1dworld.com/?app=ios")
        XCTAssertFalse(WorldGame.shared.isOpen)
    }
    func testTheWorldOpensAboveTheAppAndGivesTheScreenBack() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let windows = scene.windows.count
        // Other tests switch Offline mode on. The game opens only while it is off.
        let d = UserDefaults.standard, was = d.object(forKey: "offlineMode"); d.set(false, forKey: "offlineMode"); defer { d.set(was, forKey: "offlineMode") }
        func settled(_ done: () -> Bool) async throws { for _ in 0..<40 where !done() { try await Task.sleep(for: .milliseconds(250)) } }
        WorldGame.shared.open(); XCTAssertTrue(WorldGame.shared.isOpen); XCTAssertEqual(scene.windows.count, windows + 1)
        try await Task.sleep(for: .seconds(1))
        let game = try XCTUnwrap(scene.windows.max { $0.windowLevel < $1.windowLevel })
        try await settled { WorldGame.shared.web.window === game }
        XCTAssertTrue(WorldGame.shared.web.window === game, "the game itself is on screen, in the app; offline: \(d.bool(forKey: "offlineMode"))")
        d.set(true, forKey: "offlineMode"); try await settled { WorldGame.shared.web.window == nil }
        XCTAssertNil(WorldGame.shared.web.window, "Offline mode takes the game off the screen"); d.set(false, forKey: "offlineMode")
        WorldGame.shared.makeRoom(locked: true, waiting: false); XCTAssertFalse(game.isHidden, "locking alone never closes the game")
        WorldGame.shared.makeRoom(locked: true, waiting: true); XCTAssertTrue(game.isHidden, "a waiting question shows the lock screen")
        WorldGame.shared.makeRoom(locked: false, waiting: true); XCTAssertTrue(game.isHidden)
        WorldGame.shared.makeRoom(locked: false, waiting: false); XCTAssertFalse(game.isHidden)
        WorldGame.shared.close(); XCTAssertFalse(WorldGame.shared.isOpen); XCTAssertTrue(game.isHidden)
    }
    /// A card can come from anyone. It may be watched, but this phone never offers to put money in it.
    func testAVaultFromACardIsNeverFundedFromHere() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("v.json"), store = GuardianStore(file: GuardianFile(url: url))
        var v = try await vault(); v.cardSaved = true; v.madeHere = false; try store.add(v)
        do { try await store.proveBeforeFunding(v.id); XCTFail("funded a vault from a card") } catch {}
        try store.change(v.id) { $0.madeHere = true }; try await store.proveBeforeFunding(v.id)
        try store.change(v.id) { $0.cardSaved = false }
        do { try await store.proveBeforeFunding(v.id); XCTFail("funded before the card was saved") } catch {}
        try store.change(v.id) { $0.cardSaved = true; $0.address = v.safe }
        do { try await store.proveBeforeFunding(v.id); XCTFail("funded a damaged record") } catch {}
    }
    @MainActor func testOnlyFactsFromMomentsAgoAreReused() {
        let now = Date()
        XCTAssertTrue(GuardianStore.recent(now.addingTimeInterval(-5), now: now))
        XCTAssertFalse(GuardianStore.recent(now.addingTimeInterval(-16), now: now))
        XCTAssertFalse(GuardianStore.recent(now.addingTimeInterval(60), now: now), "a clock set back is never trusted")
        XCTAssertLessThan(GuardianStore.pause(waiting: true), GuardianStore.pause(waiting: false))
    }

    // MARK: build 163
    func testTheTripwireWarnsOnlyWhenItsNoidLeaves() throws {
        let store = try XCTUnwrap(UserDefaults(suiteName: "guardian-tripwire-test")); store.removePersistentDomain(forName: "guardian-tripwire-test")
        let wire = GuardianTripwire(address: "o1x", name: "Spare", amount: 5 * noid, set: Date(), height: 100)
        XCTAssertNil(wire.seeing(5 * noid, at: 101).tripped, "untouched"); XCTAssertNil(wire.seeing(9 * noid, at: 101).tripped, "more arrived")
        XCTAssertNil(wire.seeing(0, at: 100).tripped, "not a newer block"); XCTAssertNil(wire.seeing(0, at: 99).tripped, "an older block")
        let hit = wire.seeing(5 * noid - 1, at: 101); XCTAssertNotNil(hit.tripped); XCTAssertEqual(hit.seeing(9 * noid, at: 200), hit, "stays raised until the owner answers")
        GuardianTripwire.save(hit, store); XCTAssertEqual(GuardianTripwire.load(store)?.address, "o1x"); XCTAssertNotNil(GuardianTripwire.load(store)?.tripped)
        GuardianTripwire.save(nil, store); XCTAssertNil(GuardianTripwire.load(store))
    }
    func testClawBackAllTakesOnlyVaultsThisPhoneCanBringHome() async throws {
        var v = try await vault(); v.coin = GuardianCoin(slot: 1, amount: "5000000", creation_id: "1"); v.tip = 450_100
        XCTAssertEqual(GuardianAllView.ready([v]).count, 1)
        let edits: [(inout GuardianRecord) -> Void] = [{ $0.root = nil }, { $0.coin = nil }, { $0.closed = true }, { $0.tip = $0.deadline }, { $0.pending = GuardianPending(action: "claw_back", to: "", amount: "1", txid: "t", intent: "", height: 1, next: nil) }, { $0.lockKind = .typed }]
        for edit in edits { var x = v; edit(&x); XCTAssertEqual(GuardianAllView.ready([x]).count, 0) }
        var typed = v; typed.lockKind = .code; XCTAssertEqual(GuardianAllView.ready([typed], code: { _ in true }).count, 1)
    }
    func testTheLockScreenCountdownSaysWhatIsHappeningAndNothingMore() async throws {
        var v = try await vault(); v.coin = GuardianCoin(slot: 1, amount: "5000000", creation_id: "1"); v.tip = 450_200; v.checked = Date()
        XCTAssertNil(GuardianCountdown.plan(v)); v.state = "countdown"; v.unlock = 453_000
        v.events = [GuardianEvent(action: "announce", to: v.safe, amount: "453000", fee: "20000", txid: "aa", height: 450_100, mine: false)]
        let p = try XCTUnwrap(GuardianCountdown.plan(v)); XCTAssertTrue(p.theft); XCTAssertEqual(p.end.timeIntervalSinceNow, 2800 * 30, accuracy: 60)
        XCTAssertFalse((p.title + p.detail).contains(v.name)); XCTAssertFalse((p.title + p.detail).contains("o1"))
        v.events[0].mine = true; XCTAssertEqual(GuardianCountdown.plan(v)?.theft, false)
        v.pending = GuardianPending(action: "claw_back", to: "", amount: "1", txid: "t", intent: "", height: 1, next: nil); XCTAssertNil(GuardianCountdown.plan(v)); v.pending = nil
        v.tip = 453_001; XCTAssertNil(GuardianCountdown.plan(v))
    }
    func testCheckingAVaultCardShowsTheRulesTheNetworkEnforces() async throws {
        let v = try await vault(), card = try XCTUnwrap(GuardianRules.read(card: GuardianRules.card(v)))
        let f = try await GuardianCheckView.rules(card, tip: 450_100, coins: [])
        XCTAssertEqual(f.address, v.address); XCTAssertEqual(f.safe, v.safe); XCTAssertEqual(f.cap, v.cap); XCTAssertEqual(f.delay, v.delay); XCTAssertEqual(f.deadline, v.deadline); XCTAssertNil(f.heir)
    }

    // MARK: build 164
    func testAGiftCardCanOnlyGoIntoAnEmptyVaultOfYourOwn() async throws {
        var v = try await vault(); v.madeHere = true; v.cardSaved = true; v.tip = 450_100
        XCTAssertTrue(GiftCardClaimView.takesGifts(v))
        let edits: [(inout GuardianRecord) -> Void] = [{ $0.madeHere = nil }, { $0.root = nil }, { $0.cardSaved = false }, { $0.closed = true }, { $0.coin = GuardianCoin(slot: 1, amount: "1", creation_id: "1") }, { $0.opening = "00" }, { $0.tip = $0.deadline }]
        for edit in edits { var x = v; edit(&x); XCTAssertFalse(GiftCardClaimView.takesGifts(x)) }
        let least = 2 * ((UInt64(v.maxFee) ?? 0) + (UInt64(v.smallest) ?? 0))
        XCTAssertTrue(GiftCardClaimView.enough(least, for: v)); XCTAssertFalse(GiftCardClaimView.enough(least - 2, for: v)); XCTAssertFalse(GiftCardClaimView.enough(0, for: v))
    }
    func testTheWatchGetsNoAmountOrAddressAndOnlyRunningCountdowns() async throws {
        let on = UserDefaults.standard.bool(forKey: GuardianStore.switchKey); UserDefaults.standard.set(true, forKey: GuardianStore.switchKey); defer { UserDefaults.standard.set(on, forKey: GuardianStore.switchKey) }
        var v = try await vault(); v.coin = GuardianCoin(slot: 1, amount: "987654321", creation_id: "1"); v.tip = 450_200; v.checked = Date()
        XCTAssertTrue(WatchBridge.vaultRows([v]).isEmpty); v.state = "countdown"; v.unlock = 453_000
        v.events = [GuardianEvent(action: "announce", to: v.safe, amount: "453000", fee: "20000", txid: "aa", height: 450_100, mine: false)]
        let row = try XCTUnwrap(WatchBridge.vaultRows([v]).first); XCTAssertEqual(row["theft"] as? Bool, true); XCTAssertEqual(Set(row.keys), ["id", "name", "theft", "end"])
        XCTAssertFalse("\(row)".contains("987654321")); XCTAssertFalse("\(row)".contains(v.safe)); v.root = nil; XCTAssertTrue(WatchBridge.vaultRows([v]).isEmpty)
    }
    func testATokenOrNFTIsNeverSentToAVault() {
        let vaults: Set<String> = ["o1vault"]
        for request in [["action": "transfer_nft", "recipient": "o1vault", "serial": "1"], ["action": "transfer_token", "recipient": "o1vault", "units": "5"]] { XCTAssertTrue(GuardianStore.wouldStrand(request, vaults: vaults)) }
        XCTAssertFalse(GuardianStore.wouldStrand(["action": "transfer_nft", "recipient": "o1friend"], vaults: vaults))
    }

    // MARK: build 165
    func testAVaultsOlderAddressesStayBlockedAndOldSavedVaultsStillOpen() async throws {
        var v = try await vault(); let first = v.id; v.formerAddresses = ["o1second"]; v.address = "o1third"
        XCTAssertEqual(Set(v.everyAddress), [first, "o1second", "o1third"])
        for to in v.everyAddress { XCTAssertTrue(GuardianStore.wouldStrand(["action": "transfer_nft", "recipient": to], vaults: Set(v.everyAddress))) }
        // A vault saved before this build has no such list and must still open.
        v.formerAddresses = nil; let saved = try JSONEncoder().encode(v); XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("\"formerAddresses\""))
        XCTAssertEqual(try JSONDecoder().decode(GuardianRecord.self, from: saved), v)
    }
    func testAnotherVaultLikeThisOneIsNeverMoreGenerous() async throws {
        var v = try await vault(); v.tip = 450_000; v.planned = String(1000 * noid)
        XCTAssertEqual(GuardianSetupView.percent(v), 10); XCTAssertEqual(GuardianSetupView.daysLeft(v), 365)
        v.planned = String(1001 * noid); XCTAssertEqual(GuardianSetupView.percent(v), 9, "rounded down"); v.planned = nil; XCTAssertEqual(GuardianSetupView.percent(v), 0)
        v.tip = v.deadline; XCTAssertEqual(GuardianSetupView.daysLeft(v), 30)
    }
    func testTheLockedCopyOfASafeOpensOnlyWithItsPassword() throws {
        let text = try PaperWalletCodec.encrypt(key: key(8), password: "correct horse 9"), hex = key(8).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(try PaperWalletCodec.decrypt(text, password: "correct horse 9"), key(8)); XCTAssertThrowsError(try PaperWalletCodec.decrypt(text, password: "correct horse 8"))
        XCTAssertFalse(text.contains(hex)); XCTAssertNotNil(GuardianCardFile.qr(text)); XCTAssertThrowsError(try PaperWalletCodec.encrypt(key: key(8), password: "short"))
    }

    // MARK: build 166
    /// Every try in "Play the thief" is judged by the real rules, in both stages, and the sums add up.
    func testTheThiefGetsOnlyTheSmallStartingPayment() async throws {
        let h = GuardianHeist(); await h.begin(); XCTAssertEqual(h.stage, .idle)
        for m in [GuardianHeist.Move.all, .piece, .redirect] { await h.run(m) }; XCTAssertEqual(h.refused, [.all, .piece, .redirect]); XCTAssertEqual(h.stage, .idle)
        await h.run(.early); XCTAssertEqual(h.refused.count, 3, "not on offer yet")
        await h.run(.start); XCTAssertEqual(h.stage, .counting); XCTAssertLessThan(h.taken, 2 * noid); XCTAssertEqual(h.limit, 100 * noid)
        for m in [GuardianHeist.Move.early, .another] { await h.run(m) }; XCTAssertEqual(h.refused, [.early, .another])
        await h.run(.wait); XCTAssertEqual(h.stage, .caught); XCTAssertEqual(h.taken + h.kept + 2 * GuardianHeist.fee, GuardianHeist.amount)
    }
    func testATheftReportNamesOnlyTheThiefsCalls() async throws {
        var v = try await vault(); v.tip = 453_000; v.checked = Date(); let thief = try await address(9), friend = try await address(10)
        func e(_ a: String, _ to: String, _ n: String, _ id: String, mine: Bool) -> GuardianEvent { GuardianEvent(action: a, to: to, amount: n, fee: "20000", txid: id, height: 450_100, mine: mine) }
        v.events = [e("announce", friend, "1500000", "a1", mine: true), e("withdraw", friend, "9000000", "a2", mine: true)]; XCTAssertNil(GuardianReport.facts(v)); XCTAssertThrowsError(try GuardianReport.pdf(v))
        v.events += [e("announce", thief, "1504081", "b1", mine: false)]; XCTAssertEqual(GuardianReport.facts(v)?.lost, 1_504_081)
        v.confirmed = ["b1"]; XCTAssertNil(GuardianReport.facts(v), "the owner said it was them"); v.confirmed = []
        v.events += [e("withdraw", thief, "3000000", "b2", mine: false), e("claw_back", v.safe, "900000000", "c1", mine: true)]
        let f = try XCTUnwrap(GuardianReport.facts(v)); XCTAssertEqual(f.thief, [thief]); XCTAssertEqual(f.lost, 4_504_081); XCTAssertEqual(f.calls.map(\.txid), ["b1", "b2"]); XCTAssertEqual(f.saved?.txid, "c1")
        let text = try XCTUnwrap(PDFDocument(url: GuardianReport.pdf(v))?.string).filter { !$0.isWhitespace }
        XCTAssertTrue(text.contains(thief)); XCTAssertTrue(text.contains("b2")); XCTAssertFalse(text.contains(v.safe), "the safe stays out"); XCTAssertFalse(text.contains(friend)); XCTAssertFalse(text.contains(v.name.filter { !$0.isWhitespace }))
    }

    // MARK: build 167
    /// The same lines the alert service signs for, and nothing in them but addresses, blocks and a public transaction ID.
    func testVaultAlertsSignTheExactList() {
        let token = String(repeating: "ab", count: 32), a = InstantAlerts.VaultWatch(address: "o1a", since: 100, mine: String(repeating: "a", count: 64)), b = InstantAlerts.VaultWatch(address: "o1b", since: 100, mine: nil)
        XCTAssertEqual(InstantAlerts.vaultTarget(token: token, vaults: []), "89ea882995504b558d04814d426da6a4b3bcbb3fff0f86313de502f2a64e9e1d"); XCTAssertEqual(InstantAlerts.vaultTarget(token: token, vaults: [b, a]), "0e535d31a66b58b89d6b92727d414226694ee752245016b249165e2ad0b450af")
        XCTAssertFalse(UserDefaults.standard.bool(forKey: InstantAlerts.vaultEnabledKey), "off until the owner turns it on")
    }
    /// While the owner's own withdrawal is on its way, the vault's next address is watched too, so there is no gap.
    func testTheWatchListCoversTheNextAddressAndNamesTheOwnersCall() async throws {
        var v = try await vault(); v.coin = GuardianCoin(slot: 5, amount: String(1000 * noid), creation_id: "9"); v.tip = 450_100
        let store = GuardianStore(file: GuardianFile(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        try store.add(v); var list = await store.watchList(); XCTAssertEqual(list, [.init(address: v.address, since: 450_100, mine: nil)])
        let made = try await NativeCore.shared.call(["op": "guardian_plan", "opening": v.opening, "chain": ["tip": 450_100, "epoch_anchor": String(repeating: "03", count: 32), "slot": 5, "amount": String(1000 * noid), "creation_id": "9", "free_slots": [6, 7], "fee": "20000"], "do": ["action": "announce", "to": try await address(9)]])
        let r = try XCTUnwrap(made["review"] as? [String: Any]), txid = try XCTUnwrap(r["txid"] as? String)
        try store.change(v.id) { $0.pending = GuardianPending(action: "announce", to: "o1x", amount: "1", txid: txid, intent: "00", height: 450_101, next: r["next_opening"] as? String) }
        list = await store.watchList(); XCTAssertEqual(list, [.init(address: v.address, since: 450_100, mine: txid), .init(address: try XCTUnwrap(r["next_vault"] as? String), since: 450_100, mine: nil)])
        try store.change(v.id) { $0.closed = true }; list = await store.watchList(); XCTAssertTrue(list.isEmpty)
    }

    // MARK: build 168
    /// The game stays on its own site, keeps its in-app rules and gets no second window.
    func testTheGameCantLeaveItsSiteOrDropItsRules() {
        func go(_ s: String, main: Bool = true, tapped: Bool = false) -> WorldGame.Step { WorldGame.step(URL(string: s), mainFrame: main, tapped: tapped) }
        XCTAssertEqual(go("https://world.parano1dworld.com/?app=ios"), .allow); XCTAssertEqual(go("https://world.parano1dworld.com/?app=ios#home"), .allow)
        for s in ["https://world.parano1dworld.com/", "https://world.parano1dworld.com/?app=web", "https://world.parano1dworld.com/?app=ios&app=web"] { XCTAssertEqual(go(s), .restart, s) }
        for s in ["http://world.parano1dworld.com/?app=ios", "https://world.parano1dworld.com.evil.com/?app=ios", "https://a@world.parano1dworld.com/?app=ios", "https://world.parano1dworld.com:8443/?app=ios", "https://parano1dworld.com/", "file:///etc/passwd", "javascript:alert(1)", "paramo1d://pay?to=o1x&amount=5", "data:text/html,x"] { XCTAssertEqual(go(s), .refuse, s) }
        for s in ["https://x.com/a", "https://parano1dworld.com/#Swap", "https://parano1dworld.com/#Staking", "https://parano1dworld.com/#Film", "https://parano1dworld.com/", "https://parano1dworld.com/?x=1#Send", "https://evil.com/#Send", "http://parano1dworld.com/#Send"] { XCTAssertEqual(go(s, tapped: true), .outside, s); XCTAssertEqual(go(s), .refuse, s) }
        for p in WorldPlace.allCases { XCTAssertEqual(go("https://parano1dworld.com/#" + p.rawValue, tapped: true), .app(p)); XCTAssertEqual(go("https://parano1dworld.com/#" + p.rawValue), .refuse, "only a tap opens it") }
        XCTAssertEqual(go("https://x.com/intent/post?text=A%20night%20out", tapped: true), .share("A night out")); XCTAssertEqual(go("https://x.com/intent/post?text=A"), .refuse); XCTAssertEqual(go("https://x.com/intent/post", tapped: true), .outside)
        for s in ["itms-apps://x", "tel:123", "sms:1", "mailto:a@b.c"] { XCTAssertEqual(go(s, tapped: true), .refuse, s) }
        XCTAssertFalse(WorldPlace.allCases.contains { ["Staking", "Swap", "Market", "Names", "Gift"].contains($0.rawValue) })
        XCTAssertEqual(go("https://parano1dworld.com/connect.html", main: false), .allow); XCTAssertEqual(go("https://evil.com/", main: false), .refuse); XCTAssertEqual(go("http://parano1dworld.com/", main: false), .refuse)
        let link = "paramo1d://walletlink/p1wc1." + String(repeating: "A", count: 22) + "." + String(repeating: "B", count: 87)
        if WalletLinkProtocol.parse(link) != nil { XCTAssertEqual(go(link), .link(link)) }
        XCTAssertTrue(WorldGame.shared.web.configuration.userContentController.userScripts.isEmpty, "no code of ours is offered to the page")
    }
    /// Every tab can be chosen, the World among them, and each list names a choice once.
    func testTheWorldCanBeATabAndEveryChoiceIsListedOnce() {
        let groups = TabLayout.groups { $0 }, all = groups.flatMap(\.choices).map(\.value)
        XCTAssertEqual(Set(all), Set(TabLayout.offered)); XCTAssertEqual(all.count, TabLayout.offered.count)
        XCTAssertEqual(groups.last?.choices.first { $0.value == .world }?.title, "Parano1d World"); XCTAssertEqual(WorldIcon.match(WalletTab.world.icon), "games")
        XCTAssertEqual(TabLayout.all(TabLayout.encoded(TabLayout.defaults), WalletTab.world.rawValue).last, .world); XCTAssertEqual(TabLayout.defaults, [.nfts, .giftCards, .chat], "nobody's tabs change by themselves")
        XCTAssertFalse(TabLayout.groups(without: [.nfts]) { $0 }.flatMap(\.choices).contains { $0.value == .nfts })
    }

    // MARK: build 169
    private let salt = "0123456789abcdef0123456789abcdef"
    /// The same bytes as the website's own file (kit 0149), worked out there on 1 Jan 2027.
    func testPaymentDetailsHashMatchesTheWebsite() {
        let pay = "o1" + String(repeating: "q", count: 56), z = "o1" + String(repeating: "p", count: 56)
        let docs: [([String: Any], String)] = [
            (["subnames": ["pay": pay, "Zed": z, "a10": "x", "a2": "y"], "email": "a@b.co", "description": "gm"], "4e8acc0a3c07786d389a650833ab6fe869fa65b8e877abd8e0ebd327f3dac4f8"),
            (["primary": true, "splits": ["b": 40, "a": 60], "profile": ["private": false, "payPaused": true, "show": ["nfts"]] as [String: Any], "addresses": ["eth": "0xAbC"]], "46de9b93507f08ddccf130db260c5d88766f5d18aa2d60996d87e8dd67d9fc5d"),
            ([:], "f7f17b1fb512750754fad8c7716e346c2b781bd45be646e1a71c51bdbd561ab2"),
            (["chat": "paramo1d://contact/\u{e9}\"\\/\u{2028}\n\u{1}\u{7f}\u{1F600}", "email": NSNull()], "8c5118fd4e78d2b4f8267407281d1fd966711379abc9175ea04c5f6d1eeda251")]
        for (doc, want) in docs { XCTAssertEqual(NameDetailsProof.hash(salt: salt, records: doc), want) }
        XCTAssertNil(NameDetailsProof.hash(salt: "short", records: [:])); XCTAssertNil(NameDetailsProof.canonical(1.5))
    }
    /// A signature counts only for this name, this holder and exactly these details, and only when it is real.
    func testASignedNameIsCheckedOnThisPhone() async throws {
        let master = Data(repeating: 7, count: 32), holder = try await NativeCore.shared.address(master: master), other = try await NativeCore.shared.address(master: Data(repeating: 9, count: 32))
        let doc: [String: Any] = ["subnames": ["pay": other], "email": "a@b.co", "description": "gm"], id = "abcdefghij12"
        let hash = try XCTUnwrap(NameDetailsProof.hash(salt: salt, records: doc)), text = NameDetailsProof.message(name: "bcb", holder: holder, request: id, hash: hash)
        let ask = try XCTUnwrap(NameDetailsProof.Ask(answer: ["id": id, "signMessage": text, "salt": salt], name: "bcb", holder: holder, records: doc))
        XCTAssertTrue(ask.rows.contains { $0.value == other }, "where the money goes is shown whole")
        XCTAssertNil(NameDetailsProof.Ask(answer: ["id": id, "signMessage": text, "salt": salt], name: "bcb", holder: holder, records: ["subnames": ["pay": holder]]), "other details than the ones asked for")
        XCTAssertNil(NameDetailsProof.Ask(answer: ["id": id, "signMessage": text], name: "bcb", holder: holder, records: doc)); XCTAssertNil(NameDetailsProof.Ask(answer: ["id": "abcdefghij13", "signMessage": text, "salt": salt], name: "bcb", holder: holder, records: doc))
        let made = try await NativeCore.shared.call(["op": "wallet_proof", "details": ["name": "bcb", "request": id, "hash": hash], "account_index": 0, "expected_address": holder], master: master)
        XCTAssertEqual(made["message"] as? String, text)
        let answer: [String: Any] = ["name": "bcb", "from": holder, "message": text, "salt": salt, "proof": ["pages_hex": made["pages_hex"]!, "intent_hex": made["intent_hex"]!]]
        func ok(_ a: [String: Any], _ name: String = "bcb", _ h: String? = nil, _ r: [String: Any]? = nil) async -> Bool { await NameDetailsProof.holds(answer: a, name: name, holder: h ?? holder, records: r ?? doc) }
        var good = await ok(answer); XCTAssertTrue(good)
        good = await ok(answer, "bcb", nil, ["subnames": ["pay": holder], "email": "a@b.co"]); XCTAssertFalse(good, "the service shows another address than the one signed")
        good = await ok(answer, "abc"); XCTAssertFalse(good); good = await ok(answer, "bcb", other); XCTAssertFalse(good)
        var fake = answer; fake["proof"] = ["intent_hex": "00"]; good = await ok(fake); XCTAssertFalse(good, "said to be signed, but it isn't")
        var hidden = answer; hidden["private"] = true; good = await ok(hidden); XCTAssertFalse(good)
        XCTAssertTrue(try XCTUnwrap(NameRecordsProof(["txid": "", "kind": "signed", "from": holder, "height": 1] as [String: Any])).signed)
        XCTAssertNil(NameRecordsProof(["txid": "", "from": holder] as [String: Any]), "no payment and no signature proves nothing")
        good = await NameRecordsCheck.proofOK(NameRecordsProof(["txid": "", "kind": "signed", "from": holder] as [String: Any]), holder: holder, verifiedHeight: 9); XCTAssertFalse(good, "the payment check never passes a signed one")
    }
    /// A site's request is signed only when the phone can work out the hash itself.
    func testASiteCantHideWhatIsSigned() async throws {
        let me = try await NativeCore.shared.address(master: Data(repeating: 7, count: 32)), site = "https://parano1dworld.com", doc: [String: Any] = ["email": "a@b.co"]
        let q: [String: Any] = ["address": me, "name": "bcb", "request": "abcdefghij12", "hash": NameDetailsProof.hash(salt: salt, records: doc)!, "records": doc, "salt": salt]
        XCTAssertNotNil(NameDetailsProof.request([q], origin: site, wallet: me)); XCTAssertNil(NameDetailsProof.request([q], origin: "https://evil.com", wallet: me)); XCTAssertNil(NameDetailsProof.request([q], origin: site, wallet: "o1other"))
        for (k, v) in [("hash", String(repeating: "a", count: 64)), ("records", ["email": "c@d.co"]), ("extra", 1), ("request", "abc")] as [(String, Any)] { var bad = q; bad[k] = v; XCTAssertNil(NameDetailsProof.request([bad], origin: site, wallet: me), k) }
        var partial = q; partial["salt"] = nil; partial["partial"] = true; XCTAssertNil(NameDetailsProof.request([partial], origin: site, wallet: me), "its hash can't be checked here")
        XCTAssertTrue(WalletLinkCenter.waitsForUnlock("p1w_signNameDetails"))
        XCTAssertEqual(NameDetailsProof.outcome(status: 503, body: [:]), .payInstead); XCTAssertEqual(NameDetailsProof.outcome(status: 200, body: ["saved": true]), .saved); XCTAssertNotEqual(NameDetailsProof.outcome(status: 200, body: [:]), .saved)
    }
}
