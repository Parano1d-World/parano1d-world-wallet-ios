import SwiftUI

/// What a "Received" history row really was, read from the transaction's inputs and outputs in our node's index.
/// Display only: balances and sending always come from this phone's own node, and the row keeps its
/// "Explorer-reported activity" line until a receipt is checked.
enum HistoryInsight: Equatable {
    /// Someone bought an NFT you listed. `art` is the listing this phone saw, when it can be tied to this sale.
    case nftSold(price: UInt64, art: NFTListingMemo?)
    /// Your own token buy: your coin went in, the market kept `paid`, and the change came back to you.
    case tokenBuy(paid: UInt64, fee: UInt64, change: UInt64)
}

/// An NFT this wallet listed for sale, as the phone's verified listings showed it. Kept on this device so the NFT
/// can still be shown after it has sold and left the market.
struct NFTListingMemo: Codable, Equatable {
    let root: String
    let seller: String
    let collection: String
    let serial: String
    let ask: String
    let metadata: String
    var item: NativeItem {
        NativeItem(fields: ["type": "nft", "collection_id": collection, "serial": serial, "metadata_hash": metadata, "owner": seller])
    }
}

@MainActor enum HistoryInsights {
    static let listingsKey = "nft.ownListings.v1"
    static let salesKey = "nft.soldByTx.v1"
    /// The market's own records spend from this all-zero address.
    static let marketOwner = "o1qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqzd5kxq"
    /// A listing's record carries this deposit; spending it is how a sale shows in a transaction.
    static let listingDeposit: UInt64 = 100_000
    private static var found: [String: HistoryInsight] = [:]
    private static var checked: [String: Date] = [:]

    private static func hex64(_ s: String) -> Bool { s.count == 64 && s.allSatisfy(\.isHexDigit) }

    static func listings() -> [String: NFTListingMemo] {
        guard let raw = UserDefaults.standard.data(forKey: listingsKey) else { return [:] }
        return (try? JSONDecoder().decode([String: NFTListingMemo].self, from: raw)) ?? [:]
    }
    /// Called with each verified listings snapshot: keeps the listings this wallet is selling.
    static func remember(_ items: [NativeItem], owner: String) {
        guard AddressValidator.valid(owner) else { return }
        var store = listings()
        var changed = false
        for item in items where item.type == "listing" && item.text("seller") == owner {
            let root = item.text("root").lowercased()
            guard hex64(root), hex64(item.collection), hex64(item.text("metadata_hash")),
                  UInt64(item.text("serial")) != nil, UInt64(item.text("ask_micronoid")) != nil, store[root] == nil else { continue }
            store[root] = NFTListingMemo(root: root, seller: owner, collection: item.collection.lowercased(), serial: item.text("serial"),
                                         ask: item.text("ask_micronoid"), metadata: item.text("metadata_hash").lowercased())
            changed = true
        }
        guard changed else { return }
        if store.count > 1_000 { store = Dictionary(uniqueKeysWithValues: store.prefix(1_000).map { ($0.key, $0.value) }) }
        if let raw = try? JSONEncoder().encode(store) { UserDefaults.standard.set(raw, forKey: listingsKey) }
    }
    private static func savedSale(_ txid: String) -> NFTListingMemo? {
        guard let raw = UserDefaults.standard.data(forKey: salesKey),
              let map = try? JSONDecoder().decode([String: NFTListingMemo].self, from: raw) else { return nil }
        return map[txid]
    }
    private static func saveSale(_ txid: String, _ memo: NFTListingMemo) {
        var map = (UserDefaults.standard.data(forKey: salesKey).flatMap { try? JSONDecoder().decode([String: NFTListingMemo].self, from: $0) }) ?? [:]
        map[txid] = memo
        if let raw = try? JSONEncoder().encode(map) { UserDefaults.standard.set(raw, forKey: salesKey) }
    }
    static func cached(_ txid: String) -> HistoryInsight? { found[txid] }

    /// Only rows the explorer reports as money in with nothing out, which is where both mix-ups happen.
    static func candidate(_ row: [String: Any]) -> Bool {
        guard row["local_kind"] == nil, row["coinbase"] as? Bool != true,
              let id = row["txid"] as? String, hex64(id), !StakingRewards.isReward(id),
              let received = UInt64(row["address_received_micronoid"] as? String ?? ""), received > 0,
              UInt64(row["address_spent_micronoid"] as? String ?? "") == 0 else { return false }
        return true
    }

    static func insight(for row: [String: Any], owner: String) async -> HistoryInsight? {
        guard candidate(row), AddressValidator.valid(owner), let id = row["txid"] as? String,
              let received = UInt64(row["address_received_micronoid"] as? String ?? "") else { return nil }
        if let known = found[id] { return known }
        if let last = checked[id], Date().timeIntervalSince(last) < 600 { return nil }
        checked[id] = Date()
        guard let body = await ExplorerClient.shared.transactionBody(id), let tx = body["tx"] as? [String: Any],
              let height = (tx["height"] as? NSNumber)?.uint64Value,
              let inputs = body["inputs"] as? [[String: Any]], let outputs = body["outputs"] as? [[String: Any]] else { return nil }
        func amount(_ x: [String: Any]) -> UInt64? { (x["amountMicro"] as? NSNumber)?.uint64Value }
        let inAmounts = inputs.compactMap(amount)
        guard inAmounts.count == inputs.count else { return nil }
        let toMe = outputs.filter { $0["owner"] as? String == owner }
        guard toMe.count == 1, amount(toMe[0]) == received else { return nil }
        let others = outputs.filter { $0["owner"] as? String != owner }
        let hasAsset = others.contains { amount($0) == 0 }
        let fee = (tx["feeMicro"] as? NSNumber)?.uint64Value ?? 0
        var result: HistoryInsight?
        if tx["inputOwner"] as? String == marketOwner, hasAsset, inputs.count == 2,
           let poolIn = inAmounts.max(), let poolOut = others.compactMap(amount).max(), poolOut > poolIn,
           let mine = inAmounts.min(), mine > received {
            // A market record in, plus one coin; the market grew, and the rest came back here: you bought tokens.
            let paid = poolOut - poolIn
            if mine == received + paid + fee { result = .tokenBuy(paid: paid, fee: fee, change: received) }
        } else if tx["inputOwner"] as? String != owner, hasAsset, inAmounts.contains(listingDeposit) {
            // A listing's record was spent and its price paid here: an NFT you listed was bought.
            var art = savedSale(id)
            if art == nil {
                let slots = Set(inputs.compactMap { ($0["slot"] as? NSNumber)?.uint64Value })
                for memo in listings().values where memo.seller == owner && UInt64(memo.ask) == received {
                    let places = await ExplorerClient.shared.outputPlaces(memo.root)
                    if places.contains(where: { slots.contains($0.slot) && $0.height < height }) { art = memo; saveSale(id, memo); break }
                }
            }
            result = .nftSold(price: received, art: art)
        }
        if let result { found[id] = result }
        return result
    }
}

/// The NFT's own art for a sold NFT, or a neutral NFT mark when this phone can't tie the sale to a listing.
struct SoldNFTIcon: View {
    let art: NFTListingMemo?
    var size: CGFloat = 32
    @EnvironmentObject private var wallet: WalletState
    @AppStorage("externalMedia") private var artwork = true
    var body: some View {
        Group {
            if let art { AssetRowIcon(item: art.item, size: size, enabled: artwork && !wallet.locked, allowNetwork: !wallet.offlineMode) }
            else {
                Image(systemName: "square.stack.3d.up").font(.system(size: size * 0.42)).foregroundStyle(Theme.mint)
                    .frame(width: size, height: size).background(Theme.soft).clipShape(RoundedRectangle(cornerRadius: size * 0.3))
            }
        }
        .overlay(alignment: .bottomTrailing) {
            Image(systemName: "tag.fill").font(.system(size: max(8, size * 0.22), weight: .bold)).foregroundStyle(Theme.background)
                .padding(3).background(Circle().fill(Theme.mint)).offset(x: 4, y: 4)
        }
    }
}

struct HistoryInsightTitle {
    @MainActor static func title(_ insight: HistoryInsight, collectionName: (String) -> String) -> String {
        switch insight {
        case .nftSold(_, let art?): return L10n.f("Sold %@", collectionName(art.collection) + " #" + art.serial)
        case .nftSold: return L10n.t("NFT sold")
        case .tokenBuy: return L10n.t("Bought tokens")
        }
    }
    static func amount(_ insight: HistoryInsight) -> (text: String, incoming: Bool)? {
        switch insight {
        case .nftSold(let price, _): return Amounts.format(String(price)).map { ("+" + $0 + " NOID", true) }
        case .tokenBuy(let paid, let fee, _): return Amounts.format(String(paid + fee)).map { ("−" + $0 + " NOID", false) }
        }
    }
}

/// The opened card for an NFT sale or a token buy, in the same tile look as swaps, stakes and payments.
struct HistoryInsightCard: View {
    let insight: HistoryInsight
    @EnvironmentObject private var wallet: WalletState
    @EnvironmentObject private var live: LiveData
    @AppStorage("nft.collectionNames.v1") private var rawCollectionNames = Data()
    @AppStorage("externalMedia") private var artwork = true
    private func name(_ id: String) -> String {
        CollectionPresentation.name(id: id, collections: live.collections,
                                    names: (try? JSONDecoder().decode([String: String].self, from: rawCollectionNames)) ?? [:])
    }
    private func noid(_ v: UInt64) -> String { wallet.amount((Amounts.format(String(v)) ?? "0") + " NOID") }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch insight {
            case .nftSold(let price, let art):
                HStack(spacing: 12) {
                    if let art {
                        AssetRowIcon(item: art.item, size: 72, enabled: artwork && !wallet.locked, allowNetwork: !wallet.offlineMode)
                    } else { SoldNFTIcon(art: nil, size: 56) }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("You sold").font(Theme.caption2).foregroundStyle(Theme.secondary)
                        Text(art.map { name($0.collection) + " #" + $0.serial } ?? L10n.t("An NFT you listed"))
                            .font(Theme.headline).lineLimit(2).minimumScaleFactor(0.7)
                        Text(L10n.f("for %@", noid(price))).font(Theme.subheadline.weight(.semibold)).foregroundStyle(Theme.mint)
                    }
                    Spacer(minLength: 0)
                }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.mint.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                VStack(spacing: 6) {
                    LabeledContent("Sale price received", value: noid(price)).fontWeight(.semibold)
                    LabeledContent("NFT went to", value: L10n.t("The buyer"))
                    if art == nil { Text("Shown from the block's data. The NFT's picture appears for sales of listings this phone has seen.").font(Theme.caption2).foregroundStyle(Theme.secondary).frame(maxWidth: .infinity, alignment: .leading) }
                }.font(Theme.caption).padding(10).background(Theme.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            case .tokenBuy(let paid, let fee, let change):
                HStack(spacing: 12) {
                    Image("NOIDCoin").resizable().scaledToFit().frame(width: 40, height: 40)
                        .overlay(alignment: .bottomTrailing) {
                            Image(systemName: "arrow.left.arrow.right").font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.background)
                                .padding(3).background(Circle().fill(Theme.mint)).offset(x: 4, y: 4)
                        }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("You bought tokens").font(Theme.caption2).foregroundStyle(Theme.secondary)
                        Text(L10n.f("Paid %@", noid(paid))).font(Theme.headline).lineLimit(1).minimumScaleFactor(0.7)
                    }
                    Spacer(minLength: 0)
                }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                VStack(spacing: 6) {
                    LabeledContent("Paid to the market", value: noid(paid)).fontWeight(.semibold)
                    LabeledContent("Network fee", value: noid(fee))
                    LabeledContent("Change back to you", value: noid(change))
                    Text("Not a deposit: your own coin paid for the tokens and the rest came straight back.")
                        .font(Theme.caption2).foregroundStyle(Theme.secondary).frame(maxWidth: .infinity, alignment: .leading)
                }.font(Theme.caption).padding(10).background(Theme.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }
}
