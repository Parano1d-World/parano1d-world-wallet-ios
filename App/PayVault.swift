import Foundation
import UIKit
import UserNotifications

/// Vaults that pay people (owner, 1 Jan 2027: "inheritance, payroll, trust, etc are all built into vault").
/// The network keeps the schedule: a vault can pay one person, and return the rest to one address. No key changes that.
enum PayKind: String, Codable, CaseIterable, Identifiable {
    case allowance, salary, trust, capsule
    var id: String { rawValue }
    var title: String { switch self { case .allowance: "Allowance"; case .salary: "Payroll"; case .trust: "Family trust"; case .capsule: "Time capsule" } }
    var icon: String { switch self { case .allowance: "calendar.badge.clock"; case .salary: "briefcase"; case .trust: "figure.2.and.child.holdinghands"; case .capsule: "hourglass" } }
    var detail: String { switch self {
        case .allowance: "A set amount every week or month. A missed one isn't paid twice."
        case .salary: "Payday on schedule. Missed pay stays owed until the end date."
        case .trust: "Yours to take back until its date. After it, they're paid on schedule."
        case .capsule: "Opens on one date, for one person. Nobody can open it early, not even you." } }
}
struct PayRecord: Codable, Identifiable, Equatable {
    enum Role: String, Codable { case funder, receiver, watch }
    /// The vault's first address. It never changes, unlike `address`.
    let id: String
    var name: String
    let kind: PayKind
    let first: String
    var opening: String, address: String
    /// nil for a time capsule from a card: the record names only the person it opens for.
    var funder: String?
    let back: String, receiver: String
    let payment: String, period: UInt64, date: UInt64, maxFee: String
    let created: Date
    var role: Role
    var coin: GuardianCoin?
    var tip: UInt64 = 0
    var checked: Date?
    var paid: UInt64 = 0, due: UInt64 = 0, may = "wait", who = "", lastPiece = "0"
    var pending: GuardianPending?
    var events: [GuardianEvent] = []
    /// Addresses this vault had before its last moves. Nothing should be sent there any more.
    var formerAddresses: [String]?
    var everyAddress: [String] { [id, address] + (formerAddresses ?? []) }
    var signed: [String] = []
    var closed = false
    /// The person has the card. Without it they can't find or open the vault, so funding waits for it.
    var cardSent = false
    /// What goes in (micro-NOID), worked out so that every payment and its fee fit.
    var planned: String?
    var madeHere = false

    var balance: UInt64 { coin.flatMap { UInt64($0.amount) } ?? 0 }
    var funded: Bool { coin != nil }
    var each: UInt64 { UInt64(payment) ?? 0 }
    private var fee: UInt64 { UInt64(maxFee) ?? 0 }
    /// Whole payments the vault can still make if every fee reached its limit.
    var paymentsLeft: UInt64 { kind == .capsule || balance < fee ? 0 : (balance - fee) / max(each + fee, 1) }
    /// A trust's last piece: too small for another whole payment, so it is collected by closing the vault.
    var isLastPiece: Bool { kind == .trust && may == "collect" && balance <= (UInt64(lastPiece) ?? 0) && paymentsLeft == 0 }
    var past: Bool { tip > 0 && tip + 1 >= date }
}
enum PayRules {
    static let maxFee: UInt64 = 200_000
    static func blocks(days: Double) -> UInt64 { UInt64(max(0, days) * 86_400 / Double(GuardianRules.blockSeconds)) }
    struct Draft: Equatable {
        var kind = PayKind.allowance, name = "", receiver = "", back = "", payment: UInt64 = 0, periodDays: UInt64 = 30, count: UInt64 = 12, now = true, date = Date().addingTimeInterval(365 * 86_400)
    }
    struct Terms: Equatable { let first: UInt64, date: UInt64, period: UInt64, payment: UInt64, count: UInt64 }
    /// The exact blocks for what the person chose. Every payment comes due before the rest can go back.
    static func terms(_ d: Draft, tip: UInt64, today: Date = Date()) -> Result<Terms, AppFailure> {
        guard tip > 0 else { return .failure(AppFailure("Your phone hasn't checked the chain yet. Try again in a moment.")) }
        let when = tip + blocks(days: d.date.timeIntervalSince(today) / 86_400)
        if d.kind == .capsule || d.kind == .trust {
            guard d.date.timeIntervalSince(today) >= 86_400 else { return .failure(AppFailure("Choose a date at least one day away.")) }
            guard d.date.timeIntervalSince(today) < 30 * 366 * 86_400 else { return .failure(AppFailure("Choose a date within 30 years.")) }
        }
        if d.kind == .capsule {
            guard d.payment >= 1_000_000 else { return .failure(AppFailure("Put in at least 1 NOID.")) }
            return .success(Terms(first: 0, date: when, period: 0, payment: 0, count: 0))
        }
        guard d.payment >= 1_000_000 else { return .failure(AppFailure("Each payment must be at least 1 NOID.")) }
        guard (1...365).contains(d.periodDays) else { return .failure(AppFailure("Choose how often they are paid.")) }
        guard (1...600).contains(d.count) else { return .failure(AppFailure("Choose between 1 and 600 payments.")) }
        let period = blocks(days: Double(d.periodDays))
        if d.kind == .trust { return .success(Terms(first: 0, date: when, period: period, payment: d.payment, count: d.count)) }
        // "Right away" leaves time to send the card and put the NOID in. Late allowances move, so one more period fits.
        let first = tip + (d.now ? 20 : period), last = first + period * (d.count - 1)
        return .success(Terms(first: first, date: last + (d.kind == .salary ? blocks(days: 30) : max(period, blocks(days: 7))), period: period, payment: d.payment, count: d.count))
    }
    static let prefix = "p1w-pay:1:"
    /// What the person needs to find and open the vault. No key is in it.
    static func card(_ v: PayRecord) -> String {
        func pack(_ hex: String) -> String { Data(hex: hex)?.base64EncodedString() ?? "" }
        return prefix + [pack(v.first), v.opening == v.first ? "-" : pack(v.opening), Data(v.name.utf8).base64EncodedString()].joined(separator: ".")
    }
    struct Card: Equatable { let first: String, opening: String, name: String }
    static func read(card text: String) -> Card? {
        guard text.count < 16_384, let start = text.range(of: prefix) else { return nil }
        let parts = text[start.upperBound...].components(separatedBy: .whitespacesAndNewlines).joined().components(separatedBy: ".")
        func unpack(_ s: String) -> String? { Data(base64Encoded: s).flatMap { (64...4096).contains($0.count) ? $0.map { String(format: "%02x", $0) }.joined() : nil } }
        guard parts.count == 3, let first = unpack(parts[0]), let opening = parts[1] == "-" ? first : unpack(parts[1]) else { return nil }
        return Card(first: first, opening: opening, name: String((Data(base64Encoded: parts[2]).flatMap { String(data: $0, encoding: .utf8) } ?? "").prefix(32)))
    }
    @MainActor static func mine(_ wallet: WalletState) -> Set<String> {
        let local = wallet.localWallet
        return Set((local?.accounts ?? []).map(\.address) + (local?.profiles ?? []).flatMap { [$0.address] + $0.accounts.map(\.address) } + (wallet.address.isEmpty ? [] : [wallet.address]))
    }
    static func every(_ blocks: UInt64) -> String {
        switch blocks { case self.blocks(days: 7): return L10n.t("every week"); case self.blocks(days: 14): return L10n.t("every 2 weeks"); case self.blocks(days: 30): return L10n.t("every 30 days")
        default: return L10n.f("every %@", GuardianRules.time(blocks: blocks)) }
    }
}
/// Records hold no key. Written whole, then read back, and never over a file that can't be read.
final class PayFile: @unchecked Sendable {
    let url: URL?
    init(url: URL? = nil) {
        self.url = url ?? (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))?.appendingPathComponent("Guardian", isDirectory: true).appendingPathComponent("payments.json")
    }
    func load() -> [PayRecord]? {
        guard let url else { return nil }
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode([PayRecord].self, from: data)
    }
    func save(_ vaults: [PayRecord]) throws {
        guard let url else { throw AppFailure("This phone couldn't save the vault.") }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        try JSONEncoder().encode(vaults).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        guard let back = load(), back.map(\.id) == vaults.map(\.id), back.map(\.opening) == vaults.map(\.opening) else { throw AppFailure("This phone couldn't save the vault.") }
    }
}
@MainActor final class PayStore: ObservableObject {
    static let shared = PayStore()
    @Published private(set) var vaults: [PayRecord] = []
    @Published private(set) var busy: String?
    @Published var notice: String?
    private let file: PayFile
    private var loaded = false
    private var checking = Set<String>()
    private var proven: [String: (address: String, facts: [String: Any], at: Date)] = [:]
    init(file: PayFile = PayFile()) { self.file = file; reload() }
    func reload() { if let found = file.load() { vaults = found; loaded = true } }
    func vault(_ id: String) -> PayRecord? { vaults.first { $0.id == id } }
    func change(_ id: String, _ edit: (inout PayRecord) -> Void) throws {
        guard loaded, let at = vaults.firstIndex(where: { $0.id == id }) else { throw AppFailure("This vault isn't on this phone.") }
        var next = vaults; edit(&next[at]); guard next != vaults else { return }
        try file.save(next); vaults = next
    }
    func add(_ v: PayRecord) throws {
        if !loaded { reload() }
        guard loaded else { throw AppFailure("This phone couldn't read its saved vaults. Unlock it and try again.") }
        guard vault(v.id) == nil else { throw AppFailure("This vault is already on this phone.") }
        try file.save(vaults + [v]); vaults.append(v)
    }
    func remove(_ id: String) throws {
        guard let v = vault(id), v.pending == nil, !v.funded else { throw AppFailure("This vault still holds NOID.") }
        let next = vaults.filter { $0.id != id }; try file.save(next); vaults = next; Self.schedule(v, clear: true)
    }

    // MARK: making and adding
    func create(_ d: PayRules.Draft, wallet: WalletState, tip: UInt64) async throws -> String {
        guard wallet.localWallet?.recoveryVerified == true, !wallet.address.isEmpty else { throw AppFailure("Confirm this wallet's backup first.") }
        let t: PayRules.Terms; switch PayRules.terms(d, tip: tip) { case .success(let x): t = x; case .failure(let e): throw e }
        let me = wallet.address, back = d.kind == .trust ? d.back : me
        _ = try await wallet.requireAuthentication(L10n.t("Create a payment vault"))
        let made = try await NativeCore.shared.call(["op": "guardian_pay_create", "terms": ["kind": d.kind.rawValue, "funder": me, "back": back, "receiver": d.receiver, "payment": String(t.payment), "period": t.period,
            "first_due": t.first, "date": t.date, "max_fee": String(PayRules.maxFee), "payments": t.count, "now": tip] as [String: Any]])
        guard let opening = made["opening"] as? String, let lock = made["lock"] as? String else { throw AppFailure("The vault couldn't be created.") }
        var v = try await Self.record(.init(first: opening, opening: opening, name: d.name), tip: tip, mine: PayRules.mine(wallet))
        v.funder = me; v.role = .funder; v.madeHere = true; v.planned = d.kind == .capsule ? String(d.payment) : lock
        guard v.receiver == d.receiver, v.kind == d.kind, d.kind == .capsule || v.back == back else { throw AppFailure("The vault couldn't be created.") }
        try add(v); return v.id
    }
    func importCard(_ card: PayRules.Card, wallet: WalletState, tip: UInt64) async throws -> String {
        var v = try await Self.record(card, tip: tip, mine: PayRules.mine(wallet)); v.cardSent = true
        try add(v); return v.id
    }
    static func record(_ card: PayRules.Card, tip: UInt64, mine: Set<String>) async throws -> PayRecord {
        let start = try await NativeCore.shared.call(["op": "guardian_pay_inspect", "opening": card.first, "tip": tip]), now = try await NativeCore.shared.call(["op": "guardian_pay_inspect", "opening": card.opening, "tip": tip])
        for key in ["kind", "funder", "back", "receiver", "payment", "period", "date", "max_fee"] { guard String(describing: start[key] ?? "") == String(describing: now[key] ?? "") else { throw AppFailure("This vault card is damaged.") } }
        func s(_ k: String) -> String { now[k] as? String ?? "" }; func n(_ k: String) -> UInt64 { (now[k] as? NSNumber)?.uint64Value ?? 0 }
        guard let id = start["vault"] as? String, let kind = PayKind(rawValue: s("kind")) else { throw AppFailure("This vault card is damaged.") }
        let receiver = s("receiver"), funder = kind == .capsule ? nil : s("funder")
        return PayRecord(id: id, name: card.name.isEmpty ? L10n.t(kind.title) : card.name, kind: kind, first: card.first, opening: card.opening, address: s("vault"), funder: funder, back: s("back"), receiver: receiver,
                         payment: s("payment"), period: n("period"), date: n("date"), maxFee: s("max_fee"), created: Date(), role: mine.contains(receiver) ? .receiver : funder.map { mine.contains($0) } == true ? .funder : .watch,
                         paid: n("paid"), due: n("due"), may: s("may"), who: s("who"), lastPiece: s("last_piece"))
    }
    /// Right before money goes in, the saved record must still produce exactly this address, person and way back.
    func proveBeforeFunding(_ id: String) async throws {
        guard let v = vault(id), v.madeHere, v.cardSent, v.opening == v.first, !v.closed, v.coin == nil, v.events.isEmpty else { throw AppFailure("This vault can't take NOID from here.") }
        let look = try await NativeCore.shared.call(["op": "guardian_pay_inspect", "opening": v.opening, "tip": max(v.tip, 1)])
        guard look["vault"] as? String == v.address, v.address == v.id, look["receiver"] as? String == v.receiver, look["back"] as? String == v.back else { throw AppFailure("This vault's record is damaged. Don't put NOID in it. Make a new vault.") }
    }

    // MARK: the chain
    private func chain(_ address: String, node: DeviceNode) async throws -> [String: Any] { try await node.paymentOperation(["op": "guardian_chain", "owner": address]) }
    /// The same method as a Guardian vault: the coin is read with a proof. When it is gone, the payment that spent it is
    /// followed under the vault's own rules, and accepted only when the next coin is proven or the last receipt checks out.
    func refresh(_ id: String, node: DeviceNode) async throws {
        guard checking.insert(id).inserted, var v = vault(id), !v.closed else { return }
        defer { checking.remove(id) }
        var facts = try await chain(v.address, node: node), news: [GuardianEvent] = []
        for _ in 0..<40 {
            let found = GuardianStore.coins(facts), tip = (facts["tip"] as? NSNumber)?.uint64Value ?? v.tip
            guard tip >= v.tip else { throw AppFailure("The chain data is older than what this phone already checked. Nothing was changed.") }
            var known = v.coin
            if known == nil {
                let passed = found.isEmpty ? await GuardianStore.history(v.address).filter { $0.spent != "0" } : []
                guard found.isEmpty, let out = passed.last else { v.coin = found.first; v.tip = tip; break }
                let old = try await node.paymentOperation(["op": "guardian_find", "amount": out.spent, "txids": [out.txid]])
                guard let page = old["page"] as? String, let height = (old["height"] as? NSNumber)?.uint64Value, let call = try await NativeCore.shared.call(["op": "guardian_pay_follow", "opening": v.opening, "page": page, "height": height])["call"] as? [String: Any],
                      let slot = (call["spent_slot"] as? NSNumber)?.uint64Value else { throw AppFailure("This vault has moved since the card was made, and this phone couldn't follow it yet. Open it again in a moment.") }
                known = GuardianCoin(slot: slot, amount: out.spent, creation_id: "")
            }
            guard let known else { break }
            if let here = found.first(where: { $0.slot == known.slot && $0.amount == known.amount && (known.creation_id.isEmpty || $0.creation_id == known.creation_id) }) { v.coin = here; v.tip = tip; break }
            var ids = [v.pending?.txid].compactMap { $0 }; ids += await GuardianStore.history(v.address).filter { $0.spent != "0" }.map(\.txid)
            let floor = tip > 399 ? tip - 399 : 1, from = v.tip > 2 ? max(v.tip - 2, floor) : floor
            let spent = try await node.paymentOperation(["op": "guardian_find", "slot": known.slot, "creation_id": known.creation_id, "amount": known.amount, "txids": Array(Set(ids)).sorted(), "heights": [from, tip]])
            guard spent["found"] as? Bool == true, let page = spent["page"] as? String, let height = (spent["height"] as? NSNumber)?.uint64Value else { throw AppFailure("The NOID in this vault moved, and this phone couldn't read how yet. Open it again in a moment.") }
            let step = try await NativeCore.shared.call(["op": "guardian_pay_follow", "opening": v.opening, "page": page, "height": height])
            guard let call = step["call"] as? [String: Any], let action = call["action"] as? String, let to = call["to"] as? String, let amount = call["amount"] as? String, let fee = call["fee"] as? String, let txid = call["txid"] as? String,
                  call["spent_amount"] as? String == known.amount, (call["spent_slot"] as? NSNumber)?.uint64Value == known.slot else { throw AppFailure("The vault's history couldn't be read.") }
            let event = GuardianEvent(action: action, to: to, amount: amount, fee: fee, txid: txid, height: height, mine: v.signed.contains(txid))
            if let next = step["opening"] as? String {
                let look = try await NativeCore.shared.call(["op": "guardian_pay_inspect", "opening": next, "tip": tip])
                guard let address = look["vault"] as? String, let left = call["left"] as? String, let slot = (call["next_slot"] as? NSNumber)?.uint64Value else { throw AppFailure("The vault's history couldn't be read.") }
                facts = try await chain(address, node: node)
                if !v.everyAddress.contains(address) { v.formerAddresses = (v.formerAddresses ?? []) + [v.address] }
                v.opening = next; v.address = address; v.coin = GuardianCoin(slot: slot, amount: left, creation_id: "")
            } else {
                guard let settled = try? await node.fetchSettlement(transactionID: txid), settled.1 != nil else { throw AppFailure("The NOID in this vault moved, and this phone is still confirming where. Open it again in a moment.") }
                v.closed = true; v.coin = nil; v.tip = tip
            }
            v.events.append(event); news.append(event)
            if let waiting = v.pending, waiting.txid != txid { notice = "Another payment reached this vault first. Check what happened below." }
            v.pending = nil
            if v.closed { break }
        }
        if let waiting = v.pending, v.tip > waiting.lapsesAt { v.pending = nil; notice = "That didn't reach the chain in time. Nothing moved. You can try again." }
        if !v.closed {
            let look = try await NativeCore.shared.call(["op": "guardian_pay_inspect", "opening": v.opening, "tip": v.tip])
            v.paid = (look["paid"] as? NSNumber)?.uint64Value ?? v.paid; v.due = (look["due"] as? NSNumber)?.uint64Value ?? v.due; v.may = look["may"] as? String ?? "wait"; v.who = look["who"] as? String ?? ""; v.lastPiece = look["last_piece"] as? String ?? "0"
        }
        v.checked = Date(); let done = v
        try change(id) { now in
            let sentMeanwhile = now.pending != nil && now.pending != done.pending && !done.events.contains { $0.txid == now.pending?.txid } && done.opening == now.opening && now.signed != done.signed
            now.opening = done.opening; now.address = done.address; now.formerAddresses = done.formerAddresses; now.coin = done.coin; now.tip = done.tip; now.checked = done.checked; now.paid = done.paid; now.due = done.due; now.may = done.may; now.who = done.who
            now.lastPiece = done.lastPiece; now.events = done.events; now.closed = done.closed; if !sentMeanwhile { now.pending = done.pending }
        }
        proven[id] = done.closed ? nil : (done.address, facts, Date())
        for e in news where !e.mine { Self.alert(e, vault: done) }
        if let now = vault(id) { Self.schedule(now) }
    }
    func refreshAll(node: DeviceNode) async { for v in vaults where !v.closed { try? await refresh(v.id, node: node) } }

    struct Review: Identifiable { let id: String; let vault: String; let close: Bool; let to: String, amount: String, fee: String, left: String, signer: String; let plan: [String: Any]; let next: String? }
    func review(_ id: String, close: Bool, node: DeviceNode) async throws -> Review {
        try await refresh(id, node: node)
        guard let v = vault(id), !v.closed, let coin = v.coin else { throw AppFailure("There is no NOID in this vault.") }
        let facts: [String: Any]
        if let p = proven[id], p.address == v.address, GuardianStore.recent(p.at), GuardianStore.coins(p.facts).contains(coin) { facts = p.facts } else { facts = try await chain(v.address, node: node) }
        guard GuardianStore.coins(facts).contains(coin) else { throw AppFailure("This vault changed just now. Try again.") }
        let fee = min(UInt64(facts[close ? "fee_close" : "fee_pay"] as? String ?? "") ?? 0, UInt64(v.maxFee) ?? 0)
        let made = try await NativeCore.shared.call(["op": "guardian_pay_plan", "opening": v.opening, "close": close, "chain": ["tip": facts["tip"] ?? 0, "epoch_anchor": facts["epoch_anchor"] ?? "", "slot": coin.slot, "amount": coin.amount,
            "creation_id": coin.creation_id, "free_slots": facts["free_slots"] ?? [], "fee": String(fee)] as [String: Any]])
        guard let plan = made["plan"] as? [String: Any], let r = made["review"] as? [String: Any], let txid = r["txid"] as? String, let to = r["to"] as? String, let amount = r["amount"] as? String, let paid = r["fee"] as? String,
              let left = r["left"] as? String, let signer = r["signer"] as? String else { throw AppFailure("The vault call couldn't be prepared.") }
        return Review(id: txid, vault: id, close: close, to: to, amount: amount, fee: paid, left: left, signer: signer, plan: plan, next: r["next_opening"] as? String)
    }
    func approve(_ r: Review, wallet: WalletState, node: DeviceNode) async throws {
        guard busy == nil else { throw AppFailure("A vault action is already running.") }
        guard let v = vault(r.vault) else { throw AppFailure("This vault isn't on this phone.") }
        let context = try await wallet.requireAuthentication(L10n.t(r.close && r.to == v.back && v.role == .funder ? "Take this vault's NOID back" : "Collect from this vault"), fresh: true)
        busy = "Signing on this phone…"; defer { busy = nil }
        let signed = try await WalletVault.shared.guardianSign(plan: r.plan, txid: r.id, root: nil, index: nil, opener: [r.signer], pay: true, context: context)
        guard let intent = signed["intent_hex"] as? String, signed["txid"] as? String == r.id else { throw AppFailure("The vault call couldn't be signed.") }
        let height = (r.plan["height"] as? NSNumber)?.uint64Value ?? v.tip + 1
        try change(r.vault) { $0.signed.append(r.id); $0.pending = GuardianPending(action: r.close ? "close" : "collect", to: r.to, amount: r.amount, txid: r.id, intent: intent, height: height, next: r.next) }
        busy = "Sending…"
        do { _ = try await node.paymentOperation(["op": "guardian_send", "intent_hex": intent, "txid": r.id, "height": height]) }
        catch { throw AppFailure(L10n.f("It's signed and saved, but sending failed: %@ Tap Send again.", L10n.t(error.localizedDescription))) }
    }
    func sendAgain(_ id: String, node: DeviceNode) async throws {
        guard busy == nil, let p = vault(id)?.pending else { return }
        busy = "Sending…"; defer { busy = nil }
        _ = try await node.paymentOperation(["op": "guardian_send", "intent_hex": p.intent, "txid": p.txid, "height": p.height])
    }

    // MARK: reminders on this phone
    nonisolated static func reminders(_ v: PayRecord, now: Date = Date()) -> [GuardianStore.Reminder] {
        guard !v.closed, v.funded, v.tip > 0, v.role != .watch else { return [] }
        var list: [GuardianStore.Reminder] = []
        func add(_ id: String, _ block: UInt64, before s: Double, _ title: String, _ body: String) {
            let at = GuardianRules.date(block: block, tip: v.tip, now: v.checked ?? now).addingTimeInterval(-s)
            if at > now { list.append(.init(id: "pay-later-\(v.id.suffix(12))-\(id)", title: title, body: body, at: at)) }
        }
        if v.role == .receiver {
            if v.kind == .capsule { add("open", v.date, before: -600, L10n.t("Your time capsule can be opened"), L10n.f("%@ has reached its date.", v.name)) }
            else { if v.kind == .trust || v.due < v.date { add("due", max(v.due, v.kind == .trust ? v.date : 0), before: -300, L10n.t("A payment is ready to collect"), L10n.f("Open the app to collect it from %@.", v.name)) }
                if v.kind != .trust { for d in [14.0, 3, 1] { add("end\(Int(d))", v.date, before: d * 86_400, L10n.t("Collect everything soon"), L10n.f("%@ ends soon. What isn't collected by then goes back.", v.name)) } } }
        } else if v.kind == .trust { for d in [30.0, 7, 1] { add("end\(Int(d))", v.date, before: d * 86_400, L10n.t("Your family trust's date is near"), L10n.f("After it, %@ pays them and you can't take it back.", v.name)) } }
        else if v.kind != .capsule { add("open", v.date, before: -600, L10n.t("A payment vault has ended"), L10n.f("You can take back what is left in %@.", v.name)) }
        return list
    }
    private static func schedule(_ v: PayRecord, clear: Bool = false) {
        let center = UNUserNotificationCenter.current(); center.removePendingNotificationRequests(withIdentifiers: ["open", "due", "end30", "end14", "end7", "end3", "end1"].map { "pay-later-\(v.id.suffix(12))-\($0)" })
        guard !clear else { return }
        for r in reminders(v) {
            let c = UNMutableNotificationContent(); c.title = r.title; c.body = r.body; c.sound = .default; c.threadIdentifier = "guardian"
            center.add(UNNotificationRequest(identifier: r.id, content: c, trigger: UNTimeIntervalNotificationTrigger(timeInterval: max(1, r.at.timeIntervalSinceNow), repeats: false)))
        }
    }
    private static func alert(_ e: GuardianEvent, vault v: PayRecord) {
        guard v.role == .funder else { return }
        let c = UNMutableNotificationContent(); c.title = e.action == "collect" ? L10n.f("%@ paid its person", v.name) : L10n.f("%@ was closed", v.name)
        c.body = UserDefaults.standard.bool(forKey: "hideBalances") ? L10n.t("Open the app to see what happened.") : L10n.f("%@ went to %@.", (Amounts.format(e.amount) ?? "0") + " NOID", String(e.to.prefix(6)) + "…" + String(e.to.suffix(4)))
        c.sound = .default; c.threadIdentifier = "guardian"; UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "pay-" + e.txid, content: c, trigger: nil))
    }
}
/// Every payment a vault made, as one page for payroll or family records.
enum PayStatement {
    static func pdf(_ v: PayRecord) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PayStatement", isDirectory: true); try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("Payment-record.pdf"), page = CGRect(x: 0, y: 0, width: 612, height: 792)
        func write(_ s: String, _ r: CGRect, _ size: CGFloat, bold: Bool = false, color: UIColor = .black, mono: Bool = false) { (s as NSString).draw(in: r, withAttributes: [.font: mono ? UIFont.monospacedSystemFont(ofSize: size, weight: .regular) : UIFont.systemFont(ofSize: size, weight: bold ? .bold : .regular), .foregroundColor: color]) }
        try UIGraphicsPDFRenderer(bounds: page).writePDF(to: url) { pdf in
            var y: CGFloat = 0
            func head() {
                pdf.beginPage(); UIColor(red: 0.02, green: 0.05, blue: 0.035, alpha: 1).setFill(); pdf.fill(CGRect(x: 0, y: 0, width: 612, height: 92))
                write(L10n.t("Payment record"), CGRect(x: 44, y: 22, width: 524, height: 32), 24, bold: true, color: .white); write(v.name + " · " + L10n.t(v.kind.title), CGRect(x: 44, y: 56, width: 524, height: 22), 13, color: UIColor(white: 0.85, alpha: 1)); y = 112
            }
            head()
            for (name, value) in [("Paid by", v.funder ?? "–"), ("Paid to", v.receiver), ("Vault", v.id)] { write(L10n.t(name), CGRect(x: 44, y: y, width: 90, height: 16), 10, bold: true, color: .darkGray); write(value, CGRect(x: 134, y: y, width: 440, height: 16), 9, mono: true); y += 20 }
            y += 12
            for e in v.events {
                if y > 720 { head() }
                let when = GuardianRules.date(block: e.height, tip: max(v.tip, 1), now: v.checked ?? Date()).formatted(date: .abbreviated, time: .omitted)
                write((Amounts.format(e.amount) ?? "0") + " NOID", CGRect(x: 44, y: y, width: 190, height: 18), 13, bold: true); write(L10n.f("about %@ · block %@", when, String(e.height)), CGRect(x: 240, y: y + 2, width: 330, height: 16), 11)
                write((e.to == v.receiver ? "" : L10n.t("Returned") + " · ") + e.txid, CGRect(x: 44, y: y + 20, width: 524, height: 14), 8, color: .darkGray, mono: true); y += 44
            }
            write(L10n.t("Made on this phone from payments it checked on the chain. Dates are worked out from block numbers."), CGRect(x: 44, y: 752, width: 524, height: 28), 9, color: .darkGray)
        }
        return url
    }
}
