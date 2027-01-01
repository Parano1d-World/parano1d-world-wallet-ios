import SwiftUI

/// "Alerts when the app is closed" for vaults: off until the owner turns it on and has read what it shares.
struct GuardianAlertsPanel: View {
    @AppStorage(InstantAlerts.vaultEnabledKey) private var on = false
    @EnvironmentObject private var wallet: WalletState
    @State private var registered = InstantAlerts.vaultRegistered
    @State private var asking = false
    @State private var testing = false
    @State private var note: String?
    private var paused: Bool { NodeEndpoints.paranoid || wallet.offlineMode }
    private var state: (text: String, tint: Color) { !on ? ("Off", Theme.secondary) : paused ? ("Paused", Theme.caution) : registered ? ("On", Theme.mint) : ("Connecting", Theme.caution) }
    var body: some View {
        Panel {
            HStack { Label("Alerts when the app is closed", systemImage: "bell.badge").font(Theme.headline); Spacer(); Text(L10n.t(state.text)).font(Theme.subheadline).foregroundStyle(state.tint) }
            if !on {
                Text("Get an alert within about a minute if NOID leaves a vault, even with the app closed.").font(Theme.footnote).foregroundStyle(Theme.secondary)
                Button("Turn on") { asking = true }.buttonStyle(MintButtonStyle()).disabled(paused)
                if paused { Text("Not available in Parano1d mode or Offline mode.").font(Theme.footnote).foregroundStyle(Theme.caution) }
            } else {
                Text(paused ? "No alerts come while Parano1d mode or Offline mode is on. Your phone still checks when the app is open." : registered ? "The alert repeats until you open the app." : "Keep the app open for a moment while it connects.").font(Theme.footnote).foregroundStyle(paused ? Theme.caution : Theme.secondary)
                if registered, !paused { Button(testing ? "Sending…" : "Send a test alert") { test() }.buttonStyle(ThemedButtonStyle()).disabled(testing) }
                Button("Turn off") { turnOff() }.buttonStyle(ThemedButtonStyle())
            }
            if let note { Text(note).font(Theme.footnote).foregroundStyle(Theme.caution) }
        }
        .onReceive(NotificationCenter.default.publisher(for: InstantAlerts.vaultChanged)) { _ in registered = InstantAlerts.vaultRegistered }
        .alert("Turn on vault alerts?", isPresented: $asking) {
            Button("Turn on") { turnOn() }
            Button("Keep off", role: .cancel) {}
        } message: {
            Text("This phone sends its Apple push address and your vaults' addresses to the Parano1d World alert service (run by KoAjent), signed by your chat identity. The service checks them about once a minute. It can see that these vaults belong to one phone, and your IP address. It never gets a key and can't move anything. The alert names no vault, amount or address. Turning this off deletes it all from the service.")
        }
    }
    private func turnOn() {
        Task {
            guard await WalletActivityNotifications.authorize() else { note = L10n.t("Allow notifications in iOS Settings to receive vault alerts."); return }
            note = nil; on = true; InstantAlerts.refreshToken(); NotificationCenter.default.post(name: InstantAlerts.walletSyncNeeded, object: nil)
        }
    }
    /// A thief holding this phone must not be able to silence it.
    private func turnOff() {
        Task { do { _ = try await wallet.requireAuthentication(L10n.t("Turn off vault alerts"), fresh: true); on = false; note = nil; NotificationCenter.default.post(name: InstantAlerts.walletSyncNeeded, object: nil) } catch is CancellationError {} catch { note = L10n.t(error.localizedDescription) } }
    }
    private func test() {
        testing = true; note = nil
        Task { defer { testing = false }; var sent = false; if let context = try? wallet.messagingSessionContext() { sent = await InstantAlerts.testVaultAlert(context: context) }
            note = L10n.t(sent ? "Sent. It should arrive in a few seconds." : "The test alert couldn't be sent. Try again in a minute.") }
    }
}
