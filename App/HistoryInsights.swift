import SwiftUI

/// What a "Received" history row really was, read from the transaction's inputs and outputs in our node's index.
/// Display only: balances and sending always come from this phone's own node, and the row keeps its
/// "Explorer-reported activity" line until a receipt is checked.
enum HistoryInsight: Equatable {
    /// Someone bought an NFT you listed. `art` is the listing this phone saw, when it can be tied to this sale.
    /// `net` is what the balance actually gained, when the listing's own small record coin was this wallet's too.
    case nftSold(price: UInt64, art: NFTListingMemo?, net: UInt64?)
    /// Your own token buy: your coin went in, the market kept `paid`, and the change came back to you.
    case tokenBuy(paid: UInt64, fee: UInt64, change: UInt64)
    /// Build 117 (website kit 0112): you bought an NFT from a listing. `total` is what left your balance (price plus fee).
    case nftBought(ask: UInt64, fee: UInt64, total: UInt64, art: NFTListingMemo, seller: String)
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

    /// Rows that can be a token buy or an NFT sale: money in with nothing out (older explorer rows), a row the
    /// explorer itself marks (website kit 0108), or money in where only a listing record's small coin went out.
    static func candidate(_ row: [String: Any]) -> Bool {
        guard row["local_kind"] == nil, row["coinbase"] as? Bool != true,
              let id = row["txid"] as? String, hex64(id), !StakingRewards.isReward(id),
              let received = UInt64(row["address_received_micronoid"] as? String ?? ""), received > 0,
              let spent = UInt64(row["address_spent_micronoid"] as? String ?? "") else { return false }
        return spent == 0 || row["explorer_kind"] != nil || spent <= listingDeposit
    }
    /// Build 117: a row the explorer marks as this wallet's NFT purchase (more went out than came in).
    static func buyCandidate(_ row: [String: Any]) -> Bool {
        guard row["local_kind"] == nil, row["coinbase"] as? Bool != true, row["explorer_kind"] as? String == "nft_buy",
              let id = row["txid"] as? String, hex64(id),
              let received = UInt64(row["address_received_micronoid"] as? String ?? ""),
              let spent = UInt64(row["address_spent_micronoid"] as? String ?? "") else { return false }
        return spent > received
    }
    static func anyCandidate(_ row: [String: Any]) -> Bool { candidate(row) || buyCandidate(row) }

    static func insight(for row: [String: Any], owner: String) async -> HistoryInsight? {
        if buyCandidate(row) { return await purchase(for: row, owner: owner) }
        guard candidate(row), AddressValidator.valid(owner), let id = row["txid"] as? String,
              let received = UInt64(row["address_received_micronoid"] as? String ?? "") else { return nil }
        let spent = UInt64(row["address_spent_micronoid"] as? String ?? "") ?? 0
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
            let slots = Set(inputs.compactMap { ($0["slot"] as? NSNumber)?.uint64Value })
            func tied(_ memo: NFTListingMemo) async -> Bool {
                let places = await ExplorerClient.shared.outputPlaces(memo.root)
                return places.contains(where: { slots.contains($0.slot) && $0.height < height })
            }
            if art == nil {
                for memo in listings().values where memo.seller == owner && UInt64(memo.ask) == received {
                    if await tied(memo) { art = memo; saveSale(id, memo); break }
                }
            }
            // Build 115: sales of listings this phone never saw, from the explorer's record of the listing (website
            // kit 0108). Used only when this wallet is the seller and the listing's own output is one of the sale's inputs.
            if art == nil, let sale = (body["nftSale"] as? [String: Any]) ?? (row["explorer_nft_sale"] as? [String: Any]),
               sale["seller"] as? String == owner, let root = (sale["listingRoot"] as? String)?.lowercased(), hex64(root),
               let collection = (sale["collectionId"] as? String)?.lowercased(), hex64(collection),
               let meta = (sale["metadataHash"] as? String)?.lowercased(), hex64(meta) {
                let serial = (sale["serial"] as? String) ?? (sale["serial"] as? NSNumber)?.stringValue ?? ""
                let ask = (sale["askMicro"] as? String) ?? (sale["askMicro"] as? NSNumber)?.stringValue ?? ""
                if UInt64(serial) != nil, UInt64(ask) != nil {
                    let memo = NFTListingMemo(root: root, seller: owner, collection: collection, serial: serial, ask: ask, metadata: meta)
                    if await tied(memo) { art = memo; saveSale(id, memo) }
                }
            }
            result = .nftSold(price: received, art: art, net: spent > 0 && spent < received ? received - spent : nil)
        }
        if let result { found[id] = result }
        return result
    }
}

extension HistoryInsights {
    /// Build 117 (website kit 0112, owner 18 Dec: "when i buy an nft does it show tx history what it was and the details").
    /// Shown only when every check holds; otherwise the row stays a plain "Sent". Display only; never touches balances.
    static func purchase(for row: [String: Any], owner: String) async -> HistoryInsight? {
        guard buyCandidate(row), AddressValidator.valid(owner), let id = row["txid"] as? String,
              let received = UInt64(row["address_received_micronoid"] as? String ?? ""),
              let spent = UInt64(row["address_spent_micronoid"] as? String ?? ""), spent > received else { return nil }
        if let known = found[id] { return known }
        if let last = checked[id], Date().timeIntervalSince(last) < 600 { return nil }
        checked[id] = Date()
        guard let body = await ExplorerClient.shared.transactionBody(id), let tx = body["tx"] as? [String: Any],
              let height = (tx["height"] as? NSNumber)?.uint64Value,
              let inputs = body["inputs"] as? [[String: Any]], let outputs = body["outputs"] as? [[String: Any]],
              let sale = (body["nftSale"] as? [String: Any]) ?? (row["explorer_nft_sale"] as? [String: Any]),
              let seller = sale["seller"] as? String, AddressValidator.valid(seller), seller != owner,
              let root = (sale["listingRoot"] as? String)?.lowercased(), hex64(root),
              let collection = (sale["collectionId"] as? String)?.lowercased(), hex64(collection),
              let meta = (sale["metadataHash"] as? String)?.lowercased(), hex64(meta) else { return nil }
        let serial = (sale["serial"] as? String) ?? (sale["serial"] as? NSNumber)?.stringValue ?? ""
        let askText = (sale["askMicro"] as? String) ?? (sale["askMicro"] as? NSNumber)?.stringValue ?? ""
        guard UInt64(serial) != nil, let ask = UInt64(askText) else { return nil }
        // The NFT came here: a 0 NOID asset output owned by this wallet.
        guard outputs.contains(where: { $0["owner"] as? String == owner && ($0["amountMicro"] as? NSNumber)?.uint64Value == 0 }) else { return nil }
        // The listing's own output is one of this transaction's inputs, and older than it.
        let slots = Set(inputs.compactMap { ($0["slot"] as? NSNumber)?.uint64Value })
        let places = await ExplorerClient.shared.outputPlaces(root)
        guard places.contains(where: { slots.contains($0.slot) && $0.height < height }) else { return nil }
        let total = spent - received
        let fee = (tx["feeMicro"] as? NSNumber)?.uint64Value ?? (total > ask ? total - ask : 0)
        let memo = NFTListingMemo(root: root, seller: seller, collection: collection, serial: serial, ask: askText, metadata: meta)
        let result = HistoryInsight.nftBought(ask: ask, fee: fee, total: total, art: memo, seller: seller)
        found[id] = result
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

/// Build 117: the bought NFT's own art, with a small "bought" mark.
struct BoughtNFTIcon: View {
    let art: NFTListingMemo
    var size: CGFloat = 32
    @EnvironmentObject private var wallet: WalletState
    @AppStorage("externalMedia") private var artwork = true
    var body: some View {
        AssetRowIcon(item: art.item, size: size, enabled: artwork && !wallet.locked, allowNetwork: !wallet.offlineMode)
            .overlay(alignment: .bottomTrailing) {
                Image(systemName: "bag.fill").font(.system(size: max(8, size * 0.22), weight: .bold)).foregroundStyle(Theme.background)
                    .padding(3).background(Circle().fill(Theme.mint)).offset(x: 4, y: 4)
            }
    }
}

struct HistoryInsightTitle {
    @MainActor static func title(_ insight: HistoryInsight, collectionName: (String) -> String) -> String {
        switch insight {
        case .nftSold(_, let art?, _): return L10n.f("Sold %@", collectionName(art.collection) + " #" + art.serial)
        case .nftSold: return L10n.t("NFT sold")
        case .tokenBuy: return L10n.t("Bought tokens")
        case .nftBought(_, _, _, let art, _):
            let collection = collectionName(art.collection)
            return (collection.isEmpty || (collection.hasPrefix("Collection ") && collection.hasSuffix("…"))) ? L10n.t("NFT bought") : L10n.f("Bought %@", collection + " #" + art.serial)
        }
    }
    static func amount(_ insight: HistoryInsight) -> (text: String, incoming: Bool)? {
        switch insight {
        case .nftSold(let price, _, let net): return Amounts.format(String(net ?? price)).map { ("+" + $0 + " NOID", true) }
        case .tokenBuy(let paid, let fee, _): return Amounts.format(String(paid + fee)).map { ("−" + $0 + " NOID", false) }
        case .nftBought(_, _, let total, _, _): return Amounts.format(String(total)).map { ("−" + $0 + " NOID", false) }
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
            case .nftSold(let price, let art, let net):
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
                    if let net { LabeledContent("Change to your balance", value: "+" + noid(net)) }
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
            case .nftBought(let ask, let fee, let total, let art, let seller):
                HStack(spacing: 12) {
                    AssetRowIcon(item: art.item, size: 72, enabled: artwork && !wallet.locked, allowNetwork: !wallet.offlineMode)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("You bought").font(Theme.caption2).foregroundStyle(Theme.secondary)
                        Text(name(art.collection) + " #" + art.serial).font(Theme.headline).lineLimit(2).minimumScaleFactor(0.7)
                        Text(L10n.f("for %@", noid(ask))).font(Theme.subheadline.weight(.semibold)).foregroundStyle(Theme.mint)
                    }
                    Spacer(minLength: 0)
                }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.mint.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                VStack(spacing: 6) {
                    LabeledContent("Price paid", value: noid(ask))
                    LabeledContent("Network fee", value: noid(fee))
                    Divider()
                    LabeledContent("Total from your balance", value: noid(total)).fontWeight(.semibold)
                    LabeledContent("NFT", value: "#" + art.serial + " · " + name(art.collection))
                    LabeledContent("NFT went to", value: L10n.t("This wallet"))
                }.font(Theme.caption).padding(10).background(Theme.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                CounterpartyBadge(prefix: "Bought from ", address: seller)
            }
        }
    }
}

// MARK: - Build 115: "Your NFT sold" alerts

extension HistoryInsights {
    static let notifiedKey = "nft.saleNotified.v1"
    /// After a history refresh: an alert for each new NFT sale. The first run only remembers what is already there,
    /// so old sales never alert. Rows older than three days never alert.
    static func notifyNewSales(rows: [[String: Any]], owner: String) async {
        let candidates = rows.filter(candidate)
        var seen = Set(UserDefaults.standard.stringArray(forKey: notifiedKey) ?? [])
        let first = UserDefaults.standard.object(forKey: notifiedKey) == nil
        let cutoff = Date().addingTimeInterval(-3 * 86_400).timeIntervalSince1970
        var changed = first
        for row in candidates {
            guard let id = row["txid"] as? String, !seen.contains(id) else { continue }
            if first { seen.insert(id); continue }
            if let stamp = (row["timestamp"] as? NSNumber)?.doubleValue, stamp < cutoff { seen.insert(id); changed = true; continue }
            guard let insight = await insight(for: row, owner: owner) else { continue }
            seen.insert(id); changed = true
            if case .nftSold(let price, let art, let net) = insight {
                WalletActivityNotifications.nftSold(txid: id, item: art.map { "#" + $0.serial }, micronoid: net ?? price)
            }
        }
        if changed { UserDefaults.standard.set(Array(seen.suffix(2_000)), forKey: notifiedKey) }
    }
}

// MARK: - Build 115: Explain (owner, 17 Dec): one plain sentence for what a transaction did

enum HistoryExplain {
    private static func noid(_ v: UInt64?) -> String? { v.flatMap { Amounts.format(String($0)) }.map { $0 + " NOID" } }
    private static func micro(_ row: [String: Any], _ key: String) -> UInt64? {
        (row[key] as? String).flatMap { UInt64($0) } ?? (row[key] as? NSNumber)?.uint64Value
    }
    /// One sentence, from what this phone knows about the row. Nil when it can't say anything certain.
    @MainActor static func sentence(_ row: [String: Any], insight: HistoryInsight?) -> String? {
        if let insight {
            switch insight {
            case .tokenBuy(let paid, let fee, let change):
                return L10n.f("You paid %@ to the market for tokens and a %@ network fee. The other %@ came straight back as change.",
                              noid(paid) ?? "", noid(fee) ?? "", noid(change) ?? "")
            case .nftBought(let ask, let fee, _, let art, _):
                return L10n.f("You bought %@ from a listing for %@ plus a %@ network fee. The NFT is now in your wallet and the seller was paid.",
                              "NFT #" + art.serial, noid(ask) ?? "", noid(fee) ?? "")
            case .nftSold(let price, let art, let net):
                let what = art.map { "#" + $0.serial } ?? L10n.t("an NFT you listed")
                return L10n.f("A buyer bought %@. The NFT went to them and %@ arrived in your wallet.", what, noid(net ?? price) ?? "")
            }
        }
        if row["coinbase"] as? Bool == true { return L10n.t("A mining reward paid to this wallet.") }
        if let id = row["txid"] as? String, StakingRewards.isReward(id) { return L10n.t("A staking reward from the O1 Network Fund.") }
        switch row["local_kind"] as? String {
        case "Stake":
            if let units = row["stake_units"] as? String, let shown = Amounts.format(units), let unlock = row["stake_unlock"] as? String {
                let asset = (row["stake_asset"] as? String) ?? (row["asset_id"] as? String)
                return L10n.f("You locked %@ until block %@. They stay in your wallet.", shown + " " + (TokenNames.name(asset) ?? L10n.t("tokens")), unlock)
            }
            return L10n.t("You locked tokens in your own wallet until their unlock block.")
        case "Swap": return L10n.t("A token swap this wallet approved. The amounts in the card are what this phone verified.")
        case "NFT sent": return L10n.t("You sent an NFT. Only the network fee left in NOID.")
        case "Token sent": return L10n.t("You sent tokens. Only the network fee left in NOID.")
        default: break
        }
        if CombineCoinsIcon.isCombine(row) { return L10n.t("You combined your coins into one. Only the network fee left the wallet.") }
        let received = micro(row, "address_received_micronoid") ?? 0, spent = micro(row, "address_spent_micronoid") ?? 0
        if received > spent, let amount = noid(received - spent) {
            return L10n.f("%@ arrived in this wallet.", amount)
        }
        if spent > received {
            if let parts = HistoryRows.sendParts(row), let amount = noid(parts.amount), let fee = noid(parts.fee) {
                return L10n.f("You sent %@ and paid a %@ network fee.", amount, fee)
            }
            if let amount = noid(spent - received) { return L10n.f("%@ left this wallet, including the network fee.", amount) }
        }
        return nil
    }
}

/// Build 115: paste any transaction id and read what it did, from our node's index. Display only.
struct TransactionExplainView: View {
    let txid: String
    @State private var lines: [String] = []
    @State private var failed = false
    private static func short(_ a: String) -> String { a.count > 16 ? String(a.prefix(9)) + "…" + String(a.suffix(6)) : a }
    private static func noid(_ v: UInt64) -> String { (Amounts.format(String(v)) ?? "0") + " NOID" }
    @MainActor static func explain(_ body: [String: Any]) -> [String]? {
        guard let tx = body["tx"] as? [String: Any], let inputs = body["inputs"] as? [[String: Any]],
              let outputs = body["outputs"] as? [[String: Any]] else { return nil }
        func amount(_ x: [String: Any]) -> UInt64 { (x["amountMicro"] as? NSNumber)?.uint64Value ?? 0 }
        let fee = (tx["feeMicro"] as? NSNumber)?.uint64Value ?? 0
        let from = tx["inputOwner"] as? String ?? ""
        let height = (tx["height"] as? NSNumber)?.uint64Value ?? 0
        var out: [String] = []
        let assets = outputs.filter { amount($0) == 0 }
        if tx["coinbase"] as? Bool == true {
            out.append(L10n.t("A mining reward: new NOID created by a block."))
        } else if from == HistoryInsights.marketOwner {
            out.append(L10n.t("A token trade with the market."))
        } else if !assets.isEmpty && inputs.contains(where: { amount($0) == HistoryInsights.listingDeposit }) {
            out.append(L10n.t("An NFT bought from a listing: the seller was paid and the NFT went to the buyer."))
        } else if !assets.isEmpty {
            out.append(L10n.t("A transaction that moved tokens or NFTs, with NOID for the fee."))
        } else {
            out.append(L10n.t("A NOID payment."))
        }
        if AddressValidator.valid(from), from != HistoryInsights.marketOwner { out.append(L10n.f("Paid by %@", short(from))) }
        for o in outputs.prefix(6) {
            guard let owner = o["owner"] as? String else { continue }
            let a = amount(o)
            if a == 0 { out.append(L10n.f("Tokens or an NFT went to a new owner record (%@)", short(owner))) }
            else if AddressValidator.valid(owner) { out.append(L10n.f("%@ to %@", noid(a), short(owner))) }
        }
        if outputs.count > 6 { out.append(L10n.f("and %@ more outputs", String(outputs.count - 6))) }
        out.append(L10n.f("Network fee: %@", noid(fee)))
        if height > 0 { out.append(L10n.f("In block %@", height.formatted())) }
        return out
    }
    var body: some View {
        Form {
            Section {
                if lines.isEmpty && !failed { ProgressView("Reading the transaction…") }
                if failed { Text("This transaction couldn't be read from the explorer right now.").foregroundStyle(Theme.secondary) }
                ForEach(Array(lines.enumerated()), id: \.offset) { i, line in
                    Text(line).font(i == 0 ? Theme.headline : Theme.body)
                }
            } header: { Text("What this transaction did") } footer: {
                Text("Read from the explorer's copy of the block. To check a payment yourself, verify its receipt on this phone.")
            }
            Section { Text(txid).font(.caption2.monospaced()).textSelection(.enabled); TransactionExplorerLink(transactionID: txid) }
        }
        .navigationTitle("Explain")
        .task {
            guard let body = await ExplorerClient.shared.transactionBody(txid), let result = Self.explain(body) else { failed = true; return }
            lines = result
        }
    }
}

