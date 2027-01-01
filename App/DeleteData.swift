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

    static let postsFailure = "Your request to hide your posts could not be sent. Email support@koajent.com to ask."
    /// Asks parano1dworld.com to hide this phone's public #parano1d posts and drop its alert registration, signed by
    /// the chat identity (website kit 0059). Returns nil when accepted, otherwise the note to show after the erase.
    static func askToHidePosts(context: LAContext, offline: Bool) async -> String? {
        guard !offline, let url = URL(string: "https://parano1dworld.com/api/chat/forget") else { return postsFailure }
        do {
            let auth = try await WalletVault.shared.message(["op": "chat_push_auth", "purpose": "forget", "now_ms": UInt64(Date().timeIntervalSince1970 * 1000)], context: context)
            guard let id = auth["id"] as? String, let time = auth["time_ms"] as? String, let ts = UInt64(time), let sig = auth["signature"] as? String else { return postsFailure }
            var request = URLRequest(url: url, timeoutInterval: 15)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: ["identity": id, "ts": ts, "sig": sig])
            let (_, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            return status == 200 || status == 409 ? nil : postsFailure
        } catch { return postsFailure }
    }

    /// Returns a note to show afterwards (only when the hide-posts request couldn't be sent), or nil.
    static func eraseEverything(wallet: WalletState, hidePosts: Bool) async throws -> String? {
        let context = try await wallet.requireAuthentication("Delete everything from this phone", fresh: true)
        try await WalletVault.shared.ensureNothingUnsettled(context: context)
        var postsNote: String? = nil
        if hidePosts { postsNote = await askToHidePosts(context: context, offline: wallet.offlineMode || !NetworkReach.shared.online) }
        // Remove this phone's push address and wallet addresses from the alert service while the chat key still exists.
        UserDefaults.standard.set(false, forKey: InstantAlerts.walletEnabledKey)
        await InstantAlerts.syncWallets(addresses: [], context: context)
        UserDefaults.standard.set(false, forKey: InstantAlerts.vaultEnabledKey)
        await InstantAlerts.syncVaults({ [] }, context: context)
        UserDefaults.standard.set(false, forKey: InstantAlerts.enabledKey)
        InstantAlerts.turnOff()
        LockoutErase.clearCompanions()
        WalletLinkCenter.shared.endAll()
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
        return postsNote
    }
}

struct DeleteDataView: View {
    @EnvironmentObject private var wallet: WalletState
    @State private var typed = ""
    @State private var working = false
    @State private var error: String?
    @State private var done = false
    @State private var hidePosts = true
    @State private var postsNote: String?
    var body: some View {
        List {
            Section {
                Text("This deletes everything from this phone: wallets, keys, chats, contacts and settings.")
                Text("Your NOID and NFTs stay on the blockchain, but only your recovery key brings them back. Make sure you have it written down before you continue.").foregroundStyle(StatusColor.bad)
                Text("Posts you made in the public #parano1d room stay there unless you ask below to hide them. You can also email support@koajent.com.").foregroundStyle(Theme.secondary)
                Text("This can't be undone.").font(Theme.body.weight(.semibold)).foregroundStyle(StatusColor.bad)
            }.font(Theme.body).themedRow()
            Section {
                Toggle("Also ask to hide my public #parano1d posts", isOn: $hidePosts).tint(Theme.mint)
            } footer: { Text("Sends one signed request to parano1dworld.com before anything is deleted. It also removes this phone from instant alerts.") }.themedRow()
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
                if let postsNote { Text(L10n.t(postsNote)).font(Theme.body).foregroundStyle(StatusColor.bad).multilineTextAlignment(.center) }
            }.padding(32).frame(maxWidth: .infinity, maxHeight: .infinity).background(AmbientBackground()).interactiveDismissDisabled(true)
        }
    }
    private func erase() {
        guard typed == "DELETE", !working else { return }
        working = true; error = nil
        Task {
            do { postsNote = try await DeleteData.eraseEverything(wallet: wallet, hidePosts: hidePosts); done = true }
            catch { self.error = error.localizedDescription }
            working = false
        }
    }
}
