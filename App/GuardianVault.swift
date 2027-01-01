import Foundation
import SwiftUI
import UserNotifications
import LocalAuthentication

/// Guardian Vault (1 Jan 2027): a NOID vault whose rules the network enforces. Every withdrawal waits out a countdown,
/// and until it ends one tap sends everything to the owner's safe. This file holds the vault records and follows each
/// vault along the chain; the rules, plans and signatures come from the wallet core, chain facts from the device node.

/// Something that happened to a vault, read from the transaction itself.
struct GuardianEvent: Codable, Equatable, Identifiable {
    let action: String, to: String, amount: String, fee: String, txid: String
    let height: UInt64
    /// Approved on this phone. A countdown that wasn't is treated as a theft until the owner says otherwise.
    var mine: Bool
    var id: String { txid }
}
/// A vault call this phone signed and sent that isn't in a block yet.
struct GuardianPending: Codable, Equatable {
    let action: String, to: String, amount: String, txid: String, intent: String
    let height: UInt64
    let next: String?
    /// A countdown must be mined within its spare blocks; everything else within one payment period.
    var lapsesAt: UInt64 { height + (action == "announce" ? 22 : 140) }
}
struct GuardianCoin: Codable, Equatable { let slot: UInt64, amount: String, creation_id: String }

struct GuardianRecord: Codable, Identifiable, Equatable {
    /// The vault's first address. It never changes, unlike `address`.
    let id: String
    var name: String
    /// The wallet (master key) this vault's key comes from, and its number there. nil: this phone can only watch.
    var root: String?
    var index: UInt64?
    /// The first record and the current one. Neither is secret, but the money can't be moved without them.
    let first: String
    var opening: String
    var address: String
    let safe: String, heir: String?, approved: String?
    let deadline: UInt64, delay: UInt64
    let pocket: String, cap: String, maxFee: String, smallest: String
    let created: Date
    var coin: GuardianCoin?
    /// Coins someone else (or a second deposit) left at this vault's address.
    var extras: [GuardianCoin] = []
    var tip: UInt64 = 0
    var checked: Date?
    var state = "idle"
    var unlock: UInt64?
    var pocketLeft = "0"
    var pending: GuardianPending?
    var events: [GuardianEvent] = []
    var closed = false
    /// Countdowns the owner confirmed as their own ("It was me").
    var confirmed: [String] = []
    /// The printed or saved vault card is in the owner's hands. Funding waits for it.
    var cardSaved = false
    var signed: [String] = []
    /// The amount chosen in set-up (micro-NOID). The limits were worked out from it, so funding sends exactly this.
    var planned: String?
    /// Addresses this vault had before its last moves. Nothing should be sent there any more.
    var formerAddresses: [String]?
    var everyAddress: [String] { [id, address] + (formerAddresses ?? []) }
    /// What it takes to move NOID before the check-in date. nil: this wallet's key alone (vaults made before the vault code).
    var lockKind: GuardianLock?
    /// Made on this phone. A vault that came from a card can be followed and clawed back, never funded from here: a
    /// forged card could name somebody else's safe.
    var madeHere: Bool?
    var lock: GuardianLock { lockKind ?? .wallet }
    /// Nothing but the smallest possible payment can leave, so the way out is a claw back.
    /// The limit is 0: the network refuses every call of this vault's key except closing to the safe (from build 160).
    var sealed: Bool { cap == "0" }
    var clawBackOnly: Bool { (UInt64(cap) ?? 0) <= (UInt64(smallest) ?? 0) && pocket == "0" }

    var balance: UInt64 { coin.flatMap { UInt64($0.amount) } ?? 0 }
    var funded: Bool { coin != nil }
    /// A countdown this phone didn't start and the owner hasn't claimed.
    var alarm: GuardianEvent? {
        guard !closed, state != "idle", let last = events.last(where: { $0.action == "announce" }), !last.mine, !confirmed.contains(last.txid) else { return nil }
        return last
    }
    var blocksLeft: UInt64 { guard let unlock else { return 0 }; return unlock > tip + 1 ? unlock - tip - 1 : 0 }
    var destination: String? { state == "idle" ? nil : events.last(where: { $0.action == "announce" })?.to }
    var pastDeadline: Bool { tip > 0 && tip + 1 >= deadline }
}

/// What a thief would need. The vault code is a second secret, never printed on the vault card.
enum GuardianLock: String, Codable, CaseIterable {
    case wallet, code, typed
    var title: String { switch self { case .wallet: "My wallet's key"; case .code: "My wallet's key and a vault code"; case .typed: "My wallet's key and a code I type every time" } }
    var detail: String { switch self {
        case .wallet: "Nothing extra to keep. Someone who gets your wallet's key can start a withdrawal, and you claw it back."
        case .code: "You write down one more code. Your wallet's key alone can't touch this vault. This phone keeps the code, so Claw back stays one tap."
        case .typed: "The code is not kept on this phone. Nobody with this phone can start anything, but you need your paper to claw back too." } }
}
/// A vault's code: 16 random bytes, written down as 8 groups. Kept on this phone only when the owner chose that; then it
/// never leaves the phone and is in no backup. It is useless without the wallet's own protected key.
enum GuardianCode {
    private static let service = "com.koajent.parano1d.guardian-code.v1"
    private static func query(_ vault: String) -> [String: Any] { [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: vault] }
    static func make() throws -> String {
        var bytes = Data(count: 16); defer { bytes.resetBytes(in: 0..<16) }
        guard bytes.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }) == errSecSuccess else { throw AppFailure("Secure random generation failed.") }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
    /// What was typed, without spaces, dashes or capitals; nil unless it is a whole code.
    static func clean(_ typed: String) -> String? {
        let text = typed.lowercased().filter { !$0.isWhitespace && $0 != "-" }
        return text.count == 32 && Data(hex: text) != nil ? text : nil
    }
    static func groups(_ code: String) -> [String] { let c = Array(code); return stride(from: 0, to: c.count, by: 4).map { String(c[$0..<min($0 + 4, c.count)]) } }
    static func save(_ code: String, vault: String) throws {
        guard let code = clean(code) else { throw AppFailure("The vault code has 8 groups of 4 letters and numbers.") }
        SecItemDelete(query(vault) as CFDictionary)
        var item = query(vault); item[kSecValueData as String] = Data(code.utf8); item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly; item[kSecAttrSynchronizable as String] = false
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess, load(vault) == code else { throw AppFailure("This phone couldn't keep the vault code.") }
    }
    static func load(_ vault: String) -> String? {
        var q = query(vault); q[kSecReturnData as String] = true
        var found: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &found) == errSecSuccess, let data = found as? Data else { return nil }
        return String(data: data, encoding: .utf8).flatMap(clean)
    }
    static func forget(_ vault: String) { SecItemDelete(query(vault) as CFDictionary) }
}

/// The rules for choosing a vault's settings. No storage or network, so every line is tested.
enum GuardianRules {
    static let blockSeconds: UInt64 = 30
    static let noid: UInt64 = 1_000_000
    static func blocks(hours: UInt64) -> UInt64 { hours * 3600 / blockSeconds }
    struct Preset: Identifiable, Equatable { let id: String, title: String, detail: String; let hours: UInt64, cap: UInt64, pocket: UInt64, checkIn: Int; let needsHeir: Bool }
    static let presets: [Preset] = [
        .init(id: "everyday", title: "Everyday saver", detail: "24-hour countdown · up to 10% at a time", hours: 24, cap: 10, pocket: 2, checkIn: 365, needsHeir: false),
        .init(id: "maximum", title: "Maximum security", detail: "3-day countdown · up to 5% at a time", hours: 72, cap: 5, pocket: 0, checkIn: 365, needsHeir: false),
        .init(id: "deep", title: "Deep lock", detail: "Nothing can leave except to your safe, with no waiting", hours: 24, cap: 0, pocket: 0, checkIn: 365, needsHeir: false),
        .init(id: "trader", title: "Trader", detail: "12-hour countdown · up to 20% at a time · small no-wait payments to one address", hours: 12, cap: 20, pocket: 5, checkIn: 365, needsHeir: false),
        .init(id: "family", title: "Family and inheritance", detail: "24-hour countdown · someone you choose can open it if you stop checking in", hours: 24, cap: 10, pocket: 0, checkIn: 180, needsHeir: true),
        .init(id: "custom", title: "Set my own", detail: "One question at a time. You choose everything", hours: 24, cap: 10, pocket: 0, checkIn: 365, needsHeir: false)]
    struct Limits: Equatable { let delay: UInt64, deadline: UInt64, cap: UInt64, pocket: UInt64, fee: UInt64, smallest: UInt64 }
    /// Turns what the owner picked into the vault's exact numbers, or says what to change.
    static func limits(amount: UInt64, tip: UInt64, hours: UInt64, capPercent: UInt64, pocket: UInt64, checkInDays: Int) -> Result<Limits, AppFailure> {
        guard tip > 0 else { return .failure(AppFailure("Your phone hasn't checked the chain yet. Try again in a moment.")) }
        guard (1...8760).contains(hours) else { return .failure(AppFailure("Choose a countdown between 1 hour and 1 year.")) }
        guard (0...100).contains(capPercent) else { return .failure(AppFailure("Choose a withdrawal limit between 0% and 100%.")) }
        guard (30...1825).contains(checkInDays) else { return .failure(AppFailure("Choose a check-in between 30 days and 5 years.")) }
        let delay = blocks(hours: hours), deadline = tip + blocks(hours: UInt64(checkInDays) * 24)
        guard deadline > tip + delay + 2880 else { return .failure(AppFailure("The check-in must be later than the countdown.")) }
        let smallest = deadline + delay + 1
        // Room for a network fee to rise, without letting a fee eat a small vault.
        let fee = min(noid, max(noid / 5, amount / 50))
        // 0 is exactly nothing: no countdown can even be started. Only a claw back leaves.
        let cap = capPercent == 0 ? 0 : max(smallest, amount / 100 * capPercent)
        // A countdown payment, one withdrawal and a claw back must all fit.
        let least = smallest * 2 + fee * 3
        guard amount >= least else { return .failure(AppFailure(L10n.f("This vault needs at least %@ NOID.", Amounts.format(String((least + 99_999) / 100_000 * 100_000)) ?? ""))) }
        guard pocket == 0 || cap > 0 else { return .failure(AppFailure("No-wait payments need a withdrawal limit above 0%.")) }
        guard pocket == 0 || (pocket >= smallest && pocket <= cap) else {
            return .failure(AppFailure(L10n.f("No-wait payments must be between %@ and %@ NOID, or off.", Amounts.format(String(smallest)) ?? "", Amounts.format(String(cap)) ?? "")))
        }
        return .success(Limits(delay: delay, deadline: deadline, cap: cap, pocket: pocket, fee: fee, smallest: smallest))
    }
    /// "about 23 h 40 min". Blocks arrive about every 30 seconds, so it is always "about".
    static func time(blocks: UInt64) -> String {
        let minutes = blocks * blockSeconds / 60
        if minutes < 1 { return L10n.t("under a minute") }
        if minutes < 60 { return L10n.f("about %@ min", String(minutes)) }
        if minutes < 2880 { return minutes % 60 == 0 ? L10n.f("about %@ h", String(minutes / 60)) : L10n.f("about %@ h %@ min", String(minutes / 60), String(minutes % 60)) }
        return L10n.f("about %@ days", String((minutes + 720) / 1440))
    }
    static func date(block: UInt64, tip: UInt64, now: Date = Date()) -> Date { now.addingTimeInterval((Double(block) - Double(tip)) * Double(blockSeconds)) }

    /// 0 to 100: how well this vault protects its owner, and what would raise it.
    static func score(_ v: GuardianRecord, alerts: Bool) -> (value: Int, missing: [String]) {
        var value = 30, missing: [String] = []
        func add(_ points: Int, _ ok: Bool, _ text: String) { if ok { value += points } else { missing.append(text) } }
        add(15, v.cardSaved, "Save or print the vault card")
        add(15, alerts, "Turn on notifications")
        add(10, v.lock != .wallet, "A vault code, so your wallet's key alone isn't enough")
        add(10, v.sealed || v.delay >= 2880, "A countdown of 24 hours or more")
        add(10, v.heir != nil, "Choose someone who can open it if you can't")
        add(10, v.pocket == "0" || v.approved != nil, "Turn no-wait payments off")
        return (value, missing)
    }

    /// The vault card: everything another phone needs to follow this vault, as one line of text. No key is in it:
    /// first record . current record (- when unchanged) . number, then c or t when a vault code is needed . no-wait address . name
    static let prefix = "p1w-guardian:1:"
    static func card(_ v: GuardianRecord) -> String {
        func pack(_ hex: String) -> String { Data(hex: hex)?.base64EncodedString() ?? "" }
        return prefix + [pack(v.first), v.opening == v.first ? "-" : pack(v.opening), v.index.map { String($0) + (v.lock == .wallet ? "" : v.lock == .code ? "c" : "t") } ?? "-", v.approved ?? "-", Data(v.name.utf8).base64EncodedString()].joined(separator: ".")
    }
    struct Card: Equatable { let first: String, opening: String, name: String, index: UInt64?, approved: String?; var lock = GuardianLock.wallet }
    static func read(card text: String) -> Card? {
        guard text.count < 16_384, let start = text.range(of: prefix) else { return nil }
        let line = text[start.upperBound...].components(separatedBy: .whitespacesAndNewlines).joined()
        let parts = line.components(separatedBy: ".")
        func unpack(_ s: String) -> String? { Data(base64Encoded: s).flatMap { (64...4096).contains($0.count) ? $0.map { String(format: "%02x", $0) }.joined() : nil } }
        guard parts.count == 5, let first = unpack(parts[0]), let opening = parts[1] == "-" ? first : unpack(parts[1]) else { return nil }
        if parts[3] != "-" { guard AddressValidator.valid(parts[3]) else { return nil } }
        let name = Data(base64Encoded: parts[4]).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        return Card(first: first, opening: opening, name: String(name.prefix(32)), index: UInt64(parts[2].filter(\.isNumber)).flatMap { $0 < 1000 ? $0 : nil }, approved: parts[3] == "-" ? nil : parts[3],
                    lock: parts[2].hasSuffix("c") ? .code : parts[2].hasSuffix("t") ? .typed : .wallet)
    }
}

/// Vault records live in their own file. They hold no key, so they are in the phone's own backup on purpose: without a
/// vault's record its money can't be moved, and a new phone must be able to get it back. Written whole, then read back.
final class GuardianFile: @unchecked Sendable {
    let url: URL?
    init(url: URL? = nil) {
        self.url = url ?? (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))?
            .appendingPathComponent("Guardian", isDirectory: true).appendingPathComponent("vaults.json")
    }
    /// nil: there is a file but it can't be read now, so nothing may be written over it.
    func load() -> [GuardianRecord]? {
        guard let url else { return nil }
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode([GuardianRecord].self, from: data)
    }
    func save(_ vaults: [GuardianRecord]) throws {
        guard let url else { throw AppFailure("This phone couldn't save the vault.") }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        try JSONEncoder().encode(vaults).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        guard let back = load(), back.map(\.id) == vaults.map(\.id), back.map(\.opening) == vaults.map(\.opening) else { throw AppFailure("This phone couldn't save the vault.") }
    }
}

@MainActor final class GuardianStore: ObservableObject {
    static let shared = GuardianStore()
    /// A vault changed in a way a paired watch should show.
    static let moved = Notification.Name("guardian.moved")
    /// The owner's own switch. Off until they turn it on.
    static let switchKey = "guardian.enabled.v1"
    @Published private(set) var vaults: [GuardianRecord] = []
    @Published private(set) var busy: String?
    @Published var notice: String?
    private let file: GuardianFile
    private var loaded = false
    private var checking = Set<String>()
    init(file: GuardianFile = GuardianFile()) { self.file = file; reload() }
    func reload() { if let found = file.load() { vaults = found; loaded = true } }
    func vault(_ id: String) -> GuardianRecord? { vaults.first { $0.id == id } }
    func change(_ id: String, _ edit: (inout GuardianRecord) -> Void) throws {
        guard loaded, let at = vaults.firstIndex(where: { $0.id == id }) else { throw AppFailure("This vault isn't on this phone.") }
        var next = vaults; edit(&next[at]); guard next != vaults else { return }
        let seen = vaults[at], now = next[at]; try file.save(next); vaults = next
        if seen.state != now.state || seen.closed != now.closed || seen.pending != now.pending || seen.confirmed != now.confirmed { NotificationCenter.default.post(name: Self.moved, object: nil) }
        if seen.address != now.address || seen.closed != now.closed || seen.pending != now.pending || seen.funded != now.funded { NotificationCenter.default.post(name: InstantAlerts.walletSyncNeeded, object: nil) }
    }
    func add(_ vault: GuardianRecord) throws {
        if !loaded { reload() }
        guard loaded else { throw AppFailure("This phone couldn't read its saved vaults. Unlock it and try again.") }
        guard self.vault(vault.id) == nil else { throw AppFailure("This vault is already on this phone.") }
        try file.save(vaults + [vault]); vaults.append(vault)
        NotificationCenter.default.post(name: InstantAlerts.walletSyncNeeded, object: nil)
    }
    /// Only a vault with no money in it can be taken off the list.
    func remove(_ id: String) throws {
        guard let v = vault(id), v.pending == nil, !v.funded, v.extras.isEmpty else { throw AppFailure("This vault still holds NOID.") }
        let next = vaults.filter { $0.id != id }; try file.save(next); vaults = next; GuardianCode.forget(id)
    }
    /// What the alert service needs to ring for these vaults: where each one is now and, while the owner's own call is on
    /// its way, that call's public ID and the address the vault will have next, so there is no gap after it lands.
    func watchList() async -> [InstantAlerts.VaultWatch] {
        if !loaded { reload() }
        var list: [InstantAlerts.VaultWatch] = []
        for v in vaults where !v.closed && v.tip > 0 && (v.funded || v.pending != nil) {
            if !list.contains(where: { $0.address == v.address }) { list.append(.init(address: v.address, since: v.tip, mine: v.pending?.txid)) }
            if let next = v.pending?.next, let look = try? await NativeCore.shared.call(["op": "guardian_inspect", "opening": next, "tip": v.tip]), let address = look["vault"] as? String,
               !list.contains(where: { $0.address == address }) { list.append(.init(address: address, since: v.tip, mine: nil)) }
        }
        return list
    }
    func nextIndex(root: String) -> UInt64 { (vaults.filter { $0.root == root }.compactMap(\.index).max().map { $0 + 1 }) ?? 0 }

    /// A token, NFT or anything else that isn't NOID on its way to a vault this phone knows, by any address it has had here.
    static func wouldStrand(_ request: [String: Any], vaults: Set<String>? = nil) -> Bool {
        let known = vaults ?? Set(shared.vaults.flatMap(\.everyAddress) + PayStore.shared.vaults.flatMap(\.everyAddress))
        return request.values.contains { ($0 as? String).map(known.contains) ?? false }
    }

    // MARK: the chain
    private func chain(_ address: String, node: DeviceNode) async throws -> [String: Any] {
        try await node.paymentOperation(["op": "guardian_chain", "owner": address])
    }
    static func coins(_ chain: [String: Any]) -> [GuardianCoin] {
        (chain["coins"] as? [[String: Any]] ?? []).compactMap {
            guard let slot = ($0["slot"] as? NSNumber)?.uint64Value, let amount = $0["amount"] as? String, let id = $0["creation_id"] as? String else { return nil }
            return GuardianCoin(slot: slot, amount: amount, creation_id: id)
        }.sorted { (UInt64($0.amount) ?? 0, $1.slot) > (UInt64($1.amount) ?? 0, $0.slot) }
    }
    static func history(_ address: String) async -> [(txid: String, spent: String)] {
        guard let found = try? await ExplorerClient.shared.address(address, maxAge: 0), let activity = found["activity"] as? [String: Any] else { return [] }
        return (activity["transactions"] as? [[String: Any]] ?? []).compactMap { row in (row["txid"] as? String).map { ($0, row["address_spent_micronoid"] as? String ?? "0") } }
    }
    /// Reads the vault's coin with a proof this phone checks. When the coin is gone, finds the transaction that spent it,
    /// follows it under the vault's own rules, and accepts it only when the next address really holds the money.
    func refresh(_ id: String, node: DeviceNode) async throws {
        guard checking.insert(id).inserted, var v = vault(id), !v.closed else { return }
        defer { checking.remove(id) }
        var facts = try await chain(v.address, node: node)
        var news: [GuardianEvent] = []
        for _ in 0..<16 {
            let found = Self.coins(facts), tip = (facts["tip"] as? NSNumber)?.uint64Value ?? v.tip
            guard tip >= v.tip else { throw AppFailure("The chain data is older than what this phone already checked. Nothing was changed.") }
            if v.coin == nil {
                // Never funded, or added from a card older than the vault's last move. The explorer only points at the
                // transaction; the vault's own rules and the coin proof at the end decide.
                let passed = found.isEmpty ? await Self.history(v.address).filter { $0.spent != "0" } : []
                guard found.isEmpty, let out = passed.last else { v.coin = found.first; v.extras = Array(found.dropFirst()); v.tip = tip; break }
                let old = try await node.paymentOperation(["op": "guardian_find", "amount": out.spent, "txids": [out.txid]])
                guard let page = old["page"] as? String, let height = (old["height"] as? NSNumber)?.uint64Value,
                      let call = try await NativeCore.shared.call(["op": "guardian_follow", "opening": v.opening, "page": page, "height": height])["call"] as? [String: Any],
                      let slot = (call["spent_slot"] as? NSNumber)?.uint64Value else { throw AppFailure("This vault has moved since the card was made, and this phone couldn't follow it yet. Open it again in a moment.") }
                v.coin = GuardianCoin(slot: slot, amount: out.spent, creation_id: "")
            }
            guard let known = v.coin else { break }
            if let here = found.first(where: { $0.slot == known.slot && $0.amount == known.amount && (known.creation_id.isEmpty || $0.creation_id == known.creation_id) }) {
                v.coin = here; v.extras = found.filter { $0 != here }; v.tip = tip; break
            }
            // Gone: who spent it, and how?
            var ids = [v.pending?.txid].compactMap { $0 }
            ids += await Self.history(v.address).filter { $0.spent != "0" }.map(\.txid)
            let from = v.tip > 2 ? max(v.tip - 2, tip > 399 ? tip - 399 : 1) : max(1, tip > 399 ? tip - 399 : 1)
            let spent = try await node.paymentOperation(["op": "guardian_find", "slot": known.slot, "creation_id": known.creation_id, "amount": known.amount, "txids": Array(Set(ids)).sorted(), "heights": [from, tip]])
            guard spent["found"] as? Bool == true, let page = spent["page"] as? String, let height = (spent["height"] as? NSNumber)?.uint64Value else {
                throw AppFailure("The NOID in this vault moved, and this phone couldn't read how yet. Open it again in a moment.")
            }
            let step = try await NativeCore.shared.call(["op": "guardian_follow", "opening": v.opening, "page": page, "height": height])
            guard let call = step["call"] as? [String: Any], let action = call["action"] as? String, let to = call["to"] as? String,
                  let amount = call["amount"] as? String, let fee = call["fee"] as? String, let txid = call["txid"] as? String,
                  call["spent_amount"] as? String == known.amount, (call["spent_slot"] as? NSNumber)?.uint64Value == known.slot else { throw AppFailure("The vault's history couldn't be read.") }
            let event = GuardianEvent(action: action, to: to, amount: amount, fee: fee, txid: txid, height: height, mine: v.signed.contains(txid))
            if let next = step["opening"] as? String {
                let look = try await NativeCore.shared.call(["op": "guardian_inspect", "opening": next, "tip": tip])
                guard let address = look["vault"] as? String, let left = call["left"] as? String, let slot = (call["next_slot"] as? NSNumber)?.uint64Value else { throw AppFailure("The vault's history couldn't be read.") }
                // The remainder is either at the next address, proven on the next pass of this loop, or was spent again
                // already, and then that call is followed too. If neither can be shown, nothing of this is kept.
                facts = try await chain(address, node: node)
                if !v.everyAddress.contains(address) { v.formerAddresses = (v.formerAddresses ?? []) + [v.address] }
                v.opening = next; v.address = address; v.coin = GuardianCoin(slot: slot, amount: left, creation_id: "")
            } else {
                // The last step has no next coin to prove it, so its receipt is checked against this phone's own chain.
                guard let settled = try? await node.fetchSettlement(transactionID: txid), settled.1 != nil else { throw AppFailure("The NOID in this vault moved, and this phone is still confirming where. Open it again in a moment.") }
                v.closed = true; v.coin = nil; v.extras = []; v.tip = tip
            }
            v.events.append(event); news.append(event)
            // Whatever was waiting spent the same coin, so it either is this call or can never land.
            if let waiting = v.pending, waiting.txid != txid { notice = "Another payment reached this vault first. Check what happened below." }
            v.pending = nil
            if v.closed { break }
        }
        if let waiting = v.pending, v.tip > waiting.lapsesAt { v.pending = nil; notice = "That didn't reach the chain in time. Nothing moved. You can try again." }
        if !v.closed {
            let look = try await NativeCore.shared.call(["op": "guardian_inspect", "opening": v.opening, "tip": v.tip])
            let status = look["status"] as? [String: Any]
            v.state = status?["state"] as? String ?? "idle"; v.unlock = (status?["unlock"] as? NSNumber)?.uint64Value; v.pocketLeft = status?["pocket_left"] as? String ?? "0"
        }
        v.checked = Date()
        // Things the owner changed while this was running (name, "It was me", a call just sent) stay as they are.
        let done = v
        try change(id) { now in
            let sentMeanwhile = now.pending != nil && now.pending != done.pending && !done.events.contains { $0.txid == now.pending?.txid } && done.opening == now.opening && now.signed != done.signed
            now.opening = done.opening; now.address = done.address; now.formerAddresses = done.formerAddresses; now.coin = done.coin; now.extras = done.extras; now.tip = done.tip; now.checked = done.checked
            now.state = done.state; now.unlock = done.unlock; now.pocketLeft = done.pocketLeft; now.events = done.events; now.closed = done.closed
            if !sentMeanwhile { now.pending = done.pending }
        }
        if !done.closed { proven[id] = (done.address, facts, Date()) } else { proven[id] = nil }
        for event in news { Self.alert(event, vault: done) }
        if let now = vault(id) { Self.schedule(now); GuardianCountdown.show(now) }
    }
    func refreshAll(node: DeviceNode) async { await GuardianTripwire.check(node: node); for v in vaults where !v.closed { try? await refresh(v.id, node: node) } }

    private var proven: [String: (address: String, facts: [String: Any], at: Date)] = [:]
    /// Facts a check proved moments ago. Under one block's time, so nothing older is ever signed against.
    static func recent(_ at: Date, now: Date = Date()) -> Bool { let age = now.timeIntervalSince(at); return age >= 0 && age < 15 }
    /// Look often while a call is on its way, so the screen says so soon after it lands.
    static func pause(waiting: Bool) -> Double { waiting ? 8 : 25 }

    // MARK: vault calls
    struct Review: Identifiable { let id: String; let vault: String; let action: String, to: String, amount: String, fee: String, left: String; let unlock: UInt64?; let plan: [String: Any]; let next: String? }
    /// Plans one call from facts this phone has just verified. Nothing is signed.
    func review(_ id: String, action: [String: Any], node: DeviceNode) async throws -> Review {
        try await refresh(id, node: node)
        guard let v = vault(id), !v.closed, let coin = v.coin else { throw AppFailure("There is no NOID in this vault.") }
        // The check above just proved these facts. Asking the chain a second time only made a claw back slower, so that
        // happens only when another check was already running and this one brought nothing of its own.
        let facts: [String: Any]
        if let p = proven[id], p.address == v.address, Self.recent(p.at), Self.coins(p.facts).contains(coin) { facts = p.facts } else { facts = try await chain(v.address, node: node) }
        guard Self.coins(facts).contains(coin) else { throw AppFailure("This vault changed just now. Try again.") }
        let close = ["claw_back", "recover"].contains(action["action"] as? String ?? "")
        // Under heavy load the doubled fee can pass the vault's own limit: the limit itself is then the most it may pay.
        let wanted = UInt64(facts[close ? "fee_close" : "fee_pay"] as? String ?? "") ?? 0
        let fee = min(wanted, UInt64(v.maxFee) ?? 0)
        let input: [String: Any] = ["tip": facts["tip"] ?? 0, "epoch_anchor": facts["epoch_anchor"] ?? "", "slot": coin.slot, "amount": coin.amount, "creation_id": coin.creation_id,
                                    "free_slots": facts["free_slots"] ?? [], "fee": String(fee)]
        var request: [String: Any] = ["op": "guardian_plan", "opening": v.opening, "chain": input, "do": action]
        if let approved = v.approved { request["approved"] = approved }
        let made = try await NativeCore.shared.call(request)
        guard let plan = made["plan"] as? [String: Any], let r = made["review"] as? [String: Any], let txid = r["txid"] as? String, let to = r["to"] as? String,
              let amount = r["amount"] as? String, let paid = r["fee"] as? String, let left = r["left_in_vault"] as? String else { throw AppFailure("The vault call couldn't be prepared.") }
        return Review(id: txid, vault: id, action: action["action"] as? String ?? "", to: to, amount: amount, fee: paid, left: left,
                      unlock: (r["unlock"] as? NSNumber)?.uint64Value, plan: plan, next: r["next_opening"] as? String)
    }
    /// Signs exactly what was reviewed and sends it. The signed bytes are saved first, so sending can be repeated.
    /// The code isn't on this phone: chosen that way, or the vault came from its card.
    func needsCode(_ r: Review) -> Bool { guard let v = vault(r.vault) else { return false }; return r.action != "recover" && v.lock != .wallet && GuardianCode.load(v.id) == nil }
    func approve(_ r: Review, code typed: String? = nil, wallet: WalletState, node: DeviceNode, approved already: LAContext? = nil) async throws {
        guard busy == nil else { throw AppFailure("A vault action is already running.") }
        guard let v = vault(r.vault) else { throw AppFailure("This vault isn't on this phone.") }
        var code: String?
        if r.action != "recover", v.lock != .wallet {
            code = typed.flatMap(GuardianCode.clean) ?? GuardianCode.load(v.id)
            guard code != nil else { throw AppFailure("Type this vault's code from your paper.") }
        }
        let reason = r.action == "claw_back" ? "Send everything in this vault to your safe" : r.action == "recover" ? "Open this vault" : "Approve this vault payment"
        // "Claw back all" asks once for the whole list. Only closing to the safe may reuse that answer.
        let context: LAContext
        if let already, r.action == "claw_back" { context = already } else { context = try await wallet.requireAuthentication(L10n.t(reason), fresh: true) }
        busy = "Signing on this phone…"; defer { busy = nil }
        let signed = try await WalletVault.shared.guardianSign(plan: r.plan, txid: r.id, root: v.root, index: v.index, code: code, opener: r.action == "recover" ? [v.heir, v.safe].compactMap { $0 } : nil, context: context)
        guard let intent = signed["intent_hex"] as? String, signed["txid"] as? String == r.id else { throw AppFailure("The vault call couldn't be signed.") }
        let height = (r.plan["height"] as? NSNumber)?.uint64Value ?? v.tip + 1
        try change(r.vault) { $0.signed.append(r.id); $0.pending = GuardianPending(action: r.action, to: r.to, amount: r.amount, txid: r.id, intent: intent, height: height, next: r.next) }
        busy = "Sending…"
        do { _ = try await node.paymentOperation(["op": "guardian_send", "intent_hex": intent, "txid": r.id, "height": height]) }
        catch { throw AppFailure(L10n.f("It's signed and saved, but sending failed: %@ Tap Send again.", L10n.t(error.localizedDescription))) }
    }
    func sendAgain(_ id: String, node: DeviceNode) async throws {
        guard busy == nil, let p = vault(id)?.pending else { return }
        busy = "Sending…"; defer { busy = nil }
        _ = try await node.paymentOperation(["op": "guardian_send", "intent_hex": p.intent, "txid": p.txid, "height": p.height])
    }

    /// Right before money goes in: the saved record must still produce exactly this address, safe and person.
    func proveBeforeFunding(_ id: String) async throws {
        guard let v = vault(id), v.madeHere == true, v.root != nil, v.cardSaved, v.opening == v.first, !v.closed, v.coin == nil else { throw AppFailure("This vault can't take NOID from here.") }
        let look = try await NativeCore.shared.call(["op": "guardian_inspect", "opening": v.opening, "tip": max(v.tip, 1)])
        guard look["vault"] as? String == v.address, v.address == v.id, look["safe"] as? String == v.safe, look["heir"] as? String == v.heir else { throw AppFailure("This vault's record is damaged. Don't put NOID in it. Make a new vault.") }
        if v.lock == .code, GuardianCode.load(v.id) == nil { throw AppFailure("This phone couldn't keep the vault code.") }
    }

    // MARK: making and adding vaults
    struct Draft { var name = "", safe = "", heir: String?, approved: String?, amount: UInt64 = 0, lock = GuardianLock.wallet, code: String?; var limits: GuardianRules.Limits; var tip: UInt64 }
    func create(_ d: Draft, wallet: WalletState) async throws -> String {
        guard let local = wallet.localWallet, local.recoveryVerified else { throw AppFailure("Confirm this wallet's backup first.") }
        let context = try await wallet.requireAuthentication(L10n.t("Create a Guardian vault"))
        let root = local.selectedRoot, index = nextIndex(root: local.selectedRoot)
        guard (d.lock == .wallet) == (d.code == nil) else { throw AppFailure("Type this vault's code from your paper.") }
        let key = try await WalletVault.shared.guardianKey(index: index, root: root, code: d.code, context: context)
        var terms: [String: Any] = ["vault_key": key, "safe": d.safe, "now": d.tip, "deadline": d.limits.deadline, "delay_blocks": d.limits.delay,
                                    "pocket": String(d.limits.pocket), "max_payout": String(d.limits.cap), "max_fee": String(d.limits.fee)]
        if let heir = d.heir { terms["heir"] = heir }
        if let approved = d.approved { terms["approved"] = approved }
        let made = try await NativeCore.shared.call(["op": "guardian_create", "terms": terms])
        guard let opening = made["opening"] as? String else { throw AppFailure("The vault couldn't be created.") }
        let id = made["vault"] as? String ?? ""
        // Kept before the vault exists here, so a vault is never listed without the code this phone promised to keep.
        if d.lock == .code, let code = d.code { try GuardianCode.save(code, vault: id) }
        do { return try await adopt(.init(first: opening, opening: opening, name: d.name, index: index, approved: d.approved, lock: d.lock), root: root, tip: d.tip, cardSaved: false, planned: String(d.amount)) }
        catch { GuardianCode.forget(id); throw error }
    }
    /// A vault from its card. Full control only when this wallet's own key is the vault's key; otherwise watch only.
    func importCard(_ text: String, code typed: String? = nil, wallet: WalletState, tip: UInt64) async throws -> String {
        guard let card = GuardianRules.read(card: text) else { throw AppFailure("This isn't a Guardian vault card.") }
        var root: String?
        let look = try await NativeCore.shared.call(["op": "guardian_inspect", "opening": card.opening, "tip": tip])
        let code = typed.flatMap(GuardianCode.clean)
        if typed != nil, code == nil { throw AppFailure("The vault code has 8 groups of 4 letters and numbers.") }
        if card.lock == .wallet || code != nil, let index = card.index, let local = wallet.localWallet, local.recoveryVerified {
            let context = try await wallet.requireAuthentication(L10n.t("Check whether this vault belongs to this wallet"))
            if try await WalletVault.shared.guardianKey(index: index, root: local.selectedRoot, code: code, context: context) == look["vault_key"] as? String { root = local.selectedRoot }
            else if code != nil { throw AppFailure("That code and this wallet don't open this vault. Nothing was added.") }
        }
        let id = try await adopt(card, root: root, tip: tip, cardSaved: true)
        if card.lock == .code, root != nil, let code { try GuardianCode.save(code, vault: id) }
        return id
    }
    private func adopt(_ card: GuardianRules.Card, root: String?, tip: UInt64, cardSaved: Bool, planned: String? = nil) async throws -> String {
        let start = try await NativeCore.shared.call(["op": "guardian_inspect", "opening": card.first, "tip": tip])
        let now = try await NativeCore.shared.call(["op": "guardian_inspect", "opening": card.opening, "tip": tip])
        func s(_ key: String) -> String { now[key] as? String ?? "" }
        // The two records must be the same vault: every rule equal, only the running state may differ.
        for key in ["safe", "heir", "vault_key", "deadline", "delay_blocks", "pocket", "max_payout", "max_fee"] {
            guard String(describing: start[key] ?? "") == String(describing: now[key] ?? "") else { throw AppFailure("This vault card is damaged.") }
        }
        guard let id = start["vault"] as? String, let deadline = (now["deadline"] as? NSNumber)?.uint64Value, let delay = (now["delay_blocks"] as? NSNumber)?.uint64Value else { throw AppFailure("This vault card is damaged.") }
        let status = now["status"] as? [String: Any]
        try add(GuardianRecord(id: id, name: card.name.isEmpty ? L10n.t("My vault") : card.name, root: root, index: root == nil ? nil : card.index, first: card.first, opening: card.opening,
                               address: s("vault"), safe: s("safe"), heir: now["heir"] as? String, approved: card.approved, deadline: deadline, delay: delay, pocket: s("pocket"), cap: s("max_payout"),
                               maxFee: s("max_fee"), smallest: s("smallest_withdrawal"), created: Date(), state: status?["state"] as? String ?? "idle",
                               unlock: (status?["unlock"] as? NSNumber)?.uint64Value, pocketLeft: status?["pocket_left"] as? String ?? "0", cardSaved: cardSaved, planned: planned, lockKind: card.lock == .wallet ? nil : card.lock, madeHere: !cardSaved))
        return id
    }

    // MARK: alerts from this phone
    nonisolated static func alertText(_ e: GuardianEvent, vault: GuardianRecord) -> (title: String, body: String)? {
        let to = String(e.to.prefix(6)) + "…" + String(e.to.suffix(4)), amount = (Amounts.format(e.amount) ?? "0") + " NOID"
        switch e.action {
        case "announce": return e.mine ? nil : (L10n.t("A withdrawal started from your vault"), L10n.f("It goes to %@. If this wasn't you, open the app and claw it back now.", to))
        case "claw_back": return (L10n.t("Everything is home"), L10n.f("%@ went to your safe.", amount))
        case "recover": return (L10n.t("Your vault was opened"), L10n.f("%@ went to %@.", amount, to))
        case "withdraw", "instant": return e.mine ? nil : (L10n.t("NOID left your vault"), L10n.f("%@ went to %@.", amount, to))
        default: return nil
        }
    }
    struct Reminder: Equatable { let id: String, title: String, body: String; let at: Date }
    /// Everything this phone should say later without checking anything: the end of a countdown, and the check-in date.
    /// Times come from block counts, so they are early rather than late.
    nonisolated static func reminders(_ v: GuardianRecord, now: Date = Date()) -> [Reminder] {
        guard !v.closed, v.funded, v.tip > 0 else { return [] }
        var list: [Reminder] = []
        func add(_ id: String, _ block: UInt64, before seconds: Double, _ title: String, _ body: String) {
            let at = GuardianRules.date(block: block, tip: v.tip, now: v.checked ?? now).addingTimeInterval(-seconds)
            if at > now { list.append(Reminder(id: "guardian-later-\(v.id.suffix(12))-\(id)", title: title, body: body, at: at)) }
        }
        if v.state == "countdown", let unlock = v.unlock {
            if v.alarm != nil {
                add("12h", unlock, before: 12 * 3600, L10n.t("12 hours left to claw back"), L10n.f("Someone is withdrawing from %@. If it isn't you, claw it back now.", v.name))
                add("1h", unlock, before: 3600, L10n.t("1 hour left to claw back"), L10n.f("Someone is withdrawing from %@. If it isn't you, claw it back now.", v.name))
            } else { add("ready", unlock, before: -120, L10n.t("Your withdrawal is ready"), L10n.f("The countdown for %@ has ended. Open the app to finish it.", v.name)) }
        }
        if v.root != nil {
            for days in [30.0, 7, 1] { add("date\(Int(days))", v.deadline, before: days * 86_400, L10n.t("Your vault's check-in date is near"), L10n.f("After %@, this phone can't open %@. Claw back and make a new vault before then.", GuardianRules.date(block: v.deadline, tip: v.tip, now: v.checked ?? now).formatted(date: .abbreviated, time: .omitted), v.name)) }
        } else if v.heir != nil { add("open", v.deadline, before: -600, L10n.t("A vault's check-in date has passed"), L10n.f("If you were chosen to open %@, you can do it now.", v.name)) }
        return list
    }
    private static func schedule(_ v: GuardianRecord) {
        let center = UNUserNotificationCenter.current(), all = ["12h", "1h", "ready", "date30", "date7", "date1", "open"].map { "guardian-later-\(v.id.suffix(12))-\($0)" }
        center.removePendingNotificationRequests(withIdentifiers: all)
        for r in reminders(v) {
            let content = UNMutableNotificationContent(); content.title = r.title; content.body = r.body; content.sound = .default; content.threadIdentifier = "guardian"; content.userInfo = ["route": "vault"]
            if r.id.hasSuffix("h") { content.interruptionLevel = .timeSensitive }
            center.add(UNNotificationRequest(identifier: r.id, content: content, trigger: UNTimeIntervalNotificationTrigger(timeInterval: max(1, r.at.timeIntervalSinceNow), repeats: false)))
        }
    }
    private static func alert(_ e: GuardianEvent, vault: GuardianRecord) {
        guard let text = alertText(e, vault: vault) else { return }
        let content = UNMutableNotificationContent()
        content.title = text.title; content.body = UserDefaults.standard.bool(forKey: "hideBalances") && e.action != "announce" ? L10n.t("Open the app to see what happened.") : text.body
        content.sound = .default; content.threadIdentifier = "guardian"; content.interruptionLevel = .timeSensitive; content.userInfo = ["route": "vault"]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "guardian-" + e.txid, content: content, trigger: nil))
    }
}

/// A paper safe: a brand-new wallet key shown once for the owner to write down. It is never stored, sent or logged.
enum PaperSafe {
    static func make() async throws -> (groups: [String], address: String) {
        var key = Data(count: 32); defer { key.resetBytes(in: 0..<key.count) }
        let status = key.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        guard status == errSecSuccess else { throw AppFailure("Secure random generation failed.") }
        let address = try await NativeCore.shared.address(master: key)
        return (groups(key), address)
    }
    static func groups(_ key: Data) -> [String] {
        let text = Array(key.map { String(format: "%02x", $0) }.joined())
        return stride(from: 0, to: text.count, by: 4).map { String(text[$0..<min($0 + 4, text.count)]) }
    }
    /// What the owner typed back, as the address it opens. Spaces, line breaks and capitals don't matter.
    static func address(typed: String) async throws -> String {
        let clean = typed.lowercased().filter { !$0.isWhitespace && $0 != "-" }
        guard clean.count == 64, var key = Data(hex: clean) else { throw AppFailure("The key has 16 groups of 4 letters and numbers.") }
        defer { key.resetBytes(in: 0..<key.count) }
        return try await NativeCore.shared.address(master: key)
    }
}
