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

/// Build 103/300 (owner 15 Dec: "a good place to view your separate stakes: progress bar, duration"). Each locked
/// output of this token, from this phone's verified holdings: how many, until which block, about when, and how far
/// along. The start block comes from the stake's own history row when this phone has one.
struct TokenStakesSection: View {
    let asset: String
    @EnvironmentObject private var data: LiveData
    @EnvironmentObject private var node: DeviceNode
    @EnvironmentObject private var wallet: WalletState
    @State private var starts: [UInt64: UInt64] = [:]
    private struct Lock: Identifiable { let id: String; let units: UInt64; let unlock: UInt64 }
    private var locks: [Lock] {
        guard let tip = node.verifiedHeight else { return [] }
        return data.holdings.compactMap { item -> Lock? in
            guard item.type == "token", item.asset == asset, item.text("owner") == wallet.address,
                  let unlock = UInt64(item.text("unlock_height")), unlock > tip, let units = UInt64(item.text("units")) else { return nil }
            return Lock(id: item.text("root").isEmpty ? "\(unlock)-\(units)" : item.text("root"), units: units, unlock: unlock)
        }.sorted { $0.unlock < $1.unlock }
    }
    var body: some View {
        let list = locks
        if !list.isEmpty {
            Section {
                ForEach(list) { lock in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Label(wallet.amount((Amounts.format(String(lock.units)) ?? "—") + " " + (TokenNames.name(asset) ?? L10n.t("tokens"))), systemImage: "lock.fill")
                                .font(Theme.subheadline.weight(.semibold))
                            Spacer()
                            if let start = starts[lock.unlock], lock.unlock > start {
                                Text(L10n.f("%@ days", String(max(1, Int((Double(lock.unlock - start) * 30 / 86_400).rounded())))))
                                    .font(Theme.caption).foregroundStyle(Theme.secondary)
                            }
                        }
                        if let start = starts[lock.unlock] {
                            ProgressView(value: StakeHistoryCard.progress(start: start, unlock: lock.unlock, tip: node.verifiedHeight)).tint(Theme.mint)
                        }
                        Text(L10n.f("Unlocks at block %@", lock.unlock.formatted()) + " · " + StakeHistoryCard.remaining(unlock: lock.unlock, tip: node.verifiedHeight))
                            .font(Theme.caption2).foregroundStyle(Theme.secondary)
                    }.padding(.vertical, 4)
                }
            } header: { Text("Staked") } footer: { Text("Staked tokens stay in your wallet and can't be sent until their unlock block.") }
            .themedRow()
            .task(id: list.map(\.id).joined()) { await loadStarts() }
        }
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

