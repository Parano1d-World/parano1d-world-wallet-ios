import Foundation

/// Build 94/292 (owner 13 Dec: "make sure the tx history is the actual, not the original estimated … it must be verified
/// … one of those methods should be provable"). What a buy actually delivered, verified on this phone.
///
/// Method 1 (provable): the trade's execution transaction is found by asking the explorer which transaction created a
/// new token output (an untrusted pointer only), its receipt is checked against this phone's verified chain, the receipt
/// must spend every funding input the order committed to, and the shared engine's `trade_received` adds up the outputs
/// of that transaction that pay this wallet. The receipt plus those openings is a proof anyone can re-check.
///
/// Method 2 (fallback, verified but not a proof of the trade): when the explorer can't be asked (Parano1d mode or a
/// private level) or no receipt is available, the token outputs that are new in this phone's verified holdings since the
/// order was signed, if nothing else could have brought that token in the meantime.
///
/// Neither: the row shows no amount. The quoted amount is only ever shown with "about", and only while pending.
enum TradeReceived {
    /// Fields kept with a swap's history row (see LocalPaymentHistory.swapKeys).
    static let keys = ["swap_funding", "swap_prior_roots", "swap_token_name",
                       "swap_received_units", "swap_received_txid", "swap_received_height", "swap_received_method",
                       "swap_received_noid",
                       // Build 103/300: a stake's own fields were dropped when its row was saved (owner 15 Dec: "doesn't show
                       // how many, how long"). They are kept now, and filled in from the verified receipt for older rows.
                       "stake_asset", "stake_units", "stake_unlock",
                       // Build 109: the token's total held when a buy was signed (Method 2b, below).
                       "swap_prior_units"]

    // MARK: At signing

    /// The order's funding inputs and validity window, from the plan's own unsigned intent; nil if it isn't a trade.
    static func funding(plan: [String: Any]) async -> String? {
        guard let hex = plan["unsigned_intent_hex"] as? String,
              let result = try? await NativeCore.shared.call(["op": "trade_funding", "intent_hex": hex]),
              let list = result["funding"] as? [[String: Any]], !list.isEmpty, list.count <= 64 else { return nil }
        let record: [String: Any] = ["funding": list,
                                     "valid_from": (result["valid_from"] as? NSNumber)?.uint64Value ?? 0,
                                     "valid_until": (result["valid_until"] as? NSNumber)?.uint64Value ?? 0]
        guard let data = try? JSONSerialization.data(withJSONObject: record, options: .sortedKeys) else { return nil }
        return String(data: data, encoding: .utf8)
    }
    /// The roots of this token that the wallet already held when the order was signed (for Method 2).
    static func priorRoots(asset: String, owner: String, items: [NativeItem]) -> String? {
        let roots = items.filter { $0.type == "token" && $0.asset == asset && $0.text("owner") == owner }.map { $0.text("root") }
        guard roots.count <= 200, let data = try? JSONSerialization.data(withJSONObject: roots) else { return nil }
        return String(data: data, encoding: .utf8)
    }
    /// Every unit of this token this wallet holds in its verified holdings, staked (locked) outputs included.
    static func heldUnits(asset: String, owner: String, items: [NativeItem]) -> UInt64? {
        var total: UInt64 = 0
        for item in items where item.type == "token" && item.asset == asset && item.text("owner") == owner {
            guard let units = UInt64(item.text("units")) else { return nil }
            let (sum, overflow) = total.addingReportingOverflow(units)
            if overflow { return nil }
            total = sum
        }
        return total
    }
    /// The extra history fields for a trade being signed now.
    static func signingFields(request: [String: Any], plan: [String: Any], owner: String, items: [NativeItem]) async -> [String: String] {
        guard request["action"] as? String == "trade", let asset = request["asset_id"] as? String else { return [:] }
        var out: [String: String] = [:]
        // Build 101/298: a sell keeps its funding too, so its exact NOID payout can be found and proven later.
        if let f = await funding(plan: plan) { out["swap_funding"] = f }
        if request["buy"] as? Bool == true, let p = priorRoots(asset: asset, owner: owner, items: items) { out["swap_prior_roots"] = p }
        if request["buy"] as? Bool == true, let total = heldUnits(asset: asset, owner: owner, items: items) { out["swap_prior_units"] = String(total) }
        return out
    }

    // MARK: Afterwards

    @MainActor private static var running = false
    /// Roots already looked up, so the explorer is asked about each output at most once per app run.
    @MainActor private static var asked: Set<String> = []

    /// Called when the verified holdings change. Looks at recent buys that have no verified amount yet.
    @MainActor static func check(root: String, owner: String, items: [NativeItem], names: [String: String], node: DeviceNode) async {
        guard !running else { return }
        running = true; defer { running = false }
        guard let rows = try? await LocalPaymentHistory.shared.load(root: root, owner: owner) else { return }
        let now = Date().timeIntervalSince1970
        await checkSells(root: root, owner: owner, rows: rows, now: now, node: node)
        await checkStakes(root: root, owner: owner, rows: rows, items: items, node: node)
        let open = rows.filter {
            $0["local_kind"] as? String == "Swap" && $0["swap_side"] as? String == "buy" && $0["swap_received_units"] == nil
                && (($0["timestamp"] as? Double).map { now - $0 < 30 * 86400 } ?? false)
                && !($0["local_status"] as? String ?? "").hasPrefix("Didn't go through")
        }
        for row in open {
            guard let id = row["txid"] as? String, let asset = row["swap_asset"] as? String else { continue }
            // Build 103/300 (website handoff 15 Dec: "(quoted)" stayed on a final trade signed before funding was kept).
            // Without the order's funding inputs, the execution must instead come within 120 blocks after the order's
            // own verified block, and pay this wallet new outputs of this token; its receipt is still checked here.
            var window = parseFunding(row["swap_funding"] as? String)
            if let window { SwapFundingIndex.remember(id: id, funding: window) }
            if window == nil { window = await orderWindow(id: id, node: node) }
            guard let funding = window else { continue }
            if let name = names[asset], row["swap_token_name"] == nil {
                try? await LocalPaymentHistory.shared.updateSwap(root: root, owner: owner, id: id, fields: ["swap_token_name": name])
            }
            let held = items.filter { $0.type == "token" && $0.asset == asset && $0.text("owner") == owner }
            guard !held.isEmpty, let openings = await openings(held) else { continue }
            if let found = await method1(owner: owner, asset: asset, funding: funding, openings: openings, node: node) {
                await save(root: root, owner: owner, id: id, units: found.units, txid: found.txid, height: found.height,
                           method: "receipt", status: "Completed · received in block \(found.height) · verified on this phone")
                try? saveProof(root: root, id: id, receiptHex: found.receiptHex, proof: found.proof)
                continue
            }
            if let units = await method2(row: row, rows: rows, asset: asset, owner: owner, openings: openings)
                ?? method2b(row: row, rows: rows, asset: asset, owner: owner, items: items, now: now) {
                await save(root: root, owner: owner, id: id, units: units, txid: nil, height: nil,
                           method: "balance", status: "Completed · from your verified balance")
            }
        }
    }

    /// Build 101/298 (owner 14 Dec: "I don't want about, I want exact"). A sell's NOID payout, proven from a receipt:
    /// the explorer lists this address's recent incoming transactions (an untrusted pointer only); each candidate's
    /// receipt is checked against this phone's verified chain, must spend every funding input of the order inside its
    /// window, and `receipt_paid_to` adds up exactly what it paid this address. Nothing found: the row says
    /// "Not yet verified", never an estimate.
    @MainActor private static var paidChecked: Set<String> = []
    @MainActor static func checkSells(root: String, owner: String, rows: [[String: Any]], now: Double, node: DeviceNode) async {
        let sells = rows.filter {
            $0["local_kind"] as? String == "Swap" && $0["swap_side"] as? String == "sell" && $0["swap_received_noid"] == nil
                && $0["swap_funding"] is String && (($0["timestamp"] as? Double).map { now - $0 < 3 * 86400 } ?? false)
                && !($0["local_status"] as? String ?? "").hasPrefix("Didn't go through")
        }
        guard !sells.isEmpty, let answer = try? await ExplorerClient.shared.address(owner, maxAge: 0),
              let activity = answer["activity"] as? [String: Any], let list = activity["transactions"] as? [[String: Any]] else { return }
        let orders = Set(rows.compactMap { $0["txid"] as? String })
        let incoming: [(String, UInt64)] = list.prefix(50).compactMap { tx in
            guard let txid = tx["txid"] as? String, txid.count == 64, txid.allSatisfy(\.isHexDigit), !orders.contains(txid),
                  (UInt64(tx["address_received_micronoid"] as? String ?? "") ?? 0) > 0,
                  let height = (tx["height"] as? NSNumber)?.uint64Value else { return nil }
            return (txid, height)
        }
        var checked: [String: (paid: String, height: UInt64, inputs: [[String: Any]], hex: String)] = [:]
        for row in sells {
            guard let id = row["txid"] as? String, let funding = parseFunding(row["swap_funding"] as? String) else { continue }
            for (txid, height) in incoming.prefix(12) where height >= funding.validFrom && height <= funding.validUntil {
                if checked[txid] == nil {
                    guard !paidChecked.contains(txid) else { continue }
                    // Not settled on this phone yet: try again next time. A receipt that answers but doesn't fit: never again this run.
                    guard let settled = try? await node.fetchSettlement(transactionID: txid), settled.1 != nil, let hex = settled.2 else { continue }
                    guard let result = try? await NativeCore.shared.call(["op": "receipt_paid_to", "receipt_hex": hex, "owner": owner]),
                          result["txid"] as? String == txid, let paid = result["micronoid"] as? String,
                          let inputs = result["tx_inputs"] as? [[String: Any]], let at = (result["height"] as? NSNumber)?.uint64Value
                    else { paidChecked.insert(txid); continue }
                    checked[txid] = (paid, at, inputs, hex)
                }
                guard let found = checked[txid], (UInt64(found.paid) ?? 0) > 0,
                      isExecution(of: funding, inputs: found.inputs, height: found.height) else { continue }
                try? await LocalPaymentHistory.shared.updateSwap(root: root, owner: owner, id: id, fields: [
                    "swap_received_noid": found.paid, "swap_received_txid": txid,
                    "swap_received_height": String(found.height), "swap_received_method": "receipt"])
                try? await LocalPaymentHistory.shared.verifiedStatus(root: root, id: id,
                    status: "Completed · paid in block \(found.height) · verified on this phone")
                try? saveProof(root: root, id: id, receiptHex: found.hex,
                               proof: ["v": 1, "kind": "noid_payout", "owner": owner, "micronoid": found.paid])
                break
            }
        }
    }

    /// Build 103/300 (owner 15 Dec: stakes showed no amount or unlock block). A stake whose row lacks them gets them from
    /// its own receipt, verified against this phone's chain: the outputs of that transaction that pay this wallet the
    /// staked token with an unlock block (`trade_received` over the wallet's own openings). Exact; nothing is guessed.
    @MainActor private static var stakesChecked: Set<String> = []
    @MainActor static func checkStakes(root: String, owner: String, rows: [[String: Any]], items: [NativeItem], node: DeviceNode) async {
        // A token sent to this same wallet may have been a stake: its receipt says (locked outputs), and only then is it named one.
        for row in rows where row["stake_unlock"] == nil && (row["local_kind"] as? String == "Stake"
            || (row["local_kind"] as? String == "Token sent" && row["recipient"] as? String == owner)) {
            guard let id = row["txid"] as? String, !stakesChecked.contains(id),
                  let asset = (row["stake_asset"] as? String) ?? (row["asset_id"] as? String) else { continue }
            let held = items.filter { $0.type == "token" && $0.asset == asset && $0.text("owner") == owner }
            guard !held.isEmpty, let openings = await openings(held),
                  let settled = try? await node.fetchSettlement(transactionID: id), settled.1 != nil, let hex = settled.2,
                  let outputs = try? await NativeCore.shared.call(["op": "receipt_outputs", "receipt_hex": hex]),
                  outputs["txid"] as? String == id, let roots = outputs["tx_output_roots"] as? [String] else { continue }
            stakesChecked.insert(id)
            guard let result = try? await NativeCore.shared.call(["op": "trade_received", "owner": owner, "asset_id": asset,
                                                                    "tx_output_roots": roots, "openings": Array(openings.values)]),
                  let list = result["outputs"] as? [[String: Any]] else { continue }
            var units: UInt64 = 0, unlock: UInt64 = 0
            for output in list {
                guard let height = (output["unlock_height"] as? NSNumber)?.uint64Value ?? UInt64(output["unlock_height"] as? String ?? ""),
                      height > 0, let value = UInt64(output["units"] as? String ?? "") else { continue }
                units &+= value; unlock = max(unlock, height)
            }
            guard units > 0, unlock > 0 else { continue }
            try? await LocalPaymentHistory.shared.record(root: root, owner: owner, id: id, kind: "Stake", assetID: asset,
                status: row["local_status"] as? String ?? "Final on chain",
                extra: ["stake_asset": asset, "stake_units": String(units), "stake_unlock": String(unlock)])
        }
    }

    @MainActor static func orderWindow(id: String, node: DeviceNode) async -> Funding? {
        guard let settled = try? await node.fetchSettlement(transactionID: id), settled.1 != nil, let hex = settled.2,
              let outputs = try? await NativeCore.shared.call(["op": "receipt_outputs", "receipt_hex": hex]),
              outputs["txid"] as? String == id, let height = (outputs["height"] as? NSNumber)?.uint64Value else { return nil }
        return Funding(inputs: [], validFrom: height, validUntil: height + 120)
    }
    struct Funding { let inputs: Set<String>; let validFrom: UInt64; let validUntil: UInt64 }
    static func parseFunding(_ text: String?) -> Funding? {
        guard let text, let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = object["funding"] as? [[String: Any]], !list.isEmpty else { return nil }
        var inputs = Set<String>()
        for item in list {
            guard let slot = (item["slot_index"] as? NSNumber)?.uint32Value, let creation = item["creation_id"] as? String,
                  UInt64(creation) != nil else { return nil }
            inputs.insert("\(slot):\(creation)")
        }
        return Funding(inputs: inputs, validFrom: (object["valid_from"] as? NSNumber)?.uint64Value ?? 0,
                       validUntil: (object["valid_until"] as? NSNumber)?.uint64Value ?? .max)
    }
    /// Openings rebuilt from the verified holdings: [root: opening_hex].
    static func openings(_ held: [NativeItem]) async -> [String: String]? {
        let items: [[String: String]] = held.map { ["asset_id": $0.asset, "owner": $0.text("owner"), "units": $0.text("units"),
                                                    "unlock_height": $0.text("unlock_height").isEmpty ? "0" : $0.text("unlock_height")] }
        guard let result = try? await NativeCore.shared.call(["op": "token_openings", "items": items]),
              let list = result["openings"] as? [[String: Any]] else { return nil }
        var out: [String: String] = [:]
        for entry in list { if let root = entry["root"] as? String, let hex = entry["opening_hex"] as? String { out[root] = hex } }
        return out
    }
    /// The receipt's own transaction must spend every funding input of the order, inside its validity window.
    static func isExecution(of funding: Funding, inputs: [[String: Any]], height: UInt64) -> Bool {
        let spent = Set(inputs.compactMap { item -> String? in
            guard let slot = (item["slot_index"] as? NSNumber)?.uint32Value, let creation = item["creation_id"] as? String else { return nil }
            return "\(slot):\(creation)"
        })
        return funding.inputs.isSubset(of: spent) && height >= funding.validFrom && height <= funding.validUntil
    }

    struct Found { let units: String; let txid: String; let height: UInt64; let receiptHex: String; let proof: [String: Any] }
    @MainActor static func method1(owner: String, asset: String, funding: Funding, openings: [String: String], node: DeviceNode) async -> Found? {
        var tried = Set<String>()
        for root in openings.keys.sorted() where !asked.contains(root) {
            guard let url = URL(string: "https://parano1dworld.com/api/explorer/output/" + root), !ParanoidNetwork.blocked(url) else { return nil }
            asked.insert(root)
            for txid in await candidates(url: url, root: root) where !tried.contains(txid) {
                tried.insert(txid)
                // The receipt is checked against this phone's own verified chain before anything is read from it.
                guard let settled = try? await node.fetchSettlement(transactionID: txid), settled.1 != nil, let hex = settled.2,
                      let outputs = try? await NativeCore.shared.call(["op": "receipt_outputs", "receipt_hex": hex]),
                      outputs["txid"] as? String == txid, let roots = outputs["tx_output_roots"] as? [String],
                      let inputs = outputs["tx_inputs"] as? [[String: Any]], let height = (outputs["height"] as? NSNumber)?.uint64Value,
                      isExecution(of: funding, inputs: inputs, height: height) else { continue }
                let request: [String: Any] = ["op": "trade_received", "owner": owner, "asset_id": asset,
                                              "tx_output_roots": roots, "openings": Array(openings.values)]
                guard let result = try? await NativeCore.shared.call(request), let units = result["units"] as? String,
                      let value = UInt64(units), value > 0, let proof = result["proof"] as? [String: Any] else { continue }
                return Found(units: units, txid: txid, height: height, receiptHex: hex, proof: proof)
            }
        }
        return nil
    }
    /// The explorer's answer is only a pointer: whatever it says is checked from the receipt itself.
    static func candidates(url: URL, root: String) async -> [String] {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.httpShouldHandleCookies = false
        guard let (data, response) = try? await URLSession(configuration: .ephemeral).data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200, data.count < 64 * 1024,
              let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any], body["root"] as? String == root else { return [] }
        var list: [String] = []
        if let txid = body["txid"] as? String { list.append(txid) }
        for match in body["matches"] as? [[String: Any]] ?? [] { if let txid = match["txid"] as? String { list.append(txid) } }
        var seen = Set<String>(), unique: [String] = []
        for txid in list where txid.count == 64 && txid.allSatisfy(\.isHexDigit) && !seen.contains(txid) { seen.insert(txid); unique.append(txid) }
        return Array(unique.prefix(8))
    }
    /// Method 2: new outputs of this token since signing, only if no other row could have brought this token in.
    static func method2(row: [String: Any], rows: [[String: Any]], asset: String, owner: String, openings: [String: String]) async -> String? {
        guard let text = row["swap_prior_roots"] as? String, let data = text.data(using: .utf8),
              let prior = try? JSONSerialization.jsonObject(with: data) as? [String], let id = row["txid"] as? String,
              let at = row["timestamp"] as? Double else { return nil }
        // Another trade or transfer of this token since this order makes the difference ambiguous: show no amount.
        let others = rows.contains { other in
            other["txid"] as? String != id && (other["timestamp"] as? Double ?? 0) >= at - 60
                && ((other["swap_asset"] as? String) == asset || (other["asset_id"] as? String) == asset)
        }
        guard !others else { return nil }
        let fresh = openings.keys.filter { !prior.contains($0) }
        guard !fresh.isEmpty else { return nil }
        let request: [String: Any] = ["op": "trade_received", "owner": owner, "asset_id": asset,
                                      "tx_output_roots": fresh.sorted(), "openings": fresh.sorted().compactMap { openings[$0] }]
        guard let result = try? await NativeCore.shared.call(request), let units = result["units"] as? String,
              let value = UInt64(units), value > 0 else { return nil }
        return units
    }

    /// Method 2b (build 109; owner 16 Dec: the quote stayed after a buy whose tokens were then staked). Staking moves
    /// outputs, so Method 2's "new outputs" can't tell the trade apart; the token's total can. Received = held now − held
    /// at signing + what this wallet sent of it since. Stakes don't change the total. Any other row of this token since the
    /// order (another buy, a receive, a send with no recorded quantity) makes it ambiguous: no amount. Only once the
    /// order's window has passed (2 hours), and only a positive amount.
    static func method2b(row: [String: Any], rows: [[String: Any]], asset: String, owner: String, items: [NativeItem], now: Double) -> String? {
        guard let prior = (row["swap_prior_units"] as? String).flatMap({ UInt64($0) }), let id = row["txid"] as? String,
              let at = row["timestamp"] as? Double, now - at > 7_200,
              let held = heldUnits(asset: asset, owner: owner, items: items) else { return nil }
        var sent: UInt64 = 0
        for other in rows where other["txid"] as? String != id && (other["timestamp"] as? Double ?? 0) >= at - 60
            && ((other["swap_asset"] as? String) == asset || (other["asset_id"] as? String) == asset
                || (other["stake_asset"] as? String) == asset) {
            if other["local_kind"] as? String == "Stake" { continue }
            guard other["local_kind"] as? String == "Token sent", other["recipient"] as? String != owner,
                  let units = (other["local_amount"] as? String).flatMap({ UInt64($0) }) else { return nil }
            sent &+= units
        }
        let (now_total, overflow) = held.addingReportingOverflow(sent)
        guard !overflow, now_total > prior else { return nil }
        return String(now_total - prior)
    }

    @MainActor private static func save(root: String, owner: String, id: String, units: String, txid: String?, height: UInt64?, method: String, status: String) async {
        var fields = ["swap_received_units": units, "swap_received_method": method]
        if let txid { fields["swap_received_txid"] = txid }
        if let height { fields["swap_received_height"] = String(height) }
        try? await LocalPaymentHistory.shared.updateSwap(root: root, owner: owner, id: id, fields: fields)
        try? await LocalPaymentHistory.shared.verifiedStatus(root: root, id: id, status: status)
    }

    // MARK: Proof

    /// "Export proof": the receipt and the openings, no keys. Kept with the wallet's protected payment files.
    static func proofURL(root: String, id: String) throws -> URL {
        try PaymentStorage.directory(root: root).appendingPathComponent("trade-proof-" + id + ".json")
    }
    static func saveProof(root: String, id: String, receiptHex: String, proof: [String: Any]) throws {
        var document = proof
        document["receipt_hex"] = receiptHex
        document["order"] = id
        document["about"] = "Parano1d trade proof: check with trade_received_check {proof, receipt_hex}, and the receipt against your own node."
        let data = try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys, .prettyPrinted])
        try data.write(to: try proofURL(root: root, id: id), options: [.atomic, .completeFileProtection])
    }
    /// A copy to share, under a plain name, outside the protected folder only for the share sheet.
    static func exportCopy(root: String, id: String) -> URL? {
        guard let source = try? proofURL(root: root, id: id), let data = try? Data(contentsOf: source) else { return nil }
        let target = FileManager.default.temporaryDirectory.appendingPathComponent("trade-proof-\(id.prefix(8)).json")
        try? FileManager.default.removeItem(at: target)
        return (try? data.write(to: target, options: .atomic)) != nil ? target : nil
    }
}

/// Build 130: each swap's own funding inputs ([slot, creation]), so an expired swap can be settled from its coins like
/// a payment (PaymentReconciliation.settleFromCoins). Display only; from this phone's own history rows.
enum SwapFundingIndex {
    static let key = "swap.fundingInputs.v1"
    static func all() -> [String: [[UInt64]]] {
        guard let raw = UserDefaults.standard.dictionary(forKey: key) as? [String: [[NSNumber]]] else { return [:] }
        return raw.mapValues { $0.map { $0.map(\.uint64Value) } }
    }
    static func pairs(_ funding: TradeReceived.Funding) -> [[UInt64]] {
        funding.inputs.sorted().compactMap { text in
            let parts = text.split(separator: ":")
            guard parts.count == 2, let slot = UInt64(parts[0]), slot <= UInt64(UInt32.max), let creation = UInt64(parts[1]) else { return nil }
            return [slot, creation]
        }
    }
    static func remember(id: String, funding: TradeReceived.Funding) {
        let list = pairs(funding)
        guard id.count == 64, !list.isEmpty, list.count == funding.inputs.count else { return }
        var raw = UserDefaults.standard.dictionary(forKey: key) ?? [:]
        guard raw[id] == nil else { return }
        if raw.count >= 300, let oldest = raw.keys.sorted().first { raw[oldest] = nil }
        raw[id] = list.map { $0.map { NSNumber(value: $0) } }
        UserDefaults.standard.set(raw, forKey: key)
    }
}
