import SwiftUI
import Network
#if canImport(ParanoidNode)
import ParanoidNode
#endif

/// Foreground verifier; control calls may cancel a worker without waiting for it.
enum DeviceNodeBridge {
    // MDBX does not permit independent environments for the same NativeState
    // directory to be opened concurrently. Node sync installs a snapshot while
    // gallery/catalog requests read it, so serialize those complete FFI calls.
    // Control calls remain outside the lock so a running verifier can be paused.
    private static let nativeStateLock = NSLock()
    private static let nativeStateOperations: Set<String> = [
        "sync_once", "verify_parent", "wallet_balance", "payment_plan", "guardian_chain",
        "native_holdings", "native_planning_probe", "native_prepare", "native_listings", "native_collections", "native_markets", "native_state_space"
    ]
    private static let nativeStateReads: Set<String> = ["native_holdings", "native_listings", "native_collections", "native_markets", "native_state_space"]
    private static func stateReady(_ request:[String:Any]) -> Bool {
        #if canImport(ParanoidNode)
        guard let directory=request["data_dir"] as? String,
              let bytes=try? JSONSerialization.data(withJSONObject:["op":"native_state_ready","data_dir":directory,"rpc_endpoints_extra":NodeEndpoints.extra]) else{return false}
        let pointer=bytes.withUnsafeBytes { raw in paranoid_node_call(raw.bindMemory(to:UInt8.self).baseAddress,bytes.count) }
        guard let pointer else{return false};defer{paranoid_node_free(pointer)}
        let data=Data(bytes:pointer,count:strlen(pointer))
        guard let envelope=try? JSONSerialization.jsonObject(with:data) as? [String:Any],envelope["ok"] as? Bool == true,
              let result=envelope["result"] as? [String:Any] else{return false}
        return result["ready"] as? Bool == true
        #else
        return false
        #endif
    }
    static var available: Bool {
        #if canImport(ParanoidNode)
        return true
        #else
        return false
        #endif
    }
    static func call(_ request:[String:Any]) throws -> [String:Any] {
        #if canImport(ParanoidNode)
        // Build 237 (owner's recording: Review sat on "Preparing payment…" for 15 s right after switching wallets): a plan
        // from this phone's saved verified data reads only saved files, never the State database this lock protects, so
        // it no longer waits here for a chain check to finish. A live plan still takes the lock as before.
        let cachedPlan = request["op"] as? String == "payment_plan" && request["use_cached"] as? Bool == true
        // Build 39/238 (owner's Speed and health: "Tokens and NFTs read" took as long as the chain check beside it, 5 to
        // 37 s): the node engine now guards the asset State database itself, for exactly as long as it is open. So a
        // token/NFT, market, collection or listing read no longer waits here for a whole chain check, as long as this
        // phone's saved chain is already verified in this process (asked first, a local check). Otherwise it waits
        // its turn exactly as before.
        let stateRead = (request["op"] as? String).map { nativeStateReads.contains($0) } ?? false
        let needsState = !cachedPlan && !(stateRead && stateReady(request)) && ((request["op"] as? String).map { nativeStateOperations.contains($0) } ?? false)
        if needsState { nativeStateLock.lock() }
        defer { if needsState { nativeStateLock.unlock() } }
        var request=request
        request["rpc_endpoints_extra"]=NodeEndpoints.extra
        if request["op"] as? String == "broadcast_send" {request["direct_peers"]=NodeEndpoints.directPeers}
        if PrivacyLevel.peerWallet,let op=request["op"] as? String,NodeEndpoints.paranoidOperations.contains(op) {request["paranoid_mode"]=true}
        let bytes=try JSONSerialization.data(withJSONObject:request)
        let pointer=bytes.withUnsafeBytes { raw in paranoid_node_call(raw.bindMemory(to:UInt8.self).baseAddress,bytes.count) }
        guard let pointer else { throw AppFailure("No node response.") };defer{paranoid_node_free(pointer)}
        let data=Data(bytes:pointer,count:strlen(pointer))
        guard let envelope=try JSONSerialization.jsonObject(with:data) as? [String:Any] else {throw AppFailure("Invalid on-device node response.")}
        guard envelope["ok"] as? Bool == true,let result=envelope["result"] as? [String:Any] else {
            let detail=(envelope["error"] as? String).flatMap{$0.count<=360 && !$0.contains("\n") ? $0 : nil}
            throw AppFailure(detail ?? "Node verification failed or was paused. No verified state was advanced.")
        }
        return result
        #else
        throw AppFailure("On-device node framework is not linked.")
        #endif
    }
}
/// Node calls block their thread, some for minutes (they queue behind the single network worker). They run on
/// their own GCD threads, never on Swift's small cooperative thread pool: several waiting calls there used to
/// starve every other async task in the app until it was restarted (screens and Send seemed frozen).
enum NodeWork {
    static let queue = DispatchQueue(label: "parano1d.node-work", qos: .userInitiated, attributes: .concurrent)
    struct Pending<T> {
        let operation: @Sendable () -> T
        var value: T { get async { await withCheckedContinuation { done in NodeWork.queue.async { done.resume(returning: operation()) } } } }
    }
    struct PendingThrowing<T> {
        let operation: @Sendable () throws -> T
        var value: T { get async throws { try await withCheckedThrowingContinuation { done in NodeWork.queue.async { done.resume(with: Result { try operation() }) } } } }
    }
    static func detached<T>(priority: TaskPriority? = nil, operation: @escaping @Sendable () -> T) -> Pending<T> { Pending(operation: operation) }
    static func detached<T>(priority: TaskPriority? = nil, operation: @escaping @Sendable () throws -> T) -> PendingThrowing<T> { PendingThrowing(operation: operation) }
}
@MainActor final class DeviceNode:ObservableObject {
    @Published var phase="Stopped"
    @Published var verifiedHeight:UInt64? {
        // Build 128: history marks a stake unlocked from the last block this phone verified.
        didSet { if let height=verifiedHeight {StakeUnlock.tip=height} }
    }
    @Published var verifiedHash:String?
    @Published private(set) var nativeStateHeight:UInt64?
    @Published private(set) var nativeStateHash:String?
    @Published private(set) var nativeStateIssue:String?
    @Published var error:String?
    @Published private(set) var balanceOwner:String?
    @Published private(set) var balanceMicronoid:String?
    @Published private(set) var balanceHeight:UInt64?
    @Published private(set) var balanceCheckedAt:Date?
    @Published private(set) var balanceProofsVerified=false
    @Published private(set) var lastBalance:LastBalanceSnapshot?
    func restoreLastBalance(_ snapshot:LastBalanceSnapshot?,owner:String) {
        guard let snapshot,snapshot.valid(for:owner) else{return}
        if lastBalance?.owner != owner || snapshot.verifiedAt >= (lastBalance?.verifiedAt ?? .distantPast) {lastBalance=snapshot}
    }
    /// Build 237 (owner's recording: Home said 19.99 available but Max sent 15): this wallet's verified coins (slot →
    /// micronoid) from the last full balance check, so screens can show exactly what can be sent right now.
    @Published private(set) var balanceCoins:[UInt64:UInt64]?
    static func coins(_ raw:Any?) -> [UInt64:UInt64]? {
        guard let list=raw as? [[Any]] else{return nil}
        var coins:[UInt64:UInt64]=[:]
        for pair in list.prefix(4096) {
            guard pair.count==2,let slot=(pair[0] as? NSNumber)?.uint64Value,let amount=UInt64(pair[1] as? String ?? "") else{return nil}
            coins[slot]=amount
        }
        return coins
    }
    /// Micronoid in verified coins that no pending payment is using. A pending payment holds the whole coins it spends;
    /// what it gives back as change is a new coin that only exists once it confirms.
    static func spendable(coins:[UInt64:UInt64],excluding held:Set<UInt64>) -> UInt64 {
        coins.reduce(UInt64(0)) { sum,coin in held.contains(coin.key) ? sum : sum.addingReportingOverflow(coin.value).partialValue }
    }
    func spendableNow(owner:String,excluding held:Set<UInt64>) -> UInt64? {
        guard balanceOwner==owner,balanceProofsVerified,let coins=balanceCoins else{return nil}
        return Self.spendable(coins:coins,excluding:held)
    }
    /// A balance this phone verified in the last five minutes and saved (for example from the check of your other
    /// wallets), shown as verified while the next check runs instead of flipping to "last verified".
    func freshSavedBalance(for owner:String) -> LastBalanceSnapshot? {
        guard let saved=lastBalance,saved.valid(for:owner),(0..<300).contains(Date().timeIntervalSince(saved.verifiedAt)) else{return nil}
        return saved
    }
    /// Block times from this phone's own verified chain headers (build 237), for history rows that only know their block.
    func blockTimes(_ heights:[UInt64]) async -> [UInt64:Double] {
        guard enabled,DeviceNodeBridge.available,!heights.isEmpty,
              let base=try? FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:false).appendingPathComponent("VerifiedNode",isDirectory:true) else{return [:]}
        let request:[String:Any]=["op":"block_times","heights":Array(heights.prefix(200)),"data_dir":base.path]
        let result=await NodeWork.detached(priority:.utility){try? DeviceNodeBridge.call(request)}.value
        guard let times=result?["times"] as? [String:Any] else{return [:]}
        var found:[UInt64:Double]=[:]
        for (key,value) in times { if let height=UInt64(key),let time=(value as? NSNumber)?.doubleValue,time>0 {found[height]=time} }
        return found
    }
    func balance(for owner:String)->String? {
        guard enabled,phase=="Verified boundary",balanceProofsVerified,
              balanceOwner==owner,let raw=balanceMicronoid,
              let balanceHeight,let verifiedHeight,balanceHeight==verifiedHeight,
              let checked=balanceCheckedAt,Date().timeIntervalSince(checked)>=0,
              Date().timeIntervalSince(checked)<120 else{return nil}
        return Amounts.format(raw)
    }
    func resetWallet() {
        pause();lastAttempt = .distantPast
        clearRetry()
        balanceOwner=nil;balanceMicronoid=nil;balanceHeight=nil;balanceCheckedAt=nil;balanceProofsVerified=false;balanceCoins=nil
        nativeStateHeight=nil;nativeStateHash=nil;nativeStateIssue=nil
        lastBalance=nil;sourceCheck=nil
    }
    @Published var enabled=(UserDefaults.standard.object(forKey: "deviceNodeEnabled") as? Bool) ?? DeviceNodeBridge.available {
        didSet { UserDefaults.standard.set(enabled,forKey:"deviceNodeEnabled");if !enabled {pause()} }
    }
    var transactionFlowActive=false
    /// Build 235: a new payment is being filled in or reviewed on Send with the app in front, so the person's own Review comes before
    /// background receipt checks and resends (which otherwise held the node and made Review wait up to minutes).
    /// Set by Send while a new payment is filled in or reviewed; cleared once it is sent or the screen closes.
    /// A form left filled in stops counting after 5 minutes, so receipt checks never pause for long.
    var composingPayment=false { didSet { if composingPayment {composingAt=Date()} } }
    private var composingAt=Date.distantPast
    var userTransactionFirst:Bool {
        transactionFlowActive && composingPayment && Date().timeIntervalSince(composingAt)<300 && UIApplication.shared.applicationState == .active
    }
    /// Payment or review steps waiting for a running chain check; no new automatic check starts meanwhile.
    private var paymentWaiters=0
    /// What a payment or review step is doing right now, shown under its progress spinner.
    @Published private(set) var paymentStage:String?
    @Published private(set) var running=false
    @Published private(set) var syncStartedAt:Date?
    @Published private(set) var syncStage:String?
    private var lastAttempt=Date.distantPast
    @Published private(set) var retryAt:Date?
    @Published private(set) var consecutiveFailures=0
    private var lastProgressPoll=Date.distantPast
    @Published var verifiedAt:Date?
    /// Build 101/298: when a full chain check with peers last finished (not a local receipt read). Token actions plan from it if recent.
    var chainSyncedAt:Date?
    private var session=UUID()
    private var activeSyncSession:UUID?
    private func scheduleRetry(_ failure:Error) {
        // Build 236: no internet is not a verification failure. Nothing is shown as failed and nothing is counted; the
        // header shows Offline, and the check runs again as soon as the network is back.
        if !NetworkReach.shared.online {
            consecutiveFailures=0; retryAt=Date().addingTimeInterval(20); error=nil
            phase=verifiedHeight != nil ? "Verified boundary" : "Paused"
            return
        }
        consecutiveFailures=min(consecutiveFailures+1,8)
        // Build 231: a check that keeps failing usually means the peer connection is gone. Start a fresh one before the
        // 2nd retry and every third failure after that, so the node recovers by itself instead of waiting for a relaunch.
        if consecutiveFailures == 2 || (consecutiveFailures > 2 && consecutiveFailures % 3 == 2) {reconnect(reason:"repeated failures")}
        // Build 236 (owner: "I switched from cellular to Wi-Fi, I think that caused this"): one failed check is usually a
        // dropped connection (a network switch, a peer that went away). The first failure starts a fresh connection and
        // tries again in a few seconds without showing "Needs attention"; a second failure in a row is shown as before.
        if consecutiveFailures == 1 {
            reconnect(reason:"first failure")
            retryAt=Date().addingTimeInterval(3); lastAttempt = .distantPast
            error=nil; phase=verifiedHeight != nil ? "Verified boundary" : "Paused"
            return
        }
        retryAt=Date().addingTimeInterval(min(30.0 * pow(2.0,Double(consecutiveFailures-1)),300.0))
        error=failure.localizedDescription
        phase="Error"
    }
    private func scheduleBalanceRetry(_ failure:Error) {
        scheduleRetry(failure)
        // The fallback produced a verified header boundary. Balance discovery
        // failed separately; retain the truthful chain status and retry both.
        phase="Verified boundary"
    }
    private func clearRetry() {
        consecutiveFailures=0
        retryAt=nil
    }
    func verifyReceipt(_ hex:String, transactionID:String) async throws -> VerifiedReceipt {
        yieldRoutineCheck()
        guard enabled,DeviceNodeBridge.available,!running else { throw AppFailure("Turn on the on-device node and wait for its current check to finish.") }
        let receipt=try ReceiptInput(hex:hex,transactionID:transactionID)
        guard let artifacts=Bundle.main.url(forResource:"NodeParameters",withExtension:nil) else { throw AppFailure("Node verification parameters are missing.") }
        let directory=try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:false).appendingPathComponent("VerifiedNode",isDirectory:true)
        let token=session;running=true
        defer { running=false }
        _=try DeviceNodeBridge.call(["op":"node_active","active":true])
        let result=await NodeWork.detached(priority:.utility) {
            Result { try DeviceNodeBridge.call(["op":"receipt_check","receipt_hex":receipt.hex,"expected_txid":receipt.transactionID,"artifacts":artifacts.path,"data_dir":directory.path]) }
        }.value
        guard token==session,!Task.isCancelled else { throw CancellationError() }
        return try VerifiedReceipt(result:result.get(),expectedID:receipt.transactionID)
    }
    /// Explicit network action: collect a receipt, synchronize, then independently verify.
    /// Build 129 (owner, 22 Dec: receipts not clearing "automatically or at all often enough"): instead of failing at
    /// once when another check holds the verifier, wait for it (up to `seconds`). A routine chain check gives way.
    func waitForIdle(seconds:Double) async -> Bool {
        let end=Date().addingTimeInterval(seconds)
        while running && !routineCheckRunning {
            guard Date()<end,!Task.isCancelled else{return false}
            try? await Task.sleep(nanoseconds:500_000_000)
        }
        return enabled && DeviceNodeBridge.available
    }
    /// `synchronize: false` skips the chain step when this pass already brought the chain up to date (build 129); the
    /// receipt is still checked against the phone's own verified chain, and a payment in a newer block simply waits.
    func fetchSettlement(transactionID:String,synchronize:Bool=true) async throws -> (String,VerifiedReceipt?,String?) {
        if !boundaryStale { yieldRoutineCheck() }
        guard enabled,DeviceNodeBridge.available,!running else{throw AppFailure("Wait for node verification to finish, then retry.")}
        guard transactionID.count==64,Data(hex:transactionID)?.count==32 else{throw AppFailure("Invalid transaction ID.")}
        guard let artifacts=Bundle.main.url(forResource:"NodeParameters",withExtension:nil) else{throw AppFailure("Verification parameters are missing.")}
        let directory=try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:true).appendingPathComponent("VerifiedNode",isDirectory:true)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication])
        let token=session;running=true;defer{running=false}
        _=try DeviceNodeBridge.call(["op":"node_active","active":true])
        let outcome=await NodeWork.detached(priority:.utility) {
            Result { () throws -> [String:Any] in
                // The saved copy is only a cache: if it can't be opened, look the payment up instead.
                let store=try? ReceiptStore.device()
                var evidence=(try? store?.load(transactionID)) ?? nil
                if let cached=evidence,
                   let checked=try? DeviceNodeBridge.call(["op":"receipt_check","receipt_hex":cached.hex,"expected_txid":transactionID,"artifacts":artifacts.path,"data_dir":directory.path]),
                   let verified=try? VerifiedReceipt(result:checked,expectedID:transactionID),verified.finalized {
                    return ["stage":"included","receipt":checked,"receipt_hex":cached.hex]
                }
                if evidence==nil {
                    // Build 100/297 (owner's stake stuck on "18 of 18", 14 Dec): our node's RPC serves a bare block without
                    // native-asset openings, so a block holding a token lock can't be decoded from it (MissingOpening). Then
                    // the same lookup is made once from mainnet peers, which send the whole block body. Either answer is still
                    // checked by the receipt check below against this phone's own verified chain.
                    let location:[String:Any]
                    do { location=try DeviceNodeBridge.call(["op":"transaction_status","txid":transactionID]) }
                    catch where error.localizedDescription.contains("MissingOpening") {
                        location=try DeviceNodeBridge.call(["op":"transaction_status","txid":transactionID,"paranoid_mode":true,
                                                            "artifacts":artifacts.path,"data_dir":directory.path])
                    }
                    guard location["txid"] as? String==transactionID,let stage=location["stage"] as? String else{throw AppFailure("Transaction lookup identity mismatch.")}
                    if stage != "included" {
                        guard ["unknown","in_mempool","body_pruned"].contains(stage) else{throw AppFailure("Unknown transaction status.")}
                        return ["stage":stage]
                    }
                    guard let hex=location["receipt_hex"] as? String else{throw AppFailure("Transaction lookup returned no receipt.")}
                    evidence=try ReceiptInput(hex:hex,transactionID:transactionID)
                }
                guard let receipt=evidence else{throw AppFailure("Receipt is unavailable.")}
                let synchronized=synchronize ? try DeviceNodeBridge.call(["op":"sync_once","artifacts":artifacts.path,"data_dir":directory.path]) : [:]
                let checked=try DeviceNodeBridge.call(["op":"receipt_check","receipt_hex":receipt.hex,"expected_txid":transactionID,"artifacts":artifacts.path,"data_dir":directory.path])
                _=try VerifiedReceipt(result:checked,expectedID:transactionID)
                // The receipt is already verified; saving a copy is only a cache, so a full
                // receipt store must never turn a confirmed payment back into "unknown".
                try? store?.save(receipt)
                return ["stage":"included","receipt":checked,"receipt_hex":receipt.hex,"verified":synchronized["verified"] ?? [:]]
            }
        }.value
        guard token==session,!Task.isCancelled else{throw CancellationError()}
        var result:[String:Any]
        do {result=try outcome.get()}
        catch {
            // A lookup failure must still allow the independent phone verifier
            // to advance and test the signed epoch's finalized boundary.
            result=["stage":"lookup_unavailable"]
        }
        if let stage=result["stage"] as? String,["unknown","body_pruned","in_mempool","lookup_unavailable"].contains(stage),
           let gateway=GatewayConfiguration.saved {
            // The configured full node may retain a body absent from the public RPC.
            // Its response is untrusted until the Rust verifier checks the block,
            // transaction commitment, receipt and accepted local chain.
            let evidence=try? await GatewayClient(gateway).query(["kind":"payment_evidence","txid":transactionID])
            guard token==session,!Task.isCancelled else{throw CancellationError()}
            if evidence?["stage"] as? String == "evidence",
               let location=evidence?["location"] as? [String:Any],
               let block=evidence?["block_hex"] as? String {
                let collected=await NodeWork.detached(priority:.utility) {
                    Result { () throws -> [String:Any] in
                        let found=try DeviceNodeBridge.call(["op":"transaction_evidence","txid":transactionID,"location":location,"block_hex":block])
                        guard found["txid"] as? String==transactionID,found["stage"] as? String=="included",
                              let hex=found["receipt_hex"] as? String else{throw AppFailure("Full node evidence did not identify this payment.")}
                        let receipt=try ReceiptInput(hex:hex,transactionID:transactionID)
                        let synchronized=try DeviceNodeBridge.call(["op":"sync_once","artifacts":artifacts.path,"data_dir":directory.path])
                        let checked=try DeviceNodeBridge.call(["op":"receipt_check","receipt_hex":receipt.hex,"expected_txid":transactionID,"artifacts":artifacts.path,"data_dir":directory.path])
                        _=try VerifiedReceipt(result:checked,expectedID:transactionID)
                        try? ReceiptStore.device().save(receipt) // cache only; see above
                        return ["stage":"included","receipt":checked,"receipt_hex":receipt.hex,"verified":synchronized["verified"] ?? [:]]
                    }
                }.value
                guard token==session,!Task.isCancelled else{throw CancellationError()}
                if let verifiedEvidence=try? collected.get() {result=verifiedEvidence}
                else {result["stage"]="lookup_unavailable"}
            } else if let alternate=evidence?["stage"] as? String,["unknown","body_pruned"].contains(alternate) {
                result["stage"]=alternate
            }
        }
        if result["receipt"] == nil {
            // Receipt lookup can return unknown while the accepted phone boundary
            // remains old. Advance it before the caller checks verified expiry.
            // This does not assert that the payment failed or clear its journal.
            let refreshed=await NodeWork.detached(priority:.utility) {
                Result { try DeviceNodeBridge.call(["op":"sync_once","artifacts":artifacts.path,"data_dir":directory.path]) }
            }.value
            guard token==session,!Task.isCancelled else{throw CancellationError()}
            if let updated=try? refreshed.get(),
               let state=updated["verified"] as? [String:Any],
               let height=state["height"] as? NSNumber,let hash=state["block_hash"] as? String {
                verifiedHeight=height.uint64Value;verifiedHash=hash;verifiedAt=Date();phase="Verified boundary";error=nil
            }
        }
        if let checked=result["receipt"] as? [String:Any] {
            let receipt=try VerifiedReceipt(result:checked,expectedID:transactionID)
            if let state=result["verified"] as? [String:Any],let height=state["height"] as? NSNumber,let hash=state["block_hash"] as? String {
                verifiedHeight=height.uint64Value;verifiedHash=hash;verifiedAt=Date();phase="Verified boundary";error=nil
            }
            return (receipt.finalized ? "Finalized" : "Included",receipt,result["receipt_hex"] as? String)
        }
        return (result["stage"] as? String ?? "unknown",nil,nil)
    }
    /// `quiet` (build 230, background plan while typing): never interrupts or waits for a chain check, shows no step
    /// text and records no step time. It simply doesn't run if the node is busy.
    func paymentOperation(_ input:[String:Any],quiet:Bool=false) async throws -> [String:Any] {
        guard enabled,DeviceNodeBridge.available else{throw AppFailure("Turn on the on-device node first.")}
        if quiet {
            // Build 236: a plan from saved verified data runs beside a chain check (the node engine keeps them apart).
            guard input["op"] as? String=="payment_plan",input["use_cached"] as? Bool==true,
                  let artifacts=Bundle.main.url(forResource:"NodeParameters",withExtension:nil) else{throw AppFailure("Node busy.")}
            let directory=try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:true).appendingPathComponent("VerifiedNode",isDirectory:true)
            var request=input;request["artifacts"]=artifacts.path;request["data_dir"]=directory.path
            // No `running` flag: the header must not flash "Verifying" for a background plan. The Rust side runs it
            // on the same node worker, one step at a time, so it can't overlap a chain check.
            let token=session
            let result=await NodeWork.detached(priority:.utility){Result{try DeviceNodeBridge.call(request)}}.value
            guard token==session,!Task.isCancelled else{throw CancellationError()}
            return try result.get()
        }
        // A routine chain check may be running (a synced node checks about every 30 seconds).
        // Wait for it to finish instead of failing, and hold off new automatic checks meanwhile.
        defer{paymentStage=nil}
        WalletState.paymentStepsRunning+=1
        defer{WalletState.paymentStepsRunning-=1}
        let started=Date()
        // Something the person asked for (a send, an NFT review) goes before a routine background check:
        // that check is cancelled and simply runs again afterwards.
        // Build 91/289 (owner 13 Dec: the approval screen sat on "Checking the latest block…"): a chain check that
        // started in the last 30 s, usually the one the app starts as it opens, is finished and its result used, not
        // thrown away and started again. An older one is still set aside as before.
        if let began=syncStartedAt,routineCheckRunning,Date().timeIntervalSince(began)<30 {} else { yieldRoutineCheck() }
        if running {
            paymentStage="Waiting for the node's current chain check to finish…"
            paymentWaiters+=1;defer{paymentWaiters-=1}
            let deadline=Date().addingTimeInterval(180)
            while running && Date()<deadline {
                try await Task.sleep(nanoseconds:300_000_000)
            }
        }
        guard !running else{throw AppFailure("The on-device node is still checking the chain. Try again in a minute.")}
        guard let op=input["op"] as? String,["payment_plan","payment_epoch_check","broadcast_send","native_submit","native_prepare","native_planning_probe","transaction_status","settle_payment","verify_parent","expire_payment","payment_outcome","market_history","guardian_chain","guardian_find","guardian_send"].contains(op) else{throw AppFailure("Unsupported node action.")}
        guard let artifacts=Bundle.main.url(forResource:"NodeParameters",withExtension:nil) else{throw AppFailure("Verification parameters are missing.")}
        let directory=try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:true).appendingPathComponent("VerifiedNode",isDirectory:true)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication])
        var request=input;request["artifacts"]=artifacts.path;request["data_dir"]=directory.path
        switch op {
        case "verify_parent": paymentStage=PrivacyLevel.peerWallet ? "Checking the latest block with mainnet peers…" : "Checking the latest block…"
        case "native_prepare","payment_plan": paymentStage="Preparing the exact terms…"
        case "broadcast_send","native_submit","guardian_send": paymentStage="Sending…"
        case "guardian_chain","guardian_find": paymentStage="Checking your vault…"
        case "transaction_status","settle_payment","payment_outcome": paymentStage="Checking the transaction…"
        default: paymentStage="Working…"
        }
        let token=session;running=true;defer{running=false}
        _=try DeviceNodeBridge.call(["op":"node_active","active":true])
        let began=Date()
        let result=await NodeWork.detached(priority:.userInitiated){Result{try DeviceNodeBridge.call(request)}}.value
        if case .success(let value) = result {
            // Build 231: Review shows where its time went (checking saved chain data vs planning the payment).
            var detail:String?
            if let t=value["timing"] as? [String:Any],let data=(t["data_ms"] as? NSNumber)?.doubleValue,let plan=(t["plan_ms"] as? NSNumber)?.doubleValue {
                detail=String(format:"Chain data %.1f s · planning %.1f s",data/1000,plan/1000)+((t["cached"] as? Bool)==true ? " · from saved proofs" : " · live")
            }
            PaymentTiming.record(op:op,waited:began.timeIntervalSince(started),took:Date().timeIntervalSince(began),ok:true,detail:detail)
        }
        else if case .failure(let failure) = result, op=="expire_payment",
                ["not behind verified finality","No pending payment","Only unresolved authorizations"].contains(where:{ failure.localizedDescription.contains($0) || String(describing:failure).contains($0) }) {
            // Build 231/236: "not expired yet" (still inside its window) and "already settled" are normal answers, not failures.
        }
        else if case .failure(let failure) = result {
            // Build 236: show why a step failed in Speed and health, so failed checks can be explained. Long hex runs
            // (payment or block identities) are shortened; error texts never contain keys or full addresses.
            PaymentTiming.record(op:op,waited:began.timeIntervalSince(started),took:Date().timeIntervalSince(began),ok:false,detail:PaymentTiming.reason(failure))
        }
        guard token==session,!Task.isCancelled else{throw CancellationError()}
        return try result.get()
    }
    /// Build 230: in Fast mode, after a verified balance, ask the public Parano1d node which coins this wallet has and
    /// compare with our node (at most every 10 minutes). The phone already verifies every coin it's shown; this catches
    /// a node that leaves coins out. Read-only; nothing is shown as a balance from it.
    struct SourceCheck { let at:Date; let agree:Bool; let coins:Int }
    @Published private(set) var sourceCheck:SourceCheck?
    private var sourceCheckRunning=false
    func crossCheckIfDue(owner:String) {
        guard enabled,DeviceNodeBridge.available,!PrivacyLevel.peerWallet,!sourceCheckRunning,AddressValidator.valid(owner),
              Date().timeIntervalSince(sourceCheck?.at ?? .distantPast)>600 || sourceCheck?.agree == false else{return}
        if let last=sourceCheck,!last.agree,Date().timeIntervalSince(last.at)<120 {return}
        sourceCheckRunning=true
        let token=session
        Task {
            defer{sourceCheckRunning=false}
            let result=await NodeWork.detached(priority:.utility){try? DeviceNodeBridge.call(["op":"source_crosscheck","owner":owner])}.value
            guard token==session,balanceOwner==owner,let result,result["checked"] as? Bool==true,let agree=result["agree"] as? Bool else{return}
            sourceCheck=SourceCheck(at:Date(),agree:agree,coins:(result["coins"] as? NSNumber)?.intValue ?? 0)
        }
    }
    private var backgroundedAt:Date?
    /// Build 233 (owner: "switching wallets … do all wallets during the main sync"): this master key's other wallets.
    var otherWallets:[String]=[]
    /// Build 38/237: wallet names for alerts about wallets that aren't the open one.
    var otherWalletNames:[String:String]=[:]
    private var otherWalletsCheckedAt:[String:Date]=[:]
    private var otherWalletsRunning=false
    /// Build 236 (owner: "make wallets sync and verify in sync even when just one is open"): right after the open wallet's
    /// balance is verified, the other wallets' balances are verified against the same chain this phone just checked and
    /// saved, so switching wallets shows a verified balance at once. This uses a light check (coin proofs against headers
    /// the phone already verified; no extra chain check), off the network line, so it never delays a payment. Fast mode
    /// only (in Parano1d mode each wallet is read on its own, so peers don't see your wallets together); at most once a
    /// minute per wallet; paused while a payment is being made.
    private func refreshOtherWallets(after main:String) {
        guard enabled,DeviceNodeBridge.available,!PrivacyLevel.peerWallet,!otherWalletsRunning else{return}
        let due=Self.dueOrder(otherWallets.filter { $0 != main && AddressValidator.valid($0) },checked:otherWalletsCheckedAt,now:Date())
        guard !due.isEmpty else{return}
        Task { await lightCheck(due) }
    }
    /// Build 39/238 (owner: alerts "when app is closed"): after iOS's background refresh has checked the chain, every
    /// wallet (the open one too) gets the same light verified balance check, so a deposit can alert without the app
    /// being opened. iOS decides when background refresh runs; it never runs after the app is force-quit.
    func checkWalletsInBackground() async {
        guard enabled,DeviceNodeBridge.available,!PrivacyLevel.peerWallet,!otherWalletsRunning else{return}
        await lightCheck(Self.dueOrder(otherWallets.filter { AddressValidator.valid($0) },checked:otherWalletsCheckedAt,now:Date(),minimumGap:0))
    }
    /// Build 142 (owner 24 Dec: "when one wallet synchronizes they all do"): each pass checks up to 8 wallets, so the
    /// ones checked longest ago (or never) go first. With more than 9 wallets the same first 8 used to be checked every
    /// time and the rest never were.
    nonisolated static func dueOrder(_ wallets:[String],checked:[String:Date],now:Date,minimumGap:TimeInterval=60)->[String] {
        var seen=Set<String>()
        return wallets.filter { seen.insert($0).inserted && now.timeIntervalSince(checked[$0] ?? .distantPast)>minimumGap }
            .enumerated().sorted { a,b in
                let x=checked[a.element] ?? .distantPast,y=checked[b.element] ?? .distantPast
                return x == y ? a.offset<b.offset : x<y
            }.map(\.element)
    }
    /// One address's balance, proved on this phone, with its block (Guardian's tripwire, build 163). nil: couldn't look now.
    func provenBalance(of address:String) async -> (UInt64,UInt64)? {
        guard enabled,DeviceNodeBridge.available,!PrivacyLevel.peerWallet,!UserDefaults.standard.bool(forKey:"offlineMode"),AddressValidator.valid(address),
              let artifacts=Bundle.main.url(forResource:"NodeParameters",withExtension:nil),
              let base=try? FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:false).appendingPathComponent("VerifiedNode",isDirectory:true) else{return nil}
        let request:[String:Any]=["op":"wallet_balance_light","artifacts":artifacts.path,"data_dir":base.path,"owner":address],token=session
        let result=await NodeWork.detached(priority:.utility){try? DeviceNodeBridge.call(request)}.value
        guard token==session,let result,result["owner"] as? String==address,result["proofs_verified"] as? Bool==true,
              let amount=(result["amount_micronoid"] as? String).flatMap({UInt64($0)}),let height=(result["balance_height"] as? NSNumber)?.uint64Value,height>0 else{return nil}
        return (amount,height)
    }
    private func lightCheck(_ due:[String]) async {
        guard !otherWalletsRunning,!due.isEmpty,
              let artifacts=Bundle.main.url(forResource:"NodeParameters",withExtension:nil),
              let base=try? FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:false).appendingPathComponent("VerifiedNode",isDirectory:true) else{return}
        otherWalletsRunning=true
        let token=session
        do {
            defer{otherWalletsRunning=false}
            for address in due.prefix(8) {
                guard token==session,WalletState.paymentStepsRunning==0,!userTransactionFirst,!PrivacyLevel.peerWallet else{return}
                let request:[String:Any]=["op":"wallet_balance_light","artifacts":artifacts.path,"data_dir":base.path,"owner":address]
                let result=await NodeWork.detached(priority:.utility){try? DeviceNodeBridge.call(request)}.value
                otherWalletsCheckedAt[address]=Date()
                guard token==session,let result,result["owner"] as? String==address,result["proofs_verified"] as? Bool==true,
                      let amount=result["amount_micronoid"] as? String,Amounts.format(amount) != nil,
                      let height=(result["balance_height"] as? NSNumber)?.uint64Value,
                      let hash=result["block_hash"] as? String,hash.count==64 else{continue}
                let snapshot=LastBalanceSnapshot(owner:address,micronoid:amount,height:height,blockHash:hash,verifiedAt:Date())
                if snapshot.valid(for:address) {try? await LastBalanceStore.shared.save(snapshot)}
                // Build 38/237 (owner: "wallet 2 should notify a deposit even when I'm open on wallet 1"): the same
                // verified-balance alert the open wallet gets, named with the wallet it belongs to.
                if snapshot.valid(for:address) {WalletActivityNotifications.observeVerifiedBalance(owner:address,micronoid:amount,height:height,label:otherWalletNames[address])}
            }
        }
    }
    init() {
        VerifiedSeal.install()
        NotificationCenter.default.addObserver(forName:NetworkReach.changed,object:nil,queue:.main) {[weak self] _ in
            Task {@MainActor in self?.networkChanged()}
        }
        NotificationCenter.default.addObserver(forName:UIApplication.didEnterBackgroundNotification,object:nil,queue:.main) {[weak self] _ in
            Task {@MainActor in self?.backgroundedAt=Date()}
        }
        NotificationCenter.default.addObserver(forName:UIApplication.willEnterForegroundNotification,object:nil,queue:.main) {[weak self] _ in
            Task {@MainActor in
                guard let self,let since=self.backgroundedAt,Date().timeIntervalSince(since)>300 else{return}
                self.reconnect(reason:"back from background")
            }
        }
    }
    private var lastReconnect=Date.distantPast
    /// Build 231: drop the current peer connection so the next chain check dials mainnet fresh (what a relaunch does).
    /// Never during a payment step or a running check, and at most once every 20 seconds.
    /// Build 236: the network changed (Wi-Fi ↔ cellular). A chain check still running on the old connection can't
    /// finish, so it is stopped without counting as a failure, a fresh connection is started, and the check runs again
    /// in a couple of seconds. A payment step that is running is never interrupted.
    private var lastNetworkChange=Date.distantPast
    func networkChanged() {
        guard enabled,WalletState.paymentStepsRunning==0 else{return}
        // Two radios settling can report several changes in a row. Only the first in 20 seconds acts, so the check it
        // restarted is never cancelled by the next report.
        guard Date().timeIntervalSince(lastNetworkChange)>20 else{return}
        lastNetworkChange=Date()
        if routineCheckRunning { pause() }
        reconnect(reason:"network changed")
        if phase == "Error" { error=nil; phase=verifiedHeight != nil ? "Verified boundary" : "Paused"; consecutiveFailures=0 }
        retryAt=Date().addingTimeInterval(2); lastAttempt = .distantPast
    }
    func reconnect(reason:String) {
        guard enabled,DeviceNodeBridge.available,!running,WalletState.paymentStepsRunning==0,
              Date().timeIntervalSince(lastReconnect)>20 else{return}
        lastReconnect=Date()
        Task.detached(priority:.utility) {_ = try? DeviceNodeBridge.call(["op":"node_reconnect"])}
        if retryAt != nil {retryAt=Date().addingTimeInterval(2)}
    }
    private var lastPrefetch=Date.distantPast
    /// Opening Send reads the peers' pending list ahead of Review and keeps the peer connection warm, so Review
    /// opens quickly. Read-only: nothing is planned, reserved or signed, and Review still checks everything.
    func prefetchPayment() {
        guard enabled,DeviceNodeBridge.available,!running,verifiedHeight != nil,Date().timeIntervalSince(lastPrefetch)>15,
              let artifacts=Bundle.main.url(forResource:"NodeParameters",withExtension:nil) else{return}
        lastPrefetch=Date()
        let request:[String:Any]=["op":"payment_prefetch","artifacts":artifacts.path]
        Task {
            let began=Date()
            let ok=await NodeWork.detached(priority:.utility){(try? DeviceNodeBridge.call(request)) != nil}.value
            PaymentTiming.record(op:"payment_prefetch",waited:0,took:Date().timeIntervalSince(began),ok:ok)
        }
    }
    /// True while the node runs its routine background chain check (not a payment or settlement step).
    var routineCheckRunning:Bool { running && activeSyncSession != nil }
    /// Payments waiting for verified settlement. While set, no routine check starts: the settlement check
    /// verifies the chain itself, and routine checks used to keep the node busy so settlement never got a turn.
    var settlementDue=false
    /// The last verified boundary is over two minutes old. A due settlement no longer blocks
    /// routine checks then: settlement needs a newer boundary, so blocking them left the node "Paused" for hours.
    var boundaryStale:Bool { guard let at=verifiedAt else{return true}; return !(0..<120).contains(Date().timeIntervalSince(at)) }
    /// Build 231 (owner: "the review button took forever"): Review may plan from this phone's saved verified data when
    /// it is under 15 minutes old, including right after reopening the app (before the first new chain check finishes).
    /// The saved proofs are verified again when used; approval still checks the latest block before signing; and if the
    /// saved data can't be used, Review plans live as before.
    var savedPlanningUsable:Bool {
        if !boundaryStale {return true}
        guard let at=lastBalance?.verifiedAt else{return false}
        return (0..<900).contains(Date().timeIntervalSince(at))
    }
    /// Owner, 1 Dec: "Preparing payment … takes forever". Prepare is fast only while the verified boundary is under
    /// two minutes old (it plans from it); after that it must verify the chain first. While a send screen is open,
    /// refresh the boundary in the background once it is 75 s old, so Prepare nearly always finds a fresh one.
    var boundaryAging:Bool { guard let at=verifiedAt else{return true}; return !(0..<75).contains(Date().timeIntervalSince(at)) }
    /// Cancels a routine background check so the person's action or a settlement check can run now.
    func yieldRoutineCheck() {
        guard routineCheckRunning else{return}
        pause()
        _ = try? DeviceNodeBridge.call(["op":"node_active","active":true])
    }
    // MARK: Keeping a chain check through app lock and brief backgrounding (build 236)
    /// Owner, 2 Dec: "twice now it has locked during a sync and lost progress". A chain check uses only public chain data
    /// (no keys), so the app lock no longer cancels one that is running: it finishes behind the lock screen and its
    /// result is kept. No new check starts while locked.
    func pauseUnlessChainCheck() { if routineCheckRunning {return}; pause() }
    private var backgroundHold:UIBackgroundTaskIdentifier = .invalid
    /// Leaving the app for a moment no longer throws a running chain check away: iOS is asked for the short time it
    /// allows (about 30 s) to finish it. If that time runs out first, the check is paused as before.
    func pauseForBackground() {
        guard routineCheckRunning else { pause(); return }
        guard backgroundHold == .invalid else {return}
        backgroundHold=UIApplication.shared.beginBackgroundTask(withName:"Finish chain check") { [weak self] in
            Task { @MainActor in self?.endBackgroundHold(expired:true) }
        }
        if backgroundHold == .invalid { pause() }
    }
    private func endBackgroundHold(expired:Bool) {
        guard backgroundHold != .invalid else {return}
        let hold=backgroundHold; backgroundHold = .invalid
        if expired, UIApplication.shared.applicationState != .active { pause() }
        UIApplication.shared.endBackgroundTask(hold)
    }
    /// While this phone is still catching up (no verified block yet, or the last one is over 10 minutes old) the screen
    /// stays on with the app open, so the phone doesn't sleep in the middle of a long sync. Routine checks don't do this.
    private var keepingAwake=false
    private func keepAwakeIfCatchingUp() {
        guard verifiedAt.map({ Date().timeIntervalSince($0) > 600 }) ?? true else {return}
        keepingAwake=true; UIApplication.shared.isIdleTimerDisabled=true
    }
    private func chainCheckEnded() {
        if keepingAwake { keepingAwake=false; UIApplication.shared.isIdleTimerDisabled=false }
        endBackgroundHold(expired:false)
    }
    func pause() {
        // The cancelled check may take a moment to return; its result is ignored (session and activeSyncSession
        // no longer match), so a check for the new wallet can be queued at once instead of waiting for it.
        // Build 236 (owner: "I fully synced, left and immediately reopened and it ran a full sync again"): when the last
        // verified block is under two minutes old, coming back doesn't start a new check at once; the next routine one does.
        session=UUID();phase=verifiedHeight != nil && !boundaryStale ? "Verified boundary" : "Paused";syncStartedAt=nil;syncStage=nil
        if boundaryStale { lastAttempt = .distantPast }
        chainCheckEnded()
        if activeSyncSession != nil { activeSyncSession=nil; running=false }
        _ = try? DeviceNodeBridge.call(["op":"node_active","active":false])
    }
    func pollProgress() {
        guard running,phase == "Verifying",DeviceNodeBridge.available else{return}
        // Build 58/254: matches the node's own 15-minute budget, so a slower device's first sync can finish.
        if let started=syncStartedAt,Date().timeIntervalSince(started)>900 {
            pause()
            scheduleRetry(AppFailure("Checking took too long. It will try again."))
            return
        }
        guard Date().timeIntervalSince(lastProgressPoll)>=5 else{return}
        lastProgressPoll=Date()
        if let status=try? DeviceNodeBridge.call(["op":"node_status"]),
           let stage=status["phase"] as? String,
           ["starting","following","verifying","paused"].contains(stage) {
            let detail:String
            if stage == "verifying",let transfer=status["header_transfer"] as? [String:Any],
               let received=transfer["received"] as? NSNumber,
               let total=transfer["total"] as? NSNumber,total.uint64Value > 0 {
                detail="Downloading verified chain or State data \(received.uint64Value.formatted()) / \(total.uint64Value.formatted())"
            } else {
                switch stage {
                case "starting":detail="Starting verifier"
                case "following":detail="Finding compatible peers"
                case "verifying":detail="Checking chain proof"
                default:detail="Verification paused"
                }
            }
            if syncStage != detail {syncStage=detail}
        }
    }
    func synchronize(unlocked:Bool,offline:Bool,force:Bool=false,owner:String?=nil) {
        // Foreground synchronization is the discovery path for newly acquired
        // native assets. Keep a bounded interval so a recent purchase does not
        // wait a full minute before its verified State can advance.
        guard enabled,unlocked,!offline,!running,paymentWaiters==0,(!transactionFlowActive || force || boundaryAging),(!settlementDue || force || boundaryStale),
              force || (Date().timeIntervalSince(lastAttempt)>=30 && Date() >= (retryAt ?? .distantPast)) else{return}
        lastAttempt=Date()
        guard DeviceNodeBridge.available else{error="Build and link the on-device node framework first.";return}
        guard let artifacts=Bundle.main.url(forResource:"NodeParameters",withExtension:nil) else{error="Pinned node verification parameters are missing.";return}
        do {
            let base=try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:true).appendingPathComponent("VerifiedNode",isDirectory:true)
            try FileManager.default.createDirectory(at:base,withIntermediateDirectories:true,attributes:[.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication])
            var url=base;var values=URLResourceValues();values.isExcludedFromBackup=true;try url.setResourceValues(values)
            _ = try DeviceNodeBridge.call(["op":"node_active","active":true])
            running=true;phase="Verifying";error=nil;syncStartedAt=Date();syncStage="Starting verifier";let token=session;activeSyncSession=token
            keepAwakeIfCatchingUp()
            let requestedOwner=owner.flatMap {AddressValidator.valid($0) ? $0 : nil}
            var request:[String:Any]=["op":requestedOwner == nil ? "sync_once" : "wallet_balance","artifacts":artifacts.path,"data_dir":base.path]
            if let requestedOwner {request["owner"]=requestedOwner}
            Task {
                let result=await NodeWork.detached(priority:.utility) { Result { () throws -> [String:Any] in
                    // wallet_balance already synchronizes and verifies the chain.
                    // Only fall back to State-only sync if discovery fails.
                    return try NodeRefresh.execute(request, call: DeviceNodeBridge.call)
                } }.value
                guard activeSyncSession==token else{return}
                activeSyncSession=nil
                let syncTook=syncStartedAt.map{Date().timeIntervalSince($0)} ?? 0
                running=false;syncStartedAt=nil;syncStage=nil
                chainCheckEnded()
                guard token==session else{return}
                if case .success = result {PaymentTiming.record(op:"sync_once",waited:0,took:syncTook,ok:true)} else {PaymentTiming.record(op:"sync_once",waited:0,took:syncTook,ok:false)}
                switch result {
                case .success(let result):
                    guard let verified=result["verified"] as? [String:Any],let height=verified["height"] as? NSNumber,let hash=verified["block_hash"] as? String else{scheduleRetry(AppFailure("The chain check didn't finish. Retrying."));return}
                    clearRetry()
                    verifiedHeight=height.uint64Value;verifiedHash=hash;verifiedAt=Date();phase="Verified boundary";error=nil
                    chainSyncedAt=Date()
                    nativeStateIssue=result["native_state_error"] as? String
                    if nativeStateIssue == nil, let installed=result["native_state"] as? [String:Any] { nativeStateIssue=installed["sync_issue"] as? String }
                    if let installed=result["native_state"] as? [String:Any],
                       let nativeHeight=installed["height"] as? NSNumber,
                       let nativeHash=installed["block_hash"] as? String {
                        nativeStateHeight=nativeHeight.uint64Value; nativeStateHash=nativeHash
                    }
                    if let requestedOwner {
                        if let balanceError=result["balance_error"] as? String {scheduleBalanceRetry(AppFailure("Chain verified; wallet balance refresh pending: \(balanceError)"));return}
                        guard result["owner"] as? String==requestedOwner,let amount=result["amount_micronoid"] as? String,Amounts.format(amount) != nil else{scheduleBalanceRetry(AppFailure("Chain verified; wallet balance result invalid. Retrying."));return}
                        balanceOwner=requestedOwner;balanceMicronoid=amount;balanceHeight=(result["balance_height"] as? NSNumber)?.uint64Value;balanceCheckedAt=Date();balanceProofsVerified=result["proofs_verified"] as? Bool == true;balanceCoins=Self.coins(result["coins"])
                        if balanceProofsVerified,let balanceHeight,let verifiedHash, balanceHeight==verifiedHeight {
                            let snapshot=LastBalanceSnapshot(owner:requestedOwner,micronoid:amount,height:balanceHeight,blockHash:verifiedHash,verifiedAt:Date())
                            if snapshot.valid(for:requestedOwner) {
                                restoreLastBalance(snapshot,owner:requestedOwner)
                                Task {try? await LastBalanceStore.shared.save(snapshot)}
                                if let shown=Amounts.format(amount) {PhoneWidgetData.saveBalance(amount:shown,verifiedAt:snapshot.verifiedAt,height:balanceHeight)}
                                crossCheckIfDue(owner:requestedOwner)
                                refreshOtherWallets(after:requestedOwner)
                            }
                        }
                    }
                case .failure(let failure):scheduleRetry(failure)
                }
            }
        }catch{scheduleRetry(error)}
    }
}
struct DeviceNodeView:View {
    @AppStorage(DisplayStyle.storageKey) private var appDisplayStyle="system"
    @EnvironmentObject private var node:DeviceNode
    @EnvironmentObject private var wallet:WalletState
    @State private var planningProbe:[String:Any]?
    @State private var planningProbeError:String?
    @State private var probing=false
    @State private var showDiagnostics=false
    var body:some View {
        Form {
            // Status first in plain words; engineering details folded under Diagnostics.
            Section {
                Toggle("On-device node",isOn:$node.enabled).disabled(!DeviceNodeBridge.available)
                let status=NodeHeaderStatus.current(enabled:node.enabled,offline:wallet.offlineMode,framework:DeviceNodeBridge.available,
                    phase:node.phase,error:node.error,verifiedAt:node.verifiedAt,now:Date(),network:NetworkReach.shared.online)
                LabeledContent("Status",value:L10n.t(status.rawValue))
                if let height=node.verifiedHeight { LabeledContent("Verified block",value:height.formatted()) }
                if let time=node.verifiedAt { LabeledContent("Last verified") { Text(time,style:.relative) + Text(" ago") } }
                if !PrivacyLevel.peerWallet {
                    LabeledContent("Data from",value:"Parano1d World node · checked here")
                    if let check=node.sourceCheck {
                        LabeledContent("Cross-check") {
                            (Text(check.agree ? "Matches the public node · " : "Differs from the public node · ") + Text(check.at,style:.relative) + Text(" ago"))
                                .foregroundStyle(check.agree ? Theme.secondary : .orange)
                        }
                        if !check.agree {
                            Text("Nodes disagree on your coins. Only coins this phone verified count. Parano1d mode reads straight from peers.").font(Theme.footnote).foregroundStyle(.orange)
                        }
                    }
                } else {
                    LabeledContent("Data from",value:"Mainnet peers · checked here")
                }
                LabeledContent("NFT and token data",value:node.nativeStateHeight.map {"Block "+$0.formatted()} ?? "Downloading")
                if node.running && node.phase == "Verifying" {
                    if let stage=node.syncStage {LabeledContent("Now",value:stage)}
                    Button("Cancel verification") {node.pause()}
                } else {
                    Button("Verify now") { node.synchronize(unlocked:!wallet.locked,offline:wallet.offlineMode,force:true,owner:wallet.address) }
                        .disabled(wallet.offlineMode || wallet.locked || !DeviceNodeBridge.available || node.running)
                }
                if let error=node.error { Text(L10n.t(error)).font(Theme.footnote).foregroundStyle(.orange) }
                if let issue=node.nativeStateIssue {Text(L10n.t(issue)).font(Theme.footnote).foregroundStyle(.orange)}
                if let retry=node.retryAt, node.enabled && !wallet.offlineMode, node.error != nil {
                    Text("Trying again ") + Text(retry,style:.relative)
                }
            } footer: {
                Text("This phone checks the blockchain itself. It pauses in the background and in offline mode.")
            }.themedRow()
            Section {
                DisclosureGroup("Diagnostics",isExpanded:$showDiagnostics) {
                    LabeledContent("Node framework", value: DeviceNodeBridge.available ? "Included" : "Not linked")
                    LabeledContent("Verification parameters", value: Bundle.main.url(forResource: "NodeParameters", withExtension: nil) == nil ? "Missing" : "Included")
                    LabeledContent("Internal step",value:node.phase)
                    if let hash=node.verifiedHash { Text(hash).font(.caption.monospaced()).textSelection(.enabled) }
                    if let started=node.syncStartedAt, node.running {Text("Running since ") + Text(started,style:.relative) + Text(" ago")}
                    NavigationLink("Speed and health") { PaymentTimingView() }
                    Text("Checks the blockchain on this phone. It doesn't mine.").font(Theme.footnote).foregroundStyle(Theme.secondary)
                }
            }.themedRow()
        }.modifier(WalletSettingsSurface()).navigationTitle("On-device node")
            .onChange(of:wallet.address) {_,_ in planningProbe=nil;planningProbeError=nil}
            .onChange(of:node.verifiedHash) {_,_ in planningProbe=nil;planningProbeError=nil}
    }
}

/// What the node is actually doing (owner, 1 Dec): Synced when it verified recently, Syncing while it works or
/// catches up (using backup nodes or peers when one source is down), Offline only when this phone has no internet
/// or offline mode is on, and Needs attention when verification itself failed.
enum NodeHeaderStatus: String {
    case synced = "Synced"
    case synchronizing = "Syncing"
    case offline = "Offline"
    case needsAttention = "Needs attention"

    static func current(enabled: Bool, offline: Bool, framework: Bool,
                        phase: String, error: String?, verifiedAt: Date?, now: Date, network: Bool = true) -> Self {
        guard !offline, network else { return .offline }
        guard enabled, framework else { return .needsAttention }
        guard error == nil, phase != "Error" else { return .needsAttention }
        if phase == "Verifying" { return .synchronizing }
        guard let verifiedAt, now.timeIntervalSince(verifiedAt) >= 0 else { return .synchronizing }
        return now.timeIntervalSince(verifiedAt) < 300 ? .synced : .synchronizing
    }

    var symbol: String {
        switch self {
        case .synced: "circle.fill"
        case .synchronizing: "arrow.triangle.2.circlepath"
        case .offline: "wifi.slash"
        case .needsAttention: "exclamationmark.circle.fill"
        }
    }
}

struct NodeStatusBadge: View {
    @AppStorage(DisplayStyle.storageKey) private var appDisplayStyle="system"
    @EnvironmentObject private var node: DeviceNode
    @EnvironmentObject private var wallet: WalletState
    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { timeline in
            let status = NodeHeaderStatus.current(enabled: node.enabled, offline: wallet.offlineMode,
                framework: DeviceNodeBridge.available, phase: node.phase, error: node.error,
                verifiedAt: node.verifiedAt, now: timeline.date, network: NetworkReach.shared.online)
            // Build 44/243 (owner: "when I click Offline should it take me to the toggle?"): while Offline mode is on,
            // the badge opens a short page with the switch to go back online; otherwise it opens node details as before.
            NavigationLink { if wallet.offlineMode { OfflineModeView() } else { DeviceNodeView() } } label: {
                HStack(spacing: 6) {
                    // While the node verifies, the sync icon itself turns; there is no separate spinner.
                    NodeStatusSymbol(name: status.symbol, spinning: status == .synchronizing)
                    Text(L10n.t(status.rawValue))
                }
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(status == .synced ? Theme.mint : status == .needsAttention ? Color.orange : Theme.secondary)
                .padding(.horizontal, Theme.world ? 16 : 10).padding(.vertical, Theme.world ? 10 : 7)
                .background { if Theme.world { WorldFrame(kind: .chip) } else { Capsule().fill(Theme.panel) } }
                .overlay { if !Theme.world { Capsule().stroke(Theme.line, lineWidth: 0.7) } }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("On-device node: \(status.rawValue). Open node details.")
        }
    }
}

/// The badge icon. Turns while the node synchronizes; holds still when Reduce Motion is on.
struct NodeStatusSymbol: View {
    let name: String
    let spinning: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var angle: Double = 0
    var body: some View {
        Image(systemName: name)
            // Synced is a small solid green dot, not a full-size icon.
            .scaleEffect(name == "circle.fill" ? 0.6 : 1)
            .rotationEffect(.degrees(spinning && !reduceMotion ? angle : 0))
            .onAppear { update() }
            .onChange(of: spinning) { _, _ in update() }
            .onChange(of: reduceMotion) { _, _ in update() }
    }
    private func update() {
        if spinning && !reduceMotion {
            angle = 0
            withAnimation(.linear(duration: 1.2).repeatForever(autoreverses: false)) { angle = 360 }
        } else {
            withAnimation(.default) { angle = 0 }
        }
    }
}

/// How long each recent payment step took: waiting for the node, then the step itself. Kept on this phone
/// (last 40 steps, no amounts or addresses) and shown in Device node › Payment step times, so a "slow" report
/// shows exactly which step took the time.
@MainActor enum PaymentTiming {
    static let key="payment.timing.v1"
    struct Entry: Codable, Identifiable { var id:String {"\(at.timeIntervalSince1970)-\(op)"}; let op:String; let waitMs:Int; let workMs:Int; let ok:Bool; let at:Date; var detail:String? = nil }
    static func record(op:String,waited:TimeInterval,took:TimeInterval,ok:Bool,detail:String?=nil) {
        var list=all()
        list.append(Entry(op:op,waitMs:max(0,Int(waited*1000)),workMs:max(0,Int(took*1000)),ok:ok,at:Date(),detail:detail))
        if list.count>40 {list.removeFirst(list.count-40)}
        if let data=try? JSONEncoder().encode(list) {UserDefaults.standard.set(data,forKey:key)}
    }
    /// A short, safe reason for a failed step (build 236).
    static func reason(_ error:Error)->String {
        var text=error.localizedDescription
        if text.isEmpty || text.hasPrefix("The operation couldn") {text=String(describing:error)}
        text=text.replacingOccurrences(of:"[0-9a-fA-F]{16,}",with:"…",options:.regularExpression)
        text=text.replacingOccurrences(of:"o1[02-9ac-hj-np-z]{20,}",with:"…",options:.regularExpression)
        return String(text.prefix(140))
    }
    struct Summary { let op:String; let medianSeconds:Double; let failures:Int }
    /// Typical (median) time and failure count per step, slowest first.
    static func summary(_ entries:[Entry])->[Summary] {
        Dictionary(grouping:entries,by:\.op).map { op,items in
            let times=items.filter(\.ok).map(\.workMs).sorted()
            let median=times.isEmpty ? 0 : Double(times[times.count/2])/1000
            return Summary(op:op,medianSeconds:median,failures:items.filter{!$0.ok}.count)
        }.sorted {$0.medianSeconds>$1.medianSeconds}
    }
    static func all()->[Entry] {UserDefaults.standard.data(forKey:key).flatMap {try? JSONDecoder().decode([Entry].self,from:$0)} ?? []}
    static func name(_ op:String)->String {
        switch op {
        case "payment_prefetch": "Pre-load (Send opened)"
        case "native_holdings": "Tokens and NFTs read"
        case "payment_plan": "Review"
        case "payment_epoch_check": "Final check before signing"
        case "broadcast_send": "Send"
        case "native_prepare","native_planning_probe": "NFT / token review"
        case "native_submit": "NFT / token send"
        case "transaction_status","settle_payment": "Confirmation check"
        case "verify_parent": "Latest block check"
        case "expire_payment": "Expiry check"
        case "payment_outcome": "Coin check (closed payment)"
        case "sync_once": "Chain check"
        default: op
        }
    }
}

struct PaymentTimingView: View {
    @State private var entries:[PaymentTiming.Entry]=[]
    var body: some View {
        List {
            if entries.isEmpty {Text("No steps recorded yet.").foregroundStyle(Theme.secondary)}
            else {
                Section("Summary · last \(entries.count) steps") {
                    ForEach(PaymentTiming.summary(entries),id:\.op) { row in
                        HStack {
                            Text(PaymentTiming.name(row.op))
                            Spacer()
                            Text(String(format:"typical %.1f s",row.medianSeconds)).monospacedDigit().foregroundStyle(Theme.secondary)
                            if row.failures>0 {Text("· \(row.failures) failed").foregroundStyle(.orange)}
                        }.font(Theme.subheadline)
                    }
                }
            }
            Section("Recent") {
            ForEach(entries.reversed()) { entry in
                VStack(alignment:.leading,spacing:3) {
                    HStack {
                        Image(systemName:entry.ok ? "checkmark.circle" : "exclamationmark.triangle").foregroundStyle(entry.ok ? Theme.mint : .orange)
                        Text(PaymentTiming.name(entry.op)).font(Theme.subheadline.weight(.semibold))
                        Spacer()
                        Text(String(format:"%.1f s",Double(entry.workMs)/1000)).monospacedDigit()
                    }
                    Text((entry.waitMs>200 ? String(format:"Waited %.1f s for the node · ",Double(entry.waitMs)/1000) : "")+entry.at.formatted(date:.omitted,time:.standard))
                        .font(Theme.caption).foregroundStyle(Theme.secondary)
                    if let detail=entry.detail {Text(L10n.t(detail)).font(Theme.caption).foregroundStyle(Theme.secondary)}
                }
            }
            }
        }
        .navigationTitle("Speed and health").navigationBarTitleDisplayMode(.inline)
        .onAppear {entries=PaymentTiming.all()}
    }
}

/// Whether this phone currently has any internet path. Only this (or offline mode) makes the node badge say Offline.
final class NetworkReach: @unchecked Sendable {
    static let shared = NetworkReach()
    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var satisfied = true
    private var lastSignature: String?
    /// Posted when the phone switches network (Wi-Fi ↔ cellular, or back online).
    static let changed = Notification.Name("parano1d.network.changed")
    /// Posted whenever the phone gains or loses every internet path (build 44/243, automatic Offline mode).
    static let reachChanged = Notification.Name("parano1d.network.reach")
    var online: Bool { lock.lock(); defer { lock.unlock() }; return satisfied }
    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let signature = "\(path.status)|\(path.usesInterfaceType(.wifi))|\(path.usesInterfaceType(.cellular))|\(path.usesInterfaceType(.wiredEthernet))"
            self.lock.lock(); let was = self.satisfied; self.satisfied = path.status == .satisfied
            let flipped = was != self.satisfied
            let changed = self.lastSignature != nil && self.lastSignature != signature && path.status == .satisfied
            self.lastSignature = signature; self.lock.unlock()
            if changed { NotificationCenter.default.post(name: NetworkReach.changed, object: nil) }
            if flipped { NotificationCenter.default.post(name: NetworkReach.reachChanged, object: nil) }
        }
        monitor.start(queue: DispatchQueue(label: "parano1d.node.reach"))
    }
}

/// Opened from the Offline badge while Offline mode is on: the switch to go back online, and what Offline mode does.
struct OfflineModeView: View {
    @AppStorage(DisplayStyle.storageKey) private var appDisplayStyle="system"
    @EnvironmentObject private var wallet: WalletState
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        List {
            Section {
                Toggle(isOn: $wallet.offlineMode) { Label("Offline mode", systemImage: "airplane") }.tint(Theme.mint)
                if !wallet.offlineMode { Text("You're back online. The wallet checks the chain and sends any saved payments.").font(Theme.caption).foregroundStyle(Theme.secondary) }
            } footer: {
                Text("It turns on by itself when the phone has no connection and off again when the connection is back, unless you switched it on yourself. While it's on, the app makes no internet connections. Payments you approve are saved and sent when you turn it off; you can also carry them to a nearby phone over Bluetooth from Chat.")
            }.themedRow()
            Section { NavigationLink("Node details") { DeviceNodeView() } }.themedRow()
        }
        .scrollContentBackground(.hidden).background(AmbientBackground()).navigationTitle("Offline").navigationBarTitleDisplayMode(.inline)
    }
}
