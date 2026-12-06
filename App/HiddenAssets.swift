import SwiftUI

/// Build 59/255 (owner: "Add hide an asset" / "Collection as well"): tokens, single NFTs and whole NFT
/// collections can be hidden from Home and the NFT gallery. Display only: nothing on the chain changes, the
/// asset stays in the wallet, still counts as held, and can still be chosen in Send. Kept on this device.
enum HiddenAssets {
    static let storageKey = "assets.hidden.v1"
    /// Hidden key → the name shown in Settings › Hidden assets.
    typealias Store = [String: String]
    static func decode(_ raw: Data) -> Store { (try? JSONDecoder().decode(Store.self, from: raw)) ?? [:] }
    static func encode(_ store: Store) -> Data { (try? JSONEncoder().encode(store)) ?? Data() }
    static func tokenKey(_ asset: String) -> String { "token:" + asset }
    static func nftKey(_ item: NativeItem) -> String { "nft:" + item.nftDisplayID }
    static func collectionKey(_ id: String) -> String { "collection:" + id }
    /// A held item is hidden when it, or (for an NFT) its whole collection, is hidden.
    static func hides(_ store: Store, _ item: NativeItem) -> Bool {
        if store.isEmpty { return false }
        if item.type == "token" { return store[tokenKey(item.asset)] != nil }
        return store[nftKey(item)] != nil || (!item.collection.isEmpty && store[collectionKey(item.collection)] != nil)
    }
    static func adding(_ store: Store, key: String, label: String) -> Store {
        guard store.count < 2_000 else { return store }
        var next = store; next[key] = String(label.prefix(80)); return next
    }
}

/// Settings › Hidden assets: everything hidden, each with Show.
struct HiddenAssetsView: View {
    @AppStorage(DisplayStyle.storageKey) private var appDisplayStyle = "system"
    @AppStorage(HiddenAssets.storageKey) private var raw = Data()
    private var store: HiddenAssets.Store { HiddenAssets.decode(raw) }
    private func kind(_ key: String) -> String {
        key.hasPrefix("token:") ? L10n.t("Token") : key.hasPrefix("collection:") ? L10n.t("Collection") : "NFT"
    }
    var body: some View {
        List {
            if store.isEmpty {
                Section { Text("Nothing is hidden. To hide a token, NFT or collection, touch and hold it on Home or in NFTs.").font(Theme.subheadline).foregroundStyle(Theme.secondary) }.themedRow()
            } else {
                Section {
                    ForEach(store.keys.sorted { (store[$0] ?? "").localizedStandardCompare(store[$1] ?? "") == .orderedAscending }, id: \.self) { key in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(store[key] ?? key).font(Theme.subheadline).lineLimit(1)
                                Text(kind(key)).font(Theme.caption).foregroundStyle(Theme.secondary)
                            }
                            Spacer()
                            Button("Show") { var s = store; s[key] = nil; raw = HiddenAssets.encode(s) }
                                .buttonStyle(.borderless).foregroundStyle(Theme.mint).accessibilityIdentifier("hidden.show")
                        }
                    }
                } footer: { Text("Hidden items stay in your wallet. They're only left off Home and NFTs on this device, and you can still choose them in Send.") }.themedRow()
                Section { Button("Show all") { raw = Data() }.foregroundStyle(Theme.mint) }.themedRow()
            }
        }.modifier(WalletSettingsSurface()).navigationTitle("Hidden assets")
    }
}
