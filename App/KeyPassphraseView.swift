import SwiftUI
import UIKit

/// Settings › Security › Key passphrase. Required on a cold signer; optional everywhere else.
struct KeyPassphraseView: View {
    @EnvironmentObject private var wallet: WalletState
    @AppStorage(KeySeal.enabledKey) private var enabled = false
    @AppStorage(ColdWallet.roleKey) private var coldRole = ""
    @AppStorage(KeySeal.everyApprovalKey) private var everyApproval = false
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
                    Toggle("Ask before every approval", isOn: Binding(get: { everyApproval }, set: { on in Task { await setEveryApproval(on) } })).tint(Theme.mint).disabled(working)
                } footer: {
                    Text("Payments, revealing your master key and other protected actions ask for the key passphrase too, not only unlocking.")
                }.themedRow()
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
            let context = try await wallet.requireAuthentication(enabled ? "Change your key passphrase" : "Seal your wallet with a key passphrase", fresh: true, keyPassphraseChecked: true)
            try await WalletVault.shared.setKeyPassphrase(first, context: context)
            enabled = KeySeal.enabled
            done = "Key passphrase saved. You'll need it the next time you unlock."
            current = ""; first = ""; second = ""
        } catch { self.error = error.localizedDescription }
    }
    /// Build 84: turning "Ask before every approval" off asks for the current key passphrase; turning it on needs nothing.
    private func setEveryApproval(_ on: Bool) async {
        guard on != everyApproval else { return }
        working = true; error = nil; done = nil; defer { working = false }
        do {
            try await KeySeal.setAsksEveryApproval(on) {
                let phrase = try await PassphraseChoice.request(reason: "Turn off Ask before every approval")
                try await KeySeal.confirm(phrase)
            }
            everyApproval = on
            if !on { done = "Ask before every approval is off." }
        } catch { self.error = error.localizedDescription }
    }
    private func turnOff() async {
        working = true; error = nil; done = nil; defer { working = false }
        do {
            try await KeySeal.confirm(current)
            let context = try await wallet.requireAuthentication("Turn off your key passphrase", fresh: true, keyPassphraseChecked: true)
            try await WalletVault.shared.removeKeyPassphrase(context: context)
            enabled = KeySeal.enabled; everyApproval = false; current = ""; done = "Key passphrase turned off."
        } catch { self.error = error.localizedDescription }
    }
}

/// Build 69: the key passphrase sheet shown after Face ID or the app code when "Ask before every approval" is on.
/// Presented above whatever is on screen, like the app's approval sheet.
@MainActor enum PassphraseChoice {
    private static var completion: ((Result<String, Error>) -> Void)?
    private static weak var controller: UIViewController?
    static func request(reason: String) async throws -> String {
        guard completion == nil else { throw AppFailure("Authentication is already in progress.") }
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first(where: { $0.activationState == .foregroundActive }),
              var presenter = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController else { throw AppFailure("Return to the app to authenticate.") }
        while let presented = presenter.presentedViewController { presenter = presented }
        guard !presenter.isBeingDismissed else { throw AppFailure("Wait for the current screen to close, then try again.") }
        return try await withCheckedThrowingContinuation { continuation in
            completion = { continuation.resume(with: $0) }
            let host = UIHostingController(rootView: PassphrasePromptView(reason: reason) { finish($0) })
            host.modalPresentationStyle = .pageSheet
            host.isModalInPresentation = true
            if let sheet = host.sheetPresentationController { sheet.detents = [.large()]; sheet.prefersGrabberVisible = false }
            host.overrideUserInterfaceStyle = AppApprovalView.interfaceStyle
            controller = host
            presenter.present(host, animated: true)
        }
    }
    private static func finish(_ result: Result<String, Error>) {
        let done = completion; completion = nil
        let shown = controller; controller = nil
        if let shown, shown.presentingViewController != nil { shown.dismiss(animated: true) { done?(result) } } else { done?(result) }
    }
}

struct PassphrasePromptView: View {
    let reason: String
    let finish: (Result<String, Error>) -> Void
    @State private var phrase = ""
    @FocusState private var focused: Bool
    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                Image(systemName: "lock.shield.fill").font(.system(size: 40)).foregroundStyle(Theme.mint).padding(.top, 28).accessibilityHidden(true)
                Text(L10n.t(reason)).font(Theme.editorial(26)).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Text("Enter your key passphrase.").font(Theme.subheadline).foregroundStyle(Theme.secondary)
                SecureField("Key passphrase", text: $phrase).textContentType(.password).focused($focused)
                    .padding(14).themedCard(14).submitLabel(.done).onSubmit { submit() }
                Button("Continue") { submit() }.buttonStyle(MintButtonStyle()).disabled(phrase.count < KeySeal.minimumLength)
                Button("Cancel", role: .cancel) { phrase = ""; finish(.failure(AppFailure("Authentication cancelled."))) }
            }.padding(.horizontal, 24)
        }.background(AmbientBackground()).onAppear { focused = true }
    }
    private func submit() {
        guard phrase.count >= KeySeal.minimumLength else { return }
        let value = phrase; phrase = ""; finish(.success(value))
    }
}
