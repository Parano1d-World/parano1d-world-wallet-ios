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
