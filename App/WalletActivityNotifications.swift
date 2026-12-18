import Foundation
import UserNotifications

/// Local alerts from independently observed wallet state. No key or address is
/// sent to a notification server. iOS may defer delivery while the app sleeps.
@MainActor enum WalletActivityNotifications {
    static let balanceKey="notifyVerifiedBalanceIncrease"
    static let sendKey="notifyFinalizedSends"
    static let assetsKey="notifyVerifiedAssets"
    static let foregroundKey="notifyWhileAppOpen"
    static let messageKey="notifyPrivateMessages"
    static let nftChangeKey="notifyNFTOwnershipChanges"
    // Build 234 (owner: "tokens, NFTs, NOID should all be notifiable, sent or received"): one switch per asset and
    // direction. Received: NOID (balanceKey), tokens, NFTs. Sent: NOID (sendKey), tokens, NFTs (nftChangeKey).
    // "Sent" covers sends from this phone (sent, then confirmed) and anything leaving the wallet from elsewhere.
    static let tokensInKey="notifyTokensReceived"
    static let nftsInKey="notifyNFTsReceived"
    static let tokensOutKey="notifyTokensSent"
    /// Build 89/287 (owner, 13 Dec 04:07): a swap this phone signed is final, with what went out and what came in.
    static let tradeKey="notifyTradesConfirmed"
    /// The new switches start from the old combined ones, so nothing someone had on turns off.
    static func migrateToggles() {
        let d=UserDefaults.standard
        if d.object(forKey:tokensInKey)==nil {d.set(d.bool(forKey:assetsKey),forKey:tokensInKey)}
        if d.object(forKey:nftsInKey)==nil {d.set(d.bool(forKey:assetsKey),forKey:nftsInKey)}
        if d.object(forKey:tokensOutKey)==nil {d.set(d.bool(forKey:sendKey),forKey:tokensOutKey)}
        if d.object(forKey:nftChangeKey)==nil {d.set(d.bool(forKey:sendKey),forKey:nftChangeKey)}
        if d.object(forKey:tradeKey)==nil {d.set(d.bool(forKey:sendKey) || d.bool(forKey:tokensOutKey),forKey:tradeKey)}
    }
    private static func on(_ key:String)->Bool {UserDefaults.standard.bool(forKey:key)}
    /// Build 236: while a payment approved on this phone is still waiting to confirm (it can confirm much later after an
    /// automatic resend), its balance change isn't reported as "left this wallet from somewhere else".
    static func noteLocalPending() { lastLocalSend=Date() }
    /// Which switch a send from this phone belongs to (NFT labels carry "#serial").
    private static func sendSwitch(item:String?,title:String?)->String {
        let text=(item ?? "")+" "+(title ?? "")
        if text.contains("NFT") || (item?.contains(" #") ?? false) {return nftChangeKey}
        if text.localizedCaseInsensitiveContains("token") || item != nil {return tokensOutKey}
        return sendKey
    }
    /// Sends from this phone recently, so a balance drop they explain isn't reported twice.
    private static var lastLocalSend:Date {
        get {Date(timeIntervalSince1970:UserDefaults.standard.double(forKey:"notify.lastLocalSend"))}
        set {UserDefaults.standard.set(newValue.timeIntervalSince1970,forKey:"notify.lastLocalSend")}
    }
    static func authorize() async -> Bool {
        do {return try await UNUserNotificationCenter.current().requestAuthorization(options:[.alert,.badge,.sound])}
        catch {return false}
    }
    private static func post(id:String,title:String,body:String,route:String?=nil,contactID:String?=nil,thread:String="wallet") {
        let content=UNMutableNotificationContent()
        content.title=L10n.t(title);content.body=L10n.t(body);content.sound = .default;content.threadIdentifier=thread
        if let route {content.userInfo=["route":route,"contactID":contactID ?? ""]}
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier:id,content:content,trigger:nil))
    }
    /// Amounts follow the in-app "Hide balances" choice. Full addresses and keys never appear in an alert.
    private static var amountsHidden:Bool {UserDefaults.standard.bool(forKey:"hideBalances")}
    private static func noid(_ micro:UInt64)->String {(Amounts.format(String(micro)) ?? "0")+" NOID"}
    private static func shortID(_ id:String)->String {id.count > 12 ? String(id.prefix(6))+"…"+String(id.suffix(4)) : id}
    private static func shortAddress(_ address:String)->String {address.count > 16 ? String(address.prefix(6))+"…"+String(address.suffix(4)) : address}
    private static func names(_ key:String)->[String:String] {
        (UserDefaults.standard.data(forKey:key)).flatMap {try? JSONDecoder().decode([String:String].self,from:$0)} ?? [:]
    }
    private static func walletPrefix(_ label:String?)->String {label.map {$0.isEmpty ? "" : $0+" · "} ?? ""}
    /// Build 105/302: a payout from the O1 Network Fund (follows the NOID-received switch).
    static func stakingReward(id:String,micronoid:UInt64) {
        guard on(balanceKey) else {return}
        post(id:"staking-reward-"+id,title:"Staking reward received",body:amountsHidden ? L10n.t("NOID from the O1 Network Fund.") : L10n.f("%@ from the O1 Network Fund.",noid(micronoid)))
    }
    /// Build 105/302: a stake reached its unlock block; nothing to claim (follows the tokens-received switch).
    static func stakeUnlocked(id:String,asset:String,units:String) {
        guard on(tokensInKey) else {return}
        let name=TokenNames.name(asset) ?? L10n.t("tokens")
        let amount=amountsHidden ? name : (Amounts.format(units) ?? "")+" "+name
        post(id:"stake-unlocked-"+id,title:"Staked tokens unlocked",body:L10n.f("%@ can be sent again. Nothing to claim.",amount))
    }
    /// Build 115 (owner, 17 Dec): an NFT this wallet listed was bought (follows the NFTs-sent switch).
    static func nftSold(txid:String,item:String?,micronoid:UInt64) {
        guard on(nftChangeKey) else {return}
        let what=item ?? L10n.t("An NFT you listed")
        post(id:"nft-sold-"+txid,title:"Your NFT sold",body:amountsHidden ? L10n.f("%@ was bought.",what) : L10n.f("%@ sold for %@.",what,noid(micronoid)))
    }
    static func messageReceived(id:String,contactID:String) {
        guard !PrivateChatBlocks.contains(contactID) else {return}
        WatchBridge.shared.chatArrived(contactID:contactID)
        guard UserDefaults.standard.bool(forKey:messageKey),contactID.count==64 else{return}
        post(id:"private-message-"+id,title:"New private message",body:"Open the conversation to read it. Message text is never shown in alerts.",route:"chat",contactID:contactID,thread:"chat-"+contactID)
    }
    static func observeVerifiedBalance(owner:String,micronoid:String,height:UInt64,label:String?=nil) {
        guard AddressValidator.valid(owner),let current=UInt64(micronoid),height>0 else{return}
        let key="verified-balance-alert-"+owner
        // Build 38/237: every wallet is now watched (not only the open one), so a result from an older block than the
        // last one seen for this wallet is ignored and can't raise a false "received" or "sent".
        let heightKey="verified-balance-alert-height-"+owner
        let seenHeight=UInt64(UserDefaults.standard.string(forKey:heightKey) ?? "") ?? 0
        guard height >= seenHeight else{return}
        UserDefaults.standard.set(String(height),forKey:heightKey)
        let previous=UserDefaults.standard.string(forKey:key).flatMap(UInt64.init)
        guard previous != current else{return}
        UserDefaults.standard.set(micronoid,forKey:key)
        if let previous,current<previous,on(sendKey),Date().timeIntervalSince(lastLocalSend)>1800 {
            let body=amountsHidden
                ? walletPrefix(label)+"NOID left this wallet (verified at block \(height)). If you didn't send it, check Activity."
                : walletPrefix(label)+"−\(noid(previous-current)) · new balance \(noid(current)) · verified at block \(height). If you didn't send it, check Activity."
            post(id:"balance-out-\(owner)-\(height)",title:"NOID sent",body:body)
        }
        if let previous,current>previous,UserDefaults.standard.bool(forKey:balanceKey) {
            let body=amountsHidden
                ? walletPrefix(label)+"Verified on this phone at block \(height). Open the wallet to see the amount."
                : walletPrefix(label)+"+\(noid(current-previous)) · new balance \(noid(current)) · verified on this phone at block \(height)."
            post(id:"balance-\(owner)-\(height)",title:"NOID received",body:body)
        }
    }
    static func finalizedSend(txid:String,amountMicronoid:String?=nil,fee:String?=nil,recipient:String?=nil,title:String?=nil) {
        lastLocalSend=Date()
        guard on(sendSwitch(item:nil,title:title)) else{return}
        var parts:[String]=[]
        if !amountsHidden,let amount=amountMicronoid.flatMap(UInt64.init) {parts.append(noid(amount)+(fee.flatMap(UInt64.init).map {" + "+noid($0)+" fee"} ?? ""))}
        if let recipient,!recipient.isEmpty {parts.append("to "+shortAddress(recipient))}
        parts.append("final on the chain, verified on this phone")
        parts.append("tx "+shortID(txid))
        post(id:"send-final-"+txid,title:title ?? "Payment confirmed",body:parts.joined(separator:" · ")+".")
    }
    static func observeVerifiedAssets(owner:String,holdings:[NativeItem],height:UInt64,label:String?=nil) {
        guard AddressValidator.valid(owner),height>0 else{return}
        var tokens:[String:UInt64]=[:]
        var nfts=Set<String>()
        for item in holdings {
            if item.type=="token",item.asset.count==64,let units=UInt64(item.text("units")) {
                let (sum,overflow)=(tokens[item.asset] ?? 0).addingReportingOverflow(units)
                guard !overflow else{return}
                tokens[item.asset]=sum
            } else if item.type=="nft",item.collection.count==64,!item.text("serial").isEmpty {
                nfts.insert(item.nftDisplayID)
            }
        }
        let key="verified-assets-alert-"+owner
        let old=UserDefaults.standard.dictionary(forKey:key)
        let formerTokens=old?["tokens"] as? [String:NSNumber] ?? [:]
        let formerNFTs=Set(old?["nfts"] as? [String] ?? [])
        let snapshot:[String:Any]=["tokens":tokens.mapValues {NSNumber(value:$0)},"nfts":Array(nfts).sorted()]
        UserDefaults.standard.set(snapshot,forKey:key)
        guard old != nil else{return}
        let tokenNames=names("asset.tokenNames.v1"), collectionNames=names("nft.collectionNames.v1")
        func nftLabel(_ id:String)->String {
            let parts=id.split(separator:":",maxSplits:1).map(String.init)
            guard parts.count==2 else{return "NFT"}
            return (collectionNames[parts[0]] ?? "NFT")+" #"+parts[1]
        }
        let gained=tokens.compactMap { asset,units -> String? in
            let before=formerTokens[asset]?.uint64Value ?? 0
            guard units>before else{return nil}
            let name=tokenNames[asset] ?? "Token"
            return amountsHidden ? name : "+"+(Amounts.format(String(units-before)) ?? "?")+" "+name
        }.sorted()
        if !gained.isEmpty,on(tokensInKey) {
            post(id:"token-increase-\(owner)-\(height)",title:gained.count==1 ? "Tokens received" : "\(gained.count) tokens received",
                 body:walletPrefix(label)+gained.prefix(3).joined(separator:", ")+(gained.count>3 ? " and more" : "")+" · verified at block \(height).")
        }
        let added=nfts.subtracting(formerNFTs).sorted().map(nftLabel)
        if !added.isEmpty,on(nftsInKey) {
            post(id:"nft-added-\(owner)-\(height)",title:added.count==1 ? "NFT received" : "\(added.count) NFTs received",
                 body:walletPrefix(label)+added.prefix(3).joined(separator:", ")+(added.count>3 ? " and more" : "")+" · verified at block \(height). Open the gallery to see it.")
        }
        let lost=formerTokens.keys.compactMap { asset -> String? in
            let before=formerTokens[asset]?.uint64Value ?? 0, now=tokens[asset] ?? 0
            guard before>now else{return nil}
            let name=tokenNames[asset] ?? "Token"
            return amountsHidden ? name : "−"+(Amounts.format(String(before-now)) ?? "?")+" "+name
        }.sorted()
        if !lost.isEmpty,on(tokensOutKey),Date().timeIntervalSince(lastLocalSend)>1800 {
            post(id:"token-decrease-\(owner)-\(height)",title:lost.count==1 ? "Tokens sent" : "\(lost.count) tokens sent",
                 body:walletPrefix(label)+lost.prefix(3).joined(separator:", ")+(lost.count>3 ? " and more" : "")+" · verified at block \(height). If you didn't send them, check Activity.")
        }
        let removed=formerNFTs.subtracting(nfts).sorted().map(nftLabel)
        if !removed.isEmpty,UserDefaults.standard.bool(forKey:nftChangeKey),Date().timeIntervalSince(lastLocalSend)>1800 {
            post(id:"nft-changed-\(owner)-\(height)",title:removed.count==1 ? "NFT left your wallet" : "\(removed.count) NFTs left your wallet",
                 body:walletPrefix(label)+removed.prefix(3).joined(separator:", ")+(removed.count>3 ? " and more" : "")+" is no longer in your verified holdings at block \(height). If you didn't send or sell it, check Activity.")
        }
    }
    /// Build 69: a payment received by tap either reached a block or was refused. A refusal is always reported, since the
    /// person may have handed over goods; a confirmation follows the "NOID received" switch.
    static func tapPayment(txid:String,amount:String,confirmed:Bool) {
        if confirmed {
            guard on(balanceKey) else{return}
            post(id:"tap-ok-"+txid,title:"Tap payment confirmed",body:(amountsHidden ? "A payment" : amount+" NOID")+" received by tap is in a block.")
        } else {
            post(id:"tap-failed-"+txid,title:"Tap payment not accepted",body:(amountsHidden ? "A payment" : amount+" NOID")+" received by tap didn't go through. Ask the payer to pay again.")
        }
    }
    /// Build 70: a tap payment reported Not accepted for time later reached a block. Always posted: the payer may have
    /// paid twice.
    static func tapLateConfirmed(txid:String,amount:String) {
        post(id:"tap-late-"+txid,title:"Tap payment confirmed late",body:(amountsHidden ? "A payment" : amount+" NOID")+" was confirmed after it was reported as not accepted. If the payer paid again, refund one payment.")
    }
    /// Right after a send is accepted by the network (before final confirmation).
    /// "Trade confirmed · Sent 100 NOID · Received about 12.5 ONE (quoted)". The two sides are this phone's own
    /// record of the reviewed swap (the received side is the quote, never below the protected minimum). With Hide
    /// balances on, no amounts; never an address.
    static func tradeConfirmed(txid:String,row:[String:Any],request:[String:Any]?) {
        lastLocalSend=Date()
        guard on(tradeKey) else{return}
        let asset=(row["swap_asset"] as? String) ?? (request?["asset_id"] as? String) ?? ""
        let name=names("asset.tokenNames.v1")[asset] ?? "token"
        let buy=(row["swap_side"] as? String).map {$0=="buy"} ?? (request?["buy"] as? Bool)
        let noidSide=(row["swap_noid_micronoid"] as? String).flatMap {UInt64($0)}.map {noid($0)}
        let tokenSide=(row["swap_token_units"] as? String).flatMap {Amounts.format($0)}.map {$0+" "+name}
        let body:String
        if !amountsHidden,let buy,let noidSide,let tokenSide {
            body=L10n.f("Sent %@ · Received about %@ (quoted).",buy ? noidSide : tokenSide,buy ? tokenSide : noidSide)
        } else {
            body=L10n.f("Your swap of %@ is in a block.",name)
        }
        post(id:"trade-final-"+txid,title:L10n.t("Trade confirmed"),body:body)
    }
    static func sent(txid:String,amountMicronoid:String?=nil,fee:String?=nil,recipient:String?=nil,item:String?=nil,title:String="Payment sent") {
        lastLocalSend=Date()
        guard on(sendSwitch(item:item,title:title)) else{return}
        var parts:[String]=[]
        if let item {parts.append(item)}
        else if !amountsHidden,let amount=amountMicronoid.flatMap(UInt64.init) {parts.append(noid(amount)+(fee.flatMap(UInt64.init).map {" + "+noid($0)+" fee"} ?? ""))}
        if let recipient,!recipient.isEmpty {parts.append("to "+shortAddress(recipient))}
        parts.append("confirming on the network")
        parts.append("tx "+shortID(txid))
        post(id:"send-sent-"+txid,title:title,body:parts.joined(separator:" · ")+".")
    }
    /// "Collection #serial" for an NFT request, the token name for a token request.
    static func itemLabel(_ request:[String:Any])->String? {
        if let collection=request["collection_id"] as? String,let serial=(request["serial"] as? String) ?? (request["serial"] as? NSNumber)?.stringValue {
            return (names("nft.collectionNames.v1")[collection] ?? "NFT")+" #"+serial
        }
        if let asset=request["asset_id"] as? String {
            let name=TokenNames.name(asset) ?? "Token"
            if !amountsHidden,let units=(request["units"] as? String) ?? (request["amount"] as? String),let shown=Amounts.format(units) {return shown+" "+name}
            return name
        }
        return nil
    }
}

/// After a send or transfer is accepted: leave the send screen, go to Home and show a short confirmation there.
@MainActor enum SendOutcome {
    static let returnHome=Notification.Name("SendOutcomeReturnHome")
    static func finish(_ message:String) {NotificationCenter.default.post(name:returnHome,object:message)}
}
