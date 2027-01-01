import XCTest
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
        WorldGame.shared.open(); XCTAssertTrue(WorldGame.shared.isOpen); XCTAssertEqual(scene.windows.count, windows + 1)
        try await Task.sleep(for: .seconds(1))
        let game = try XCTUnwrap(scene.windows.max { $0.windowLevel < $1.windowLevel })
        XCTAssertNotNil(game.rootViewController?.presentedViewController)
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
}
