import SwiftUI

/// Build 152: the Explorer tab is an explorer page: the network now, the latest blocks and transactions, a search, and
/// one tap to the full Parano1d World explorer. Everything here is public chain data and the same for everyone; the
/// requests carry nothing about this wallet. Display only: balances and sending never use it. Off in Parano1d mode.
struct ExplorerBlock: Identifiable, Hashable, Sendable {
    let height: UInt64, hash: String, time: Date, miner: String, transactions: Int, rewardMicro: UInt64, feesMicro: UInt64, confirmations: UInt64
    var id: String { hash }
}
struct ExplorerTransaction: Identifiable, Hashable, Sendable {
    let id: String, height: UInt64, mining: Bool, contract: Bool, sender: String, amountMicro: UInt64, feeMicro: UInt64, confirmations: UInt64
}
struct ExplorerNetwork: Hashable, Sendable {
    let height: UInt64, hashRate: Double, blockSeconds: Double, dayTransactions: UInt64, circulatingMicro: UInt64, rewardMicro: UInt64
}

/// Reading the explorer's answers. Every value is checked; a row that doesn't make sense is left out, never guessed.
enum ExplorerPageData {
    static func number(_ value: Any?) -> UInt64? {
        if let text = value as? String { return UInt64(text) }
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue >= 0, n.doubleValue < 9.0e15 else { return nil }
        return n.uint64Value
    }
    static func isID(_ text: String) -> Bool { text.count == 64 && text.allSatisfy(\.isHexDigit) }
    static func block(_ raw: [String: Any]) -> ExplorerBlock? {
        guard let height = number(raw["height"]), let hash = raw["hash"] as? String, isID(hash),
              let seconds = number(raw["timestamp"]), seconds > 1_500_000_000, seconds < 10_000_000_000 else { return nil }
        let miner = raw["miner"] as? String ?? ""
        return ExplorerBlock(height: height, hash: hash, time: Date(timeIntervalSince1970: TimeInterval(seconds)), miner: AddressValidator.valid(miner) ? miner : "",
                             transactions: Int(min(number(raw["txCount"]) ?? 0, 1_000_000)), rewardMicro: number(raw["rewardMicro"]) ?? 0,
                             feesMicro: number(raw["feesMicro"]) ?? 0, confirmations: number(raw["confirmations"]) ?? 0)
    }
    static func transaction(_ raw: [String: Any]) -> ExplorerTransaction? {
        guard let id = raw["txid"] as? String, isID(id), let height = number(raw["height"]) else { return nil }
        let sender = raw["inputOwner"] as? String ?? ""
        return ExplorerTransaction(id: id, height: height, mining: raw["coinbase"] as? Bool == true, contract: raw["contract"] is String || raw["contract"] is [String: Any],
                                   sender: AddressValidator.valid(sender) ? sender : "", amountMicro: number(raw["outputSumMicro"]) ?? 0,
                                   feeMicro: number(raw["feeMicro"]) ?? 0, confirmations: number(raw["confirmations"]) ?? 0)
    }
    static func network(_ raw: [String: Any]) -> ExplorerNetwork? {
        guard let height = number(raw["tip"]), height > 0 else { return nil }
        let rate = ((raw["hashrate"] as? [String: Any])?["estimateHs"] as? NSNumber)?.doubleValue ?? 0
        let seconds = (raw["avgBlockSeconds"] as? NSNumber)?.doubleValue ?? 0
        return ExplorerNetwork(height: height, hashRate: rate.isFinite && rate > 0 ? rate : 0, blockSeconds: seconds.isFinite && seconds > 0 ? seconds : 0,
                               dayTransactions: number((raw["last24h"] as? [String: Any])?["transactions"]) ?? 0,
                               circulatingMicro: number(raw["circulatingMicro"]) ?? 0, rewardMicro: number(raw["rewardMicro"]) ?? 0)
    }
    /// 1172113589481 → "1.17 TH/s".
    static func hashRate(_ value: Double) -> String {
        guard value.isFinite, value > 0 else { return "—" }
        var v = value, unit = 0
        let units = ["H/s", "kH/s", "MH/s", "GH/s", "TH/s", "PH/s", "EH/s"]
        while v >= 1000, unit < units.count - 1 { v /= 1000; unit += 1 }
        return v.formatted(.number.precision(.fractionLength(unit == 0 ? 0 : 2))) + " " + units[unit]
    }
    static func noid(_ micro: UInt64) -> String { (Amounts.format(String(micro)) ?? "0") + " NOID" }
    static func whole(_ micro: UInt64) -> String { (micro / 1_000_000).formatted() + " NOID" }
    static func short(_ text: String) -> String { text.count > 18 ? String(text.prefix(8)) + "…" + String(text.suffix(6)) : text }

    enum Search: Equatable { case block(UInt64), transaction(String), address(String), none }
    static func search(_ text: String) -> Search {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if isID(t) { return .transaction(t.lowercased()) }
        if AddressValidator.valid(t) { return .address(t) }
        let digits = t.replacingOccurrences(of: ",", with: "")
        if (1...9).contains(digits.count), digits.allSatisfy({ $0.isASCII && $0.isNumber }), let height = UInt64(digits) { return .block(height) }
        return .none
    }

    private static let session = URLSession(configuration: .ephemeral, delegate: RejectRedirects(), delegateQueue: nil)
    /// One public answer. `name` is one of the four pages below, so no address or asset can ever be sent from here.
    static func fetch(_ name: String, height: UInt64? = nil) async throws -> [String: Any] {
        guard !NodeEndpoints.paranoid, ["network", "blocks", "txs", "block"].contains(name) else { throw AppFailure(ParanoidNetwork.message) }
        var parts = URLComponents(url: ExplorerPages.primary.appendingPathComponent("api/explorer/" + name), resolvingAgainstBaseURL: false)!
        if let height { parts.queryItems = [URLQueryItem(name: "id", value: String(height))] }
        guard let url = parts.url, !ParanoidNetwork.blocked(url) else { throw AppFailure(ParanoidNetwork.message) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpShouldHandleCookies = false
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count < 2 * 1024 * 1024,
              let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any], body["ok"] as? Bool == true else {
            throw AppFailure("Explorer unavailable. Please try again later.")
        }
        return body
    }
}

@MainActor final class ExplorerFeed: ObservableObject {
    @Published private(set) var network: ExplorerNetwork?
    @Published private(set) var blocks: [ExplorerBlock] = []
    @Published private(set) var transactions: [ExplorerTransaction] = []
    @Published private(set) var loading = false
    @Published private(set) var error = ""
    func load() async {
        guard !NodeEndpoints.paranoid else {
            network = nil; blocks = []; transactions = []
            error = L10n.t("Live explorer data is off in Parano1d mode: it would contact a server."); return
        }
        guard !loading else { return }
        loading = true; defer { loading = false }
        // Each part stands alone: one slow answer never hides the others.
        var answered = 0
        if let body = try? await ExplorerPageData.fetch("network"), let now = ExplorerPageData.network(body) { network = now; answered += 1 }
        if let body = try? await ExplorerPageData.fetch("blocks"), let rows = body["blocks"] as? [[String: Any]] {
            let read = rows.prefix(40).compactMap(ExplorerPageData.block); if !read.isEmpty { blocks = read; answered += 1 }
        }
        if let body = try? await ExplorerPageData.fetch("txs"), let rows = body["txs"] as? [[String: Any]] {
            let read = rows.prefix(40).compactMap(ExplorerPageData.transaction); if !read.isEmpty { transactions = read; answered += 1 }
        }
        if Task.isCancelled { return }
        if answered == 3 { error = "" }
        else { error = blocks.isEmpty && network == nil ? L10n.t("Explorer unavailable. Please try again later.") : L10n.t("Couldn't refresh. Showing the last update.") }
    }
    func keepFresh() async {
        while !Task.isCancelled {
            // A load from the visit just left may still be winding down: wait for it instead of skipping this one.
            while loading, !Task.isCancelled { try? await Task.sleep(nanoseconds: 200_000_000) }
            await load()
            try? await Task.sleep(nanoseconds: 30_000_000_000)
        }
    }
}

struct ExplorerLookupView: View {
    private struct Height: Identifiable, Hashable { let id: UInt64 }
    @AppStorage(DisplayStyle.storageKey) private var appDisplayStyle = "system"
    @AppStorage(NodeEndpoints.paranoidKey) private var paranoid = false
    @StateObject private var feed = ExplorerFeed()
    @State private var text = ""
    @State private var opened: Height?
    @State private var allBlocks = false
    @State private var allTransactions = false
    @Environment(\.openURL) private var openURL
    @Environment(\.walletTabActive) private var tabActive
    @Environment(\.scenePhase) private var scenePhase
    private var search: ExplorerPageData.Search { ExplorerPageData.search(text) }
    private func go() {
        ForegroundScene.closeKeyboard()
        switch search {
        case .block(let height): if paranoid { openURL(ExplorerPages.block(height)) } else { opened = Height(id: height) }
        case .transaction(let id): Task { openURL(await ExplorerPages.transaction(id)) }
        case .address(let address): openURL(ExplorerPages.address(address))
        case .none: break
        }
    }
    var body: some View {
        Form {
            Section {
                Button { openURL(ExplorerPages.home) } label: {
                    HStack { Label("Open the full explorer", systemImage: "globe"); Spacer(); Image(systemName: "arrow.up.right").foregroundStyle(Theme.secondary).accessibilityHidden(true) }
                }
            } footer: { Text("Opens parano1dworld.com in your browser.") }.themedRow()
            Section {
                HStack(spacing: 10) {
                    TextField("Block, transaction ID or address", text: $text).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .font(.system(.body, design: .monospaced)).submitLabel(.search).onSubmit(go)
                    Button(action: go) { Image(systemName: "magnifyingglass").frame(width: 44, height: 32) }
                        .buttonStyle(.borderless).disabled(search == .none).accessibilityLabel(Text("Look up"))
                }
                // Build 115: what a transaction did, in plain words.
                if case .transaction(let id) = search {
                    NavigationLink { TransactionExplainView(txid: id) } label: { Label("Explain this transaction", systemImage: "lightbulb") }
                }
            } footer: { Text("Transactions and addresses open in your browser. Looking up an address tells that website which address you looked at.") }.themedRow()
            if let now = feed.network { networkSection(now) }
            if !feed.blocks.isEmpty { blocksSection }
            if !feed.transactions.isEmpty { transactionsSection }
            if !feed.error.isEmpty {
                Section { Text(feed.error).font(Theme.footnote).foregroundStyle(Theme.secondary) }.themedRow()
            } else if feed.network == nil && feed.blocks.isEmpty {
                Section { HStack { ProgressView(); Text("Loading…").foregroundStyle(Theme.secondary) } }.themedRow()
            }
            Section { NavigationLink { ReceiptLookupView(scope: .all) } label: { Label("Verify a receipt on this phone", systemImage: "checkmark.seal") } }.themedRow()
        }
        .refreshable { await feed.load() }
        .scrollDismissesKeyboard(.interactively)
        // The main tabs stay alive, so this restarts on coming back to the tab or the app, and stops when either is left.
        .task(id: "\(tabActive)-\(scenePhase == .active)-\(paranoid)") {
            guard tabActive, scenePhase == .active else { return }
            await feed.keepFresh()
        }
        .navigationDestination(item: $opened) { ExplorerBlockView(height: $0.id) }
        .navigationTitle("Explorer").navigationBarTitleDisplayMode(.inline)
    }
    private func networkSection(_ now: ExplorerNetwork) -> some View {
        Section("Network") {
            LabeledContent("Block height", value: now.height.formatted())
            LabeledContent("Average block time", value: now.blockSeconds > 0 ? L10n.f("%@ seconds", String(Int(now.blockSeconds.rounded()))) : "—")
            LabeledContent("Hash rate", value: ExplorerPageData.hashRate(now.hashRate))
            LabeledContent("Transactions in 24 hours", value: now.dayTransactions.formatted())
            LabeledContent("Circulating supply", value: now.circulatingMicro > 0 ? ExplorerPageData.whole(now.circulatingMicro) : "—")
        }.themedRow()
    }
    private var blocksSection: some View {
        Section("Latest blocks") {
            ForEach(feed.blocks.prefix(allBlocks ? 20 : 5)) { block in
                NavigationLink { ExplorerBlockView(height: block.height) } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: block.height.formatted()).font(Theme.headline).monospacedDigit()
                            Text(block.time, style: .relative).font(Theme.caption).foregroundStyle(Theme.secondary)
                        }
                        Spacer()
                        Text(block.transactions == 1 ? L10n.t("1 transaction") : L10n.f("%@ transactions", block.transactions.formatted())).font(Theme.subheadline).foregroundStyle(Theme.secondary)
                    }
                }
            }
            if feed.blocks.count > 5 { Button(allBlocks ? "Show less" : "Show more") { allBlocks.toggle() } }
        }.themedRow()
    }
    private var transactionsSection: some View {
        Section("Latest transactions") {
            ForEach(feed.transactions.prefix(allTransactions ? 20 : 5)) { ExplorerTransactionRow(transaction: $0) }
            if feed.transactions.count > 5 { Button(allTransactions ? "Show less" : "Show more") { allTransactions.toggle() } }
        }.themedRow()
    }
}

struct ExplorerTransactionRow: View {
    let transaction: ExplorerTransaction
    var body: some View {
        NavigationLink { ExplorerTransactionView(transaction: transaction) } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(transaction.title).font(Theme.headline)
                    Text(verbatim: ExplorerPageData.short(transaction.id)).font(.system(.caption, design: .monospaced)).foregroundStyle(Theme.secondary)
                }
                Spacer()
                Text(verbatim: ExplorerPageData.noid(transaction.amountMicro)).font(Theme.subheadline).monospacedDigit()
            }
        }
    }
}
extension ExplorerTransaction {
    var title: String { L10n.t(mining ? "Mining reward" : contract ? "Contract transaction" : "Transaction") }
}

/// A transaction from the public list. Shows what the list already said, so opening it asks no server anything.
struct ExplorerTransactionView: View {
    let transaction: ExplorerTransaction
    var body: some View {
        Form {
            Section {
                // The sum of every output, so it can include change that went back to the sender.
                LabeledContent("Total outputs", value: ExplorerPageData.noid(transaction.amountMicro))
                LabeledContent("Network fee", value: ExplorerPageData.noid(transaction.feeMicro))
                LabeledContent("Block", value: transaction.height.formatted())
                LabeledContent("Confirmations", value: transaction.confirmations.formatted())
            } footer: { if !transaction.mining { Text("Outputs can include change that went back to the sender.") } }.themedRow()
            if !transaction.sender.isEmpty { Section("From") { Text(verbatim: transaction.sender).font(.system(.footnote, design: .monospaced)).textSelection(.enabled) }.themedRow() }
            Section("Transaction ID") { Text(verbatim: transaction.id).font(.system(.footnote, design: .monospaced)).textSelection(.enabled) }.themedRow()
            Section {
                NavigationLink { TransactionExplainView(txid: transaction.id) } label: { Label("Explain this transaction", systemImage: "lightbulb") }
                TransactionExplorerLink(transactionID: transaction.id)
            }.themedRow()
        }.navigationTitle(transaction.title).navigationBarTitleDisplayMode(.inline)
    }
}

struct ExplorerBlockView: View {
    let height: UInt64
    @State private var block: ExplorerBlock?
    @State private var transactions: [ExplorerTransaction] = []
    @State private var error = ""
    @Environment(\.openURL) private var openURL
    var body: some View {
        Form {
            if let block {
                Section {
                    LabeledContent("Time", value: block.time.formatted(date: .abbreviated, time: .standard))
                    LabeledContent("Transactions", value: block.transactions.formatted())
                    LabeledContent("Block reward", value: ExplorerPageData.noid(block.rewardMicro))
                    LabeledContent("Fees", value: ExplorerPageData.noid(block.feesMicro))
                    LabeledContent("Confirmations", value: block.confirmations.formatted())
                }.themedRow()
                if !block.miner.isEmpty { Section("Mined by") { Text(verbatim: block.miner).font(.system(.footnote, design: .monospaced)).textSelection(.enabled) }.themedRow() }
                Section("Block hash") { Text(verbatim: block.hash).font(.system(.footnote, design: .monospaced)).textSelection(.enabled) }.themedRow()
                if !transactions.isEmpty { Section("Transactions") { ForEach(transactions) { ExplorerTransactionRow(transaction: $0) } }.themedRow() }
            } else if error.isEmpty {
                Section { HStack { ProgressView(); Text("Loading…").foregroundStyle(Theme.secondary) } }.themedRow()
            } else {
                Section { Text(error).foregroundStyle(Theme.secondary); Button("Try again") { Task { await load() } } }.themedRow()
            }
            Section {
                Button { openURL(ExplorerPages.block(height)) } label: { Label("Open in the full explorer", systemImage: "arrow.up.right.square") }
            }.themedRow()
        }
        .navigationTitle(Text(verbatim: L10n.f("Block %@", height.formatted()))).navigationBarTitleDisplayMode(.inline)
        .task { if block == nil { await load() } }
    }
    private func load() async {
        error = ""
        do {
            let body = try await ExplorerPageData.fetch("block", height: height)
            guard let raw = body["block"] as? [String: Any], let read = ExplorerPageData.block(raw), read.height == height else { throw AppFailure("This block wasn't found.") }
            transactions = ((body["transactions"] as? [[String: Any]]) ?? []).prefix(200).compactMap(ExplorerPageData.transaction)
            block = read
        } catch { if !Task.isCancelled { self.error = L10n.t(error.localizedDescription) } }
    }
}
