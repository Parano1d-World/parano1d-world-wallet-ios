import SwiftUI

/// Optional extra node endpoints and direct peer submission (Settings → Network).
/// Order: the Parano1d World node (once live), the person's backups, the public node, then mainnet peers.
/// Parano1d mode uses peers only. Every endpoint only relays the
/// same signed bytes or serves data the phone checks itself; none can sign.
enum NodeEndpoints {
    static let storageKey = "node.extraEndpoints.v1"
    static let directPeersKey = "node.directPeerSubmission.v1"
    /// Paranoid mode: wallet balance, sending and receipts go directly through
    /// mainnet P2P with zero wallet RPC (upstream Paramo1d 1.0 behavior).
    static let paranoidKey = "node.paranoidMode.v1"
    static var paranoid: Bool { UserDefaults.standard.bool(forKey: paranoidKey) }
    /// Node operations that take the Paranoid route when it is on.
    static let paranoidOperations: Set<String> = ["wallet_balance", "payment_plan", "payment_epoch_check", "broadcast_send", "native_submit", "transaction_status", "payment_outcome"]
    static var extra: [String] {
        (UserDefaults.standard.stringArray(forKey: storageKey) ?? []).filter(valid).prefix(3).map { $0 }
    }
    /// Send every payment to the node endpoints and straight to mainnet peers at the same time. On by default;
    /// the same signed bytes either way, and the receipt check still decides.
    static var directPeers: Bool { UserDefaults.standard.object(forKey: directPeersKey) as? Bool ?? true }
    static func valid(_ text: String) -> Bool {
        guard text.count <= 200, let url = URL(string: text), url.scheme == "https", let host = url.host, host.contains("."),
              url.user == nil, url.password == nil, url.query == nil else { return false }
        return true
    }
}

struct NodeEndpointsSettingsView: View {
    @AppStorage(NodeEndpoints.directPeersKey) private var directPeers = true
    @AppStorage(NodeEndpoints.paranoidKey) private var paranoid = false
    @State private var endpoints: [String] = NodeEndpoints.extra
    @State private var draft = ""
    @State private var error: String?
    var body: some View {
        Form {
            if paranoid {
                Section { Text("Parano1d mode is on, so the wallet uses blockchain peers only and these nodes aren't used. Switch to Fast in Network to use them.").font(Theme.caption).foregroundStyle(Theme.secondary) }.themedRow()
            }
            Section {
                LabeledContent("Public node", value: "chat.parano1d.org")
                ForEach(endpoints, id: \.self) { endpoint in Text(endpoint).font(.footnote.monospaced()) }
                    .onDelete { endpoints.remove(atOffsets: $0); save() }
                if endpoints.count < 3 {
                    TextField("https://node.example.org/chain", text: $draft)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    Button("Add endpoint") {
                        let value = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard NodeEndpoints.valid(value) else { error = "Enter a full https address."; return }
                        guard !endpoints.contains(value) else { error = "Already added."; return }
                        endpoints.append(value); draft = ""; error = nil; save()
                    }.disabled(draft.isEmpty)
                }
                if let error { Text(error).font(Theme.caption).foregroundStyle(.orange) }
            } header: { Text("Your backup nodes") } footer: {
                Text("Fast mode tries the Parano1d World node, then your backups in order, then the public node, then mainnet peers. Nodes only carry public chain data and your already signed payment; this phone checks everything they return.")
            }.themedRow()
            if !paranoid { Section {
                Toggle("Also send straight to peers", isOn: $directPeers)
            } footer: {
                Text("On (recommended): each payment goes to the nodes and straight to mainnet peers at the same time, so it reaches the network even if a node is slow. The same signed payment either way; the receipt check still decides.")
            }.themedRow() }
        }
        .modifier(WalletSettingsSurface()).navigationTitle("Backup nodes")
    }
    private func save() { UserDefaults.standard.set(endpoints, forKey: NodeEndpoints.storageKey) }
}

/// Build 45/244 (owner: "Parano1d mode also uses automatically the correct settings, and when off turns back on the
/// previous settings"): turning Parano1d mode on saves these settings and sets the private choice for each (no online
/// chat relay, no instant alerts through the alert service, Bluetooth relay on for nearby delivery). Turning it off puts
/// back exactly what was there before. A setting changed while Parano1d mode is on is still replaced on the way out.
@MainActor enum ParanoidModeSettings {
    private static let savedKey = "paranoidMode.savedSettings.v1"
    static let managed: [(key: String, value: Bool)] = [
        ("chatOnlineDeliveryEnabled", false),
        (InstantAlerts.enabledKey, false),
        (InstantAlerts.walletEnabledKey, false),
        ("meshRelayEnabled", true),
    ]
    static func changed(on: Bool) {
        let defaults = UserDefaults.standard
        if on {
            guard defaults.dictionary(forKey: savedKey) == nil else { return }
            var saved: [String: Bool] = [:]
            for item in managed { if let value = defaults.object(forKey: item.key) as? Bool { saved[item.key] = value } }
            defaults.set(saved, forKey: savedKey)
            for item in managed { defaults.set(item.value, forKey: item.key) }
            InstantAlerts.turnOff()
        } else {
            guard let saved = defaults.dictionary(forKey: savedKey) as? [String: Bool] else { return }
            for item in managed {
                if let value = saved[item.key] { defaults.set(value, forKey: item.key) } else { defaults.removeObject(forKey: item.key) }
            }
            defaults.removeObject(forKey: savedKey)
        }
        WalletRelayLifecycle.configure()
    }
}
