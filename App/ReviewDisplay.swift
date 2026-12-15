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
