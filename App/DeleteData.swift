import SwiftUI
import LocalAuthentication
import Security
import UserNotifications

/// Build 72 (owner, 7 Dec, with the Android chat: "Shouldn't users be able to delete their own account?").
/// The wallets have no accounts: keys, wallets, chats and contacts live only on this phone. This removes all of it.
/// Order: refuse while a payment may be unsettled; fresh approval; remove this phone's addresses from the instant
/// alert service; mark the erase; delete every Keychain item and every setting now; delete the files at the next
/// launch, before anything opens them (the device node may be using them right now).
@MainActor enum DeleteData {
    static var marker: URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("erase-everything.pending")
    }
    static var pending: Bool { FileManager.default.fileExists(atPath: marker.path) }

    /// First thing at launch: removes the app's files if a "Delete everything" removed the keys but not yet the files.
    static func finishPendingAtLaunch() {
        let files = FileManager.default
        guard files.fileExists(atPath: marker.path) else { return }
        var folders: [URL] = []
        for kind in [FileManager.SearchPathDirectory.documentDirectory, .applicationSupportDirectory, .cachesDirectory] {
            folders += files.urls(for: kind, in: .userDomainMask)
        }
        folders.append(files.temporaryDirectory)
        if let shared = files.containerURL(forSecurityApplicationGroupIdentifier: PhoneWidgetData.group) { folders.append(shared) }
        for folder in folders {
            for item in (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] { try? files.removeItem(at: item) }
        }
        if let id = Bundle.main.bundleIdentifier { UserDefaults.standard.removePersistentDomain(forName: id) }
        try? files.removeItem(at: marker)
    }

    static func eraseEverything(wallet: WalletState) async throws {
        let context = try await wallet.requireAuthentication("Delete everything from this phone", fresh: true)
        try await WalletVault.shared.ensureNothingUnsettled(context: context)
        // Remove this phone's push address and wallet addresses from the alert service while the chat key still exists.
        UserDefaults.standard.set(false, forKey: InstantAlerts.walletEnabledKey)
        await InstantAlerts.syncWallets(addresses: [], context: context)
        UserDefaults.standard.set(false, forKey: InstantAlerts.enabledKey)
        InstantAlerts.turnOff()
        LockoutErase.clearCompanions()
        // From here on nothing can be undone: the marker goes first so files are always removed at the next launch.
        guard FileManager.default.createFile(atPath: marker.path, contents: Data()) else { throw AppFailure("Couldn't start deleting. Nothing was removed.") }
        wallet.lock()
        KeySeal.forget()
        for kind in [kSecClassGenericPassword, kSecClassInternetPassword, kSecClassKey, kSecClassCertificate, kSecClassIdentity] {
            SecItemDelete([kSecClass as String: kind] as CFDictionary)
        }
        UNUserNotificationCenter.current().removeAllPendingNotificationRequests()
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        PhoneWidgetData.defaults?.removePersistentDomain(forName: PhoneWidgetData.group)
        if let id = Bundle.main.bundleIdentifier { UserDefaults.standard.removePersistentDomain(forName: id) }
        UserDefaults.standard.synchronize()
    }
}

struct DeleteDataView: View {
    @EnvironmentObject private var wallet: WalletState
    @State private var typed = ""
    @State private var working = false
    @State private var error: String?
    @State private var done = false
    var body: some View {
        List {
            Section {
                Text("This deletes everything from this phone: wallets, keys, chats, contacts and settings.")
                Text("Your NOID and NFTs stay on the blockchain, but only your recovery key brings them back. Make sure you have it written down before you continue.").foregroundStyle(StatusColor.bad)
                Text("Posts you made in the public #parano1d room stay there. To ask for them to be hidden, email support@koajent.com.").foregroundStyle(Theme.secondary)
                Text("This can't be undone.").font(Theme.body.weight(.semibold)).foregroundStyle(StatusColor.bad)
            }.font(Theme.body).themedRow()
            Section {
                TextField("Type DELETE", text: $typed).textInputAutocapitalization(.characters).autocorrectionDisabled()
                Button(role: .destructive) { erase() } label: {
                    HStack { if working { ProgressView() }; Text("Delete everything").font(Theme.body.weight(.semibold)) }
                }.disabled(typed != "DELETE" || working)
            } footer: { Text("You'll approve with Face ID or your app code first. If a payment may still be settling, nothing is deleted.") }.themedRow()
            if let error { Section { Text(L10n.t(error)).foregroundStyle(StatusColor.bad) }.themedRow() }
        }.scrollContentBackground(.hidden).background(AmbientBackground()).navigationTitle("Delete data")
        .fullScreenCover(isPresented: $done) {
            VStack(spacing: 18) {
                Image(systemName: "checkmark.circle").font(.system(size: 48)).foregroundStyle(StatusColor.good).accessibilityHidden(true)
                Text("Everything was deleted from this phone.").font(Theme.editorial(24)).multilineTextAlignment(.center)
                Text("Close the app completely (swipe it away), then open it again to start fresh.").font(Theme.body).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
            }.padding(32).frame(maxWidth: .infinity, maxHeight: .infinity).background(AmbientBackground()).interactiveDismissDisabled(true)
        }
    }
    private func erase() {
        guard typed == "DELETE", !working else { return }
        working = true; error = nil
        Task {
            do { try await DeleteData.eraseEverything(wallet: wallet); done = true }
            catch { self.error = error.localizedDescription }
            working = false
        }
    }
}
