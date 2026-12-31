import SwiftUI

actor ExplorerClient {
    static let shared = ExplorerClient()
    static let website = URL(string: "https://parano1d-scan.com")!
    private let session = URLSession(configuration: .ephemeral, delegate: RejectRedirects(), delegateQueue: nil)
    func query(_ path: String) async throws -> [String: Any] {
        let url = Self.website.appendingPathComponent("api").appendingPathComponent(path)
        guard !ParanoidNetwork.blocked(url) else { throw AppFailure(ParanoidNetwork.message) }
        var request = URLRequest(url: url); request.timeoutInterval = 20
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (stream, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { throw AppFailure("Explorer unavailable. Please try again later.") }
        var bytes = Data()
        for try await byte in stream {
            try Task.checkCancellation()
            guard bytes.count < 2 * 1024 * 1024 else { throw AppFailure("Explorer response exceeded the limit.") }
            bytes.append(byte)
        }
        guard let result = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { throw AppFailure("Invalid explorer response.") }
        return result
    }
    /// Address activity, from the Parano1d World node's own index first (rig, or the Mac mini when the rig is down),
    /// then NOID Scan. In Parano1d mode only our own nodes are asked. The answer always has NOID Scan's shape:
    /// address, balance_micronoid, activity.total and activity.transactions.
    /// Address activity, shared by every screen (speed pass): an answer from the last `maxAge` seconds is reused and
    /// a lookup already running is joined, so opening Home, Activity or Gift cards doesn't ask the network again.
    /// Display only: balances and sending always come from this phone's own node.
    private var recent: [String: (at: Date, value: [String: Any])] = [:]
    /// JSON answers cross tasks only inside this box; they are read-only once made.
    struct Answer: @unchecked Sendable { let value: [String: Any] }
    private var running: [String: Task<Answer, Error>] = [:]
    func address(_ address: String, maxAge: TimeInterval = 30) async throws -> [String: Any] {
        if maxAge > 0, let hit = recent[address], Date().timeIntervalSince(hit.at) < maxAge { return hit.value }
        if let task = running[address] { return try await task.value.value }
        let task = Task { () throws -> Answer in
            // One quick retry: the sources answer again within seconds after a short hiccup.
            do { return Answer(value: try await self.addressOnce(address)) }
            catch {
                try await Task.sleep(nanoseconds: 1_500_000_000)
                return Answer(value: try await self.addressOnce(address))
            }
        }
        running[address] = task
        defer { running[address] = nil }
        let value = try await task.value.value
        recent[address] = (Date(), value)
        if recent.count > 64 { recent = recent.filter { Date().timeIntervalSince($0.value.at) < maxAge } }
        return value
    }
    /// A transaction's inputs and outputs from our node's index, for reading what a history row really was
    /// (an NFT sale, or the change from your own token buy). Display only; never used for balances or sending.
    private var bodies: [String: Answer] = [:]
    func transactionBody(_ id: String) async -> [String: Any]? {
        guard id.count == 64, id.allSatisfy(\.isHexDigit) else { return nil }
        if let known = bodies[id] { return known.value }
        guard PrivacyLevel.serverLookups, let lookup = URL(string: "https://parano1dworld.com/api/explorer/tx?id=" + id),
              !ParanoidNetwork.blocked(lookup) else { return nil }
        var request = URLRequest(url: lookup)
        request.timeoutInterval = 8; request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, response) = try? await session.data(for: request), (response as? HTTPURLResponse)?.statusCode == 200, data.count < 512 * 1024,
              let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let tx = body["tx"] as? [String: Any],
              tx["txid"] as? String == id, (tx["height"] as? NSNumber)?.uint64Value ?? 0 > 0 else { return nil }
        if bodies.count > 256 { bodies.removeAll() }
        bodies[id] = Answer(value: body)
        return body
    }
    /// Build 130: true only when our node's index answers that it has no such transaction (not when it can't be reached).
    func transactionMissing(_ id: String) async -> Bool {
        guard id.count == 64, id.allSatisfy(\.isHexDigit), PrivacyLevel.serverLookups,
              let lookup = URL(string: "https://parano1dworld.com/api/explorer/tx?id=" + id), !ParanoidNetwork.blocked(lookup) else { return false }
        var request = URLRequest(url: lookup)
        request.timeoutInterval = 8; request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, response) = try? await session.data(for: request), data.count < 64 * 1024,
              let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 404 && (body["error"] as? String ?? "").localizedCaseInsensitiveContains("not found")
    }
    /// Where an output with this opening root was created (slot and block), newest first. Display only.
    func outputPlaces(_ root: String) async -> [(slot: UInt64, height: UInt64)] {
        guard root.count == 64, root.allSatisfy(\.isHexDigit), PrivacyLevel.serverLookups,
              let lookup = URL(string: "https://parano1dworld.com/api/explorer/output/" + root.lowercased()), !ParanoidNetwork.blocked(lookup) else { return [] }
        var request = URLRequest(url: lookup)
        request.timeoutInterval = 8; request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, response) = try? await session.data(for: request), (response as? HTTPURLResponse)?.statusCode == 200, data.count < 64 * 1024,
              let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let matches = body["matches"] as? [[String: Any]] else { return [] }
        return matches.prefix(8).compactMap { m in
            guard let slot = (m["slot"] as? NSNumber)?.uint64Value, let height = (m["height"] as? NSNumber)?.uint64Value else { return nil }
            return (slot, height)
        }
    }
    /// The block a transaction is in, from our node's index (nil if not yet in a block or not answering).
    private var minedAt: [String: UInt64] = [:]
    func transactionHeight(_ id: String) async -> UInt64? {
        guard id.count == 64, id.allSatisfy(\.isHexDigit) else { return nil }
        if let h = minedAt[id] { return h }
        let lookup = URL(string: "https://parano1dworld.com/api/explorer/tx?id=" + id)!
        // Parano1d mode: the phone's own receipt check settles the payment instead.
        guard !ParanoidNetwork.blocked(lookup) else { return nil }
        var request = URLRequest(url: lookup)
        request.timeoutInterval = 5; request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, response) = try? await session.data(for: request), (response as? HTTPURLResponse)?.statusCode == 200, data.count < 512 * 1024,
              let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let tx = body["tx"] as? [String: Any],
              tx["txid"] as? String == id, let height = (tx["height"] as? NSNumber)?.uint64Value, height > 0 else { return nil }
        minedAt[id] = height
        return height
    }
    /// Our own node and NOID Scan are asked at the same time; the first good answer wins (our own node only, in
    /// Parano1d mode). Before, a slow own node meant waiting up to 12 s before NOID Scan was even asked.
    private func addressOnce(_ address: String) async throws -> [String: Any] {
        guard AddressValidator.valid(address) else { throw AppFailure("Invalid explorer address.") }
        if !PrivacyLevel.serverLookups {
            throw AppFailure(NodeEndpoints.paranoid ? "Explorer history is off in Parano1d mode. Saved history and payments from this phone are shown." : "Explorer history is off: it would show a server this address. Turn on Address and asset lookups in Privacy level. Saved history and payments from this phone are shown.")
        }
        let found: [String: Any]? = await withTaskGroup(of: Answer?.self) { group in
            group.addTask { (try? await self.ownAddress(address)).map(Answer.init(value:)) }
            group.addTask {
                guard let result = try? await self.query("address/" + address), result["address"] as? String == address else { return nil }
                return Answer(value: result)
            }
            for await answer in group { if let answer { group.cancelAll(); return answer.value } }
            return nil
        }
        guard let found else { throw AppFailure("History is unavailable right now. Showing saved history.") }
        return found
    }
    static let ownExplorer = URL(string: "https://parano1dworld.com/api/explorer/address")!
    private func ownAddress(_ address: String) async throws -> [String: Any] {
        var parts = URLComponents(url: Self.ownExplorer, resolvingAgainstBaseURL: false)!
        parts.queryItems = [URLQueryItem(name: "id", value: address), URLQueryItem(name: "page", value: "1")]
        guard !ParanoidNetwork.blocked(parts.url!) else { throw AppFailure(ParanoidNetwork.message) }
        var request = URLRequest(url: parts.url!); request.timeoutInterval = 12
        request.cachePolicy = .reloadIgnoringLocalCacheData; request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count < 2 * 1024 * 1024,
              let body = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw AppFailure("Parano1d World explorer unavailable.") }
        guard let mapped = Self.fromOwnExplorer(body, address: address) else { throw AppFailure("Invalid Parano1d World explorer response.") }
        return mapped
    }
    /// Turns the Parano1d World node's address answer into NOID Scan's shape. Rows with anything unexpected are dropped.
    static func fromOwnExplorer(_ body: [String: Any], address: String) -> [String: Any]? {
        guard body["ok"] as? Bool == true, body["address"] as? String == address, let history = body["history"] as? [Any] else { return nil }
        func digits(_ v: Any?) -> String? {
            if let s = v as? String, !s.isEmpty, s.count <= 20, s.allSatisfy({ $0.isASCII && $0.isNumber }) { return s }
            if let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.int64Value >= 0, Double(n.int64Value) == n.doubleValue { return String(n.int64Value) }
            return nil
        }
        var rows: [[String: Any]] = []
        for case let h as [String: Any] in history {
            guard let id = h["txid"] as? String, id.count == 64, Data(hex: id)?.count == 32,
                  let height = (h["height"] as? NSNumber)?.intValue, height >= 0,
                  let received = digits(h["receivedMicro"]), let spent = digits(h["spentMicro"]) else { continue }
            var row: [String: Any] = ["txid": id, "height": NSNumber(value: height), "address_received_micronoid": received,
                                      "address_spent_micronoid": spent, "coinbase": h["coinbase"] as? Bool == true]
            // Build 133: the node gateway sends the block time as `ts` (seen 23 Dec); rows without it had no date.
            if let t = ((h["timestamp"] as? NSNumber) ?? (h["ts"] as? NSNumber))?.doubleValue, t > 0, t < 4_102_444_800 { row["timestamp"] = NSNumber(value: t) }
            if let c = (h["confirmations"] as? NSNumber)?.intValue, c >= 0 { row["confirmations"] = NSNumber(value: c) }
            // Build 41 (owner: "separate amount sent plus add fee"): the node's index reports each transaction's fee.
            if let fee = digits(h["feeMicro"]), let value = UInt64(fee) { row["fee_micronoid"] = NSNumber(value: value) }
            // Build 115 (website kit 0108): the explorer's own row kind, the NFT sale it saw, and who the row was with.
            // Display only; the phone still checks a sale against the transaction before it shows one.
            if let kind = h["kind"] as? String, ["token_buy", "nft_sale", "nft_buy", "name_order", "name_refund", "name_fee", "name_received", "name_records"].contains(kind) { row["explorer_kind"] = kind }
            // Build 119 (website kit 0115): the Parano1d Names details for those kinds; anything malformed is dropped.
            if let tx = h["nameTx"] as? [String: Any], (h["kind"] as? String)?.hasPrefix("name_") == true {
                var clean: [String: Any] = [:]
                if let n = tx["name"] as? String, let name = NameRules.normalize(n) { clean["name"] = name }
                if let serial = digits(tx["serial"]) { clean["serial"] = serial }
                if let party = tx["party"] as? String, ["koajent", "team", "miners"].contains(party) { clean["party"] = party }
                if let changed = tx["changed"] as? [Any] { clean["changed"] = changed.compactMap { $0 as? String }.filter { $0.count <= 24 }.prefix(12).map { $0 } }
                if !clean.isEmpty { row["explorer_name_tx"] = clean }
            }
            if let paid = digits(h["paidMicro"]) { row["explorer_paid_micronoid"] = paid }
            if let sale = h["nftSale"] as? [String: Any], JSONSerialization.isValidJSONObject(sale) { row["explorer_nft_sale"] = sale }
            if let with = h["with"] as? String, AddressValidator.valid(with), with != address { row["explorer_with"] = with }
            rows.append(row)
        }
        var out: [String: Any] = ["address": address, "source": "Parano1d World node",
                                  "activity": ["total": (body["total"] as? NSNumber)?.intValue ?? rows.count, "transactions": rows]]
        if let balance = digits(body["balanceMicro"]) { out["balance_micronoid"] = balance }
        return out
    }
}
/// Explorer pages open in the Parano1d World explorer.
enum ExplorerPages {
    static let primary = URL(string: "https://parano1dworld.com")!
    static let home = URL(string: "https://parano1dworld.com/#Explorer")!
    static func block(_ height: UInt64) -> URL { URL(string: "https://parano1dworld.com/#Explorer/block/" + String(height))! }
    static func primaryTransaction(_ id: String) -> URL { URL(string: "https://parano1dworld.com/#Explorer/tx/" + id)! }
    static func backupTransaction(_ id: String) -> URL { ExplorerClient.website.appendingPathComponent("tx").appendingPathComponent(id) }
    private static let session = URLSession(configuration: .ephemeral, delegate: RejectRedirects(), delegateQueue: nil)
    /// True only when the explorer's own status endpoint answers 200 within a few seconds.
    static func primaryAvailable() async -> Bool {
        var request = URLRequest(url: primary.appendingPathComponent("api/explorer/status"))
        request.timeoutInterval = 4; request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (_, response) = try? await session.data(for: request), let http = response as? HTTPURLResponse else { return false }
        return http.statusCode == 200
    }
    /// Always the Parano1d World explorer. When our node is down, that page itself shows
    /// the data it can get from other explorers, so the link never needs to leave our site.
    static func transaction(_ id: String) async -> URL { primaryTransaction(id) }
    static func address(_ address: String) -> URL { URL(string: "https://parano1dworld.com/#Explorer/address/" + address)! }
}
struct TransactionExplorerLink: View {
    @AppStorage(DisplayStyle.storageKey) private var appDisplayStyle="system"
    @Environment(\.openURL) private var openURL
    @State private var opening = false
    let transactionID: String
    var body: some View {
        if transactionID.count == 64, Data(hex: transactionID)?.count == 32 {
            Button {
                guard !opening else { return }
                opening = true
                Task { let url = await ExplorerPages.transaction(transactionID); opening = false; openURL(url) }
            } label: {
                Label("Look up transaction in explorer", systemImage: "arrow.up.right.square")
            }.disabled(opening)
        }
    }
}
@MainActor final class PriceFeed: ObservableObject {
    @Published private(set) var price: Decimal?
    @Published private(set) var updated: Date?
    @Published private(set) var source = ""
    @Published private(set) var error: String?
    private var task: Task<Void, Never>?
    private var nextAttempt = Date.distantPast
    private var generation = UUID()
    init() {
        if let saved=UserDefaults.standard.dictionary(forKey:"public.noid.usdQuote"),
           let raw=saved["price"] as? String,let value=Decimal(string:raw),value>0,
           let date=saved["updated"] as? Date,date<=Date() {
            price=value;updated=date;source=saved["source"] as? String ?? "Saved quote"
        }
    }
    /// How old a USD quote may be and still be shown. NOID Scan updates its quote every several minutes,
    /// so a 5-minute limit left the price and USD values blank most of the time.
    nonisolated static let maxQuoteAge: TimeInterval = 1800
    /// The one price every screen uses (price chip, balance USD, sends, watch): nil once the quote is too old.
    var currentPrice: Decimal? {
        guard let updated, Date().timeIntervalSince(updated) <= Self.maxQuoteAge, updated.timeIntervalSinceNow <= 60 else { return nil }
        return price
    }
    func usd(_ amount: String?) -> String? {
        guard let amount, let value = Decimal(string: amount, locale: Locale(identifier: "en_US_POSIX")), value >= 0, let price = currentPrice else { return nil }
        return Self.currency(value * price)
    }
    nonisolated static func currency(_ amount: Decimal) -> String? {
        let formatter = NumberFormatter(); formatter.numberStyle = .currency; formatter.currencyCode = "USD"; formatter.maximumFractionDigits = 2
        return formatter.string(from: NSDecimalNumber(decimal: amount))
    }
    nonisolated static func quoteDate(_ text:String)->Date? {
        let fractional=ISO8601DateFormatter()
        fractional.formatOptions=[.withInternetDateTime,.withFractionalSeconds]
        return fractional.date(from:text) ?? ISO8601DateFormatter().date(from:text)
    }
    func stop() { generation = UUID(); task?.cancel(); task = nil; nextAttempt = .distantPast }
    func refresh() {
        guard task == nil, Date() >= nextAttempt else { return }
        nextAttempt = Date().addingTimeInterval(60); let token = generation
        task = Task {
            defer { if token == generation { task = nil } }
            if let quote = await PriceSources.best() {
                guard token == generation, !Task.isCancelled else { return }
                price = quote.usd; updated = quote.updated; source = quote.source; error = nil
                UserDefaults.standard.set(["price":NSDecimalNumber(decimal:quote.usd).stringValue,"updated":quote.updated,"source":quote.source],forKey:"public.noid.usdQuote")
            } else if token == generation {
                error = "A fresh USD quote is unavailable."; nextAttempt = Date().addingTimeInterval(10)
            }
        }
    }
}
/// NOID/USD sources, best first: SafeTrade's public NOID/USDT ticker (the main market), then the
/// Parano1d World price feed, then NOID Scan. Parano1d mode uses only the Parano1d World feed.
/// USDT is treated as $1. The source is kept internally (never shown) for diagnostics.
/// Each is tried in turn; a source that fails is skipped for five minutes so a down feed never slows the price.
actor PriceSources {
    struct Quote { let usd: Decimal; let updated: Date; let source: String }
    static let shared = PriceSources()
    static let primary = URL(string: "https://parano1dworld.com/api/explorer/price")!
    static let safetrade = URL(string: "https://safe.trade/api/v2/peatio/public/markets/noidusdt/tickers")!
    /// A SafeTrade price is used only when the market traded at least this much USDT in 24 hours.
    static let minimumVolumeUSDT: Decimal = 100
    private var skipUntil: [String: Date] = [:]
    private let session = URLSession(configuration: .ephemeral, delegate: RejectRedirects(), delegateQueue: nil)
    static func best() async -> Quote? { await shared.best() }
    private func best() async -> Quote? {
        let order = UserDefaults.standard.bool(forKey: "node.paranoidMode.v1") ? ["primary"] : ["safetrade", "primary", "scan"]
        for name in order {
            if let until = skipUntil[name], until > Date() { continue }
            if let quote = try? await fetch(name), Self.fresh(quote) { skipUntil[name] = nil; return quote }
            skipUntil[name] = Date().addingTimeInterval(300)
        }
        return nil
    }
    private static func fresh(_ quote: Quote) -> Bool {
        quote.usd > 0 && quote.updated.timeIntervalSinceNow <= 60 && Date().timeIntervalSince(quote.updated) <= PriceFeed.maxQuoteAge
    }
    private func json(_ url: URL, timeout: TimeInterval) async throws -> [String: Any] {
        var request = URLRequest(url: url); request.timeoutInterval = timeout; request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, data.count < 256 * 1024,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw AppFailure("Price source unavailable.") }
        return object
    }
    private static func decimal(_ value: Any?) -> Decimal? {
        if let number = value as? NSNumber, number.doubleValue.isFinite, number.doubleValue > 0 { return number.decimalValue }
        if let text = value as? String, let number = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")), number > 0 { return number }
        return nil
    }
    /// Reads SafeTrade's public ticker. Refuses a missing or zero price, thin markets and bad times.
    static func safetradeQuote(_ body: [String: Any]) throws -> Quote {
        guard let ticker = body["ticker"] as? [String: Any], let usd = decimal(ticker["last"]),
              let volume = decimal(ticker["volume"]) ?? decimal(ticker["vol"]), volume >= minimumVolumeUSDT,
              let at = decimal(body["at"]) ?? decimal(ticker["at"]) else { throw AppFailure("Invalid price.") }
        let seconds = NSDecimalNumber(decimal: at).doubleValue
        guard seconds.isFinite, seconds > 1_600_000_000 else { throw AppFailure("Invalid price.") }
        return Quote(usd: usd, updated: Date(timeIntervalSince1970: seconds), source: "SafeTrade")
    }
    static func isFresh(_ quote: Quote) -> Bool { fresh(quote) }
    private func fetch(_ name: String) async throws -> Quote {
        switch name {
        case "primary":
            let body = try await json(Self.primary, timeout: 5)
            guard let usd = Self.decimal(body["usd"]), let text = body["updated"] as? String, let date = PriceFeed.quoteDate(text) else { throw AppFailure("Invalid price.") }
            return Quote(usd: usd, updated: date, source: "Parano1d World")
        case "scan":
            let stats = try await ExplorerClient.shared.query("stats")
            guard let quote = stats["price"] as? [String: Any], let usd = Self.decimal(quote["usd"]),
                  let text = quote["updated"] as? String, let date = PriceFeed.quoteDate(text) else { throw AppFailure("Invalid price.") }
            return Quote(usd: usd, updated: date, source: "NOID Scan")
        case "safetrade":
            // Peatio public ticker (checked live 24 Nov): {"at": "<unix seconds>", "ticker": {"last",
            // "volume"/"vol" = 24h volume in USDT, "amount" = 24h volume in NOID, ...}}.
            return try Self.safetradeQuote(try await json(Self.safetrade, timeout: 5))
        default:
            throw AppFailure("Unknown price source.")
        }
    }
}
struct ActivityView: View {
    var embedded = false
    @Environment(\.scenePhase) private var phase
    @Environment(\.walletTabActive) private var tabActive
    @State private var localRows:[[String:Any]]=[]
    private let historyClock=Timer.publish(every:30,on:.main,in:.common).autoconnect()
    private var displayedRows:[[String:Any]] {HistoryRows.merge(transactions,localRows)}
    /// Build 99/296 (owner 14 Dec, approved mockup): filter chips and day groups.
    @State private var filter:HistoryFilter = .all
    private var filteredRows:[[String:Any]] {
        // Build 129 (owner, 22 Dec: "i want to see the staking rewards deposit and unlock info in tx history"): each
        // ended stake also gets its own "Unlocked" entry, placed at its unlock block.
        let rows=StakeUnlock.withUnlockEvents(displayedRows,tip:node.verifiedHeight ?? StakeUnlock.tip).filter {filter.matches($0)}
        // Build 129 (owner, 22 Dec: "not random useless info"): tiny deposits from unknown senders are hidden, not
        // pinned at the top. A quiet link at the end of the list shows them in place, with their date and sender.
        _ = payerTick
        let kept = showDust ? rows : rows.filter {!HistoryRows.isDust($0)}
        // Build 133 (owner, 23 Dec: mining rewards in history, clear like the others): a day's run of block rewards
        // reads as one entry with the total and the blocks inside it.
        return MiningRewards.grouped(kept)
    }
    private var dustCount:Int {displayedRows.filter {filter.matches($0) && HistoryRows.isDust($0)}.count}
    @State private var showDust=false
    @State private var payerTick=0
    @AppStorage(DisplayStyle.storageKey) private var appDisplayStyle="system"
    @EnvironmentObject private var wallet: WalletState
    @EnvironmentObject private var node: DeviceNode
    @State private var transactions: [[String: Any]] = []
    @State private var error: String?
    @State private var loaded = false
    @State private var loading = false
    @State private var lastExplorerAttempt = Date.distantPast
    @State private var snapshotOwner = ""
    @State private var snapshotDate: Date?
    @State private var expandedIDs:Set<String>=[]
    /// Only the most recent 5 show at first; "Show more" reveals the rest.
    @State private var visibleCount=5
    var body: some View {
        Group {
            if embedded {historyContent}
            else {ScrollView {historyContent.padding(24)}.background(AmbientBackground()).navigationTitle("Transaction history").navigationBarTitleDisplayMode(.inline)}
        }
        .task(id: "\(wallet.address)-\(wallet.offlineMode)-\(wallet.locked)") { visibleCount=5; await refresh(force:true) }
        .refreshable { await refresh(force:true) }
        .onReceive(historyClock) { _ in
            if tabActive,phase == .active,!wallet.locked,!loading {Task {await refresh()}}
        }
        .onChange(of:phase) {_,newPhase in
            if newPhase == .active,tabActive,!wallet.locked {Task {await refresh(force:true)}}
        }
        .onChange(of:node.verifiedHeight) {oldHeight,newHeight in
            if oldHeight != newHeight,tabActive,phase == .active,!wallet.locked {Task {await refresh()}}
        }
        .onReceive(NotificationCenter.default.publisher(for:LocalPaymentHistory.changed).receive(on:RunLoop.main)) { _ in
            if tabActive,phase == .active,!wallet.locked,!loading {Task {await refresh()}}
        }
        .onChange(of:node.running) {wasRunning,isRunning in
            if wasRunning && !isRunning && tabActive && phase == .active && !wallet.locked && !loading {
                Task {await refresh()}
            }
        }
    }
    private func showMoreLabel(_ remaining:Int)->some View {
        HStack(spacing:6) {
            Text("Show more").font(Theme.subheadline.weight(.semibold))
            Text("\(remaining) older").font(Theme.caption).foregroundStyle(Theme.secondary)
            Image(systemName:embedded ? "chevron.right" : "chevron.down").font(Theme.caption)
        }.foregroundStyle(Theme.mint).frame(maxWidth:.infinity).padding(.vertical,12).themedCard(14)
        .accessibilityLabel("Show more transactions, \(remaining) older")
    }
    private var historyContent:some View {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    Label("Transaction history",systemImage:"clock.arrow.circlepath").font(Theme.editorial(embedded ? 24 : 34))
                    Spacer()
                }
                if let date=snapshotDate {Text("Saved history · " + date.formatted(date:.abbreviated,time:.shortened)).font(Theme.caption).foregroundStyle(Theme.secondary)}
                if !embedded {
                    Text("Explorer history is partial and is not independent proof of settlement.").font(Theme.footnote).foregroundStyle(Theme.secondary)
                }
                HStack(spacing:12) {
                    Button { Task { await refresh(force:true) } } label: {
                        ThemedLabel("Refresh activity", systemImage: "arrow.clockwise")
                    }
                    .disabled(wallet.offlineMode || wallet.locked || loading)
                    Spacer()
                    if loading { ProgressView().accessibilityLabel("Refreshing activity") }
                }.font(Theme.subheadline).foregroundStyle(Theme.mint)
                if let error {
                    // With saved history on screen, a missed refresh is a quiet note, not a warning.
                    if displayedRows.isEmpty { Text(L10n.t(error)).font(Theme.footnote).foregroundStyle(.orange) }
                    else { Label("Couldn’t update just now · showing saved history", systemImage: "clock.arrow.circlepath").font(Theme.caption).foregroundStyle(Theme.secondary) }
                }
                HistoryFilterChips(filter:$filter,available:HistoryFilter.chips(displayedRows))
                let shownRows=Array(filteredRows.prefix(embedded ? 5 : visibleCount))
                ForEach(Array(shownRows.enumerated()), id: \.element.stableRowID) { index, transaction in
                    if index==0 || HistoryRows.dayLabel(transaction) != HistoryRows.dayLabel(shownRows[index-1]) {
                        Text(L10n.t(HistoryRows.dayLabel(transaction))).font(Theme.caption.weight(.semibold)).foregroundStyle(Theme.secondary).padding(.top,4)
                    }
                    if transaction[StakeUnlock.eventKey] as? Bool == true {
                        StakeUnlockEventRow(row:transaction,hideAmounts:wallet.hideBalances).transaction { $0.animation = nil }
                    } else if transaction[MiningRewards.groupKey] != nil {
                        MiningGroupRow(row:transaction,hideAmounts:wallet.hideBalances).transaction { $0.animation = nil }
                    } else if let id = transaction["txid"] as? String, id.count == 64, Data(hex: id)?.count == 32 {
                        ActivityTransactionRow(transaction:transaction,id:id,hideAmounts:wallet.hideBalances,isExpanded:Binding(
                            get:{expandedIDs.contains(id)},
                            set:{if $0 {expandedIDs.insert(id)} else {expandedIDs.remove(id)}}
                        ))
                        // (seen in testing: rows overlapped and went blank while the list updated): rows
                        // change place without an animation, so they never draw on top of each other mid-move.
                        .transaction { $0.animation = nil }
                    }
                }
                if filteredRows.count > (embedded ? 5 : visibleCount) {
                    let remaining = filteredRows.count - (embedded ? 5 : visibleCount)
                    Group {
                        if embedded {
                            NavigationLink {ActivityView()} label: {showMoreLabel(remaining)}
                        } else {
                            Button {withAnimation {visibleCount += 20}} label: {showMoreLabel(remaining)}
                        }
                    }.buttonStyle(.plain)
                }
                // Build 129: hidden small deposits are one quiet line at the end, never pinned at the top.
                if !embedded,dustCount > 0 {
                    Button {withAnimation {showDust.toggle()}} label: {
                        Text(showDust ? L10n.t("Hide small deposits from unknown senders")
                                      : L10n.f("Show %@ small deposits from unknown senders",String(dustCount)))
                            .font(Theme.caption).foregroundStyle(Theme.secondary)
                    }.buttonStyle(.plain)
                    .accessibilityHint("Tiny deposits are often sent from look-alike addresses. Never copy an address from your history.")
                }
                if loaded && displayedRows.isEmpty && error == nil {
                    Text(embedded ? "No recent activity in the available history." : "No activity found.")
                        .font(Theme.caption).foregroundStyle(Theme.secondary)
                }
                if !embedded,AddressValidator.valid(wallet.address), !wallet.offlineMode {
                    Link("View address in explorer", destination: ExplorerPages.address(wallet.address))
                }
            }
    }
    /// (owner: "missing times on received"): rows that only know their block get that block's time from this
    /// phone's verified chain headers.
    private func fillBlockTimes(address:String) async {
        let missing=Array(Set(transactions.compactMap { row -> UInt64? in
            guard row["timestamp"] == nil else{return nil}
            return (row["height"] as? NSNumber)?.uint64Value
        })).sorted(by:>)
        guard !missing.isEmpty else{return}
        let times=await node.blockTimes(missing)
        guard !times.isEmpty,!Task.isCancelled,!wallet.locked,wallet.address==address else{return}
        transactions=transactions.map { row in
            guard row["timestamp"] == nil,let height=(row["height"] as? NSNumber)?.uint64Value,let time=times[height] else{return row}
            var filled=row; filled["timestamp"]=time; return filled
        }
    }
    private func refresh(force:Bool=false) async {
        guard !wallet.locked else{localRows=[];ActivityRowsCache.rows=[:];transactions=[];snapshotOwner="";snapshotDate=nil;expandedIDs=[];return}
        let address=wallet.address
        if snapshotOwner != address {
            localRows=ActivityRowsCache.rows[address] ?? [];transactions=[];snapshotDate=nil;loaded=false;snapshotOwner=address;expandedIDs=[]
            if let chain=try? DisplaySnapshotStore.chainID(),
               let saved=try? await DisplaySnapshotStore.shared.load(kind:"history",owner:address,chain:chain) {
                guard !Task.isCancelled,!wallet.locked,wallet.address==address else{return}
                transactions=saved.payload["transactions"] as? [[String:Any]] ?? [];snapshotDate=saved.date;loaded=true
                await fillBlockTimes(address:address)
            }
        }
        if let root=wallet.accounts.first(where:{$0.index==0})?.address {
            do {
                let rows=try await LocalPaymentHistory.shared.load(root:root,owner:address)
                guard !Task.isCancelled,!wallet.locked,wallet.address==address else{return}
                localRows=rows;ActivityRowsCache.rows[address]=rows
            } catch {self.error=error.localizedDescription}
        }
        guard !wallet.offlineMode,!loading,AddressValidator.valid(address),force || Date().timeIntervalSince(lastExplorerAttempt)>=20 else{return}
        lastExplorerAttempt=Date()
        loading = true; error = nil
        defer { loading = false }
        do {
            let result = try await ExplorerClient.shared.address(address)
            let activity = result["activity"] as? [String: Any]
            guard !Task.isCancelled, !wallet.locked, !wallet.offlineMode, wallet.address == address else { return }
            guard let rows=activity?["transactions"] as? [[String:Any]] else {throw AppFailure("History response was incomplete. Saved history retained.")}
            transactions=HistoryRows.merge(transactions,rows);loaded=true;snapshotDate=Date()
            // Build 115: "Your NFT sold" alerts for new sales (the first run only remembers what is there).
            Task { await HistoryInsights.notifyNewSales(rows: rows, owner: address) }
            // Build 137: small deposits are checked for who paid them before they're folded away, so a pool payout or
            // a staking reward is never hidden as an unknown small deposit.
            Task { if await PayerLabels.classifyDeposits(rows, owner: address) { payerTick += 1 } }
            await fillBlockTimes(address:address)
            if let chain=try? DisplaySnapshotStore.chainID(),let date=snapshotDate {
                try? await DisplaySnapshotStore.shared.save(kind:"history",owner:address,chain:chain,payload:["transactions":transactions],date:date)
            }
        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }
}

private struct ActivityTransactionRow:View {
    let transaction:[String:Any]
    let id:String
    let hideAmounts:Bool
    @Binding var isExpanded:Bool
    @EnvironmentObject private var rowWallet:WalletState
    @EnvironmentObject private var rowLive:LiveData
    @AppStorage("nft.collectionNames.v1") private var rawCollectionNames = Data()
    /// Build 113 (owner 17 Dec): an NFT sale, or the change from your own token buy, instead of a plain "Received".
    @State private var insight:HistoryInsight?
    /// The other side of a received payment: checked from its receipt here, or as the explorer's block data shows it.
    @State private var sender:String?
    @State private var knownName:String?
    /// Build 115: the sender starts and ends like an address this wallet knows but isn't it (address poisoning).
    @State private var lookalikeSender=false
    private func collectionName(_ id:String)->String {
        CollectionPresentation.name(id:id,collections:rowLive.collections,names:(try? JSONDecoder().decode([String:String].self,from:rawCollectionNames)) ?? [:])
    }
    private var directionIcon:String {
        let title=HistoryRows.title(transaction).lowercased()
        if title.contains("received") {return "arrow.down.left"}
        if title.contains("sent") || title.contains("transfer") {return "arrow.up.right"}
        return "clock.arrow.circlepath"
    }
    /// Build 98/295: a stake or a swap leads with its token's icon.
    private var headerAsset:String? {
        switch transaction["local_kind"] as? String {
        case "Stake": return (transaction["stake_asset"] as? String) ?? (transaction["asset_id"] as? String)
        case "Swap": return (transaction["swap_asset"] as? String) ?? (transaction["asset_id"] as? String)
        default: return nil
        }
    }
    private var compact:(title:String,amount:String?,incoming:Bool) {HistoryRows.compact(transaction,hideAmounts:hideAmounts)}
    private var subtitle:String {
        let date: String
        if let stamp=transaction["timestamp"] as? NSNumber {
            date=Date(timeIntervalSince1970:stamp.doubleValue).formatted(date:.omitted,time:.shortened)
        } else if let height=transaction["height"] as? NSNumber {date="Block "+height.intValue.formatted()}
        else {date="Date unavailable"}
        if MiningRewards.isMining(transaction),let height=transaction["height"] as? NSNumber,transaction["timestamp"] != nil {return date+" · "+L10n.f("Block %@",height.intValue.formatted())}
        if lookalikeSender {return date+" · "+L10n.t("Look-alike address")}
        // Build 113 (owner 17 Dec): your own wallets, contacts and saved addresses show by name.
        if let knownName {return date+" · "+knownName}
        if let (_,address)=HistoryRows.counterparty(transaction) {return date+" · "+SaveableAddress.shortened(address)}
        // Build 113 (owner 17 Dec: "instead of showing partial tx id … show partial address"): who it was with when
        // known, else this wallet's own address; the transaction id stays under Details.
        if let other=sender {return date+" · "+SaveableAddress.shortened(other)}
        if AddressValidator.valid(rowWallet.address) {return date+" · "+SaveableAddress.shortened(rowWallet.address)}
        return date+" · "+String(id.prefix(8))+"…"+String(id.suffix(6))
    }
    var body:some View {
        DisclosureGroup(isExpanded:$isExpanded) {
            ActivityTransactionDetails(transaction:transaction,id:id)
                .padding(.top,10)
        } label: {
            // Build 99/296 (owner 14 Dec, approved mockup): one line: icon, what happened, time; the amount on the right,
            // or a status pill only when something is pending or failed. Swaps read "50 NOID → 558.89 ONE" with both logos.
            HStack(spacing:12) {
                if case .nameReceived(let name,_)? = insight {NamePictureIcon(name:name,size:32)}
                else if case .nameOrder(let name,_,_,_)? = insight {NameRowIcon(name:name,badge:"arrow.up.right")}
                else if case .nameRefund(let name,_)? = insight {NameRowIcon(name:name,badge:"arrow.uturn.backward")}
                else if case .nameFee? = insight {NameRowIcon(name:nil,badge:"arrow.down.left")}
                else if case .nameRecords(let name,_,_,_)? = insight {NameRowIcon(name:name,badge:"checkmark")}
                else if case .nameBurned? = insight {NameRowIcon(name:nil,badge:"flame")}
                else if case .sitePaid(let origin,_,_,_)? = insight {Image(systemName:SitePaymentLabel.isSwap(origin) ? "arrow.triangle.2.circlepath" : (WalletLinkProtocol.appName(origin) == nil ? "globe" : "desktopcomputer"))
                    .font(.system(size:15,weight:.semibold)).foregroundStyle(Theme.mint).frame(width:32,height:32).background(Circle().fill(Theme.soft))}
                else if case .nftSold(_,let art,_)? = insight {SoldNFTIcon(art:art,size:32).frame(width:32)}
                else if case .nftBought(_,_,_,let art,_)? = insight {BoughtNFTIcon(art:art,size:32).frame(width:32)}
                else if case .tokenBuy? = insight {Image("NOIDCoin").resizable().scaledToFit().frame(width:32,height:32)}
                else if transaction["local_kind"] as? String == "Swap" {SwapPairIcon(row:transaction,size:30)}
                else if let asset=headerAsset {HistoryAssetIcon(asset:asset,size:32).frame(width:32)}
                else if CombineCoinsIcon.isCombine(transaction) {CombineCoinsIcon(size:32)}
                else if MiningRewards.isMining(transaction) || PayerLabels.pool(transaction) != nil {MiningRewardIcon(size:32)}
                else if StakingRewards.isReward(row:transaction) {StakingRewardIcon(size:32)}
                else {Image(systemName:directionIcon).font(.system(size:15,weight:.semibold))
                    .foregroundStyle(Theme.mint).frame(width:32,height:32).background(Circle().fill(Theme.soft))}
                VStack(alignment:.leading,spacing:2) {
                    Text(insight.map {HistoryInsightTitle.title($0,collectionName:collectionName)} ?? compact.title).font(Theme.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
                    Text(L10n.t(subtitle)).font(Theme.caption2).foregroundStyle(lookalikeSender ? Color.orange : Theme.secondary).lineLimit(1)
                }
                Spacer(minLength:4)
                if let phase=HistoryRows.phase(transaction) {
                    Text(L10n.t(phase)).font(Theme.caption2.weight(.semibold)).foregroundStyle(phase == "Failed" ? Color.red : Color.orange)
                        .padding(.horizontal,8).padding(.vertical,3).background(Capsule().fill((phase == "Failed" ? Color.red : Color.orange).opacity(0.14)))
                } else if let insight,let shown=HistoryInsightTitle.amount(insight) {
                    Text(hideAmounts ? "••••" : shown.text).font(Theme.subheadline.weight(.semibold)).foregroundStyle(shown.incoming ? Theme.mint : Color.primary).lineLimit(1)
                } else if let amount=compact.amount {
                    Text(amount).font(Theme.subheadline.weight(.semibold)).foregroundStyle(compact.incoming ? Theme.mint : Color.primary).lineLimit(1)
                }
            }.contentShape(Rectangle())
        }
        .padding(.horizontal,12).padding(.vertical,8)
        .themedCard(14)
        .accessibilityHint(isExpanded ? "Collapse transaction details" : "Expand transaction details")
        .task(id:id) {
            // Build 117: an NFT purchase shows who sold it (website kit 0112's `with`).
            if HistoryRows.counterparty(transaction) == nil,HistoryInsights.buyCandidate(transaction),
               let with=transaction["explorer_with"] as? String,AddressValidator.valid(with),with != rowWallet.address {sender=with}
            else if HistoryRows.counterparty(transaction) == nil,HistoryRows.compact(transaction).incoming,transaction["coinbase"] as? Bool != true {
                if let known=SenderBadge.found[id] {await PayerLabels.classify(txid:id,sender:known);sender=known}
                else if let with=transaction["explorer_with"] as? String,AddressValidator.valid(with),with != rowWallet.address {sender=with}
                else if !rowWallet.locked,!rowWallet.offlineMode,let body=await ExplorerClient.shared.transactionBody(id),
                        let tx=body["tx"] as? [String:Any],let from=tx["inputOwner"] as? String,AddressValidator.valid(from),
                        from != rowWallet.address,from != HistoryInsights.marketOwner {
                    // Build 137: the fund's payouts read as staking rewards and a labelled pool's as mining payouts.
                    await PayerLabels.classify(txid:id,sender:from)
                    sender=from
                }
            }
            if let shown=HistoryRows.counterparty(transaction)?.1 ?? sender ?? (AddressValidator.valid(rowWallet.address) ? rowWallet.address : nil),
               let known=await CounterpartyBadge.resolve(shown,wallet:rowWallet) {knownName=CounterpartyBadge.name(known)}
            if let sender,knownName == nil,
               AddressSafety.lookalike(of:sender,known:await AddressSafety.knownAddresses(wallet:rowWallet)) != nil {lookalikeSender=true}
            guard HistoryInsights.anyCandidate(transaction) else {insight=nil;return}
            if let known=HistoryInsights.cached(id) {insight=known;return}
            guard !rowWallet.locked,!rowWallet.offlineMode else {return}
            let live=rowLive
            insight=await HistoryInsights.insight(for:transaction,owner:rowWallet.address,holdings:{ owner in try? await live.localHoldings(owner:owner,timed:false).items })
        }
    }
}

private struct ActivityTransactionDetails:View {
    let transaction:[String:Any]
    let id:String
    @EnvironmentObject private var wallet:WalletState
    @EnvironmentObject private var node:DeviceNode
    private var kind:String {transaction["local_kind"] as? String ?? ""}
    @ViewBuilder private var technical:some View {
        VStack(alignment:.leading,spacing:10) {
            if let collection=transaction["collection_id"] as? String {LabeledContent("Collection",value:collection).font(Theme.caption)}
            if let serial=transaction["serial"] as? String {LabeledContent("NFT number",value:serial).font(Theme.caption)}
            if let asset=transaction["asset_id"] as? String {LabeledContent("Token ID",value:asset).font(Theme.caption)}
            if transaction["local_kind"] as? String == "Swap",let side=transaction["swap_side"] as? String {
                VStack(spacing:6) {
                    // Build 101/298 (owner: "I want exact"): only the amounts that are exact; no quotes.
                    if side=="buy",let noid=Amounts.format(transaction["swap_noid_micronoid"] as? String ?? "") {
                        LabeledContent("NOID paid",value:wallet.amount(noid+" NOID"))
                    }
                    if side != "buy",let units=Amounts.format(transaction["swap_gross_input"] as? String ?? "") {
                        LabeledContent("Tokens paid",value:wallet.amount(units))
                    }
                    if side != "buy" {
                        if let paid=Amounts.format(transaction["swap_received_noid"] as? String ?? "") {
                            LabeledContent("Received",value:wallet.amount(paid+" NOID")).fontWeight(.semibold)
                            if let block=transaction["swap_received_height"] as? String {
                                Text(L10n.f("Verified on this phone from the trade's receipt, block %@. Proof available.",block)).foregroundStyle(Theme.secondary)
                                if let root=wallet.accounts.first(where:{$0.index==0})?.address,let file=TradeReceived.exportCopy(root:root,id:transaction["txid"] as? String ?? id) {
                                    ShareLink(item:file) {Label("Export proof",systemImage:"square.and.arrow.up")}
                                }
                            }
                        } else {
                            LabeledContent("Received",value:L10n.t("Not yet verified"))
                        }
                    }
                    // Build 94/292: what actually arrived, verified on this phone, and how.
                    if side=="buy" {
                        if let received=Amounts.format(transaction["swap_received_units"] as? String ?? "") {
                            LabeledContent("Received",value:wallet.amount(received)).fontWeight(.semibold)
                            if transaction["swap_received_method"] as? String == "receipt",let block=transaction["swap_received_height"] as? String {
                                Text(L10n.f("Verified on this phone from the trade's receipt, block %@. Proof available.",block)).foregroundStyle(Theme.secondary)
                                if let root=wallet.accounts.first(where:{$0.index==0})?.address,let file=TradeReceived.exportCopy(root:root,id:transaction["txid"] as? String ?? id) {
                                    ShareLink(item:file) {Label("Export proof",systemImage:"square.and.arrow.up")}
                                }
                            } else {
                                Text("From your verified balance: the new tokens this phone verified after the order. Not a proof of the trade itself.").foregroundStyle(Theme.secondary)
                            }
                        } else {
                            LabeledContent("Received",value:L10n.t("Not yet verified"))
                        }
                    }
                }.font(Theme.caption).padding(10).background(Theme.secondary.opacity(0.08),in:RoundedRectangle(cornerRadius:10,style:.continuous))
            }
            if let height=transaction["height"] as? NSNumber {LabeledContent("Block",value:height.stringValue).font(Theme.caption)}
            // Build 41 (owner: "separate amount sent plus add fee amt"): a send shows three plain lines when its
            // parts are known (from this phone's own record, or the fee our node's index reports): amount, fee, total.
            let parts=HistoryRows.sendParts(transaction)
            if let parts,let amount=Amounts.format(String(parts.amount)),let fee=Amounts.format(String(parts.fee)),let total=Amounts.format(String(parts.total)) {
                VStack(spacing:6) {
                    LabeledContent("Amount sent",value:wallet.amount(amount+" NOID"))
                    LabeledContent("Network fee",value:wallet.amount(fee+" NOID"))
                    Divider()
                    LabeledContent("Total",value:wallet.amount(total+" NOID")).fontWeight(.semibold)
                }.font(Theme.caption).padding(10).background(Theme.secondary.opacity(0.08),in:RoundedRectangle(cornerRadius:10,style:.continuous))
            } else {
                if transaction["local_kind"] as? String == "NOID transfer",
                   let amount=Amounts.format(transaction["local_amount"] as? String ?? "") {
                    LabeledContent("Payment to recipient",value:wallet.amount(amount+" NOID")).font(Theme.caption)
                }
                // A fee is shown only on a transaction this wallet paid for, never on a payment it received.
                if HistoryRows.paidByThisWallet(transaction),let fee=HistoryRows.fee(transaction),let amount=Amounts.format(String(fee)) {
                    LabeledContent("Network fee",value:wallet.amount(amount+" NOID")).font(Theme.caption)
                }
            }
            if let received=UInt64(transaction["address_received_micronoid"] as? String ?? ""),
               let spent=UInt64(transaction["address_spent_micronoid"] as? String ?? "") {
                if parts == nil,spent > received,let decrease=Amounts.format(String(spent-received)) {
                    LabeledContent("Total decrease · payment and fee",value:wallet.amount(decrease+" NOID")).font(Theme.caption)
                } else if received > spent,HistoryInsights.cached(id) == nil,let increase=Amounts.format(String(received-spent)) {
                    LabeledContent("Total increase",value:wallet.amount(increase+" NOID")).font(Theme.caption)
                }
                // Build 56 (owner: "remove"): the coin-by-coin breakdown (inputs and change) is gone; the totals above stay.
            }
            if let raw=transaction["verified_balance_micronoid"] as? String,
               let balance=Amounts.format(raw),
               let block=transaction["verified_balance_height"] as? String,
               let height=UInt64(block) {
                LabeledContent("Balance at verification",value:wallet.amount(balance+" NOID")).font(Theme.caption)
                Text("Wallet balance verified at block \(height.formatted())").font(Theme.caption2).foregroundStyle(Theme.secondary)
            }
            // Build 55 (owner: "a solid workaround for refused payments"): a NOID payment that didn't go through can be
            // sent again in one step. It opens Send with the same person and amount for a new review and approval; the
            // failed payment's coins are already verified back in the wallet, so it can't pay twice.
            if HistoryRows.phase(transaction) == "Failed",transaction["local_kind"] as? String == "NOID transfer",
               let to=transaction["recipient"] as? String,AddressValidator.valid(to),
               let again=Amounts.format(transaction["local_amount"] as? String ?? "") {
                NavigationLink {SendView(initialRecipient:to,initialAmount:again)} label: {ThemedLabel("Send again", systemImage: "arrow.clockwise")}
                    .font(Theme.subheadline.weight(.semibold)).foregroundStyle(Theme.mint)
            }
            Text(id).font(.caption2.monospaced()).textSelection(.enabled)
            TransactionExplorerLink(transactionID:id)
            NavigationLink("Explain this transaction") {TransactionExplainView(txid:id)}
            NavigationLink("Verify payment receipt") {ReceiptVerificationView(transactionID:id)}
        }.frame(maxWidth:.infinity,alignment:.leading)
    }
    var body:some View {
        VStack(alignment:.leading,spacing:10) {
            if let status=transaction["local_status"] as? String {Text(HistoryRows.displayStatus(status,confirmations:PendingLedger.confirmationText(id:transaction["txid"] as? String ?? id,verifiedHeight:node.verifiedHeight))).font(Theme.caption).foregroundStyle(Theme.secondary)}
            else {Text("Explorer-reported activity · verify a receipt before relying on settlement").font(Theme.caption).foregroundStyle(Theme.secondary)}
            // Build 115 (owner, 17 Dec: "Explain"): one plain sentence for what this transaction did.
            if let line=HistoryExplain.sentence(transaction,insight:HistoryInsights.cached(id)) {
                Label(line,systemImage:"lightbulb").font(Theme.caption).foregroundStyle(Theme.secondary)
                    .padding(8).frame(maxWidth:.infinity,alignment:.leading)
                    .background(Theme.mint.opacity(0.08),in:RoundedRectangle(cornerRadius:8,style:.continuous))
            }
            // Build 98/295 (owner 14 Dec, approved mockup): a stake or a swap opens as a plain card with the asset's icon;
            // the technical lines stay one tap away.
            if StakingRewards.isReward(row:transaction) || PayerLabels.pool(transaction) != nil {
                PaidRewardCard(row:transaction,pool:StakingRewards.isReward(row:transaction) ? nil : PayerLabels.pool(transaction))
                DisclosureGroup("Details") {technical.padding(.top,6)}.font(Theme.caption).tint(Theme.mint)
            } else if MiningRewards.isMining(transaction) {
                MiningRewardCard(row:transaction,tip:node.verifiedHeight)
                DisclosureGroup("Details") {technical.padding(.top,6)}.font(Theme.caption).tint(Theme.mint)
            } else if kind=="Stake" || (kind=="Swap" && transaction["swap_side"] != nil) {
                if kind=="Stake" {StakeHistoryCard(row:transaction,tip:node.verifiedHeight)} else {SwapHistoryCard(row:transaction)}
                DisclosureGroup("Details") {technical.padding(.top,6)}.font(Theme.caption).tint(Theme.mint)
            } else {
                // Build 99/296: who it was with and the two checks stay in view; the rest is one tap away.
                // Build 101/298 (owner 14 Dec: "that cleanup for send and receive"): a NOID payment opens as a card.
                if let insight=HistoryInsights.cached(id) {HistoryInsightCard(insight:insight)}
                else if TransferHistoryCard.applies(transaction) {TransferHistoryCard(row:transaction,id:id)}
                if let (prefix,address)=HistoryRows.counterparty(transaction) {CounterpartyBadge(prefix:prefix,address:address)}
                // Build 101/298 (owner: "same with receive"): who sent it, read from its receipt once it is verified here.
                else if HistoryRows.compact(transaction).incoming,transaction["coinbase"] as? Bool != true {SenderBadge(id:id)}
                DisclosureGroup("Details") {technical.padding(.top,6)}.font(Theme.caption).tint(Theme.mint)
            }
        }.frame(maxWidth:.infinity,alignment:.leading)
    }
}

/// This phone's own payment rows, kept while the app runs, so leaving and reopening Activity shows pending
/// sends at once instead of blank-then-reload (owner, 1 Dec). Cleared on lock with the rest of the screen.
@MainActor enum ActivityRowsCache { static var rows:[String:[[String:Any]]]=[:] }

/// rows keep their identity across refreshes (txid), so the list doesn't redraw every row when one moves.
extension Dictionary where Key == String, Value == Any {
    var stableRowID: String { (self["row_id"] as? String) ?? (self["txid"] as? String) ?? (self["timestamp"].map { "\($0)" } ?? UUID().uuidString) }
}

/// Build 98/295: the asset's own icon (validated on-chain metadata image), NOID's coin, or a neutral mark.
struct HistoryAssetIcon: View {
    let asset: String?
    var size: CGFloat = 36
    @EnvironmentObject private var live: LiveData
    @EnvironmentObject private var wallet: WalletState
    @AppStorage("externalMedia") private var artwork = true
    var body: some View {
        if let asset, let item = live.holdings.first(where: { $0.type == "token" && $0.asset == asset })
            ?? live.markets.first(where: { $0.type == "token" && $0.asset == asset }) {
            AssetRowIcon(item: item, size: size, enabled: artwork && !wallet.locked, allowNetwork: !wallet.offlineMode)
        } else if asset == nil {
            Image("NOIDCoin").resizable().scaledToFit().frame(width: size, height: size)
        } else {
            Image(systemName: "circle.hexagongrid").font(.system(size: size * 0.42)).foregroundStyle(Theme.mint)
                .frame(width: size, height: size).background(Theme.soft).clipShape(RoundedRectangle(cornerRadius: 10))
        }
    }
}

/// Build 98/295: a stake in the history. The lock, a bar from the block it went into to the unlock block, and the
/// three facts that matter. Heights are this phone's verified ones; nothing here comes from the website.
struct StakeHistoryCard: View {
    let row: [String: Any]
    let tip: UInt64?
    @EnvironmentObject private var wallet: WalletState
    static func progress(start: UInt64?, unlock: UInt64, tip: UInt64?) -> Double {
        guard let start, let tip, unlock > start else { return 0 }
        if StakeUnlock.unlocked(unlock: unlock, tip: tip) { return 1 }
        return tip <= start ? 0 : Double(tip - start) / Double(unlock - start)
    }
    static func remaining(unlock: UInt64, tip: UInt64?, now: Date = Date()) -> String {
        guard let tip else { return L10n.f("Unlocks at block %@", unlock.formatted()) }
        if StakeUnlock.unlocked(unlock: unlock, tip: tip) { return L10n.t("Unlocked · spendable again") }
        let blocks = unlock - tip
        let date = now.addingTimeInterval(Double(blocks) * 30)
        let days = Double(blocks) * 30 / 86_400
        let left = days >= 1 ? L10n.f("About %@ days left", String(Int(days.rounded()))) : L10n.f("About %@ hours left", String(max(1, Int((days * 24).rounded()))))
        return left + " · " + L10n.f("unlocks about %@", date.formatted(.dateTime.month(.abbreviated).day()))
    }
    var body: some View {
        let asset = (row["stake_asset"] as? String) ?? (row["asset_id"] as? String)
        let unlock = UInt64(row["stake_unlock"] as? String ?? "")
        let start = (row["height"] as? NSNumber)?.uint64Value
        // Build 128 (owner, 22 Dec): an ended lock reads as unlocked, with an open lock.
        let unlocked = StakeUnlock.unlocked(unlock: unlock, tip: tip ?? StakeUnlock.tip)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                HistoryAssetIcon(asset: asset, size: 34)
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: unlocked ? "lock.open.fill" : "lock.fill").font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.background)
                            .padding(3).background(Circle().fill(Theme.mint)).offset(x: 4, y: 4)
                    }
                VStack(alignment: .leading, spacing: 2) {
                    Text(HistoryRows.summary(row)).font(Theme.subheadline.weight(.semibold))
                    Text(unlocked ? "Unlocked · spendable again, nothing to claim" : "Stays in your wallet").font(Theme.caption2).foregroundStyle(unlocked ? Theme.mint : Theme.secondary)
                }
            }
            if let unlock {
                HStack {
                    Text(start.map { L10n.f("Locked at #%@", $0.formatted()) } ?? L10n.t("Waiting for its block"))
                    Spacer()
                    Text(L10n.f(unlocked ? "Unlocked #%@" : "Unlocks #%@", unlock.formatted()))
                }.font(Theme.caption2).foregroundStyle(Theme.secondary)
                ProgressView(value: Self.progress(start: start, unlock: unlock, tip: tip)).tint(Theme.mint)
                Text(Self.remaining(unlock: unlock, tip: tip)).font(Theme.caption2).foregroundStyle(Theme.secondary)
            }
            VStack(spacing: 6) {
                // Build 101/298 (owner 14 Dec): the details say how much was staked.
                if let shown = Amounts.format(row["stake_units"] as? String ?? "") {
                    LabeledContent("Amount staked", value: wallet.amount(shown + " " + (TokenNames.name(asset) ?? L10n.t("tokens")))).fontWeight(.semibold)
                }
                // Build 103/300 (owner 15 Dec: "how many, how long, est. or block number").
                if let unlock, let start, unlock > start {
                    LabeledContent("Lock period", value: L10n.f("%@ days", String(max(1, Int((Double(unlock - start) * 30 / 86_400).rounded())))))
                }
                if let unlock { LabeledContent("Unlocks", value: L10n.f("block %@", unlock.formatted()) + " · " + StakeHistoryCard.remaining(unlock: unlock, tip: tip)) }
                LabeledContent("Stays at", value: L10n.t("Your wallet"))
                if unlocked { LabeledContent("Status", value: L10n.t("Unlocked")) }
                else { LabeledContent("Early unlock", value: L10n.t("Not possible")) }
            }.font(Theme.caption).padding(10).background(Theme.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }
}

/// Build 129 (owner, 22 Dec): the history entry for an ended stake. Not a transaction: the lock ended by itself.
struct StakeUnlockEventRow: View {
    let row: [String: Any]
    let hideAmounts: Bool
    @State private var open = false
    var body: some View {
        let asset = (row["stake_asset"] as? String) ?? (row["asset_id"] as? String)
        let name = TokenNames.name(asset) ?? L10n.t("tokens")
        let amount = Amounts.format(row["stake_units"] as? String ?? "")
        let unlock = UInt64(row["stake_unlock"] as? String ?? "")
        VStack(alignment: .leading, spacing: 8) {
            Button { withAnimation { open.toggle() } } label: {
                HStack(spacing: 12) {
                    HistoryAssetIcon(asset: asset, size: 32)
                        .overlay(alignment: .bottomTrailing) {
                            Image(systemName: "lock.open.fill").font(.system(size: 8, weight: .bold)).foregroundStyle(Theme.background)
                                .padding(3).background(Circle().fill(Theme.mint)).offset(x: 4, y: 4)
                        }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(!hideAmounts && amount != nil ? L10n.f("Unlocked %@ %@", amount!, name) : L10n.f("Unlocked %@", name))
                            .font(Theme.subheadline.weight(.semibold))
                        Text(unlock.map { L10n.f("Block %@ · spendable again", $0.formatted()) } ?? L10n.t("Spendable again"))
                            .font(Theme.caption2).foregroundStyle(Theme.secondary)
                    }
                    Spacer()
                    Image(systemName: open ? "chevron.up" : "chevron.down").font(Theme.caption).foregroundStyle(Theme.secondary)
                }
            }.buttonStyle(.plain)
            if open {
                Text("The lock ended by itself at its block. Nothing was sent and there is nothing to claim: the tokens never left your wallet and can be sent again. Staking rewards are paid separately by the O1 Network Fund and show as their own entries.")
                    .font(Theme.caption).foregroundStyle(Theme.secondary)
                if let stamp = (row["timestamp"] as? NSNumber)?.doubleValue {
                    LabeledContent("When", value: L10n.f("About %@", Date(timeIntervalSince1970: stamp).formatted(date: .abbreviated, time: .shortened)))
                        .font(Theme.caption)
                }
            }
        }.padding(12).themedCard(14)
    }
}

/// Build 98/295: a swap in the history: what was paid and what arrived, each with its icon. "Got" is the amount this
/// phone verified; until then it shows the quote with "about" and says it isn't verified yet.
struct SwapHistoryCard: View {
    let row: [String: Any]
    @EnvironmentObject private var wallet: WalletState
    private func tile(_ title: String, _ value: String, asset: String?, strong: Bool) -> some View {
        VStack(spacing: 4) {
            HistoryAssetIcon(asset: asset, size: 28)
            Text(title).font(Theme.caption2).foregroundStyle(Theme.secondary)
            Text(value).font(Theme.caption.weight(.semibold)).foregroundStyle(strong ? Theme.mint : Color.primary)
                .lineLimit(1).minimumScaleFactor(0.7)
        }.frame(maxWidth: .infinity).padding(10)
            .background((strong ? Theme.mint.opacity(0.10) : Theme.secondary.opacity(0.08)), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
    var body: some View {
        let buy = row["swap_side"] as? String == "buy"
        let asset = (row["swap_asset"] as? String) ?? (row["asset_id"] as? String)
        let name = (row["swap_token_name"] as? String) ?? TokenNames.name(asset) ?? L10n.t("token")
        let noid = Amounts.format(row["swap_noid_micronoid"] as? String ?? "")
        let received = Amounts.format(row["swap_received_units"] as? String ?? "")
        let sold = Amounts.format(row["swap_gross_input"] as? String ?? "")
        // Build 101/298 (owner 14 Dec: "I don't want about, I want exact"): only verified amounts, never a quote.
        let paidOut = Amounts.format(row["swap_received_noid"] as? String ?? "")
        // Owner, 19:27: "Quoted can be there but once we know the actual replace it instantly." Labelled as a quote.
        let quoted = buy ? Amounts.format(row["swap_token_units"] as? String ?? "").map { $0 + " " + name } : noid.map { $0 + " NOID" }
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if buy {
                    tile(L10n.t("You paid"), wallet.amount((noid ?? "—") + " NOID"), asset: nil, strong: false)
                } else {
                    tile(L10n.t("You paid"), wallet.amount((sold ?? "—") + " " + name), asset: asset, strong: false)
                }
                Image(systemName: "arrow.right").font(Theme.caption).foregroundStyle(Theme.secondary)
                if buy {
                    if let received { tile(L10n.t("You got"), wallet.amount(received + " " + name), asset: asset, strong: true) }
                    else { tile(L10n.t("Quoted"), quoted.map { wallet.amount($0) } ?? L10n.t("Verifying…"), asset: asset, strong: false) }
                } else {
                    if let paidOut { tile(L10n.t("You got"), wallet.amount(paidOut + " NOID"), asset: nil, strong: true) }
                    else { tile(L10n.t("Quoted"), quoted.map { wallet.amount($0) } ?? L10n.t("Verifying…"), asset: nil, strong: false) }
                }
            }
            VStack(spacing: 6) {
                // Build 101/298 (owner 14 Dec): what went out and what came back, in words as well as tiles.
                LabeledContent("Sent in trade", value: buy ? wallet.amount((noid ?? "—") + " NOID") : wallet.amount((sold ?? "—") + " " + name)).fontWeight(.semibold)
                if buy, let received { LabeledContent("Received", value: wallet.amount(received + " " + name)).fontWeight(.semibold) }
                if !buy, let paidOut { LabeledContent("Received", value: wallet.amount(paidOut + " NOID")).fontWeight(.semibold) }
                if (buy ? received : paidOut) == nil {
                    LabeledContent("Received", value: quoted.map { wallet.amount($0) + " · " + L10n.t("quoted, verifying") } ?? L10n.t("Not yet verified"))
                }
            }.font(Theme.caption).padding(10).background(Theme.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }
}

/// Build 99/296: the history's filter chips.
enum HistoryFilter: String, CaseIterable, Identifiable {
    case all = "All", sent = "Sent", received = "Received", swaps = "Swaps", stakes = "Stakes", mining = "Mining"
    var id: String { rawValue }
    /// Build 133: the Mining chip shows only for a wallet that has mining rewards.
    static func chips(_ rows: [[String: Any]]) -> [HistoryFilter] {
        rows.contains(where: { MiningRewards.isMining($0) || PayerLabels.pool($0) != nil }) ? allCases : allCases.filter { $0 != .mining }
    }
    func matches(_ row: [String: Any]) -> Bool {
        let kind = row["local_kind"] as? String ?? ""
        let title = HistoryRows.summary(row).lowercased()
        switch self {
        case .all: return true
        case .swaps: return kind == "Swap"
        // Build 129: Stakes also lists unlocks and staking rewards.
        case .stakes: return kind == "Stake" || row[StakeUnlock.eventKey] as? Bool == true || StakingRewards.isReward(row: row)
        case .received: return kind.isEmpty ? (title.hasPrefix("received") || MiningRewards.isMining(row)) : false
        case .sent: return kind != "Swap" && kind != "Stake" && row[StakeUnlock.eventKey] == nil && !title.hasPrefix("received") && !MiningRewards.isMining(row)
        case .mining: return MiningRewards.isMining(row) || PayerLabels.pool(row) != nil
        }
    }
}
struct HistoryFilterChips: View {
    @Binding var filter: HistoryFilter
    var available: [HistoryFilter] = HistoryFilter.allCases.filter { $0 != .mining }
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(available) { item in
                    Button { filter = item } label: {
                        Text(L10n.t(item.rawValue)).font(Theme.caption.weight(.semibold))
                            .foregroundStyle(filter == item ? Theme.mint : Theme.secondary)
                            .padding(.horizontal, 12).padding(.vertical, 5)
                            .background(Capsule().fill(filter == item ? Theme.soft : Color.clear))
                            .overlay(Capsule().stroke(filter == item ? Theme.mint : Theme.secondary.opacity(0.35), lineWidth: 0.8))
                    }.buttonStyle(.plain).accessibilityAddTraits(filter == item ? .isSelected : [])
                }
            }
        }
    }
}
/// Build 99/296 (owner 14 Dec: "official token logos … swap x for y with logos"): the paid asset's logo with the
/// received asset's logo over its corner. Logos are each token's validated on-chain image; NOID is its coin.
struct SwapPairIcon: View {
    let row: [String: Any]
    var size: CGFloat = 30
    var body: some View {
        let buy = row["swap_side"] as? String == "buy"
        let token = (row["swap_asset"] as? String) ?? (row["asset_id"] as? String)
        ZStack(alignment: .bottomTrailing) {
            HistoryAssetIcon(asset: buy ? nil : token, size: size * 0.8)
                .frame(width: size, height: size, alignment: .topLeading)
            HistoryAssetIcon(asset: buy ? token : nil, size: size * 0.62)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.background, lineWidth: 2))
                .offset(x: 4, y: 4)
        }.frame(width: size + 4, height: size + 4)
    }
}

/// Build 101/298 (owner 14 Dec): a NOID payment in the history, with the same tile look as swaps and stakes: the coin
/// icon and quantity up top, then amount, fee and total in words. Status and every technical line stay under Details.
struct TransferHistoryCard: View {
    let row: [String: Any]
    let id: String
    @EnvironmentObject private var wallet: WalletState
    static func tokenQuantity(_ row: [String: Any]) -> (asset: String?, text: String)? {
        guard row["local_kind"] as? String == "Token sent", let shown = Amounts.format(row["local_amount"] as? String ?? "") else { return nil }
        let asset = row["asset_id"] as? String
        return (asset, shown + " " + (TokenNames.name(asset) ?? L10n.t("tokens")))
    }
    static func applies(_ row: [String: Any]) -> Bool { HistoryRows.compact(row).amount != nil || tokenQuantity(row) != nil }
    var body: some View {
        let compact = HistoryRows.compact(row)
        let token = Self.tokenQuantity(row)
        let parts = token == nil ? HistoryRows.sendParts(row) : nil
        let quantity = token?.text ?? (compact.amount ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "+−"))
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                HistoryAssetIcon(asset: token?.asset, size: 40)
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: compact.incoming ? "arrow.down" : "arrow.up").font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.background)
                            .padding(3).background(Circle().fill(compact.incoming ? Theme.mint : Theme.secondary)).offset(x: 4, y: 4)
                    }
                VStack(alignment: .leading, spacing: 2) {
                    Text(compact.incoming ? "You received" : "You sent").font(Theme.caption2).foregroundStyle(Theme.secondary)
                    Text(wallet.amount(quantity)).font(Theme.headline).foregroundStyle(compact.incoming ? Theme.mint : Color.primary)
                        .lineLimit(1).minimumScaleFactor(0.7)
                }
                Spacer(minLength: 0)
            }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background((compact.incoming ? Theme.mint.opacity(0.10) : Theme.secondary.opacity(0.08)), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            VStack(spacing: 6) {
                if compact.incoming {
                    LabeledContent("Amount received", value: wallet.amount(quantity)).fontWeight(.semibold)
                } else if let parts, let amount = Amounts.format(String(parts.amount)), let fee = Amounts.format(String(parts.fee)), let total = Amounts.format(String(parts.total)) {
                    LabeledContent("Amount sent", value: wallet.amount(amount + " NOID")).fontWeight(.semibold)
                    LabeledContent("Network fee", value: wallet.amount(fee + " NOID"))
                    LabeledContent("Total", value: wallet.amount(total + " NOID"))
                } else {
                    LabeledContent("Amount sent", value: wallet.amount(quantity)).fontWeight(.semibold)
                    if HistoryRows.paidByThisWallet(row), let fee = HistoryRows.fee(row), let shown = Amounts.format(String(fee)) {
                        LabeledContent("Network fee", value: wallet.amount(shown + " NOID"))
                    }
                }
            }.font(Theme.caption).padding(10).background(Theme.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }
}

/// Build 101/298 (owner 14 Dec: "same with receive"). The sender of a received payment, taken only from the payment's
/// receipt after this phone has checked it against its own verified chain: the address that owned the coins it spent.
/// Shown with the same name and icon as a send when it is one of your wallets, a contact or a saved address. Several
/// senders, or none yet: nothing is guessed.
struct SenderBadge: View {
    let id: String
    @EnvironmentObject private var wallet: WalletState
    @EnvironmentObject private var node: DeviceNode
    @MainActor static var found: [String: String] = [:]
    @State private var sender: String?
    @State private var checking = true
    var body: some View {
        Group {
            if let sender { CounterpartyBadge(prefix: "From ", address: sender) }
            else if checking { Label("Checking who sent it…", systemImage: "hourglass").font(Theme.caption2).foregroundStyle(Theme.secondary) }
        }
        .task(id: id) {
            if let known = Self.found[id] { sender = known; checking = false; return }
            defer { checking = false }
            guard !wallet.locked, !wallet.offlineMode,
                  let settled = try? await node.fetchSettlement(transactionID: id), settled.1 != nil, let hex = settled.2,
                  let result = try? await NativeCore.shared.call(["op": "receipt_senders", "receipt_hex": hex]),
                  result["txid"] as? String == id, let list = result["senders"] as? [String] else { return }
            let others = list.filter { $0 != wallet.address && AddressValidator.valid($0) }
            guard others.count == 1, let one = others.first else { return }
            Self.found[id] = one
            sender = one
        }
    }
}
