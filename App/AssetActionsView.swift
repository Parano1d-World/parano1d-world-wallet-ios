import SwiftUI

struct AssetActionsView:View {
    @AppStorage(DisplayStyle.storageKey) private var appDisplayStyle="system"
    var item:NativeItem?=nil
    @EnvironmentObject private var data:LiveData
    @AppStorage(HiddenAssets.storageKey) private var rawHidden=Data()
    @Environment(\.dismiss) private var dismiss
    var body:some View {
        List {
            if let item, item.type == "nft" {
                NavigationLink {NFTDetail(item:item)} label: {ThemedLabel("View NFT", systemImage: "square.stack")}
            } else if let item {
                Section {
                    LabeledContent("Balance",value:Amounts.format(item.text("units")) ?? "—")
                    VStack(alignment:.leading,spacing:4) {
                        Text("Asset ID").font(Theme.caption).foregroundStyle(Theme.secondary)
                        Text(item.asset).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }.themedRow()
                TokenStakesSection(asset:item.asset)
                Section {
                    NavigationLink {SendView(initialAsset:item.id)} label: {ThemedLabel("Send token", systemImage: "arrow.up.right")}
                    Button {rawHidden=HiddenAssets.encode(HiddenAssets.adding(HiddenAssets.decode(rawHidden),key:HiddenAssets.tokenKey(item.asset),label:String(item.asset.prefix(12))+"…"));dismiss()} label: {Label("Hide from Home",systemImage:"eye.slash")}
                }.themedRow()
            } else {
                Section {
                    NavigationLink {SendView()} label: {ThemedLabel("Send NOID", systemImage: "arrow.up.right")}
                    NavigationLink {ReceiptLookupView(scope:.all)} label: {ThemedLabel("Receipts", systemImage: "checkmark.shield")}
                } footer: {Text("To receive NOID, tap Receive on Home and share your address or QR code.")}.themedRow()
            }
        }.modifier(WalletSettingsSurface()).navigationTitle(item == nil ? "NOID" : "Token")
    }
}

/// Build 103/300 (owner 15 Dec: "a good place to view your separate stakes: progress bar, duration"); 104/301
/// (owner: "add the progress bar for each… make it look better, don't forget logos"). Each locked output of this
/// token, from this phone's verified holdings, as a card: the token's logo with a lock, how many, the lock period, a
/// progress bar, the start and unlock blocks and about when. The start block is the stake's own block when this phone
/// has it; otherwise it is taken from the standard periods (7, 30 or 90 days) and marked "about".
struct TokenStakesSection: View {
    let asset: String
    @EnvironmentObject private var data: LiveData
    @EnvironmentObject private var node: DeviceNode
    @EnvironmentObject private var wallet: WalletState
    @State private var starts: [UInt64: UInt64] = [:]
    @State private var rewards: StakingSummary?
    private struct Lock: Identifiable { let id: String; let units: UInt64; let unlock: UInt64 }
    static let periods: [UInt64] = [7, 30, 90].map { $0 * 2880 }
    /// The start block: the stake's own when known, else the shortest standard period that has already begun.
    static func start(unlock: UInt64, tip: UInt64?, known: UInt64?) -> (block: UInt64, exact: Bool)? {
        if let known, known < unlock { return (known, true) }
        guard let tip else { return nil }
        for period in periods where unlock > period && unlock - period <= tip { return (unlock - period, false) }
        return nil
    }
    private var locks: [Lock] {
        guard let tip = node.verifiedHeight else { return [] }
        return data.holdings.compactMap { item -> Lock? in
            guard item.type == "token", item.asset == asset, item.text("owner") == wallet.address,
                  let unlock = UInt64(item.text("unlock_height")), unlock > tip &+ 1, let units = UInt64(item.text("units")) else { return nil }
            return Lock(id: item.text("root").isEmpty ? "\(unlock)-\(units)" : item.text("root"), units: units, unlock: unlock)
        }.sorted { $0.unlock < $1.unlock }
    }
    private var name: String { TokenNames.name(asset) ?? L10n.t("tokens") }
    var body: some View {
        let list = locks
        if !list.isEmpty {
            let total = list.reduce(UInt64(0)) { $0 &+ $1.units }
            Section {
                ForEach(list) { lock in card(lock) }
                if asset == SiteStake.oneAsset, let rewards { rewardsCard(rewards) }
            } header: {
                HStack {
                    Text("Staked")
                    Spacer()
                    Text(wallet.amount((Amounts.format(String(total)) ?? "—") + " " + name)).monospacedDigit()
                }
            } footer: { Text("Staked tokens stay in your wallet and can't be sent until their unlock block.") }
            .themedRow()
            .task(id: list.map(\.id).joined()) {
                await loadStarts()
                if asset == SiteStake.oneAsset, !wallet.offlineMode { rewards = await StakingRewards.load(owner: wallet.address) }
            }
        }
    }
    @ViewBuilder private func card(_ lock: Lock) -> some View {
        let tip = node.verifiedHeight
        let begun = Self.start(unlock: lock.unlock, tip: tip, known: starts[lock.unlock])
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                HistoryAssetIcon(asset: asset, size: 40)
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: "lock.fill").font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.background)
                            .padding(3).background(Circle().fill(Theme.mint)).offset(x: 4, y: 4)
                    }
                VStack(alignment: .leading, spacing: 2) {
                    Text(wallet.amount((Amounts.format(String(lock.units)) ?? "—") + " " + name))
                        .font(Theme.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
                    if let begun {
                        let days = max(1, Int((Double(lock.unlock - begun.block) * 30 / 86_400).rounded()))
                        Text(L10n.f("%@ days", String(days)) + (begun.exact ? "" : " " + L10n.t("(about)")))
                            .font(Theme.caption).foregroundStyle(Theme.secondary)
                    }
                }
                Spacer(minLength: 8)
                if let begun {
                    Text(String(Int((StakeHistoryCard.progress(start: begun.block, unlock: lock.unlock, tip: tip) * 100).rounded())) + "%")
                        .font(Theme.subheadline.weight(.semibold)).foregroundStyle(Theme.mint).monospacedDigit()
                }
            }
            ProgressView(value: begun.map { StakeHistoryCard.progress(start: $0.block, unlock: lock.unlock, tip: tip) } ?? 0)
                .tint(Theme.mint)
            HStack {
                Text(begun.map { ($0.exact ? "" : "~") + L10n.f("Locked at #%@", $0.block.formatted()) } ?? "")
                Spacer()
                Text(L10n.f("Unlocks #%@", lock.unlock.formatted()))
            }.font(Theme.caption2).foregroundStyle(Theme.secondary).monospacedDigit()
            Text(StakeHistoryCard.remaining(unlock: lock.unlock, tip: tip)).font(Theme.caption).foregroundStyle(Theme.secondary)
        }
        .padding(12)
        .background(Theme.mint.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.mint.opacity(0.18)))
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
    /// Build 105/302 (website handoff 15 Dec): what the O1 Network Fund has paid this wallet, and an estimate of what
    /// it may pay a day, worded as an estimate. Nothing is shown for a part that isn't known.
    @ViewBuilder private func rewardsCard(_ info: StakingSummary) -> some View {
        let estimate = StakingRewards.estimateMicro(avg: info.avgDailyMicro, weight: info.weight, total: info.totalWeight)
        if info.payoutCount > 0 || estimate != nil {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Image(systemName: "gift.fill").font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.background)
                        .frame(width: 32, height: 32).background(Circle().fill(Theme.mint))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Staking rewards").font(Theme.subheadline.weight(.semibold))
                        Text("Paid in NOID by the O1 Network Fund, straight to this wallet. Nothing to claim.")
                            .font(Theme.caption2).foregroundStyle(Theme.secondary)
                    }
                }
                if info.payoutCount > 0 {
                    LabeledContent("NOID from the fund", value: fundLine(info))
                        .font(Theme.caption).fontWeight(.semibold)
                }
                if let estimate {
                    Text(StakingRewards.estimateLine(daily: estimate.daily, share: estimate.share, avg: info.avgDailyMicro ?? 0))
                        .font(Theme.caption).foregroundStyle(Theme.secondary)
                }
                ForEach(info.recent.prefix(5)) { payout in
                    Link(destination: ExplorerPages.primaryTransaction(payout.id)) {
                        HStack {
                            Text(payoutWhen(payout))
                            Spacer()
                            Text(payoutAmount(payout)).foregroundStyle(Theme.mint).monospacedDigit()
                        }.font(Theme.caption)
                    }
                }
            }
            .padding(12)
            .background(Theme.mint.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.mint.opacity(0.18)))
        }
    }
    private func noid(_ micro: String) -> String {
        let text: String = Amounts.format(micro) ?? "0"
        return wallet.amount(text + " NOID")
    }
    private func fundLine(_ info: StakingSummary) -> String {
        let total: String = noid(String(info.payoutTotalMicro))
        let count: String = L10n.f("%@ payouts", String(info.payoutCount))
        return total + " · " + count
    }
    private func payoutWhen(_ payout: StakingSummary.Payout) -> String {
        if let time = payout.time { return time.formatted(date: .abbreviated, time: .shortened) }
        return L10n.f("block %@", payout.height.formatted())
    }
    private func payoutAmount(_ payout: StakingSummary.Payout) -> String {
        "+" + noid(String(payout.micro))
    }
    private func loadStarts() async {
        guard let root = wallet.accounts.first(where: { $0.index == 0 })?.address,
              let rows = try? await LocalPaymentHistory.shared.load(root: root, owner: wallet.address) else { return }
        var found: [UInt64: UInt64] = [:]
        for row in rows where row["local_kind"] as? String == "Stake" {
            guard let unlock = UInt64(row["stake_unlock"] as? String ?? ""), let height = (row["height"] as? NSNumber)?.uint64Value else { continue }
            found[unlock] = height
        }
        starts = found
    }
}
