import UIKit
import LocalAuthentication
import CryptoKit

/// Instant private-message alerts through the Parano1d World push service
/// (parano1dworld.com/push, run by KoAjent on Cloudflare).
///
/// - This phone registers its Apple push token, signed by its chat identity.
/// - After you send a private message, your app asks the service to alert the
///   recipient's identity, signed by your chat identity.
/// - The alert says only "New private message". Message text never leaves your
///   device unencrypted, and the service never sees it. The service does see which
///   chat identities message each other, and when (the chat relay sees the same).
@MainActor enum InstantAlerts {
    static let enabledKey = "notifyInstantMessages"
    private static let origin = "https://parano1dworld.com"
    private static let tokenKey = "push.deviceToken.v1"
    private static let registeredKey = "push.registration.v1"
    private static let session = URLSession(configuration: .ephemeral, delegate: RejectRedirects(), delegateQueue: nil)

    /// Off by default. Needs both this setting and private-message alerts.
    static var enabled: Bool {
        UserDefaults.standard.bool(forKey: enabledKey)
            && UserDefaults.standard.bool(forKey: WalletActivityNotifications.messageKey) && blockedByConnection == false
    }
    private static var app: String { Bundle.main.bundleIdentifier == "com.koajent.parano1d.wallet" ? "wallet" : "testflight" }
    private static var apnsEnvironment: String {
        #if DEBUG
        return "development"
        #else
        return "production"
        #endif
    }
    /// Asks iOS for this device's push token when alerts are wanted.
    static func refreshToken() {
        if enabled || walletWanted || vaultWanted { UIApplication.shared.registerForRemoteNotifications() }
    }
    /// Turning alerts off: iOS invalidates the token, so the service drops it on the next alert.
    static func turnOff() {
        UserDefaults.standard.removeObject(forKey: registeredKey)
        // Build 40/239: instant wallet alerts use the same push token, so it is kept while that setting is on
        // or while this phone's addresses still have to be removed from the service.
        guard !UserDefaults.standard.bool(forKey: walletEnabledKey), UserDefaults.standard.dictionary(forKey: walletRegisteredKey) == nil,
              !UserDefaults.standard.bool(forKey: vaultEnabledKey), UserDefaults.standard.dictionary(forKey: vaultRegisteredKey) == nil else { return }
        UIApplication.shared.unregisterForRemoteNotifications()
        UserDefaults.standard.removeObject(forKey: tokenKey)
    }
    static func received(token: Data) {
        UserDefaults.standard.set(token.map { String(format: "%02x", $0) }.joined(), forKey: tokenKey)
        NotificationCenter.default.post(name: walletSyncNeeded, object: nil)
    }

    // MARK: Instant wallet alerts (build 40/239; owner, 3 Dec: "push alerts when fully closed, if toggled on in settings only")
    //
    // Off by default. Without it nothing about the wallets leaves the phone: alerts come only from checks this phone
    // makes itself. With it on, this phone sends its Apple push token and its wallet addresses (at most 8) to the
    // Parano1d World alert service, signed by the chat identity. The service reads those addresses' public history
    // about once a minute and sends a generic "Wallet activity" alert (no address, amount or transaction) when a new
    // incoming NOID payment appears. The service can therefore see that these addresses belong to one phone, plus the
    // phone's IP address at registration. It never receives keys. The phone still verifies everything itself.
    // Turning the setting off, or switching to Parano1d mode, removes the addresses from the service.
    static let walletEnabledKey = "notifyInstantWallet"
    static let walletSyncNeeded = Notification.Name("InstantAlertsWalletSyncNeeded")
    private static let walletRegisteredKey = "push.walletWatch.v1"
    static let walletLimit = 8
    /// The setting is on and the connection mode allows it (never in Parano1d mode or Offline mode).
    static var walletWanted: Bool {
        UserDefaults.standard.bool(forKey: walletEnabledKey) && !blockedByConnection && !NodeEndpoints.paranoid
    }
    /// The exact value both sides sign for a watch list: SHA-256 of "wallet-watch", the token and the sorted addresses.
    nonisolated static func walletTarget(token: String, addresses: [String]) -> String {
        SHA256.hash(data: Data((["wallet-watch", token] + addresses.sorted()).joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined()
    }
    private static var walletSyncRunning = false
    /// Brings the service in line with the setting. Safe to call often: it does nothing when nothing changed.
    /// Needs the wallet's unlocked session to sign; without one it waits for the next call.
    static func syncWallets(addresses: [String], context: LAContext?) async {
        guard !walletSyncRunning else { return }
        walletSyncRunning = true; defer { walletSyncRunning = false }
        let defaults = UserDefaults.standard, now = Date().timeIntervalSince1970
        let saved = defaults.dictionary(forKey: walletRegisteredKey)
        if walletWanted {
            let list = Array(addresses.filter { AddressValidator.valid($0) }.prefix(walletLimit)).sorted()
            guard !list.isEmpty, let context else { return }
            guard let token = defaults.string(forKey: tokenKey), (64...200).contains(token.count) else { refreshToken(); return }
            let target = walletTarget(token: token, addresses: list)
            if saved?["target"] as? String == target, saved?["app"] as? String == app,
               let at = saved?["at"] as? Double, now - at < 7 * 86400 { return }
            guard let auth = try? await WalletVault.shared.message(["op": "chat_push_auth", "purpose": "register", "target": target,
                                                                     "now_ms": UInt64(now * 1000)], context: context),
                  let id = auth["id"] as? String, let time = auth["time_ms"] as? String, let signature = auth["signature"] as? String else { return }
            let body: [String: Any] = ["id": id, "token": token, "app": app, "env": apnsEnvironment, "addresses": list, "time_ms": time, "signature": signature]
            guard await post("/push/v1/wallet/watch", body) else { return }
            defaults.set(["target": target, "app": app, "at": now, "token": token], forKey: walletRegisteredKey)
        } else if let saved, let token = saved["token"] as? String {
            // Setting off, or Parano1d mode: remove this phone's addresses from the service. Offline mode waits until
            // the phone is allowed to connect again; the service forgets them by itself after 60 days at the latest.
            guard !blockedByConnection, let context,
                  let auth = try? await WalletVault.shared.message(["op": "chat_push_auth", "purpose": "unregister",
                                                                     "target": walletTarget(token: token, addresses: []),
                                                                     "now_ms": UInt64(now * 1000)], context: context),
                  let id = auth["id"] as? String, let time = auth["time_ms"] as? String, let signature = auth["signature"] as? String,
                  await post("/push/v1/wallet/unwatch", ["id": id, "token": token, "time_ms": time, "signature": signature]) else { return }
            defaults.removeObject(forKey: walletRegisteredKey)
            if !defaults.bool(forKey: enabledKey), !defaults.bool(forKey: walletEnabledKey), !defaults.bool(forKey: vaultEnabledKey) {
                UIApplication.shared.unregisterForRemoteNotifications()
                defaults.removeObject(forKey: tokenKey)
            }
        }
    }
    /// True while the service still holds this phone's wallet addresses (shown in Settings).
    static var walletRegistered: Bool { UserDefaults.standard.dictionary(forKey: walletRegisteredKey) != nil }

    // MARK: Vault alerts (build 167; owner, 1 Jan)
    //
    // Off by default, and separate from the wallet alerts above. With it on, the same service also watches this phone's
    // vaults: each vault's current public address, the last block this phone checked and, while the owner's own call is
    // on its way, that call's public ID, so it rings nobody. A vault's address changes whenever NOID leaves it, so any
    // other spend at a watched address means the vault moved. The alert names no vault, amount or address, and repeats
    // until the app is opened and has checked the chain itself. No key, code, name or safe address is ever sent.
    static let vaultEnabledKey = "notifyInstantVault"
    static let vaultChanged = Notification.Name("InstantAlertsVaultChanged")
    private static let vaultRegisteredKey = "push.vaultWatch.v1"
    struct VaultWatch: Equatable { let address: String, since: UInt64; var mine: String? }
    static var vaultWanted: Bool { UserDefaults.standard.bool(forKey: vaultEnabledKey) && !blockedByConnection && !NodeEndpoints.paranoid }
    static var vaultRegistered: Bool { UserDefaults.standard.dictionary(forKey: vaultRegisteredKey) != nil }
    /// The exact value both sides sign: SHA-256 of "vault-watch", the token and one sorted line for each address.
    nonisolated static func vaultTarget(token: String, vaults: [VaultWatch]) -> String {
        digest((["vault-watch", token] + vaults.map { "\($0.address) \($0.since) \($0.mine ?? "-")" }.sorted()).joined(separator: "\n"))
    }
    private nonisolated static func digest(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
    private static var vaultSyncRunning = false, vaultSyncAgain = false
    /// Brings the service in line with the setting and the vaults. Does nothing when nothing changed.
    static func syncVaults(_ list: () async -> [VaultWatch], context: LAContext?) async {
        // A call that arrives while one is running is not lost: a new address must never stay unwatched.
        guard !vaultSyncRunning else { vaultSyncAgain = true; return }
        vaultSyncRunning = true; defer { vaultSyncRunning = false }
        repeat { vaultSyncAgain = false; await syncVaultsOnce(await vaultWanted ? list() : [], context: context) } while vaultSyncAgain
    }
    private static func syncVaultsOnce(_ found: [VaultWatch], context: LAContext?) async {
        let defaults = UserDefaults.standard, now = Date().timeIntervalSince1970, saved = defaults.dictionary(forKey: vaultRegisteredKey)
        let vaults = Array(found.filter { AddressValidator.valid($0.address) && $0.since > 0 }.prefix(walletLimit))
        if vaultWanted, !vaults.isEmpty {
            guard let context else { return }
            guard let token = defaults.string(forKey: tokenKey), (64...200).contains(token.count) else { refreshToken(); return }
            // The checked block moves all the time; only a new address, a call of the owner's or a new token matters.
            let key = digest(([token, app] + vaults.map { $0.address + " " + ($0.mine ?? "-") }.sorted()).joined(separator: "\n"))
            if saved?["key"] as? String == key, let at = saved?["at"] as? Double, now - at < 7 * 86400 { return }
            guard let signed = await sign("register", vaultTarget(token: token, vaults: vaults), context: context) else { return }
            let rows = vaults.map { v -> [String: Any] in v.mine.map { ["address": v.address, "since": v.since, "mine": $0] } ?? ["address": v.address, "since": v.since] }
            guard await post("/push/v1/vault/watch", signed.merging(["token": token, "app": app, "env": apnsEnvironment, "vaults": rows]) { a, _ in a }) else { return }
            defaults.set(["key": key, "at": now, "token": token], forKey: vaultRegisteredKey)
            NotificationCenter.default.post(name: vaultChanged, object: nil)
        } else if let token = saved?["token"] as? String {
            guard !blockedByConnection, let context, let signed = await sign("unregister", vaultTarget(token: token, vaults: []), context: context),
                  await post("/push/v1/vault/unwatch", signed.merging(["token": token]) { a, _ in a }) else { return }
            defaults.removeObject(forKey: vaultRegisteredKey)
            if !defaults.bool(forKey: enabledKey), !defaults.bool(forKey: walletEnabledKey), !defaults.bool(forKey: vaultEnabledKey), defaults.dictionary(forKey: walletRegisteredKey) == nil {
                UIApplication.shared.unregisterForRemoteNotifications(); defaults.removeObject(forKey: tokenKey)
            }
            NotificationCenter.default.post(name: vaultChanged, object: nil)
        }
    }
    /// A real alert over the real road, so the owner knows it works before it matters.
    static func testVaultAlert(context: LAContext) async -> Bool {
        guard vaultWanted, let token = UserDefaults.standard.string(forKey: tokenKey), let signed = await sign("register", digest("vault-test\n" + token), context: context) else { return false }
        return await post("/push/v1/vault/test", signed.merging(["token": token, "app": app, "env": apnsEnvironment]) { a, _ in a })
    }
    private static func sign(_ purpose: String, _ target: String, context: LAContext) async -> [String: Any]? {
        guard let auth = try? await WalletVault.shared.message(["op": "chat_push_auth", "purpose": purpose, "target": target, "now_ms": UInt64(Date().timeIntervalSince1970 * 1000)], context: context),
              let id = auth["id"] as? String, let time = auth["time_ms"] as? String, let signature = auth["signature"] as? String else { return nil }
        return ["id": id, "time_ms": time, "signature": signature]
    }

    /// Registers (or re-registers weekly) using a context the wallet already unlocked for chat.
    static func registerIfNeeded(context: LAContext) async {
        guard enabled, let token = UserDefaults.standard.string(forKey: tokenKey), (64...200).contains(token.count) else { return }
        let tokenHash = SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
        if let saved = UserDefaults.standard.dictionary(forKey: registeredKey), saved["token"] as? String == tokenHash,
           saved["app"] as? String == app, let at = saved["at"] as? Double, Date().timeIntervalSince1970 - at < 7 * 86400 { return }
        guard let auth = try? await WalletVault.shared.message(["op": "chat_push_auth", "purpose": "register", "target": tokenHash,
                                                                 "now_ms": UInt64(Date().timeIntervalSince1970 * 1000)], context: context),
              let id = auth["id"] as? String, let time = auth["time_ms"] as? String, let signature = auth["signature"] as? String else { return }
        let body: [String: Any] = ["id": id, "token": token, "app": app, "env": apnsEnvironment, "time_ms": time, "signature": signature]
        let app = self.app
        Task.detached {
            guard await post("/push/v1/register", body) else { return }
            await MainActor.run { UserDefaults.standard.set(["token": tokenHash, "app": app, "at": Date().timeIntervalSince1970], forKey: registeredKey) }
        }
    }

    /// After a private message is delivered: alert the recipient's device, if they registered one.
    static func ping(recipient: String, context: LAContext) async {
        guard UserDefaults.standard.bool(forKey: enabledKey), blockedByConnection == false,
              recipient.count == 64, !PrivateChatBlocks.contains(recipient),
              let auth = try? await WalletVault.shared.message(["op": "chat_push_auth", "purpose": "ping", "target": recipient,
                                                                 "now_ms": UInt64(Date().timeIntervalSince1970 * 1000)], context: context),
              let id = auth["id"] as? String, let time = auth["time_ms"] as? String, let signature = auth["signature"] as? String else { return }
        let body: [String: Any] = ["sender": id, "recipient": recipient, "time_ms": time, "signature": signature]
        Task.detached { _ = await post("/push/v1/ping", body) }
    }

    private nonisolated static func post(_ path: String, _ body: [String: Any]) async -> Bool {
        guard let url = URL(string: origin + path), let data = try? JSONSerialization.data(withJSONObject: body) else { return false }
        var request = URLRequest(url: url); request.httpMethod = "POST"; request.httpBody = data; request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard let (_, response) = try? await session.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }
    /// Offline mode never contacts the service.
    private static var blockedByConnection: Bool {
        UserDefaults.standard.bool(forKey: "offlineMode")
    }
}
