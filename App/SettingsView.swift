import SwiftUI
import UIKit

struct WalletSettingsSurface: ViewModifier {
    func body(content:Content)->some View {
        content.scrollContentBackground(.hidden)
            .background(AmbientBackground())
            .foregroundStyle(Theme.text)
            .tint(Theme.mint)
    }
}

struct SettingsView: View {
    @AppStorage(ParanoidLook.key) private var paranoidMode=false
    @EnvironmentObject private var node: DeviceNode
    @State private var modeBlocked=false
    /// As upstream: the wallet route can't change while a payment is being prepared or sent.
    private var paranoidChoice: Binding<Bool> {
        Binding(get: { paranoidMode }, set: { value in
            guard value != paranoidMode else { return }
            if node.paymentStage != nil { modeBlocked = true; return }
            PrivacyLevel.setParanoid(value)
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        })
    }
    @EnvironmentObject private var wallet: WalletState
    @EnvironmentObject private var nearby:NearbyTransport
    @AppStorage("meshRelayEnabled") private var meshRelayEnabled=true
    @Environment(\.dismiss) private var dismiss
    @AppStorage("appearance") private var appearance = "system"
    @AppStorage("livePrices") private var livePrices = true
    @AppStorage("externalMedia") private var externalMedia = true
    @AppStorage(SendLayout.storageKey) private var sendLayout=SendLayout.standard
    @AppStorage(SelfSend.key) private var allowSelfSend=false
    @State private var watchAddress = ""
    @State private var watchError: String?
    @State private var confirmLocalErase=false
    @AppStorage("chatOnlineDeliveryEnabled") private var onlineDelivery=false
    @AppStorage(ChatRequest.allowKey) private var allowRequests=true
    @AppStorage(ChatTranslation.autoKey) private var autoTranslate=true
    @AppStorage(WalletActivityNotifications.balanceKey) private var balanceAlerts=false
    @AppStorage(WalletActivityNotifications.sendKey) private var sendAlerts=false
    @AppStorage(WalletActivityNotifications.assetsKey) private var assetAlerts=false
    @AppStorage(WalletActivityNotifications.foregroundKey) private var foregroundAlerts=true
    @AppStorage(WalletActivityNotifications.messageKey) private var messageAlerts=false
    @AppStorage(InstantAlerts.enabledKey) private var instantAlerts=false
    @AppStorage(InstantAlerts.walletEnabledKey) private var instantWalletAlerts=false
    @AppStorage(NodeEndpoints.paranoidKey) private var paranoidForWalletAlerts=false
    @State private var confirmInstantWallet=false
    @AppStorage(WalletActivityNotifications.nftChangeKey) private var nftChangeAlerts=false
    @AppStorage(WalletActivityNotifications.tokensInKey) private var tokensInAlerts=false
    @AppStorage(WalletActivityNotifications.nftsInKey) private var nftsInAlerts=false
    @AppStorage(WalletActivityNotifications.tokensOutKey) private var tokensOutAlerts=false
    @AppStorage(WalletActivityNotifications.tradeKey) private var tradeAlerts=false
    @State private var notificationError:String?
    var body:some View {
        NavigationStack {
            List {
                Section {
                    Toggle(isOn: paranoidChoice) {
                        Label {VStack(alignment:.leading,spacing:4){Text("Parano1d mode").foregroundStyle(Theme.text);Text(paranoidMode ? "On: blockchain peers only" : "Most private. Blockchain peers only.").font(Theme.caption).foregroundStyle(Theme.secondary)}} icon:{SettingsIcon(systemName:paranoidMode ? "checkmark.shield.fill" : "shield")}.padding(.vertical,4)
                    }.accessibilityHint("Sends wallet traffic only to mainnet peers and turns the app orange")
                    NavigationLink { PrivacyLevelView() } label: { category("Privacy level", levelSubtitle, PrivacyLevel.current.icon, "network") }
                }.themedRow(standard: Theme.panel)
                Section {SettingsWalletCard()}.themedRow(standard: Theme.panel)
                // Build 68 (owner, 6 Dec: "organize these the best way… consistent"): five groups.
                Section {
                    NavigationLink { securitySettings } label: { category("Security", "Lock, Face ID, key passphrase, backup", "lock.shield", "wallet") }
                    NavigationLink { networkSettings } label: { category("Privacy and network", "Privacy level, VPN, offline, node", "network", "network") }
                    NavigationLink { walletSettings } label: { category("Wallet", "Accounts, send, Watch, alerts, NFTs", "wallet.pass", "wallet") }
                    NavigationLink { chatSettings } label: { category("Chat", "Requests, delivery, translation, mesh", "bubble.left.and.bubble.right", "chat") }
                    NavigationLink { lookSettings } label: { category("Look and device", "Appearance, Siri, about", "paintpalette", "look") }
                }.themedRow(standard: Theme.panel)
                SupportSection().themedRow(standard: Theme.panel)
            }.modifier(WalletSettingsSurface())
                // Redraw at once when Parano1d mode changes, so every colour turns orange together.
                .id(paranoidMode)
                .navigationTitle("Settings").navigationBarTitleDisplayMode(.inline)
                .toolbar {ToolbarItem(placement:.confirmationAction){Button("Done"){dismiss()}}}
                .alert("Finish the current payment first", isPresented: $modeBlocked) { Button("OK", role: .cancel) {} } message: { Text("Parano1d mode can be changed once this payment has been prepared or sent.") }
        }.modifier(AppearanceScheme())
    }
    private var levelSubtitle: String {
        let level = PrivacyLevel.current
        return L10n.t(level.name) + (PrivacyLevel.custom ? " · " + L10n.t("Custom") : (level == .privateLevel ? " · " + L10n.t("Recommended") : ""))
    }
    private var lookSettings:some View {
        Form {
            SettingsSection("Look") {
                NavigationLink { appearanceSettings } label: { SettingsLabel(title:"Appearance",subtitle:"Looks and hidden balances",icon:"paintpalette",tint:SettingsTint.color("look")) }
            }.themedRow()
            SettingsSection("Device") {
                NavigationLink { SiriVoiceSettingsView() } label: { SettingsLabel(title:"Siri & voice",subtitle:"Off until you allow it",icon:"waveform",tint:SettingsTint.color("alerts")) }
                NavigationLink { aboutSettings } label: { SettingsLabel(title:"About",subtitle:"Version, privacy and help",icon:"info.circle",tint:SettingsTint.color("about")) }
            }.themedRow()
        }.modifier(WalletSettingsSurface()).navigationTitle("Look and device")
    }
    private func category(_ title:String,_ subtitle:String,_ icon:String,_ area:String="")->some View {
        SettingsLabel(title:title,subtitle:subtitle,icon:icon,tint:SettingsTint.color(area))
    }
    private var securitySettings:some View {
        Form {
                SettingsSection("Wallet access") {
                    Button { dismiss(); wallet.lock() } label: { SettingsLabel(title:"Lock wallet now",icon:"lock") }
                    NavigationLink { AppCodeSetupView() } label: { SettingsLabel(title:wallet.appCodeKind.map { "Change app \($0.label)" } ?? "Set app PIN or password",icon:"key") }
                    Toggle(isOn:Binding(get:{wallet.biometricEnabled},set:{enabled in Task {await wallet.setBiometricUnlock(enabled)}})){SettingsLabel(title:"Unlock with \(wallet.biometricName)",icon:"faceid")}.disabled(wallet.authenticating)
                    DisclosureGroup("How wallet unlock works") {
                        Text("Your app PIN or password stays available when biometric unlock is on. iOS device authentication still protects the wallet key when it is used.").font(Theme.caption).foregroundStyle(Theme.secondary)
                    }
                    NavigationLink {WalletSetupView()} label: {SettingsLabel(title:"Master key and backup",icon:"key.horizontal",tint:SettingsTint.color("wallet"))}.disabled(wallet.localWallet == nil)
                    NavigationLink {KeyPassphraseView()} label: {SettingsLabel(title:"Key passphrase",subtitle:KeySeal.enabled ? "On: a second seal on your key" : "Off: optional second seal on your key",icon:"lock.shield",tint:SettingsTint.color("wallet"))}.disabled(wallet.localWallet == nil)
                    UnavailableNotice(needs:[.backup])
                }.themedRow()
                Section {NavigationLink {AutoLockSettingsView()} label: {SettingsLabel(title:"Auto-lock",icon:"timer",tint:SettingsTint.color("wallet"))}}.themedRow()
                SettingsSection("Large payments") {
                    LargePaymentSafeguardSettings()
                }.themedRow()
                SettingsSection("Connected sites") {
                    NavigationLink { ConnectedSitesView() } label: { SettingsLabel(title:"Connected sites",subtitle:"Link a website and approve what it asks",icon:"link",tint:SettingsTint.color("wallet")) }
                    NavigationLink { TradeLimitsSettingsView() } label: { SettingsLabel(title:"Trade limits",subtitle:"Extra check above "+TradeLimits.defaultLimit().label,icon:"checkmark.shield",tint:SettingsTint.color("wallet")) }
                }.themedRow()
                SettingsSection("Move or sync devices") {
                    NavigationLink { MoveHubView() } label: { SettingsLabel(title:"Move or sync devices",subtitle:"Move to a new device, or sync the ones you use",icon:"arrow.left.arrow.right",tint:SettingsTint.color("wallet")) }
                }.themedRow()
                SettingsSection("Delete data") {
                    NavigationLink { DeleteDataView() } label: { SettingsLabel(title:"Delete everything from this phone",subtitle:"Wallets, keys, chats, contacts and settings",icon:"trash",tint:SettingsTint.color("danger")) }
                }.themedRow()
                SettingsSection("If the phone is lost") {
                    Toggle(isOn:Binding(
                        get:{wallet.eraseOnTenFailures},
                        set:{enabled in if enabled {confirmLocalErase=true} else {Task {await wallet.setErasureOnTenFailures(false)}}}
                    )){SettingsLabel(title:"Erase after 10 wrong codes",icon:"trash",tint:SettingsTint.color("danger"))}.disabled(wallet.authenticating || wallet.localWallet?.recoveryVerified != true || wallet.appCodeKind == nil)
                    DisclosureGroup("About local key erase") {
                        Text("Off by default. Only wrong app PIN/password entries count, not Face ID or device-passcode failures. A thief can intentionally trigger this erase. Funds remain on-chain and anyone with the original master key can restore them. Pending signed payments may still settle.").font(Theme.caption).foregroundStyle(Theme.secondary)
                    }
                    if let notice=wallet.notice {Text(L10n.t(notice)).font(Theme.caption).foregroundStyle(.orange)}
                }.themedRow()
        }.modifier(WalletSettingsSurface()).navigationTitle("Security")
        .confirmationDialog("Enable local-key erase?",isPresented:$confirmLocalErase,titleVisibility:.visible) {
            Button("Enable erase after 10 wrong entries",role:.destructive){Task{await wallet.setErasureOnTenFailures(true)}}
            Button("Keep it off",role:.cancel){}
        } message: {
            Text("The tenth confirmed wrong app PIN/password entry deletes the local wallet Keychain secret. This cannot be undone without the original master key. Anyone holding the phone can deliberately trigger it. Face ID and device-passcode failures do not count.")
        }
    }
    private var walletSettings:some View {
        Form {
                SettingsSection("Wallets") {
                    NavigationLink {AccountsView()} label: {SettingsLabel(title:"Wallets and accounts",icon:"person.2.crop.square.stack",tint:SettingsTint.color("wallet"))}.disabled(wallet.localWallet == nil)
                }.themedRow()
                SettingsSection("Send screen") {
                    Picker("Preferred layout",selection:$sendLayout) {
                        Text("Standard Send").tag(SendLayout.standard)
                        Text("Quick Send").tag(SendLayout.quick)
                    }
                    Text("Same review either way.")
                        .font(Theme.caption).foregroundStyle(Theme.secondary)
                    // Build 130 (tester request via owner, 22 Dec): off by default so a fee is never paid by mistake.
                    Toggle(isOn:$allowSelfSend){SettingsLabel(title:"Allow sending to this same wallet",icon:"arrow.uturn.backward.circle")}
                    Text(L10n.t(allowSelfSend ? "On: NOID can be sent to this wallet's own address, for testing or proving you own it. Only the network fee is spent, and Send warns you each time." : "Off: Send won't pay this wallet's own address, so a fee is never spent by mistake."))
                        .font(Theme.caption).foregroundStyle(Theme.secondary)
                }.themedRow()
                SettingsSection("Alerts and NFTs") {
                    NavigationLink { notificationSettings } label: { SettingsLabel(title:"Notifications",subtitle:"What you're alerted about",icon:"bell.badge",tint:SettingsTint.color("alerts")) }
                    NavigationLink { nftSettings } label: { SettingsLabel(title:"NFTs",subtitle:"NFT pictures",icon:"square.stack",tint:SettingsTint.color("nft")) }
                }.themedRow()
                SettingsSection("Apple Watch") {
                    NavigationLink {WatchSendSettingsView()} label: {SettingsLabel(title:"Sends from Apple Watch",icon:"applewatch",tint:SettingsTint.color("wallet"))}.disabled(wallet.localWallet?.recoveryVerified != true)
                }.themedRow()
                if wallet.localWallet == nil && !wallet.recoveryRequired && !wallet.address.isEmpty {
                    SettingsSection("Watch-only address") {
                        TextField("o1…",text:$watchAddress).textInputAutocapitalization(.never).autocorrectionDisabled()
                        Button("Change watched address") {
                            do {try wallet.saveAddress(watchAddress); watchError=nil}
                            catch {watchError=error.localizedDescription}
                        }
                        if let watchError {Text(L10n.t(watchError)).foregroundStyle(.orange)}
                        Text("Watch-only can't send. Add a master key to send.").font(Theme.caption)
                    }.themedRow()
                }
        }.modifier(WalletSettingsSurface()).navigationTitle("Wallet").onAppear{watchAddress=wallet.address}
    }
    private var chatAvatarRoot: String {
        wallet.accounts.first(where: { $0.index == 0 })?.address ?? ""
    }
    private var notificationSettings:some View {
        Form {
            SettingsSection("Received") {
                Toggle(isOn:$balanceAlerts){SettingsLabel(title:"NOID",icon:"arrow.down.circle",tint:Theme.mint)}
                Toggle(isOn:$tokensInAlerts){SettingsLabel(title:"Tokens",icon:"circle.hexagongrid",tint:Theme.mint)}
                Toggle(isOn:$nftsInAlerts){SettingsLabel(title:"NFTs",icon:"square.stack",tint:Theme.mint)}
            }.themedRow()
            SettingsSection("Sent") {
                Toggle(isOn:$sendAlerts){SettingsLabel(title:"NOID",icon:"arrow.up.circle",tint:Theme.mint)}
                Toggle(isOn:$tokensOutAlerts){SettingsLabel(title:"Tokens",icon:"circle.hexagongrid",tint:Theme.mint)}
                Toggle(isOn:$nftChangeAlerts){SettingsLabel(title:"NFTs",icon:"square.stack",tint:Theme.mint)}
                Toggle(isOn:$tradeAlerts){SettingsLabel(title:"Trades confirmed",icon:"arrow.left.arrow.right",tint:Theme.mint)}
                Text("When a send goes out, when it confirms, and if anything leaves from elsewhere.").font(Theme.caption).foregroundStyle(Theme.secondary)
            }.themedRow()
            SettingsSection("Tap payments") {
                // Build 71 (owner, 6 Dec 21:53): say on screen which tap alerts can't be missed.
                SettingsLabel(title:"Not accepted: always on",subtitle:"A tap payment that doesn't reach the network, or is refused, always alerts. You may have handed over goods.",icon:"exclamationmark.triangle",tint:StatusColor.bad)
                SettingsLabel(title:"Confirmed late: always on",subtitle:"If a payment reported as not accepted lands later, you're told so you can refund a second payment.",icon:"arrow.uturn.backward.circle",tint:StatusColor.bad)
                SettingsLabel(title:"Confirmed: follows NOID received",subtitle:balanceAlerts ? "On" : "Off",icon:"checkmark.circle",tint:StatusColor.good)
            }.themedRow()
            SettingsSection("When the app is closed") {
                // Build 40 (owner, 3 Dec): opt-in only; turning it on first shows what changes for privacy.
                Toggle(isOn:Binding(get:{instantWalletAlerts},set:{wanted in
                    if wanted {confirmInstantWallet=true} else {instantWalletAlerts=false;NotificationCenter.default.post(name:InstantAlerts.walletSyncNeeded,object:nil)}
                })){SettingsLabel(title:"Instant wallet alerts when the app is closed",icon:"bolt",tint:Theme.mint)}.disabled(paranoidForWalletAlerts && !instantWalletAlerts)
                if paranoidForWalletAlerts {
                    Text(instantWalletAlerts ? "Paused in Parano1d mode." : "Not available in Parano1d mode.").font(Theme.caption).foregroundStyle(Theme.secondary)
                }
                DisclosureGroup("What changes when this is on") {
                    VStack(alignment:.leading,spacing:8) {
                        Text("Off (the default): alerts come only from checks this phone makes itself. Nothing about your wallets leaves the phone. Alerts can be late in the background and stop when the app is swiped closed.")
                        Text("On: an alert arrives within about a minute of an incoming NOID payment, even with the app closed.")
                        Text("• This phone sends its Apple push address and your wallet addresses (up to 8) to the Parano1d World alert service (run by KoAjent), signed by your chat identity.")
                        Text("• The service can then see that these wallets belong to one phone, and your IP address when the app registers. It never gets your keys and can't move anything.")
                        Text("• The alert says only \"Wallet activity\". No address or amount is in it. This phone still verifies everything itself when you open the app.")
                        Text("• Turning this off removes your addresses from the service. So does switching to Parano1d mode. Offline mode never contacts the service.")
                    }.font(Theme.caption).foregroundStyle(Theme.secondary)
                }
            }.themedRow()
            SettingsSection("Mining") {
                NavigationLink {MiningAlertsSettingsView()} label: {SettingsLabel(title:"Mining alerts",icon:"hammer",tint:Theme.mint)}
            }.themedRow()
            SettingsSection("Private chat") {
                Toggle(isOn:$messageAlerts){SettingsLabel(title:"New private messages",icon:"bubble.left",tint:Theme.mint)}
                DisclosureGroup("Private message alerts") {
                    Text("Alerts say only that a signed packet arrived. Message text and sender identity stay off the lock screen. Tap an alert to open the conversation after unlocking the wallet.").font(Theme.caption).foregroundStyle(Theme.secondary)
                }
                Toggle(isOn:$instantAlerts){SettingsLabel(title:"Instant alerts when the app is closed",icon:"bolt",tint:Theme.mint)}.disabled(!messageAlerts)
                DisclosureGroup("What happens when this is on") {
                    VStack(alignment:.leading,spacing:8) {
                        Text("Off by default. When on, alerts for new private messages arrive within seconds, even when Parano1d is closed.")
                        Text("• This phone sends its Apple push address to the Parano1d World alert service (run by KoAjent), signed by your chat identity.")
                        Text("• When you send a private message, your app asks that service to alert the recipient, if they turned this on too.")
                        Text("• The alert says only \"New private message\". Message text is never sent to the service, which can't read your chats.")
                        Text("• The service can see which chat identities message each other and when, plus your IP address. It keeps your push address until you turn this off or for at most 60 days without use.")
                        Text("• Turn it off at any time; your push address stops working right away. Offline mode never contacts the service.")
                    }.font(Theme.caption).foregroundStyle(Theme.secondary)
                }
            }.themedRow()
            SettingsSection("Delivery") {
                Toggle(isOn:$foregroundAlerts){SettingsLabel(title:"Show alerts while the app is open",icon:"app.badge",tint:Theme.mint)}
                DisclosureGroup("When alerts arrive") {
                    Text("Wallet alerts cover every wallet under your master key, not only the open one. They appear when this phone next checks the chain: right away while the app is open, and from time to time in the background when iOS allows it. They stop if you swipe the app closed. Private message alerts can arrive within seconds with Instant alerts under Private chat.").font(Theme.caption).foregroundStyle(Theme.secondary)
                }
                if let notificationError {Text(L10n.t(notificationError)).foregroundStyle(.orange)}
                Button {if let url=URL(string:UIApplication.openSettingsURLString){UIApplication.shared.open(url)}} label: {SettingsLabel(title:"Open iOS notification settings",icon:"gearshape")}
            }.themedRow()
        }.modifier(WalletSettingsSurface()).navigationTitle("Notifications")
            .onChange(of:balanceAlerts) {_,enabled in if enabled {Task {if !(await WalletActivityNotifications.authorize()) {balanceAlerts=false;notificationError="Allow notifications in iOS Settings to receive wallet alerts."}}}}
            .onChange(of:tokensInAlerts) {_,enabled in if enabled {Task {if !(await WalletActivityNotifications.authorize()) {tokensInAlerts=false;notificationError="Allow notifications in iOS Settings to receive wallet alerts."}}}}
            .onChange(of:nftsInAlerts) {_,enabled in if enabled {Task {if !(await WalletActivityNotifications.authorize()) {nftsInAlerts=false;notificationError="Allow notifications in iOS Settings to receive wallet alerts."}}}}
            .onChange(of:tradeAlerts) {_,enabled in if enabled {Task {if !(await WalletActivityNotifications.authorize()) {tradeAlerts=false;notificationError="Allow notifications in iOS Settings to receive wallet alerts."}}}}
            .onChange(of:tokensOutAlerts) {_,enabled in if enabled {Task {if !(await WalletActivityNotifications.authorize()) {tokensOutAlerts=false;notificationError="Allow notifications in iOS Settings to receive wallet alerts."}}}}
            .onChange(of:sendAlerts) {_,enabled in if enabled {Task {if !(await WalletActivityNotifications.authorize()) {sendAlerts=false;notificationError="Allow notifications in iOS Settings to receive wallet alerts."}}}}
            .onChange(of:messageAlerts) {_,enabled in if enabled {Task {if !(await WalletActivityNotifications.authorize()) {messageAlerts=false;notificationError="Allow notifications in iOS Settings to receive wallet alerts."} else {InstantAlerts.refreshToken()}}} else if instantAlerts {instantAlerts=false}}
            .onChange(of:instantAlerts) {_,enabled in if enabled {InstantAlerts.refreshToken()} else {InstantAlerts.turnOff()}}
            .alert("Turn on instant wallet alerts?",isPresented:$confirmInstantWallet) {
                Button("Turn on") {
                    Task {
                        guard await WalletActivityNotifications.authorize() else {notificationError="Allow notifications in iOS Settings to receive wallet alerts.";return}
                        instantWalletAlerts=true
                        InstantAlerts.refreshToken()
                        NotificationCenter.default.post(name:InstantAlerts.walletSyncNeeded,object:nil)
                    }
                }
                Button("Keep off",role:.cancel) {}
            } message: {
                Text("Now: alerts come only from this phone's own checks, and nothing about your wallets leaves the phone.\n\nIf you turn this on: this phone sends its Apple push address and your wallet addresses to the Parano1d World alert service (run by KoAjent), so it can alert you within about a minute even when the app is closed. The service can then see that these wallets belong to one phone, and your IP address. It never gets your keys and can't move anything.\n\nThe alert says only \"Wallet activity\". This phone still verifies everything itself. Turning this off removes your addresses from the service.")
            }
            .onChange(of:nftChangeAlerts) {_,enabled in if enabled {Task {if !(await WalletActivityNotifications.authorize()) {nftChangeAlerts=false;notificationError="Allow notifications in iOS Settings to receive wallet alerts."}}}}
    }
    private var chatSettings:some View {
        Form {
            SettingsSection("Siri") {
                NavigationLink {SiriVoiceSettingsView()} label: {SettingsLabel(title:"Siri & voice for chat",icon:"waveform",tint:SettingsTint.color("chat"))}
            }.themedRow()
            SettingsSection("Your chat account") {
                NavigationLink { AvatarSettingsView(root: chatAvatarRoot) } label: {
                    HStack { PersonalAvatar(root: chatAvatarRoot); Text("Personalize avatar") }
                }
                NavigationLink {MessagingView()} label: {SettingsLabel(title:"Chat identity and invitation",icon:"qrcode",tint:SettingsTint.color("chat"))}
                Text("Saved for this wallet.").font(Theme.caption).foregroundStyle(Theme.secondary)
            }.themedRow()
            SettingsSection("Conversations") {
                NavigationLink {ConnectedContactsView()} label: {SettingsLabel(title:"Connected contacts",icon:"person.crop.circle.badge.checkmark",tint:SettingsTint.color("chat"))}
                Toggle(isOn:$onlineDelivery){SettingsLabel(title:"Online message delivery",icon:"network",tint:Theme.mint)}
                Text("Encrypted messages over the internet. Paused offline.").font(Theme.caption).foregroundStyle(Theme.secondary)
                // Build 58: on by default (owner 5 Dec). Off drops messages and requests from people who aren't contacts.
                Toggle(isOn:$allowRequests){SettingsLabel(title:"Allow chat requests",subtitle:"From people who aren't contacts",icon:"person.crop.circle.badge.questionmark",tint:SettingsTint.color("chat"))}
                if ChatTranslation.autoAvailable {
                    Toggle(isOn:$autoTranslate){SettingsLabel(title:"Auto-translate messages",icon:"translate",tint:SettingsTint.color("chat"))}
                    Text(Device.say("Into your iPhone's language, on this iPhone with Apple's translator. Messages never leave the phone.")).font(Theme.caption).foregroundStyle(Theme.secondary)
                    NavigationLink {ChatLanguagesView()} label: {SettingsLabel(title:"Chat languages",subtitle:"Download the languages you see in chat",icon:"arrow.down.circle",tint:SettingsTint.color("chat"))}
                }
            }.themedRow()
            SettingsSection("Safety") {
                NavigationLink {BlockedContactsView()} label: {SettingsLabel(title:"Blocked contacts",icon:"hand.raised",tint:SettingsTint.color("danger"))}
                NavigationLink {ChatRulesView()} label: {SettingsLabel(title:"Chat rules",icon:"text.book.closed",tint:SettingsTint.color("chat"))}
                Text("To report, press and hold a message.").font(Theme.caption).foregroundStyle(Theme.secondary)
            }.themedRow()
            Section {NavigationLink {meshSettings} label: {SettingsLabel(title:"Nearby mesh relay",icon:"dot.radiowaves.left.and.right",tint:SettingsTint.color("chat"))}}.themedRow()
        }.modifier(WalletSettingsSurface()).navigationTitle("Chat")
    }
    private var meshSettings:some View {
        Form {
                SettingsSection("Mesh relay") {
                    Toggle(isOn:$meshRelayEnabled){SettingsLabel(title:"Relay signed nearby messages",icon:"dot.radiowaves.left.and.right",tint:Theme.mint)}
                    Toggle(isOn:Binding(get:{UserDefaults.standard.bool(forKey:MeshRefresh.helpKey)},set:{UserDefaults.standard.set($0,forKey:MeshRefresh.helpKey)})){SettingsLabel(title:"Help nearby phones refresh",subtitle:"Off by default. Carries chain data to an offline phone; it looks up that phone's coins through Parano1d World nodes.",icon:"arrow.triangle.2.circlepath",tint:Theme.mint)}
                    NavigationLink {MeshRefreshView()} label: {SettingsLabel(title:"Refresh through a nearby phone",subtitle:"When this phone is offline",icon:"antenna.radiowaves.left.and.right",tint:Theme.mint)}
                    Text(L10n.t(nearby.status)).font(Theme.caption).foregroundStyle(Theme.secondary)
                    LabeledContent("Nearby links",value:String(nearby.links))
                    LabeledContent("Carried packets",value:String(nearby.packets.count))
                    DisclosureGroup("How nearby relay works") {
                        Text("\(Edition.isPublic ? "Off unless you turn it on." : "Enabled by default for every wallet.") This phone carries encrypted signed packets for nearby wallets, including other people. Bluetooth permission is required. Background runtime is controlled by iOS; force-quitting stops reliable relaying. Offline mode disables internet, not Bluetooth.").font(Theme.footnote).foregroundStyle(Theme.secondary)
                    }
                }.themedRow()
        }.modifier(WalletSettingsSurface()).navigationTitle("Nearby relay")
    }
    private var nftSettings:some View {
        Form {
            SettingsSection("Artwork") {
                Toggle(isOn:$externalMedia){SettingsLabel(title:"Show NFT and token artwork",icon:"photo",tint:Theme.mint)}
                Text("Loaded from tradedata.parano1d.org, which sees your IP address. Each picture is checked against the chain. Off while offline.").font(Theme.caption).foregroundStyle(Theme.secondary)
            }.themedRow()
        }.modifier(WalletSettingsSurface()).navigationTitle(Edition.isPublic ? "NFTs" : "NFTs and offers")
    }
    private var networkSettings:some View {
        Form {
            // One choice for how the wallet connects. Same setting as Parano1d mode at the top of Settings.
            SettingsSection("Privacy") {
                NavigationLink { PrivacyLevelView() } label: { SettingsLabel(title:"Privacy level",subtitle:levelSubtitle,icon:PrivacyLevel.current.icon,tint:SettingsTint.color("network")) }
                NavigationLink { VPNGuideView() } label: { VPNSettingsRow() }
            }.themedRow()
            SettingsSection("Internet") {
                Toggle(isOn:$wallet.offlineMode){SettingsLabel(title:"Offline mode",icon:"airplane",tint:Theme.mint)}
                Toggle(isOn:$livePrices){SettingsLabel(title:"Live USD estimates",icon:"dollarsign.circle",tint:Theme.mint)}
                Text("Offline mode stops internet, not Bluetooth. Prices never include your address.").font(Theme.caption).foregroundStyle(Theme.secondary)
            }.themedRow()
            SettingsSection("Verification") {
                NavigationLink {DeviceNodeView()} label: {SettingsLabel(title:"On-device node",icon:"cpu",tint:SettingsTint.color("network"))}
                NavigationLink {NetworkStatusView()} label: {SettingsLabel(title:"Network check",icon:"checkmark.seal",tint:SettingsTint.color("network"))}
            }.themedRow()
            SettingsSection("Advanced") {
                NavigationLink {NodeEndpointsSettingsView()} label: {SettingsLabel(title:"Backup nodes",icon:"point.3.connected.trianglepath.dotted",tint:SettingsTint.color("network"))}
            }.themedRow()
        }.modifier(WalletSettingsSurface()).navigationTitle("Network")
    }
    private var appearanceSettings:some View {AppearanceSettingsView()}
    private var aboutSettings:some View {
        Form {
                SettingsSection("About this build") {
                    LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown")
                    LabeledContent("Build", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "Unknown")
                }.themedRow()
            Section {
                NavigationLink {PrivacyView()} label: {SettingsLabel(title:"Privacy",icon:"lock.shield",tint:SettingsTint.color("about"))}
                NavigationLink {CrashReportsView()} label: {SettingsLabel(title:"Crash reports",icon:"ladybug",tint:SettingsTint.color("about"))}
            }.themedRow()
        }.modifier(WalletSettingsSurface()).navigationTitle("About")
    }
}

struct AutoLockSettingsView:View {
    @EnvironmentObject private var wallet:WalletState
    var body:some View {
        Form {
            SettingsSection("Inactivity period") {
                Picker("Auto-lock",selection:$wallet.autoLockSeconds){
                    Text("Off while app is open").tag(0)
                    Text("1 minute").tag(60)
                    Text("5 minutes").tag(300);Text("15 minutes").tag(900)
                }.pickerStyle(.inline)
                Text(Edition.isPublic ? "Off keeps the wallet open until you lock it or leave the app; it locks as soon as the app enters the background. Other periods include background time." : "Off keeps the wallet open until you lock it or leave the app; it locks as soon as the app enters the background. Other periods include background time. Temporary website data is forgotten when the wallet locks; remembered website data is retained.").font(Theme.footnote).foregroundStyle(Theme.secondary)
            }.themedRow()
        }.modifier(WalletSettingsSurface()).navigationTitle("Auto-lock")
    }
}

/// Its own view, so picking a look redraws this page at once (the theme colours are read
/// while drawing, so a page only changes when it redraws). `.id(appearance)` rebuilds just
/// this page, not the navigation around it.
struct AppearanceSettingsView: View {
    @AppStorage("appearance") private var appearance = "system"
    @AppStorage(CodeRain.styleKey) private var codeRainStyle = "dense"
    struct Look { let tag, name, detail, icon: String }
    static let looks: [Look] = [
        Look(tag:"system",name:"System",detail:"Follows your iPhone light or dark setting",icon:"circle.lefthalf.filled"),
        Look(tag:"light",name:"Light",detail:"Always light",icon:"sun.max.fill"),
        Look(tag:"dark",name:"Dark",detail:"Always dark",icon:"moon.fill"),
        Look(tag:"terminal",name:"Terminal",detail:"Green on graphite, with flowing code on the lock screen",icon:"terminal.fill"),
        Look(tag:"world",name:"Parano1d World",detail:"Lime on black, like the game",icon:"gamecontroller.fill"),
        Look(tag:"cyber",name:"Cyber",detail:"Pixel headings and outlined panels",icon:"square.grid.3x3.fill")]
    /// Build 56 (owner: "themes collapsed for space, tab organizer tight below, then language"): the look is one row
    /// that opens its own short list; the tab slots sit right under it.
    private var currentLook: Look { AppearanceSettingsView.looks.first { $0.tag == appearance } ?? AppearanceSettingsView.looks[0] }
    var body: some View {
        Form {
            SettingsSection("Look") {
                NavigationLink { LookChoiceView() } label: {
                    HStack { SettingsLabel(title:"Look",icon:currentLook.icon,tint:SettingsTint.color("look")); Spacer()
                        Text(L10n.t(currentLook.name)).font(Theme.caption).foregroundStyle(Theme.secondary) }
                }
            }.themedRow()
            SettingsSection("Main tabs") {PublicTabChoice()}.themedRow()
            // Build 58 (owner: "just put it on 58"): Spanish and Chinese ship in the official app. iOS shows the app in the
            // phone's language; this opens iOS Settings → Parano1d, where Language picks one just for this app.
            SettingsSection("Language") {
                Button {if let url=URL(string:UIApplication.openSettingsURLString){UIApplication.shared.open(url)}} label: {
                    HStack {SettingsLabel(title:"Language",icon:"globe",tint:SettingsTint.color("look")); Spacer()
                        Text(L10n.currentLanguageName).font(Theme.caption).foregroundStyle(Theme.secondary)
                        Image(systemName:"chevron.right").font(Theme.caption).foregroundStyle(Theme.secondary)}
                        .contentShape(Rectangle())
                }.buttonStyle(.plain)
            }.themedRow()
            if Theme.terminal {
                SettingsSection("Lock screen code") {
                    Picker(selection:$codeRainStyle) {
                        Text("More falling code").tag("dense")
                        Text("Classic").tag("classic")
                    } label: {SettingsLabel(title:"Falling code",icon:"chevron.left.forwardslash.chevron.right",tint:SettingsTint.color("look"))}
                }.themedRow()
            }
            SettingsSection("Balances") {HideBalancesRow()}.themedRow()
            SettingsSection("Hidden assets") {NavigationLink {HiddenAssetsView()} label: {SettingsLabel(title:"Hidden tokens and NFTs",icon:"eye.slash.circle",tint:Theme.mint)}}.themedRow()
        }.modifier(WalletSettingsSurface()).navigationTitle("Appearance").id(appearance)
    }
}

/// The looks, on their own page (build 56). Picking one applies it at once; Back returns to Appearance.
struct LookChoiceView: View {
    @AppStorage("appearance") private var appearance = "system"
    var body: some View {
        Form {
            Section {
                ForEach(AppearanceSettingsView.looks, id:\.tag) { look in
                    Button { withAnimation(.easeInOut(duration:0.2)) { appearance = look.tag } } label: {
                        HStack { SettingsLabel(title:look.name,subtitle:look.detail,icon:look.icon,tint:SettingsTint.color("look")); Spacer()
                            if appearance == look.tag { Image(systemName:"checkmark.circle.fill").foregroundStyle(Theme.mint).font(.title3) } }
                        // The whole row is tappable, including the empty space on the right.
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityAddTraits(appearance == look.tag ? .isSelected : [])
                }
            } footer: { Text("Looks only. Your wallet, sessions and transactions work the same in every look.") }.themedRow()
        }.modifier(WalletSettingsSurface()).navigationTitle("Look").id(appearance)
    }
}

/// The one row on Appearance that needs the wallet. Kept in its own view so wallet updates (balances, node
/// progress) redraw only this row, not the open tab menus above it.
struct HideBalancesRow: View {
    @EnvironmentObject private var wallet: WalletState
    var body: some View {
        Toggle(isOn:$wallet.hideBalances){SettingsLabel(title:"Hide balances and amounts",icon:"eye.slash",tint:Theme.mint)}
    }
}
