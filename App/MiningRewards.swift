import SwiftUI

/// Build 133 (owner, 23 Dec: "make sure mining rewards show up in tx history … good visuals and accurate clear data").
/// A block reward is new NOID created by a block this wallet mined (the explorer's `coinbase` row). One reward reads
/// like any deposit with a mining icon; a day's run of rewards reads as one entry with the total and its blocks.
/// Display only: balances and sending still come from this phone's own node.
enum MiningRewards {
    static let groupKey = "mining_group"
    static func isMining(_ row: [String: Any]) -> Bool {
        row["coinbase"] as? Bool == true && row["local_kind"] == nil && row[groupKey] == nil
    }
    static func micro(_ row: [String: Any]) -> UInt64 { UInt64(row["address_received_micronoid"] as? String ?? "") ?? 0 }

    /// Runs of 3 or more mining rewards on the same day (next to each other in the list) become one entry. Shorter runs
    /// stay as they are. Order is kept.
    static func grouped(_ rows: [[String: Any]], now: Date = Date()) -> [[String: Any]] {
        var out: [[String: Any]] = []
        var run: [[String: Any]] = []
        func flush() {
            if run.count >= 3 { out.append(group(run, now: now)) } else { out.append(contentsOf: run) }
            run = []
        }
        for row in rows {
            if isMining(row), let last = run.last, HistoryRows.dayLabel(last, now: now) != HistoryRows.dayLabel(row, now: now) { flush() }
            if isMining(row) { run.append(row) } else { flush(); out.append(row) }
        }
        flush()
        return out
    }
    static func group(_ run: [[String: Any]], now: Date = Date()) -> [String: Any] {
        let total = run.reduce(UInt64(0)) { $0.addingReportingOverflow(micro($1)).overflow ? $0 : $0 + micro($1) }
        let heights = run.compactMap { ($0["height"] as? NSNumber)?.uint64Value }
        var out: [String: Any] = [groupKey: run, "row_id": "mining:" + (run.first?["txid"] as? String ?? UUID().uuidString),
                                  "mining_total_micronoid": String(total), "mining_count": run.count]
        if let t = run.first?["timestamp"] { out["timestamp"] = t }
        if let lo = heights.min(), let hi = heights.max() { out["mining_from"] = NSNumber(value: lo); out["mining_to"] = NSNumber(value: hi) }
        return out
    }
}

/// The NOID coin with a small pick badge.
struct MiningRewardIcon: View {
    var size: CGFloat = 32
    var body: some View {
        Image("NOIDCoin").resizable().scaledToFit().frame(width: size, height: size)
            .overlay(alignment: .bottomTrailing) {
                Image(systemName: "hammer.fill").font(.system(size: size * 0.26, weight: .bold)).foregroundStyle(Theme.background)
                    .padding(size * 0.09).background(Circle().fill(Theme.mint)).offset(x: size * 0.12, y: size * 0.12)
            }.accessibilityLabel("Mining reward")
    }
}

/// The card inside one reward's details: what it is, how much, which block, how settled.
struct MiningRewardCard: View {
    let row: [String: Any]
    let tip: UInt64?
    @EnvironmentObject private var wallet: WalletState
    var body: some View {
        let amount = Amounts.format(String(MiningRewards.micro(row)))
        let height = (row["height"] as? NSNumber)?.uint64Value
        let depth: UInt64? = height.flatMap { h in tip.map { $0 >= h ? $0 - h + 1 : 0 } } ?? (row["confirmations"] as? NSNumber)?.uint64Value
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                MiningRewardIcon(size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Mining reward").font(Theme.headline)
                    Text(wallet.hideBalances || amount == nil ? "••••" : "+" + amount! + " NOID").font(.title3.weight(.semibold)).foregroundStyle(Theme.mint)
                }
            }
            Text("New NOID created by a block this wallet mined. Nobody sent it: the network paid it to the block's miner.")
                .font(Theme.caption).foregroundStyle(Theme.secondary)
            if let height { LabeledContent("Block", value: height.formatted()).font(Theme.caption) }
            if let stamp = (row["timestamp"] as? NSNumber)?.doubleValue {
                LabeledContent("Mined", value: Date(timeIntervalSince1970: stamp).formatted(date: .abbreviated, time: .shortened)).font(Theme.caption)
            }
            if let depth { LabeledContent("Confirmations", value: depth.formatted()).font(Theme.caption) }
        }.padding(12).background(Theme.mint.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// A day's run of block rewards as one entry: count, total, block range; open to see each block.
struct MiningGroupRow: View {
    let row: [String: Any]
    let hideAmounts: Bool
    @State private var open = false
    var body: some View {
        let rewards = row[MiningRewards.groupKey] as? [[String: Any]] ?? []
        let total = Amounts.format(row["mining_total_micronoid"] as? String ?? "")
        let from = (row["mining_from"] as? NSNumber)?.uint64Value, to = (row["mining_to"] as? NSNumber)?.uint64Value
        VStack(alignment: .leading, spacing: 8) {
            Button { withAnimation { open.toggle() } } label: {
                HStack(spacing: 12) {
                    MiningRewardIcon(size: 32)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.f("Mining rewards · %@ blocks", String(rewards.count))).font(Theme.subheadline.weight(.semibold)).lineLimit(1)
                        Text(from.flatMap { f in to.map { t in L10n.f("Blocks %@ to %@", f.formatted(), t.formatted()) } } ?? L10n.t("Block rewards"))
                            .font(Theme.caption2).foregroundStyle(Theme.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Text(hideAmounts || total == nil ? "••••" : "+" + total! + " NOID").font(Theme.subheadline.weight(.semibold)).foregroundStyle(Theme.mint).lineLimit(1)
                    Image(systemName: open ? "chevron.up" : "chevron.down").font(Theme.caption).foregroundStyle(Theme.secondary)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            if open {
                Text("New NOID created by blocks this wallet mined, added up for this day. Each block is listed below.")
                    .font(Theme.caption).foregroundStyle(Theme.secondary)
                ForEach(Array(rewards.prefix(100).enumerated()), id: \.offset) { _, reward in
                    let id = reward["txid"] as? String ?? ""
                    HStack {
                        Text(((reward["height"] as? NSNumber)?.uint64Value).map { L10n.f("Block %@", $0.formatted()) } ?? L10n.t("Block"))
                            .font(Theme.caption.monospacedDigit())
                        if let stamp = (reward["timestamp"] as? NSNumber)?.doubleValue {
                            Text(Date(timeIntervalSince1970: stamp).formatted(date: .omitted, time: .shortened)).font(Theme.caption2).foregroundStyle(Theme.secondary)
                        }
                        Spacer()
                        Text(hideAmounts ? "••••" : "+" + (Amounts.format(String(MiningRewards.micro(reward))) ?? "—") + " NOID").font(Theme.caption.weight(.semibold)).foregroundStyle(Theme.mint)
                        if id.count == 64 {
                            NavigationLink { TransactionExplainView(txid: id) } label: { Image(systemName: "info.circle").foregroundStyle(Theme.mint) }
                                .accessibilityLabel("Explain this reward")
                        }
                    }
                }
                if rewards.count > 100 { Text(L10n.f("and %@ more", String(rewards.count - 100))).font(Theme.caption2).foregroundStyle(Theme.secondary) }
            }
        }.padding(12).themedCard(14)
    }
}

// MARK: Build 137: pool payouts and staking rewards, named and drawn like the rest

/// Who paid a deposit, from the explorer's public address labels (LuckyPool, O1 Network Fund …). Display only: the
/// sender itself is read from the transaction's inputs; the label only names it. Kept on this device.
enum PayerLabels {
    static let key = "history.payerLabels.v1"        // address → "entity|kind|checkedAt"
    static let poolKey = "history.poolPayouts.v1"    // txid → pool name
    static func stored(_ address: String) -> (entity: String, kind: String, at: Double)? {
        guard let raw = (UserDefaults.standard.dictionary(forKey: key) as? [String: String])?[address] else { return nil }
        let p = raw.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard p.count == 3, let at = Double(p[2]) else { return nil }
        return (p[0], p[1], at)
    }
    static func store(_ address: String, entity: String, kind: String) {
        var map = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]
        map[address] = entity + "|" + kind + "|" + String(Date().timeIntervalSince1970)
        if map.count > 400 { map = Dictionary(uniqueKeysWithValues: map.suffix(400).map { ($0.key, $0.value) }) }
        UserDefaults.standard.set(map, forKey: key)
    }
    /// The label for an address: known ones kept for 30 days, unlabelled ones re-checked after a day.
    static func label(for address: String) async -> (entity: String, kind: String)? {
        guard AddressValidator.valid(address) else { return nil }
        if let s = stored(address) {
            let age = Date().timeIntervalSince1970 - s.at
            if !s.entity.isEmpty, age < 30 * 86400 { return (s.entity, s.kind) }
            if s.entity.isEmpty, age < 86400 { return nil }
        }
        guard PrivacyLevel.serverLookups, var parts = URLComponents(url: ExplorerClient.ownExplorer, resolvingAgainstBaseURL: false) else { return nil }
        parts.queryItems = [URLQueryItem(name: "id", value: address), URLQueryItem(name: "page", value: "1")]
        guard let url = parts.url, !ParanoidNetwork.blocked(url) else { return nil }
        var request = URLRequest(url: url); request.timeoutInterval = 10; request.httpShouldHandleCookies = false
        let session = URLSession(configuration: .ephemeral, delegate: RejectRedirects(), delegateQueue: nil)
        guard let (data, response) = try? await session.data(for: request), (response as? HTTPURLResponse)?.statusCode == 200, data.count < 2_000_000,
              let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any], body["address"] as? String == address else { return nil }
        let found = parse(body["label"])
        store(address, entity: found?.entity ?? "", kind: found?.kind ?? "")
        return found
    }
    static func parse(_ raw: Any?) -> (entity: String, kind: String)? {
        guard let l = raw as? [String: Any], l["verified"] as? Bool == true,
              let entity = (l["entity"] as? String).flatMap({ NameRecordRules.plainText($0, max: 40) }), !entity.isEmpty,
              let kind = l["kind"] as? String, kind.range(of: "^[a-z]{2,16}$", options: .regularExpression) != nil else { return nil }
        return (entity, kind)
    }
    static func rememberPool(txid: String, pool: String) {
        var map = UserDefaults.standard.dictionary(forKey: poolKey) as? [String: String] ?? [:]
        map[txid.lowercased()] = pool
        if map.count > 2000 { map = Dictionary(uniqueKeysWithValues: map.suffix(2000).map { ($0.key, $0.value) }) }
        UserDefaults.standard.set(map, forKey: poolKey)
    }
    static func pool(_ row: [String: Any]) -> String? {
        guard let id = (row["txid"] as? String)?.lowercased() else { return nil }
        return (UserDefaults.standard.dictionary(forKey: poolKey) as? [String: String])?[id]
    }
    static let checkedKey = "history.payerChecked.v1"
    /// Incoming deposits with no known sender, checked once each (up to 12 a refresh): the transaction's inputs name
    /// the payer, and its public label names a pool or the fund. True when something new was found.
    @MainActor static func classifyDeposits(_ rows: [[String: Any]], owner: String) async -> Bool {
        var checked = Set(UserDefaults.standard.stringArray(forKey: checkedKey) ?? [])
        var found = false, asked = 0
        for row in rows where asked < 12 {
            guard let id = (row["txid"] as? String)?.lowercased(), !checked.contains(id), row["coinbase"] as? Bool != true,
                  row["local_kind"] == nil, HistoryRows.counterparty(row) == nil,
                  let received = UInt64(row["address_received_micronoid"] as? String ?? ""), received > 0,
                  (UInt64(row["address_spent_micronoid"] as? String ?? "") ?? 1) == 0 else { continue }
            asked += 1
            guard let body = await ExplorerClient.shared.transactionBody(id), let tx = body["tx"] as? [String: Any],
                  let from = tx["inputOwner"] as? String, AddressValidator.valid(from), from != owner else { continue }
            checked.insert(id)
            let wasPool = pool(row) != nil, wasReward = StakingRewards.isReward(row: row)
            await classify(txid: id, sender: from)
            if (pool(row) != nil) != wasPool || StakingRewards.isReward(row: row) != wasReward { found = true }
        }
        UserDefaults.standard.set(Array(checked.prefix(3000)), forKey: checkedKey)
        return found
    }
    /// Called once the row knows who sent it: the fund marks a staking reward, a labelled pool a mining payout.
    @MainActor static func classify(txid: String, sender: String) async {
        if sender == StakingRewards.fund { StakingRewards.rememberReward(txid); return }
        if let l = await label(for: sender), l.kind == "pool" { rememberPool(txid: txid, pool: l.entity) }
    }
}

/// The NOID coin with a small lock badge, for staking rewards.
struct StakingRewardIcon: View {
    var size: CGFloat = 32
    var body: some View {
        Image("NOIDCoin").resizable().scaledToFit().frame(width: size, height: size)
            .overlay(alignment: .bottomTrailing) {
                Image(systemName: "lock.fill").font(.system(size: size * 0.24, weight: .bold)).foregroundStyle(Theme.background)
                    .padding(size * 0.1).background(Circle().fill(Theme.mint)).offset(x: size * 0.12, y: size * 0.12)
            }.accessibilityLabel("Staking reward")
    }
}

/// The card inside a staking reward or a pool payout: what it is, who paid, how much.
struct PaidRewardCard: View {
    let row: [String: Any]
    let pool: String?
    @EnvironmentObject private var wallet: WalletState
    var body: some View {
        let amount = Amounts.format(String(MiningRewards.micro(row)))
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                if pool != nil { MiningRewardIcon(size: 40) } else { StakingRewardIcon(size: 40) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(pool.map { L10n.f("Mining payout · %@", $0) } ?? L10n.t("Staking reward")).font(Theme.headline)
                    Text(wallet.hideBalances || amount == nil ? "••••" : "+" + amount! + " NOID").font(.title3.weight(.semibold)).foregroundStyle(Theme.mint)
                }
            }
            Text(pool != nil
                 ? L10n.t("Your share of blocks the pool mined, paid out by the pool. The pool is named by its public label on the explorer.")
                 : L10n.t("Paid in NOID by the O1 Network Fund to wallets with ONE staked. Your staked ONE never left your wallet."))
                .font(Theme.caption).foregroundStyle(Theme.secondary)
            LabeledContent("Paid by", value: pool ?? "O1 Network Fund").font(Theme.caption)
            if let height = (row["height"] as? NSNumber)?.uint64Value { LabeledContent("Block", value: height.formatted()).font(Theme.caption) }
            if let stamp = (row["timestamp"] as? NSNumber)?.doubleValue {
                LabeledContent("When", value: Date(timeIntervalSince1970: stamp).formatted(date: .abbreviated, time: .shortened)).font(Theme.caption)
            }
        }.padding(12).background(Theme.mint.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
