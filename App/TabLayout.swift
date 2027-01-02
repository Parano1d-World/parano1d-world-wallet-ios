import SwiftUI

enum WalletTab: String, CaseIterable, Identifiable {
    case chat, nfts, ecosystem, mining, giftCards, social, receipts, explorer, contacts, walletLink, send, receive, vault, world
    var id: String { rawValue }
    var title: String {
        switch self { case .nfts: "NFTs"; case .chat: "Chat"; case .ecosystem: "Ecosystem"; case .mining: "Mining"; case .giftCards: "Gift Cards"; case .social: "Social"; case .receipts: "Receipts"; case .explorer: "Explorer"; case .contacts: "Contacts"; case .walletLink: "Wallet Link"; case .send: "Send"; case .receive: "Receive"; case .vault: "Vault"; case .world: "World" }
    }
    var icon: String {
        switch self { case .nfts: "square.3.layers.3d"; case .chat: "bubble.left"; case .ecosystem: "safari"; case .mining: "pickaxe"; case .giftCards: "gift"; case .social: "person.3"; case .receipts: "checkmark.seal"; case .explorer: "magnifyingglass"; case .contacts: "person.2"; case .walletLink: "link"; case .send: "arrow.up.right"; case .receive: "arrow.down.left"; case .vault: "lock.shield"; case .world: "gamecontroller" }
    }
}

struct TabLayout {
    static let storageKey = "walletTabLayout.v2"
    /// Public-edition tabs: gallery, private chat and links by default; Mining or Gift Cards can replace any of them.
    /// Owner, 1 Dec: NFTs, Gift Cards, Chat by default (Gift Cards over Mining: most people won't mine).
    static let defaults: [WalletTab] = [.nfts, .giftCards, .chat]
    static let choices: [WalletTab] = [.nfts, .chat, .world, .ecosystem, .mining, .giftCards, .social, .receipts, .explorer, .contacts, .walletLink, .send, .receive, .vault]
    /// A saved layout is used only when all three slots are distinct public choices; otherwise the defaults.
    static func read(_ raw: String) -> [WalletTab] {
        let saved = raw.split(separator: ",", omittingEmptySubsequences: false).compactMap { WalletTab(rawValue: String($0)) }
        guard saved.count == 3, Set(saved).count == 3, saved.allSatisfy(choices.contains) else { return defaults }
        return saved
    }

    static func replacing(_ tabs: [WalletTab], at slot: Int, with choice: WalletTab) -> [WalletTab] {
        guard tabs.count == 3, (0..<3).contains(slot) else { return defaults }
        var next = tabs
        if let previous = next.firstIndex(of: choice) { next[previous] = next[slot] }
        next[slot] = choice
        return next
    }
    /// Build 56/252 (owner: "tab organizer"): drag a tab row to a new place; Home stays first.
    static func moving(_ tabs: [WalletTab], from source: IndexSet, to destination: Int) -> [WalletTab] {
        guard tabs.count == 3, source.allSatisfy({ (0..<3).contains($0) }), (0...3).contains(destination) else { return tabs }
        var next = tabs
        next.move(fromOffsets: source, toOffset: destination)
        return next
    }
    static func encoded(_ tabs: [WalletTab]) -> String { tabs.map(\.rawValue).joined(separator: ",") }
}

struct PublicTabChoice: View {
    @AppStorage(DisplayStyle.storageKey) private var appDisplayStyle="system"
    @AppStorage(TabLayout.storageKey) private var raw = TabLayout.encoded(TabLayout.defaults)
    var body: some View {
        ForEach(0..<3, id: \.self) { slot in
            ChoiceRow(title: "Tab \(slot + 2)", selection: Binding(
                get: { TabLayout.read(raw)[slot] },
                set: { raw = TabLayout.encoded(TabLayout.replacing(TabLayout.read(raw), at: slot, with: $0)) }
            ), groups: TabLayout.groups { $0 })
        }.onMove { raw = TabLayout.encoded(TabLayout.moving(TabLayout.read(raw), from: $0, to: $1)) }
        ExtraTabChoice()
        Text("Home always stays first. Picking a tab already in use swaps them; hold and drag a tab to move it.")
            .font(Theme.caption).foregroundStyle(Theme.secondary)
    }
}

/// A tab symbol: an SF Symbol, or for Mining the crossed pickaxes from the Parano1d World Mining emblem,
/// drawn at the same size as the SF Symbols beside it.
struct TabSymbol: View {
    let name: String
    var size: CGFloat = 19
    var weight: Font.Weight = .regular
    var body: some View {
        if name == "pickaxe" {
            Image("MiningGlyph").renderingMode(.template).resizable().scaledToFit()
                .frame(width: size * 1.12, height: size * 1.12).accessibilityHidden(true)
        } else {
            Image(systemName: name).font(.system(size: size, weight: weight))
        }
    }
}

/// Build 95/293 (owner 13 Dec 19:37): more tab choices, grouped so the list isn't crowded, and an optional 4th tab that
/// is empty unless chosen. Home stays first; the three main slots keep their own storage.
extension WalletTab {
    static var everyday: [WalletTab] { [.send, .receive, .chat, .giftCards, .nfts].filter(TabLayout.offered.contains) }
    static var walletTools: [WalletTab] { ([.vault, .receipts, .explorer, .contacts, .walletLink] + TabLayout.offered.filter { $0.rawValue == "trade" }).filter(TabLayout.offered.contains) }
    static var community: [WalletTab] { TabLayout.offered.filter { !everyday.contains($0) && !walletTools.contains($0) } }
}
extension WalletTab {
    /// The full name in the list of choices; the tab bar has room only for the short one.
    var listTitle: String { switch self { case .nfts: "NFT gallery"; case .world: "Parano1d World"; default: title } }
}
extension TabLayout {
    /// Every offered tab under its heading, for the list of choices.
    static func groups<V: Hashable>(without taken: [WalletTab] = [], _ value: (WalletTab) -> V) -> [ChoiceGroup<V>] {
        [("Everyday", WalletTab.everyday), ("Wallet tools", WalletTab.walletTools), ("Community", WalletTab.community)].map { name, tabs in
            ChoiceGroup(title: name, choices: tabs.filter { !taken.contains($0) }.map { Choice(value: value($0), title: $0.listTitle, symbol: $0.icon) })
        }
    }
}
extension TabLayout {
    static let extraKey = "walletTabExtra.v1"
    /// The tabs this edition offers.
    static var offered: [WalletTab] { TabLayout.choices }
    /// The three main tabs plus the optional fourth (when it is set, offered, and not already one of the three).
    static func all(_ raw: String, _ extra: String) -> [WalletTab] {
        let main = read(raw)
        guard let fourth = WalletTab(rawValue: extra), offered.contains(fourth), !main.contains(fourth) else { return main }
        return main + [fourth]
    }
}

/// The optional 4th tab's picker: "None" or any offered tab, grouped.
struct ExtraTabChoice: View {
    @AppStorage(TabLayout.storageKey) private var raw = TabLayout.encoded(TabLayout.defaults)
    @AppStorage(TabLayout.extraKey) private var extra = ""
    var body: some View {
        ChoiceRow(title: "Tab 5 (optional)", selection: $extra,
                  groups: [ChoiceGroup(title: "", choices: [Choice(value: "", title: "None")])] + TabLayout.groups(without: TabLayout.read(raw)) { $0.rawValue }, fallback: "None")
        .onChange(of: raw) { _, new in if let fourth = WalletTab(rawValue: extra), TabLayout.read(new).contains(fourth) { extra = "" } }
    }
}
