import SwiftUI
import WebKit

@MainActor final class WebsiteDisplay: ObservableObject {
    @Published var expanded = false
}

@main struct ParanoidApp: App {
    @UIApplicationDelegateAdaptor(WalletRelayLifecycle.self) private var relayLifecycle
    @StateObject private var wallet = WalletState()
    @StateObject private var live = LiveData()
    @StateObject private var node = DeviceNode()
    @StateObject private var quotes = PriceFeed()
    @StateObject private var nearby = WalletRelayLifecycle.transport
    @AppStorage("appearance") private var appearance = "system"
    @AppStorage(ParanoidLook.key) private var paranoidStyle = false
    @Environment(\.scenePhase) private var scenePhase
    init() {
        // Build 72: finish a "Delete everything" whose keys are already gone, before anything else reads files.
        DeleteData.finishPendingAtLaunch()
        // Migrate the earlier separate style preference once, preserving the
        // user's explicit Cyber choice and existing System/Light/Dark choices.
        if UserDefaults.standard.string(forKey:"displayStyle") == "cyber" {
            UserDefaults.standard.set("cyber",forKey:DisplayStyle.storageKey)
        }
        UserDefaults.standard.removeObject(forKey:"displayStyle")
        CrashReports.shared.start()
        BackgroundNodeSync.register()
        MiningAlerts.register()
        PixelFont.register()
        ThemeChrome.apply()
        WalletActivityNotifications.migrateToggles()
        PrivacyLevel.migrate()
        // Build 162 switched public chat off whenever Paranoid mode (now "Peers") was on.
        // The wallet route no longer changes chat, so undo that once for those users.
        let defaults=UserDefaults.standard
        if !defaults.bool(forKey:"migration.peersChat.v163") {
            if defaults.bool(forKey:NodeEndpoints.paranoidKey) && defaults.bool(forKey:ChatPrivacy.storageKey) {
                defaults.set(false,forKey:ChatPrivacy.storageKey)
            }
            defaults.set(true,forKey:"migration.peersChat.v163")
        }
    }
    var body: some Scene {
        WindowGroup {
            RootView().task { BackgroundNodeSync.attach(node); WatchBridge.shared.attach(wallet: wallet, node: node, nearby: nearby, live: live, quotes: quotes) }.environmentObject(wallet).environmentObject(live).environmentObject(node).environmentObject(quotes).environmentObject(nearby).preferredColorScheme(DisplayStyle.read(appearance) == .system ? nil : DisplayStyle.read(appearance) == .light ? .light : .dark).tint(Theme.mint).font(Theme.body).fontDesign(DisplayStyle.read(appearance).mono ? nil : .default)
                .onReceive(NotificationCenter.default.publisher(for:UIApplication.didReceiveMemoryWarningNotification)) { _ in Task { await AssetMedia.shared.trimMemory() } }
                .onChange(of: appearance) { _, _ in WatchBridge.shared.republish(); ThemeChrome.apply() }
                .onChange(of: paranoidStyle) { _, _ in WatchBridge.shared.republish(); ThemeChrome.apply() }
                // Every look: lists show the style's background, with each row as its own framed card or bar.
                .scrollContentBackground(.hidden)
                .listRowSpacing(6)
                .background(AmbientBackground())
                .onChange(of: scenePhase) { _, phase in if phase != .active { wallet.setRecoveryKeyVisible(false) }; if phase == .background { wallet.cancelAuthentication(); if wallet.autoLockSeconds == 0 { wallet.lock() } else { wallet.tick() }; if !AppSidebar.enabled { live.stop(); quotes.stop(); node.pauseForBackground() }; BackgroundNodeSync.schedule(); MiningAlerts.schedule() }
                    else if phase == .active { wallet.tick() } }
        }
        .commands { WalletCommands(wallet: wallet, node: node, live: live) }
    }
}
struct RootView: View {
    @ObservedObject private var keyboard = KeyboardState.shared
    @ObservedObject private var tabBarAutoHide = TabBarAutoHide.shared
    @AppStorage(ParanoidLook.key) private var paranoid=false
    @AppStorage(DisplayStyle.storageKey) private var appDisplayStyle="system"
    @StateObject private var websiteDisplay = WebsiteDisplay()
    @EnvironmentObject private var wallet: WalletState
    @EnvironmentObject private var live: LiveData
    @EnvironmentObject private var node: DeviceNode
    @EnvironmentObject private var quotes: PriceFeed
    @EnvironmentObject private var nearby: NearbyTransport
    @State private var showHeirInvite=false
    @AppStorage("meshRelayEnabled") private var meshRelayEnabled=true
    @AppStorage("livePrices") private var livePrices = true
    @AppStorage("externalMedia") private var externalMedia = true
    @AppStorage(TabLayout.storageKey) private var rawTabs = TabLayout.encoded(TabLayout.defaults)
    @AppStorage(TabLayout.extraKey) private var rawExtra = ""
    @State private var settings = false
    @State private var pendingContactInvitation=""
    @State private var showContactInvitation=false
    @State private var showMiningSheet=false
    @State private var notificationConversation=""
    @State private var showNotificationConversation=false
    @State private var watchHandoff: WatchHandoffRequest?
    /// A payment link (paramo1d://pay) that arrived while the wallet was locked; opened after unlock.
    @State private var pendingPayLink: WatchHandoffRequest?
    @State private var watchEntry = false
    @State private var selectedTab = 0
    /// Build 57 (owner, 5 Dec: "retain previous place and not default to home unless closed for say 5 minutes"):
    /// the tab open when the wallet locked, and when. Reopened within 5 minutes, unlocking returns there; later, Home.
    @AppStorage("resume.tab.v1") private var resumeTab = 0
    @AppStorage("resume.at.v1") private var resumeAt = 0.0
    static let resumeWindow: TimeInterval = 5 * 60
    @State private var sentNotice:String?
    /// A gift card link opened from Messages, Mail, the website or the Camera: shown on the Claim screen.
    @State private var giftLink:String?
    @State private var autoOfflineTarget:Bool?
    @State private var autoOfflineTurn=0
    static let offlineAutoKey="offlineModeWasAutomatic"
    private func autoOffline() {
        autoOfflineTurn += 1
        let turn=autoOfflineTurn
        Task { @MainActor in
            let online=NetworkReach.shared.online
            try? await Task.sleep(nanoseconds: online ? 1_000_000_000 : 2_000_000_000)   // quick, but a brief blip doesn't flip it
            guard turn==autoOfflineTurn,NetworkReach.shared.online==online else{return}
            if !online && !wallet.offlineMode {
                autoOfflineTarget=true; UserDefaults.standard.set(true,forKey:Self.offlineAutoKey); wallet.offlineMode=true
            } else if online && wallet.offlineMode && UserDefaults.standard.bool(forKey:Self.offlineAutoKey) && UserDefaults.standard.string(forKey:ColdWallet.roleKey) != "signer" {
                autoOfflineTarget=false; UserDefaults.standard.set(false,forKey:Self.offlineAutoKey); wallet.offlineMode=false
                // Build 55: back online, so a payment saved while offline is sent right away.
                if !wallet.locked,let root=wallet.accounts.first(where:{$0.index==0})?.address {
                    Task { await PaymentReconciliation.refreshPending(root:root,node:node) }
                }
            }
        }
    }
    @State private var giftReady = true
    @State private var visitedTabs: Set<Int> = [0]
    @State private var storedWallet = true
    @State private var identityLoaded = false
    @State private var setupMode: WalletSetupMode?
    @State private var showOnboardingError = false
    private var needsWelcome: Bool {
        (!storedWallet && wallet.address.isEmpty) || (!wallet.locked && (wallet.recoveryRequired || wallet.address.isEmpty ||
            (wallet.localWallet?.recoveryVerified == false && (wallet.localWallet?.profiles.count ?? 0) <= 1)))
    }
    private func beginSetup(_ mode: WalletSetupMode) {
        Task {
            if wallet.locked { await wallet.unlock() }
            if wallet.locked, await clearedLeftoverAppCode() { await wallet.unlock() }
            guard !wallet.locked else { showOnboardingError = true; return }
            setupMode = mode
        }
    }
    private func beginWatch() {
        Task {
            if wallet.locked { await wallet.unlock() }
            if wallet.locked, await clearedLeftoverAppCode() { await wallet.unlock() }
            guard !wallet.locked else { showOnboardingError = true; return }
            watchEntry = true
        }
    }
    /// TestFlight feedback, 5 Dec (iPad 7th gen, after deleting and reinstalling): iOS keeps Keychain items when an
    /// app is deleted, so an app code from the earlier install survived while its wallet did not. The welcome screen
    /// then asked for that code but had nowhere to enter it, and setup could not continue. With no wallet identity on
    /// this phone, that code protects nothing: after the phone's own passcode or Face ID (the same step as "Forgot app
    /// code?"), it is removed and setup continues. Any phone that still holds a wallet is unaffected.
    private func clearedLeftoverAppCode() async -> Bool {
        guard wallet.appCodeLoaded, wallet.appCodeKind != nil, !(await WalletVault.shared.hasRecordedIdentity) else { return false }
        await wallet.resetLeftoverAppCode()
        return wallet.appCodeKind == nil
    }
    private func openNotifiedConversation() async {
        guard identityLoaded,!wallet.locked,let id=WalletRelayLifecycle.pendingChatContactID else{return}
        guard let saved=try? await ContactBook.shared.load(),
              let contact=saved.first(where:{$0.id==id}),
              let root=wallet.accounts.first(where:{$0.index==0})?.address,
              let ownInvitation=try? await MessagingProfileStore.shared.invitation(for:root),
              let own=try? await ConnectedContact.inspect(ownInvitation),own.address==root else{return}
        WalletRelayLifecycle.pendingChatContactID=nil
        notificationConversation=contact.invitation
        showNotificationConversation=true
    }
    private func discardUnfinished() {
        Task {
            do {
                guard let current = wallet.localWallet, !current.recoveryVerified,
                      current.profiles.count == 1 else { throw AppFailure("Only a single unfinished wallet can be removed here.") }
                let context = try await wallet.requireAuthentication("Remove the unfinished wallet from this device", fresh: true)
                _ = try await WalletVault.shared.removeWallet(current.selectedRoot, context: context)
                wallet.clearLocalWallet()
                storedWallet = false
            } catch { wallet.notice = error.localizedDescription }
        }
    }
    @Environment(\.scenePhase) private var scenePhase
    @State private var biometricOffer = false
    private let clock = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
    @State private var lowMemoryTrimmed = false
    /// Cold mode (owner, 6 Dec: "Yes built it"; design §7): a phone set as a cold signer shows only the cold signer
    /// screen and keeps every network feature off, even if a network appears.
    @AppStorage(ColdWallet.roleKey) private var coldRole = ""
    private var coldSigner: Bool { coldRole == "signer" }
    private var rootLayout: some View {
        ZStack {
            Theme.background.ignoresSafeArea()
            if !identityLoaded {
                ProgressView().tint(Theme.mint)
            } else if needsWelcome {
                WalletWelcome(create: { beginSetup(.create) }, recover: { beginSetup(.recover) }, backup: { beginSetup(.manage) }, watch: { beginWatch() }, discard: discardUnfinished)
            } else if wallet.locked {
                AppLockView()
            } else if wallet.localWallet?.recoveryVerified == true && wallet.appCodeLoaded && wallet.appCodeKind == nil {
                NavigationStack { AppCodeSetupView() }
            } else if coldSigner {
                ColdSignerHome()
            } else {
                // Mac: navigation in a left sidebar. iPhone and iPad: the bottom tab bar.
                let layout = AppSidebar.enabled ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
                layout {
                    if AppSidebar.enabled && !websiteDisplay.expanded { AppSidebar(selected: $selectedTab) }
                    ZStack {
                    ForEach(0..<(1+TabLayout.all(rawTabs,rawExtra).count),id: \.self) { index in
                    if visitedTabs.contains(index) {
                    NavigationStack {
                        Group {
                            if index == 0 { HomeWalletSlot(settings: $settings) }
                            else {
                                switch TabLayout.all(rawTabs,rawExtra)[index - 1] {
                                case .nfts: CollectionsView()
                                case .chat: ChatLandingView()
                                case .ecosystem: PublicEcosystemView()
                                case .mining: MiningView()
                                case .giftCards: GiftCardsView()
                                case .social: SocialView()
                                case .receipts: ReceiptLookupView(scope:.all)
                                case .explorer: ExplorerLookupView()
                                case .contacts: ContactsTabScreen()
                                case .walletLink: ConnectedSitesView()
                                case .send: SendView()
                                case .receive: ReceiveView()
                                case .vault: GuardianView()
                                case .world: WorldScreen()
                                default: PublicEcosystemView()
                                }
                            }
                        }
                    }
                        .environment(\.walletTabActive, selectedTab == index)
                        .opacity(selectedTab == index ? 1 : 0)
                        .allowsHitTesting(selectedTab == index)
                        .accessibilityHidden(selectedTab != index)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    }
                    }.id(rawTabs + "|" + rawExtra + "|" + wallet.address)
                    if !AppSidebar.enabled && !websiteDisplay.expanded && !keyboard.visible && !tabBarAutoHide.hidden { AppTabBar(selected: $selectedTab).transition(.move(edge: .bottom).combined(with: .opacity)) }
                }

            }
        }
    }
    private var monitoredRoot: some View {
        rootLayout
        // Right after a new or restored wallet gets its app code, offer Face ID / Touch ID once.
        .onChange(of: wallet.appCodeKind) { _, kind in
            if kind != nil, BiometricOffer.pending, !wallet.biometricEnabled, wallet.biometricsAvailable { biometricOffer = true }
            else if kind != nil, !wallet.biometricsAvailable || wallet.biometricEnabled { BiometricOffer.pending = false }
        }
        .alert("Unlock with \(wallet.biometricName)?", isPresented: $biometricOffer) {
            Button("Use \(wallet.biometricName)") { BiometricOffer.pending = false; Task { await wallet.setBiometricUnlock(true) } }
            Button("Not now", role: .cancel) { BiometricOffer.pending = false }
        } message: {
            Text("Unlock with \(wallet.biometricName) instead of your code. Change it anytime in Settings.")
        }
        .overlay(alignment: .top) {
            if let sentNotice {
                Label(sentNotice, systemImage: "checkmark.circle.fill")
                    .font(Theme.subheadline.weight(.semibold)).foregroundStyle(Theme.text)
                    .padding(.horizontal, 18).padding(.vertical, 12)
                    .background(Theme.panel, in: Capsule()).overlay(Capsule().stroke(Theme.mint.opacity(0.6)))
                    .padding(.top, 8).transition(.move(edge: .top).combined(with: .opacity))
                    .onTapGesture { withAnimation { self.sentNotice = nil } }
                    .accessibilityAddTraits(.isStaticText)
            }
        }
        // A gift link opened while the app was locked (the usual case from Messages) waits through the unlock and
        // then opens Claim filled in; a lock while claiming keeps the link for after the unlock (owner, 1 Dec).
        .sheet(isPresented: Binding(get: { giftLink != nil && !wallet.locked && giftReady }, set: { if !$0 && !wallet.locked { giftLink = nil } })) {
            GiftCardClaimView(link: giftLink ?? "")
        }
        .onChange(of: wallet.locked) { _, locked in
            giftReady = false
            if !locked, giftLink != nil { Task { try? await Task.sleep(nanoseconds: 450_000_000); giftReady = true } }
        }
        .onChange(of: giftLink) { _, link in if link != nil, !wallet.locked { giftReady = true } }
        .onReceive(NotificationCenter.default.publisher(for: SendOutcome.returnHome)) { note in
            selectedTab = 0; visitedTabs.insert(0)
            withAnimation { sentNotice = note.object as? String ?? "Sent · confirming" }
            let shown = sentNotice
            Task { try? await Task.sleep(nanoseconds: 5_000_000_000); if sentNotice == shown { withAnimation { sentNotice = nil } } }
        }
        .overlay { if scenePhase != .active { Theme.background.ignoresSafeArea().overlay(Brand()) } }
        .task(id:"display-\(wallet.address)-\(wallet.locked)") {
            if !wallet.locked {await live.restoreDisplay(owner:wallet.address)}
        }
        .onReceive(NotificationCenter.default.publisher(for: .privateMessageArrived)) { _ in ChatUnread.shared.privateChanged(wallet: wallet) }
        .onReceive(NotificationCenter.default.publisher(for: .privateMessageRead)) { _ in ChatUnread.shared.privateChanged(wallet: wallet) }
        .onReceive(clock) { date in
            wallet.tick()
            if coldSigner {
                // Offline mode stays on, and chat, Bluetooth relay and push enrollment stay off.
                if !wallet.offlineMode { UserDefaults.standard.set(false, forKey: Self.offlineAutoKey); wallet.offlineMode = true }
                if nearby.enabled { nearby.stop() }
                return
            }
            nearbyTick(date)
            if !wallet.address.isEmpty, UserDefaults.standard.string(forKey: BackgroundNodeSync.ownerKey) != wallet.address {
                UserDefaults.standard.set(wallet.address, forKey: BackgroundNodeSync.ownerKey)
            }
            ChatUnread.shared.tick(wallet: wallet, active: scenePhase == .active)
            if scenePhase == .active && !wallet.locked { TradingRules.tick(offline: wallet.offlineMode) }
            NearbyBridge.tick(transport: nearby, offline: wallet.offlineMode, active: scenePhase == .active)
            if !wallet.address.isEmpty {WalletRelayLifecycle.enrollWallet()}
            WalletRelayLifecycle.configure()
            if scenePhase == .active && !wallet.locked && !wallet.offlineMode && livePrices { quotes.refresh() }
            if scenePhase == .active { node.synchronize(unlocked:!wallet.locked,offline:wallet.offlineMode,owner:wallet.address); node.pollProgress() }
            if scenePhase == .active && !wallet.locked { MiningAlerts.foregroundTick(offline: wallet.offlineMode) }
            if scenePhase == .active && !wallet.locked && !wallet.offlineMode,
               let root=wallet.accounts.first(where:{$0.index==0})?.address {
                Task { await PaymentReconciliation.refreshPending(root:root,node:node) }
            }
            if LowMemoryFirstSync.holds(running: node.running, verifiedHeight: node.verifiedHeight), !lowMemoryTrimmed { lowMemoryTrimmed = true; Task { await AssetMedia.shared.trimMemory() } }
            if scenePhase == .active && !wallet.locked && !wallet.offlineMode && !wallet.address.isEmpty && !LowMemoryFirstSync.holds(running: node.running, verifiedHeight: node.verifiedHeight) && (live.updated.map { date.timeIntervalSince($0) > 60 } ?? true) { live.refresh(owner: wallet.address, offline: wallet.offlineMode) }
            // Speed pass: holdings refresh at once when this phone verifies new State (nativeStateHash below); the
            // timer is only a backstop, so the four State reads no longer hold the lock Review needs every 10 s.
        }
        .onChange(of:meshRelayEnabled) {_,_ in if !coldSigner { WalletRelayLifecycle.configure() } }
        .onChange(of:coldRole) {_,role in if role == "signer" { UserDefaults.standard.set(false, forKey: Self.offlineAutoKey); wallet.offlineMode = true; if nearby.enabled { nearby.stop() } } }
        .onChange(of:selectedTab) { _, index in visitedTabs.insert(index); websiteDisplay.expanded=false }
        .onChange(of:rawTabs+"|"+rawExtra) { _, _ in selectedTab=0;visitedTabs=[0] }
    }
    @AppStorage(NodeEndpoints.paranoidKey) private var paranoidForAlerts = false
    private var walletAlertsKey: String {
        let addresses: String = wallet.accounts.map(\.address).joined(separator: ",")
        let flags: [String] = [wallet.canRefreshMessages ? "1" : "0", paranoidForAlerts ? "1" : "0", wallet.offlineMode ? "1" : "0"]
        return addresses + "|" + flags.joined(separator: "|")
    }
    /// Every 30 s: tap-to-pay payments waiting to go out, and the mesh refresh helper (kept out of the clock closure so it
    /// type-checks quickly).
    private func nearbyTick(_ date: Date) {
        guard Int(date.timeIntervalSince1970) % 30 == 0 else { return }
        let offline: Bool = wallet.offlineMode
        let locked: Bool = wallet.locked
        // Tap to pay: a payment received over Bluetooth goes to the network as soon as this phone is online.
        if !locked { Task { await TapPay.sendWaiting(node: node, offline: offline || !NetworkReach.shared.online) } }
        // Mesh refresh: help nearby offline phones only while the owner allows it and this phone is online.
        let allowedByOwner: Bool = UserDefaults.standard.bool(forKey: MeshRefresh.helpKey)
        let notColdSigner: Bool = UserDefaults.standard.string(forKey: ColdWallet.roleKey) != "signer"
        let canHelp: Bool = allowedByOwner && !offline && !locked && !NodeEndpoints.paranoid && node.enabled && notColdSigner
        MeshHelper.shared.update(allowed: canHelp)
    }
    private func syncWalletAlerts() async {
        await InstantAlerts.syncWallets(addresses: wallet.accounts.map(\.address), context: try? wallet.messagingRefreshContext())
        await InstantAlerts.syncVaults({ await GuardianStore.shared.watchList() }, context: try? wallet.messagingRefreshContext())
    }
    private var rootLifecycle: some View {
        monitoredRoot
        .onChange(of: scenePhase) { _, phase in
            if phase == .active && !wallet.locked && !wallet.offlineMode && !node.transactionFlowActive && !coldSigner {
                // Immediate check on return, unless a failure backoff is still
                // running: app switching must not restart a failing (possibly
                // full-history) download every time. The periodic tick and
                // "Verify now" still apply.
                let backoffActive = node.retryAt.map { Date() < $0 } ?? false
                node.synchronize(unlocked:true,offline:false,force:!backoffActive,owner:wallet.address)
            }
        }
        .onChange(of: wallet.offlineMode) { _, offline in if offline { live.stop(); quotes.stop(); node.pause(); Task { await AssetMedia.shared.cancelLoads() } } }
        .onChange(of: node.nativeStateHash) { _, hash in
            if hash != nil && scenePhase == .active && !wallet.locked && !wallet.offlineMode && AddressValidator.valid(wallet.address) {
                live.refresh(owner: wallet.address, offline: false, force: true)
            }
        }
        .onChange(of: node.verifiedHeight) { _, _ in
            if scenePhase == .active && !wallet.locked && !wallet.offlineMode,
               let root=wallet.accounts.first(where:{$0.index==0})?.address {
                Task {await PaymentReconciliation.refreshPending(root:root,node:node)}
            }
        }
        .onChange(of: node.balanceHeight) { _, height in
            if let height,let amount=node.balanceMicronoid,node.balance(for:wallet.address) != nil {
                WalletActivityNotifications.observeVerifiedBalance(owner:wallet.address,micronoid:amount,height:height,label:wallet.accounts.first(where:{$0.address==wallet.address})?.name)
                WatchBridge.shared.observeVerifiedBalance(owner:wallet.address,micronoid:amount,height:height)
            }
        }
        .onChange(of: live.holdingsHash) { _, hash in
            if hash != nil,live.holdingsVerifiedLocally,let height=live.holdingsHeight {
                WalletActivityNotifications.observeVerifiedAssets(owner:wallet.address,holdings:live.holdings,height:height,label:wallet.accounts.first(where:{$0.address==wallet.address})?.name)
            }
        }
        .onChange(of: externalMedia) { _,enabled in if !enabled { Task { await AssetMedia.shared.cancelLoads() } } }
        .onChange(of: livePrices) { _, enabled in if !enabled { quotes.stop() } }
        .task(id: SyncedWallets.key(wallet)) {
            let all = SyncedWallets.list(wallet)
            node.otherWallets = all.map(\.address); live.otherWallets = node.otherWallets
            var names:[String:String]=[:]
            for entry in all { names[entry.address]=entry.name }
            node.otherWalletNames = names; live.otherWalletNames = names
            if !wallet.locked, !wallet.offlineMode { await NameCheck.recheckOwn(all.map(\.address)) }
        }
        // Build 40: opt-in instant wallet alerts. Keeps the alert service in line with the setting whenever the
        // wallet list, the lock state, the connection mode or the push token changes. Does nothing while the setting is
        // off and nothing is registered.
        .task(id: walletAlertsKey) { await syncWalletAlerts() }
        .onReceive(NotificationCenter.default.publisher(for: InstantAlerts.walletSyncNeeded)) { _ in Task { await syncWalletAlerts() } }
        .onChange(of: wallet.address) { _, address in
            live.clear();node.resetWallet();PhoneWidgetData.clearBalance()
            if !wallet.locked { Task { try? await LastBalanceStore.shared.setCurrent(AddressValidator.valid(address) ? address : nil) } }
            if AddressValidator.valid(address) {
                Task {
                    let snapshot=try? await LastBalanceStore.shared.load(for:address)
                    guard wallet.address==address,!wallet.locked else{return}
                    node.restoreLastBalance(snapshot,owner:address)
                }
            }
        }
        .onChange(of: wallet.locked) { _, locked in if !locked { let owner = wallet.address; Task { try? await LastBalanceStore.shared.setCurrent(AddressValidator.valid(owner) ? owner : nil) } } }
        .onChange(of: wallet.locked) { _, locked in if locked { Task { await AssetMedia.shared.cancelLoads() }; websiteDisplay.expanded = false; live.clear(); node.pauseUnlessChainCheck(); setupMode = nil; settings = false; watchEntry = false; resumeTab = selectedTab; resumeAt = Date().timeIntervalSince1970; selectedTab = 0; visitedTabs=[0] }
            else if resumeTab > 0, resumeTab <= TabLayout.all(rawTabs,rawExtra).count, Date().timeIntervalSince1970 - resumeAt < Self.resumeWindow, pendingPayLink == nil, giftLink == nil { selectedTab = resumeTab; visitedTabs.insert(resumeTab) } }
    }
    /// Saves Bluetooth messages addressed to this wallet as soon as they arrive, which also
    /// posts the private-message notification. Without a chat profile nothing is imported.
    private func importNearbyMessages() async {
        guard let root=wallet.accounts.first(where:{$0.index==0})?.address,
              let invitation=try? await MessagingProfileStore.shared.invitation(for:root),
              let own=try? await ConnectedContact.inspect(invitation),own.address==root else {return}
        try? await MessageArchive.shared.importNearby(nearby.packets,identity:own.id)
    }
    /// Opens the iPhone Send review for a payment handed off from the Apple Watch.
    private func openWatchHandoff() {
        guard !wallet.locked, let pending=WatchBridge.pendingHandoff, AddressValidator.valid(pending.address) else {return}
        WatchBridge.pendingHandoff=nil
        watchHandoff=WatchHandoffRequest(address:pending.address,amount:pending.amount)
    }
    /// Apple Watch hand-off and nearby-message import, kept apart from the main chain
    /// so the compiler type-checks each part quickly.
    private var rootIntegrations: some View {
        rootLifecycle
        .sheet(item:$watchHandoff) { request in
            NavigationStack {SendView(initialRecipient:request.address,initialAmount:request.amount,fixedAmount:request.fixedAmount).sheetDone()}
        }
        .onReceive(NotificationCenter.default.publisher(for:WatchBridge.handoffOpened)) {_ in openWatchHandoff()}
        .onReceive(NotificationCenter.default.publisher(for:NearbyTransport.packetArrived)) {_ in Task {await importNearbyMessages()}}
        // Owner's test on 58 (5 Dec): a packet that arrived while the wallet was locked was never shown. Import again on
        // unlock, on coming to the front, and every 30 s while Nearby is on (importing the same packet twice is harmless).
        .onChange(of:wallet.locked) {_,locked in if !locked && nearby.enabled {Task {await importNearbyMessages()}}}
        .onChange(of:scenePhase) {_,phase in if phase == .active && !wallet.locked && nearby.enabled {Task {await importNearbyMessages()}}}
        .onReceive(Timer.publish(every:30,on:.main,in:.common).autoconnect()) {_ in if !wallet.locked && nearby.enabled && !nearby.packets.isEmpty {Task {await importNearbyMessages()}}}
        .onChange(of:wallet.locked) {_,locked in if !locked {openWatchHandoff(); if let link=pendingPayLink {pendingPayLink=nil;watchHandoff=link}}}
    }
    /// A tapped mining alert opens Mining: its tab when it's in the tab bar, otherwise a sheet (after unlock).
    private func openMiningFromAlert() {
        MiningAlerts.pendingOpen = true
        guard !wallet.locked else { return }
        MiningAlerts.pendingOpen = false
        if let slot=TabLayout.all(rawTabs,rawExtra).firstIndex(of:.mining) { selectedTab=slot+1; visitedTabs.insert(slot+1) }
        else { showMiningSheet=true }
    }
    /// Hands a pairing code to the Mining screen: its tab when Mining is in the tab bar, otherwise a sheet.
    private func openMiningPairing(_ code:String) {
        RigPairRequest.shared.code=code
        guard !wallet.locked else { return }   // shown after unlock (see onChange below)
        if let slot=TabLayout.all(rawTabs,rawExtra).firstIndex(of:.mining) { selectedTab=slot+1; visitedTabs.insert(slot+1) }
        else { showMiningSheet=true }
    }
    var body: some View {
        rootIntegrations
        // Build 44 (owner: a gift link opened the gift card page without the card filled in): a gift card link
        // tapped inside this app (chat, a pasted link) opens Claim with the card filled in, instead of going to Safari.
        // Build 44 (owner: "auto offline mode as needed and auto online mode as needed"): with no internet path
        // for 2 seconds, Offline mode turns on by itself (payments are saved and chat goes over Bluetooth); when a
        // connection is back for 1 second it turns off again, but only if it was turned on automatically. A setting
        // the person chose stays as they set it.
        .onReceive(NotificationCenter.default.publisher(for:NetworkReach.reachChanged).receive(on:RunLoop.main)) {_ in autoOffline()}
        .onAppear {autoOffline()}
        .onChange(of: scenePhase) { _, phase in if phase == .active { autoOffline() } }   // also check on return to the app
        .onChange(of:wallet.offlineMode) {_,value in
            if value==autoOfflineTarget {autoOfflineTarget=nil;return}
            UserDefaults.standard.set(false,forKey:Self.offlineAutoKey)   // the person changed it themselves
        }
        .environment(\.openURL, OpenURLAction { url in
            guard GiftCardCodec.parse(url.absoluteString) != nil else { return .systemAction }
            giftLink = url.absoluteString
            return .handled
        })
        .onOpenURL { url in
            // Build 89/287 (A1): a Wallet Link can arrive here as well as through the web-link handoff; open() shows one
            // review even if both deliver it.
            if WalletLinkProtocol.parse(url.absoluteString) != nil { WalletLinkCenter.shared.open(url.absoluteString); return }
            WorldGame.shared.close()
            // Guardian: the "Open in the app" button on the invitation page. It carries nothing and only opens a screen.
            if url.scheme?.lowercased()=="paramo1d",url.host?.lowercased()=="heir" { showHeirInvite=true; return }
            if url.scheme?.lowercased()=="paramo1d",url.host?.lowercased()=="vault" { GuardianOpener.ask(); return }
            // Gift card: paramo1d://claim?v=2&c=… (the website's "Open in the app" button), same fields as the web link.
            if url.scheme?.lowercased()=="paramo1d",url.host?.lowercased()=="claim",let query=url.query,!query.isEmpty {
                let web="https://parano1dworld.com/#Claim?"+query
                if GiftCardCodec.parse(web) != nil { giftLink=web }
                return
            }
            // Payment link: paramo1d://pay?to=<o1 address>&amount=<NOID>. It only fills in Send;
            // the person still reviews and approves, with the usual address checks.
            if let request=PayLink.parse(url) {
                if wallet.locked {pendingPayLink=request} else {watchHandoff=request}
                return
            }
            // Mining pairing link: paramo1d://mining/pair/CODE (or the website QR, below).
            if url.scheme?.lowercased()=="paramo1d",url.host?.lowercased()=="mining",let code=RigPairCode.parse(url.absoluteString) {
                openMiningPairing(code); return
            }
            guard url.scheme?.lowercased()=="paramo1d",url.host?.lowercased()=="contact",
                  let uri=ScannedContactInvitation.parse(url.absoluteString) else{return}
            pendingContactInvitation=uri
            if !wallet.locked {showContactInvitation=true}
        }
        // The rig dashboard's pairing QR (https://parano1dworld.com/mining/pair/CODE or /#Mining/pair/CODE)
        // opens here from the Camera app when the website's app-link file lists this app.
        .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
            if let url=activity.webpageURL,WalletLinkProtocol.parse(url.absoluteString) != nil { WalletLinkCenter.shared.open(url.absoluteString) }
            else if let url=activity.webpageURL,GiftCardCodec.parse(url.absoluteString) != nil { WorldGame.shared.close(); giftLink=url.absoluteString }
            else if let url=activity.webpageURL,let code=RigPairCode.parse(url.absoluteString) { WorldGame.shared.close(); openMiningPairing(code) }
            else if let url=activity.webpageURL,let request=NameLink.parse(url) { WorldGame.shared.close(); if wallet.locked {pendingPayLink=request} else {watchHandoff=request} }
            else if let url=activity.webpageURL { UIApplication.shared.open(url) }
        }
        .onChange(of:wallet.locked) {_,locked in if !locked,let code=RigPairRequest.shared.code {openMiningPairing(code)}}
        .onChange(of:wallet.locked) {_,locked in if !locked && MiningAlerts.pendingOpen {openMiningFromAlert()}}
        .onReceive(NotificationCenter.default.publisher(for:MiningAlerts.opened)) {_ in openMiningFromAlert()}
        .onChange(of:wallet.locked) {_,locked in if locked {showMiningSheet=false}}
        .sheet(isPresented:$showMiningSheet) {
            NavigationStack {MiningView(standalone: true).toolbar{ToolbarItem(placement:.cancellationAction){Button("Done"){showMiningSheet=false}}}}
        }
        .onReceive(NotificationCenter.default.publisher(for:WalletRelayLifecycle.notificationOpened)) {_ in Task {await openNotifiedConversation()}}
        .onChange(of:wallet.locked) {_,locked in if !locked && !pendingContactInvitation.isEmpty {showContactInvitation=true}}
        .onChange(of:wallet.locked) {_,locked in if !locked {Task {await openNotifiedConversation()}}}
        .sheet(isPresented:$showContactInvitation,onDismiss:{pendingContactInvitation=""}) {
            NavigationStack {MessagingView(initialInvitation:pendingContactInvitation).sheetDone()}
        }
        .sheet(isPresented:$showNotificationConversation,onDismiss:{notificationConversation=""}) {
            NavigationStack {MessagingView(initialInvitation:notificationConversation).sheetDone()}
        }
        .onChange(of: wallet.localWallet?.recoveryVerified) { _, verified in if verified == true { storedWallet = true } }
        .task { storedWallet = await WalletVault.shared.hasRecordedIdentity; if (storedWallet || !wallet.address.isEmpty) && !coldSigner {WalletRelayLifecycle.enrollWallet()}; if coldSigner { UserDefaults.standard.set(false, forKey: Self.offlineAutoKey); wallet.offlineMode = true }; await wallet.loadAppCode(); identityLoaded = true; await openNotifiedConversation() }
        .fullScreenCover(item: $setupMode) { mode in NavigationStack { WalletSetupView(mode: mode) }.interactiveDismissDisabled(wallet.localWallet?.recoveryVerified == false) }
        .background(WindowActivityObserver { wallet.touch() }.frame(width: 0, height: 0))
        .sheet(isPresented: $settings) { SettingsView() }
        .modifier(GuardianOpener {
            guard let slot=TabLayout.all(rawTabs,rawExtra).firstIndex(of:.vault) else { return false }
            selectedTab=slot+1; visitedTabs.insert(slot+1); return true
        })
        .sheet(isPresented: $showHeirInvite) { NavigationStack { GuardianInvitedView().sheetDone() } }
        .sheet(isPresented: $watchEntry) { NavigationStack { WatchAddressEntryView() } }
        .alert("Unable to open wallet", isPresented: $showOnboardingError) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(wallet.notice ?? "Check device authentication and try again.")
        }
        .modifier(WalletLinkRootModifier())
        .modifier(SiteConnectionPromptModifier())
        .environmentObject(websiteDisplay)
    }
}
struct WatchAddressEntryView: View {
    @AppStorage(DisplayStyle.storageKey) private var appDisplayStyle="system"
    @EnvironmentObject private var wallet: WalletState
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var error: String?
    var body: some View {
        Form {
            Section {
                TextField("o1…", text: $address)
                    .font(.body.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textContentType(.none)
                    .accessibilityIdentifier("watch.address")
                PasteButton(payloadType: String.self) { values in
                    Task { @MainActor in
                        if let pasted = values.first { address = AddressValidator.cleaned(pasted); error = nil }
                    }
                }
                .labelStyle(.titleAndIcon).buttonBorderShape(.capsule)
                if let error { Text(L10n.t(error)).font(Theme.footnote).foregroundStyle(.orange) }
            } header: { Text("Public Parano1d address") }
            footer: { Text("Follow an address without its key. Watch-only can't send.") }.themedRow()
            Section {
                Button("Start watching") {
                    do { try wallet.saveAddress(address); dismiss() }
                    catch { self.error = error.localizedDescription }
                }.disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }.themedRow()
        }
        .navigationTitle("Watch an address")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Close") { dismiss() } } }
    }
}
struct WalletWelcome: View {
    @AppStorage(DisplayStyle.storageKey) private var appDisplayStyle="system"
    @EnvironmentObject private var wallet: WalletState
    @State private var moving = false
    @State private var resetRequested = false
    @State private var discardRequested = false
    let create: () -> Void
    let recover: () -> Void
    let backup: () -> Void
    let watch: () -> Void
    let discard: () -> Void
    private var unfinished: Bool { wallet.localWallet?.recoveryVerified == false }
    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    Brand().padding(.top, 16)
                    Spacer(minLength: 28)
                    Image("BrandWordmark").resizable().scaledToFit()
                        .frame(width:min(geometry.size.width - 44,310),height:230)
                        .frame(maxWidth:.infinity)
                        .accessibilityLabel("Parano1d World")
                    VStack(spacing: 14) {
                        Text(unfinished ? "Make it yours.\nKeep it safe." : wallet.recoveryRequired ? "Welcome back.\nRecover your wallet." : "Your world.\nYour wallet.")
                            .font(Theme.editorial(43)).fixedSize(horizontal: false, vertical: true)
                        Text(unfinished ? "Save and verify your master key to finish setting up your wallet." : "Create a wallet or restore one. Your key stays on this phone.")
                            .font(.system(size: 15)).foregroundStyle(Theme.secondary).lineSpacing(5)
                    }.multilineTextAlignment(.center).frame(maxWidth: .infinity)
                    Spacer(minLength: 16)
                    VStack(spacing: 12) {
                        if unfinished {
                            Button("Finish recovery backup", action: backup).buttonStyle(MintButtonStyle())
                            Button("Import an existing wallet", action: recover)
                                .font(.system(size: 15, weight: .medium)).frame(maxWidth: .infinity).padding(.vertical, 15)
                                .foregroundStyle(Theme.text).background(Theme.panel, in: Capsule()).overlay(Capsule().stroke(Theme.line))
                            Text("This unfinished wallet stays saved if you import another key.")
                                .font(Theme.caption).foregroundStyle(Theme.secondary)
                            Button("Start a different new wallet") { discardRequested = true }
                                .font(Theme.footnote).foregroundStyle(.orange).frame(minHeight: 44)
                        } else {
                            if !wallet.recoveryRequired { Button("Create a new wallet", action: create).buttonStyle(MintButtonStyle()) }
                            Button("Import an existing wallet", action: recover)
                                .font(.system(size: 15, weight: .medium)).frame(maxWidth: .infinity).padding(.vertical, 15)
                                .foregroundStyle(Theme.text).background(Theme.panel, in: Capsule()).overlay(Capsule().stroke(Theme.line))
                            Button("Move from my other device") { moving = true }
                                .font(.system(size: 15, weight: .medium)).frame(maxWidth: .infinity).padding(.vertical, 15)
                                .foregroundStyle(Theme.text).background(Theme.panel, in: Capsule()).overlay(Capsule().stroke(Theme.line))
                            if !wallet.recoveryRequired { Button("Watch an address", action: watch).font(Theme.footnote).foregroundStyle(Theme.secondary).frame(minHeight: 44) }
                        }
                        if wallet.recoveryRequired {
                            Button("Start over on this device") { resetRequested = true }
                                .font(Theme.footnote).foregroundStyle(.orange).frame(minHeight: 44)
                        }
                        if let notice = wallet.notice { Text(L10n.t(notice)).font(Theme.caption).foregroundStyle(.orange) }
                        Text("Never share your master key. We cannot restore it for you.").font(.system(size: 11)).foregroundStyle(Theme.secondary).multilineTextAlignment(.center).frame(maxWidth: .infinity)
                    }.disabled(wallet.authenticating)
                }.padding(.horizontal, 28).padding(.bottom, 20).frame(minHeight: geometry.size.height)
            }.background(AmbientBackground()).foregroundStyle(Theme.text)
        }.sheet(isPresented: $moving) {
            NavigationStack {
                MoveHubView(newDevice: true)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { moving = false } } }
            }.environmentObject(wallet)
        }
        .confirmationDialog("Reset missing wallet record?", isPresented: $resetRequested, titleVisibility: .visible) {
            Button("Clear missing device record", role: .destructive) { Task { await wallet.resetMissingIdentity() } }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Only use this if the original wallet key is unavailable and you intend to set up a different wallet. This cannot recover the previous wallet or its funds. Any saved wallet or pending payment blocks reset.")
        }
        .confirmationDialog("Start over with a new wallet?", isPresented: $discardRequested, titleVisibility: .visible) {
            Button("Remove local wallet", role: .destructive, action: discard)
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("This deletes the local key and address for this unfinished wallet. It does not move funds or remove any backup. Continue setup if this wallet has received assets or you want to keep it.")
        }
    }
}
struct WalletHome: View {
    @AppStorage(DisplayStyle.storageKey) private var appDisplayStyle="system"
    @EnvironmentObject private var wallet: WalletState
    @EnvironmentObject private var live: LiveData
    @EnvironmentObject private var quotes: PriceFeed
    @EnvironmentObject private var node:DeviceNode
    @Environment(\.dynamicTypeSize) private var textSize
    private var selectedWalletName: String {
        guard let local = wallet.localWallet else { return "Watch-only address" }
        return local.profiles.first(where: { $0.address == local.selectedRoot })?.name ?? "Wallet"
    }
    private var verifiedBalance:String? {node.balance(for:wallet.address)}
    private var unverifiedEstimate:String? {
        guard !node.enabled,!wallet.offlineMode,live.error==nil,
              let updated=live.updated,Date().timeIntervalSince(updated)>=0,
              Date().timeIntervalSince(updated)<30 else{return nil}
        return live.balance
    }
    /// a balance this phone verified in the last five minutes reads as verified while the next check runs.
    private var freshSaved:LastBalanceSnapshot? {verifiedBalance == nil ? node.freshSavedBalance(for:wallet.address) : nil}
    private var savedBalance:String? {
        guard let saved=node.lastBalance,saved.valid(for:wallet.address) else{return nil}
        return Amounts.format(saved.micronoid)
    }
    /// Public-explorer balance shown only until this device has a verified or saved balance.
    /// It is labelled as an estimate; sending still waits for the device node's verified State.
    /// Never used in Parano1d mode (peers only) or with the App VPN on: asking the explorer
    /// would break those promises, so they keep "Waiting for verification" instead.
    @State private var explorerEstimate:(address:String,value:String,at:Date)?
    @AppStorage("protection.appVPN.enabled.v1") private var appVPNOn = false
    private var estimateAllowed:Bool {!wallet.offlineMode && !wallet.locked && !homeParanoidLook && !appVPNOn}
    private var networkEstimate:String? {
        guard verifiedBalance==nil,savedBalance==nil,unverifiedEstimate==nil,estimateAllowed,
              let estimate=explorerEstimate,estimate.address==wallet.address,
              Date().timeIntervalSince(estimate.at)>=0,Date().timeIntervalSince(estimate.at)<600 else{return nil}
        return estimate.value
    }
    private func loadExplorerEstimate() async {
        let address=wallet.address
        guard verifiedBalance==nil,savedBalance==nil,estimateAllowed,AddressValidator.valid(address) else{return}
        if let estimate=explorerEstimate,estimate.address==address,Date().timeIntervalSince(estimate.at)<60 {return}
        guard let result=try? await ExplorerClient.shared.address(address),
              let raw=result["balance_micronoid"] as? String,let value=Amounts.format(raw),
              wallet.address==address,estimateAllowed else{return}
        explorerEstimate=(address,value,Date())
    }
    private var displayedBalance:String? {verifiedBalance ?? savedBalance ?? unverifiedEstimate ?? networkEstimate}
    /// Build 54 (owner: "if I had 6.213 and send 2 my balance should be 4.213"): the big number is the balance after
    /// the payments still sending (amount + fee). If one fails, its coins were never spent and the number goes back up.
    private var shownBalance:String? {
        guard pendingReserved > 0,let shown=displayedBalance,let raw=Amounts.parse(shown),let total=UInt64(raw),total >= pendingReserved else {return displayedBalance}
        return Amounts.format(String(total - pendingReserved)) ?? displayedBalance
    }
    private var estimateKey:String {"\(wallet.address)|\(verifiedBalance == nil && savedBalance == nil)|\(wallet.offlineMode)|\(wallet.locked)|\(homeParanoidLook)|\(appVPNOn)"}
    private var watchStatus: String {
        if verifiedBalance != nil, let height = node.balanceHeight { return "Verified · block \(height)" }
        if savedBalance != nil, let saved = node.lastBalance { return "Last verified · block \(saved.height)" }
        return "Waiting for verification"
    }
    private var watchSnapshotKey: String { [wallet.address, selectedWalletName, displayedBalance ?? "", watchStatus, String(wallet.hideBalances), String(wallet.locked)].joined(separator: "|") }
    @AppStorage("livePrices") private var livePrices = true
    @AppStorage("externalMedia") private var externalMedia = true
    @AppStorage(DisplayStyle.storageKey) private var homeStyle = "system"
    @AppStorage(ParanoidLook.key) private var homeParanoidLook = false
    @Binding var settings: Bool
    @State private var showReceive = false
    @State private var showMore = false
    @State private var showGallery = false
    @State private var tokenNames: [String: String] = [:]
    @AppStorage("asset.tokenNames.v1") private var rawTokenNames = Data()
    @AppStorage("nft.collectionNames.v1") private var rawCollectionNames = Data()
    @AppStorage("home.tokens.expanded") private var tokensExpanded = true
    @AppStorage("home.nfts.expanded") private var nftsExpanded = true
    @AppStorage("home.nfts.grid") private var homeNFTGrid = false
    @AppStorage("home.nfts.columns") private var homeNFTColumns = 2
    /// Collections folded on Home stay folded after relaunch and wallet switches (owner, 1 Dec).
    @AppStorage("home.nfts.collapsedCollections.v1") private var collapsedCollectionsRaw = ""
    private var collapsedCollections:Set<String> {
        get { Set(collapsedCollectionsRaw.split(separator:",").map(String.init).filter { !$0.isEmpty }) }
        nonmutating set { collapsedCollectionsRaw=newValue.sorted().prefix(200).joined(separator:",") }
    }
    /// NFTs a pending token/NFT transaction is using (shown greyed out and locked).
    @State private var pendingNFTKeys:Set<String> = []
    private func loadPendingNFTs() async {
        guard !wallet.locked,let root=wallet.accounts.first(where:{$0.index==0})?.address,
              let result=try? await NativeCore.shared.call(["op":"payment_pending","journal_directory":PaymentStorage.directory(root:root).path]) else {pendingNFTKeys=[];return}
        pendingNFTKeys=PendingLedger.pendingNFTs(result,owner:wallet.address)
        // Build 41 (owner's screenshots: a payment with 18 of 18 confirmations still showed as Pending, came off
        // Available, and showed as Confirming too): both rows now come from one pass over the same data, and only the
        // newest load may write them (an older, slower load could overwrite a newer one). A payment is Pending until its
        // block is inside the shown balance, then Confirming until this phone's verified chain is 18 blocks past it,
        // then on neither row. Display only: its reservation is still released by the receipt or expiry check.
        let height = verifiedBalance != nil ? node.balanceHeight : (freshSaved?.height ?? node.lastBalance?.height)
        pendingLoad += 1
        let turn = pendingLoad
        func show(_ confirmed:[String:UInt64]) {
            let mine=PendingLedger.outstanding(result,owner:wallet.address,balanceHeight:height,confirmed:confirmed)
            pendingCount=mine.count
            pendingReserved=PendingLedger.total(mine)
            pendingItems=mine.map { HomePendingItem(entry:$0,mined:nil) }
            let inBalance=PendingLedger.unresolved(result,owner:wallet.address).compactMap { $0["txid"] as? String }
                .filter { id in confirmed[id].map { mined in height.map { mined <= $0 } ?? false } ?? false }
            let notFinal=inBalance.filter { (PendingLedger.confirmations(mined:confirmed[$0],verifiedHeight:node.verifiedHeight) ?? 0) < PendingLedger.finalityBlocks }
            confirmingCount=notFinal.count
            confirmingMined=notFinal.compactMap { confirmed[$0] }.max()
            let byID=Dictionary(PendingLedger.unresolved(result,owner:wallet.address).compactMap { entry in (entry["txid"] as? String).map { ($0,entry) } }) { first, _ in first }
            confirmingItems=notFinal.compactMap { id in byID[id].map { HomePendingItem(entry:$0,mined:confirmed[id]) } }.sorted { ($0.mined ?? 0) > ($1.mined ?? 0) }
        }
        // Shown at once from this phone's own ledger (nothing blanks on reopening), then refined when our
        // node's index says which payments are already inside the shown balance.
        let saved=PendingLedger.savedConfirmedHeights()
        show(saved)
        if let spendable=node.spendableNow(owner:wallet.address,excluding:PendingLedger.inputSlots(PendingLedger.unresolved(result,owner:wallet.address))) {
            availableNow=spendable;availableOwner=wallet.address
        }
        let found = await PendingLedger.confirmedHeights(result,owner:wallet.address)
        guard turn == pendingLoad,!wallet.locked else {return}
        let confirmed=saved.merging(found) { _, newer in newer }
        show(confirmed)
        guard !confirmed.isEmpty else {return}
        // Receipts: a payment our node shows in a block already inside this phone's verified balance is labelled
        // so, instead of "settlement not verified" for hours (its receipt may be past what nodes keep).
        if let height {
            for (id,mined) in confirmed where mined <= height {
                try? await LocalPaymentHistory.shared.verifiedStatus(root:root,id:id,status:"In block \(mined) · inside your verified balance (block \(height))")
            }
        }
    }
    /// Unsettled NOID payments from this account: shown under the balance so a
    /// sent payment is visible at once, before the next verified block settles it.
    @State private var pendingCount=0
    @State private var pendingReserved:UInt64=0
    /// Payments already in a block (inside the balance) that aren't final yet, and the newest of their blocks.
    @State private var confirmingCount=0
    @State private var pendingLoad=0
    @State private var confirmingMined:UInt64?
    /// Build 43 (owner: "if you expand it shows them separately"): each payment on the Pending and Confirming rows,
    /// shown when the row is tapped open.
    @State private var pendingItems:[HomePendingItem]=[]
    @State private var confirmingItems:[HomePendingItem]=[]
    @State private var showPendingItems=false
    @State private var showConfirmingItems=false
    /// (seen in testing: Home said 19.99 available but Max sent 15): what can be sent right now is the
    /// verified coins no pending payment is using. The rest of a pending payment's coins comes back as change when it
    /// confirms, and is shown on its own line.
    @State private var availableNow:UInt64?
    /// The wallet `availableNow` was worked out for. Build 43 (owner's screenshots: Available jumped from 4.99 to
    /// 65.31 while Syncing): the last known value is kept through a sync instead of falling back to "total minus pending",
    /// which counted the change still locked in a pending payment.
    @State private var availableOwner:String?
    private var knownAvailable:UInt64? { availableOwner == wallet.address ? availableNow : nil }
    private var availableAfterPending:String? {
        guard pendingReserved > 0,let shown=displayedBalance,let raw=Amounts.parse(shown),let total=UInt64(raw) else {return nil}
        let simple=total >= pendingReserved ? total - pendingReserved : 0
        if let known=knownAvailable {return Amounts.format(String(min(known,simple)))}
        return nil
    }
    /// Change that returns when the pending payments confirm (0 when unknown or none).
    private var changeComingBack:UInt64 {
        guard pendingReserved > 0,let availableNow=knownAvailable,let shown=displayedBalance,let raw=Amounts.parse(shown),let total=UInt64(raw),
              total >= pendingReserved else {return 0}
        let simple=total - pendingReserved
        return simple > availableNow ? simple - availableNow : 0
    }
    @ViewBuilder private var confirmingRow: some View {
        let summary: String = (confirmingCount == 1 ? "1 transfer" : "\(confirmingCount) transfers")
            + (PendingLedger.confirmations(mined: confirmingMined, verifiedHeight: node.verifiedHeight).map { " · \($0) of \(PendingLedger.finalityBlocks) confirmations" } ?? "")
        VStack(spacing: 0) {
            Button { withAnimation(.snappy) { showConfirmingItems.toggle() } } label: {
                HStack(alignment: .firstTextBaseline) {
                    Label("Confirming", systemImage: "clock.arrow.circlepath").font(Theme.subheadline.weight(.semibold)).foregroundStyle(.orange)
                    Text(L10n.t(summary)).font(Theme.caption).foregroundStyle(Theme.secondary)
                    Spacer()
                    Image(systemName: "chevron.right").font(Theme.caption2).foregroundStyle(Theme.secondary).rotationEffect(.degrees(showConfirmingItems ? 90 : 0))
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            .accessibilityLabel("Transfers confirming, already inside your balance. " + (showConfirmingItems ? "Hide each transfer." : "Show each transfer."))
            if showConfirmingItems { pendingList(confirmingItems, confirming: true) }
        }
        .padding(.horizontal, 14).padding(.vertical, 10).background(Theme.panel, in: RoundedRectangle(cornerRadius: 14))
    }
    /// One line per payment: what it was, where to, the fee, and how far along it is. Receipts at the end.
    @ViewBuilder private func pendingList(_ items: [HomePendingItem], confirming: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(items) { item in
                Divider().padding(.vertical, 8)
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(wallet.amount(item.title)).font(Theme.subheadline).monospacedDigit().privacySensitive()
                        Text(item.detail).font(Theme.caption2).foregroundStyle(Theme.secondary).lineLimit(1)
                    }
                    Spacer()
                    Text(pendingStatus(item, confirming: confirming)).font(Theme.caption).foregroundStyle(.orange).monospacedDigit()
                }.accessibilityElement(children: .combine)
            }
            Divider().padding(.vertical, 8)
            NavigationLink { ReceiptLookupView(scope: .all) } label: {
                HStack { Text("Receipts").font(Theme.caption); Spacer(); Image(systemName: "chevron.right").font(Theme.caption2) }.foregroundStyle(Theme.mint)
            }.buttonStyle(.plain)
        }
    }
    private func pendingStatus(_ item: HomePendingItem, confirming: Bool) -> String {
        if let count = PendingLedger.confirmations(mined: item.mined, verifiedHeight: node.verifiedHeight) {
            return "\(count) of \(PendingLedger.finalityBlocks)"
        }
        return confirming ? "In a block" : "Sending"
    }
    private var collectionNames:[String:String] {(try? JSONDecoder().decode([String:String].self,from:rawCollectionNames)) ?? [:]}
    @AppStorage(HiddenAssets.storageKey) private var rawHidden=Data()

    /// Build 59: touch and hold to hide (Settings › Hidden assets shows them again).
    private func hideNFTMenu(_ item:NativeItem)->some View {
        let label:String=collectionName(item.collection)+" #"+item.text("serial")
        return hideMenu(key:HiddenAssets.nftKey(item),label:label,title:"Hide NFT")
    }
    private func hideTokenMenu(_ item:NativeItem)->some View {
        let label:String=tokenNames[item.asset] ?? (String(item.asset.prefix(12))+"…")
        return hideMenu(key:HiddenAssets.tokenKey(item.asset),label:label,title:"Hide token")
    }
    @ViewBuilder private func hideMenu(key:String,label:String,title:String)->some View {
        Button {rawHidden=HiddenAssets.encode(HiddenAssets.adding(HiddenAssets.decode(rawHidden),key:key,label:label))} label:{Label(L10n.t(title),systemImage:"eye.slash")}
    }
    /// Held NFTs plus this wallet's own listed NFTs (view-only, badged "Listed").
    private var ownedNFTs:[NativeItem] {
        var result:[String:NativeItem]=[:]
        for item in live.holdings where item.type == "nft" && item.text("owner") == wallet.address && !item.collection.isEmpty {result[item.nftDisplayID]=item}
        for item in live.listings where item.isListed(by:wallet.address) && !item.collection.isEmpty {result[item.nftDisplayID]=item}
        let hidden=HiddenAssets.decode(rawHidden)
        return result.values.filter {!HiddenAssets.hides(hidden,$0)}
    }
    private var ownedCollections:[String] {Set(ownedNFTs.map(\.collection)).sorted()}
    private func collectionName(_ id:String)->String {CollectionPresentation.name(id:id,collections:live.collections,names:collectionNames)}
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 24) {
                if wallet.localWallet == nil {
                    Panel {
                        Text("Watch-only address").font(Theme.headline)
                        Text("Add a master key to send from this phone.")
                            .font(Theme.caption).foregroundStyle(Theme.secondary)
                        NavigationLink("Import a wallet") { WalletSetupView(mode: .recover) }
                            .buttonStyle(MintButtonStyle())
                        NavigationLink("Create a new wallet") { WalletSetupView(mode: .create) }
                            .font(Theme.subheadline).foregroundStyle(Theme.mint)
                    }
                }
                if wallet.localWallet?.recoveryVerified == false {
                    Panel {
                        Text("Backup required").font(Theme.headline)
                        Text("Finish checking your master key backup before sending.")
                            .font(Theme.caption).foregroundStyle(Theme.secondary)
                        NavigationLink("Finish recovery backup") { WalletSetupView(mode: .manage) }
                            .buttonStyle(MintButtonStyle())
                    }
                }
                HStack(spacing: 10) {
                    NavigationLink { AccountsView() } label: {
                        HStack(spacing: 5) {
                            PersonalAvatar(root: wallet.accounts.first(where: {$0.index == 0})?.address ?? wallet.address, size: 34)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(selectedWalletName).font(.subheadline.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8).truncationMode(.tail)
                                if wallet.localWallet != nil {
                                    Text(wallet.accounts.first(where: { $0.index == wallet.selectedIndex })?.name ?? "Account 1")
                                        .font(Theme.caption).foregroundStyle(Theme.secondary).lineLimit(1).truncationMode(.tail)
                                }
                            }
                            Image(systemName: "chevron.down").font(Theme.caption2)
                        }
                    }.disabled(wallet.localWallet == nil)
                    Spacer(minLength: 4)
                    NodeStatusBadge()
                }
                if DisplayStyle.read(homeStyle) == .world { worldHero } else if DisplayStyle.read(homeStyle) == .terminal { terminalHero } else if DisplayStyle.read(homeStyle).mono { pixelHero } else {
                if livePrices && !wallet.offlineMode, let price = quotes.currentPrice {
                    Text("NOID $" + String(NSDecimalNumber(decimal: price).stringValue.prefix(7))).font(.system(size: 12, weight: .semibold)).tracking(1.2)
                        .foregroundStyle(Theme.mint).padding(.horizontal, 16).padding(.vertical, 7)
                        .background(Theme.panel, in: Capsule()).overlay(Capsule().strokeBorder(Theme.line, lineWidth: 1))
                        .frame(maxWidth: .infinity).padding(.top, 6).accessibilityLabel("NOID price")
                }
                VStack(spacing: 10) {
                    HStack(spacing: 7) {
                        Text(wallet.localWallet == nil ? "WATCH-ONLY" : verifiedBalance != nil || freshSaved != nil ? (pendingReserved > 0 ? "VERIFIED NOID · AFTER SENDING" : "VERIFIED NOID") : savedBalance != nil ? "LAST VERIFIED NOID" : unverifiedEstimate != nil ? "UNVERIFIED ESTIMATE" : networkEstimate != nil ? "ESTIMATE · VERIFYING" : "BALANCE UNAVAILABLE").font(.system(size: 10, weight: .medium)).tracking(2)
                        Button { wallet.hideBalances.toggle() } label: { Image(systemName: wallet.hideBalances ? "eye.slash" : "eye").font(.system(size: 13)).frame(width: 44, height: 44) }
                            .accessibilityLabel(wallet.hideBalances ? "Show balances" : "Hide balances")
                    }.foregroundStyle(Theme.secondary)
                    Text(wallet.amount(shownBalance ?? "—")).font(Theme.editorial(48)).minimumScaleFactor(0.5).lineLimit(1).privacySensitive()
                    Text(livePrices && !wallet.offlineMode ? wallet.amount(quotes.usd(shownBalance).map { "≈ " + $0 + " USD" } ?? (displayedBalance == nil ? "USD after the balance check" : "USD value unavailable")) : "USD estimate off").font(Theme.subheadline).foregroundStyle(Theme.secondary).privacySensitive()
                    if verifiedBalance != nil,let height=node.balanceHeight {
                        Text("Verified on this phone · block \(height)").font(Theme.caption).foregroundStyle(Theme.secondary)
                        if node.sourceCheck?.agree == false {
                            Text("Nodes disagree on your coins. Only coins this phone verified count.").font(Theme.caption).foregroundStyle(.orange)
                        }
                    } else if savedBalance != nil,let saved=node.lastBalance {
                        Text(freshSaved != nil ? "Verified on this phone · block \(saved.height)" : "Last verified block \(saved.height) · \(saved.verifiedAt.formatted(date:.abbreviated,time:.shortened))").font(Theme.caption).foregroundStyle(Theme.secondary)
                        if node.phase == "Error" {
                            Text("Couldn't check the latest balance. Showing the last saved one.")
                                .font(Theme.caption).foregroundStyle(.orange)
                        }
                    }
                    pendingLine
                    if verifiedBalance != nil || savedBalance != nil {
                    } else if networkEstimate != nil {
                        Text("Explorer estimate while your phone checks. Sending waits for the check.").font(Theme.caption).foregroundStyle(Theme.secondary)
                    } else if node.enabled {
                        Text("Checking your balance…").font(Theme.caption).foregroundStyle(Theme.secondary)
                    } else if GatewayConfiguration.saved != nil {FreshnessView().padding(.top,12)}
                    else {Text(node.error ?? node.phase).font(Theme.caption).foregroundStyle(Theme.secondary)}
                }.frame(maxWidth: .infinity).padding(.top, 10).padding(.bottom, 8)
                HStack(alignment: .top, spacing: 0) {
                    NavigationLink { SendView() } label: { action("Send",icon:"arrow.up.right") }.disabled(wallet.localWallet?.recoveryVerified != true)
                    Button { showReceive = true } label: { action("Receive", icon: "arrow.down") }
                    Button { showGallery = true } label: { action("NFT gallery", icon: "square.stack") }
                    Button { showMore = true } label: { action("More", icon: "ellipsis") }
                }.buttonStyle(.plain)
                }
                if !DisplayStyle.read(homeStyle).mono {
                NavigationLink {ReceiptLookupView(scope:.all)} label: {
                    HStack(spacing:14) {
                        Image(systemName:"checkmark.shield.fill")
                            .font(.system(size:23,weight:.medium))
                            .foregroundStyle(Theme.mint)
                            .frame(width:48,height:48)
                            .background(Theme.soft,in:RoundedRectangle(cornerRadius:16))
                        VStack(alignment:.leading,spacing:3) {
                            Text("Receipts").font(Theme.headline).foregroundStyle(Theme.mint)
                            Text("Saved payments · verify a receipt").font(Theme.caption).foregroundStyle(Theme.secondary)
                        }
                        Spacer(minLength:4)
                        Image(systemName:"arrow.right")
                            .font(Theme.subheadline.weight(.semibold)).foregroundStyle(Color(hex:0x03100A))
                            .frame(width:36,height:36).background(Theme.mint,in:Circle())
                    }.padding(15)
                        .themedCard(22)
                        .themedOutline(22, Theme.mint.opacity(0.45), 1)
                }.buttonStyle(.plain).accessibilityLabel("Receipts and payment verification")
                }
                NavigationLink { WalletSetupView() } label: {
                    HStack(spacing: 10) {
                        Image(systemName: wallet.localWallet == nil ? "eye" : "checkmark.shield")
                        Text(wallet.localWallet == nil ? "Watching a public address" : wallet.localWallet?.recoveryVerified == true ? "Recovery backup verified" : "Recovery backup required").font(.system(size: 12))
                        Spacer(); Image(systemName: "chevron.right").font(Theme.caption2)
                    }.foregroundStyle(Theme.secondary).padding(.vertical, 12)
                }.overlay(alignment: .bottom) { Divider() }
                ActivityView(embedded:true).padding(.vertical, Theme.world ? 24 : 12).padding(.horizontal, Theme.world ? 24 : 0).background { if Theme.world { WorldFrame(kind: .auto) } }
                    .task(id:"\(wallet.address)-\(live.holdings.count)-\(wallet.locked)-\(node.balanceHeight ?? 0)-\(node.lastBalance?.height ?? 0)-\(freshSaved?.height ?? 0)") {await loadPendingNFTs()}
                    .onReceive(NotificationCenter.default.publisher(for:PaymentReconciliation.changed)) {_ in Task {await loadPendingNFTs()}}
                    .onReceive(NotificationCenter.default.publisher(for:LocalPaymentHistory.changed)) {_ in Task {await loadPendingNFTs()}}
                Divider()
                HStack {
                    SectionHeading(title:"Your assets")
                    Spacer()
                    Button {node.synchronize(unlocked:!wallet.locked,offline:wallet.offlineMode,force:true,owner:wallet.address)} label:{Image(systemName:"arrow.clockwise")}
                        .accessibilityLabel("Refresh verified assets")
                        .disabled(wallet.locked || wallet.offlineMode || node.running || !node.enabled)
                }
                if node.running {Text("Updating NFT and token data…").font(Theme.caption).foregroundStyle(Theme.secondary)}
                else if let chain=node.verifiedHeight,let state=node.nativeStateHeight,state < chain {
                    Text("Updating NFTs and tokens · block \(state.formatted()) of \(chain.formatted())")
                        .font(Theme.caption).foregroundStyle(Theme.secondary)
                }
                if node.nativeStateIssue != nil {Text("Updating NFTs and tokens…").font(Theme.caption).foregroundStyle(Theme.secondary)}
                NavigationLink {AssetActionsView()} label: {
                    HStack(spacing:12) {
                        Image("NOIDCoin").resizable().scaledToFit().frame(width:48,height:48)
                        VStack(alignment:.leading,spacing:4) {
                            Text("NOID").font(Theme.editorial(20))
                            Text("Native coin").font(Theme.caption).foregroundStyle(Theme.secondary)
                        }
                        Spacer()
                        VStack(alignment:.trailing,spacing:4) {
                            Text(wallet.amount(shownBalance ?? "—")).monospacedDigit().privacySensitive()
                            if livePrices && !wallet.offlineMode {
                                Text(wallet.amount(quotes.usd(shownBalance) ?? "USD unavailable")).font(Theme.caption).foregroundStyle(Theme.secondary).privacySensitive()
                            }
                        }
                    }.padding(.vertical,10)
                }.buttonStyle(.plain)
                if let saved=live.savedSnapshotDate {
                    Text("Last saved token and NFT inventory · block \(live.savedHoldingsHeight.map { String($0) } ?? "—") · \(saved.formatted(date:.abbreviated,time:.shortened)). Refresh holdings before sending.")
                        .font(Theme.caption).foregroundStyle(Theme.secondary)
                }
                homeTokenSection
                homeNFTSection
                if live.updated == nil && live.savedSnapshotDate == nil {
                    NavigationLink { DeviceNodeView() } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "square.stack.3d.up")
                            Text("Synchronize native token and NFT holdings")
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right")
                        }.font(Theme.caption).foregroundStyle(Theme.secondary).padding(.vertical, 10)
                    }
                } else if let error=live.error {
                    // Build 43 (owner's screenshot): catching up is normal, so it's a quiet grey line, not an orange error.
                    if error == LiveData.stillSyncing {
                        Label("Updating NFTs and tokens. Showing your last saved list.", systemImage: "arrow.triangle.2.circlepath").font(Theme.caption).foregroundStyle(Theme.secondary)
                    } else {
                        Text("Native holdings could not refresh: \(error)").font(Theme.caption).foregroundStyle(.orange)
                    }
                }
            }.id("\(homeStyle)-\(homeParanoidLook)").padding(.horizontal, 22).padding(.bottom, 160).frame(maxWidth: 720).frame(maxWidth: .infinity)
        }.background(AmbientBackground()).foregroundStyle(Theme.text).navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) { Brand() }
            if #available(iOS 26.0, *) {
                ToolbarItem(placement: .topBarLeading) { ParanoidModeButton() }
                    .sharedBackgroundVisibility(.hidden)
                ToolbarItem(placement: .topBarTrailing) { lockButton }
                    .sharedBackgroundVisibility(.hidden)
                ToolbarItem(placement: .topBarTrailing) { settingsButton }
                    .sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(placement: .topBarLeading) { ParanoidModeButton() }
                ToolbarItem(placement: .topBarTrailing) { lockButton }
                ToolbarItem(placement: .topBarTrailing) { settingsButton }
            }
        }
        .refreshable { node.synchronize(unlocked:!wallet.locked,offline:wallet.offlineMode,force:true,owner:wallet.address); let owner=wallet.address, offline=wallet.offlineMode; Task { await live.refreshAndWait(owner: owner, offline: offline) }; try? await Task.sleep(nanoseconds: 400_000_000) }
        .task(id: estimateKey) { await loadExplorerEstimate() }
        .task(id: watchSnapshotKey) {
            guard !wallet.locked, AddressValidator.valid(wallet.address) else { return }
            WatchBridge.shared.publish(address: wallet.address, walletName: selectedWalletName, balance: displayedBalance,
                                     status: watchStatus, hidden: wallet.hideBalances)
        }
        .sheet(isPresented: $showReceive) { ReceiveView() }
        .navigationDestination(isPresented: $showGallery) { CollectionsView() }
        .fullScreenCover(isPresented: $showMore) { NavigationStack { MoreView() } }
        .task(id:"\(externalMedia)-\(live.holdings.map(\.id).joined())") {
            let saved=(try? JSONDecoder().decode([String:String].self,from:rawTokenNames)) ?? [:]
            tokenNames=Dictionary(uniqueKeysWithValues:tokenPositions.compactMap { item in
                saved[item.text("metadata_hash")].map {(item.asset,$0)}
            })
            for (asset,name) in tokenNames {TokenNames.remember(asset:asset,name:name)}
            guard externalMedia && !wallet.offlineMode && !wallet.locked else{return}
            for item in tokenPositions {
                guard !Task.isCancelled else {return}
                if let display=try? await AssetMedia.shared.load(hash:item.text("metadata_hash")), !Task.isCancelled {
                    tokenNames[item.asset]=display.name
                    TokenNames.remember(asset:item.asset,name:display.name)
                    var names=(try? JSONDecoder().decode([String:String].self,from:rawTokenNames)) ?? [:]
                    names[item.text("metadata_hash")]=display.name
                    if names.count<=512,let bytes=try? JSONEncoder().encode(names) {rawTokenNames=bytes}
                }
            }
        }
        // Build 94/292: once the verified holdings change, look for what recent buys actually delivered (TradeReceived).
        // Build 101/298: also on every new verified block, so an exact amount replaces the quote as soon as it is known.
        // Build 105/302: stakes unlock by themselves (one alert), and the fund's payouts are learned for history and alerts.
        .task(id:"staking-\(wallet.address)-\(wallet.locked)-\((node.verifiedHeight ?? 0)/60)") {
            guard !wallet.locked,live.holdingsVerifiedLocally else{return}
            StakingRewards.observeUnlocks(owner:wallet.address,items:live.holdings,tip:node.verifiedHeight)
            if !wallet.offlineMode,live.holdings.contains(where:{$0.asset == SiteStake.oneAsset}) {_ = await StakingRewards.load(owner:wallet.address)}
        }
        // Build 129 (owner, 22 Dec): saved payments and chat receipts are checked on their own as verified blocks
        // advance, so "Waiting to be verified" clears without opening each one.
        .task(id:"receipts-\(wallet.address)-\(wallet.locked)-\(wallet.offlineMode)-\((node.verifiedHeight ?? 0)/20)") {
            guard !wallet.locked,!wallet.offlineMode,node.verifiedHeight != nil,
                  let root=wallet.accounts.first(where:{$0.index==0})?.address else{return}
            try? await Task.sleep(nanoseconds:3_000_000_000)
            guard !Task.isCancelled,!wallet.locked else{return}
            await ReceiptAutoVerify.background(root:root,owner:wallet.address,node:node,wallet:wallet)
        }
        .task(id:"trade-received-\(live.holdingsHash ?? "")-\(wallet.locked)-\(node.verifiedHeight ?? 0)") {
            guard !wallet.locked,!wallet.offlineMode,live.holdingsVerifiedLocally,
                  let root=wallet.accounts.first(where:{$0.index==0})?.address else{return}
            await TradeReceived.check(root:root,owner:wallet.address,items:live.holdings,names:tokenNames,node:node)
        }
        .task(id:"\(externalMedia)-\(live.collections.map { $0.text("metadata_hash") }.joined())") {
            guard externalMedia && !wallet.offlineMode && !wallet.locked else{return}
            for collection in live.collections where collectionNames[collection.text("metadata_hash")] == nil {
                let hash=collection.text("metadata_hash")
                guard !Task.isCancelled else{return}
                if let name=try? await AssetMedia.shared.loadName(hash:hash),!Task.isCancelled {
                    var names=collectionNames;names[hash]=name
                    if names.count<=512,let bytes=try? JSONEncoder().encode(names) {rawCollectionNames=bytes}
                }
            }
        }
    }
    @ViewBuilder private var homeTokenSection:some View {
        if !tokenPositions.isEmpty {
            Button {withAnimation {tokensExpanded.toggle()}} label: {
                HStack {
                    Text("Tokens").font(Theme.headline)
                    Text("\(tokenPositions.count)").font(Theme.caption).foregroundStyle(Theme.secondary)
                    Spacer()
                    Image(systemName:tokensExpanded ? "chevron.down" : "chevron.right").font(Theme.caption)
                }.padding(.top,6).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel(tokensExpanded ? "Collapse tokens" : "Expand tokens")
            if tokensExpanded {
                ForEach(tokenPositions) { item in
                    NavigationLink { AssetActionsView(item:item) } label: {
                        HStack(spacing:12) {
                            AssetRowIcon(item:item,size:48,enabled:externalMedia && !wallet.locked,allowNetwork:!wallet.offlineMode)
                            VStack(alignment:.leading,spacing:4) {
                                Text(tokenNames[item.asset] ?? (String(item.asset.prefix(12)) + "…")).font(Theme.subheadline).lineLimit(1)
                                // Build 103/300 (owner 15 Dec): the price line stays on its side instead of running into the amounts.
                                Text(tokenPrice(item) ?? "Native token").font(Theme.caption).foregroundStyle(Theme.secondary).monospacedDigit()
                                    .lineLimit(1).minimumScaleFactor(0.75).truncationMode(.tail)
                            }.frame(maxWidth:.infinity,alignment:.leading)
                            Spacer(minLength:8)
                            VStack(alignment:.trailing,spacing:4) {
                                Text(wallet.amount(Amounts.format(item.text("units")) ?? "—")).monospacedDigit().privacySensitive()
                                if let locked = Amounts.format(item.text("locked_units")), let until = UInt64(item.text("locked_until")) {
                                    Label(lockedLine(locked, until: until, stakes: Int(item.text("locked_count")) ?? 1), systemImage: "lock.fill").font(Theme.caption2).foregroundStyle(Theme.secondary).privacySensitive()
                                        .lineLimit(1).minimumScaleFactor(0.8)
                                }
                                Text(wallet.amount(tokenUSD(item) ?? (displayedBalance == nil ? "USD after the balance check" : "USD value unavailable"))).font(Theme.caption).foregroundStyle(Theme.secondary).privacySensitive()
                            }
                        }.padding(.vertical,10).overlay(alignment:.top) {Divider()}
                    }.disabled(wallet.localWallet?.recoveryVerified != true)
                    .contextMenu {hideTokenMenu(item)}
                }
            }
        }
    }
    @ViewBuilder private var homeNFTSection:some View {
        if !ownedCollections.isEmpty {
            HStack {
                Button {withAnimation {nftsExpanded.toggle()}} label: {
                    HStack(spacing:7) {
                        Text("NFT collections").font(Theme.headline)
                        Text("\(ownedCollections.count)").font(Theme.caption).foregroundStyle(Theme.secondary)
                        Image(systemName:nftsExpanded ? "chevron.down" : "chevron.right").font(Theme.caption)
                    }.frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel(nftsExpanded ? "Collapse NFT collections" : "Expand NFT collections")
                if nftsExpanded {NFTGridChoice(grid:$homeNFTGrid,columns:$homeNFTColumns)}
            }.padding(.top,6)
            if nftsExpanded {
                ForEach(ownedCollections,id:\.self) { id in
                    let items=ownedNFTs.filter{$0.collection == id}
                    HStack(spacing:12) {
                        Button {withAnimation {
                            if !collapsedCollections.insert(id).inserted {collapsedCollections.remove(id)}
                        }} label: {
                            HStack(spacing:12) {
                                if let cover=items.first {
                                    AssetRowIcon(item:cover,size:48,enabled:externalMedia && !wallet.locked,allowNetwork:!wallet.offlineMode)
                                }
                                VStack(alignment:.leading,spacing:4) {
                                    Text(collectionName(id)).font(Theme.subheadline).lineLimit(1)
                                    Text(items.count == 1 ? "1 NFT" : "\(items.count) NFTs").font(Theme.caption).foregroundStyle(Theme.secondary)
                                }
                                Spacer(minLength:6)
                                if let floor=collectionFloor(id) {
                                    VStack(alignment:.trailing,spacing:2) {
                                        Text("FLOOR").font(.system(size:9,weight:.semibold)).tracking(1.2).foregroundStyle(Theme.secondary)
                                        Text(floor).font(Theme.caption.weight(.semibold)).monospacedDigit().foregroundStyle(Theme.mint)
                                    }.accessibilityElement(children:.combine).accessibilityLabel("Floor price \(floor)")
                                }
                                Spacer(minLength:0)
                                Image(systemName:collapsedCollections.contains(id) ? "chevron.right" : "chevron.down").font(Theme.caption)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityLabel(collapsedCollections.contains(id) ? "Expand \(collectionName(id))" : "Collapse \(collectionName(id))")
                        NavigationLink {CollectionsView(initialCollection:id)} label: {
                            Image(systemName:"arrow.up.right.square").frame(width:44,height:44)
                        }.accessibilityLabel("Open \(collectionName(id)) gallery")
                    }.padding(.vertical,10).overlay(alignment:.top){Divider()}
                    .contextMenu {hideMenu(key:HiddenAssets.collectionKey(id),label:collectionName(id),title:"Hide collection")}
                    if !collapsedCollections.contains(id) {
                        // Organized: NFTs in your wallet first, then the ones you listed, each by number.
                        let sorted=items.sorted {
                            let a=$0.isListed(by:wallet.address),b=$1.isListed(by:wallet.address)
                            return a != b ? !a : (UInt64($0.text("serial")) ?? 0) < (UInt64($1.text("serial")) ?? 0)
                        }
                        if homeNFTGrid && !textSize.isAccessibilitySize {
                            LazyVGrid(columns:Array(repeating:GridItem(.flexible(),spacing:10),count:min(4,max(2,homeNFTColumns))),spacing:10) {
                                ForEach(sorted,id:\.nftDisplayID) {item in homeNFTItem(item,grid:true).contextMenu {hideNFTMenu(item)}}
                            }
                        } else {
                            ForEach(sorted,id:\.nftDisplayID) {item in homeNFTItem(item,grid:false).contextMenu {hideNFTMenu(item)}}
                        }
                    }
                }
            }
        }
    }
    private func homeNFTItem(_ item:NativeItem,grid:Bool)->some View {
        let pending=pendingNFTKeys.contains(item.collection+"#"+item.text("serial"))
        return NavigationLink {NFTDetail(item:item)} label: {
            if grid {
                VStack(alignment:.leading,spacing:6) {
                    AssetThumbnail(item:item,enabled:externalMedia && !wallet.offlineMode && !wallet.locked,showsTitle:false)
                        .modifier(PendingNFTStyle(pending:pending))
                    HStack(spacing:6) {
                        Text("NFT #"+item.text("serial")).font(Theme.caption).lineLimit(1)
                        if item.isListed(by:wallet.address) {Spacer(minLength:0);ListedBadge()}
                    }
                }.frame(maxWidth:.infinity,alignment:.leading).padding(8).themedCard(14)
            } else {
                HStack(spacing:12) {
                    AssetRowIcon(item:item,size:58,enabled:externalMedia && !wallet.locked,allowNetwork:!wallet.offlineMode)
                        .saturation(pending ? 0 : 1).opacity(pending ? 0.5 : 1)
                    VStack(alignment:.leading,spacing:3) {
                        Text("NFT #"+item.text("serial")).font(Theme.subheadline)
                        if pending { Label("Pending transfer · locked",systemImage:"lock.fill").font(Theme.caption).foregroundStyle(.orange) }
                    }
                    Spacer()
                    if item.isListed(by:wallet.address) {ListedBadge()}
                }.padding(.leading,18).padding(.vertical,5)
            }
        }
    }
    /// "12.5 locked until block 652,433 (about 3 Mar)": 30 s a block from the verified tip.
    private func lockedLine(_ amount: String, until: UInt64, stakes: Int = 1) -> String {
        let block = until.formatted(.number)
        guard let tip = node.verifiedHeight, until > tip else { return L10n.f("%@ locked until block %@", wallet.amount(amount), block) }
        // Build 103/300: short enough for one line ("230 locked · unlocks ~Dec 21"); the block is on the token's page.
        let date = Date().addingTimeInterval(Double(min(until - tip, 10_000_000)) * 30).formatted(.dateTime.month(.abbreviated).day())
        if stakes > 1 { return L10n.f("%@ locked in %@ stakes · next ~%@", wallet.amount(amount), String(stakes), date) }
        return L10n.f("%@ locked · unlocks ~%@", wallet.amount(amount), date)
    }
    private var tokenPositions: [NativeItem] {
        let hidden = HiddenAssets.decode(rawHidden)
        let groups = Dictionary(grouping: live.holdings.filter { $0.type == "token" && $0.text("owner") == wallet.address && !HiddenAssets.hides(hidden, $0) }, by: \.asset)
        return groups.keys.sorted().compactMap { asset in
            guard let entries = groups[asset], let first = entries.first else { return nil }
            var units: UInt64 = 0, locked: UInt64 = 0, until: UInt64 = 0, unlocks = Set<UInt64>()
            // Build 89/287 (staking): an output whose unlock block is past the verified tip is locked. It counts in the
            // total but can't be sent (the planner already skips it); Home says how much and until which block.
            let tip = node.verifiedHeight
            for entry in entries {
                guard let value = UInt64(entry.text("units")) else { return nil }
                let (sum, overflow) = units.addingReportingOverflow(value)
                guard !overflow else { return nil }; units = sum
                if let tip, let unlock = UInt64(entry.text("unlock_height")), unlock > tip &+ 1 {
                    let (l, o) = locked.addingReportingOverflow(value); if !o { locked = l }
                    // Build 104/301 (owner 15 Dec: "how would this be handled with 7-day and 90-day stakes mixed"): Home
                    // names the NEXT unlock and how many stakes; each one is on the token's page.
                    until = until == 0 ? unlock : min(until, unlock); unlocks.insert(unlock)
                }
            }
            var fields = first.fields; fields["units"] = String(units)
            if locked > 0 { fields["locked_units"] = String(locked); fields["locked_until"] = String(until); fields["locked_count"] = String(unlocks.count) }
            return NativeItem(fields: fields)
        }
    }
    /// Price of one token in NOID (and USD when prices are on), from the verified on-chain pool.
    private func tokenPrice(_ item: NativeItem) -> String? {
        guard let market = live.market(for: item.asset), let price = market.price else { return nil }
        let noid = price.formatted(.number.precision(.significantDigits(1...4)))
        if livePrices, !wallet.offlineMode, let usd = quotes.currentPrice,
           let each = PriceFeed.currency(Decimal(price) * usd) { return "\(noid) NOID · \(each)" }
        return "\(noid) NOID each"
    }
    /// Lowest current ask among verified listings in this collection.
    private func collectionFloor(_ id: String) -> String? {
        CollectionPresentation.floor(id, listings: live.listings)
    }
    private func tokenUSD(_ item: NativeItem) -> String? {
        guard livePrices, !wallet.offlineMode, let usd = quotes.currentPrice,
              let market = live.market(for: item.asset),
              let units = Decimal(string: item.text("units")), let numerator = Decimal(string: market.text("price_numerator")),
              let denominator = Decimal(string: market.text("price_denominator")), denominator > 0 else { return nil }
        return PriceFeed.currency(units / 1_000_000 * numerator / denominator * usd)
    }
    private var settingsButton: some View {
        Button { settings = true } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(Theme.text)
                .frame(width: 36, height: 36)
                .background(LinearGradient(colors: [Theme.soft, Theme.panel], startPoint: .topLeading, endPoint: .bottomTrailing), in: Circle())
                .overlay(Circle().stroke(Theme.line, lineWidth: 0.7))
                .contentShape(Circle())
        }.buttonStyle(.plain).accessibilityLabel("Settings")
    }
    private var lockButton: some View {
        Button { wallet.lock() } label: {
            Image(systemName: "lock.fill")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(Theme.text)
                .frame(width: 36, height: 36)
                .background(LinearGradient(colors: [Theme.soft, Theme.panel], startPoint: .topLeading, endPoint: .bottomTrailing), in: Circle())
                .overlay(Circle().stroke(Theme.line, lineWidth: 0.7))
                .contentShape(Circle())
        }.buttonStyle(.plain).accessibilityLabel("Lock wallet now")
    }
    /// Home in the pixel looks (Cyber and Parano1d World, docs/DESIGN-SPEC.md): corner brackets around the hero,
    /// the glowing pixel "1" emblem, the balance in Departure Mono, a status line, then chamfered buttons
    /// (Send is the accent-filled primary).
    /// "Available" and "Pending" as two separate rows under the balance, in every Home style.
    /// Build 45 (owner: "make sure all appearances have same data"): the notes the standard look shows under the
    /// balance, for the other looks (their own status line already shows the block).
    @ViewBuilder private var balanceNotes: some View {
        if verifiedBalance != nil, node.sourceCheck?.agree == false {
            Text("Nodes disagree on your coins. Only coins this phone verified count.").font(Theme.caption).foregroundStyle(.orange)
        } else if verifiedBalance == nil, savedBalance == nil {
            if networkEstimate != nil {
                Text("Explorer estimate while your phone checks. Sending waits for the check.").font(Theme.caption).foregroundStyle(Theme.secondary)
            } else if node.enabled {
                Text("Checking your balance…").font(Theme.caption).foregroundStyle(Theme.secondary)
            }
        }
    }
    /// The note under Pending (build 54): the big number above already counts what is sending; the rest of the coin
    /// that payment uses comes back as change when it confirms.
    private var afterConfirmLine: String {
        wallet.amount((Amounts.format(String(changeComingBack)) ?? "—") + " NOID") + " comes back as change when it confirms. The balance above already counts what you're sending."
    }
    @ViewBuilder private var pendingLine: some View {
        if pendingReserved > 0 {
            VStack(spacing: 8) {
                HStack {
                    Label("Available", systemImage: "checkmark.circle").font(Theme.subheadline.weight(.semibold))
                    Spacer()
                    Text(availableAfterPending.map { wallet.amount($0 + " NOID") } ?? "Checking…").font(Theme.subheadline.weight(.semibold)).monospacedDigit().privacySensitive()
                }
                .padding(.horizontal, 14).padding(.vertical, 10).background(Theme.panel, in: RoundedRectangle(cornerRadius: 14))
                .accessibilityElement(children: .combine)
                VStack(spacing: 0) {
                Button { withAnimation(.snappy) { showPendingItems.toggle() } } label: {
                    HStack(alignment: .firstTextBaseline) {
                        Label("Pending", systemImage: "clock.arrow.circlepath").font(Theme.subheadline.weight(.semibold)).foregroundStyle(.orange)
                        Text(pendingCount == 1 ? "1 transfer sending" : "\(pendingCount) transfers sending").font(Theme.caption).foregroundStyle(Theme.secondary)
                        Spacer()
                        Text(wallet.amount("−" + (Amounts.format(String(pendingReserved)) ?? "—") + " NOID")).font(Theme.subheadline).monospacedDigit().foregroundStyle(.orange).privacySensitive()
                        Image(systemName: "chevron.right").font(Theme.caption2).foregroundStyle(Theme.secondary).rotationEffect(.degrees(showPendingItems ? 90 : 0))
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("Pending transfers, including fees. " + (showPendingItems ? "Hide each transfer." : "Show each transfer."))
                if showPendingItems { pendingList(pendingItems, confirming: false) }
                }
                .padding(.horizontal, 14).padding(.vertical, 10).background(Theme.panel, in: RoundedRectangle(cornerRadius: 14))
                if changeComingBack > 0 {
                    // Build 53 (owner: "send calc inconsistent"): say the number people expect, total minus what's sending.
                    Text(afterConfirmLine).font(Theme.caption2).foregroundStyle(Theme.secondary).multilineTextAlignment(.center).privacySensitive()
                }
                if confirmingCount > 0 { confirmingRow }
                Text("Includes network fees. Released when it confirms.").font(Theme.caption2).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
            }.frame(maxWidth: 380).padding(.top, 4)
        } else if confirmingCount > 0 {
            confirmingRow.frame(maxWidth: 380).padding(.top, 4)
        }
    }
    @ViewBuilder private var pixelHero: some View {
        VStack(spacing: 14) {
            if livePrices && !wallet.offlineMode, let price = quotes.currentPrice {
                Text("NOID $" + String(NSDecimalNumber(decimal: price).stringValue.prefix(7))).font(Theme.pixel(13)).foregroundStyle(Theme.sky)
                    .padding(.horizontal, 16).padding(.vertical, 7).overlay(ChamferShape(cut: 6).stroke(Theme.line, lineWidth: 2)).accessibilityLabel("NOID price")
            }
            VStack(spacing: 12) {
                PixelEmblem().fill(Theme.mint).frame(width: 96, height: 96).shadow(color: Theme.glow, radius: 18).accessibilityHidden(true)
                HStack(spacing: 8) {
                    Text((wallet.localWallet == nil ? "Watch-only balance" : verifiedBalance != nil || freshSaved != nil ? "Verified balance" : savedBalance != nil ? "Last verified balance" : "Balance"))
                        .font(Theme.pixel(12)).foregroundStyle(Theme.mint)
                    Button { wallet.hideBalances.toggle() } label: { Image(systemName: wallet.hideBalances ? "eye.slash" : "eye").font(.system(size: 13)).frame(width: 32, height: 28) }
                        .buttonStyle(.plain).foregroundStyle(Theme.secondary).accessibilityLabel(wallet.hideBalances ? "Show balances" : "Hide balances")
                }
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(wallet.amount(shownBalance ?? "—")).font(Theme.pixel(42, .largeTitle))
                        .foregroundStyle(Theme.text).shadow(color: .white.opacity(0.13), radius: 9)
                        .minimumScaleFactor(0.4).lineLimit(1).privacySensitive()
                    Text("NOID").font(Theme.pixel(16)).foregroundStyle(Theme.mint)
                }
                Text(livePrices && !wallet.offlineMode ? wallet.amount(quotes.usd(shownBalance).map { "≈ " + $0 + " USD" } ?? (displayedBalance == nil ? "USD after the balance check" : "USD value unavailable")) : "USD estimate off").font(Theme.pixel(13)).foregroundStyle(Theme.secondary).lineLimit(1).minimumScaleFactor(0.7).privacySensitive()
                pendingLine
                balanceNotes
                HStack {
                    HStack(spacing: 6) {
                        Rectangle().fill(pixelHealthy ? Theme.mint : .orange).frame(width: 7, height: 7)
                        Text(pixelStatus).font(Theme.pixel(12)).foregroundStyle(pixelHealthy ? Theme.mint : .orange).lineLimit(1).minimumScaleFactor(0.7)
                    }
                    Spacer(minLength: 8)
                    Text(pixelDetail).font(Theme.pixel(12)).foregroundStyle(Theme.secondary).lineLimit(1).minimumScaleFactor(0.7).privacySensitive()
                }
            }.padding(.horizontal, 20).padding(.top, 26).padding(.bottom, 18).frame(maxWidth: .infinity)
                .overlay(alignment: .topLeading) { PixelCorner().stroke(Theme.mint, lineWidth: 4).frame(width: 30, height: 30) }
                .overlay(alignment: .topTrailing) { PixelCorner().stroke(Theme.mint, lineWidth: 4).frame(width: 30, height: 30).scaleEffect(x: -1) }
            if node.phase == "Error", savedBalance != nil {
                Text("Couldn't check the latest balance. Showing the last saved one.").font(Theme.caption).foregroundStyle(.orange)
            }
            HStack(spacing: 10) {
                NavigationLink { SendView() } label: { ThemedLabel("Send", systemImage: "arrow.up.right") }.buttonStyle(MintButtonStyle())
                    .disabled(wallet.localWallet?.recoveryVerified != true)
                Button { showReceive = true } label: { ThemedLabel("Receive", systemImage: "arrow.down.left") }.buttonStyle(PixelOutlineButtonStyle())
            }
            HStack(spacing: 10) {
                Button { showGallery = true } label: { Text("NFTs") }.buttonStyle(PixelOutlineButtonStyle())
                NavigationLink { ReceiptLookupView(scope: .all) } label: { Text("Receipts") }.buttonStyle(PixelOutlineButtonStyle())
                Button { showMore = true } label: { Text("More") }.buttonStyle(PixelOutlineButtonStyle())
            }
            NavigationLink { NetworkStatusView() } label: { Text("Network check") }.buttonStyle(PixelOutlineButtonStyle())
        }
    }
    /// Home in the Parano1d World look: built from the game's own art. A framed command panel with the HQ,
    /// the balance and status, then game-icon tiles for the main actions.
    @ViewBuilder private var worldHero: some View {
        VStack(spacing: 12) {
            if livePrices && !wallet.offlineMode, let price = quotes.currentPrice {
                Text("NOID $" + String(NSDecimalNumber(decimal: price).stringValue.prefix(7))).font(.system(size: 12, weight: .heavy)).tracking(1.2)
                    .foregroundStyle(Theme.text).padding(.horizontal, 22).padding(.vertical, 9).background(WorldFrame(kind: .chip)).accessibilityLabel("NOID price")
            }
            ZStack(alignment: .trailing) {
                if let hq = WorldArt.image("hq", scale: 3) {
                    Image(uiImage: hq).resizable().scaledToFit().frame(width: 150).opacity(0.95).hueRotation(.degrees(ParanoidLook.enabled ? -62 : 0))
                        .shadow(color: Theme.mint.opacity(0.25), radius: 14).padding(.trailing, 18).accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 6) {
                        Text((verifiedBalance != nil || freshSaved != nil ? "Verified balance" : savedBalance != nil ? "Last verified" : "Balance").uppercased())
                            .font(.system(size: 13, weight: .heavy)).tracking(1.5).foregroundStyle(Theme.text).lineLimit(1).fixedSize()
                        Button { wallet.hideBalances.toggle() } label: { Image(systemName: wallet.hideBalances ? "eye.slash" : "eye").font(.system(size: 13)).frame(width: 30, height: 26) }
                            .buttonStyle(.plain).foregroundStyle(Theme.secondary).accessibilityLabel(wallet.hideBalances ? "Show balances" : "Hide balances")
                    }
                    if wallet.localWallet == nil {
                        Text("WATCH-ONLY").font(.system(size: 9, weight: .heavy)).tracking(1.4).foregroundStyle(Theme.mint)
                            .padding(.horizontal, 7).padding(.vertical, 3).overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.mint.opacity(0.6), lineWidth: 1))
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(wallet.amount(shownBalance ?? "—")).font(.system(size: 34, weight: .black)).monospacedDigit()
                            .foregroundStyle(Theme.text).shadow(color: .black, radius: 3).minimumScaleFactor(0.4).lineLimit(1).privacySensitive()
                        Text("NOID").font(.system(size: 14, weight: .heavy)).tracking(2).foregroundStyle(Theme.mint)
                    }
                    Text((livePrices && !wallet.offlineMode ? wallet.amount(quotes.usd(shownBalance).map { "≈ " + $0 + " USD" } ?? (displayedBalance == nil ? "USD after the balance check" : "USD value unavailable")) : "USD estimate off").uppercased()).font(.system(size: 11, weight: .bold)).tracking(1).foregroundStyle(Theme.secondary).lineLimit(1).minimumScaleFactor(0.7).privacySensitive()
                    pendingLine
                    balanceNotes
                    HStack(spacing: 6) {
                        Circle().fill(pixelHealthy ? Theme.mint : .orange).frame(width: 7, height: 7).shadow(color: pixelHealthy ? Theme.mint : .orange, radius: 3)
                        Text(pixelStatus.uppercased()).font(.system(size: 11, weight: .bold)).tracking(1.2).foregroundStyle(pixelHealthy ? Theme.mint : .orange)
                    }
                    Text(pixelDetail.uppercased()).font(.system(size: 10.5, weight: .semibold)).tracking(1).foregroundStyle(Theme.secondary).lineLimit(1).privacySensitive()
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 120)
            }.padding(.horizontal, 26).padding(.vertical, 30).frame(maxWidth: .infinity).frame(minHeight: 190).background(WorldFrame(kind: .panel))
            if node.phase == "Error", savedBalance != nil {
                Text("Couldn't check the latest balance. Showing the last saved one.").font(Theme.caption).foregroundStyle(.orange)
            }
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                NavigationLink { SendView() } label: { worldTile("Send", icon: "send", lit: true) }.disabled(wallet.localWallet?.recoveryVerified != true)
                Button { showReceive = true } label: { worldTile("Receive", icon: "receive") }
                Button { showGallery = true } label: { worldTile("NFTs", icon: "nfts") }
                NavigationLink { ReceiptLookupView(scope: .all) } label: { worldTile("Receipts", icon: "receipts") }
                NavigationLink { NetworkStatusView() } label: { worldTile("Network", icon: "network") }
                Button { showMore = true } label: { worldTile("More", icon: "more") }
            }.buttonStyle(.plain)
        }
    }
    /// Game action tile: a game icon over a capital label, in the game's metal frame; Send is lit lime.
    private func worldTile(_ title: String, icon: String, lit: Bool = false) -> some View {
        VStack(spacing: 4) {
            WorldIcon(tab: icon, size: 54)
            Text(title.uppercased()).font(.system(size: 12, weight: .heavy)).tracking(1.4).foregroundStyle(lit ? Theme.accent2 : Theme.text)
        }.frame(maxWidth: .infinity).frame(height: 112)
            .background(WorldFrame(kind: .panel))
            .overlay { if lit { RoundedRectangle(cornerRadius: 12).stroke(Theme.mint.opacity(0.55), lineWidth: 1.5).padding(10).shadow(color: Theme.mint.opacity(0.5), radius: 6) } }
            .contentShape(Rectangle())
    }
    private var pixelHealthy: Bool { node.error == nil && !wallet.offlineMode }
    private var pixelStatus: String {
        if wallet.offlineMode { return "Offline · saved" }
        if node.running { return "Verifying" }
        if verifiedBalance != nil, node.balanceHeight != nil { return "Verified" }
        return node.error == nil ? node.phase : "Not verified"
    }
    /// Terminal look: one balance card (mono label, large balance, the emblem as a coin), then four tiles.
    @ViewBuilder private var terminalHero: some View {
        VStack(spacing: 12) {
            // Build 44 (owner): the NOID price sits on top, as in the other looks; the USD value stays under the balance.
            if livePrices && !wallet.offlineMode, let price = quotes.currentPrice {
                Text("NOID $" + String(NSDecimalNumber(decimal: price).stringValue.prefix(7))).font(.system(.caption, design: .monospaced).weight(.semibold)).tracking(1.2)
                    .foregroundStyle(Theme.mint).padding(.horizontal, 16).padding(.vertical, 7)
                    .background(Theme.soft, in: Capsule()).overlay(Capsule().stroke(Theme.mint.opacity(0.4), lineWidth: 1))
                    .frame(maxWidth: .infinity).accessibilityLabel("NOID price")
            }
            // The coin sits beside the balance (top right), so the Available/Pending rows below never run under it.
            ZStack(alignment: .topTrailing) {
                Image("Brand").resizable().scaledToFit().frame(width: 80, height: 80)
                    .shadow(color: Theme.mint.opacity(0.45), radius: 18).opacity(0.9)
                    .padding(.trailing, 18).padding(.top, 44).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Text((wallet.localWallet == nil ? "Watch-only balance" : verifiedBalance != nil || freshSaved != nil ? "Verified balance" : savedBalance != nil ? "Last verified balance" : "Balance").uppercased())
                            .font(.system(.caption2, design: .monospaced).weight(.medium)).tracking(1.2).foregroundStyle(Theme.secondary).lineLimit(1).minimumScaleFactor(0.7)
                        Spacer(minLength: 4)
                        Button { wallet.hideBalances.toggle() } label: { Image(systemName: wallet.hideBalances ? "eye.slash" : "eye").font(.system(size: 13)).frame(width: 34, height: 34).background(Theme.soft, in: Circle()) }
                            .buttonStyle(.plain).foregroundStyle(Theme.mint).accessibilityLabel(wallet.hideBalances ? "Show balances" : "Hide balances")
                    }
                    Text(wallet.amount(shownBalance ?? "—")).font(.system(size: 44, weight: .heavy)).monospacedDigit()
                        .foregroundStyle(Theme.text).minimumScaleFactor(0.45).lineLimit(1).padding(.trailing, 92).privacySensitive()
                    Text("NOID · " + (livePrices && !wallet.offlineMode ? wallet.amount(quotes.usd(shownBalance).map { "≈ " + $0 + " USD" } ?? (displayedBalance == nil ? "USD after the balance check" : "USD unavailable")) : "USD estimate off"))
                        .font(.system(.caption, design: .monospaced).weight(.medium)).foregroundStyle(Theme.secondary).lineLimit(1).minimumScaleFactor(0.7).privacySensitive()
                    pendingLine
                    balanceNotes
                    HStack(spacing: 8) {
                        Image(systemName: pixelHealthy ? "checkmark" : "exclamationmark.triangle").font(.system(size: 11, weight: .bold))
                        Text(L10n.t(terminalDetail)).font(.system(.caption2, design: .monospaced).weight(.medium)).lineLimit(1).minimumScaleFactor(0.7).privacySensitive()
                        Spacer(minLength: 4)
                    }.foregroundStyle(pixelHealthy ? Theme.mint : .orange).padding(.top, 12)
                }.padding(18)
            }
            .background(LinearGradient(colors: [Theme.panel, Theme.background], startPoint: .topLeading, endPoint: .bottomTrailing), in: RoundedRectangle(cornerRadius: 20))
            .overlay(RoundedRectangle(cornerRadius: 20).stroke(Theme.line, lineWidth: 1))
            if node.phase == "Error", savedBalance != nil {
                Text("Couldn't check the latest balance. Showing the last saved one.").font(Theme.caption).foregroundStyle(.orange)
            }
            HStack(spacing: 10) {
                NavigationLink { SendView() } label: { terminalTile("Send", icon: "arrow.up.right", lit: true) }.disabled(wallet.localWallet?.recoveryVerified != true)
                Button { showReceive = true } label: { terminalTile("Receive", icon: "arrow.down.left") }
                Button { showGallery = true } label: { terminalTile("NFTs", icon: "square.stack") }
                Button { showMore = true } label: { terminalTile("More", icon: "ellipsis") }
            }.buttonStyle(.plain)
        }
    }
    /// The status under the Terminal balance. The dollar value is already on the line above, so this
    /// row only says how the balance is known.
    private var terminalDetail: String {
        if verifiedBalance != nil, let height = node.balanceHeight { return "Block \(height)" }
        if savedBalance != nil, let saved = node.lastBalance { return "Saved · block \(saved.height)" }
        if wallet.offlineMode { return "Offline · saved" }
        if node.running { return "Verifying" }
        return wallet.localWallet == nil ? "Public address" : "Not yet verified"
    }
    /// Terminal action tile: Send is filled with the accent, the rest are outlined panels.
    private func terminalTile(_ title: String, icon: String, lit: Bool = false) -> some View {
        VStack(spacing: 7) {
            Image(systemName: icon).font(.body.weight(.medium))
            Text(L10n.t(title)).font(.caption.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.75)
        }.foregroundStyle(lit ? Color(hex: 0x05140C) : Theme.text)
            .frame(maxWidth: .infinity).frame(minHeight: 70).padding(.vertical, 6)
            .background(lit ? Theme.mint : Theme.panel, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(lit ? Theme.mint : Theme.line, lineWidth: 1))
            .contentShape(Rectangle())
    }
    private var pixelDetail: String {
        if verifiedBalance != nil, let height = node.balanceHeight { return "Block \(height)" }
        if savedBalance != nil, let saved = node.lastBalance { return "Saved · block \(saved.height)" }
        if livePrices && !wallet.offlineMode, let usd = quotes.usd(shownBalance) { return wallet.amount("≈ " + usd) }
        return wallet.localWallet == nil ? "Public address" : "Not yet verified"
    }
    private func action(_ title: String, icon: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 19, weight: .light)).frame(width: 48, height: 48)
                .background(LinearGradient(colors: [Theme.mint.opacity(0.12), Theme.panel], startPoint: .topLeading, endPoint: .bottomTrailing), in: Circle())
                .overlay(Circle().stroke(Theme.line, lineWidth: 0.7))
            Text(L10n.t(title)).font(.system(size: 11))
        }.foregroundStyle(Theme.text).frame(maxWidth: .infinity).padding(.vertical,8).contentShape(Rectangle())
    }
}
struct PrivacyView: View {
    @AppStorage(DisplayStyle.storageKey) private var appDisplayStyle="system"
    var body: some View {
        ScrollView { VStack(alignment: .leading, spacing: 22) {
            Text("Privacy").font(Theme.editorial(38))
            Panel { Label("Your keys stay on this device", systemImage: "key").font(Theme.headline); Text("Your master key is created and stored on this device, protected by the iOS Keychain and your device passcode or Face ID. It is never sent to us. We cannot recover it, so keep your backup safe.") }
            Panel { Label("No accounts, no analytics", systemImage: "chart.bar.xaxis").font(Theme.headline); Text("There is no sign-up and no tracking or advertising. The app does not collect analytics.") }
            Panel { Label("Public blockchain", systemImage: "eye").font(Theme.headline); Text("NOID transactions are public. Amounts and addresses are visible on the chain to anyone; this app cannot hide on-chain activity.") }
            Panel { Label("Network requests", systemImage: "network").font(Theme.headline); Text("The on-device node talks directly to Parano1d peers, sometimes briefly in the background when iOS allows it. In Fast mode (the default), balance and payment lookups use Parano1d node services, which see your public address and IP address; this phone checks what they return. Parano1d mode uses peers only. Turn on Offline mode in Settings to stop all internet access.") }
            Panel { Label("Mining", systemImage: "cpu").font(Theme.headline); Text("Mining runs on your own computers; this phone never mines. To show status and send Start or Stop, the phone talks to your computers through parano1dworld.com, signed with a key that stays on this phone. Mining alerts check your computers in the background when iOS allows it, at most about every 15 minutes, only if you turn them on. None of this runs in Offline mode.") }
            Panel { Label("Private messages", systemImage: "message").font(Theme.headline); Text("Messages are end-to-end encrypted between connected contacts. If you turn on online delivery, the relay stores encrypted packets and sees sender and recipient identities, not message text. Instant alerts are off unless you turn them on, and never include message text. Nearby relay is off unless you turn it on.") }
            Link(destination: URL(string: "https://parano1dworld.com/privacy")!) { Label("Read the full privacy policy", systemImage: "arrow.up.right") }.font(Theme.headline).foregroundStyle(Theme.mint)
        }.padding(22).frame(maxWidth:720).frame(maxWidth:.infinity) }.background(AmbientBackground()).navigationBarTitleDisplayMode(.inline).toolbar { ToolbarItem(placement: .principal) { Brand() } }
    }
}

/// Payment links from other apps and sites (for example a Parano1d World coin quote):
/// `paramo1d://pay?to=<o1 address>&amount=<NOID>`. Only a valid address and amount are accepted;
/// anything else in the link is ignored. The link never sends by itself.
enum PayLink {
    static func parse(_ url: URL) -> WatchHandoffRequest? {
        guard url.scheme?.lowercased() == "paramo1d", url.host?.lowercased() == "pay",
              url.absoluteString.count <= 300,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let to = items.first(where: { $0.name == "to" })?.value?.trimmingCharacters(in: .whitespaces),
              AddressValidator.valid(to) else { return nil }
        let raw = items.first(where: { $0.name == "amount" })?.value?.trimmingCharacters(in: .whitespaces) ?? ""
        let amount = raw.isEmpty ? "" : (Amounts.parse(raw) != nil && raw.count <= 24 ? raw : "")
        if !raw.isEmpty && amount.isEmpty { return nil }
        return WatchHandoffRequest(address: to, amount: amount)
    }
}
/// Build 123 (names handoff 19 Dec §4): https://parano1dworld.com/@name opens Send with @name filled in, and
/// /@name/pay?amount=…&note=… opens it ready to pay with the amount locked, as in a payment request. The name is
/// still resolved and checked on this phone's own node before anything can be sent; the link only fills in Send.
/// Build 142 (owner 24 Dec: "when one wallet synchronizes they all do"): every wallet kept in step with the open one.
/// The open key's wallets first, then the wallets of this phone's other keys that aren't hidden. Public addresses only.
@MainActor enum SyncedWallets {
    static func list(_ wallet: WalletState) -> [(address: String, name: String)] {
        list(accounts: wallet.accounts, profiles: wallet.localWallet?.profiles ?? [])
    }
    nonisolated static func list(accounts: [WalletAccount], profiles: [WalletProfile]) -> [(address: String, name: String)] {
        var seen = Set<String>(), out: [(address: String, name: String)] = []
        for account in accounts where seen.insert(account.address).inserted { out.append((account.address, account.name)) }
        for profile in profiles where !profile.hidden {
            for account in profile.accounts where seen.insert(account.address).inserted { out.append((account.address, profile.name + " · " + account.name)) }
        }
        return out
    }
    static func key(_ wallet: WalletState) -> String { list(wallet).map { $0.address + "|" + $0.name }.joined(separator: ",") }
}
enum NameLink {
    static func parse(_ url: URL) -> WatchHandoffRequest? {
        guard url.scheme?.lowercased() == "https", ["parano1dworld.com", "www.parano1dworld.com"].contains(url.host?.lowercased() ?? ""),
              url.absoluteString.count <= 300 else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        guard (1...3).contains(parts.count), parts[0].hasPrefix("@"), let name = NameRules.typedName(parts[0]) else { return nil }
        // Website kit 0128 share pictures: /@name/s/<8-char id> opens that name's profile; the id is ignored.
        if parts.count == 3 {
            guard parts[1] == "s", parts[2].count == 8, parts[2].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
            return WatchHandoffRequest(address: "@" + name, amount: "")
        }
        if parts.count == 2 {
            guard parts[1] == "pay" else { return nil }
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let raw = items.first(where: { $0.name == "amount" })?.value?.trimmingCharacters(in: .whitespaces) ?? ""
            guard raw.isEmpty || (Amounts.parse(raw) != nil && raw.count <= 24) else { return nil }
            return WatchHandoffRequest(address: "@" + name, amount: raw, fixedAmount: !raw.isEmpty)
        }
        return WatchHandoffRequest(address: "@" + name, amount: "")
    }
}
/// A payment the Apple Watch couldn't approve alone, opened in the iPhone Send review.
struct WatchHandoffRequest: Identifiable {
    let id = UUID()
    let address: String
    let amount: String
    var fixedAmount = false
}


/// One payment on Home's Pending or Confirming row (display only; built from this phone's own payment ledger).
struct HomePendingItem: Identifiable {
    let id: String
    let title: String
    let detail: String
    let mined: UInt64?
    init(entry: [String: Any], mined: UInt64?) {
        id = entry["txid"] as? String ?? UUID().uuidString
        title = PendingText.title(entry)
        detail = PendingText.detail(entry)
        self.mined = mined
    }
}
