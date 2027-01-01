import SwiftUI
import Charts
import UIKit

struct FreshnessView: View {
    @AppStorage(DisplayStyle.storageKey) private var appDisplayStyle="system"
    @EnvironmentObject private var data: LiveData
    @EnvironmentObject private var wallet: WalletState
    @EnvironmentObject private var node: DeviceNode
    @State private var details = false
    private func status(at date:Date)->String {
        if let saved=data.savedSnapshotDate {return "Saved snapshot · " + saved.formatted(date:.abbreviated,time:.shortened)}
        if wallet.offlineMode {return "Offline"}
        if data.refreshing {return "Refreshing…"}
        guard let updated=data.updated, (data.catalogHeight ?? 0) > 0 else {return "Native State not synchronized"}
        if let height=data.catalogHeight,let verified=node.verifiedHeight,verified>height,verified-height>10 {return "State snapshot behind phone"}
        if data.error != nil || date.timeIntervalSince(updated)>=30 {return "Data needs refreshing"}
        return "Verified State block \(data.catalogHeight.map { String($0) } ?? "—")"
    }
    var body: some View {
        TimelineView(.periodic(from: .now, by: 10)) { context in
            Button { details = true } label: {
                HStack(spacing: 6) {
                    Circle().fill((data.catalogHeight ?? 0) > 0 && (node.verifiedHeight ?? 0) <= (data.catalogHeight ?? 0) + 10 && data.updated != nil && data.error == nil && !wallet.offlineMode && context.date.timeIntervalSince(data.updated!) < 30 ? Theme.mint : Theme.secondary).frame(width: 4, height: 4)
                    Text(status(at:context.date))
                    Image(systemName: "chevron.right").font(.system(size: 8))
                }.font(.system(size: 11)).foregroundStyle(Theme.secondary).padding(.vertical, 8)
            }.buttonStyle(.plain)
        }.sheet(isPresented: $details) {
            NavigationStack {
                VStack(alignment: .leading, spacing: 20) {
                    SectionHeading(title: "Your data connection")
                    Text("Balances and NFTs shown from installed State are checked against this phone's accepted chain. Sending requires a fresh, exact transaction review.")
                        .foregroundStyle(Theme.secondary)
                    if let updated = data.updated { Text("Last updated: \(updated.formatted())").font(Theme.footnote) }
                    if let height=data.catalogHeight { Text("Native catalog block: \(height)").font(Theme.footnote) }
                    if let verified=node.verifiedHeight {
                        Text("Phone verified block: \(verified)").font(Theme.footnote)
                        if let catalog=data.catalogHeight, verified > catalog, verified - catalog > 10 {
                            Text("The holdings source is behind this phone's verified boundary. Recent tokens and NFTs may be missing until that source catches up.").font(Theme.footnote).foregroundStyle(.orange)
                        }
                    }
                    if let error = data.error { Text(error).font(Theme.footnote).foregroundStyle(.orange) }
                    NavigationLink("Network check") { NetworkStatusView() }
                    Spacer()
                }.padding(24).background(Theme.background).navigationTitle("Network").navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("Done") { details = false } }
            }
        }
    }
}
struct NFTDetail: View {
    @AppStorage(DisplayStyle.storageKey) private var appDisplayStyle="system"
    let item:NativeItem
    @EnvironmentObject private var wallet:WalletState
    @AppStorage("externalMedia") private var externalMedia=true
    @State private var showReview=false
    @State private var fullScreen=false
    @State private var ask=""
    @State private var expiry=""
    @State private var recipient=""
    @State private var chooseContact=false
    @State private var scanRecipient=false
    @State private var recipientName:String?
    @State private var connectedAddress:String?
    @State private var selectedRequest:[String:Any]=[:]
    @State private var pendingWalletReservation=true
    @State private var thisNFTReserved=false
    /// Build 135 (owner, 23 Dec: "view profile and share within app by clicking on @name nft"): a Parano1d Names NFT
    /// opens its @name profile. Shown only when the names service's record for that name has this NFT's serial and
    /// metadata; the profile then checks the holder on the chain itself.
    @State private var profileName:String?
    /// Public edition: view and send only. No listing, purchase or offers.
    var body:some View {
        ScrollView { VStack(alignment:.leading,spacing:20) {
            UnavailableNotice(needs:[.backup,.online])
            AssetThumbnail(item:item,enabled:externalMedia && !wallet.offlineMode && !wallet.locked,allowsRetry:true)
                .onTapGesture { if externalMedia && !wallet.offlineMode && !wallet.locked { fullScreen=true } }
            if externalMedia && !wallet.offlineMode && !wallet.locked {Button {fullScreen=true} label:{Label(item.text("owner") == wallet.address || item.text("seller") == wallet.address ? "Full screen · save to Photos or wallpaper" : "View full screen",systemImage:"arrow.up.left.and.arrow.down.right")}.font(Theme.subheadline).foregroundStyle(Theme.mint)}
            if !externalMedia {
                Button {externalMedia=true} label:{ThemedLabel("Show artwork", systemImage: "photo")}.buttonStyle(ThemedButtonStyle()).tint(Theme.mint)
            }
            VStack(alignment:.leading,spacing:6) {
                CollectionNameLabel(id:item.collection).font(Theme.editorial(26))
                Text("NFT #"+item.text("serial")).font(Theme.subheadline).foregroundStyle(Theme.secondary)
            }
            if let profileName {
                NavigationLink { NameProfileView(name:profileName) } label: {ThemedLabel(L10n.f("View @%@'s profile",profileName), systemImage:"person.crop.circle").frame(maxWidth:.infinity)}
                    .buttonStyle(ThemedButtonStyle()).tint(Theme.mint)
                if let link=URL(string:"https://parano1dworld.com/@"+profileName) {
                    ShareLink(item:link) {ThemedLabel("Share profile", systemImage:"square.and.arrow.up")}.font(Theme.subheadline).foregroundStyle(Theme.mint)
                }
            }
            if thisNFTReserved {
                Label("Transfer pending · held until confirmed",systemImage:"clock.arrow.circlepath").font(Theme.headline).foregroundStyle(.orange)
            }
            if item.isListed(by:wallet.address) {
                HStack(spacing:8) {ListedBadge();Text("You listed this NFT. It can't be sent while it's listed.").font(Theme.caption).foregroundStyle(Theme.secondary)}
            }
            if item.text("owner")==wallet.address && item.text("seller").isEmpty {
                NavigationLink { SendView(initialAsset:item.id) } label: {ThemedLabel("Send this NFT", systemImage: "arrow.up.right").frame(maxWidth:.infinity)}
                    .buttonStyle(MintButtonStyle()).disabled(wallet.localWallet?.recoveryVerified != true || pendingWalletReservation)
                if pendingWalletReservation && !thisNFTReserved {
                    Text("Another transfer is pending. Sending opens again after it settles or expires.").font(Theme.caption).foregroundStyle(Theme.secondary)
                }
            }
            VStack(alignment:.leading,spacing:14) {
                detailRow("Collection",item.collection)
                detailRow("Serial",item.text("serial"))
                if !item.text("owner").isEmpty {detailRow("Owner",item.text("owner"))}
                if !item.text("metadata_hash").isEmpty {detailRow("Metadata hash",item.text("metadata_hash"))}
            }.padding(16).themedCard(16)
        }.padding(22).frame(maxWidth:720).frame(maxWidth:.infinity) }
        .background(AmbientBackground()).navigationTitle("NFT").fullScreenCover(isPresented:$fullScreen) {NFTFullScreenView(item:item,canSave:item.text("owner") == wallet.address || item.text("seller") == wallet.address)}.navigationBarTitleDisplayMode(.inline)
        .task(id:"\(wallet.address)-\(wallet.locked)-\(item.collection)-\(item.text("serial"))") { await loadReservation() }
        .task(id:item.id) { await loadProfileName() }
    }
    private func loadProfileName() async {
        guard !wallet.offlineMode,!wallet.locked else {return}
        profileName=await NFTDetail.verifiedName(item)
    }
    /// A Parano1d Names NFT's name, only when the names record for it has this exact serial and metadata hash.
    static func verifiedName(_ item:NativeItem) async -> String? {
        guard isNameNFT(item),!NodeEndpoints.paranoid,
              let raw=try? await AssetMedia.shared.loadName(hash:item.text("metadata_hash").lowercased()),
              let name=nameFromMetadata(raw) else {return nil}
        func matching() async -> NameRecord? {
            guard let record=try? await NameResolver.shared.lookup(name),
                  record.serial==item.text("serial"),record.metadataHash.lowercased()==item.text("metadata_hash").lowercased() else {return nil}
            return record
        }
        let owner=item.text("owner")
        var record=await matching()
        // Build 146 (website kit 0135): after a transfer the names service has no holder on file, or still the old
        // one, until the new wallet is seen. This phone's node found the NFT in `owner`, so it says so, then looks again.
        if record?.holder != owner,item.text("seller").isEmpty,await NameHolderSeen.report(name:name,address:owner) {record=await matching()}
        return record?.name
    }
    static func isNameNFT(_ item:NativeItem)->Bool {item.type=="nft" && item.collection.lowercased()==NameCheck.officialCollectionID}
    /// The metadata's name ("@neo", "neo" or "@neo · Parano1d Names") as a name, or nil.
    static func nameFromMetadata(_ raw:String)->String? {
        let first=raw.trimmingCharacters(in:.whitespacesAndNewlines).split(whereSeparator:{$0==" " || $0=="·" || $0=="#"}).first.map(String.init) ?? ""
        return NameRules.normalize(first)
    }
    private func detailRow(_ title:String,_ value:String)->some View {
        VStack(alignment:.leading,spacing:4) {
            Text(title).font(Theme.caption).foregroundStyle(Theme.secondary)
            Text(value).font(.footnote.monospaced()).textSelection(.enabled).lineLimit(3).truncationMode(.middle)
        }
    }
    private func loadReservation() async {
        guard !wallet.locked,let root=wallet.accounts.first(where:{$0.index==0})?.address else {
            pendingWalletReservation=true;thisNFTReserved=false;return
        }
        let owner=wallet.address
        do {
            let result=try await NativeCore.shared.call(["op":"payment_pending","journal_directory":PaymentStorage.directory(root:root).path])
            guard owner==wallet.address,!wallet.locked else{return}
            // Blocked only while a transaction reserves the whole wallet, or 20 are pending;
            // the planner itself skips anything another pending transaction uses.
            let open=PendingLedger.unresolved(result,owner:wallet.address)
            pendingWalletReservation=open.count>=20 || open.contains { ($0["claims"] as? [String:Any])?["exclusive"] as? Bool == true }
            thisNFTReserved=PendingLedger.pendingNFTs(result,owner:wallet.address).contains(item.collection+"#"+item.text("serial"))
        } catch {pendingWalletReservation=true;thisNFTReserved=false}
    }
}
struct OperationReview:View {
    @AppStorage(DisplayStyle.storageKey) private var appDisplayStyle="system"
    let request:[String:Any]
    var expectedSeller:String?=nil
    var offerExpiresAt:Date?=nil
    /// Called once with the transaction id after a successful submission (used for website requests).
    var onSubmitted:((String)->Void)?=nil
    /// The website asking (Wallet Link or the in-app browser). Its large-trade limit applies (owner, 8 Dec).
    var siteOrigin:String?=nil
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var wallet:WalletState
    @EnvironmentObject private var data:LiveData
    @EnvironmentObject private var node:DeviceNode
    @Environment(\.scenePhase) private var phase
    @State private var checked:[String:Any]?
    @State private var operation:[String:Any]?
    @State private var reviewHash:String?
    @State private var configuration:GatewayConfiguration?
    @State private var reviewDeadline:ContinuousClock.Instant?
    @State private var generation=UUID()
    @State private var error:String?
    @State private var status:String?
    @State private var submittedID:String?
    @State private var working=false
    /// Owner 8 Dec (16:37): when this phone last worked out the swap price, shown on the review and re-checked
    /// before Face ID, so a slow approval never signs a stale quote.
    @State private var preparedAt:Date?
    @State private var tokenName:String?
    @AppStorage("externalMedia") private var artwork = true
    private var isTrade:Bool {request["action"] as? String=="trade"}
    /// Build 89/287 (ONE staking): a website's lock, planned as a transfer to this wallet's own address.
    private var stake:SiteStake? {SiteStake.from(request)}
    @State private var stakeUnderstood=false
    /// Build 122: a burn destroys the NFT for good, so the person ticks that they understand first.
    private var isBurn:Bool {request["action"] as? String=="burn_nft"}
    @State private var burnUnderstood=false
    /// What the planner and verifier see: the transfer itself, without the lock marker.
    private var plannerRequest:[String:Any] {var r=request;r.removeValue(forKey:SiteStake.marker);return r}
    private var lockTerms:[String:Any] {stake.map {["expected_lock":$0.terms]} ?? [:]}
    private var tradeAsset:String? {isTrade ? request["asset_id"] as? String : nil}
    private var impact:Double? {
        guard let asset=tradeAsset else{return nil}
        let price=data.markets.first{$0.type=="token" && $0.asset==asset && $0.price != nil}?.price ?? data.market(for:asset)?.price
        return TokenSwap.impactPercent(request:request,review:checked,price:price)
    }
    private func requestRow(_ approvedRequest:[String:Any],_ key:String)->some View {
        let action=approvedRequest["action"] as? String ?? ""
        let label=key=="units" && action=="transfer_token" ? "Token amount" : key.replacingOccurrences(of:"_",with:" ")
        return LabeledContent(label,value:ReviewDisplay.requestValue(approvedRequest[key] as Any,key:key,action:action,buy:approvedRequest["buy"] as? Bool))
            .textSelection(.enabled)
    }
    private func reviewRow(_ checked:[String:Any],_ key:String)->some View {
        VStack(alignment:.leading) {
            Text(ReviewDisplay.title(key)).font(Theme.caption).foregroundStyle(Theme.secondary)
            Text(ReviewDisplay.value(checked[key] as Any,key:key,buy:(checked["request"] as? [String:Any])?["buy"] as? Bool)).font(.body.monospaced()).textSelection(.enabled)
        }
    }
    var body:some View {
        NavigationStack { ScrollView { VStack(alignment:.leading,spacing:20) {
            Text("Review exact terms").font(.title2.bold())
            if let stake { StakeReviewRows(stake:stake,tip:node.verifiedHeight,understood:$stakeUnderstood) }
            if working { ProgressView { VStack(alignment: .leading, spacing: 3) { Text(node.paymentStage ?? "Verifying…"); Text("Keep the app open.").font(Theme.caption).foregroundStyle(Theme.secondary) } } }
            if let checked {
                // Build 98/295 (owner 14 Dec: "approval screens are very long"): the lines a person decides on stay in
                // view; every other checked field is one tap away under Technical details. Nothing is left out.
                let approvedRequest=checked["request"] as? [String:Any] ?? [:]
                let requestKeys=approvedRequest.keys.sorted().filter { approvedRequest[$0] != nil && !(approvedRequest[$0] is NSNull) }
                let reviewKeys=ReviewDisplay.reviewKeys.filter { checked[$0] != nil && !(checked[$0] is NSNull) }
                let shown=ReviewDisplay.keyLines(action:approvedRequest["action"] as? String ?? "",stake:stake != nil)
                ForEach(requestKeys.filter { shown.contains($0) },id:\.self) { key in requestRow(approvedRequest,key) }
                ForEach(reviewKeys.filter { shown.contains($0) },id:\.self) { key in reviewRow(checked,key) }
                DisclosureGroup("Technical details") {
                    VStack(alignment:.leading,spacing:12) {
                        ForEach(requestKeys.filter { !shown.contains($0) },id:\.self) { key in requestRow(approvedRequest,key) }
                        ForEach(reviewKeys.filter { !shown.contains($0) },id:\.self) { key in reviewRow(checked,key) }
                    }.font(Theme.caption).padding(.top,8)
                }.font(Theme.subheadline).tint(Theme.mint)
                Text("Every trade is checked on this phone before you approve it.").font(Theme.caption)
                if isTrade,TokenSwap.lookAlikeWarning(name:tokenName) {
                    Label(L10n.f("This token is named like %@ but isn't it. NOID is the chain's own coin, never a token.", tokenName ?? ""),systemImage:"exclamationmark.octagon.fill")
                        .font(Theme.caption.weight(.semibold)).foregroundStyle(.red)
                }
                if let impact,impact>TokenSwap.impactWarnPercent {
                    Label(impact>TokenSwap.impactRefusePercent
                          ? L10n.f("Price impact about %@%. Over the 15% safety limit, so this trade can't be approved. Try a smaller amount.", String(format:"%.0f",impact))
                          : L10n.f("Price impact about %@%. You get noticeably less than the market price.", String(format:"%.0f",impact)),
                          systemImage:"exclamationmark.triangle.fill")
                        .font(Theme.caption.weight(.semibold)).foregroundStyle(impact>TokenSwap.impactRefusePercent ? Color.red : Color.orange)
                }
                if isTrade,let bps=(request["slippage_bps"] as? NSNumber)?.intValue,bps>TokenSwap.highProtection {
                    Label(L10n.f("Price protection is %@%. If the price moves, you could get up to that much less than quoted.", String(format:"%g",Double(bps)/100)),systemImage:"exclamationmark.triangle.fill")
                        .font(Theme.caption.weight(.semibold)).foregroundStyle(.orange)
                }
                if isTrade,siteOrigin != nil,SiteTradeGuard.minimumTooLow(request:request,review:checked,floor:SiteTradeGuard.warnFloor) {
                    Label("The site's lowest acceptable amount is more than 5% under this phone's quote. If the price moves, you could get that much less.",systemImage:"exclamationmark.triangle.fill")
                        .font(Theme.caption.weight(.semibold)).foregroundStyle(.orange)
                }
                if isTrade,let siteOrigin {
                    TradeLimitReviewRow(origin:siteOrigin,value:TradeLimits.value(request:request,review:checked))
                }
                if isBurn {
                    Label(L10n.t(NameBurn.isCurrent(collection:request["collection_id"] as? String ?? "")
                          ? "This permanently destroys this Parano1d name NFT. The name is released and anyone can register it after this."
                          : "This permanently destroys this NFT. It can't be undone."),systemImage:"flame.fill")
                        .font(Theme.caption.weight(.semibold)).foregroundStyle(.red)
                    Toggle("I understand this can't be undone",isOn:$burnUnderstood).font(Theme.caption).tint(.red)
                }
                if siteOrigin != nil,stake == nil,SiteTransferCheck.applies(request),!SiteTransferCheck.toSelf(request,owner:wallet.address) {
                    Label("A website asked for this. It sends your tokens or NFT to another wallet and can't be undone. Check the recipient.",systemImage:"exclamationmark.octagon.fill")
                        .font(Theme.caption.weight(.semibold)).foregroundStyle(.red)
                }
                if isTrade,let preparedAt {
                    TimelineView(.periodic(from:.now,by:1)) {context in
                        Text(TokenSwap.freshnessText(seconds:context.date.timeIntervalSince(preparedAt)))
                            .font(Theme.caption).foregroundStyle(Theme.secondary)
                    }
                }
                TimelineView(.periodic(from:.now,by:1)) {_ in
                    if operation != nil && !reviewFresh {
                        Text("This review expired. Refresh the terms and review them again before approving.").font(.callout).foregroundStyle(Theme.secondary)
                        Button("Refresh terms"){Task{await prepare()}}.buttonStyle(MintButtonStyle()).disabled(working || wallet.locked || wallet.offlineMode)
                    } else {
                        Button("Authenticate and submit"){submit()}.buttonStyle(MintButtonStyle()).disabled(working || wallet.locked || wallet.offlineMode || operation==nil || !reviewFresh || (stake != nil && !stakeUnderstood) || (isBurn && !burnUnderstood))
                    }
                }
            }
            if let error {
                Text(L10n.t(error)).foregroundStyle(.orange)
                if checked==nil {Button(L10n.t(isTrade ? "Get a new price" : "Retry preparation")){Task{await prepare()}}.buttonStyle(MintButtonStyle()).disabled(working || wallet.locked || wallet.offlineMode)}
            }
            if let status {Text(L10n.t(status))}
            if let submittedID { TransactionExplorerLink(transactionID:submittedID) }
            Text("Submission is not confirmation. Pending authorization is retained across restarts. Open Send to retry identical bytes or verify final settlement.").font(Theme.caption2).foregroundStyle(Theme.secondary)
        }.padding(24) }.background(Theme.background).navigationTitle("Transaction review").navigationBarTitleDisplayMode(.inline).toolbar { Button("Done") { dismiss() } } }
        .task {node.transactionFlowActive=true;await prepare()}
        .task(id:tradeAsset) {
            guard let asset=tradeAsset,artwork,!wallet.offlineMode,
                  let hash=(data.markets.first{$0.type=="token" && $0.asset==asset} ?? data.market(for:asset))?.text("metadata_hash"),!hash.isEmpty else{return}
            if let display=try? await AssetMedia.shared.load(hash:hash) {tokenName=display.name}
        }
        .onChange(of:wallet.locked){_,locked in if locked{invalidate()}}
        .onChange(of:wallet.offlineMode){_,offline in if offline{invalidate()}}
        .onChange(of:wallet.address){_,_ in invalidate()}
        .onChange(of:phase){_,value in if value == .background{invalidate();error="Review was cleared while the app was in the background. Retry preparation to verify current terms."}}
        .onDisappear{node.transactionFlowActive=false;invalidate()}
    }
    private var reviewFresh:Bool {guard let deadline=reviewDeadline else{return false};return ContinuousClock().now<deadline && (offerExpiresAt.map{Date()<$0} ?? true)}
    private func invalidate(){generation=UUID();checked=nil;operation=nil;reviewHash=nil;configuration=nil;reviewDeadline=nil;preparedAt=nil;working=false}
    private func active(_ token:UUID)->Bool{token==generation && !wallet.locked && !wallet.offlineMode && !Task.isCancelled}
    private func prepare() async {
        guard !working else{return}
        guard wallet.localWallet?.recoveryVerified == true else{error="Import a signing wallet and verify its backup before authorizing a transaction.";return}
        guard !wallet.offlineMode,!wallet.locked,!wallet.address.isEmpty else{error="Unlock and synchronize the wallet before reviewing an asset transaction.";return}
        // Build 164 (owner, 1 Jan): a vault's rules move NOID and nothing else, so a token or NFT sent there couldn't come back.
        if GuardianStore.wouldStrand(request) { error=L10n.t("That address is a Guardian vault. A vault can only hold NOID, and this would be stuck there. Nothing was signed.");return }
        // Remote trading switch: a trade can be off for this region. A transfer never is.
        if TradingRules.gated(request), await TradingRules.tradingOff() { error = TradingRules.message; return }
        let config=GatewayConfiguration.saved
        let token=generation;let owner=wallet.address;working=true;error=nil;status=nil;submittedID=nil;checked=nil;operation=nil;reviewHash=nil;configuration=nil;reviewDeadline=nil
        defer{if token==generation{working=false}}
        do {
            let identity=try DeviceNodeBridge.call(["op":"chain_identity"])
            guard let chain=identity["chain_id"] as? String,!chain.isEmpty else{throw AppFailure("Pinned chain identity unavailable.")}
            guard config == nil || config?.chainID == chain else{throw AppFailure("Gateway chain does not match the on-device node.")}
            if let config {
                let protocolInfo=try await GatewayClient(config).query(["kind":"protocol"])
                guard protocolInfo["submission_enabled"] as? Bool == true else{throw AppFailure("This gateway has transaction submission disabled.")}
            }
            guard active(token) else{return}
            var parent=try await NativeCatchUp.verifiedParent(node:node,chain:chain,native:config==nil,status:{status=$0})
            guard active(token) else{return}
            let plan:[String:Any]
            if let config {
                guard stake == nil else{throw AppFailure("A stake is planned on this phone only. Turn off the custom gateway to approve it.")}
                plan=try await GatewayClient(config).query(["kind":"plan","owner":owner,"parent":parent,"request":request])
            } else {
                guard let root=wallet.accounts.first(where:{$0.index==0})?.address else{throw AppFailure("Signing wallet unavailable.")}
                let prepared=try await NativeCatchUp.prepare(node:node,chain:chain,parent:parent,status:{status=$0}) {p in try await node.paymentOperation(["op":"native_prepare","owner":owner,"account_index":wallet.selectedIndex,"expected_parent_hash":p,"request":plannerRequest,"journal_directory":PaymentStorage.directory(root:root).path].merging(stake.map {[SiteStake.marker:$0.unlockHeight] as [String:Any]} ?? [:]) {$1})}
                parent=prepared.0;plan=prepared.1
            }
            guard plan["owner"] as? String==owner else{throw AppFailure("Plan belongs to another wallet.")}
            let input:[String:Any]=["native_plan":plan,"expected_request":plannerRequest,"expected_chain":chain,"expected_parent_hash":parent,"maximum_fee_micronoid":"100000"]
            let response=try await NativeCore.shared.call(["op":"review","operation":input].merging(lockTerms) {$1})
            guard active(token) else{return}
            guard wallet.address==owner,GatewayConfiguration.saved==config else{throw AppFailure("Wallet or gateway settings changed. Retry preparation with the current settings.")}
            guard let review=response["review"] as? [String:Any],let hash=response["review_hash"] as? String,!hash.isEmpty else{throw AppFailure("The native verifier returned an incomplete review. No authorization was started. Retry preparation.")}
            if let expectedSeller,review["seller"] as? String != expectedSeller {throw AppFailure("The verified seller differs from the NFT you selected. Refresh and review again.")}
            guard offerExpiresAt.map({Date()<$0}) ?? true else{throw AppFailure("The private offer expired. Agree on new terms before buying.")}
            checked=review;operation=input;reviewHash=hash;configuration=config;reviewDeadline=ContinuousClock().now.advanced(by:.seconds(60));preparedAt=Date()
            if let fee=review["fee_micronoid"] as? String,UInt64(fee) != nil {UserDefaults.standard.set(fee,forKey:"send.lastFee.native")}
        }catch{if active(token){self.error=error.localizedDescription}}
    }
    /// Build 97/294: the same planning as prepare(), on the phone's current verified tip, for the final check in submit().
    private func replan(chain:String,owner:String) async throws -> (input:[String:Any],review:[String:Any],hash:String) {
        let first=try await NativeCatchUp.verifiedParent(node:node,chain:chain,native:true,status:{_ in})
        guard let root=wallet.accounts.first(where:{$0.index==0})?.address else{throw AppFailure("Signing wallet unavailable.")}
        let (parent,plan)=try await NativeCatchUp.prepare(node:node,chain:chain,parent:first,status:{_ in}) {p in try await node.paymentOperation(["op":"native_prepare","owner":owner,"account_index":wallet.selectedIndex,"expected_parent_hash":p,"request":plannerRequest,"journal_directory":PaymentStorage.directory(root:root).path].merging(stake.map {[SiteStake.marker:$0.unlockHeight] as [String:Any]} ?? [:]) {$1})}
        guard plan["owner"] as? String==owner else{throw AppFailure("Plan belongs to another wallet.")}
        let input:[String:Any]=["native_plan":plan,"expected_request":plannerRequest,"expected_chain":chain,"expected_parent_hash":parent,"maximum_fee_micronoid":"100000"]
        let response=try await NativeCore.shared.call(["op":"review","operation":input].merging(lockTerms) {$1})
        guard let review=response["review"] as? [String:Any],let hash=response["review_hash"] as? String,!hash.isEmpty else{throw AppFailure("The native verifier returned an incomplete review. No authorization was started. Retry preparation.")}
        return (input,review,hash)
    }
    private func submit() {
        guard !working,reviewFresh,let operation,let hash=reviewHash,let plan=operation["native_plan"] as? [String:Any],let id=plan["intent_id"] as? String else{return}
        // A swap quote older than TokenSwap.recheckAfter is worked out again before Face ID. The person then approves
        // the new numbers; nothing is signed from the old review.
        if let impact,impact>TokenSwap.impactRefusePercent {
            error=L10n.f("Price impact about %@%. Over the 15% safety limit, so this trade can't be approved. Try a smaller amount.", String(format:"%.0f",impact)); return
        }
        if siteOrigin != nil,SiteTradeGuard.minimumTooLow(request:request,review:checked) {
            error=L10n.t("The site set its lowest acceptable amount more than 15% under this phone's own quote, so this trade can't be approved. Ask the site for a new quote."); return
        }
        if isTrade,TokenSwap.needsRecheck(preparedAt:preparedAt) {
            let before=checked
            Task { @MainActor in
                await prepare()
                guard let after=checked else{return}
                status=TokenSwap.sameTerms(before,after) ? "Price re-checked just now: unchanged. Approve to continue." : "The price changed. Check the new amounts, then approve."
            }
            return
        }
        // Build 92/290 (moved in 94/292 after the checks above, which can still end the attempt): from here a site's
        // Cancel no longer closes this review (see WalletLinkCenter.authorizing).
        if siteOrigin != nil { WalletLinkCenter.authorizing = true }
        let config=configuration
        let token=generation;working=true;error=nil
        Task { @MainActor in
            defer{if token==generation{working=false}}
            do {
                let context=try await wallet.requireAuthentication(stake.map {L10n.f("Approve locking %@",$0.amountLabel)} ?? "Authorize the reviewed market transaction",fresh:true)
                guard active(token) else{return}
                guard GatewayConfiguration.saved==config else{throw AppFailure("Gateway settings changed. Close this review and prepare it again.")}
                guard reviewFresh else{throw AppFailure("Review expired. Refresh the terms before approving.")}
                // Large-trade limit (owner, 8 Dec): one extra step above the person's own limit for this site. Never a
                // refusal for size. With a key passphrase it is the passphrase (unless it was just asked for every
                // approval); without one, the person types the amount.
                if let origin=siteOrigin,isTrade,let value=TradeLimits.value(request:request,review:checked),
                   TradeLimits.limit(for:origin).needsExtraStep(value) {
                    if KeySeal.enabled {
                        if !KeySeal.asksEveryApproval {
                            let phrase=try await PassphraseChoice.request(reason:"Approve a large trade")
                            try await KeySeal.confirm(phrase)
                        }
                    } else {
                        try await AmountConfirmation.request(amount:Amounts.format(String(value)) ?? String(value))
                    }
                    guard active(token) else{return}
                    guard reviewFresh else{throw AppFailure("Review expired. Refresh the terms before approving.")}
                }
                // Build 85 (review 11 Dec): a website asking to move tokens or an NFT out of the wallet gets one extra step,
                // whatever the size: the key passphrase if set, otherwise typing the recipient's last 4 characters.
                if siteOrigin != nil,stake == nil,!SiteTransferCheck.toSelf(request,owner:wallet.address),let tail=SiteTransferCheck.recipientTail(request) {
                    if KeySeal.enabled {
                        if !KeySeal.asksEveryApproval {
                            let phrase=try await PassphraseChoice.request(reason:"Approve a transfer a website asked for")
                            try await KeySeal.confirm(phrase)
                        }
                    } else {
                        try await AmountConfirmation.request(amount:tail,title:"Sending to another wallet",
                            message:L10n.f("A website asked for this transfer. Check the recipient in the review, then type its last 4 characters (%@) to confirm.", tail),text:true)
                    }
                    guard active(token) else{return}
                    guard reviewFresh else{throw AppFailure("Review expired. Refresh the terms before approving.")}
                }
                // Build 90/288 (same as Android): a stake a website asked for gets one extra step after the acknowledgement:
                // the key passphrase if set, otherwise typing the last 4 characters of this wallet's own address.
                if siteOrigin != nil,stake != nil {
                    guard stakeUnderstood else{throw AppFailure("Confirm that you understand the lock first.")}
                    if KeySeal.enabled {
                        if !KeySeal.asksEveryApproval {
                            let phrase=try await PassphraseChoice.request(reason:"Approve locking your tokens")
                            try await KeySeal.confirm(phrase)
                        }
                    }
                    // Build 104/301 (owner 15 Dec: "if you don't see a reason to keep it, drop it"): no type-the-last-4 step
                    // for a stake. The tokens never leave this wallet; the "I understand" switch and Face ID or the app
                    // code approve it, and the key passphrase is still asked when one is set.
                    guard active(token) else{return}
                    guard reviewFresh else{throw AppFailure("Review expired. Refresh the terms before approving.")}
                }
                guard let parent=operation["expected_parent_hash"] as? String else{throw AppFailure("Couldn't check the latest block. Review again.")}
                guard let chain=operation["expected_chain"] as? String else{throw AppFailure("Missing pinned chain. Review again.")}
                // Build 97/294 (owner 14 Dec): a block can arrive while the person goes through Face ID and the extra steps.
                // Then this phone plans again on its new verified tip and signs only if every term the person approved is
                // unchanged and the fee is no higher. Otherwise the new review is shown and nothing is signed.
                var signOperation=operation,signHash=hash,signPlan=plan,signID=id
                do {
                    // Build 101/298 (speed): no extra network check when this phone verified this same block moments ago.
                    if NativeCatchUp.recentParent(node:node,native:false) != parent {
                        _=try await node.paymentOperation(["op":"verify_parent","expected_chain":chain,"expected_parent_hash":parent])
                    }
                } catch where config == nil && (ReviewRefresh.tipMoved(error) || NativeCatchUp.behind(error)) {
                    // Build 101/298: any passing state at the last check re-plans on the newest verified block, same rule.
                    guard active(token) else{return}
                    let fresh=try await replan(chain:chain,owner:wallet.address)
                    guard active(token) else{return}
                    guard ReviewRefresh.sameApprovedTerms(checked,fresh.review),let freshPlan=fresh.input["native_plan"] as? [String:Any],
                          let freshID=freshPlan["intent_id"] as? String else {
                        checked=fresh.review;self.operation=fresh.input;reviewHash=fresh.hash;preparedAt=Date()
                        reviewDeadline=ContinuousClock().now.advanced(by:.seconds(60))
                        throw AppFailure("A new block arrived and the terms changed. Check the new review, then approve again.")
                    }
                    signOperation=fresh.input;signHash=fresh.hash;signPlan=freshPlan;signID=freshID
                    checked=fresh.review;reviewHash=fresh.hash;reviewDeadline=ContinuousClock().now.advanced(by:.seconds(60))
                }
                guard active(token),GatewayConfiguration.saved==config,reviewFresh else{throw AppFailure("The review changed or expired during the final chain check. Refresh terms.")}
                // Once authorization starts, do not offer a new authorization
                // from this screen: the durable journal owns retries thereafter.
                // Optional second confirmation on the paired Apple Watch (before anything is signed).
                try await WatchBridge.shared.confirmOnWatchIfRequired(title:"Approve this token or NFT transaction",recipient:operation["to"] as? String ?? "",amount:nil,fee:Amounts.format(checked?["fee_micronoid"] as? String ?? ""))
                guard active(token) else{return}
                self.operation=nil
                let signed=try await WalletVault.shared.authorizeNative(["operation":signOperation,"approved_review_hash":signHash].merging(lockTerms) {$1},context:context)
                guard active(token) else{return}
                guard signed["txid"] as? String==signID,let intent=signed["intent_hex"] as? String,!intent.isEmpty else{throw AppFailure("The signing result did not match the reviewed transaction. Nothing was submitted from this screen. Check saved authorization in Send before retrying.")}
                self.operation=nil
                guard let root=wallet.accounts.first(where:{$0.index==0})?.address else{throw AppFailure("Signing wallet unavailable. Saved authorization retained in Send.")}
                let submitted=try await node.paymentOperation(["op":"native_submit","expected_txid":signID,"journal_directory":PaymentStorage.directory(root:root).path])
                guard active(token) else{return}
                guard submitted["txid"] as? String==signID else{throw AppFailure("Submission identity mismatch. Saved authorization retained; check settlement before retrying.")}
                if let root=wallet.accounts.first(where:{$0.index==0})?.address {
                    let action=request["action"] as? String ?? ""
                    let kind=stake != nil ? "Stake" : action == "burn_nft" ? "Name burned" : action == "transfer_nft" ? "NFT sent" : action == "transfer_token" ? "Token sent" : action == "trade" ? "Swap" : "Native asset transaction"
                    // Build 101/298 (owner 14 Dec: "with qty"): a token send keeps how many went.
                    let tokenUnits=action == "transfer_token" ? ((request["units"] as? String) ?? (request["units"] as? NSNumber)?.stringValue).flatMap {UInt64($0) != nil ? $0 : nil} : nil
                    try? await LocalPaymentHistory.shared.record(root:root,owner:wallet.address,id:signID,kind:kind,amount:tokenUnits,
                        recipient:request["recipient"] as? String,assetID:request["asset_id"] as? String,
                        collectionID:request["collection_id"] as? String,serial:request["serial"] as? String,
                        status:"Submitted · settlement not verified",extra:TokenSwap.receipt(request:request,review:checked,site:siteOrigin)
                            .merging(stake.map {$0.historyFields(site:siteOrigin)} ?? [:]) {$1}
                            .merging(await TradeReceived.signingFields(request:request,plan:signPlan,owner:wallet.address,items:data.holdings)) {$1})
                }
                submittedID=signID
                status="Sent. Confirming on the network; this phone verifies it automatically."
                let item=WalletActivityNotifications.itemLabel(request)
                let action=request["action"] as? String
                WalletActivityNotifications.sent(txid:signID,fee:checked?["fee_micronoid"] as? String,recipient:request["recipient"] as? String,item:item,
                    title:stake != nil ? "Stake sent" : action == "burn_nft" ? "Burn sent" : action == "transfer_nft" ? "NFT sent" : action == "transfer_token" ? "Tokens sent" : action == "trade" ? "Swap sent" : "Transaction sent")
                // Build 98/295 (owner 14 Dec): a stake says what it did ("Locked 230 ONE"), not "Sent 230 Token".
                if let stake {SendOutcome.finish(L10n.f("Staked %@ · confirming",stake.amountLabel(name:TokenNames.name(stake.asset))));dismiss()}
                else if ["transfer_nft","transfer_token"].contains(action ?? "") {SendOutcome.finish("Sent "+(item ?? "item")+" · confirming");dismiss()}
                onSubmitted?(signID)
            }catch{if active(token){self.error=L10n.t(error.localizedDescription)+" "+L10n.t(self.operation==nil ? "Any saved authorization remains available in Send." : "No authorization was started.")}}
        }
    }
}
