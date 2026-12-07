import SwiftUI
import CFNetwork

/// Privacy levels (owner, 6 Dec: "by default it is set up for most secure and private with easy switch control";
/// "Parano1d stays locked"; "if it recommends a VPN it should link to that setup screen").
///
/// - Private (default for new installs): wallet data comes from blockchain peers and is checked on this phone, so our
///   servers never learn which addresses are yours. Lookups that would name your address or assets are off.
/// - Fast (opt-in): our nodes supply the data and this phone still checks it; quicker, but our nodes see the addresses
///   you look up. Security is the same in every level: keys never leave the phone and every payment is checked here.
/// - Parano1d: the strictest, and locked. Peers only for everything, nothing that names your wallet goes to a server.
/// Private and Fast keep their own switches ("Custom" once one differs); Reset to defaults puts them back.
/// Existing installs keep what they had: Parano1d stays Parano1d, everyone else starts in Fast with their own switches.
enum PrivacyLevel: String, CaseIterable, Identifiable {
    case privateLevel = "private", fast, paranoid
    var id: String { rawValue }
    static let key = "privacy.level.v1"            // "private" or "fast"; Parano1d is NodeEndpoints.paranoid
    static let walletViaNodesKey = "privacy.walletViaNodes.v1"
    static let serverLookupsKey = "privacy.serverLookups.v1"
    static let mediaBeforeParanoidKey = "privacy.mediaBeforeParanoid.v1"

    static var current: PrivacyLevel {
        if NodeEndpoints.paranoid { return .paranoid }
        return UserDefaults.standard.string(forKey: key) == "fast" ? .fast : .privateLevel
    }
    var name: String { switch self { case .privateLevel: return "Private"; case .fast: return "Fast"; case .paranoid: return "Parano1d" } }
    var icon: String { switch self { case .privateLevel: return "eye.slash"; case .fast: return "bolt"; case .paranoid: return "checkmark.shield" } }

    /// The switches each level starts with.
    struct Switches: Equatable { var walletViaNodes, serverLookups, livePrices, externalMedia: Bool }
    var preset: Switches {
        switch self {
        case .fast: return Switches(walletViaNodes: true, serverLookups: true, livePrices: true, externalMedia: true)
        case .privateLevel: return Switches(walletViaNodes: false, serverLookups: false, livePrices: true, externalMedia: false)
        case .paranoid: return Switches(walletViaNodes: false, serverLookups: false, livePrices: true, externalMedia: false)
        }
    }
    static var switches: Switches {
        let d = UserDefaults.standard
        return Switches(walletViaNodes: d.object(forKey: walletViaNodesKey) as? Bool ?? true,
                        serverLookups: d.object(forKey: serverLookupsKey) as? Bool ?? true,
                        livePrices: d.object(forKey: "livePrices") as? Bool ?? true,
                        externalMedia: d.object(forKey: "externalMedia") as? Bool ?? true)
    }
    static func apply(_ s: Switches) {
        let d = UserDefaults.standard
        d.set(s.walletViaNodes, forKey: walletViaNodesKey); d.set(s.serverLookups, forKey: serverLookupsKey)
        d.set(s.livePrices, forKey: "livePrices"); d.set(s.externalMedia, forKey: "externalMedia")
    }
    /// A Private or Fast level whose switches differ from its preset.
    static var custom: Bool { current != .paranoid && switches != current.preset }

    /// Wallet balance, payments and receipts go to blockchain peers (Private without our nodes, and Parano1d).
    static var peerWallet: Bool { NodeEndpoints.paranoid || !switches.walletViaNodes }
    /// Explorer history, NFT artwork and token lookups that name your address or assets.
    static var serverLookups: Bool { !NodeEndpoints.paranoid && switches.serverLookups }

    /// Picks Private or Fast and its default switches (also turns Parano1d off).
    static func choose(_ level: PrivacyLevel) {
        guard level != .paranoid else { setParanoid(true); return }
        if NodeEndpoints.paranoid { setParanoid(false) }
        UserDefaults.standard.set(level.rawValue, forKey: key)
        apply(level.preset)
    }
    /// Parano1d on: external pictures go off (remembered, and put back when it's turned off).
    static func setParanoid(_ on: Bool) {
        let d = UserDefaults.standard
        guard on != NodeEndpoints.paranoid else { return }
        if on { d.set(switches.externalMedia, forKey: mediaBeforeParanoidKey); d.set(false, forKey: "externalMedia") }
        else if let before = d.object(forKey: mediaBeforeParanoidKey) as? Bool { d.set(before, forKey: "externalMedia"); d.removeObject(forKey: mediaBeforeParanoidKey) }
        d.set(on, forKey: NodeEndpoints.paranoidKey)
    }

    /// Runs once at launch. New installs start Private; existing installs keep what they had.
    static func migrate(_ d: UserDefaults = .standard) {
        guard d.object(forKey: key) == nil else { return }
        let existing = d.object(forKey: "localWalletExpectedAddress.v1") != nil || d.object(forKey: "watchAddress") != nil
            || d.object(forKey: NodeEndpoints.paranoidKey) != nil || d.object(forKey: "migration.peersChat.v163") != nil
        if existing {
            d.set("fast", forKey: key)
            if d.object(forKey: walletViaNodesKey) == nil { d.set(true, forKey: walletViaNodesKey) }
            if d.object(forKey: serverLookupsKey) == nil { d.set(true, forKey: serverLookupsKey) }
            if d.bool(forKey: NodeEndpoints.paranoidKey), d.object(forKey: mediaBeforeParanoidKey) == nil {
                d.set(d.object(forKey: "externalMedia") as? Bool ?? true, forKey: mediaBeforeParanoidKey); d.set(false, forKey: "externalMedia")
            }
        } else {
            d.set("private", forKey: key)
            let p = PrivacyLevel.privateLevel.preset
            d.set(p.walletViaNodes, forKey: walletViaNodesKey); d.set(p.serverLookups, forKey: serverLookupsKey)
            d.set(p.livePrices, forKey: "livePrices"); d.set(p.externalMedia, forKey: "externalMedia")
        }
    }

    /// Who sees what, in plain words (shown on each level's card).
    var summary: String {
        switch self {
        case .privateLevel: return "Your balance and payments go through blockchain peers and are checked on this phone. Our servers never learn which addresses are yours. Token and NFT details and explorer history stay off until you turn on lookups. Your first balance can take a few minutes."
        case .fast: return "Our nodes supply wallet data and this phone checks every answer. Quicker, but our nodes see your IP address and the addresses you look up. A VPN is recommended."
        case .paranoid: return "Peers only, for everything. Anything that would tell a server which wallet is yours is off, the public chat room is paused, and these settings are locked."
        }
    }
    var vpnLine: String? {
        switch self {
        case .privateLevel, .paranoid: return "Recommended: a VPN hides your IP address from blockchain peers and our chat relay."
        case .fast: return "Recommended in Fast: a VPN hides your IP address from our nodes and from blockchain peers. Our nodes still see the addresses you look up; Private doesn't share them with us at all."
        }
    }
}

/// Settings › Privacy level.
struct PrivacyLevelView: View {
    @EnvironmentObject private var node: DeviceNode
    @AppStorage(NodeEndpoints.paranoidKey) private var paranoid = false
    @AppStorage(PrivacyLevel.key) private var base = "private"
    @AppStorage(PrivacyLevel.walletViaNodesKey) private var walletViaNodes = true
    @AppStorage(PrivacyLevel.serverLookupsKey) private var serverLookups = true
    @AppStorage("livePrices") private var livePrices = true
    @AppStorage("externalMedia") private var externalMedia = true
    @State private var blocked = false
    @State private var confirmFast = false
    private var level: PrivacyLevel { paranoid ? .paranoid : (base == "fast" ? .fast : .privateLevel) }
    private var switches: PrivacyLevel.Switches { .init(walletViaNodes: walletViaNodes, serverLookups: serverLookups, livePrices: livePrices, externalMedia: externalMedia) }
    private var custom: Bool { level != .paranoid && switches != level.preset }
    var body: some View {
        Form {
            Section { SettingsHero(icon: level.icon, title: L10n.t(level.name) + (custom ? " · " + L10n.t("Custom") : ""), subtitle: L10n.t("Every level keeps your keys on this phone and checks every payment here. Levels only change who can see your activity.")) }.themedRow()
            SettingsSection("Level") {
                ForEach(PrivacyLevel.allCases) { option in
                    Button { pick(option) } label: { card(option) }.buttonStyle(.plain)
                }
            }.themedRow()
            SettingsSection(level == .paranoid ? "Locked by Parano1d" : (level == .fast ? "Fast · your switches" : "Private · your switches")) {
                toggle("Wallet data from our nodes", level == .fast ? "Quicker. Our nodes see the addresses you look up." : "Off: peers only. Our servers don't see your addresses.", "server.rack", $walletViaNodes, paranoidValue: false)
                toggle("Address and asset lookups", "Explorer history, NFT and token details. Names your address or assets to that server.", "magnifyingglass", $serverLookups, paranoidValue: false)
                toggle("NFT and token pictures", "Loaded from our picture server, which sees your IP address.", "photo", $externalMedia, paranoidValue: false)
                toggle("Live USD estimates", "The NOID price only. Never includes your address.", "dollarsign.circle", $livePrices, paranoidValue: livePrices)
                if level == .paranoid {
                    Text("Parano1d keeps these fixed. Choose Private or Fast to change them.").font(Theme.caption).foregroundStyle(Theme.secondary)
                } else {
                    if custom { Label(L10n.t("Custom: changed from the defaults"), systemImage: "slider.horizontal.3").font(Theme.caption).foregroundStyle(Theme.mint) }
                    Button { PrivacyLevel.apply(level.preset) } label: { SettingsLabel(title: "Reset to defaults", subtitle: "Only these switches. Never your keys, wallets, contacts or payments.", icon: "arrow.counterclockwise") }
                        .disabled(!custom)
                }
            }.themedRow()
            SettingsSection("Hide your IP address") {
                VPNStatusRow()
                NavigationLink { VPNGuideView() } label: { SettingsLabel(title: "Use a VPN", subtitle: level.vpnLine, icon: "network.badge.shield.half.filled") }
            }.themedRow()
        }.modifier(WalletSettingsSurface()).navigationTitle("Privacy level").navigationBarTitleDisplayMode(.inline)
        .alert("Finish the current payment first", isPresented: $blocked) { Button("OK", role: .cancel) {} } message: { Text("The privacy level can be changed once this payment has been prepared or sent.") }
        .confirmationDialog("Switch to Fast?", isPresented: $confirmFast, titleVisibility: .visible) {
            Button("Use Fast") { PrivacyLevel.choose(.fast) }
            Button("Stay private", role: .cancel) {}
        } message: { Text(L10n.t(PrivacyLevel.fast.summary) + "\n\n" + L10n.t("Security doesn't change: your keys stay on this phone and every answer is still checked here.")) }
    }
    private func pick(_ option: PrivacyLevel) {
        guard option != level else { return }
        if node.paymentStage != nil { blocked = true; return }
        if option == .fast { confirmFast = true; return }
        PrivacyLevel.choose(option)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }
    private func card(_ option: PrivacyLevel) -> some View {
        let selected = option == level
        return HStack(alignment: .top, spacing: 12) {
            SettingsIcon(systemName: option.icon, tint: Theme.mint)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(L10n.t(option.name)).font(Theme.headline).foregroundStyle(Theme.text)
                    if option == .privateLevel { Text("Recommended").font(Theme.caption2.weight(.semibold)).foregroundStyle(Theme.mint)
                        .padding(.horizontal, 7).padding(.vertical, 2).overlay(Capsule().strokeBorder(Theme.mint.opacity(0.5), lineWidth: 1)) }
                    if option == .paranoid { Image(systemName: "lock").font(.caption).foregroundStyle(Theme.secondary) }
                }
                Text(L10n.t(option.summary)).font(Theme.caption).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Image(systemName: selected ? "checkmark.circle.fill" : "circle").font(.title3).foregroundStyle(selected ? Theme.mint : Theme.line)
        }.padding(.vertical, 6).contentShape(Rectangle())
        .accessibilityElement(children: .combine).accessibilityAddTraits(selected ? AccessibilityTraits([.isButton, .isSelected]) : AccessibilityTraits.isButton)
    }
    @ViewBuilder private func toggle(_ title: String, _ subtitle: String, _ icon: String, _ value: Binding<Bool>, paranoidValue: Bool) -> some View {
        if level == .paranoid {
            HStack { SettingsLabel(title: title, subtitle: subtitle, icon: icon); Spacer(); Image(systemName: "lock.fill").foregroundStyle(Theme.secondary)
                Text(L10n.t(paranoidValue ? "On" : "Off")).font(Theme.caption).foregroundStyle(Theme.secondary) }
                .opacity(0.6).accessibilityElement(children: .combine)
        } else {
            Toggle(isOn: Binding(get: { value.wrappedValue }, set: { v in
                if node.paymentStage != nil { blocked = true; return }
                value.wrappedValue = v
            })) { SettingsLabel(title: title, subtitle: subtitle, icon: icon) }
        }
    }
}

/// "Use a VPN": what a VPN hides and how to turn one on. iOS doesn't let apps open its VPN settings directly.
struct VPNGuideView: View {
    var body: some View {
        Form {
            Section { SettingsHero(icon: "network.badge.shield.half.filled", title: L10n.t("Use a VPN"), subtitle: L10n.t("A VPN hides your IP address, and with it your rough location, from the servers and peers this app talks to.")) }.themedRow()
            Section { VPNStatusRow() }.themedRow()
            SettingsSection("What it hides, and what it doesn't") {
                SettingsLabel(title: "Hides your IP address", subtitle: "From our Parano1d World nodes (Fast), blockchain peers and the chat relay.", icon: "checkmark.circle")
                SettingsLabel(title: "Doesn't hide the addresses you look up", subtitle: "In Fast, our nodes still see them. Private and Parano1d don't share them with us at all.", icon: "xmark.circle")
                SettingsLabel(title: "The VPN provider sees your traffic's destinations", subtitle: "Payments and chat stay signed and encrypted; pick a provider you trust.", icon: "exclamationmark.circle")
            }.themedRow()
            SettingsSection("Turn one on") {
                SettingsLabel(title: "1. Install a VPN app you trust", subtitle: "Or use a VPN from your work or your own server.", icon: "arrow.down.app")
                SettingsLabel(title: "2. Turn it on in the VPN app or in iPhone Settings › VPN", icon: "gearshape")
                SettingsLabel(title: "3. Come back here", subtitle: "This app then uses it for every internet connection. Bluetooth doesn't go through a VPN.", icon: "arrow.uturn.backward")
                Button { if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) } } label: { SettingsLabel(title: "Open iPhone Settings", icon: "arrow.up.forward.app") }
            }.themedRow()
        }.modifier(WalletSettingsSurface()).navigationTitle("Use a VPN").navigationBarTitleDisplayMode(.inline)
    }
}

/// Build 70 (owner, 6 Dec 21:02: "I am not seeing where VPN is displayed when on"): whether this phone's traffic is
/// going through a VPN right now. Read on the phone from the system's network settings; never sent anywhere.
enum VPNStatus {
    /// Interface name prefixes iOS uses for VPN tunnels (Personal VPN, IKEv2/IPsec, WireGuard and other app VPNs).
    static let tunnelPrefixes = ["utun", "ipsec", "ppp", "tap", "tun"]
    static func isTunnel(_ name: String) -> Bool { tunnelPrefixes.contains { name.lowercased().hasPrefix($0) } }
    static var on: Bool {
        guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any],
              let scoped = settings["__SCOPED__"] as? [String: Any] else { return false }
        return scoped.keys.contains { isTunnel($0) }
    }
}

struct VPNStatusRow: View {
    @State private var on = VPNStatus.on
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: on ? "checkmark.shield.fill" : "exclamationmark.shield").foregroundStyle(on ? StatusColor.good : StatusColor.bad).font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.t(on ? "VPN on" : "VPN off")).font(Theme.body.weight(.semibold)).foregroundStyle(on ? StatusColor.good : StatusColor.bad)
                Text(L10n.t(on ? "This app's internet connections go through your VPN. Bluetooth doesn't." : "Peers, the chat relay and, in Fast, our nodes can see your IP address."))
                    .font(Theme.caption).foregroundStyle(Theme.secondary)
            }
        }.accessibilityElement(children: .combine)
        .onAppear { on = VPNStatus.on }
        .onReceive(NotificationCenter.default.publisher(for: NetworkReach.changed)) { _ in on = VPNStatus.on }
        .onReceive(NotificationCenter.default.publisher(for: NetworkReach.reachChanged)) { _ in on = VPNStatus.on }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in on = VPNStatus.on }
    }
}

/// Build 71: the Settings list row shows the live VPN state, so it can be seen without opening the screen.
struct VPNSettingsRow: View {
    @State private var on = VPNStatus.on
    var body: some View {
        SettingsLabel(title:"Use a VPN",subtitle:on ? "VPN on" : "VPN off: your IP address is visible",icon:on ? "checkmark.shield.fill" : "exclamationmark.shield",tint:on ? StatusColor.good : StatusColor.bad)
            .onAppear { on = VPNStatus.on }
            .onReceive(NotificationCenter.default.publisher(for: NetworkReach.changed)) { _ in on = VPNStatus.on }
            .onReceive(NotificationCenter.default.publisher(for: NetworkReach.reachChanged)) { _ in on = VPNStatus.on }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in on = VPNStatus.on }
    }
}

/// Build 71 (owner, 6 Dec 21:54 and 22:11): "on" uses the look's own colour, as Synced does, so it is orange in the
/// Parano1d look. "Off" and "not accepted" are always red, never orange, so the two can't look alike in any look. Each
/// also has its own icon and words, so colour is never the only sign.
enum StatusColor {
    /// "On" follows the look's own colour, like Synced does (orange in the Parano1d look; owner, 22:11).
    static var good: Color { Theme.mint }
    static let bad = Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 1.0, green: 0.42, blue: 0.42, alpha: 1) : UIColor(red: 0.80, green: 0.16, blue: 0.18, alpha: 1) })
}
