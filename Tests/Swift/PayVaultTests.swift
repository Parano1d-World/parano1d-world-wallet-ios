import XCTest
@testable import Paranoid

@MainActor final class PayVaultTests: XCTestCase {
    private let noid: UInt64 = 1_000_000, tip: UInt64 = 450_000
    private func key(_ n: UInt8) -> Data { Data(repeating: n, count: 32) }
    private func address(_ n: UInt8) async throws -> String { try await NativeCore.shared.address(master: key(n)) }
    private func draft(_ kind: PayKind, count: UInt64 = 12, days: UInt64 = 30) -> PayRules.Draft { var d = PayRules.Draft(); d.kind = kind; d.name = "Anna é"; d.payment = 30 * noid; d.count = count; d.periodDays = days; return d }
    private func make(_ d: PayRules.Draft) async throws -> (PayRecord, UInt64) {
        guard case .success(let t) = PayRules.terms(d, tip: tip) else { throw AppFailure("terms") }
        let me = try await address(7), safe = try await address(8), them = try await address(9)
        let made = try await NativeCore.shared.call(["op": "guardian_pay_create", "terms": ["kind": d.kind.rawValue, "funder": me, "back": d.kind == .trust ? safe : me, "receiver": them, "payment": String(t.payment), "period": t.period,
            "first_due": t.first, "date": t.date, "max_fee": String(PayRules.maxFee), "payments": t.count, "now": tip] as [String: Any]])
        let o = try XCTUnwrap(made["opening"] as? String)
        return (try await PayStore.record(.init(first: o, opening: o, name: d.name), tip: tip, mine: [me]), UInt64(made["lock"] as? String ?? "") ?? 0)
    }
    private func plan(_ v: PayRecord, height: UInt64, amount: UInt64, close: Bool) async throws -> [String: Any] {
        try await NativeCore.shared.call(["op": "guardian_pay_plan", "opening": v.opening, "close": close, "chain": ["tip": height - 1, "epoch_anchor": String(repeating: "03", count: 32), "slot": 5, "amount": String(amount), "creation_id": "9", "free_slots": [6, 7], "fee": "20000"] as [String: Any]])
    }
    /// What set-up shows is what the core builds, for every kind, period and length.
    func testEveryChoiceMakesAVaultTheCoreAccepts() async throws {
        for kind in PayKind.allCases { for days: UInt64 in [7, 14, 30] { for count: UInt64 in [1, 12, 600] {
            let (v, lock) = try await make(draft(kind, count: count, days: days)); XCTAssertEqual(v.kind, kind)
            if kind != .capsule { XCTAssertEqual(lock, count * (30 * noid + PayRules.maxFee) + PayRules.maxFee); XCTAssertEqual(v.period, days * 2880) }
        } } }
        for bad in [draft(.salary, count: 0), draft(.salary, count: 601), draft(.allowance, days: 0)] { if case .success = PayRules.terms(bad, tip: tip) { XCTFail("accepted") } }
        if case .success = PayRules.terms(draft(.salary), tip: 0) { XCTFail("no chain yet") }
        var early = draft(.capsule); early.date = Date(); if case .success = PayRules.terms(early, tip: tip) { XCTFail("already open") }
    }
    func testPaydayPaysOnlyThePersonAndTheEmployerWaits() async throws {
        let (v, lock) = try await make(draft(.salary)); let them = try await address(9)
        XCTAssertEqual(v.role, .funder); XCTAssertEqual(v.may, "wait")
        let p = try await plan(v, height: v.due, amount: lock, close: false), r = try XCTUnwrap(p["review"] as? [String: Any])
        XCTAssertEqual(r["to"] as? String, them); XCTAssertEqual(r["signer"] as? String, them); XCTAssertEqual(r["amount"] as? String, "30000000")
        do { _ = try await plan(v, height: v.due - 1, amount: lock, close: false); XCTFail("early") } catch {}
        do { _ = try await plan(v, height: v.due, amount: lock, close: true); XCTFail("taken back early") } catch {}
        let good = try await NativeCore.shared.call(["op": "guardian_pay_sign", "plan": p["plan"] ?? [:], "approved_txid": r["txid"] ?? "", "account_index": 0], master: key(9)); XCTAssertNotNil(good["intent_hex"])
        do { _ = try await NativeCore.shared.call(["op": "guardian_pay_sign", "plan": p["plan"] ?? [:], "approved_txid": r["txid"] ?? "", "account_index": 0], master: key(7)); XCTFail("the employer signed for the worker") } catch {}
    }
    func testAFamilyTrustGoesBackOnlyToTheSafe() async throws {
        let (v, lock) = try await make(draft(.trust)); let safe = try await address(8)
        let r = try await plan(v, height: tip + 5, amount: lock, close: true)["review"] as? [String: Any]; XCTAssertEqual(r?["to"] as? String, safe)
        do { _ = try await plan(v, height: v.date, amount: lock, close: true); XCTFail("the whole amount at once") } catch {}
        let first = try await plan(v, height: v.date, amount: lock, close: false)["review"] as? [String: Any]; XCTAssertEqual(first?["amount"] as? String, "30000000")
    }
    func testTheCardGoesThereAndBackAndIsNotAGuardianCard() async throws {
        let (v, _) = try await make(draft(.trust)); let text = PayRules.card(v)
        XCTAssertEqual(PayRules.read(card: "Hello\n" + text + "\n"), PayRules.Card(first: v.first, opening: v.opening, name: "Anna é")); XCTAssertNotNil(GuardianCardFile.qr(text))
        XCTAssertNil(GuardianRules.read(card: text)); XCTAssertNil(PayRules.read(card: "p1w-guardian:1:AAAA.-.0.-.")); XCTAssertNil(PayRules.read(card: String(text.dropLast(60))))
        let back = try await PayStore.record(try XCTUnwrap(PayRules.read(card: text)), tip: tip, mine: [v.receiver]); XCTAssertEqual(back.role, .receiver); XCTAssertEqual(back.id, v.id); XCTAssertFalse(back.madeHere)
    }
    func testFundingWaitsForTheCardAndASoundRecord() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("p.json"), store = PayStore(file: PayFile(url: url))
        var (v, _) = try await make(draft(.allowance)); v.madeHere = true; try store.add(v)
        do { try await store.proveBeforeFunding(v.id); XCTFail("before the card was sent") } catch {}
        try store.change(v.id) { $0.cardSent = true }; try await store.proveBeforeFunding(v.id)
        try store.change(v.id) { $0.madeHere = false }; do { try await store.proveBeforeFunding(v.id); XCTFail("a vault from a card") } catch {}
        XCTAssertEqual(PayStore(file: PayFile(url: url)).vault(v.id)?.name, "Anna é")
        try store.change(v.id) { $0.coin = GuardianCoin(slot: 1, amount: "5", creation_id: "2") }; XCTAssertThrowsError(try store.remove(v.id), "never drop a vault with money in it")
        try Data("damaged".utf8).write(to: url); let broken = PayStore(file: PayFile(url: url)); XCTAssertThrowsError(try broken.add(v)); XCTAssertEqual(try Data(contentsOf: url), Data("damaged".utf8))
    }
    func testRemindersAndThePaymentRecord() async throws {
        var (v, lock) = try await make(draft(.salary)); v.tip = tip; v.checked = Date(); v.coin = GuardianCoin(slot: 1, amount: String(lock), creation_id: "1"); v.role = .receiver
        XCTAssertEqual(PayStore.reminders(v).map { String($0.id.split(separator: "-").last ?? "") }.sorted(), ["due", "end1", "end14", "end3"]); XCTAssertEqual(v.paymentsLeft, 12)
        v.role = .watch; XCTAssertTrue(PayStore.reminders(v).isEmpty); v.role = .funder; XCTAssertEqual(PayStore.reminders(v).count, 1)
        v.events = (0..<40).map { GuardianEvent(action: "collect", to: v.receiver, amount: "30000000", fee: "20000", txid: String(repeating: "a", count: 62) + String(format: "%02d", $0), height: tip + UInt64($0), mine: false) }
        XCTAssertGreaterThan(try Data(contentsOf: PayStatement.pdf(v)).count, 3000)
    }
}
