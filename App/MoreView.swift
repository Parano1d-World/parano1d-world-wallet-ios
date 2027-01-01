import SwiftUI
struct MoreView: View {
    @AppStorage(DisplayStyle.storageKey) private var appDisplayStyle="system"
    @EnvironmentObject private var wallet: WalletState
    @Environment(\.dismiss) private var dismiss
    @StateObject private var directory = EcosystemDirectory()
    @State private var settings = false
    @State private var claimGiftCard = false
    var body: some View {
        List {
            // Build 51/247 (owner, 4 Dec): most used first; Combine coins third; Settings last (also on Home).
            Section {
                NavigationLink { ActivityView() } label: { SettingsLabel(title:"Activity",icon:"clock.arrow.circlepath",tint:SettingsTint.color("wallet")) }
                NavigationLink { AccountsView() } label: { SettingsLabel(title:"Your wallets",icon:"wallet.pass",tint:SettingsTint.color("wallet")) }.disabled(wallet.localWallet == nil)
                NavigationLink { SendView(combineCoins: true) } label: { SettingsLabel(title:"Combine coins",subtitle:"Merge small NOID pieces into one",icon:"arrow.triangle.merge",tint:SettingsTint.color("wallet")) }
                    .disabled(wallet.localWallet?.recoveryVerified != true)
                // Build 125 (owner, 20 Dec): keep two coins so back-to-back payments don't wait for change to confirm.
                NavigationLink { SendView(combineCoins: true, splitCoins: true) } label: { SettingsLabel(title:"Split coins",subtitle:"Keep two coins so back-to-back sends don't wait",icon:"arrow.triangle.branch",tint:SettingsTint.color("wallet")) }
                    .disabled(wallet.localWallet?.recoveryVerified != true)
                NavigationLink { WalletAddressBookView() } label: { SettingsLabel(title:"Address book",icon:"person.crop.rectangle.stack",tint:SettingsTint.color("wallet")) }
                NavigationLink { ConnectedContactsView() } label: { SettingsLabel(title:"Connected contacts",icon:"person.crop.circle.badge.checkmark",tint:SettingsTint.color("chat")) }
                NavigationLink { GiftCardsView() } label: { SettingsLabel(title:"Gift cards",icon:"gift",tint:SettingsTint.color("wallet")) }
                NavigationLink { ColdWalletView() } label: { SettingsLabel(title:"Cold wallet",subtitle:"Air-gapped signing by QR code",icon:"snowflake",tint:SettingsTint.color("wallet")) }
                NavigationLink { GuardianView() } label: { SettingsLabel(title:"Guardian Vault",subtitle:"Take your NOID back if your key is stolen",icon:"lock.shield",tint:SettingsTint.color("wallet")) }
                NavigationLink { TapHubView() } label: { SettingsLabel(title:"Tap to pay",subtitle:"Pay or get paid by holding phones together · works without internet",icon:"wave.3.right",tint:SettingsTint.color("wallet")) }
                // Build 43/242 (owner, 3 Dec): claiming a gift card lives here, not on the Receive screen.
                Button { claimGiftCard = true } label: { SettingsLabel(title:"Claim a gift card",subtitle:"Move a gift card into this wallet",icon:"gift",tint:SettingsTint.color("wallet")) }
                    .disabled(wallet.localWallet?.recoveryVerified != true)
                NavigationLink { CollectionsView() } label: { SettingsLabel(title:"NFT gallery",icon:"square.stack",tint:SettingsTint.color("nft")) }
                NavigationLink { ContactNFTGallery() } label: { SettingsLabel(title:"A contact's NFTs",icon:"person.2.crop.square.stack",tint:SettingsTint.color("nft")) }
                WorldRow()
                Button { settings = true } label: { SettingsLabel(title:"Settings",icon:"gearshape",tint:SettingsTint.color("about")) }
            }.themedRow(standard: Theme.panel)
            SupportSection().themedRow(standard: Theme.panel)
        }.modifier(WalletSettingsSurface()).navigationTitle("More").navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement:.topBarTrailing) { Button("Done") { dismiss() } } }
        .sheet(isPresented: $settings) { SettingsView() }
        .sheet(isPresented: $claimGiftCard) { GiftCardClaimView() }
    }
}
