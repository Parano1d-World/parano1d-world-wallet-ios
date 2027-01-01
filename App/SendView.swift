import LocalAuthentication
import SwiftUI
import UIKit

enum SendLayout {
    static let storageKey="send.layout.v2"
    static let standard="standard"
    static let quick="quick"
}
enum SendAssetKind:String,CaseIterable {
    case noid="NOID",token="Tokens",nft="NFTs"
}

/// One journal per master identity, shared by all account indices.
enum PaymentStorage {
    static func directory(root:String) throws -> URL {
        guard AddressValidator.valid(root) else{throw AppFailure("Invalid root wallet identity.")}
        let base=try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:true).appendingPathComponent("Payments",isDirectory:true).appendingPathComponent(root,isDirectory:true)
        try FileManager.default.createDirectory(at:base,withIntermediateDirectories:true,attributes:[.protectionKey:FileProtectionType.complete])
        let directoryValues=try base.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
        guard directoryValues.isDirectory == true,directoryValues.isSymbolicLink != true else {throw AppFailure("Invalid payment storage directory.")}
        // createDirectory's attributes do not upgrade files from older installs.
        try FileManager.default.setAttributes([.protectionKey:FileProtectionType.complete],ofItemAtPath:base.path)
        let records=try FileManager.default.contentsOfDirectory(at:base,includingPropertiesForKeys:[.isRegularFileKey,.isSymbolicLinkKey])
        for file in records {
            let name=file.lastPathComponent
            let journal=name == "payment.lock" || name == "pending.json" || name == "pending.next" || name == "settlement.next" ||
                ((name.hasPrefix("settled-") || name.hasPrefix("expired-") || name.hasPrefix("display-")) && name.hasSuffix(".json"))
            guard journal else {continue}
            let values=try file.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey])
            guard values.isRegularFile == true,values.isSymbolicLink != true else {throw AppFailure("Invalid payment record path.")}
            try FileManager.default.setAttributes([.protectionKey:FileProtectionType.complete],ofItemAtPath:file.path)
        }
        var url=base;var attributes=URLResourceValues();attributes.isExcludedFromBackup=true;try url.setResourceValues(attributes)
        return base
    }
}
struct SendView:View {
    @AppStorage(DisplayStyle.storageKey) private var appDisplayStyle="system"
    // Owner, 1 Dec: the compact (Quick) layout from the build 228 mockup is the default; Standard stays in the ⋯ menu.
    @AppStorage(SendLayout.storageKey) private var sendLayout=SendLayout.standard
    @State private var editingRecipient=false
    var initialRecipient:String=""
    var initialAsset:String="NOID"
    var initialAmount:String=""
    /// Combine coins (owner, 1 Dec): one Send Max payment to this same wallet, so many small pieces become one.
    var combineCoins=false
    /// Build 125 (owner, 20 Dec): Split coins. Uses the Combine coins screen (a transfer to this same wallet), but pays
    /// half of what's free instead of Max, so the wallet ends with two coins and back-to-back payments don't wait.
    var splitCoins=false
    /// Gift card funding keeps its own screen; every other send returns to Home when it is accepted.
    var returnsHome=true
    /// Build 89/287 (tester report, 13 Dec: a 9,999 NOID card funded with 0.1): gift card funding sends exactly the
    /// card's amount. The amount can't be edited, Max and percentages are hidden, and only NOID can be chosen.
    var fixedAmount=false
    /// Called once the payment is broadcast (gift card funding uses it to return to the card).
    var onSent:((String)->Void)?=nil
    /// Called once the payment is signed, with its id and exact signed bytes (tap to pay hands them over Bluetooth).
    var onAuthorized:((String,String)->Void)?=nil
    /// Build 75: tap to pay's held approval (Face ID before the tap, 60 seconds, this amount only). Used instead of a
    /// second prompt only when the reviewed payment pays exactly that amount to the tapped phone's address.
    var tapApproval:TapApproval?=nil
    /// Build 114 (owner, 17 Dec): a site's payment request. The recipient can't be changed here; only this exact
    /// address can be paid, so the site gets a transaction id only for what it asked.
    var fixedRecipient=false
    @State private var meshRefresh=false
    @Environment(\.dismiss) private var dismissSend
    @EnvironmentObject private var wallet:WalletState
    @EnvironmentObject private var node:DeviceNode
    @EnvironmentObject private var live:LiveData
    @EnvironmentObject private var quotes:PriceFeed
    @Environment(\.scenePhase) private var phase
    @Environment(\.walletTabActive) private var tabActive
    @FocusState private var inputFocused: Bool
    @State private var recipient=""
    /// Parano1d Names: the @name this phone checked and filled in as the recipient.
    @State private var sentName:VerifiedName?
    @State private var amount=""
    @State private var assetSelection="NOID"
    @State private var standardKind:SendAssetKind = .noid
    @State private var sendMax=false
    // Build 103/300 (owner 15 Dec: "trying to send $15 worth i had no idea how many noid"): type in dollars if wanted;
    // NOID stays what is reviewed and signed.
    @State private var usdMode=false
    @State private var usdText=""
    @State private var showPendingDetails=false
    @State private var tokenNames:[String:String]=[:]
    @State private var nativeReview=false
    @State private var nativeRequest:[String:Any]=[:]
    @State private var confirmSend=false
    /// Build 44/243 (owner's Bluetooth test, both phones in Airplane mode): approving failed with "No mainnet peers
    /// answered" because the app's Offline mode was off. The error now says so and offers the switch; nothing is signed
    /// until the person approves again.
    @State private var offlineHint=false
    /// Build 44/243 (owner: "automatically run it like that"): with no internet path at all (Airplane mode, no
    /// signal), a NOID payment is reviewed from this phone's last verified data and approved as an offline payment,
    /// exactly as with Offline mode on, without changing that setting. It's saved, sends itself when the phone is back
    /// online, and can be carried over Bluetooth. Only when there is no internet path: a working connection whose peers
    /// don't answer still asks (see offlineHint).
    @State private var autoOffline=false
    private var offlineSend:Bool { wallet.offlineMode || autoOffline }
    private func checkReach() { autoOffline = !wallet.offlineMode && !NetworkReach.shared.online }
    @State private var scanAddress=false
    @State private var plan:[String:Any]?
    @State private var review:[String:Any]?
    @State private var holdRemaining:Int?
    @State private var holdCancelled=false
    @State private var preplan:(key:String,at:Date,plan:[String:Any],review:[String:Any])?
    @State private var pending:[String:Any]?
    /// Every unsettled transaction in this wallet's ledger (build 165).
    @State private var ledgerEntries:[[String:Any]]=[]
    /// A recipient that looks like a known address: blocked until confirmed by retyping.
    @State private var lookalikeAlert:AddressSafety.Lookalike?
    @State private var duplicateAlert:DuplicateSend.Hit?
    @State private var busy=false
    @State private var sentFormKey=""
    @State private var error:String?
    /// Build 125: a payment waiting for a confirming payment's coins to come back (never signed on its own).
    @State private var queuedSend:QueuedSend?
    /// Build 130: Settings > Send screen > Allow sending to this same wallet (off by default).
    @AppStorage(SelfSend.key) private var allowSelfSend=false
    @State private var queuedTriedHeight:UInt64?
    @State private var status:String?
    @State private var generation=UUID()
    @State private var visible=false
    @State private var pendingLoaded=false
    @State private var checkingSettlement=false
    @State private var lastSettlementCheck=Date.distantPast
    @State private var addressEntries:[SavedWalletAddress]=[]
    @State private var contactCategories:[SavedContactCategory]=[]
    @AppStorage("send.contactCategoriesVisible") private var showContactCategories=true
    @State private var connectedContacts:[ConnectedContact]=[]
    @State private var recentAddresses:[String]=[]
    @State private var checkingContact:String?
    @AppStorage(ContactFavorites.storageKey) private var contactFavorites="[]"
    @State private var showAddressBook=false
    @State private var saveRecipient=false
    @State private var showVerification=false
    @AppStorage("asset.tokenNames.v1") private var savedTokenNames=Data()
    private let settlementClock=Timer.publish(every:20,on:.main,in:.common).autoconnect()
    private var unresolved:Bool { ["authorized","preparing"].contains(pending?["state"] as? String ?? "") }
    /// A token/NFT operation (or a migrated older payment) reserves everything until it settles.
    private var exclusivePending:Bool { ledgerEntries.contains { ($0["claims"] as? [String:Any])?["exclusive"] as? Bool == true } }
    /// NOID payments may be pending together when they use different coins (checked by the core).
    /// A settlement check running in the background no longer blocks a new payment (owner, 29 Nov): the planner
    /// reads the pending ledger under its own lock and never reuses a coin or slot a pending payment holds.
    private var readyForReview:Bool { pendingLoaded && !exclusivePending && ledgerEntries.count < 20 && !busy }
    /// Token and NFT transfers may also be pending together; the planner skips every
    /// slot a pending transaction uses (one token balance can't fund two until settled).
    private var readyForNative:Bool { pendingLoaded && !exclusivePending && ledgerEntries.count < 20 && !busy }
    private var reservedMicronoid:UInt64 { ledgerEntries.reduce(UInt64(0)) { $0 &+ (UInt64($1["local_reserved_total"] as? String ?? "") ?? UInt64($1["local_fee"] as? String ?? "") ?? 0) } }
    @ViewBuilder private var pendingLedgerList:some View {
        if !ledgerEntries.isEmpty {
            Panel {
                HStack {
                    Label("Confirming · \(ledgerEntries.count)",systemImage:"clock.arrow.circlepath").font(Theme.headline)
                    Spacer(minLength:0)
                    pendingActions
                }
                if let raw=node.balanceMicronoid,let verified=UInt64(raw) {
                    let available=verified >= reservedMicronoid ? verified - reservedMicronoid : 0
                    LabeledContent("Available to send",value:(Amounts.format(String(available)) ?? "—")+" NOID").fontWeight(.semibold)
                }
                ForEach(Array(ledgerEntries.enumerated()),id:\.offset) { _,entry in
                    HStack(alignment:.top,spacing:10) {
                        if entry["operation_kind"] as? String != "native", let to=entry["recipient"] as? String, to == wallet.address {
                            CombineCoinsIcon(size:22,tint:.orange,background:false).frame(width:22)
                        } else {
                            Image(systemName:entry["operation_kind"] as? String == "native" ? "square.stack" : "arrow.up.right").foregroundStyle(.orange).frame(width:22)
                        }
                        VStack(alignment:.leading,spacing:3) {
                            Text(PendingText.title(entry)).font(Theme.subheadline)
                            Text(PendingText.detail(entry)).font(Theme.caption).foregroundStyle(Theme.secondary).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer(minLength:4)
                        Text(entry["state"] as? String == "preparing" ? "Signing" : "Pending").font(Theme.caption.weight(.semibold)).foregroundStyle(.orange)
                    }.padding(.vertical,4).accessibilityElement(children:.combine)
                }
                Text(exclusivePending ? "One of these reserves your whole wallet, so new transfers start once it confirms."
                     : "They confirm on their own. Coins in a pending transfer stay reserved until then.")
                    .font(Theme.caption).foregroundStyle(exclusivePending ? .orange : Theme.secondary)
            }
        }
    }
    /// One line about the pending transfer (owner, 1 Dec: the Send screen showed too many pending details).
    @ViewBuilder private var pendingReservationDetails:some View {
        if pending?["state"] as? String == "authorized" {
            Text(pendingOneLine).font(Theme.caption).foregroundStyle(Theme.secondary)
            if exclusivePending {
                Text("This one reserves your whole wallet, so new transfers start once it confirms.").font(Theme.caption).foregroundStyle(.orange)
            }
        }
    }
    private var pendingOneLine:String {
        let fee=(pending?["local_fee"] as? String).flatMap(Amounts.format)
        if let raw=pending?["local_amount"] as? String,let value=Amounts.format(raw) {
            return value+" NOID"+(fee.map {" + "+$0+" fee"} ?? "")+" · confirms on its own · you can keep sending"
        }
        if let request=pending?["local_native_request"] as? [String:Any] {
            let action=request["action"] as? String
            let what=action == "transfer_nft" ? "NFT transfer" : action == "transfer_token" ? "Token transfer" : "Asset transaction"
            return what+(fee.map {" · "+$0+" NOID fee"} ?? "")+" · confirms on its own · you can keep sending"
        }
        return "Confirms on its own · you can keep sending"
    }
    /// The few actions a pending transfer can need, kept in one menu. Confirmation and expiry are checked automatically.
    @ViewBuilder private var pendingActions:some View {
        if pending?["state"] as? String == "authorized" {
            // Build 234: resending is automatic now, so the only action left is Details.
            if pending?["txid"] is String {
                Button {showPendingDetails=true} label: { Image(systemName:"ellipsis.circle").font(.title3).frame(width:44,height:44) }
                    .accessibilityLabel("Pending transfer details")
            }
        }
    }

    private var root:String? {wallet.accounts.first(where:{$0.index==0})?.address}
    private var availableAssets:[NativeItem] {
        let tokens=Dictionary(grouping:live.holdings.filter{$0.type=="token" && $0.text("owner")==wallet.address},by:\.asset)
        let combined=tokens.keys.sorted().compactMap { asset -> NativeItem? in
            guard let entries=tokens[asset],let first=entries.first else{return nil}
            var total:UInt64=0
            for entry in entries {
                guard let value=UInt64(entry.text("units")) else{return nil}
                let (next,overflow)=total.addingReportingOverflow(value)
                guard !overflow else{return nil};total=next
            }
            var fields=first.fields;fields["units"]=String(total)
            return NativeItem(fields:fields)
        }
        let orderedTokens=combined.sorted { left,right in
            let first=tokenValue(left),second=tokenValue(right)
            if let first,let second,first != second {return first>second}
            if first != nil && second == nil {return true}
            if first == nil && second != nil {return false}
            return left.asset<right.asset
        }
        let ownedNFTs=live.holdings.filter{$0.type=="nft" && $0.text("owner")==wallet.address}
            .sorted { $0.collection == $1.collection ? (UInt64($0.text("serial")) ?? 0)<(UInt64($1.text("serial")) ?? 0) : $0.collection<$1.collection }
        return orderedTokens+ownedNFTs
    }
    private var selectedNative:NativeItem? {availableAssets.first { $0.sendSelectionID==assetSelection }}
    private func prepareAssetsIfNeeded() {
        guard visible,assetSelection != "NOID",!nativeHoldingsAtVerifiedParent,node.enabled,!wallet.locked,!wallet.offlineMode,
              plan == nil,review == nil,!node.running,!live.refreshing,AddressValidator.valid(wallet.address) else{return}
        if let hash=node.verifiedHash,node.nativeStateHash==hash {
            live.refresh(owner:wallet.address,offline:false,force:true)
        } else if node.retryAt.map({Date() >= $0}) ?? true {
            node.synchronize(unlocked:true,offline:false,force:true,owner:wallet.address)
        }
    }
    private var nativeHoldingsAtVerifiedParent:Bool {
        guard let hash=node.verifiedHash else{return false}
        return live.holdingsVerifiedLocally && live.holdingsHash==hash && node.nativeStateHash==hash
    }
    /// Specific reason the gateway-free planner cannot run yet. Planning needs
    /// the installed asset State, refreshed holdings and the verified header
    /// to name the same block; this says which of them is behind.
    private var nativeBlockReason:String {
        let suffix=" No transaction was signed."
        guard node.enabled else {return "Turn on the on-device node to send tokens and NFTs from this device."+suffix}
        guard let chain=node.verifiedHeight,node.verifiedHash != nil else {return "Wait for this phone to finish checking the chain."+suffix}
        guard let state=node.nativeStateHeight else {return "Tokens and NFTs are still downloading. Keep the app open."+suffix}
        if node.nativeStateHash != node.verifiedHash {
            return "Catching up on tokens and NFTs (block \(state) of \(chain)). Sending opens when done."+suffix
        }
        return "Refresh holdings at verified block \(chain), then review this transfer."+suffix
    }
    // The chain token denomination is six decimal places. Count only locally
    // verified, unlocked token openings; the planner independently selects
    // and checks the exact inputs again before producing a review.
    private func spendableTokenUnits(_ item:NativeItem)->UInt64? {
        guard nativeHoldingsAtVerifiedParent,let height=node.verifiedHeight else{return nil}
        let (candidate,overflowedHeight)=height.addingReportingOverflow(1)
        guard !overflowedHeight else{return nil}
        var total:UInt64=0
        for entry in live.holdings where entry.type=="token" && entry.asset==item.asset && entry.text("owner")==wallet.address {
            guard let units=UInt64(entry.text("units")),let unlock=UInt64(entry.text("unlock_height")),
                  let reserved=entry.fields["reserved"] as? Bool else{return nil}
            if reserved || unlock>candidate {continue}
            let (next,overflow)=total.addingReportingOverflow(units)
            guard !overflow else{return nil}
            total=next
        }
        return total
    }
    private func transferableTokenUnits(_ item:NativeItem)->UInt64? {
        if GatewayConfiguration.saved == nil {return spendableTokenUnits(item)}
        return UInt64(item.text("units"))
    }
    private var assetTitle:String {
        if assetSelection == "NOID" {return "NOID"}
        guard let item=selectedNative else{return "Choose asset"}
        return item.type == "nft" ? "NFT #"+item.text("serial") : tokenNames[item.asset] ?? "Native token"
    }
    private func tokenValue(_ item:NativeItem)->Decimal? {
        guard let usd=quotes.currentPrice,let units=Decimal(string:item.text("units")),
              let market=live.markets.first(where:{$0.asset==item.asset}),
              let numerator=Decimal(string:market.text("price_numerator")),
              let denominator=Decimal(string:market.text("price_denominator")),denominator>0 else{return nil}
        return units / 1_000_000 * numerator / denominator * usd
    }
    /// Build 103/300: the line under the amount. In dollars it says exactly how much NOID that is, and that the NOID
    /// amount is what is sent; with no fresh price it says so instead of guessing.
    @ViewBuilder private var usdLine:some View {
        let price=quotes.currentPrice
        let each=price.flatMap {PriceFeed.currency($0)}.map {L10n.f("at %@ per NOID",$0)} ?? ""
        if usdMode {
            if price == nil {Text("No USD price right now: switch to NOID").font(Theme.caption).foregroundStyle(.orange)}
            else if let noid=Amounts.parse(amount).flatMap(Amounts.format) {
                Text("= "+wallet.amount(noid+" NOID")+" "+each+" · "+L10n.t("the NOID amount is what is sent")).font(Theme.caption).foregroundStyle(Theme.secondary)
            }
        } else if let raw=Amounts.parse(amount),let usd=usdForAmount(raw) {
            Text("≈ "+wallet.amount(usd)+" "+each).font(Theme.caption).foregroundStyle(Theme.secondary)
        }
    }
    private func usdForAmount(_ raw:String)->String? {
        guard let display=Amounts.format(raw) else{return nil}
        return quotes.usd(display)
    }
    private func tokenLabel(_ item:NativeItem)->String {
        let name=tokenNames[item.asset] ?? (String(item.asset.prefix(12))+"…")
        let quantity=wallet.amount(Amounts.format(item.text("units")) ?? "—")
        let usd=tokenValue(item).flatMap {PriceFeed.currency($0)}.map {" · \($0)"} ?? ""
        return "\(name) · \(quantity)\(usd)"
    }
    /// Build 237: a balance verified in the last five minutes still shows while the next check runs.
    private var noidAvailable:String? {node.balance(for:wallet.address) ?? node.freshSavedBalance(for:wallet.address).flatMap { Amounts.format($0.micronoid) }}
    private var noidAmountValid:Bool {
        if fixedAmount {return fixedAmountOK}
        return sendMax ? node.enabled : (Amounts.parse(amount).flatMap {UInt64($0)} ?? 0)>0
    }
    /// With a fixed amount, only NOID and exactly the amount given.
    private var fixedAmountOK:Bool {
        guard fixedAmount else {return true}
        guard let wanted=Amounts.parse(initialAmount),(UInt64(wanted) ?? 0)>0 else {return false}
        return !sendMax && standardKind == .noid && assetSelection == "NOID" && Amounts.parse(amount) == wanted
    }
    private var tokenAmountValid:Bool {
        guard let item=selectedNative,let requested=Amounts.parse(amount).flatMap({UInt64($0)}),requested>0,
              let available=transferableTokenUnits(item) else{return false}
        return requested<=available
    }
    var body: some View {
        stateObservedForm
        .safeAreaInset(edge:.top) { UnavailableNotice(needs:[.backup,.deviceNode]).padding(.horizontal,16).padding(.top,4) }
        .sheet(item:$lookalikeAlert) { LookalikeConfirmView(alert:$0) }
        .sheet(isPresented:$meshRefresh) { NavigationStack { MeshRefreshView().sheetDone() } }
        .alert("Send this payment again?",isPresented:Binding(get:{duplicateAlert != nil},set:{if !$0 {duplicateAlert=nil}}),presenting:duplicateAlert) {hit in
            Button("Send again") {DuplicateSend.acknowledged.insert(hit.key);duplicateAlert=nil;prepare()}
            Button("Don't send",role:.cancel) {duplicateAlert=nil}
        } message: {hit in Text(L10n.f("You approved this exact amount to this address %@ min ago. Check Activity before sending it again.",String(hit.minutes)))}
        .onChange(of:phase){_,state in if state == .background{generation=UUID();plan=nil;review=nil;busy=false;status="Review again after returning to the app."} else if state == .active && tabActive {Task {await loadPending()}}}
        .onDisappear { handleDisappearance() }
        .task(id:live.holdings.map(\.id).joined()) {
            await loadTokenNames()
            if assetSelection == "NOID",initialAsset != "NOID",
               let item=availableAssets.first(where:{$0.id==initialAsset || $0.sendSelectionID==initialAsset}) {
                assetSelection=item.sendSelectionID
            }
            if let item=selectedNative {standardKind=item.type == "nft" ? .nft : .token}
            if standardKind != .noid,selectedNative == nil,
               let item=availableAssets.first(where:{$0.type == (standardKind == .nft ? "nft" : "token")}) {
                assetSelection=item.sendSelectionID
            }
        }
    }

    private var stateObservedForm: some View {
        presentedForm
        .onChange(of:tabActive) { _, active in
            node.transactionFlowActive=active
            if !active {generation=UUID();plan=nil;review=nil;busy=false;inputFocused=false}
            else {Task {await loadPending()}}
        }
        .onChange(of:nativeReview){_,presented in if !presented && visible && tabActive {node.transactionFlowActive=true}}
        .onChange(of:sendMax){_,_ in plan=nil;review=nil}
        .onChange(of:usdText){_,typed in if usdMode {amount=quotes.currentPrice.flatMap {SendUSD.noid(dollars:typed,price:$0)} ?? ""}}
        .onChange(of:usdMode){_,on in
            if on {sendMax=false;usdText=quotes.currentPrice.flatMap {SendUSD.dollars(noid:amount,price:$0)} ?? ""}
        }
        .onChange(of:assetSelection){_,selection in
            if selection != "NOID",let item=selectedNative,item.id == initialAsset,Amounts.parse(initialAmount) != nil {
                amount=initialAmount
            } else {amount=""}
            sendMax=false;plan=nil;review=nil
            if selection == "NOID" {standardKind = .noid}
            else if let item=selectedNative {standardKind = item.type == "nft" ? .nft : .token}
        }
        .onChange(of:recipient){_,_ in plan=nil;review=nil}
        .onChange(of:amount){_,_ in plan=nil;review=nil}
        .task(id:"\(recipient)|\(amount)|\(sendMax)|\(standardKind)|\(ledgerEntries.count)"){
            // Build 235: a filled-in payment (address plus an amount or Max) goes before background receipt checks.
            node.composingPayment = visible && AddressValidator.valid(recipient) && (sendMax || Amounts.parse(amount) != nil) &&
                "\(recipient)|\(amount)|\(sendMax)" != sentFormKey
            await preplanQuietly()
        }
        .onChange(of:wallet.address){_,_ in clear();if combineCoins,AddressValidator.valid(wallet.address){recipient=wallet.address;sendMax = !splitCoins;amount="";fillSplitAmount()};queuedSend=nil;Task{await loadPending();await loadAddresses()}}
        .onChange(of:wallet.locked){_,locked in if locked{clear()}}
        .onChange(of:wallet.offlineMode){_,_ in clear();Task{await loadPending()}}
    }

    private var presentedForm: some View {
        ScrollViewReader { scroll in
            scrollingForm(scroll)
        }
        .onAppear {visible=true;node.transactionFlowActive=tabActive;node.prefetchPayment()}
        // Build 75: after a pre-approved tap, go straight to the review (the payer tapped Send).
        .task {
            guard tapApproval?.live == true else {return}
            try? await Task.sleep(nanoseconds:600_000_000)
            if plan == nil && !busy && readyForReview {prepare()}
        }
        // Token/NFT sends need State, holdings and the verified header at the same block. Bring them
        // up to date as soon as an asset is chosen instead of waiting for the next periodic refresh.
        .task(id:"\(assetSelection)|\(node.verifiedHash ?? "")|\(node.nativeStateHash ?? "")|\(live.holdingsHash ?? "")|\(node.running)|\(live.refreshing)") {prepareAssetsIfNeeded()}
        .onReceive(settlementClock){_ in if visible && tabActive && phase == .active {Task{await checkPendingSettlement()}}}
        .onReceive(NotificationCenter.default.publisher(for:PaymentReconciliation.changed).receive(on:RunLoop.main)){_ in Task{await loadPending()}}
        .onReceive(NotificationCenter.default.publisher(for:WalletAddressBook.changed).receive(on:RunLoop.main)){_ in Task{await loadAddresses()}}
        .onReceive(NotificationCenter.default.publisher(for:ContactBook.changed).receive(on:RunLoop.main)){_ in Task{await loadAddresses()}}
        .onReceive(NotificationCenter.default.publisher(for:LocalPaymentHistory.changed).receive(on:RunLoop.main)){_ in Task{await loadAddresses()}}
        .sheet(isPresented:$showAddressBook){NavigationStack{WalletAddressBookView(select:{address in
            plan=nil;review=nil;showAddressBook=false;selectQuickRecipient(address)
        }).toolbar{ToolbarItem(placement:.cancellationAction){Button("Done"){showAddressBook=false}}}}}
        .sheet(isPresented:$saveRecipient){SaveWalletAddressView(address:recipient)}
        .sheet(isPresented:$showVerification){NavigationStack {
            Group {
                if let id=pending?["txid"] as? String {ReceiptVerificationView(transactionID:id)}
                else {ReceiptLookupView(scope:.all)}
            }.sheetDone()
        }}
        .task{
            if recipient.isEmpty,AddressValidator.valid(initialRecipient) || NameRules.typedName(initialRecipient) != nil {recipient=initialRecipient}
            if combineCoins,AddressValidator.valid(wallet.address) {recipient=wallet.address;standardKind = .noid;assetSelection="NOID";sendMax = !splitCoins;amount=""}
            if amount.isEmpty,Amounts.parse(initialAmount) != nil {amount=initialAmount}
            if assetSelection == "NOID",initialAsset != "NOID",let item=availableAssets.first(where:{$0.id==initialAsset || $0.sendSelectionID==initialAsset}){assetSelection=item.sendSelectionID}
            node.transactionFlowActive=tabActive;await loadPending();await loadAddresses();await checkPendingSettlement();fillSplitAmount()
            if availableAssets.isEmpty && !wallet.offlineMode && !wallet.address.isEmpty {
                await live.refreshAndWait(owner:wallet.address,offline:false)
            }
        }
        .navigationDestination(isPresented:$showPendingDetails) {
            if let id=pending?["txid"] as? String {ReceiptVerificationView(transactionID:id)}
        }
        .sheet(isPresented:$scanAddress){AddressScanner{recipient=$0;plan=nil;review=nil}}
        .sheet(isPresented:$nativeReview){OperationReview(request:nativeRequest)}
        .onReceive(NotificationCenter.default.publisher(for:SendOutcome.returnHome)) {_ in if returnsHome {nativeReview=false;dismissSend()}}
        .sheet(isPresented:Binding(get:{holdRemaining != nil},set:{if !$0 && holdRemaining != nil {holdCancelled=true}})) {
            LargePaymentHoldView(amount:Amounts.format(plan?["amount_micronoid"] as? String ?? "") ?? "—",recipient:plan?["to"] as? String ?? "",
                                 remaining:holdRemaining ?? 0) {holdCancelled=true}
        }
        // Build 132 (tester on iPad, 23 Dec: after Confirm payment a blank bubble appeared under the title and tapping it
        // sent the split). A confirmation dialog shows as a popover on iPad and Mac; an alert is a centered box with
        // clear buttons on every device.
        .alert("Confirm this payment",isPresented:$confirmSend) {
            Button(offlineSend ? "Authenticate and save" : "Authenticate and send") {authorize()}
            Button("Cancel",role:.cancel) {}
        } message: {
            Text(paymentConfirmationMessage)
        }
    }

    private var paymentConfirmationMessage: String {
        let rawAmount: String = review?["amount_micronoid"] as? String ?? ""
        let displayAmount: String = Amounts.format(rawAmount) ?? "—"
        let destination: String = review?["to"] as? String ?? ""
        let fee: String = Amounts.format(review?["fee_micronoid"] as? String ?? "") ?? "—"
        let total: String = Amounts.format(review?["total_micronoid"] as? String ?? "") ?? "—"
        return L10n.f("Send %@ NOID to %@ with a %@ NOID network fee (%@ NOID in total). Submitted payments cannot be undone.",displayAmount,destination,fee,total)
    }

    private func scrollingForm(_ scroll: ScrollViewProxy) -> some View {
        paymentForm
        .navigationTitle(combineCoins && recipient == wallet.address ? (splitCoins ? "Split coins" : "Combine coins") : "Send").navigationBarTitleDisplayMode(.inline).disabled(wallet.locked)
        .onChange(of:error){_,new in queueIfHeld(new)}
        .task(id:queuedSend?.since){await watchQueue()}
        .onChange(of:node.balanceMicronoid){_,_ in fillSplitAmount()}
        .onChange(of:ledgerEntries.count){_,_ in fillSplitAmount()}
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            ToolbarItem(placement:.topBarTrailing) {
                Menu {
                    Picker("Send layout",selection:$sendLayout) {
                        Text("Standard Send").tag(SendLayout.standard)
                        Text("Quick Send").tag(SendLayout.quick)
                    }
                    Button("Verify a receipt",systemImage:"checkmark.shield") {inputFocused=false;showVerification=true}
                    Button("Address book",systemImage:"person.crop.circle") {inputFocused=false;showAddressBook=true}
                } label: {ThemedLabel("More", systemImage: "ellipsis.circle")}
            }
            ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("Done") { inputFocused=false } }
        }
        .onChange(of:busy) { _, value in if value { withAnimation { scroll.scrollTo("payment-progress",anchor:.center) } } }
        .onChange(of:error) { _, value in if value != nil { withAnimation { scroll.scrollTo("payment-error",anchor:.center) } } }
        .onChange(of:review != nil) { _, value in if value { withAnimation { scroll.scrollTo("payment-review",anchor:.top) } } }
    }

    private var paymentForm: some View {
        Group {
        if sendLayout == SendLayout.quick || combineCoins { quickPaymentForm }
        else {standardPaymentForm}
        }
    }
    private var standardPaymentForm:some View {
        Form {
            recoverySection
            if review == nil {
                assetSection.disabled(busy)
                amountSection.disabled(busy)
                recipientSection.disabled(busy)
                standardSummary
                pendingSummary
                standardReviewAction
            } else {
                reviewSection.disabled(busy)
                Button("Edit payment") {plan=nil;review=nil}.disabled(busy)
            }
            if busy {ProgressView("Preparing payment… Keep the app open.").id("payment-progress")}
            if let status {
                Section("Payment status") {
                    Label(status,systemImage:"info.circle").font(Theme.subheadline)
                    if let id=pending?["txid"] as? String {
                        NavigationLink("View receipt and verify confirmation") {ReceiptVerificationView(transactionID:id)}
                            .buttonStyle(ThemedButtonStyle())
                    }
                }.themedRow()
            }
            queuedPanel
            if standardKind == .noid,AmountFont.tooManyDecimals(amount) {Text("NOID has at most 6 decimal places.").font(Theme.caption).foregroundStyle(.orange)}
            if recipient == wallet.address,!combineCoins,AddressValidator.valid(recipient) {Text(L10n.t(allowSelfSend && standardKind == .noid ? "Sending to this same wallet: the NOID stays here and only the network fee is spent." : "That's this wallet's own address, so nothing would move. Pick another wallet, use More > Split coins, or allow it in Settings > Send screen.")).font(Theme.caption).foregroundStyle(.orange)}
            if let error {Text(L10n.t(error)).foregroundStyle(.orange).id("payment-error")}
            if MeshRefresh.offers(error) {Button("Refresh through a nearby phone",systemImage:"antenna.radiowaves.left.and.right") {meshRefresh=true}}
            if offlineHint && !wallet.offlineMode {
                Button("Turn on Offline mode") {wallet.offlineMode=true;offlineHint=false;error=nil;status="Offline mode is on. Approve and save the payment, then send it over Bluetooth from Chat."}
                    .font(Theme.subheadline.weight(.semibold)).foregroundStyle(Theme.mint)
            }

        }.scrollContentBackground(.hidden).background(AmbientBackground())
    }

    private var quickPaymentForm:some View {
        ScrollView {
            VStack(alignment:.leading,spacing:16) {
                if review == nil && combineCoins {
                    combinePanel
                    CoinSpaceMap(plan: plan ?? preplan?.plan, confirmingSlots: pendingSlots)
                        // Live: plan again quietly from this phone's verified data while the map is open.
                        .task {
                            while !Task.isCancelled {
                                try? await Task.sleep(nanoseconds: 30_000_000_000)
                                await preplanQuietly()
                            }
                        }
                    if ledgerEntries.isEmpty && (unresolved || !pendingLoaded || pending?["state"] as? String == "expired") {quickPendingPayment}
                    pendingLedgerList
                    quickReviewAction
                } else if review == nil {
                    quickEntryActions
                    quickPeople
                    quickSelectedRecipient
                    quickAssetAmount
                    // One pending block, not two: the list shows every confirming transfer, above Review.
                    if ledgerEntries.isEmpty && (unresolved || !pendingLoaded || pending?["state"] as? String == "expired") {quickPendingPayment}
                    pendingLedgerList
                    quickReviewAction
                } else {
                    quickReviewDetails
                    if ledgerEntries.isEmpty && (unresolved || !pendingLoaded || pending?["state"] as? String == "expired") {quickPendingPayment}
                    pendingLedgerList
                }
                if busy {ProgressView("Preparing payment…").id("payment-progress")}
                if let status {Panel {Text(L10n.t(status)).font(Theme.caption);if let id=pending?["txid"] as? String {NavigationLink("View receipt") {ReceiptVerificationView(transactionID:id)}}}}
                queuedPanel
                if standardKind == .noid,AmountFont.tooManyDecimals(amount) {Text("NOID has at most 6 decimal places.").font(Theme.caption).foregroundStyle(.orange)}
            if recipient == wallet.address,!combineCoins,AddressValidator.valid(recipient) {Text(L10n.t(allowSelfSend && standardKind == .noid ? "Sending to this same wallet: the NOID stays here and only the network fee is spent." : "That's this wallet's own address, so nothing would move. Pick another wallet, use More > Split coins, or allow it in Settings > Send screen.")).font(Theme.caption).foregroundStyle(.orange)}
                if let error {Text(L10n.t(error)).foregroundStyle(.orange).font(Theme.caption).id("payment-error")}
                if MeshRefresh.offers(error) {Button("Refresh through a nearby phone",systemImage:"antenna.radiowaves.left.and.right") {meshRefresh=true}}
            if offlineHint && !wallet.offlineMode {
                Button("Turn on Offline mode") {wallet.offlineMode=true;offlineHint=false;error=nil;status="Offline mode is on. Approve and save the payment, then send it over Bluetooth from Chat."}
                    .font(Theme.subheadline.weight(.semibold)).foregroundStyle(Theme.mint)
            }
            }.padding(16).frame(maxWidth:640).frame(maxWidth:.infinity)
        }.background(AmbientBackground()).foregroundStyle(Theme.text)
            .scrollDismissesKeyboard(.interactively)
    }
    /// Combine coins (build 230): a Send Max to this same wallet, so many small NOID pieces become one. Fewer pieces
    /// make later payments smaller and cheaper, and frees space on the network (fewer live slots).
    @ViewBuilder private var combinePanel:some View {
        if splitCoins {splitPanel} else {
        Panel {
            Label("Combine coins", systemImage: "arrow.triangle.merge").font(Theme.headline)
            Text("Combines your NOID into one coin in this wallet for one network fee. Nothing leaves your wallet, and later payments get cheaper and faster.")
                .font(Theme.subheadline).foregroundStyle(Theme.secondary)
            LabeledContent("Into", value: "This wallet · " + String(wallet.address.prefix(7)) + "…" + String(wallet.address.suffix(5)))
            Text(quickBalance).font(Theme.caption).foregroundStyle(Theme.secondary)
            LabeledContent("Network fee", value: "Shown on the next screen")
            Text("Coins in a transfer that's still confirming are left out.").font(Theme.caption).foregroundStyle(Theme.secondary)
        }
        }
    }
    private var splitPanel:some View {
        Panel {
            Label("Split coins", systemImage: "arrow.triangle.branch").font(Theme.headline)
            Text("Splits your NOID into two coins in this same wallet for one network fee. With two coins, a second payment can go out while the first is still confirming. Nothing leaves your wallet.")
                .font(Theme.subheadline).foregroundStyle(Theme.secondary)
            LabeledContent("Into", value: "This wallet · " + String(wallet.address.prefix(7)) + "…" + String(wallet.address.suffix(5)))
            if let shown=Amounts.parse(amount).flatMap({Amounts.format($0)}), !amount.isEmpty {
                LabeledContent("New coin", value: wallet.amount(shown+" NOID"))
                Text("The rest stays as your second coin, minus the network fee.").font(Theme.caption).foregroundStyle(Theme.secondary)
            } else {
                Text("There isn't enough NOID free to split right now. Coins in a transfer that's still confirming are left out.").font(Theme.caption).foregroundStyle(.orange)
            }
            Text(quickBalance).font(Theme.caption).foregroundStyle(Theme.secondary)
            LabeledContent("Network fee", value: "Shown on the next screen")
            Text("For more coins, split again after this one confirms. Each split is its own small fee.").font(Theme.caption).foregroundStyle(Theme.secondary)
        }
    }
    /// Split coins pays half of what's free (no pending payment uses it) to this same wallet.
    private func fillSplitAmount() {
        guard splitCoins,review == nil,plan == nil else{return}
        let free=node.spendableNow(owner:wallet.address,excluding:pendingSlots) ?? node.balanceMicronoid.flatMap{UInt64($0)}.map{ $0 >= reservedMicronoid ? $0-reservedMicronoid : 0 }
        amount=CoinSplit.half(ofFree:free).flatMap{Amounts.format(String($0))} ?? ""
    }
    /// Build 125: shown while a payment waits for the coins a confirming payment holds.
    @ViewBuilder private var queuedPanel:some View {
        if let queued=queuedSend {
            Panel {
                HStack(spacing:8) {
                    ProgressView()
                    Text("Queued").font(Theme.headline)
                }
                Text("Your last payment is still confirming and is using your NOID. This one opens for your approval as soon as it confirms, usually within a minute. Nothing is signed until you approve.")
                    .font(Theme.subheadline).foregroundStyle(Theme.secondary)
                LabeledContent("Amount", value: queued.max ? "Max" : wallet.amount((Amounts.parse(queued.amount).flatMap{Amounts.format($0)} ?? queued.amount)+" NOID"))
                // Build 134 (owner, 23 Dec: "if someone tries multiple sends and needs it, they get a split coin link"):
                // whenever a payment has to wait for a confirming one, Split coins is one tap away.
                Text("Want back-to-back payments without waiting? Split your NOID into two coins once it's free.")
                    .font(Theme.caption).foregroundStyle(Theme.secondary)
                NavigationLink {SendView(combineCoins:true,splitCoins:true)} label: {
                    ThemedLabel("Split coins", systemImage:"arrow.triangle.branch")
                }.font(Theme.subheadline.weight(.semibold)).foregroundStyle(Theme.mint)
                Button("Cancel queued payment", role:.cancel) {queuedSend=nil;status=nil}
                    .font(Theme.subheadline.weight(.semibold))
            }.id("payment-queued")
        }
    }
    /// A payment that failed only because every coin is held by a confirming payment is queued instead of failing.
    private func queueIfHeld(_ message:String?) {
        guard QueuedSend.heldError(message),!combineCoins,standardKind == .noid,assetSelection == "NOID",!wallet.offlineMode,
              review == nil,AddressValidator.valid(recipient),!ledgerEntries.isEmpty || unresolved else{return}
        let next=QueuedSend(owner:wallet.address,to:recipient,amount:amount,max:sendMax,since:queuedSend?.since ?? Date())
        if queuedSend != next {queuedSend=next}
        queuedTriedHeight=node.verifiedHeight
        error=nil
    }
    /// Waits for the coins to come back, then opens Review once. It never approves or signs anything.
    private func watchQueue() async {
        while !Task.isCancelled, let queued=queuedSend {
            try? await Task.sleep(nanoseconds:5_000_000_000)
            guard !Task.isCancelled,queuedSend == queued else{return}
            if review != nil || plan != nil {
                queuedSend=nil;status="Your queued payment is ready. Check it and approve."
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                return
            }
            // Edited, another wallet chosen, or locked: the queued payment no longer matches what's on screen.
            guard !wallet.locked,wallet.address == queued.owner,recipient == queued.to,amount == queued.amount,sendMax == queued.max else{queuedSend=nil;return}
            if Date().timeIntervalSince(queued.since) > QueuedSend.limit {
                queuedSend=nil
                error="Your queued payment was cancelled after 30 minutes because your last payment still hasn't confirmed. Nothing was signed."
                return
            }
            await loadPending()
            if !node.running,!wallet.offlineMode {node.synchronize(unlocked:true,offline:false,owner:wallet.address)}
            let free=node.spendableNow(owner:wallet.address,excluding:pendingSlots)
            let nothingPending=ledgerEntries.isEmpty && !unresolved
            guard QueuedSend.ready(maxSend:queued.max,amount:queued.amount,free:free,nothingPending:nothingPending),
                  !busy,readyForReview,plan == nil,review == nil else{continue}
            // One try per newly verified block, so a payment still short of its fee doesn't re-plan every few seconds.
            if !nothingPending,let height=node.verifiedHeight,height == queuedTriedHeight {continue}
            queuedTriedHeight=node.verifiedHeight
            prepare()
        }
    }
    private var quickEntryActions:some View {
        HStack(spacing:10) {
            Button {inputFocused=false;scanAddress=true} label: {
                ThemedLabel("Scan QR", systemImage: "qrcode.viewfinder")
                    .frame(maxWidth:.infinity,minHeight:54)
            }.buttonStyle(ThemedButtonStyle(prominent: true)).tint(Theme.mint)
            PasteButton(payloadType:String.self) {values in
                inputFocused=false
                if let pasted=values.first,let address=ScannedAddress.parse(pasted) {recipient=address;error=nil}
                else {error="Clipboard does not contain a valid Parano1d address."}
            }.labelStyle(.titleAndIcon).frame(maxWidth:.infinity,minHeight:54)
                .themedCard(14)
                .overlay(RoundedRectangle(cornerRadius:14).stroke(Theme.line))
                .accessibilityLabel("Paste recipient address")
        }.font(Theme.control)
    }
    private var quickPeople:some View {
        VStack(alignment:.leading,spacing:12) {
            if !recentAddresses.isEmpty {
                Text("Recent recipients").font(Theme.headline)
                quickPeopleStrip(recentAddresses)
            }
            HStack {Text("Connected contacts").font(Theme.headline);Spacer();Button("All contacts") {showAddressBook=true}.font(Theme.caption)}
            if connectedContacts.isEmpty {Text("Your connected chat contacts appear here.").font(Theme.caption).foregroundStyle(Theme.secondary)}
            else {
                let favorites=ContactFavorites.read(contactFavorites)
                quickPeopleStrip(connectedContacts.filter { contact in
                    !showContactCategories || !addressEntries.contains(where: { entry in
                        entry.address == contact.address && contactCategories.contains(where:{$0.name==entry.category})
                    })
                }.sorted {
                    if favorites.contains($0.id) != favorites.contains($1.id) {return favorites.contains($0.id)}
                    return $0.name.localizedStandardCompare($1.name) == .orderedAscending
                }.map(\.address))
            }
            if showContactCategories {
                ForEach(contactCategories) {category in
                    let addresses=addressEntries.filter{$0.category==category.name}.map(\.address)
                    if !addresses.isEmpty {
                        HStack {ContactIconView(name:category.name,icon:category.icon,size:27);Text(category.name).font(Theme.headline)}
                        quickPeopleStrip(addresses)
                    }
                }
            }
            if !addressEntries.isEmpty {
                HStack {
                    Text("Saved addresses").font(Theme.headline)
                    Spacer()
                    Button(showContactCategories ? "Categories on" : "Categories off") {showContactCategories.toggle()}.font(Theme.caption)
                    Button("Address book") {showAddressBook=true}.font(Theme.caption)
                }
                quickPeopleStrip(addressEntries.filter { entry in
                    !showContactCategories || entry.category.isEmpty || !contactCategories.contains(where:{$0.name==entry.category})
                }.map(\.address))
            }
        }
    }
    private func quickPeopleStrip(_ addresses:[String])->some View {
        ScrollView(.horizontal,showsIndicators:false) {
            LazyHStack(spacing:10) {
                ForEach(QuickRecipientOrder.unique(addresses),id:\.self) {address in
                    quickPersonButton(address)
                }
            }.padding(.vertical,2)
        }
    }
    private func quickPersonButton(_ address:String)->some View {
        Button {selectQuickRecipient(address)} label: {
            VStack(spacing:5) {
                quickAvatar(address,size:46)
                Text(quickName(address)).font(Theme.caption).lineLimit(1).frame(width:90)
            }.frame(width:100).frame(minHeight:80)
                .background(recipient == address ? Theme.mint.opacity(0.15) : Theme.panel,in:RoundedRectangle(cornerRadius:14))
                .overlay(RoundedRectangle(cornerRadius:14).stroke(recipient == address ? Theme.mint : Theme.line))
        }.buttonStyle(.plain).accessibilityLabel("Send to \(quickName(address)), \(address)")
    }
    @ViewBuilder private func quickAvatar(_ address:String,size:CGFloat)->some View {
        if let contact=connectedContacts.first(where:{$0.address==address}) {
            PeerAvatar(identity:contact.id,name:contact.name,size:size,
                       fallbackIcon:addressEntries.first(where:{$0.address==address})?.icon ?? "initials")
        } else if let saved=addressEntries.first(where:{$0.address==address}) {
            ContactIconView(name:saved.name,icon:saved.icon,size:size)
        } else {ChatAvatar(name:quickName(address),size:size)}
    }
    private func quickName(_ address:String)->String {
        if let contact=connectedContacts.first(where:{$0.address==address}) {return contact.name}
        if let saved=addressEntries.first(where:{$0.address==address}) {return saved.name}
        if let named=sentName,named.address==address {return "@"+named.record.name}
        if let name=NameCheck.name(for:address) {return "@"+name}
        return SaveableAddress.shortened(address)
    }
    private func selectQuickRecipient(_ address:String) {
        editingRecipient=false
        guard AddressValidator.valid(address),address != wallet.address,!wallet.locked else{return}
        guard let contact=connectedContacts.first(where:{$0.address==address}) else {recipient=address;error=nil;return}
        checkingContact=address
        Task { @MainActor in
            defer {if checkingContact==address {checkingContact=nil}}
            do {
                let checked=try await ConnectedContact.inspect(contact.invitation)
                guard !wallet.locked,checkingContact==address,checked.id==contact.id,checked.address==address,checked.boxKey==contact.boxKey else {
                    throw AppFailure("This contact no longer matches its signed invitation. Reconnect it before paying.")
                }
                recipient=address;error=nil
            }catch {if !wallet.locked {self.error=error.localizedDescription}}
        }
    }
    private var quickSelectedRecipient:some View {
        Panel {
            HStack {
                Text("To").font(Theme.headline)
                Spacer()
                if AddressValidator.valid(recipient) {Button("Save") {saveRecipient=true}.font(Theme.caption)}
            }
            if AddressValidator.valid(recipient) && !editingRecipient {
                // Compact: name and the address's start and end (the parts people compare). Review shows it in full.
                HStack(spacing:12) {
                    quickAvatar(recipient,size:36)
                    VStack(alignment:.leading,spacing:2) {
                        Text(quickName(recipient)).font(Theme.headline)
                        Text(String(recipient.prefix(9))+"…"+String(recipient.suffix(6))).font(.caption.monospaced()).foregroundStyle(Theme.secondary)
                    }
                    Spacer()
                    if !fixedRecipient {Button("Change") {editingRecipient=true}.font(Theme.caption)}
                    Image(systemName:"checkmark.circle.fill").foregroundStyle(Theme.mint)
                }.accessibilityElement(children:.combine).accessibilityLabel("To \(quickName(recipient)), \(recipient)")
            }
            if checkingContact != nil {ProgressView("Checking signed contact…")}
            if !AddressValidator.valid(recipient) || editingRecipient {
                TextField("Enter a receiving address or @name",text:$recipient).font(.caption.monospaced())
                    .textInputAutocapitalization(.never).autocorrectionDisabled().focused($inputFocused)
                    .accessibilityLabel("Full recipient address")
                    .onSubmit {editingRecipient=false}
                if editingRecipient && AddressValidator.valid(recipient) {Button("Done") {editingRecipient=false;inputFocused=false}.font(Theme.caption)}
            }
            if NameRules.typedName(recipient) != nil && !fixedRecipient {NameLookupCard(typed:recipient){v in recipient=v.address;sentName=v;editingRecipient=false;inputFocused=false;error=nil}}
            else if !recipient.isEmpty && !AddressValidator.valid(recipient) {Text("Enter a valid o1… address or @name.").font(Theme.caption).foregroundStyle(.orange)}
        }
    }
    private var quickAssetAmount:some View {
        Panel {
            if !fixedAmount {
            Picker("Asset type",selection:Binding(get:{standardKind},set:{chooseStandardKind($0)})) {
                ForEach(SendAssetKind.allCases,id:\.self) {kind in Text(L10n.t(kind.rawValue)).tag(kind)}
            }.pickerStyle(.segmented)
            }
            if standardKind == .nft {
                HStack(alignment:.center,spacing:12) {
                    assetChoice(size:48)
                    Spacer(minLength:4)
                    Text(selectedNative.map {"#"+$0.text("serial")} ?? "Choose NFT").font(Theme.subheadline)
                }
            } else {
                if standardKind == .token {assetChoice(size:36)}
                // Amount on its own line, large; Max reads as the amount it will send (mockup, owner 1 Dec).
                VStack(alignment:.leading,spacing:4) {
                    Text("Amount").font(Theme.caption).foregroundStyle(Theme.secondary)
                    if sendMax {
                        Text("Max").font(Theme.editorial(34)).onTapGesture {sendMax=false;amount="";inputFocused=true}
                        Text(standardKind == .noid ? "Everything spendable minus the fee" : "All of this token you can send").font(Theme.caption).foregroundStyle(Theme.secondary)
                    } else {
                        HStack(alignment:.firstTextBaseline,spacing:6) {
                            if fixedAmount {Text(amount).font(Theme.editorial(34)).accessibilityLabel("Amount to send")}
                            else {
                                if usdMode && standardKind == .noid {
                                    Text("$").font(Theme.editorial(34)).foregroundStyle(Theme.secondary)
                                    TextField("0",text:$usdText).font(Theme.editorial(AmountFont.size(usdText,base:34))).keyboardType(.decimalPad)
                                        .focused($inputFocused).accessibilityLabel("Amount to send in US dollars")
                                } else {
                                    TextField("0",text:$amount).font(Theme.editorial(AmountFont.size(amount,base:34))).keyboardType(.decimalPad)
                                        .focused($inputFocused).accessibilityLabel("Amount to send")
                                }
                            }
                            if standardKind == .noid {
                                if fixedAmount {Text("NOID").font(Theme.headline).foregroundStyle(Theme.secondary)}
                                else {Spacer(minLength:4);SendUnitSwitch(usd:$usdMode)}
                            }
                        }
                        if fixedAmount {Text(fixedRecipient ? "The amount you chose for this vault." : "The gift card's amount. To change it, make a new card.").font(Theme.caption).foregroundStyle(Theme.secondary)}
                        if standardKind == .noid {usdLine}
                    }
                }
                if !fixedAmount {
                HStack(spacing:8) {
                    ForEach([25,50,75],id:\.self) {percent in
                        Button("\(percent)%") {
                            if standardKind == .noid {setPercentage(percent)}
                            else if let item=selectedNative {setTokenPercentage(percent,item)}
                        }.disabled(standardKind == .noid ? noidAvailable == nil : selectedNative == nil)
                            .frame(maxWidth:.infinity)
                    }
                    Button("Max") {setMaximum()}
                        .disabled(standardKind == .noid ? !node.enabled : selectedNative == nil)
                        .fontWeight(sendMax ? .semibold : .regular).foregroundStyle(sendMax ? Theme.mint : Theme.text)
                        .frame(maxWidth:.infinity)
                }.buttonStyle(ThemedButtonStyle()).font(Theme.control)
                }
                Text(quickBalance).font(Theme.caption2).foregroundStyle(Theme.secondary).lineLimit(2)
            }
            if let fee=feeEstimate {
                HStack {Text("Network fee");Spacer();Text("≈ "+fee+" NOID")}.font(Theme.caption).foregroundStyle(Theme.secondary)
            }
        }
    }
    @ViewBuilder private func assetChoice(size:CGFloat)->some View {
        if standardKind == .noid {
            HStack(spacing:8) {AssetSelectionIcon(size:size);Text("NOID").font(Theme.headline)}
                .accessibilityElement(children:.combine)
        } else {
            NavigationLink {
                SendAssetPicker(items:availableAssets,names:tokenNames,noidBalance:noidAvailable,selection:$assetSelection,kind:standardKind)
            } label: {
                HStack(spacing:8) {
                    if let item=selectedNative {AssetSelectionIcon(item:item,size:size)}
                    else {Image(systemName:standardKind == .nft ? "square.3.layers.3d" : "circle.hexagongrid").frame(width:size,height:size)}
                    Text(selectedNative == nil ? (standardKind == .nft ? "Choose NFT" : "Choose token") : assetTitle)
                        .font(Theme.headline).lineLimit(1)
                    Image(systemName:"chevron.down").font(Theme.caption)
                }
            }.buttonStyle(.plain).accessibilityLabel("Choose \(standardKind == .nft ? "NFT" : "token")")
        }
    }
    private func setMaximum() {
        usdMode=false
        if standardKind == .noid {sendMax=true;amount=""}
        else if let item=selectedNative {sendMax=false;amount=transferableTokenUnits(item).flatMap {Amounts.format(String($0))} ?? ""}
    }
    private var quickBalance:String {
        if assetSelection == "NOID" {
            if unresolved {
                guard let raw=node.balanceMicronoid,let verified=UInt64(raw) else {return "A payment is pending · waiting for your verified balance"}
                // Build 237: what can be sent right now is the coins no pending payment is using. Change from a pending
                // payment only comes back when it confirms, so it isn't counted yet (Max sends exactly this, minus the fee).
                let free=node.spendableNow(owner:wallet.address,excluding:pendingSlots) ?? (verified >= reservedMicronoid ? verified - reservedMicronoid : 0)
                return wallet.amount((Amounts.format(String(free)) ?? "0")+" NOID available now · "+(Amounts.format(String(verified >= free ? verified-free : 0)) ?? "0")+" held until your pending payment confirms")
            }
            return noidAvailable.map {wallet.amount($0+" NOID available")} ?? "Waiting for your verified balance"
        }
        guard let item=selectedNative else{return "Refresh holdings to choose this asset"}
        if live.savedSnapshotDate != nil {return "Last saved holding · refresh before sending"}
        // Build 236 (owner: "it should show how many are available to send, not 0"): only what a pending payment actually
        // uses is held; the rest is shown as available.
        if item.type == "nft" {return "NFT #"+item.text("serial")+(heldByPending(item) ? " · held by a pending payment" : "")}
        if GatewayConfiguration.saved == nil {
            guard let spendable=spendableTokenUnits(item) else {
                return "Wait for tokens and NFTs to finish updating before sending"
            }
            return wallet.amount(Self.availableLine(total:spendable,held:min(spendable,heldTokenUnits(item))))
        }
        guard let units=UInt64(item.text("units")) else {return wallet.amount("— available")}
        return wallet.amount(Self.availableLine(total:units,held:heldByPending(item) ? units : 0))
    }
    /// "X available to send", with the amount a pending payment is holding when there is one.
    static func availableLine(total:UInt64,held:UInt64) -> String {
        let free=total >= held ? total-held : 0
        let shown=(Amounts.format(String(free)) ?? "0")+" available to send"
        return held==0 ? shown : shown+" · "+(Amounts.format(String(held)) ?? "0")+" held by a pending payment"
    }
    /// Coin slots used by this wallet's pending payments (from the saved payment records).
    private var pendingSlots:Set<UInt64> {
        Set(ledgerEntries.flatMap { entry -> [UInt64] in
            ((entry["claims"] as? [String:Any])?["inputs"] as? [[Any]] ?? []).compactMap { ($0.first as? NSNumber)?.uint64Value }
        })
    }
    private func heldByPending(_ item:NativeItem) -> Bool {
        if exclusivePending {return true}
        guard let slot=UInt64(item.text("slot_index")) else {return unresolved}
        return pendingSlots.contains(slot)
    }
    /// Units of this token sitting in coins a pending payment is using.
    private func heldTokenUnits(_ item:NativeItem) -> UInt64 {
        var total:UInt64=0
        for entry in live.holdings where entry.type=="token" && entry.asset==item.asset && entry.text("owner")==wallet.address && heldByPending(entry) {
            total=total.addingReportingOverflow(UInt64(entry.text("units")) ?? 0).partialValue
        }
        return total
    }
    private var quickReviewAction:some View {
        VStack(spacing:10) {
            if wallet.localWallet?.recoveryVerified != true {Text("Confirm your wallet backup before sending.").font(Theme.caption).foregroundStyle(.orange)}
            Button {
                inputFocused=false
                if assetSelection == "NOID" {prepare()}
                else if let item=selectedNative {reviewNative(item)}
            } label: {ThemedLabel(splitCoins ? "Review split" : combineCoins ? "Review combine" : assetSelection == "NOID" ? "Review payment" : "Review transfer", systemImage: "arrow.right")}
                .buttonStyle(MintButtonStyle())
                .disabled(!readyForReview || checkingContact != nil || !AddressValidator.valid(recipient) || (recipient == wallet.address && !combineCoins && !(allowSelfSend && assetSelection == "NOID" && standardKind == .noid)) || wallet.localWallet?.recoveryVerified != true || !fixedAmountOK || (assetSelection == "NOID" ? !noidAmountValid : live.savedSnapshotDate != nil || selectedNative == nil || (selectedNative?.type == "token" && !tokenAmountValid)))
        }
    }
    /// Build 134 (owner, 23 Dec, after a tester added up a split): when a transfer makes a new coin, part of the fee is
    /// destroyed by the network for the new coin slot. It's already in the fee above; this line says how much.
    @ViewBuilder private var slotBurnNote:some View {
        if let text=Self.slotBurnText(newSlots:(plan?["new_slots"] as? NSNumber)?.intValue,burn:plan?["slot_burn_micronoid"] as? String) {
            Text(text).font(Theme.caption).foregroundStyle(Theme.secondary)
        }
    }
    static func slotBurnText(newSlots:Int?,burn:String?)->String? {
        guard let newSlots,newSlots>0,let burn,let micro=UInt64(burn),micro>0,let shown=Amounts.format(burn) else {return nil}
        _=micro
        return newSlots == 1
            ? L10n.f("Includes %@ NOID for 1 new coin slot. The network destroys this part; it isn't paid to anyone.",shown)
            : L10n.f("Includes %@ NOID for %@ new coin slots. The network destroys this part; it isn't paid to anyone.",shown,String(newSlots))
    }
    private var quickReviewDetails:some View {
        Panel {
            Text(combineCoins && plan?["to"] as? String == wallet.address ? (splitCoins ? "Review split" : "Review combine") : "Review exact payment").font(Theme.headline).id("payment-review")
            if splitCoins && plan?["to"] as? String == wallet.address {
                Label("Splits into 2 coins, in this same wallet", systemImage: "arrow.triangle.branch").font(Theme.subheadline)
            } else if combineCoins && plan?["to"] as? String == wallet.address, let pieces=(plan?["pieces"] as? NSNumber)?.intValue {
                Label("Combines \(pieces) pieces into 1, in this same wallet", systemImage: "arrow.triangle.merge").font(Theme.subheadline)
                if let left=(plan?["left_pieces"] as? NSNumber)?.intValue, left>0 {
                    Text("\(left) smaller pieces stay as they are. One transfer can combine up to 504; run Combine again after this one confirms.").font(Theme.caption).foregroundStyle(Theme.secondary)
                }
            }
            Text(review?["to"] as? String ?? "").font(.caption.monospaced()).textSelection(.enabled)
            LabeledContent("Amount",value:(Amounts.format(review?["amount_micronoid"] as? String ?? "") ?? "—")+" NOID")
            LabeledContent("Network fee",value:(Amounts.format(review?["fee_micronoid"] as? String ?? "") ?? "—")+" NOID")
            slotBurnNote
            LabeledContent("Total",value:(Amounts.format(review?["total_micronoid"] as? String ?? "") ?? "—")+" NOID")
            if let raw=review?["amount_micronoid"] as? String,let usd=usdForAmount(raw) {LabeledContent("Estimated value",value:wallet.amount(usd))}
            if let expiry=plan?["valid_through_height"] as? NSNumber {LabeledContent("Last eligible block",value:expiry.stringValue)}
            if plan?["send_max"] as? Bool == true {Text("Max sends everything available, minus the fee.").font(Theme.caption).foregroundStyle(Theme.secondary)}
            if plan?["using_saved_state"] as? Bool == true, offlineSend {Text("Offline: uses your last verified balance, which may have changed.").font(Theme.caption).foregroundStyle(.orange)}
            Button(offlineSend ? "Approve and save payment" : "Confirm payment") {confirmSend=true}
                .buttonStyle(MintButtonStyle()).disabled(busy)
            Button("Edit transfer") {plan=nil;review=nil}.disabled(busy)
        }
    }
    /// Build 237: "Previous transfer confirming · 5 of 18 confirmations" once it is in a block.
    private var previousTransferTitle:String {
        "Previous transfer confirming"+(PendingLedger.confirmationText(id:pending?["txid"] as? String,verifiedHeight:node.verifiedHeight).map { " · "+$0 } ?? "")
    }
    private var quickPendingPayment:some View {
        Panel {
            if !pendingLoaded {ProgressView("Checking previous payment…")}
            else if unresolved {
                HStack(alignment:.top,spacing:12) {
                    VStack(alignment:.leading,spacing:4) {
                        Label(previousTransferTitle,systemImage:"clock.arrow.circlepath").font(Theme.subheadline)
                        pendingReservationDetails
                    }
                    Spacer(minLength:0)
                    pendingActions
                }
                if pending?["state"] as? String != "authorized" {Button("Cancel unsigned preparation",role:.destructive) {cancelPreparation()}.disabled(busy)}
            } else if pending?["state"] as? String == "expired" {
                Text("Previous transfer's window closed; its result is shown in Activity.").font(Theme.caption).foregroundStyle(Theme.secondary)
            }
        }
    }

    @ViewBuilder
    private var recoverySection: some View {
            if wallet.localWallet?.recoveryVerified != true {
                Section("Sending unavailable") {
                    Text(wallet.localWallet == nil ? "This is a watch-only wallet. Import its master key to send." : "Confirm your wallet backup before approving a payment.")
                    NavigationLink("Wallet and backup") { WalletSetupView() }
                }.themedRow()
            }
    }

    @ViewBuilder
    private var assetSection: some View {
        Section {
            if !fixedAmount {
            Picker("Asset type",selection:Binding(get:{standardKind},set:{chooseStandardKind($0)})) {
                ForEach(SendAssetKind.allCases,id:\.self) {kind in Text(L10n.t(kind.rawValue)).tag(kind)}
            }.pickerStyle(.segmented)
            }
        }.themedRow(standard: Theme.panel)
    }

    private func chooseStandardKind(_ kind:SendAssetKind) {
        standardKind=kind
        if kind == .noid {assetSelection="NOID";return}
        let type=kind == .token ? "token" : "nft"
        if let item=availableAssets.first(where:{$0.type == type}) {assetSelection=item.sendSelectionID}
        else {assetSelection=type+":unselected";amount="";sendMax=false}
    }

    @ViewBuilder
    private var recipientSection: some View {
        Section("Recipient") {
            HStack(spacing:8) {
                TextField("Paste or enter o1… address or @name",text:$recipient,axis:.vertical)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().focused($inputFocused)
                    .font(.footnote.monospaced())
                Button {inputFocused=false;showAddressBook=true} label:{Image(systemName:"person.crop.circle")}
                    .frame(width:40,height:44)
                    .accessibilityLabel("Choose connected or saved contact")
                Button {inputFocused=false;scanAddress=true} label:{Image(systemName:"qrcode.viewfinder")}
                    .frame(width:40,height:44)
                    .accessibilityLabel("Scan receiving address")
                PasteButton(payloadType:String.self) {values in
                    inputFocused=false
                    if let pasted=values.first,let address=ScannedAddress.parse(pasted) {recipient=address;error=nil}
                    else {error="Clipboard does not contain a valid Parano1d address."}
                }.labelStyle(.iconOnly).frame(width:40,height:44).accessibilityLabel("Paste receiving address")
            }.buttonStyle(.borderless).font(.system(size:19)).frame(minHeight:44)
            if AddressValidator.valid(recipient) {HighlightedAddress(address:recipient)}
            if AddressValidator.valid(recipient) {
                HStack {
                    Text(quickName(recipient)).font(Theme.caption).foregroundStyle(Theme.secondary)
                    Spacer()
                    Button("Save address") {inputFocused=false;saveRecipient=true}.font(Theme.caption)
                }
            }
            if NameRules.typedName(recipient) != nil && !fixedRecipient {
                NameLookupCard(typed:recipient){v in recipient=v.address;sentName=v;editingRecipient=false;inputFocused=false;error=nil}
            } else if !recipient.isEmpty && !AddressValidator.valid(recipient) {
                Text("Enter or scan a valid o1… address or @name.").font(Theme.footnote).foregroundStyle(.orange)
            }
        }.themedRow(standard: Theme.panel)
    }

    @ViewBuilder
    private var amountSection: some View {
        Section("Amount") {
            HStack(alignment:.center,spacing:12) {
                assetChoice(size:48)
                Spacer(minLength:4)
                if standardKind == .nft {
                    Text(selectedNative.map {"#"+$0.text("serial")} ?? "Select NFT").font(Theme.subheadline).lineLimit(1)
                } else {
                    VStack(alignment:.trailing,spacing:5) {
                        HStack(spacing:8) {
                            if sendMax {Text("Max").font(Theme.editorial(30))}
                            else if fixedAmount {Text(amount + " NOID").font(Theme.editorial(30)).accessibilityLabel("Amount to send")}
                            else {
                                if usdMode && standardKind == .noid {
                                    TextField("$0",text:$usdText).font(Theme.editorial(AmountFont.size(usdText,base:32))).keyboardType(.decimalPad)
                                        .focused($inputFocused).multilineTextAlignment(.trailing).frame(maxWidth:AmountFont.width(usdText))
                                        .accessibilityLabel("Amount to send in US dollars")
                                } else {
                                    TextField("0",text:$amount).font(Theme.editorial(AmountFont.size(amount,base:32))).keyboardType(.decimalPad)
                                        .focused($inputFocused).multilineTextAlignment(.trailing).frame(maxWidth:AmountFont.width(amount))
                                        .accessibilityLabel("Amount to send")
                                }
                            }
                            if !fixedAmount {
                            Button("Max") {setMaximum()}
                                .disabled(standardKind == .noid ? !node.enabled : selectedNative == nil)
                                .font(Theme.control).buttonStyle(ThemedButtonStyle())
                            }
                        }
                        Text(quickBalance).font(Theme.caption2).foregroundStyle(Theme.secondary).lineLimit(2)
                    }
                }
            }
            if fixedAmount {Text(fixedRecipient ? "The amount you chose for this vault." : "The gift card's amount. To change it, make a new card.").font(Theme.caption).foregroundStyle(Theme.secondary)}
            if standardKind == .noid && !fixedAmount && !sendMax {HStack {usdLine;Spacer();SendUnitSwitch(usd:$usdMode)}}
            if standardKind != .nft && !fixedAmount {
                HStack(spacing:8) {
                    ForEach([25,50,75],id:\.self) {percent in
                        Button("\(percent)%") {
                            if standardKind == .noid {setPercentage(percent)}
                            else if let item=selectedNative {setTokenPercentage(percent,item)}
                        }.disabled(standardKind == .noid ? noidAvailable == nil : selectedNative == nil)
                    }
                    if sendMax {Button("Edit amount") {sendMax=false;amount=""}}
                }.font(Theme.control).buttonStyle(ThemedButtonStyle())
            }
            if let item=selectedNative,item.type == "nft" {CollectionNameLabel(id:item.collection).font(Theme.caption)}
            if assetSelection != "NOID" && !nativeHoldingsAtVerifiedParent {
                // Shown while the phone brings its token and NFT data up to the verified block.
                HStack(alignment:.top,spacing:10) {
                    if node.running || live.refreshing {ProgressView().tint(Theme.mint)}
                    else {Image(systemName:"exclamationmark.triangle").foregroundStyle(.orange)}
                    VStack(alignment:.leading,spacing:4) {
                        Text(node.running || live.refreshing ? "Getting tokens and NFTs ready…" : "Tokens and NFTs aren't ready to send yet").font(Theme.subheadline.weight(.medium))
                        Text(nativeBlockReason.replacingOccurrences(of:" No transaction was signed.",with:"")).font(Theme.caption).foregroundStyle(Theme.secondary)
                        NavigationLink("Network check") {NetworkStatusView()}.font(Theme.caption).foregroundStyle(Theme.mint)
                    }
                }
            }
        }.themedRow(standard: Theme.panel)
    }

    private var standardSummary:some View {
        Section("Transaction summary") {
            LabeledContent("Amount",value:standardAmountDescription)
            LabeledContent("Network fee",value:feeEstimate.map {"About "+$0+" NOID"} ?? "Shown before you approve")
            if standardKind == .noid {LabeledContent("Total",value:totalEstimate.map {"About "+$0+" NOID"} ?? "Shown before you approve")}
            if feeEstimate != nil {
                Text(standardKind == .noid ? "Estimated from your last payment. The exact fee is read from the transaction and shown before you approve." : "Estimated from your last transfer. The exact fee is read from the transaction and shown before you approve.")
                    .font(Theme.caption).foregroundStyle(Theme.secondary)
            }
        }.font(Theme.subheadline).themedRow(standard: Theme.panel)
    }
    /// Fee estimates: the exact fee of the last payment or token/NFT transfer this phone prepared (fees follow
    /// the network's size, so they change slowly). Nothing private: just a number. The review shows the exact fee.
    @AppStorage("send.lastFee.noid") private var lastNoidFee=""
    @AppStorage("send.lastFee.native") private var lastNativeFee=""
    private var feeEstimate:String? {
        var raw=standardKind == .noid ? lastNoidFee : lastNativeFee
        if raw.isEmpty, let saved=ledgerEntries.compactMap({ $0["local_fee"] as? String }).first { raw=saved }
        guard let value=UInt64(raw),value>0,value<=100_000 else{return nil}
        return Amounts.format(String(value))
    }
    private var totalEstimate:String? {
        guard standardKind == .noid,let shown=feeEstimate,let feeText=Amounts.parse(shown),let fee=UInt64(feeText),fee>0,!sendMax,let raw=Amounts.parse(amount),let value=UInt64(raw),value>0 else{return nil}
        let (sum,overflow)=value.addingReportingOverflow(fee); guard !overflow else{return nil}
        return Amounts.format(String(sum))
    }
    private var standardAmountDescription:String {
        if standardKind == .nft {return selectedNative.map {"NFT #"+$0.text("serial")} ?? "Choose NFT"}
        if sendMax {return "Max NOID · fee deducted at review"}
        return amount.isEmpty ? "Enter amount" : amount+(standardKind == .noid ? " NOID" : " tokens")
    }
    private var standardReviewAction:some View {
        Button {
            inputFocused=false
            if standardKind == .noid {prepare()}
            else if let item=selectedNative {reviewNative(item)}
        } label:{ThemedLabel("Review transfer", systemImage: "arrow.right")}
            .buttonStyle(MintButtonStyle())
            .disabled(!(standardKind == .noid ? readyForReview : readyForNative) || !AddressValidator.valid(recipient) || (recipient == wallet.address && !combineCoins && !(allowSelfSend && assetSelection == "NOID" && standardKind == .noid)) || wallet.localWallet?.recoveryVerified != true || !fixedAmountOK || (standardKind == .noid ? !noidAmountValid : live.savedSnapshotDate != nil || selectedNative == nil || (standardKind == .token && !tokenAmountValid)))
    }

    @ViewBuilder
    private var reviewSection: some View {
                if let review {
                    Section("Confirm exact terms") {
                        Text(review["to"] as? String ?? "").font(.caption.monospaced()).textSelection(.enabled)
                        LabeledContent("Amount",value:(Amounts.format(review["amount_micronoid"] as? String ?? "") ?? "—")+" NOID")
                        if let raw=review["amount_micronoid"] as? String,let usd=usdForAmount(raw){LabeledContent("Estimated value",value:wallet.amount(usd))}
                        LabeledContent("Network fee",value:(Amounts.format(review["fee_micronoid"] as? String ?? "") ?? "—")+" NOID")
                        if let raw=review["fee_micronoid"] as? String,let usd=usdForAmount(raw){LabeledContent("Fee value",value:wallet.amount(usd))}
                        slotBurnNote
                        if plan?["busy_fee"] as? Bool == true {
                            Label("The network is busy, so the fee is higher than usual.",systemImage:"gauge.with.dots.needle.67percent").font(Theme.caption).foregroundStyle(.orange)
                        }
                        LabeledContent("Total",value:(Amounts.format(review["total_micronoid"] as? String ?? "") ?? "—")+" NOID")
                        Text("The fee goes to the network, not to Parano1d or KoAjent.").font(Theme.caption).foregroundStyle(Theme.secondary)
                        if plan?["send_max"] as? Bool == true {Text("Max sends every coin not held by a pending transfer, minus the fee above.").font(Theme.footnote)}
                        if plan?["adjusted_to_max"] as? Bool == true {Text("Amount plus fee was more than you have, so this sends the maximum minus the fee.").font(Theme.footnote).foregroundStyle(Theme.mint)}
                        if let expiry=plan?["valid_through_height"] as? NSNumber {
                            LabeledContent("Last eligible block",value:expiry.stringValue)
                        }
                        if plan?["using_saved_state"] as? Bool == true, offlineSend {
                            Text("Offline: uses your last verified balance. Saved now, sent when you're back online. It can still fail.").font(Theme.footnote)
                        }
                        Button(offlineSend ? "Approve and save payment" : "Confirm payment") {inputFocused=false;confirmSend=true}.buttonStyle(MintButtonStyle())
                    }.themedRow().id("payment-review")
                }
    }

    @ViewBuilder private var pendingSummary: some View {
        if !pendingLoaded {Text("Checking saved payment…").font(Theme.caption)}
        if unresolved {
            Section {
                HStack(alignment:.top,spacing:12) {
                    Image(systemName:"clock.arrow.circlepath").foregroundStyle(.orange).padding(.top,2)
                    VStack(alignment:.leading,spacing:4) {
                        Text(checkingSettlement ? "Confirming previous transfer…" : previousTransferTitle).font(Theme.subheadline)
                        pendingReservationDetails
                    }
                    Spacer(minLength:0)
                    pendingActions
                }
                if pending?["state"] as? String != "authorized" {Button("Cancel unsigned preparation",role:.destructive){cancelPreparation()}.disabled(busy)}
            }.themedRow()
        } else if pending?["state"] as? String == "expired" {
            Text("Previous transfer's window closed; its result is shown in Activity.").font(Theme.caption).foregroundStyle(Theme.secondary)
        }
    }

    private func handleDisappearance() {
        // A modal may trigger disappearance; retain its recipient/form state.
        guard !scanAddress, !nativeReview, !showAddressBook, !saveRecipient else { return }
        visible = false
        generation = UUID()
        busy = false
        node.transactionFlowActive = false
        node.composingPayment = false
        plan = nil
        review = nil
    }

    @MainActor private func loadTokenNames() async {
        let saved=(try? JSONDecoder().decode([String:String].self,from:savedTokenNames)) ?? [:]
        for item in availableAssets where item.type == "token" {
            if let name=saved[item.text("metadata_hash")] {tokenNames[item.asset]=name}
        }
        guard !wallet.offlineMode,(UserDefaults.standard.object(forKey:"externalMedia") as? Bool ?? true) else{return}
        for item in availableAssets where item.type == "token" && tokenNames[item.asset] == nil {
            guard !Task.isCancelled else{return}
            if let name=try? await AssetMedia.shared.loadName(hash:item.text("metadata_hash")),!Task.isCancelled {
                tokenNames[item.asset]=name
                var cache=(try? JSONDecoder().decode([String:String].self,from:savedTokenNames)) ?? [:]
                cache[item.text("metadata_hash")]=name
                if cache.count<=512,let bytes=try? JSONEncoder().encode(cache){savedTokenNames=bytes}
            }
        }
    }
    private func loadAddresses() async {
        guard let root,!wallet.locked else{return}
        do {
            let values=try await WalletAddressBook.shared.load(root:root)
            guard !wallet.locked,self.root==root else{return}
            addressEntries=values
            contactCategories=(try? await WalletAddressBook.shared.categories(root:root)) ?? []
            let contacts=try await ContactBook.shared.load()
            guard !wallet.locked,self.root==root else{return}
            connectedContacts=contacts
            let rows=(try? await LocalPaymentHistory.shared.load(root:root,owner:wallet.address)) ?? []
            guard !wallet.locked,self.root==root else{return}
            var seen=Set<String>()
            recentAddresses=rows.compactMap { $0["recipient"] as? String }
                .filter {AddressValidator.valid($0) && $0 != wallet.address && seen.insert($0).inserted}
        }catch{self.error=error.localizedDescription}
    }
    private func checkPendingSettlement() async {
        // Build 235: never while a new payment is being filled in or reviewed, so this check can't hold up Review.
        guard plan==nil,!node.userTransactionFirst else{return}
        guard visible,tabActive,phase == .active,!busy,!checkingSettlement,!wallet.locked,!wallet.offlineMode,!node.running,
              pending?["state"] as? String == "authorized",let id=pending?["txid"] as? String,let root,
              Date().timeIntervalSince(lastSettlementCheck)>=20 else{return}
        let token=generation
        checkingSettlement=true;lastSettlementCheck=Date()
        defer{checkingSettlement=false}
        guard let directory=try? PaymentStorage.directory(root:root).path else {
            status="Payment storage is locked right now. This payment's coins stay held."
            return
        }
        if node.verifiedHeight != nil,
           await PaymentReconciliation.releaseAfterVerifiedExpiry(id:id,directory:directory,node:node,force:true) {
            guard valid(token) else{return}
            await loadPending()
            status="Not confirmed in time, so its coins are free again. To avoid paying twice, wait until Activity says Completed or Didn't go through before sending again."
            return
        }
        do {
            let (_,receipt,hex)=try await node.fetchSettlement(transactionID:id)
            guard valid(token),pending?["txid"] as? String==id else{return}
            guard let receipt else {
                if await PaymentReconciliation.releaseAfterVerifiedExpiry(id:id,directory:directory,node:node) {
                    await loadPending();status="Not confirmed in time. To avoid paying twice, wait until Activity says Completed or Didn't go through before sending again."
                }
                return
            }
            guard receipt.finalized,let hex else{return}
            if try await PaymentReconciliation.apply(receipt:receipt,hex:hex,root:root,node:node) {
                guard valid(token) else{return}
                await loadPending();status="Previous payment finalized. Ready for a new payment."
            }
        }catch{
            guard valid(token) else{return}
            if await PaymentReconciliation.releaseAfterVerifiedExpiry(id:id,directory:directory,node:node) {
                await loadPending();status="Not confirmed in time. To avoid paying twice, wait until Activity says Completed or Didn't go through before sending again."
            } else {status="Previous payment could not yet be reconciled. Use Receipt and verification for details."}
        }
    }
    private func clear(){generation=UUID();plan=nil;review=nil;recipient="";sentName=nil;amount="";assetSelection="NOID";standardKind = .noid;sendMax=false;pending=nil;pendingLoaded=false;addressEntries=[];connectedContacts=[];recentAddresses=[];checkingContact=nil;busy=false;error=nil;status=nil;scanAddress=false;nativeReview=false;nativeRequest=[:];showAddressBook=false;saveRecipient=false;showVerification=false;inputFocused=false}
    private func reviewNative(_ item:NativeItem,retried:Bool=false) {
        inputFocused=false
        // Owner, 1 Dec: the first tap on Review used to stop at "Refresh holdings at verified block N". When the asset
        // State already matches the verified block, refresh the holdings here and continue on the same tap.
        if !retried,GatewayConfiguration.saved == nil,node.enabled,!wallet.offlineMode,
           live.savedSnapshotDate != nil || !nativeHoldingsAtVerifiedParent,
           let hash=node.verifiedHash,node.nativeStateHash==hash {
            error=nil;status="Updating holdings to the latest verified block…"
            let owner=wallet.address,selection=item.sendSelectionID
            Task { @MainActor in
                await live.refreshAndWait(owner:owner,offline:false)
                guard wallet.address==owner else{return}
                status=nil
                reviewNative(availableAssets.first(where:{$0.sendSelectionID==selection}) ?? item,retried:true)
            }
            return
        }
        guard live.savedSnapshotDate == nil else {error="Refresh token and NFT holdings before sending. The saved inventory is for display only.";return}
        guard readyForNative else{error=exclusivePending ? "A transfer is still using your whole balance. Try again once it confirms." : ledgerEntries.count >= 20 ? "Twenty transactions are pending. Wait for some to confirm." : "Wait for the current step to finish.";return}
        guard wallet.localWallet?.recoveryVerified == true else {error="Import a signing wallet and confirm its backup before sending.";return}
        guard !wallet.offlineMode else {error="Reconnect before preparing a native asset transfer.";return}
        if GatewayConfiguration.saved == nil {
            guard node.enabled,nativeHoldingsAtVerifiedParent else {
                error=nativeBlockReason
                return
            }
        }
        guard AddressValidator.valid(recipient),recipient != wallet.address else{error="Choose a valid recipient other than this wallet.";return}
        if item.type == "nft" {
            guard item.text("owner")==wallet.address else{error="This NFT is not owned by the selected address.";return}
            if GatewayConfiguration.saved == nil {
                guard let height=node.verifiedHeight,height<UInt64.max,
                      let unlock=UInt64(item.text("unlock_height")),unlock<=height+1,
                      item.fields["reserved"] as? Bool == false else {
                    error="This NFT is locked or reserved at the verified block. It cannot be sent yet."
                    return
                }
            }
            nativeRequest=["action":"transfer_nft","collection_id":item.collection,"serial":item.text("serial"),"recipient":recipient]
        } else {
            guard item.type == "token",let units=Amounts.parse(amount).flatMap({UInt64($0)}),units>0,
                  let available=transferableTokenUnits(item),units<=available else{
                error="Enter an amount you have, up to six decimals."
                return
            }
            nativeRequest=["action":"transfer_token","asset_id":item.asset,"units":String(units),"recipient":recipient]
        }
        // Same lookalike-address check as NOID payments, before the review opens.
        let to=recipient
        Task { @MainActor in
            do { try await AddressSafety.check(to,wallet:wallet,extra:recentAddresses,retry:{nativeReview=true}); nativeReview=true }
            catch let alert as AddressSafety.Lookalike { lookalikeAlert=alert }
            catch { self.error=error.localizedDescription; nativeRequest=[:] }
        }
    }
    private func setPercentage(_ percent:Int) {
        usdMode=false
        guard let available=noidAvailable.flatMap(Amounts.parse).flatMap({UInt64($0)}) else{return}
        // 100% is Max: everything spendable minus the fee (the fee can't come from nowhere).
        if percent >= 100 { sendMax=true;amount="";return }
        let raw=(available/100)*UInt64(percent)+(available%100)*UInt64(percent)/100
        amount=Amounts.format(String(raw)) ?? "";sendMax=false
    }
    private func setTokenPercentage(_ percent:Int,_ item:NativeItem) {
        guard let available=transferableTokenUnits(item) else{amount="";return}
        let raw=(available/100)*UInt64(percent)+(available%100)*UInt64(percent)/100
        amount=Amounts.format(String(raw)) ?? ""
    }
    private func valid(_ token:UUID)->Bool{token==generation && visible && tabActive && !wallet.locked && !Task.isCancelled}
    private func perform(_ action:@escaping(UUID) async throws -> Void) {
        guard !busy,!wallet.locked else{return}
        let token=generation;busy=true;error=nil;offlineHint=false
        Task { @MainActor in
            defer{if token==generation{busy=false}}
            do{try await action(token)}catch{if valid(token){self.error=error.localizedDescription;await loadPending()}}
        }
    }
    private func loadPending() async {
        guard let root,!wallet.locked else{return};let token=generation
        do {
            let result=try await NativeCore.shared.call(["op":"payment_pending","journal_directory":PaymentStorage.directory(root:root).path])
            guard token==generation,!wallet.locked else{return};let shown=wallet.address;pending=(result["pending"] as? [String:Any]).flatMap { $0["owner"] as? String == shown ? $0 : nil } ?? PendingLedger.unresolved(result,owner:shown).first;pendingLoaded=true
            let height=node.balanceHeight ?? node.lastBalance?.height;let confirmed=await PendingLedger.confirmedHeights(result,owner:shown)
            guard token==generation,!wallet.locked else{return};ledgerEntries=PendingLedger.outstanding(result,owner:shown,balanceHeight:height,confirmed:confirmed)
            if pending?["state"] as? String == "finalized" {status="Previous payment finalized. Ready for a new payment."}
        }catch{if token==generation{self.error=error.localizedDescription}}
    }
    private func prepare() {
        guard readyForReview else{error=exclusivePending ? "A transfer is still using your whole balance. Try again once it confirms." : ledgerEntries.count >= 20 ? "Twenty transactions are pending. Wait for some to confirm." : "Wait for the current step to finish.";return}
        guard wallet.localWallet?.recoveryVerified == true else {error="Import a signing wallet and confirm its backup before sending.";return}
        guard AddressValidator.valid(recipient),recipient != wallet.address || (combineCoins && standardKind == .noid) || (allowSelfSend && standardKind == .noid) else{error="Choose a valid recipient other than this wallet.";return}
        let requested=sendMax ? nil : Amounts.parse(amount)
        guard sendMax || (requested.flatMap({UInt64($0)}) ?? 0)>0 else{error="Enter a positive NOID amount or choose Max.";return}
        guard fixedAmountOK else{error="This gift card is funded with exactly its own amount. To change it, make a new card.";return}
        guard !fixedRecipient || recipient == initialRecipient else{error="This payment request's address can't be changed. Close to reject it.";return}
        let to=recipient;let owner=wallet.address
        let max=sendMax
        checkReach()
        perform {token in
            do { try await AddressSafety.check(to,wallet:wallet,extra:recentAddresses,retry:{prepare()}) }
            catch let alert as AddressSafety.Lookalike { lookalikeAlert=alert; return }
            // Build 63/259: the same amount to the same address as a payment approved minutes ago asks once.
            if !max,let hit=DuplicateSend.match(to:to,amount:requested,in:DuplicateSend.entries()),!DuplicateSend.acknowledged.contains(hit.key) {
                duplicateAlert=hit; return
            }
            // Build 230 (speed): a plan made in the background while typing, from the same verified data, with the same
            // inputs and the same pending list, under 20 s old, is shown at once. Nothing in it is signed or reserved;
            // approval still re-checks the block (payment_epoch_check) before signing.
            if let ready=preplan,ready.key==preplanKey(to:to,owner:owner,max:max,requested:requested),
               Date().timeIntervalSince(ready.at)<20 {
                preplan=nil
                guard valid(token) else{return}
                if ready.plan["adjusted_to_max"] as? Bool == true { sendMax=true;amount="" }
                plan=ready.plan;review=ready.review
                if let fee=ready.plan["fee_micronoid"] as? String {lastNoidFee=fee}
                return
            }
            let made=try await planNOID(to:to,owner:owner,max:max,requested:requested,live:true,token:token)
            guard valid(token) else{return}
            if made.plan["adjusted_to_max"] as? Bool == true { sendMax=true;amount="" }
            plan=made.plan;review=made.review
            if let fee=made.plan["fee_micronoid"] as? String {lastNoidFee=fee}
        }
    }
    /// Identifies a background plan: same wallet, recipient, amount or Max, pending list and verified block.
    private func preplanKey(to:String,owner:String,max:Bool,requested:String?)->String {
        "\(owner)|\(to)|\(max)|\(requested ?? "")|\(ledgerEntries.count)|\(node.verifiedHeight.map(String.init) ?? "")"
    }
    /// Plans and reviews a NOID payment without changing the screen. `live:false` only uses this phone's saved verified
    /// data (used for the background plan while typing); `live:true` falls back to a live plan as before.
    private func planNOID(to:String,owner:String,max:Bool,requested:String?,live:Bool,token:UUID) async throws -> (plan:[String:Any],review:[String:Any]) {
            // Speed (owner, 1 Dec: "website speed in the app"): when this phone verified the chain and this wallet in the
            // last two minutes, plan straight from that verified data instead of re-syncing first. Same checks, same
            // approval; if those saved proofs can't be used, it plans live as before. The network rejects any coin
            // already spent, and this wallet's own pending payments are still planned around.
            let fresh = !offlineSend && node.savedPlanningUsable && !PrivacyLevel.peerWallet
            guard live || fresh || offlineSend else{throw AppFailure("No recent verified data to plan from.")}
            var input:[String:Any]=["op":"payment_plan","owner":owner,"address":to,"use_cached":offlineSend || fresh]
            // The node reads pending reservations from this wallet's ledger and plans around them.
            if let root {input["journal_directory"]=try PaymentStorage.directory(root:root).path}
            if max {input["send_max"]=true}
            else if let requested,let formatted=Amounts.format(requested){input["amount"]=formatted}
            var result:[String:Any]
            var sendsMax=max
            do {
                do { result=try await node.paymentOperation(input,quiet:!live) }
                catch {
                    guard live,fresh,valid(token) else{throw error}
                    input["use_cached"]=false
                    result=try await node.paymentOperation(input,quiet:!live)
                }
            } catch {
                // Owner, 1 Dec: "a max send always sends the max amount with fees". An amount this wallet can cover but
                // not together with the fee (the whole balance typed in, for example) is planned as Max instead:
                // everything spendable that isn't reserved by a pending payment, minus the fee. Review shows the exact
                // amount before anything is signed. An amount above everything spendable still fails as before.
                guard !max,valid(token),String(describing:error).localizedCaseInsensitiveContains("insufficient") ||
                      error.localizedDescription.localizedCaseInsensitiveContains("insufficient") else{throw error}
                var maxInput=input;maxInput["amount"]=nil;maxInput["send_max"]=true
                let maxResult=try await node.paymentOperation(maxInput,quiet:!live)
                guard let planned=(maxResult["total"] as? String).flatMap(Amounts.parse).flatMap({UInt64($0)}),
                      let wanted=requested.flatMap({UInt64($0)}),wanted<=planned else{throw error}
                result=maxResult;sendsMax=true
            }
            guard valid(token),wallet.address==owner,result["owner"] as? String==owner,result["to"] as? String==to,
                  result["send_max"] as? Bool == sendsMax,
                  let plannedAmount=result["amount"] as? String,let raw=Amounts.parse(plannedAmount),
                  (sendsMax || raw==requested),let fee=result["fee"] as? String,let feeRaw=Amounts.parse(fee),
                  let unsigned=result["unsigned_intent"] as? String,let digest=result["review_id"] as? String,
                  let chain=result["chain_id"] as? String else{throw AppFailure("Payment plan differs from your request.")}
            let request:[String:Any]=["op":"payment_review","unsigned_intent":unsigned,"review_id":digest,"owner":owner,"to":to,"amount_micronoid":raw,"fee_micronoid":feeRaw,"maximum_fee_micronoid":"100000","chain_id":chain,"send_max":sendsMax,"using_saved_state":result["using_saved_state"] as? Bool ?? false]
            let checked=try await NativeCore.shared.call(request)
            var displayed=request
            displayed["valid_through_height"]=result["valid_through_height"]
            displayed["busy_fee"]=result["busy_fee"] as? Bool ?? false
            if sendsMax != max { displayed["adjusted_to_max"]=true }
            displayed["pieces"]=result["pieces"]
            // iOS 107: the Combine coins map (this wallet's coins and the verified header's coin space).
            displayed["coins"]=result["coins"]; displayed["coin_count"]=result["coin_count"]; displayed["space"]=result["space"]; displayed["height"]=result["height"]
            displayed["left_pieces"]=result["left_pieces"]
            // Build 134: the part of the fee the network destroys for new coin slots (shown under Network fee).
            displayed["new_slots"]=result["new_slots"]; displayed["slot_burn_micronoid"]=result["slot_burn_micronoid"]
            // Combine coins: one piece already is one piece; never sign a transfer that changes nothing.
            if combineCoins && !splitCoins && to==owner, let pieces=(result["pieces"] as? NSNumber)?.intValue, pieces<=1 {
                throw AppFailure("Your NOID is already in one piece. There's nothing to combine.")
            }
            return (displayed,checked)
    }
    /// Build 230: plans quietly while the recipient and amount stay unchanged for a moment, so Review opens at once.
    /// Only from this phone's recent verified data, never a live network plan, and never while anything else runs.
    private func preplanQuietly() async {
        try? await Task.sleep(nanoseconds:700_000_000)
        guard !Task.isCancelled,!busy,plan==nil,readyForReview,standardKind == .noid,!wallet.offlineMode,
              !wallet.locked,!PrivacyLevel.peerWallet,node.savedPlanningUsable,
              wallet.localWallet?.recoveryVerified == true,
              AddressValidator.valid(recipient),recipient != wallet.address || combineCoins || allowSelfSend else{return}
        let requested=sendMax ? nil : Amounts.parse(amount)
        guard sendMax || (requested.flatMap({UInt64($0)}) ?? 0)>0 else{return}
        let to=recipient,owner=wallet.address,max=sendMax,token=generation
        let key=preplanKey(to:to,owner:owner,max:max,requested:requested)
        if preplan?.key==key,Date().timeIntervalSince(preplan!.at)<15 {return}
        guard let made=try? await planNOID(to:to,owner:owner,max:max,requested:requested,live:false,token:token),
              !Task.isCancelled,valid(token),recipient==to,sendMax==max,wallet.address==owner else{return}
        preplan=(key,Date(),made.plan,made.review)
    }
    /// The chain moved past the reviewed block (not a real failure of the payment).
    /// No peer or relay could be reached at all (Airplane mode, no signal).
    static func noNetwork(_ error:Error)->Bool {
        let text=error.localizedDescription+" "+String(describing:error)
        return text.contains("No mainnet peers answered") || text.contains("not connected to the internet") || text.contains("network connection was lost")
    }
    static func chainMoved(_ error:Error)->Bool {
        let text=error.localizedDescription+" "+String(describing:error)
        return text.contains("State advanced") || text.contains("review expired") || text.contains("State changed during")
    }
    private func authorize() {
        guard let plan,let expected=review?["txid"] as? String else{return}
        perform {token in
            let context:LAContext
            if let held=tapApproval,held.live,!sendMax,plan["amount_micronoid"] as? String==held.amountMicro,
               plan["to"] as? String==initialRecipient,!initialRecipient.isEmpty {context=held.context}
            else {context=try await wallet.requireAuthentication("Approve the reviewed NOID payment",fresh:true)}
            guard valid(token),plan["owner"] as? String==wallet.address else{return}
            // Build 230: optional pause before a large payment (Settings → Wallet → Large payments). Nothing is signed yet.
            if LargePaymentSafeguard.applies(totalMicronoid:review?["total_micronoid"] as? String ?? plan["amount_micronoid"] as? String) {
                holdCancelled=false
                for left in stride(from:LargePaymentSafeguard.seconds,to:0,by:-1) {
                    holdRemaining=left
                    try? await Task.sleep(nanoseconds:1_000_000_000)
                    if holdCancelled || !valid(token) {break}
                }
                holdRemaining=nil
                guard !holdCancelled,valid(token) else{status="Payment cancelled. Nothing was signed.";return}
            }
            // Optional second confirmation on the paired Apple Watch (Settings → Wallet → Apple Watch).
            try await WatchBridge.shared.confirmOnWatchIfRequired(title:"Approve this iPhone payment",recipient:plan["to"] as? String ?? "",
                                                                  amount:Amounts.format(plan["amount_micronoid"] as? String ?? ""),fee:Amounts.format(plan["fee_micronoid"] as? String ?? ""))
            guard valid(token) else{return}
            checkReach()
            if !offlineSend {
                let fresh = !node.boundaryStale && !PrivacyLevel.peerWallet
                var check:[String:Any]=["op":"payment_epoch_check","fresh_boundary":fresh,"owner":wallet.address,"unsigned_intent":plan["unsigned_intent"] ?? "","review_id":plan["review_id"] ?? ""]
                var epoch:[String:Any]=[:]
                var moved=false
                do {
                    do { epoch=try await node.paymentOperation(check) }
                    catch { guard fresh,valid(token) else{throw error}; check["fresh_boundary"]=false; epoch=try await node.paymentOperation(check) }
                } catch {
                    if Self.noNetwork(error) {
                        if valid(token) {offlineHint=true}
                        throw AppFailure("No connection. Nothing was sent. Turn on Offline mode below to save it and send later or over Bluetooth.")
                    }
                    guard Self.chainMoved(error) else{throw error}
                    moved=true
                }
                guard valid(token) else{return}
                // Build 43/242 (owner's screenshot: "State advanced; synchronize and retry" after Confirm): a new block
                // arrived between review and approval. Nothing was signed. The same payment is reviewed again at the new
                // block and shown for a fresh confirmation; it is never signed without that.
                if moved || epoch["review_id"] as? String != plan["review_id"] as? String {
                    let to=plan["to"] as? String ?? recipient
                    let requested=sendMax ? nil : Amounts.parse(amount)
                    let made=try await planNOID(to:to,owner:wallet.address,max:sendMax,requested:requested,live:true,token:token)
                    guard valid(token) else{return}
                    if made.plan["adjusted_to_max"] as? Bool == true { sendMax=true;amount="" }
                    self.plan=made.plan;review=made.review
                    if let fee=made.plan["fee_micronoid"] as? String {lastNoidFee=fee}
                    status="A new block arrived. Nothing was sent. Check the amount and fee, then confirm."
                    return
                }
            }
            // Build 55/251: an offline payment is planned from this phone's last verified block. If that block is old, the
            // payment's time to confirm may already be over (or nearly), and it would only fail later. Refuse it now,
            // before anything is signed.
            var offlineLeft:TimeInterval?
            if offlineSend,let planned=(plan["height"] as? NSNumber)?.uint64Value {
                let checkedAt = node.verifiedHeight == planned ? node.verifiedAt : (node.lastBalance?.height == planned ? node.lastBalance?.verifiedAt : nil)
                offlineLeft=PaymentWindow.secondsLeft(planHeight:planned,verifiedAt:checkedAt)
                if let left=offlineLeft,left<PaymentWindow.minimumOffline {
                    throw AppFailure("This phone's last chain check is too old for an offline payment: it would run out of time before it could confirm. Nothing was signed. Connect to the internet for a moment so the wallet can update, then send again.")
                }
            }
            var authorization=plan
            authorization["offline_delivery"]=offlineSend
            let authorized=try await WalletVault.shared.authorizePayment(authorization,source:.phone,context:context)
            // Build 233 (owner: "I left before it confirmed and it didn't show pending"): once the payment is signed it is
            // always recorded and sent, even if you leave this screen. Only the on-screen messages need the screen.
            let owner=plan["owner"] as? String ?? wallet.address
            guard authorized["txid"] as? String==expected,!wallet.locked,wallet.address==owner else{return}
            if let intent=authorized["intent_hex"] as? String {onAuthorized?(expected,intent)}
            if splitCoins,plan["to"] as? String == owner {CoinSplit.remember(txid:expected)}
            else if !combineCoins,plan["to"] as? String == owner {SelfSend.remember(txid:expected)}
            if let root {try? await LocalPaymentHistory.shared.record(root:root,owner:owner,id:expected,kind:"NOID transfer",amount:plan["amount_micronoid"] as? String,recipient:plan["to"] as? String,status:"Authorized locally · settlement not verified")}
            NotificationCenter.default.post(name:LocalPaymentHistory.changed,object:nil)
            if valid(token) {await loadPending()}
            if offlineSend {
                if valid(token) {status=(autoOffline ? "No connection, so this was approved as an offline payment. " : "")+"Payment saved. It sends when you're back online, or over Bluetooth in chat."+(offlineLeft.map { " It has "+PaymentWindow.roughly($0)+" to reach the network; after that it's cancelled and the coins stay yours." } ?? "");self.plan=nil;review=nil}
                return
            }
            guard let intent=authorized["intent_hex"] as? String,!wallet.locked,wallet.address==owner else{return}
            DuplicateSend.record(to:plan["to"] as? String ?? "",amount:plan["amount_micronoid"] as? String ?? "")
            // Build 236 (owner: "near immediate when sending"): the payment is signed and saved, so the screen finishes now
            // and the send carries on behind it. If it can't get out, it is resent automatically within a minute.
            let shownNow=Amounts.format(plan["amount_micronoid"] as? String ?? "").map {$0+" NOID"} ?? "Payment"
            var finishedEarly=false
            if returnsHome,valid(token) {
                finishedEarly=true
                node.composingPayment=false;sentFormKey="\(recipient)|\(amount)|\(sendMax)"
                self.plan=nil;review=nil
                SendOutcome.finish("Approved "+shownNow+" · sending");dismissSend()
            }
            // Build 234: ask iOS for the few seconds needed to finish sending if the app is closed right after approval.
            // If it still can't finish, the saved payment is sent automatically on the next check (PaymentReconciliation).
            let background=UIApplication.shared.beginBackgroundTask(withName:"Send approved payment")
            defer {if background != .invalid {UIApplication.shared.endBackgroundTask(background)}}
            let sent=try await node.paymentOperation(["op":"broadcast_send","intent_hex":intent,"txid":expected])
            guard sent["txid"] as? String==expected else{return}
            PaymentReconciliation.markSent(expected)
            node.composingPayment=false;sentFormKey="\(recipient)|\(amount)|\(sendMax)"
            let shown=Amounts.format(plan["amount_micronoid"] as? String ?? "").map {$0+" NOID"} ?? "Payment"
            if let named=sentName,named.address==(plan["to"] as? String) {NameCheck.rememberPaid(named.record.name,holder:named.address)}
            WalletActivityNotifications.sent(txid:expected,amountMicronoid:plan["amount_micronoid"] as? String,fee:plan["fee_micronoid"] as? String,recipient:plan["to"] as? String)
            NotificationCenter.default.post(name:LocalPaymentHistory.changed,object:nil)
            guard valid(token),!finishedEarly else{return}
            status="Sent. Confirming on the network; this phone verifies it automatically.";self.plan=nil;review=nil
            if returnsHome {SendOutcome.finish("Sent "+shown+" · confirming");dismissSend()} else {onSent?(expected)}
        }
    }
    private func retry() {
        guard !wallet.offlineMode else{return}
        guard let id=pending?["txid"] as? String,let intent=pending?["intent_hex"] as? String else{return}
        perform {token in
            _=try await wallet.requireAuthentication("Resubmit this identical saved payment",fresh:true)
            guard valid(token) else{return}
            let sent:[String:Any]
            if pending?["operation_kind"] as? String=="native" {
                guard let root else{throw AppFailure("The signing wallet isn't available. The saved payment is kept.")}
                sent=try await node.paymentOperation(["op":"native_submit","expected_txid":id,"journal_directory":PaymentStorage.directory(root:root).path])
            }else{
                sent=try await node.paymentOperation(["op":"broadcast_send","intent_hex":intent,"txid":id])
            }
            guard valid(token),sent["txid"] as? String==id else{return};status="Same payment sent again. Nothing new was signed."
        }
    }
    private func cancelPreparation() {
        guard let id=pending?["txid"] as? String,let root else{return}
        perform {token in
            _=try await wallet.requireAuthentication("Cancel only an unsigned payment preparation",fresh:true)
            guard valid(token) else{return}
            _=try await NativeCore.shared.call(["op":"payment_cancel_preparing","txid":id,"journal_directory":PaymentStorage.directory(root:root).path])
            guard valid(token) else{return};await loadPending();status="Unsigned preparation cancelled. No signed payment was cancelled."
        }
    }
    private func reconcile() {
        guard !wallet.offlineMode else{return}
        guard let id=pending?["txid"] as? String,let root else{return}
        perform {token in
            let (stage,receipt,hex)=try await node.fetchSettlement(transactionID:id)
            guard valid(token) else{return}
            guard receipt?.finalized==true else {
                let directory=try PaymentStorage.directory(root:root).path
                if receipt == nil,
                   await PaymentReconciliation.releaseAfterVerifiedExpiry(id:id,directory:directory,node:node,force:true) {
                    await loadPending()
                    status="Not confirmed in time. To avoid paying twice, wait until Activity says Completed or Didn't go through before sending again."
                } else {status="Status: \(stage). Its coins stay held."}
                return
            }
            guard valid(token),let hex else{throw AppFailure("Receipt isn't available yet. The coins stay set aside until it confirms.")}
            guard let receipt else{return}
            _=try await PaymentReconciliation.apply(receipt:receipt,hex:hex,root:root,node:node)
            guard valid(token) else{return};await loadPending();status="Payment confirmed and verified on this phone. You can make another payment."
        }
    }
    private func checkExpiry() {
        guard let id=pending?["txid"] as? String,let root else{return}
        perform {token in
            _=try await node.paymentOperation(["op":"expire_payment","expected_txid":id,"journal_directory":PaymentStorage.directory(root:root).path])
            guard valid(token) else{return};await loadPending()
            status="Not confirmed in time, so its coins are free again. To avoid paying twice, wait until Activity says Completed or Didn't go through before sending again."
        }
    }
}

/// Build 103/300: dollars to NOID and back for Send. NOID = round(USD / price × 1e6) / 1e6; dollars take up to 2 decimals.
enum SendUSD {
    static func noid(dollars text: String, price: Decimal) -> String? {
        let typed = text.replacingOccurrences(of: ",", with: "").trimmingCharacters(in: .whitespaces)
        guard price > 0, typed.range(of: "^[0-9]+(\\.[0-9]{0,2})?$", options: .regularExpression) != nil,
              let usd = Decimal(string: typed, locale: Locale(identifier: "en_US_POSIX")), usd > 0 else { return nil }
        var micro = usd / price * 1_000_000, rounded = Decimal()
        NSDecimalRound(&rounded, &micro, 0, .plain)
        guard rounded > 0, rounded < Decimal(UInt64.max) else { return nil }
        return Amounts.format(NSDecimalNumber(decimal: rounded).stringValue)
    }
    static func dollars(noid text: String, price: Decimal) -> String? {
        guard let raw = Amounts.parse(text), let micro = Decimal(string: raw), micro > 0 else { return nil }
        var usd = micro / 1_000_000 * price, rounded = Decimal()
        NSDecimalRound(&rounded, &usd, 2, .plain)
        return NSDecimalNumber(decimal: rounded).stringValue
    }
}

/// Build 103/300: the small NOID | USD switch beside Send's amount.
struct SendUnitSwitch: View {
    @Binding var usd: Bool
    var body: some View {
        HStack(spacing: 0) {
            ForEach([false, true], id: \.self) { isUSD in
                Button { usd = isUSD } label: {
                    Text(isUSD ? "USD" : "NOID").font(Theme.caption.weight(.semibold))
                        .padding(.horizontal, 9).padding(.vertical, 4)
                        .background(Capsule().fill(usd == isUSD ? Theme.mint.opacity(0.22) : Color.clear))
                        .foregroundStyle(usd == isUSD ? Theme.mint : Theme.secondary)
                }.buttonStyle(.plain)
            }
        }.padding(2).background(Capsule().stroke(Theme.secondary.opacity(0.35)))
            .accessibilityElement(children: .combine)
            .accessibilityLabel(usd ? "Amount in US dollars. Tap NOID to type NOID." : "Amount in NOID. Tap USD to type dollars.")
    }
}

