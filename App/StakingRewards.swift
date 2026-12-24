import Foundation

/// Build 105/302 (website handoff, 15 Dec; owner: "make
/// sure it shows those rewards; if estimated rewards are shown make sure we display it"). Display only: staking itself
/// is on the website, and phones only approve.
/// - Rewards: the O1 Network Fund pays NOID straight to the wallet; nothing is claimed.
/// - Estimate: the fund's recent daily average × this wallet's share of all locked ONE, shown as an estimate.
/// - Auto-unlock: a lock ends by itself at its unlock block; the phone says so once.
/// The figures come from the Parano1d World explorer (a display source, like the price); balances and spending always
/// come from this phone's own node. Nothing is asked in Parano1d mode.
struct StakingSummary {
    struct Payout: Identifiable { let id: String; let height: UInt64; let time: Date?; let micro: UInt64 }
    var avgDailyMicro: Decimal?
    /// Days the website's average covers (fund.avgOverDays), when it says.
    var avgOverDays: Int?
    var totalWeight: Decimal?
    /// Build 106/303 (website handoff 15 Dec, from the fund's real payouts): rewards follow locked ONE, not weight.
    var lockedUnits: Decimal?
    var totalLockedUnits: Decimal?
    var weight: Decimal?
    var payoutCount: Int = 0
    var payoutTotalMicro: UInt64 = 0
    var recent: [Payout] = []
}

/// Build 128 (owner, 22 Dec: "mark the locked tokens unlocked cleanly"). An unlock is not a transaction: the lock ends by
/// itself at its block. History marks the stake unlocked once this phone has verified that block, the same rule as the
/// "unlocked" alert and Send (spendable when unlock <= verified tip + 1).
enum StakeUnlock {
    static let key = "staking.verifiedTip.v1"
    static var tip: UInt64? {
        get { (UserDefaults.standard.object(forKey: key) as? NSNumber)?.uint64Value }
        set { if let newValue { UserDefaults.standard.set(NSNumber(value: newValue), forKey: key) } }
    }
    static func unlocked(unlock: UInt64?, tip: UInt64?) -> Bool {
        guard let unlock, unlock > 0, let tip else { return false }
        return unlock <= tip &+ 1
    }
    static func unlocked(_ row: [String: Any], tip: UInt64? = StakeUnlock.tip) -> Bool {
        unlocked(unlock: UInt64(row["stake_unlock"] as? String ?? ""), tip: tip)
    }
    /// Build 129 (owner, 22 Dec: "i want to see the staking rewards deposit and unlock info in tx history"). An ended
    /// stake also gets its own history entry at its unlock block. It is not a transaction (nothing was sent), so it
    /// carries no txid; its time is the stake's time plus the blocks in between (30 s each), shown as "about".
    static let eventKey = "stake_unlock_event"
    static func withUnlockEvents(_ rows: [[String: Any]], tip: UInt64?) -> [[String: Any]] {
        var events: [[String: Any]] = []
        for row in rows where row["local_kind"] as? String == "Stake" {
            guard let id = row["txid"] as? String, unlocked(row, tip: tip),
                  let unlock = UInt64(row["stake_unlock"] as? String ?? "") else { continue }
            var event: [String: Any] = [eventKey: true, "local_kind": "Unlock", "row_id": "unlock-" + id, "stake_txid": id,
                                        "height": NSNumber(value: unlock), "stake_unlock": String(unlock)]
            for key in ["stake_asset", "stake_units", "asset_id"] { if let value = row[key] { event[key] = value } }
            if let start = (row["height"] as? NSNumber)?.uint64Value, unlock > start,
               let time = (row["timestamp"] as? NSNumber)?.doubleValue, time > 0 {
                event["timestamp"] = NSNumber(value: time + Double(unlock - start) * 30)
            }
            events.append(event)
        }
        guard !events.isEmpty else { return rows }
        // Newest first, like the list: each entry goes before the first row from an earlier block.
        var out = rows
        for event in events.sorted(by: { ($0["height"] as! NSNumber).uint64Value > ($1["height"] as! NSNumber).uint64Value }) {
            let unlock = (event["height"] as! NSNumber).uint64Value
            let index = out.firstIndex { other in
                guard other[eventKey] == nil, HistoryRows.phase(other) != "Pending", let height = (other["height"] as? NSNumber)?.uint64Value else { return false }
                return height < unlock
            } ?? out.count
            out.insert(event, at: index)
        }
        return out
    }
}


enum StakingRewards {
    static let fund = "o1r3djxaz54k47kr54x76cwqkhl6xqucescv943m5m8uvc5w6x7euqct3h07"
    static let fundName = "O1 Network Fund"
    static let rewardKey = "staking.rewardTxids.v1"
    static let alertedKey = "staking.rewardAlerted.v1"
    static let locksKey = "staking.knownLocks.v1"

    /// Build 137: a deposit whose inputs this phone read as the fund's is remembered as a reward.
    static func rememberReward(_ txid: String) {
        let id = txid.lowercased()
        guard id.count == 64, id.allSatisfy(\.isHexDigit) else { return }
        var known = UserDefaults.standard.stringArray(forKey: rewardKey) ?? []
        guard !known.contains(id) else { return }
        known.insert(id, at: 0)
        UserDefaults.standard.set(Array(known.prefix(500)), forKey: rewardKey)
    }
    /// A received payment this phone knows came from the fund.
    static func isReward(_ txid: String) -> Bool { (UserDefaults.standard.stringArray(forKey: rewardKey) ?? []).contains(txid) }
    /// Build 119 (owner, 19 Dec: "You dont think its the staking reward"): a received row is also a reward when the
    /// explorer says it came from the fund, even if the Staking screen hasn't loaded its payout list on this phone yet.
    static func isReward(row: [String: Any]) -> Bool {
        if let id = row["txid"] as? String, isReward(id) { return true }
        return row["explorer_with"] as? String == fund
    }

    static func decimal(_ value: Any?) -> Decimal? {
        if let text = value as? String { return Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")) }
        if let number = value as? NSNumber { return number.decimalValue }
        return nil
    }

    /// Estimated NOID a day: average × weight ÷ total (a preview adds the new weight to the total first). Nothing when
    /// any part is missing or zero: no "0" and no guess.
    static func estimateMicro(avg: Decimal?, weight: Decimal?, total: Decimal?, preview: Bool = false) -> (daily: Decimal, share: Decimal)? {
        guard let avg, avg > 0, let weight, weight > 0, let total else { return nil }
        let all = preview ? total + weight : total
        guard all > 0 else { return nil }
        let share = weight / all
        return (avg * share, share)
    }

    /// The website's wording: "Estimated ≈ 0.819 NOID a day · 0.36% of all locked ONE × the fund's recent average of
    /// 230.4 NOID a day. An estimate, not a promise: the fund decides each payout."
    /// The program's term weight (7 days 1×, 30 days 1.5×, 90 days 2×), from a lock's length in days; unknown counts as 1×.
    static func termBps(days: UInt64?) -> UInt64 {
        guard let days else { return 10_000 }
        if days >= 60 { return 20_000 }
        if days >= 19 { return 15_000 }
        return 10_000
    }

    /// Splits the wallet's estimate across its stakes by weight (units × term). The wallet-wide First Crew boost is the
    /// same for every stake, so it cancels out. Each entry: micro-NOID a day, and until that stake's unlock block.
    static func split(daily: Decimal, stakes: [(units: UInt64, days: UInt64?, blocksLeft: UInt64)]) -> [(daily: Decimal, toUnlock: Decimal)] {
        var weights: [Decimal] = []
        for stake in stakes {
            // By units: payouts are the same per locked ONE whatever the lock period (checked on chain, 15 Dec).
            let units: Decimal = Decimal(stake.units)
            weights.append(units)
        }
        let sum: Decimal = weights.reduce(Decimal(0), +)
        guard sum > 0, daily > 0 else { return [] }
        var out: [(daily: Decimal, toUnlock: Decimal)] = []
        for (index, stake) in stakes.enumerated() {
            let part: Decimal = daily * weights[index] / sum
            let days: Decimal = Decimal(stake.blocksLeft) / 2880
            out.append((part, part * days))
        }
        return out
    }

    /// NOID with "≈", rounded to the given places.
    static func approx(_ micro: Decimal, places: Int = 3) -> String {
        var value: Decimal = micro / 1_000_000
        var rounded = Decimal()
        NSDecimalRound(&rounded, &value, places, .plain)
        return "≈ " + NSDecimalNumber(decimal: rounded).stringValue
    }

    /// The daily estimate in NOID, 3 decimals, for the large number.
    static func dailyText(_ daily: Decimal) -> String {
        var value: Decimal = daily / 1_000_000
        var rounded = Decimal()
        NSDecimalRound(&rounded, &value, 3, .plain)
        return "≈ " + NSDecimalNumber(decimal: rounded).stringValue
    }

    static func estimateLine(daily: Decimal, share: Decimal, avg: Decimal, days: Int? = nil) -> String {
        func noid(_ micro: Decimal, _ places: Int) -> String {
            var value = micro / 1_000_000, rounded = Decimal()
            NSDecimalRound(&rounded, &value, places, .plain)
            return NSDecimalNumber(decimal: rounded).stringValue
        }
        var percent = share * 100, roundedPercent = Decimal()
        NSDecimalRound(&roundedPercent, &percent, 2, .plain)
        // One literal "%": L10n.f fills in %@ only, so "%%" would show doubled (Android's catch, 15 Dec).
        let percentText: String = NSDecimalNumber(decimal: roundedPercent).stringValue
        if let days {
            return L10n.f("Estimated ≈ %@ NOID a day · %@% of all locked ONE × the fund's average of %@ NOID a day over the last %@ days. An estimate, not a promise: the fund decides each payout.",
                          noid(daily, 3), percentText, noid(avg, 1), String(days))
        }
        return L10n.f("Estimated ≈ %@ NOID a day · %@% of all locked ONE × the fund's recent average of %@ NOID a day. An estimate, not a promise: the fund decides each payout.",
                      noid(daily, 3), percentText, noid(avg, 1))
    }

    static func parse(mine: [String: Any], network: [String: Any]?) -> StakingSummary {
        var summary = StakingSummary()
        let fund = (network?["fund"] as? [String: Any]) ?? (mine["fund"] as? [String: Any])
        summary.avgDailyMicro = decimal(fund?["avgDailyMicro"])
        if let days = uint(fund?["avgOverDays"]), days > 0, days < 1000 { summary.avgOverDays = Int(days) }
        summary.totalWeight = decimal(network?["totalWeight"]) ?? decimal(mine["totalWeight"])
        summary.weight = decimal(mine["weight"])
        summary.totalLockedUnits = decimal(network?["lockedUnits"])
        summary.lockedUnits = decimal(mine["lockedUnits"])
        if let payouts = mine["payouts"] as? [String: Any] {
            summary.payoutCount = Int(clamping: uint(payouts["count"]) ?? 0)
            summary.payoutTotalMicro = uint(payouts["totalMicro"]) ?? 0
            summary.recent = (payouts["recent"] as? [[String: Any]] ?? []).prefix(20).compactMap { row in
                guard let txid = row["txid"] as? String, txid.count == 64, txid.allSatisfy(\.isHexDigit),
                      let micro = uint(row["amountMicro"]) else { return nil }
                let height: UInt64 = uint(row["height"]) ?? 0
                let seconds = (row["ts"] as? NSNumber)?.doubleValue
                let time = seconds.map { Date(timeIntervalSince1970: $0 > 10_000_000_000 ? $0 / 1000 : $0) }
                return StakingSummary.Payout(id: txid, height: height, time: time, micro: micro)
            }
        }
        return summary
    }

    private static func uint(_ value: Any?) -> UInt64? {
        if let text = value as? String { return UInt64(text) }
        if let number = value as? NSNumber, number.int64Value >= 0 { return number.uint64Value }
        return nil
    }

    private static func get(_ query: String?) async throws -> [String: Any] {
        var parts = URLComponents(string: "https://parano1dworld.com/api/explorer/staking")!
        if let query { parts.queryItems = [URLQueryItem(name: "id", value: query)] }
        guard let url = parts.url, !ParanoidNetwork.blocked(url) else { throw AppFailure(ParanoidNetwork.message) }
        var request = URLRequest(url: url); request.timeoutInterval = 12
        request.cachePolicy = .reloadIgnoringLocalCacheData; request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count < 1_000_000,
              let body = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw AppFailure("Staking data unavailable.") }
        return body
    }

    /// Build 132: another address's staking summary, read only for its profile badge. Never remembered or alerted.
    static func peek(owner: String) async -> StakingSummary? {
        guard AddressValidator.valid(owner), let mine = try? await get(owner) else { return nil }
        return parse(mine: mine, network: nil)
    }
    static func load(owner: String) async -> StakingSummary? {
        guard AddressValidator.valid(owner), let mine = try? await get(owner) else { return nil }
        let network = try? await get(nil)
        let summary = parse(mine: mine, network: network)
        await remember(summary)
        return summary
    }

    /// Keeps the fund's payout ids (so history can name them) and alerts once for each new one.
    @MainActor static func remember(_ summary: StakingSummary) {
        let defaults = UserDefaults.standard
        var known = Set(defaults.stringArray(forKey: rewardKey) ?? [])
        let first = known.isEmpty
        var alerted = Set(defaults.stringArray(forKey: alertedKey) ?? [])
        for payout in summary.recent {
            known.insert(payout.id)
            if !first, !alerted.contains(payout.id) { WalletActivityNotifications.stakingReward(id: payout.id, micronoid: payout.micro) }
            alerted.insert(payout.id)
        }
        defaults.set(Array(known.prefix(500)), forKey: rewardKey)
        defaults.set(Array(alerted.prefix(500)), forKey: alertedKey)
    }

    /// Auto-unlock: each lock this phone has seen is remembered; once the verified block passes its unlock block, one
    /// "unlocked" alert. Nothing to claim; the tokens are spendable again.
    @MainActor static func observeUnlocks(owner: String, items: [NativeItem], tip: UInt64?) {
        guard let tip, AddressValidator.valid(owner) else { return }
        let defaults = UserDefaults.standard
        var known = defaults.dictionary(forKey: locksKey + owner) as? [String: String] ?? [:]
        for item in items where item.type == "token" && item.text("owner") == owner {
            guard let unlock = UInt64(item.text("unlock_height")), unlock > tip &+ 1, !item.text("units").isEmpty else { continue }
            known["\(item.asset)|\(unlock)|\(item.text("units"))"] = item.asset
        }
        for (key, asset) in known {
            let parts = key.split(separator: "|")
            guard parts.count == 3, let unlock = UInt64(parts[1]), unlock <= tip &+ 1 else { continue }  // spendable from here, as Send and consensus count it
            WalletActivityNotifications.stakeUnlocked(id: key, asset: asset, units: String(parts[2]))
            known.removeValue(forKey: key)
        }
        defaults.set(known, forKey: locksKey + owner)
    }
}
