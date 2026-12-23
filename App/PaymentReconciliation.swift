import Foundation
import UIKit

/// Releases only the matching journal authorization after native settlement verification.
@MainActor enum PaymentReconciliation {
    static let changed = Notification.Name("PaymentJournalReconciled")
    private static var checking=false
    private static var lastCheck=Date.distantPast
    private static var lastExpiryCheck=Date.distantPast
    private static var lastCheckedRoot=""
    private static var lastCheckedHeight:UInt64?
    /// Build 235: when each saved payment ledger (one per master key) was last checked, and at which verified block.
    private static var ledgerChecked:[String:(height:UInt64?,at:Date)]=[:]
    private static var lastExpiryID=""
    private static var lastExpiryHeight:UInt64?
    /// Build 234: when each approved payment was last handed to the network by this phone (per payment).
    private static var deliveryAttempts:[String:Date]=[:]
    /// Payments this phone has handed to the network at least once (kept across restarts).
    static let sentKey="payments.sent.v1"
    static func markSent(_ id:String) {
        var sent=Set(UserDefaults.standard.stringArray(forKey:sentKey) ?? [])
        sent.insert(id); UserDefaults.standard.set(Array(sent.suffix(200)),forKey:sentKey)
    }
    private static func wasSent(_ id:String)->Bool {(UserDefaults.standard.stringArray(forKey:sentKey) ?? []).contains(id)}
    private static var nextTry:[String:Date]=[:]
    private static var attempts:[String:Int]=[:]
    /// Build 233: the verified block each payment was last checked at. A newer verified block makes it due at once.
    private static var triedAtHeight:[String:UInt64]=[:]
    /// The wallet (public root address only) whose waiting receipts the background refresh checks.
    static let backgroundRootKey = "receipts.backgroundRoot"
    /// Build 235 (owner: "receipt verification also does all wallets … reliably automatically"): every master key saved on
    /// this phone keeps its own payment ledger (Payments/<first address>). The open one is checked first, then every other
    /// one with payments still waiting, so a payment from a key that isn't open still gets its receipt verified, its resend
    /// and its expiry. Needs only public addresses and the saved signed payments; no keys are opened.
    static func refreshPending(root:String,node:DeviceNode) async {
        if AddressValidator.valid(root) { UserDefaults.standard.set(root, forKey: backgroundRootKey) }
        await deliverUnsentFirst(root:root,node:node)
        await refreshPendingLedger(root:root,node:node)
        for other in otherLedgerRoots(except:root) {
            guard !node.userTransactionFirst,!Task.isCancelled else{return}
            await refreshPendingLedger(root:other,node:node)
        }
    }
    /// Other saved payment ledgers on this phone (folder names are first addresses; nothing else is read here).
    private static func otherLedgerRoots(except root:String) -> [String] {
        guard let base=try? FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:false).appendingPathComponent("Payments",isDirectory:true) else{return []}
        return ledgerRoots(in:base,except:root)
    }
    /// Valid first-address folder names under `base`, without `root`, sorted, at most 16 (tested).
    static func ledgerRoots(in base:URL,except root:String) -> [String] {
        guard let names=try? FileManager.default.contentsOfDirectory(atPath:base.path) else{return []}
        return names.filter { $0 != root && AddressValidator.valid($0) }.sorted().prefix(16).map{$0}
    }
    /// Build 41/240 (owner: "need to process and clear those faster"): a payment whose block is 18 or more blocks behind
    /// this phone's verified chain is final, so its receipt check doesn't wait out a back-off pause. It goes at once, on
    /// up to three new verified blocks; after that the normal pauses apply (its receipt may be past what nodes keep).
    private static var finalTries:[String:Int]=[:]
    private static var finalTriedAt:[String:UInt64]=[:]
    // Build 104/301 (owner 15 Dec: "a growing list of tokens hardly verifying themselves under Receipts; I have to go in
    // and tap unverified"): a final payment no longer gives up after 3 tries. It is checked again on every new verified
    // block (at most once a minute) until its receipt is verified, instead of waiting out a 30-minute pause.
    private static var finalLastTry:[String:Date]=[:]
    private static func finalNow(id:String,height:UInt64?) -> Bool {
        guard let height,(PendingLedger.confirmations(id:id,verifiedHeight:height) ?? 0) >= PendingLedger.finalityBlocks,
              finalTriedAt[id] != height,Date().timeIntervalSince(finalLastTry[id] ?? .distantPast) >= 60 else{return false}
        finalLastTry[id]=Date()
        finalTries[id]=(finalTries[id] ?? 0)+1; finalTriedAt[id]=height
        return true
    }
    private static func refreshPendingLedger(root:String,node:DeviceNode) async {
        let height=node.verifiedHeight
        // A routine background chain check doesn't block settlement: it is cancelled below when payments wait.
        // Build 235 (owner: "this was near instant earlier, now takes a long time again"): while the person fills in or
        // reviews a new payment on Send (app in front, at most 5 minutes), their Review goes first. Receipt checks and
        // resends pause and resume as soon as it is sent or they leave. With the app in the background nothing pauses.
        if node.userTransactionFirst {return}
        guard !checking,!node.running || node.routineCheckRunning,node.enabled,
              ledgerChecked[root].map({ height != $0.height || Date().timeIntervalSince($0.at)>=20 }) ?? true else{return}
        checking=true;lastCheck=Date();lastCheckedRoot=root;lastCheckedHeight=height;ledgerChecked[root]=(height,Date())
        // Keep the iPhone screen on while a settlement check runs with the app open, so it can finish.
        UIApplication.shared.isIdleTimerDisabled=true
        defer{checking=false;UIApplication.shared.isIdleTimerDisabled=false}
        do {
            let directory=try PaymentStorage.directory(root:root).path
            let result=try await NativeCore.shared.call(["op":"payment_pending","journal_directory":directory])
            // Every unsettled payment is reconciled on its own; one outage never blocks the others.
            let authorized=PendingLedger.entries(result).filter { $0["state"] as? String == "authorized" }
            if !authorized.isEmpty { WalletActivityNotifications.noteLocalPending() }
            // Settlement and the routine chain check take turns instead of cancelling each other (owner, 1 Dec: node showed
            // "Paused"/"Offline" while payments waited). A running check is never cancelled for a receipt: settlement waits
            // for it to finish (it runs again on the new verified block), and routine checks are never held back, so the
            // node keeps advancing the boundary that receipts are verified against.
            node.settlementDue = false
            if node.routineCheckRunning { return }
            // Each payment waits its turn (owner, 1 Dec): one whose receipt can't be found right now is retried after a
            // growing pause (1, 3, 10, then 30 min) instead of every 20 s. Retrying five old payments that often kept
            // cancelling the phone's chain check, so the node sat on "Paused" for half an hour.
            // Build 233 (owner: "it took a while to recognize"): a payment is also due the moment this phone verifies a newer
            // block than the one it was last checked at, so a confirmation shows within seconds of the block, not 30 s later.
            let due=authorized.filter { entry in (entry["txid"] as? String).map { id in
                Date() >= (nextTry[id] ?? .distantPast) || (height != nil && height! > (triedAtHeight[id] ?? 0) && (paymentAge(root:root,id:id).map { $0 < 6*3600 } ?? true))
                    || finalNow(id:id,height:height)
            } ?? false }
            // Final ones first: their receipts are the ones the person is waiting on.
            let ordered=due.sorted { a,b in
                let fa=(PendingLedger.confirmations(id:a["txid"] as? String,verifiedHeight:height) ?? 0) >= PendingLedger.finalityBlocks
                let fb=(PendingLedger.confirmations(id:b["txid"] as? String,verifiedHeight:height) ?? 0) >= PendingLedger.finalityBlocks
                return fa && !fb
            }
            for pending in ordered {
                guard let id=pending["txid"] as? String else{continue}
                if node.userTransactionFirst {break}
                await reconcile(pending:pending,id:id,root:root,directory:directory,node:node,height:height)
                if let height { triedAtHeight[id]=height }
                let still=(try? await NativeCore.shared.call(["op":"payment_pending","journal_directory":directory])).map { PendingLedger.entries($0).contains { $0["txid"] as? String == id && $0["state"] as? String == "authorized" } } ?? true
                if still {
                    // A payment sent in the last 25 minutes is checked every 30 s, so its receipt is verified in the
                    // background soon after it confirms (nodes keep recent blocks for a limited time). Older ones back
                    // off (1, 3, 10, then 30 min) so they never hold the node; their outcome comes from their coins.
                    let young=paymentAge(root:root,id:id).map { $0 < 25*60 } ?? false
                    let tries=(attempts[id] ?? 0)+1; attempts[id]=tries
                    nextTry[id]=Date().addingTimeInterval(young ? 30 : [60.0,180,600,1800][min(tries-1,3)])
                } else { attempts[id]=nil; nextTry[id]=nil }
            }
            // Expired payments whose receipt is gone get their outcome from their own coins (one at a time, and only
            // when no payment is waiting its turn), so none stays "settlement unknown" forever.
            if due.isEmpty,!node.userTransactionFirst { await settleExpiredFromCoins(root:root,directory:directory,node:node) }
        }catch { /* Keep the reservation; a later sync or manual check can retry. */ }
    }
    /// Seconds since this phone signed the payment (from its saved display row), if known.
    private static func paymentAge(root:String,id:String) -> TimeInterval? {
        guard id.count==64,let directory=try? PaymentStorage.directory(root:root),
              let bytes=try? Data(contentsOf:directory.appendingPathComponent("display-"+id+".json")),bytes.count<16384,
              let row=try? JSONSerialization.jsonObject(with:bytes) as? [String:Any],
              let time=(row["timestamp"] as? NSNumber)?.doubleValue,time>0 else{return nil}
        return Date().timeIntervalSince1970-time
    }
    // MARK: Outcome from the payment's own coins (build 228)
    private static let decidedKey="payments.coinOutcome.v1"
    private static var outcomeTried:[String:Date]=[:]
    /// Build 130: trade records were marked "decided" (can't tell from coins) before their funding inputs could be used,
    /// so a swap that never went through stayed on "checking whether it went through". A swap with known funding is
    /// decided only once this phone has actually read its coins.
    private static let swapDecidedKey="payments.coinOutcome.swaps.v130"
    private static func decided() -> Set<String> {
        let all=Set(UserDefaults.standard.stringArray(forKey:decidedKey) ?? [])
        let swaps=Set(SwapFundingIndex.all().keys), done=Set(UserDefaults.standard.stringArray(forKey:swapDecidedKey) ?? [])
        return all.subtracting(swaps.subtracting(done))
    }
    private static func markDecided(_ id:String) {
        var all=UserDefaults.standard.stringArray(forKey:decidedKey) ?? []
        guard !all.contains(id) else{return}
        all.append(id); UserDefaults.standard.set(Array(all.suffix(2000)),forKey:decidedKey)
        if SwapFundingIndex.all()[id] != nil {
            var swaps=UserDefaults.standard.stringArray(forKey:swapDecidedKey) ?? []
            if !swaps.contains(id) { swaps.append(id); UserDefaults.standard.set(Array(swaps.suffix(500)),forKey:swapDecidedKey) }
        }
    }
    /// After a payment's window closes, the phone checks the exact coins it used at a verified block: all spent means it
    /// went through, all still there means it didn't. Display only; reservations and the journal stay as they are, and a
    /// receipt found later still takes over. If another payment of this wallet used the same coins it stays unknown.
    @discardableResult static func settleFromCoins(id:String,root:String,directory:String,node:DeviceNode,force:Bool=false,peers:Bool=false) async -> Bool {
        guard !decided().contains(id) else{return true}
        if !force,let last=outcomeTried[id],Date().timeIntervalSince(last)<1800 {return false}
        outcomeTried[id]=Date()
        // Background checks use node proofs only; a manual check (peers) may also download from mainnet peers.
        var request:[String:Any]=["op":"payment_outcome","expected_txid":id,"journal_directory":directory,"allow_peers":peers]
        // Build 130: a swap's own funding inputs (and other swaps', so a shared coin stays ambiguous).
        var swaps=SwapFundingIndex.all()
        if let mine=swaps.removeValue(forKey:id) {request["record_inputs"]=mine}
        if !swaps.isEmpty {request["other_inputs"]=swaps}
        guard let result=try? await node.paymentOperation(request),
              result["txid"] as? String == id,let outcome=result["outcome"] as? String else {return false}
        let block=(result["checked_height"] as? NSNumber).map { " (block \($0.uint64Value.formatted()))" } ?? ""
        let status:String
        switch outcome {
        case "spent": status="Completed · its coins are spent in your verified balance"+block
        case "unspent": status="Didn't go through · the coins are back in your balance"+block
        default:
            // Ambiguous for good (another payment used the same coins): stop asking, keep the honest wording.
            // Build 38/237: the same for a token/NFT/trade record, which is settled by its receipt check instead.
            if ["another payment used the same coins","settled by its receipt, not its coins"].contains(result["reason"] as? String ?? "") { markDecided(id) }
            return false
        }
        try? await LocalPaymentHistory.shared.verifiedStatus(root:root,id:id,status:status)
        markDecided(id)
        NotificationCenter.default.post(name:changed,object:nil)
        return true
    }
    private static func settleExpiredFromCoins(root:String,directory:String,node:DeviceNode) async {
        let done=decided()
        guard let files=try? FileManager.default.contentsOfDirectory(atPath:directory) else{return}
        let ids=files.compactMap { name -> String? in
            guard name.hasPrefix("expired-"),name.hasSuffix(".json") else{return nil}
            let id=String(name.dropFirst(8).dropLast(5))
            return id.count==64 && !done.contains(id) && Date().timeIntervalSince(outcomeTried[id] ?? .distantPast)>=1800 ? id : nil
        }
        if let id=ids.sorted().first { await settleFromCoins(id:id,root:root,directory:directory,node:node) }
    }
    // MARK: Send first (build 55/251)
    // Owner's test, 4 Dec: a payment approved with no signal was still unsent minutes after the phone was back on 5G,
    // and then expired. Sending used to come last: after the chain check, after the expiry test and after a receipt
    // lookup, and any of those failing or running long meant it wasn't sent at all. A payment that has never reached
    // the network is now sent before anything else, as soon as there is a connection. The bytes are the exact payment
    // already approved, so sending them again can never pay twice.
    private static var delivering=false
    private static var lastDeliveryScan=Date.distantPast
    private static func deliverUnsentFirst(root:String,node:DeviceNode) async {
        guard Date().timeIntervalSince(lastDeliveryScan)>=10 else{return}
        lastDeliveryScan=Date()
        guard !delivering,node.enabled,!node.userTransactionFirst,NetworkReach.shared.online,
              !UserDefaults.standard.bool(forKey:"offlineMode"),
              let directory=try? PaymentStorage.directory(root:root).path,
              let result=try? await NativeCore.shared.call(["op":"payment_pending","journal_directory":directory]) else{return}
        delivering=true;defer{delivering=false}
        for pending in PendingLedger.entries(result) where pending["state"] as? String == "authorized" {
            guard let id=pending["txid"] as? String else{continue}
            await deliverUnsent(pending:pending,id:id,root:root,node:node)
        }
    }
    /// Sends one approved NOID payment that hasn't reached the network yet: one saved offline, or one whose own send
    /// didn't get out (older than 45 seconds, so a send still in progress on the Send screen is left alone).
    private static func deliverUnsent(pending:[String:Any],id:String,root:String,node:DeviceNode) async {
        guard !wasSent(id),pending["operation_kind"] as? String == "ordinary",let intent=pending["intent_hex"] as? String,
              pending["offline_delivery"] as? Bool == true || (paymentAge(root:root,id:id).map { $0 >= 45 } ?? false),
              NetworkReach.shared.online,!UserDefaults.standard.bool(forKey:"offlineMode"),
              Date().timeIntervalSince(deliveryAttempts[id] ?? .distantPast)>=20 else{return}
        deliveryAttempts[id]=Date()
        let submitted=try? await node.paymentOperation(["op":"broadcast_send","intent_hex":intent,"txid":id])
        if submitted?["txid"] as? String == id {
            markSent(id)
            NotificationCenter.default.post(name:changed,object:nil)
        }
    }
    private static func reconcile(pending:[String:Any],id:String,root:String,directory:String,node:DeviceNode,height:UInt64?) async {
        do {
            await deliverUnsent(pending:pending,id:id,root:root,node:node)
            // A verified boundary may already be far beyond the saved intent's
            // epoch while the public RPC has pruned its block body. Let the
            // native verifier test the signed anchor and finality first. It
            // releases the reservation with settlement status unknown, never
            // with an unsupported claim of payment failure or confirmation.
            if height != nil,
               await releaseAfterVerifiedExpiry(id:id,directory:directory,node:node,root:root) {return}
            let receipt:VerifiedReceipt?
            let hex:String?
            do {
                let (_,checked,supplied)=try await node.fetchSettlement(transactionID:id)
                receipt=checked;hex=supplied
            }
            catch {
                // A receipt service outage cannot strand an expired authorization.
                // The independent phone verifier still decides whether expiry is safe.
                _ = await releaseAfterVerifiedExpiry(id:id,directory:directory,node:node,root:root)
                return
            }
            if let receipt,receipt.finalized,let hex {
                _ = try await apply(receipt:receipt,hex:hex,root:root,node:node)
            } else if receipt != nil {
                try? await LocalPaymentHistory.shared.verifiedStatus(root:root,id:id,status:"Included · awaiting finality (verified on phone)")
            } else if receipt == nil {
                let released = await releaseAfterVerifiedExpiry(id:id,directory:directory,node:node,root:root)
                guard !released else{return}
                // The journal alone authorizes this exact signed NOID intent, so its identical bytes can be sent again
                // without asking again: it can never pay twice. Build 234 (owner: "should it be automatic?"): any approved
                // payment that isn't in a block yet is sent automatically: one that never reached the network (the app
                // was closed right after approval, or there was no signal) within a minute, and one already sent again
                // every 5 minutes in case peers dropped it. If it can't be sent before its window ends, it expires and
                // its coins come back on their own (above).
                let gap:TimeInterval = wasSent(id) && pending["offline_delivery"] as? Bool != true ? 300 : 60
                if pending["operation_kind"] as? String == "ordinary",
                   let intent=pending["intent_hex"] as? String,
                   Date().timeIntervalSince(deliveryAttempts[id] ?? .distantPast)>=gap {
                    deliveryAttempts[id]=Date()
                    let submitted=try? await node.paymentOperation(["op":"broadcast_send","intent_hex":intent,"txid":id])
                    if submitted?["txid"] as? String == id {
                        markSent(id)
                        NotificationCenter.default.post(name:changed,object:nil)
                    }
                }
            }
            if let receipt,let owner=pending["owner"] as? String,
               node.balance(for:owner) != nil,let amount=node.balanceMicronoid,
               let balanceHeight=node.balanceHeight {
                try? await LocalPaymentHistory.shared.recordBalanceAtVerification(root:root,owner:owner,id:id,transactionHeight:receipt.height,balanceHeight:balanceHeight,micronoid:amount)
            }
        }catch { /* Keep the reservation; a later sync or manual check can retry. */ }
    }
    @discardableResult static func releaseAfterVerifiedExpiry(id:String,directory:String,node:DeviceNode,force:Bool=false,root:String?=nil) async -> Bool {
        let height=node.verifiedHeight
        let newBoundary=height != nil && (id != lastExpiryID || height != lastExpiryHeight)
        guard !node.running,(force || (newBoundary && Date().timeIntervalSince(lastExpiryCheck)>=30) || id != lastExpiryID || Date().timeIntervalSince(lastExpiryCheck)>=60) else{return false}
        // An inaccessible receipt is not proof of failure. Only a verified
        // finalized boundary beyond the signed epoch may release the journal.
        lastExpiryCheck=Date();lastExpiryID=id;lastExpiryHeight=height
        let expired = try? await node.paymentOperation(["op":"expire_payment","expected_txid":id,"journal_directory":directory])
        if expired?["reservation_released"] as? Bool == true {
            NotificationCenter.default.post(name:changed,object:nil)
            // Decide its outcome right away, before any later payment could reuse returned coins.
            if let root { await settleFromCoins(id:id,root:root,directory:directory,node:node,force:true) }
            return true
        }
        return false
    }
    static func apply(receipt: VerifiedReceipt, hex: String, root: String, node: DeviceNode) async throws -> Bool {
        guard receipt.finalized else { return false }
        let normalized=try ReceiptInput(hex:hex,transactionID:receipt.transactionID)
        let directory = try PaymentStorage.directory(root:root).path
        let result = try await NativeCore.shared.call(["op":"payment_pending","journal_directory":directory])
        guard let entry=PendingLedger.entries(result).first(where: { $0["txid"] as? String == receipt.transactionID && $0["state"] as? String == "authorized" }) else {return false}
        _ = try await node.paymentOperation(["op":"settle_payment","receipt_hex":normalized.hex,"expected_txid":receipt.transactionID,"journal_directory":directory])
        try? await LocalPaymentHistory.shared.verifiedStatus(root:root,id:receipt.transactionID,status:"Finalized · verified on phone")
        let native=entry["local_native_request"] as? [String:Any]
        let action=native?["action"] as? String
        if action == "trade" {
            // Build 89/287: a swap says what was sent and received, from this phone's record of the reviewed swap.
            let file=try? PaymentStorage.directory(root:root).appendingPathComponent("display-"+receipt.transactionID+".json")
            let row=file.flatMap {try? Data(contentsOf:$0)}.flatMap {try? JSONSerialization.jsonObject(with:$0) as? [String:Any]} ?? [:]
            WalletActivityNotifications.tradeConfirmed(txid:receipt.transactionID,row:row,request:native)
        } else {
        WalletActivityNotifications.finalizedSend(txid:receipt.transactionID,
            amountMicronoid:native == nil ? entry["local_amount"] as? String : nil,
            fee:entry["local_fee"] as? String,
            recipient:(entry["recipient"] as? String) ?? (native?["recipient"] as? String),
            title:action == "burn_nft" ? "Burn confirmed" : action == "transfer_nft" ? "NFT transfer confirmed" : action == "transfer_token" ? "Token transfer confirmed" : native != nil ? "Asset transaction confirmed" : "Payment confirmed")
        }
        NotificationCenter.default.post(name:changed,object:nil)
        NotificationCenter.default.post(name:LocalPaymentHistory.changed,object:nil)
        return true
    }
}

/// Reads the wallet's payment ledger (build 165): every unsettled transaction plus
/// recent settled ones. Falls back to the single "pending" record from older cores.
enum PendingLedger {
    static func entries(_ result:[String:Any]) -> [[String:Any]] {
        if let list=result["entries"] as? [[String:Any]] { return list }
        if let one=result["pending"] as? [String:Any] { return [one] }
        return []
    }
    /// Unsettled entries. Accounts of one wallet share a journal, so screens pass the account shown:
    /// a transfer between two of your own accounts is pending only on the sending one, never the receiving one.
    /// Build 237 (owner: "showing how many confirmations out of 18 would be cool"): a payment is final after 18 blocks
    /// (the chain's finality depth). The count is this phone's verified block minus the payment's block, plus one.
    static let finalityBlocks:UInt64=18
    static func confirmations(mined:UInt64?,verifiedHeight:UInt64?) -> UInt64? {
        guard let mined,let verifiedHeight,mined>0,verifiedHeight>=mined else{return nil}
        return min(finalityBlocks,verifiedHeight-mined+1)
    }
    /// The block our node's index reports for a payment that hasn't settled yet (saved; see `confirmedHeights`).
    static func confirmations(id:String?,verifiedHeight:UInt64?) -> UInt64? {
        guard let id else{return nil}
        return confirmations(mined:savedConfirmedHeights()[id],verifiedHeight:verifiedHeight)
    }
    /// "5 of 18 confirmations", or nil while the payment isn't in a block yet.
    static func confirmationText(id:String?,verifiedHeight:UInt64?) -> String? {
        confirmations(id:id,verifiedHeight:verifiedHeight).map { "\($0) of \(finalityBlocks) confirmations" }
    }
    /// Coin slots that this wallet's unsettled payments are spending (build 237).
    static func inputSlots(_ entries:[[String:Any]]) -> Set<UInt64> {
        Set(entries.flatMap { entry -> [UInt64] in
            ((entry["claims"] as? [String:Any])?["inputs"] as? [[Any]] ?? []).compactMap { ($0.first as? NSNumber)?.uint64Value }
        })
    }
    static func unresolved(_ result:[String:Any],owner:String?=nil) -> [[String:Any]] {
        entries(result).filter { ["preparing","authorized"].contains($0["state"] as? String ?? "") && (owner == nil || $0["owner"] as? String == owner) }
    }
    /// What still has to come off a verified balance taken at `balanceHeight` (owner, 1 Dec: "take the whole balance,
    /// per transaction deduct pending, and on finality drop it"). Display only; spending still uses verified coins.
    /// - unsettled, unless our node's index shows its block at or below that height (already inside the balance);
    /// - settled, while its block is above that height (settled before this phone's balance caught up).
    static func outstanding(_ result:[String:Any],owner:String?,balanceHeight:UInt64?,confirmed:[String:UInt64]) -> [[String:Any]] {
        entries(result).filter { entry in
            guard owner == nil || entry["owner"] as? String == owner else { return false }
            let state = entry["state"] as? String ?? ""
            let id = entry["txid"] as? String ?? ""
            guard let balanceHeight else { return ["preparing","authorized"].contains(state) }
            if ["preparing","authorized"].contains(state) {
                if let mined = confirmed[id], mined <= balanceHeight { return false }
                return true
            }
            if state == "finalized", let mined = (entry["finalized_height"] as? NSNumber)?.uint64Value { return mined > balanceHeight }
            return false
        }
    }
    static func total(_ list:[[String:Any]]) -> UInt64 {
        list.reduce(UInt64(0)) { sum, entry in
            let value=UInt64(entry["local_reserved_total"] as? String ?? "") ?? UInt64(entry["local_fee"] as? String ?? "") ?? 0
            let (total,overflow)=sum.addingReportingOverflow(value); return overflow ? sum : total
        }
    }
    /// Blocks our node's index reports for unsettled payments (cached; a confirmed height doesn't change).
    /// Build 231: blocks already found for pending payments, kept across app restarts. A confirmed payment's block
    /// doesn't change, so reopening the app no longer shows it as pending (and "Available 0") until the lookup
    /// runs again. Display only; the ledger is still settled by this phone's own receipt check.
    private static let knownKey="pending.confirmedHeights.v1"
    static func savedConfirmedHeights() -> [String:UInt64] {
        (UserDefaults.standard.dictionary(forKey:knownKey) as? [String:NSNumber])?.mapValues(\.uint64Value) ?? [:]
    }
    private static func saveConfirmedHeights(_ found:[String:UInt64],keep ids:Set<String>) {
        var all=savedConfirmedHeights().filter { ids.contains($0.key) }
        for (id,height) in found { all[id]=height }
        UserDefaults.standard.set(all.mapValues { NSNumber(value:$0) },forKey:knownKey)
    }
    static func confirmedHeights(_ result:[String:Any],owner:String?) async -> [String:UInt64] {
        // Looked up together, not one after another. Ones already known are not looked up again.
        let ids=unresolved(result,owner:owner).compactMap { $0["txid"] as? String }
        let known=savedConfirmedHeights().filter { ids.contains($0.key) }
        let found = await withTaskGroup(of:(String,UInt64?).self) { group in
            for id in ids where known[id] == nil { group.addTask { (id, await ExplorerClient.shared.transactionHeight(id)) } }
            var found:[String:UInt64]=known
            for await (id,height) in group { if let height { found[id]=height } }
            return found
        }
        saveConfirmedHeights(found,keep:Set(ids))
        return found
    }
    /// Micronoid held by unsettled NOID payments (amount plus fee), for the balance display.
    static func reservedMicronoid(_ result:[String:Any],owner:String?=nil) -> UInt64 {
        unresolved(result,owner:owner).reduce(UInt64(0)) { sum, entry in
            let value=UInt64(entry["local_reserved_total"] as? String ?? "") ?? UInt64(entry["local_fee"] as? String ?? "") ?? 0
            let (total,overflow)=sum.addingReportingOverflow(value); return overflow ? sum : total
        }
    }
    /// Collection and serial of NFTs a pending token/NFT operation is using (shown greyed out).
    static func pendingNFTs(_ result:[String:Any],owner:String?=nil) -> Set<String> {
        Set(unresolved(result,owner:owner).compactMap { entry -> String? in
            guard let request=entry["local_native_request"] as? [String:Any],
                  let collection=request["collection_id"] as? String,
                  let serial=(request["serial"] as? String) ?? (request["serial"] as? NSNumber)?.stringValue else { return nil }
            return collection+"#"+serial
        })
    }
}

/// Plain-language lines for a pending ledger entry.
enum PendingText {
    static func title(_ entry:[String:Any]) -> String {
        if entry["operation_kind"] as? String == "native" || entry["local_native_request"] != nil {
            let request=entry["local_native_request"] as? [String:Any]
            let action=(request?["action"] as? String ?? "asset operation").replacingOccurrences(of:"_",with:" ")
            if let serial=(request?["serial"] as? String) ?? (request?["serial"] as? NSNumber)?.stringValue { return action.capitalized+" · NFT #"+serial }
            return action.capitalized
        }
        if let raw=entry["local_amount"] as? String,let amount=Amounts.format(raw) { return amount+" NOID" }
        return "NOID payment"
    }
    static func detail(_ entry:[String:Any]) -> String {
        var parts:[String]=[]
        if let to=entry["recipient"] as? String { parts.append("To "+String(to.prefix(10))+"…"+String(to.suffix(6))) }
        if let raw=entry["local_fee"] as? String,let fee=Amounts.format(raw) { parts.append("fee "+fee) }
        if entry["offline_delivery"] as? Bool == true { parts.append("waiting to send") }
        return parts.isEmpty ? "Reserved until it settles" : parts.joined(separator:" · ")
    }
}
