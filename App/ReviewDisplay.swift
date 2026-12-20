import Foundation

enum ReviewDisplay {
    /// Every field of a checked review that can be shown, in the order shown.
    static let reviewKeys=["seller","ask_micronoid","listing_expiry_height","asset_id","collection_id","serial","last_serial","noid_debit_micronoid","noid_credit_micronoid","fee_micronoid","fee_limit_micronoid","reserve_deposit_micronoid","initial_buy_cost_micronoid","redemption_micronoid","quoted_output","minimum_output","valid_until"]
    /// Build 98/295: the lines kept in view on a review. Everything else sits under Technical details.
    static func keyLines(action:String,stake:Bool)->Set<String> {
        if stake {return ["fee_micronoid"]}
        switch action {
        case "trade": return ["gross_input","quoted_output","minimum_output","fee_micronoid"]
        case "transfer_token": return ["recipient","units","fee_micronoid"]
        case "transfer_nft": return ["recipient","serial","fee_micronoid"]
        case "burn_nft": return ["collection_id","serial","fee_micronoid"]
        case "buy_nft","list_nft": return ["serial","seller","ask_micronoid","noid_debit_micronoid","fee_micronoid"]
        default: return ["noid_debit_micronoid","fee_micronoid"]
        }
    }
    static func requestValue(_ value:Any,key:String,action:String)->String {
        if key=="units",action=="transfer_token",let raw=value as? String,
           let quantity=Amounts.format(raw) {
            return "\(quantity) tokens (\(raw) base units)"
        }
        return String(describing:value)
    }
    /// Trades: the side decides whether amounts are NOID or tokens.
    static func requestValue(_ value:Any,key:String,action:String,buy:Bool?)->String {
        guard action=="trade",let buy else {return requestValue(value,key:key,action:action)}
        switch key {
        case "buy": return buy ? "Buy with NOID" : "Sell for NOID"
        case "gross_input":
            guard let raw=value as? String,let quantity=Amounts.format(raw) else {break}
            return buy ? quantity+" NOID" : "\(quantity) tokens (\(raw) base units)"
        case "minimum_output":
            guard let raw=value as? String,let quantity=Amounts.format(raw) else {break}
            return buy ? "\(quantity) tokens (\(raw) base units)" : quantity+" NOID"
        case "valid_until":
            return "block "+String(describing:value)
        case "slippage_bps":
            guard let bps=(value as? NSNumber)?.intValue ?? (value as? Int) else {break}
            return String(format:"%g%%",Double(bps)/100)
        default: break
        }
        return requestValue(value,key:key,action:action)
    }
    static func value(_ value:Any,key:String,buy:Bool?)->String {
        if let buy,["quoted_output","minimum_output"].contains(key),let raw=value as? String,let quantity=Amounts.format(raw) {
            return buy ? "\(quantity) tokens (\(raw) base units)" : quantity+" NOID"
        }
        return self.value(value,key:key)
    }
    static func title(_ key:String)->String {
        let titles=["seller":"Seller","ask_micronoid":"NFT price","listing_expiry_height":"Listing expiry block","noid_debit_micronoid":"NOID debit","noid_credit_micronoid":"NOID credit","fee_micronoid":"Network fee","fee_limit_micronoid":"Maximum fee","reserve_deposit_micronoid":"Reserve deposit","initial_buy_cost_micronoid":"Initial purchase cost","redemption_micronoid":"Redemption","asset_id":"Asset","collection_id":"Collection","serial":"NFT serial","last_serial":"Last NFT serial","valid_until":"Valid through block","quoted_output":"Quoted output (base units)","minimum_output":"Minimum output (base units)"]
        return titles[key] ?? key.replacingOccurrences(of:"_",with:" ").capitalized
    }
    static func value(_ value:Any,key:String)->String {
        // Canonical SDK money fields are decimal strings, never floating point.
        if key.hasSuffix("_micronoid"),let raw=value as? String,let amount=Amounts.format(raw){return amount+" NOID"}
        return String(describing:value)
    }
}

/// Build 101/298 (owner's recording 14 Dec: a stake stopped at "Native State is behind the verified parent" with only a
/// Retry button). The chain had moved on and this phone's token data was still catching up. The review now waits for
/// it, a few seconds at a time, asking the node to catch up again each time, and only then plans the exact terms on
/// that same verified block. Nothing is planned or signed on older data.
enum NativeCatchUp {
    /// Build 101/298 (owner 14 Dec: "I don't want to have to keep clicking try again on stake or trade… fast and smooth").
    /// Passing states that clear by themselves: token data catching up, a new block arriving mid-check, a busy peer, or
    /// the node finishing its routine check. The review keeps working through them for up to 2 minutes; a real refusal
    /// (wrong terms, low balance, a rule) still stops at once.
    static let passing = ["Native State is behind", "Token data is catching up", "not the device's verified tip",
                          "Peers cannot supply", "proof-source", "still checking the chain", "Funding State changed",
                          "Installed State is not at the accepted", "timed out", "network connection was lost", "Couldn't check the latest block"]
    static func behind(_ error: Error) -> Bool {
        let text = error.localizedDescription + " " + String(describing: error)
        return passing.contains { text.contains($0) }
    }
    static func message(_ error: Error) -> String {
        let text = error.localizedDescription
        if let range = text.range(of: "Token data is catching up: ") { return L10n.t("Token data is catching up") + " · " + String(text[range.upperBound...].prefix(40)) }
        return L10n.t("Waiting for the latest block…")
    }
    @MainActor static func prepare(node: DeviceNode, chain: String, parent: String, status: (String?) -> Void,
                                   plan: (String) async throws -> [String: Any]) async throws -> (String, [String: Any]) {
        var parent = parent
        let deadline = Date().addingTimeInterval(120)
        var attempt = 0
        while true {
            do {
                let result = try await plan(parent)
                if attempt > 0 { status(nil) }
                return (parent, result)
            } catch where behind(error) && Date() < deadline && !Task.isCancelled {
                attempt += 1
                status(message(error))
                try await Task.sleep(nanoseconds: UInt64(min(2 + attempt, 6)) * 1_000_000_000)
                // A fresh verified block (and a fresh token-data catch-up) each time; a passing failure here just loops.
                if let verified = try? await node.paymentOperation(["op": "verify_parent", "expected_chain": chain, "native": true]),
                   verified["chain_id"] as? String == chain, let fresh = verified["verified_parent_hash"] as? String {
                    parent = fresh
                }
            }
        }
    }
    /// Build 101/298 (owner 14 Dec: "It needs to be much faster like a send… instant, and so does dex"). Like a send, a
    /// token action plans straight from the block this phone verified in the last 45 s (the node re-checks about every
    /// 30 s while the app is open), when its token data is at that same block. No extra network round first. The
    /// planner still checks its data is at that block, and the network still refuses anything already spent.
    static let recentWindow: TimeInterval = 45
    @MainActor static func recentParent(node: DeviceNode, native: Bool) -> String? {
        guard let hash = node.verifiedHash, let at = node.chainSyncedAt, Date().timeIntervalSince(at) < recentWindow,
              !PrivacyLevel.peerWallet else { return nil }
        if native { guard node.nativeStateHash == hash else { return nil } }
        return hash
    }
    /// The first block check too: a passing failure is retried instead of shown.
    @MainActor static func verifiedParent(node: DeviceNode, chain: String, native: Bool, status: (String?) -> Void) async throws -> String {
        if let recent = recentParent(node: node, native: native) { return recent }
        let deadline = Date().addingTimeInterval(120)
        var attempt = 0
        while true {
            do {
                let verified = try await node.paymentOperation(["op": "verify_parent", "expected_chain": chain, "native": native])
                guard verified["chain_id"] as? String == chain, let parent = verified["verified_parent_hash"] as? String else {
                    throw AppFailure("Couldn't check the latest block. Try again in a moment.")
                }
                if attempt > 0 { status(nil) }
                return parent
            } catch where behind(error) && Date() < deadline && !Task.isCancelled {
                attempt += 1
                status(message(error))
                try await Task.sleep(nanoseconds: UInt64(min(2 + attempt, 6)) * 1_000_000_000)
            }
        }
    }
}
