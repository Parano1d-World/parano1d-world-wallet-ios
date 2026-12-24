import Foundation

/// Display-only public summaries. Never supplies signing inputs or settlement authority.
actor LocalPaymentHistory {
    static let shared=LocalPaymentHistory()
    static let changed=Notification.Name("LocalPaymentHistoryChanged")
    /// Preserve the first independently verified wallet balance seen after a
    /// verified send. The block label makes clear when this balance was measured.
    func recordBalanceAtVerification(root:String,owner:String,id:String,transactionHeight:UInt64,balanceHeight:UInt64,micronoid:String) throws {
        guard balanceHeight>=transactionHeight,UInt64(micronoid) != nil,AddressValidator.valid(owner),
              id.count==64,Data(hex:id)?.count==32 else {return}
        let file=try PaymentStorage.directory(root:root).appendingPathComponent("display-"+id+".json")
        guard let bytes=try? Data(contentsOf:file),bytes.count<16384,
              var row=try? JSONSerialization.jsonObject(with:bytes) as? [String:Any],
              row["txid"] as? String == id,row["owner"] as? String == owner,
              row["chain_id"] as? String == (try DisplaySnapshotStore.chainID()),
              row["verified_balance_micronoid"] == nil else {return}
        row["verified_balance_micronoid"]=micronoid
        row["verified_balance_height"]=String(balanceHeight)
        let encoded=try JSONSerialization.data(withJSONObject:row,options:.sortedKeys)
        try encoded.write(to:file,options:[.atomic,.completeFileProtection])
        NotificationCenter.default.post(name:Self.changed,object:nil)
    }
    /// Update an existing local send only; a receipt for an unrelated payment
    /// must not create a wallet history row or change its recipient/amount.
    /// Statuses the phone itself verified: a checked receipt, the block it landed in, or the payment's
    /// own coins at a verified block, spent or still there. These replace the journal's generic wording.
    static func settledOnPhone(_ status:String) -> Bool {
        ["Finalized · verified","In block ","Completed · ","Didn't go through · "].contains { status.hasPrefix($0) }
    }
    func verifiedStatus(root:String,id:String,status:String) throws {
        guard id.count==64,Data(hex:id)?.count==32 else {throw AppFailure("Invalid payment identity.")}
        let file=try PaymentStorage.directory(root:root).appendingPathComponent("display-"+id+".json")
        guard let bytes=try? Data(contentsOf:file),bytes.count<16384,
              var row=try? JSONSerialization.jsonObject(with:bytes) as? [String:Any],
              row["txid"] as? String == id,row["chain_id"] as? String == (try DisplaySnapshotStore.chainID()),
              (row["owner"] as? String).map(AddressValidator.valid) == true else { return }
        // Unchanged: no write and no change notice (screens reload on that notice).
        guard row["local_status"] as? String != status else { return }
        row["local_status"]=status
        let encoded=try JSONSerialization.data(withJSONObject:row,options:.sortedKeys)
        try encoded.write(to:file,options:[.atomic,.completeFileProtection])
        NotificationCenter.default.post(name:Self.changed,object:nil)
    }
    /// Swap receipts (owner 8 Dec): buy or sell, the NOID side and the token side as this phone quoted them, and the
    /// website that asked, kept with the row in this wallet's protected history file.
    static let swapKeys=["swap_side","swap_noid_micronoid","swap_token_units","site_origin","swap_asset","swap_gross_input","swap_slippage_bps"]+TradeReceived.keys
    /// Build 94/292: what a buy actually delivered, once verified on this phone (TradeReceived). Only these fields change.
    func updateSwap(root:String,owner:String,id:String,fields:[String:String]) throws {
        guard id.count==64,Data(hex:id)?.count==32 else {throw AppFailure("Invalid payment identity.")}
        let file=try PaymentStorage.directory(root:root).appendingPathComponent("display-"+id+".json")
        guard let bytes=try? Data(contentsOf:file),bytes.count<16384,
              var row=try? JSONSerialization.jsonObject(with:bytes) as? [String:Any],
              row["txid"] as? String == id,row["owner"] as? String == owner,
              row["chain_id"] as? String == (try DisplaySnapshotStore.chainID()) else { return }
        var changed=false
        for (key,value) in fields where TradeReceived.keys.contains(key) && row[key] as? String != value {row[key]=value;changed=true}
        guard changed else {return}
        let encoded=try JSONSerialization.data(withJSONObject:row,options:.sortedKeys)
        guard encoded.count<16384 else{throw AppFailure("History summary too large.")}
        try encoded.write(to:file,options:[.atomic,.completeFileProtection])
        NotificationCenter.default.post(name:Self.changed,object:nil)
    }
    func record(root:String,owner:String,id:String,kind:String,amount:String?=nil,recipient:String?=nil,assetID:String?=nil,collectionID:String?=nil,serial:String?=nil,status:String,extra:[String:String]=[:]) throws {
        guard id.count==64,Data(hex:id)?.count==32,AddressValidator.valid(owner) else{throw AppFailure("Invalid history identity.")}
        let directory=try PaymentStorage.directory(root:root)
        let file=directory.appendingPathComponent("display-"+id+".json")
        var row:[String:Any]=["txid":id,"owner":owner,"chain_id":try DisplaySnapshotStore.chainID(),"local_kind":kind,"local_status":status,"timestamp":Date().timeIntervalSince1970]
        if let bytes=try? Data(contentsOf:file),bytes.count<16384,let old=try? JSONSerialization.jsonObject(with:bytes) as? [String:Any] {
            row["timestamp"]=old["timestamp"]
            row["local_amount"]=old["local_amount"]
            row["recipient"]=old["recipient"]
            row["asset_id"]=old["asset_id"]
            row["collection_id"]=old["collection_id"]
            row["serial"]=old["serial"]
            row["verified_balance_micronoid"]=old["verified_balance_micronoid"]
            row["verified_balance_height"]=old["verified_balance_height"]
            for key in Self.swapKeys {row[key]=old[key]}
        }
        for (key,value) in extra where Self.swapKeys.contains(key) {row[key]=value}
        if let amount {row["local_amount"]=amount}
        if let recipient {row["recipient"]=recipient}
        if let assetID,assetID.count==64,Data(hex:assetID)?.count==32 {row["asset_id"]=assetID}
        if let collectionID,collectionID.count==64,Data(hex:collectionID)?.count==32 {row["collection_id"]=collectionID}
        if let serial,UInt64(serial) != nil {row["serial"]=serial}
        let bytes=try JSONSerialization.data(withJSONObject:row,options:.sortedKeys)
        guard bytes.count<16384 else{throw AppFailure("History summary too large.")}
        try bytes.write(to:file,options:[.atomic,.completeFileProtection])
        NotificationCenter.default.post(name:Self.changed,object:nil)
    }
    func load(root:String,owner:String) async throws -> [[String:Any]] {
        let directory=try PaymentStorage.directory(root:root)
        let chain=try DisplaySnapshotStore.chainID()
        let files=try FileManager.default.contentsOfDirectory(at:directory,includingPropertiesForKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey,.contentModificationDateKey])
        var rows:[String:[String:Any]]=[:]
        let selected=files.filter{$0.lastPathComponent.hasPrefix("display-") || $0.lastPathComponent=="pending.json" || $0.lastPathComponent.hasPrefix("settled-") || $0.lastPathComponent.hasPrefix("expired-")}
        guard selected.count<=5000 else{throw AppFailure("Local history exceeded its display limit.")}
        var inspected = 0
        for file in selected {
            // (seen in testing: this phone's own sends showed as bare "NOID sent" rows): the payment ledger
            // replaces its files while payments settle. A file that vanishes between the listing and the read used to
            // fail the whole load, so every local row disappeared. Such a file is now skipped; the rest still load.
            guard let values=try? file.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey,.contentModificationDateKey]),
                  values.isRegularFile==true,values.isSymbolicLink != true,(values.fileSize ?? Int.max)<=3*1024*1024,
                  let bytes=try? Data(contentsOf:file) else{continue}
            guard let raw=try? JSONSerialization.jsonObject(with:bytes) as? [String:Any],raw["owner"] as? String==owner,raw["chain_id"] as? String==chain,
                  let id=raw["txid"] as? String,id.count==64,Data(hex:id)?.count==32 else{continue}
            var row=rows[id] ?? ["txid":id,"owner":owner]
            // Build 103/300 (owner 15 Dec: a stake showed as "Native asset operation"): the payment ledger's own files only
            // fill what the display record hasn't set, whichever file is read first.
            for key in ["local_kind","local_amount","recipient","owner","asset_id","collection_id","serial"] where row[key] == nil { if let value=raw[key] { row[key]=value } }
            if let request=raw["local_native_request"] as? [String:Any] {row["journal_request"]=request}
            if file.lastPathComponent.hasPrefix("display-") {
                for key in ["local_kind","local_amount","recipient","owner","asset_id","collection_id","serial","timestamp","verified_balance_micronoid","verified_balance_height"]+Self.swapKeys {if let value=raw[key] {row[key]=value}}
                if let displayStatus=raw["local_status"] as? String,
                   displayStatus.hasPrefix("Included · awaiting") || Self.settledOnPhone(displayStatus) || row["local_status"] == nil {
                    row["local_status"]=displayStatus
                }
            } else {
                let state=raw["state"] as? String ?? "unknown"
                if state == "preparing" || state == "cancelled" {continue}
                let alreadyVerified=(row["local_status"] as? String).map(Self.settledOnPhone) == true
                if !alreadyVerified && (row["local_status"] == nil || state == "finalized" || state == "expired") {
                    row["local_status"]=state == "finalized" ? "Local record: previously finalized · reverify receipt" : state == "expired" ? "Authorization expired · prior settlement unknown" : "Authorized locally · settlement not verified"
                }
                if row["timestamp"] == nil {row["timestamp"]=values.contentModificationDate?.timeIntervalSince1970 ?? 0}
            }
            if row["local_amount"] == nil, inspected < 10, NativeCore.available,
               let intent = raw["intent_hex"] as? String, intent.utf8.count < 700_000 {
                inspected += 1
                if let result = try? await NativeCore.shared.call(["op":"payment_inspect","intent_hex":intent]),
                   let summary = HistoryRows.ordinaryTransfer(result,owner:owner,transactionID:id) {
                    for (key,value) in summary { row[key]=value }
                    var cached = row; cached["chain_id"]=chain
                    let destination = directory.appendingPathComponent("display-" + id + ".json")
                    if let encoded = try? JSONSerialization.data(withJSONObject:cached,options:.sortedKeys),encoded.count < 16384 {
                        try? encoded.write(to:destination,options:[.atomic,.completeFileProtection])
                    }
                }
            }
            rows[id]=row
        }
        return rows.values.map {HistoryRows.namedFromLedger($0)}.sorted{($0["timestamp"] as? Double ?? 0)>($1["timestamp"] as? Double ?? 0)}
    }
}

enum HistoryRows {
    /// Build 103/300 (owner 15 Dec: "Native asset operation makes no sense, it's a send or receive"): a token or NFT
    /// action known only from the payment ledger is named from its own request: a token or NFT send (to this same wallet
    /// too; its receipt later shows whether it was a stake) or a swap, with the quantity.
    static func namedFromLedger(_ input:[String:Any])->[String:Any] {
        var row=input
        let request=row.removeValue(forKey:"journal_request") as? [String:Any]
        // Build 109 (owner 16 Dec: "It knows how many were staked so show qty in tx history"): a stake row saved without its
        // quantity takes it from this phone's own signed request (a token transfer of exactly these units to this wallet).
        if let request,row["local_kind"] as? String == "Stake",row["stake_units"] == nil,
           request["action"] as? String == "transfer_token",
           let units=(request["units"] as? String) ?? (request["units"] as? NSNumber)?.stringValue,UInt64(units).map({$0>0}) == true,
           let to=request["recipient"] as? String,to == row["owner"] as? String {
            row["stake_units"]=units
            if row["stake_asset"] == nil,let asset=request["asset_id"] as? String {row["stake_asset"]=asset}
            return row
        }
        guard let request,row["local_kind"] as? String == "Native asset operation" || row["local_kind"] == nil else {return row}
        let action=request["action"] as? String ?? ""
        let units=(request["units"] as? String) ?? (request["units"] as? NSNumber)?.stringValue
        let asset=request["asset_id"] as? String
        switch action {
        case "transfer_token":
            row["local_kind"]="Token sent"
            if let units,UInt64(units) != nil {row["local_amount"]=units}
        case "transfer_nft": row["local_kind"]="NFT sent"
        case "burn_nft": row["local_kind"]="Name burned"
        case "trade":
            row["local_kind"]="Swap"
            if row["swap_side"] == nil {row["swap_side"]=(request["buy"] as? Bool) == true ? "buy" : "sell"}
            if row["swap_asset"] == nil,let asset {row["swap_asset"]=asset}
        default: break
        }
        if row["recipient"] == nil,let to=request["recipient"] as? String {row["recipient"]=to}
        if row["asset_id"] == nil,let asset {row["asset_id"]=asset}
        return row
    }
    /// Build 99/296 (owner 14 Dec, approved mockup): one-line rows. NOID in or out shows its amount on the right; a swap
    /// reads "50 NOID → 558.89 ONE" (the received side only once verified on this phone, "about" while pending).
    static func compact(_ row:[String:Any],hideAmounts:Bool=false)->(title:String,amount:String?,incoming:Bool) {
        if row["local_kind"] as? String == "Swap",let line=swapLine(row,hideAmounts:hideAmounts) {return (line,nil,false)}
        // Build 133: a block reward shows what was earned, like any deposit.
        if MiningRewards.isMining(row) {
            let amount=Amounts.format(row["address_received_micronoid"] as? String ?? "")
            return (L10n.t("Mining reward"),hideAmounts ? nil : amount.map {"+"+$0+" NOID"},true)
        }
        let text=summary(row,hideAmounts:hideAmounts)
        for (word,incoming) in [("Received ",true),("Sent ",false)] where text.hasPrefix(word) {
            let rest=String(text.dropFirst(word.count))
            if rest.hasSuffix(" NOID"),rest.first?.isNumber == true {
                // Build 105/302: a payout from the O1 Network Fund reads as what it is.
                if incoming,StakingRewards.isReward(row:row) {return (L10n.t("Staking reward"),"+"+rest,true)}
                // Build 137: a payout from a mining pool (named by its public label).
                if incoming,let pool=PayerLabels.pool(row) {return (L10n.f("Mining payout · %@",pool),"+"+rest,true)}
                return (L10n.t(String(word.dropLast())),(incoming ? "+" : "−")+rest,incoming)
            }
        }
        return (L10n.t(text),nil,false)
    }
    static func swapLine(_ row:[String:Any],hideAmounts:Bool=false)->String? {
        guard let side=row["swap_side"] as? String else {return nil}
        let name=row["swap_token_name"] as? String ?? TokenNames.name((row["swap_asset"] as? String) ?? (row["asset_id"] as? String)) ?? L10n.t("token")
        if hideAmounts {return side=="buy" ? "NOID → "+name : name+" → NOID"}
        let noid=Amounts.format(row["swap_noid_micronoid"] as? String ?? "")
        if side=="buy" {
            let paid=noid.map {$0+" NOID"} ?? "NOID"
            if let got=Amounts.format(row["swap_received_units"] as? String ?? "") {return paid+" → "+got+" "+name}
            // Build 101/298 (owner: "Quoted can be there but once we know the actual replace it instantly").
            if let quoted=Amounts.format(row["swap_token_units"] as? String ?? "") {return paid+" → "+L10n.f("%@ (quoted)",quoted+" "+name)}
            return paid+" → "+name
        }
        let sold=Amounts.format(row["swap_gross_input"] as? String ?? "").map {$0+" "+name} ?? name
        if let got=Amounts.format(row["swap_received_noid"] as? String ?? "") {return sold+" → "+got+" NOID"}
        return sold+" → "+(noid.map {L10n.f("%@ (quoted)",$0+" NOID")} ?? "NOID")
    }
    /// "Today", "Yesterday" or the date, for the history's day groups.
    static func dayLabel(_ row:[String:Any],now:Date=Date())->String {
        guard let stamp=(row["timestamp"] as? NSNumber)?.doubleValue else {return "Earlier"}
        let date=Date(timeIntervalSince1970:stamp),calendar=Calendar.current
        if calendar.isDate(date,inSameDayAs:now) {return "Today"}
        if let y=calendar.date(byAdding:.day,value:-1,to:now),calendar.isDate(date,inSameDayAs:y) {return "Yesterday"}
        return date.formatted(date:.abbreviated,time:.omitted)
    }
    static func merge(_ previous:[[String:Any]],_ current:[[String:Any]]) -> [[String:Any]] {
        var rows:[String:[String:Any]]=[:]
        for row in previous+current {
            guard let id=row["txid"] as? String,id.count==64,Data(hex:id)?.count==32 else{continue}
            var combined=rows[id] ?? [:]
            for (key,value) in row {combined[key]=value}
            rows[id]=combined
        }
        // Newest first, by ONE key per row so the order is the same every time (owner, 1 Dec: the list kept flashing
        // between orders). Rows from the index have block heights; this phone's own payments have the time it signed
        // them. A row with only a time gets an estimated height from the newest known block (30 s blocks), so an old
        // stuck payment sorts by its date instead of jumping to the top.
        let all=Array(rows.values)
        let newest=all.compactMap { ($0["height"] as? NSNumber)?.doubleValue }.max()
        let now=Date().timeIntervalSince1970
        func key(_ row:[String:Any]) -> Double {
            // Owner, 1 Dec: a pending transfer stays at the top until it confirms or fails, however old it is.
            if phase(row) == "Pending" { return (newest ?? now) + 2 + ((row["timestamp"] as? NSNumber)?.doubleValue ?? 0)/1e12 }
            if let height=(row["height"] as? NSNumber)?.doubleValue { return height }
            if let time=(row["timestamp"] as? NSNumber)?.doubleValue,time>0 {
                guard let newest else { return time }
                // Not in any block yet and recent: newer than everything confirmed, newest first among them.
                if now-time < 3600 { return newest + 1 + time/1e12 }
                return newest - max(0,now-time)/30
            }
            return .greatestFiniteMagnitude
        }
        return all.map { ($0,key($0)) }.sorted {
            if $0.1 != $1.1 { return $0.1 > $1.1 }
            return ($0.0["txid"] as? String ?? "") < ($1.0["txid"] as? String ?? "")
        }.map(\.0)
    }
    static func ordinaryTransfer(_ inspection:[String:Any],owner:String,transactionID:String)->[String:String]? {
        guard inspection["authorized"] as? Bool == true, inspection["owner"] as? String == owner,
              inspection["txid"] as? String == transactionID,
              let outputs=inspection["outputs"] as? [[String:Any]] else { return nil }
        var recipient:String?; var total:UInt64=0
        for output in outputs {
            guard let address=output["address"] as? String,AddressValidator.valid(address),
                  let raw=output["amount_micronoid"] as? String,let amount=UInt64(raw) else { return nil }
            if address == owner { continue }
            if let recipient,recipient != address { return nil }
            recipient=address
            let (sum,overflow)=total.addingReportingOverflow(amount);guard !overflow else{return nil};total=sum
        }
        guard let recipient,total>0 else{return nil}
        return ["local_kind":"NOID transfer","local_amount":String(total),"recipient":recipient]
    }
    /// "Pending" until this phone verifies the transfer one way or the other, "Failed" when its coins came back,
    /// nothing once it is done. Shown as a tag on the history row.
    /// the saved status in plain words, with the confirmation count while a payment is confirming. The saved
    /// text itself is unchanged (other parts of the app read it); only what is shown changes.
    static func displayStatus(_ status:String,confirmations:String?) -> String {
        if status.hasPrefix("Authorized locally") { return confirmations.map { "Confirming · "+$0 } ?? "Sent · waiting for its first block" }
        if status.hasPrefix("Included · awaiting") { return "Confirming · "+(confirmations ?? "in a block")+" · verified on this phone" }
        // Build 100/297 (owner 14 Dec, the stake stuck on "18 of 18"): past finality the transaction is final on chain;
        // the line says so, and that this phone's own receipt check (which settles the record) is still to come.
        if status.hasPrefix("In block "),let c=confirmations,c.hasPrefix("\(PendingLedger.finalityBlocks) of \(PendingLedger.finalityBlocks)") {
            return "Final on chain · this phone's own receipt check is still pending"
        }
        if status.hasPrefix("In block ") { return confirmations.map { "Confirming · "+$0+" · inside your verified balance" } ?? status }
        if status.hasPrefix("Finalized · verified") { return "Confirmed · verified on this phone" }
        if status.hasPrefix("Authorization expired") { return "Not confirmed in time · checking whether it went through" }
        if status.hasPrefix("Local record: previously finalized") { return "Confirmed earlier · use Verify payment receipt to check it again" }
        return status
    }
    static func phase(_ row:[String:Any]) -> String? {
        let status=row["local_status"] as? String ?? ""
        if status.hasPrefix("Didn't go through") { return "Failed" }
        if row["height"] == nil, !status.isEmpty, !LocalPaymentHistory.settledOnPhone(status), !status.hasPrefix("Authorization expired") { return "Pending" }
        return nil
    }
    static func summary(_ row:[String:Any],hideAmounts:Bool=false)->String {
        if row["local_kind"] as? String == "NFT sent" {
            return "Sent NFT" + ((row["serial"] as? String).map {" #"+$0} ?? "")
        }
        if row["local_kind"] as? String == "Token sent" {
            // Build 101/298: with the quantity and name when this phone recorded them.
            if !hideAmounts,let shown=Amounts.format(row["local_amount"] as? String ?? "") {
                return L10n.f("Sent %@ %@",shown,TokenNames.name(row["asset_id"] as? String) ?? L10n.t("tokens"))
            }
            return "Sent native token"
        }
        // Build 98/295 (owner 14 Dec): a stake reads as what it is; "Staked" since 101/298 (owner: "call it staked").
        if row["local_kind"] as? String == "Stake" {
            let name=TokenNames.name((row["stake_asset"] as? String) ?? (row["asset_id"] as? String)) ?? L10n.t("tokens")
            // Build 128: once its unlock block is verified, the same row says so.
            let unlocked=StakeUnlock.unlocked(row)
            if !hideAmounts,let shown=Amounts.format(row["stake_units"] as? String ?? "") {
                return unlocked ? L10n.f("Staked %@ %@ · unlocked",shown,name) : L10n.f("Staked %@ %@",shown,name)
            }
            return unlocked ? L10n.f("Staked %@ · unlocked",name) : L10n.f("Staked %@",name)
        }
        if row["local_kind"] as? String == "Swap",let side=row["swap_side"] as? String {
            // Build 94/292 (owner 13 Dec): the amount shown is the one verified on this phone, never the quote. The quote
            // shows only with "about", only while the swap is pending.
            let name=row["swap_token_name"] as? String ?? TokenNames.name((row["swap_asset"] as? String) ?? (row["asset_id"] as? String)) ?? L10n.t("token")
            if side=="buy" {
                if !hideAmounts,let units=row["swap_received_units"] as? String,let shown=Amounts.format(units) {return L10n.f("Bought %@ %@",shown,name)}
                // Build 101/298 (owner: "Quoted can be there but once we know the actual replace it instantly").
                if !hideAmounts,let quoted=Amounts.format(row["swap_token_units"] as? String ?? "") {return L10n.f("Buying %@ %@ (quoted)",quoted,name)}
                if phase(row)=="Pending" {return L10n.f("Buying %@",name)}
                return L10n.f("Bought %@",name)
            }
            if !hideAmounts,let sold=Amounts.format(row["swap_gross_input"] as? String ?? "") {return L10n.f("Sold %@ %@",sold,name)}
            return L10n.f("Sold %@",name)
        }
        if row["local_kind"] as? String == "NOID transfer",let raw=row["local_amount"] as? String,let amount=Amounts.format(raw) {
            // a transfer to this same wallet is Combine coins, not a payment to someone.
            if let to=row["recipient"] as? String,to == row["owner"] as? String {
                // Build 125: a split (half to this same wallet) isn't a combine.
                if CoinSplit.isSplit(row["txid"] as? String) {return hideAmounts ? "Split coins" : "Split coins · " + amount + " NOID"}
                if SelfSend.isSelf(row["txid"] as? String) {return hideAmounts ? "Sent to yourself" : "Sent to yourself · " + amount + " NOID"}
                return hideAmounts ? "Combined coins" : "Combined coins · " + amount + " NOID"
            }
            return hideAmounts ? "Sent NOID" : "Sent " + amount + " NOID"
        }
        if let received=UInt64(row["address_received_micronoid"] as? String ?? ""),
           let spent=UInt64(row["address_spent_micronoid"] as? String ?? ""), spent==0,received>0,
           row["coinbase"] as? Bool != true,let amount=Amounts.format(String(received)) {
            return hideAmounts ? "Received NOID" : "Received " + amount + " NOID"
        }
        // Build 41: when the fee is known, the row shows what was sent; the fee is on its own line in the details.
        if row["local_kind"] == nil,let parts=sendParts(row),let amount=Amounts.format(String(parts.amount)) {
            return hideAmounts ? "Sent NOID" : "Sent " + amount + " NOID"
        }
        // a send this phone has no saved details for still shows how much left the wallet.
        if row["local_kind"] == nil,let received=UInt64(row["address_received_micronoid"] as? String ?? ""),
           let spent=UInt64(row["address_spent_micronoid"] as? String ?? ""),spent>received,
           let amount=Amounts.format(String(spent-received)) {
            return hideAmounts ? "Sent NOID" : "Sent " + amount + " NOID (with fee)"
        }
        return title(row)
    }
    /// Build 41: the network fee of a row when it is known, in micronoid: saved by this phone when it signed the
    /// payment, or reported by the node's index.
    static func fee(_ row:[String:Any])->UInt64? {
        if let raw=row["local_fee"] as? String,let value=UInt64(raw) {return value}
        if let text=row["fee_micronoid"] as? String {return UInt64(text)}
        if let number=row["fee_micronoid"] as? NSNumber,number.doubleValue>=0,number.doubleValue<9007199254740992 {return number.uint64Value}
        return nil
    }
    /// True for a transaction this wallet paid for (its own record, or its coins were spent).
    static func paidByThisWallet(_ row:[String:Any])->Bool {
        if row["local_kind"] != nil {return true}
        let spent:UInt64=UInt64(row["address_spent_micronoid"] as? String ?? "") ?? 0
        return spent > 0
    }
    /// A NOID send split into what the recipient got, the fee and the total, when all three are known.
    /// Build 115: a deposit under 1 NOID from someone this wallet doesn't know (not a reward, not this phone's own).
    @MainActor static func isDust(_ row:[String:Any])->Bool {
        guard row["local_kind"] == nil,row["coinbase"] as? Bool != true,counterparty(row) == nil,
              row["txid"] is String,!StakingRewards.isReward(row:row),PayerLabels.pool(row) == nil,
              let received=UInt64(row["address_received_micronoid"] as? String ?? ""),
              let spent=UInt64(row["address_spent_micronoid"] as? String ?? ""),spent == 0,received > 0,received < 1_000_000 else {return false}
        return row["explorer_kind"] == nil
    }
    static func sendParts(_ row:[String:Any])->(amount:UInt64,fee:UInt64,total:UInt64)? {
        guard let fee=fee(row) else{return nil}
        if row["local_kind"] as? String == "NOID transfer",let amount=UInt64(row["local_amount"] as? String ?? "") {
            let (total,overflow)=amount.addingReportingOverflow(fee)
            return overflow ? nil : (amount,fee,total)
        }
        if row["local_kind"] == nil,row["coinbase"] as? Bool != true,
           let received=UInt64(row["address_received_micronoid"] as? String ?? ""),
           let spent=UInt64(row["address_spent_micronoid"] as? String ?? ""),spent>received,spent-received>fee {
            return (spent-received-fee,fee,spent-received)
        }
        return nil
    }
    static func counterparty(_ row:[String:Any])->(String,String)? {
        if let recipient=row["recipient"] as? String,AddressValidator.valid(recipient) {return ("To ",recipient)}
        // Only display explicit valid addresses; never infer a sender from aggregate inputs.
        if let sender=row["sender"] as? String,AddressValidator.valid(sender) {return ("From ",sender)}
        return nil
    }
    static func title(_ row:[String:Any])->String {
        if let kind=row["local_kind"] as? String {return kind}
        if row["coinbase"] as? Bool == true {return "Mining reward"}
        if let received=UInt64(row["address_received_micronoid"] as? String ?? ""),let spent=UInt64(row["address_spent_micronoid"] as? String ?? "") {
            if received>spent {return "NOID received"}
            if spent>received {return "NOID sent"}
        }
        return "Transaction"
    }
}

/// Build 98/295: token names by token ID. Home learns them from each token's verified metadata (the older list is keyed
/// by metadata hash, which the history and notifications don't have). Display only; never used to decide anything.
enum TokenNames {
    static let key = "asset.tokenNamesByAsset.v1"
    static func load() -> [String: String] {
        guard let data = UserDefaults.standard.data(forKey: key), let names = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return names
    }
    static func name(_ asset: String?) -> String? {
        guard let asset, asset.count == 64 else { return nil }
        if let name = load()[asset], !name.isEmpty { return String(name.prefix(24)) }
        return asset == SiteStake.oneAsset ? "ONE" : nil
    }
    static func remember(asset: String, name: String) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard asset.count == 64, !clean.isEmpty else { return }
        var names = load()
        guard names[asset] != clean else { return }
        names[asset] = String(clean.prefix(24))
        if names.count <= 512, let data = try? JSONEncoder().encode(names) { UserDefaults.standard.set(data, forKey: key) }
    }
}
