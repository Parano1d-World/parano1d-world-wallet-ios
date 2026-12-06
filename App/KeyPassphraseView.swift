import SwiftUI

/// Settings › Security › Key passphrase. Required on a cold signer; optional everywhere else.
struct KeyPassphraseView: View {
    @EnvironmentObject private var wallet: WalletState
    @AppStorage(KeySeal.enabledKey) private var enabled = false
    @AppStorage(ColdWallet.roleKey) private var coldRole = ""
    @State private var current = ""
    @State private var first = ""
    @State private var second = ""
    @State private var working = false
    @State private var error: String?
    @State private var done: String?
    @State private var confirmOff = false
    private var signer: Bool { coldRole == "signer" }
    private var ready: Bool { first.count >= KeySeal.minimumLength && first == second && (!enabled || !current.isEmpty) }
    var body: some View {
        Form {
            Section {
                Label(L10n.t(enabled ? "On" : "Off"), systemImage: enabled ? "lock.shield.fill" : "lock.shield").font(Theme.headline)
                    .foregroundStyle(enabled ? Theme.mint : Theme.secondary)
                Text("Your master key is already in this phone's device-only Keychain, opened only with Face ID, your passcode or your app PIN. A key passphrase seals it a second time, with a slow Argon2id hash, so the Keychain copy alone is not enough to use it.")
                    .font(Theme.caption).foregroundStyle(Theme.secondary)
                Text(signer ? "Required on a cold signer. You'll type it to unlock and again before every signature." : "You'll type it every time you unlock. Unlocking takes about a second longer.")
                    .font(Theme.caption).foregroundStyle(signer ? .orange : Theme.secondary)
            }.themedRow()
            Section {
                if enabled { SecureField("Current key passphrase", text: $current).textContentType(.password) }
                SecureField(enabled ? "New key passphrase" : "Key passphrase", text: $first).textContentType(.newPassword)
                SecureField("Type it again", text: $second).textContentType(.newPassword)
                if !first.isEmpty && first.count < KeySeal.minimumLength { Text(L10n.f("At least %@ characters. A few random words is strongest.", String(KeySeal.minimumLength))).font(Theme.caption).foregroundStyle(.orange) }
                else if !second.isEmpty && first != second { Text("The two don't match.").font(Theme.caption).foregroundStyle(.orange) }
                Button { Task { await save() } } label: { Group { if working { ProgressView() } else { Text(enabled ? "Change key passphrase" : "Turn on key passphrase") } }.frame(maxWidth: .infinity) }
                    .buttonStyle(MintButtonStyle()).disabled(!ready || working || wallet.locked || wallet.localWallet == nil)
            } footer: {
                Text("There is no way to recover a forgotten key passphrase. If you forget it, you restore the wallet from your recovery key, which this setting does not change.")
            }.themedRow()
            if enabled && !signer {
                Section {
                    SecureField("Current key passphrase", text: $current).textContentType(.password)
                    Button("Turn off key passphrase", role: .destructive) { confirmOff = true }.disabled(current.isEmpty || working)
                }.themedRow()
            }
            if let done { Section { Text(L10n.t(done)).foregroundStyle(Theme.mint) }.themedRow() }
            if let error { Section { Text(L10n.t(error)).foregroundStyle(.orange) }.themedRow() }
        }.modifier(WalletSettingsSurface()).navigationTitle("Key passphrase")
        .confirmationDialog("Turn off the key passphrase?", isPresented: $confirmOff, titleVisibility: .visible) {
            Button("Turn off", role: .destructive) { Task { await turnOff() } }
            Button("Keep it on", role: .cancel) {}
        } message: { Text("Your wallet stays in the device-only Keychain, but without the second seal.") }
        .onDisappear { current = ""; first = ""; second = "" }
    }
    private func save() async {
        working = true; error = nil; done = nil; defer { working = false }
        do {
            if enabled { try await KeySeal.confirm(current) }
            let context = try await wallet.requireAuthentication(enabled ? "Change your key passphrase" : "Seal your wallet with a key passphrase", fresh: true)
            try await WalletVault.shared.setKeyPassphrase(first, context: context)
            enabled = KeySeal.enabled
            done = "Key passphrase saved. You'll need it the next time you unlock."
            current = ""; first = ""; second = ""
        } catch { self.error = error.localizedDescription }
    }
    private func turnOff() async {
        working = true; error = nil; done = nil; defer { working = false }
        do {
            try await KeySeal.confirm(current)
            let context = try await wallet.requireAuthentication("Turn off your key passphrase", fresh: true)
            try await WalletVault.shared.removeKeyPassphrase(context: context)
            enabled = KeySeal.enabled; current = ""; done = "Key passphrase turned off."
        } catch { self.error = error.localizedDescription }
    }
}
