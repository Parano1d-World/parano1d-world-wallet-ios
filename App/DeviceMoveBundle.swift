import Foundation
import LocalAuthentication
import CryptoKit

/// What a move or backup carries (P1WMV1 bundle, version 1).
///
/// Shared sections, read and written by every Parano1d wallet (iOS, Android, Desktop, web):
/// - `wallets`: master keys with names, accounts, order and which one is selected;
/// - `contacts`: the signed contact invitations (each is checked again on the new device);
/// - `chats`: conversations as the signed, encrypted envelopes they arrived as;
/// - `address_book`, `profile` (avatar choices and chat card per wallet) and a few `settings`.
///
/// iOS-only section (`native`), sent only to another iPhone, iPad or Mac running this app, or kept in a backup file:
/// this app's own settings and records that have no shared format yet.
///
/// Never carried: Wallet Link site connections, paired mining computers, the app code, Face ID settings, push
/// registrations, the verified chain copy (each device checks the chain itself), pending payment journals, cold
/// signer state, and any website's own login.
enum DeviceMoveBundle {
    static let kind = "p1w-bundle"

    /// Settings worth carrying (this app's names). Anything not listed stays on the old device.
    static let settingKeys: [String] = [
        "appearance", "displayStyle", "autoLockSeconds", "hideBalances", "asset.tokenNames.v1", "assets.hidden.v1",
        "chat.allowRequests.v1", "chat.autoTranslate.v1", "chat.blockedContacts.v1", "chat.paranoidMode.v1", "chat.publicSeenCursor.v1",
        "chat.rules.accepted.v1", "chatOnlineDeliveryEnabled", "communityBlockedIdentities.v1", "contacts.favorites.v1",
        "home.nfts.collapsedCollections.v1", "home.nfts.columns", "home.nfts.expanded", "home.nfts.grid", "home.tokens.expanded",
        "nft.collectionNames.v1", "nft.gallery.columns", "nft.gallery.grid", "lock.codeRain.v1", "livePrices", "externalHistory", "externalMedia",
        "privacy.level.v1", "privacy.mediaBeforeParanoid.v1", "privacy.serverLookups.v1", "privacy.walletViaNodes.v1",
        "node.paranoidMode.v1", "node.extraEndpoints.v1", "node.directPeerSubmission.v1", "deviceNodeEnabled", "gatewayEnabled", "gatewayConfiguration",
        "protection.appVPN.enabled.v1", "send.layout.v2", "send.contactCategoriesVisible", "trade.limits.v1", "wallet.keyPassphrase.everyApproval.v1",
        "watch.confirmPhoneSends.v1", "watch.sendsEnabled.v1", "watch.declinedInvoices.v1", "mining.layout.tiles", "notifyWhileAppOpen",
        "meshRelayEnabled", "mesh.helpNearby.v1", "payment.timing.v1",
    ]
    static let avatarFields = ["mode", "monogram", "character", "nft", "symbol", "color"]
    /// Records kept in the encrypted on-device store that move too.
    static let protectedKeys = ["send.recent.v1", "giftcards.made.v1"]
    /// Folders of records with no shared format yet (Application Support). Payment journals, the verified chain copy,
    /// caches and crash reports are never in this list.
    static let nativeFolders = ["PeerAvatars", "ChatRequests", "ChatReceipts", "VerifiedReceipts", "PaymentReceipts", "PublicModeration", "MessagingProfiles"]
    static let nativeLimit = 64 * 1024 * 1024

    struct Summary: Equatable {
        var wallets = 0
        var contacts = 0
        var conversations = 0
        var messages = 0
        var addresses = 0
        var settings = 0
        var files = 0
        var keyPassphrase = false
        var watchOnly: String? = nil
        var notes: [String] = []
    }

    // MARK: Build (old device)

    static func appVersion() -> String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?") + " (" + (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?") + ")"
    }
    static func sha(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
    static func support() throws -> URL { try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true) }

    /// `native` is true when the receiver is this app (another iPhone, iPad or Mac) or for a backup file.
    static func build(context: LAContext, native: Bool, includeChats: Bool) async throws -> Data {
        var bundle: [String: Any] = ["v": 1, "kind": kind, "created_ms": Int64(Date().timeIntervalSince1970 * 1000),
                                     "source": ["platform": "ios", "edition": Edition.isPublic ? "official" : "internal", "app": appVersion()]]
        let defaults = UserDefaults.standard
        var roots: [String] = []
        if let package = try await WalletVault.shared.movePackage(context: context) {
            for (key, value) in package { bundle[key] = value }
            roots = (package["wallets"] as? [[String: Any]] ?? []).compactMap { $0["address"] as? String }
        } else if let watch = defaults.string(forKey: "watchAddress"), AddressValidator.valid(watch) {
            bundle["watch_only"] = [watch]
        }
        let contacts = try await ContactBook.shared.load()
        bundle["contacts"] = contacts.map { ["invitation": $0.invitation, "approved_ms": Int64($0.approvedAt.timeIntervalSince1970 * 1000)] as [String: Any] }
        bundle["favorite_contacts"] = Array(ContactFavorites.read(defaults.string(forKey: ContactFavorites.storageKey) ?? "[]")).sorted()
        if includeChats { bundle["chats"] = try await MessageArchive.shared.exportPortable() }
        var book: [[String: Any]] = [], profile: [String: Any] = [:]
        for root in roots {
            let entries = try await WalletAddressBook.shared.load(root: root)
            let categories = try await WalletAddressBook.shared.categories(root: root)
            if !entries.isEmpty || !categories.isEmpty {
                book.append(["root": root,
                             "entries": entries.map { e -> [String: Any] in
                                 var row: [String: Any] = ["address": e.address, "name": e.name, "favorite": e.favorite, "icon": e.icon, "category": e.category]
                                 if let id = e.contactID { row["contact"] = id }
                                 return row },
                             "categories": categories.map { ["name": $0.name, "icon": $0.icon] }])
            }
            var avatar: [String: String] = [:]
            for field in avatarFields { if let value = defaults.string(forKey: "profile.avatar.\(field).\(root)") { avatar[field] = value } }
            var item: [String: Any] = [:]
            if !avatar.isEmpty { item["avatar"] = avatar }
            if let card = try? await MessagingProfileStore.shared.invitation(for: root) { item["chat_invitation"] = card }
            if !item.isEmpty { profile[root] = item }
        }
        bundle["address_book"] = book
        bundle["profile"] = profile
        var settings: [String: Any] = [:]
        if let appearance = defaults.string(forKey: "appearance") { settings["appearance"] = appearance }
        settings["hide_balances"] = defaults.bool(forKey: "hideBalances")
        if let level = defaults.string(forKey: "privacy.level.v1") { settings["privacy_level"] = level }
        settings["chat_auto_translate"] = defaults.bool(forKey: "chat.autoTranslate.v1")
        bundle["settings"] = settings
        if native { bundle["native"] = try nativeSection(roots: roots) }
        guard JSONSerialization.isValidJSONObject(bundle) else { throw AppFailure("The move couldn't be prepared.") }
        let data = try JSONSerialization.data(withJSONObject: bundle, options: [.sortedKeys])
        guard data.count <= DeviceMove.maxBundle else { throw AppFailure("There's too much to move at once. Move without chat history, then move the chats by file.") }
        return data
    }

    private static func nativeSection(roots: [String]) throws -> [String: Any] {
        let defaults = UserDefaults.standard
        var stored: [String: String] = [:]
        func keep(_ key: String) {
            guard let value = defaults.object(forKey: key),
                  let data = try? PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0), data.count <= 256 * 1024 else { return }
            stored[key] = data.base64EncodedString()
        }
        for key in settingKeys { keep(key) }
        for root in roots { for field in avatarFields { keep("profile.avatar.\(field).\(root)") } }
        var protected: [String: String] = [:]
        for key in protectedKeys { if let data = ProtectedStore.shared.data(forKey: key), data.count <= 1024 * 1024 { protected[key] = data.base64EncodedString() } }
        var files: [[String: String]] = [], total = 0
        let base = try support()
        for folder in nativeFolders {
            let url = base.appendingPathComponent(folder, isDirectory: true)
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: url.path) else { continue }
            for name in names.sorted() where safeName(name) {
                let file = url.appendingPathComponent(name)
                var directory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: file.path, isDirectory: &directory), !directory.boolValue,
                      let data = try? Data(contentsOf: file), data.count <= 8 * 1024 * 1024 else { continue }
                total += data.count
                guard total <= nativeLimit else { break }
                files.append(["path": folder + "/" + name, "data": data.base64EncodedString()])
            }
        }
        return ["platform": "ios", "defaults": stored, "protected": protected, "files": files]
    }

    /// A plain file name: letters, digits, dot, dash and underscore, not starting with a dot.
    static func safeName(_ name: String) -> Bool {
        (1...200).contains(name.utf8.count) && name.first != "." && !name.contains("..") &&
            name.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 45 || $0 == 46 || $0 == 95 }
    }

    // MARK: Read and apply (new device)

    /// Checks the outline of a bundle before anything is saved.
    static func parse(_ data: Data) throws -> [String: Any] {
        guard data.count <= DeviceMove.maxBundle, let bundle = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              (bundle["v"] as? NSNumber)?.intValue == 1, bundle["kind"] as? String == kind else {
            throw AppFailure("This isn't a Parano1d move, or it's from a newer app version. Update this app and try again. Nothing was imported.")
        }
        return bundle
    }
    /// A short description of what a bundle holds, shown before the person imports it.
    static func preview(_ bundle: [String: Any]) -> Summary {
        var s = Summary()
        s.wallets = (bundle["wallets"] as? [Any])?.count ?? 0
        s.contacts = (bundle["contacts"] as? [Any])?.count ?? 0
        let chats = bundle["chats"] as? [[String: Any]] ?? []
        s.conversations = chats.reduce(0) { $0 + Set((($1["packets"] as? [[String: Any]]) ?? []).compactMap { $0["contact"] as? String }).count }
        s.messages = chats.reduce(0) { $0 + (($1["packets"] as? [Any])?.count ?? 0) }
        s.addresses = (bundle["address_book"] as? [[String: Any]] ?? []).reduce(0) { $0 + (($1["entries"] as? [Any])?.count ?? 0) }
        s.keyPassphrase = bundle["key_passphrase"] as? Bool ?? false
        s.watchOnly = (bundle["watch_only"] as? [String])?.first
        return s
    }

    /// Saves a checked bundle: wallets first (if they fail, nothing else is saved), then everything else. Data this
    /// device already has is never replaced: contacts, messages, addresses and settings are only added.
    /// Returns the wallets' summary for the caller to show once the person is done (so the screen isn't swapped
    /// out from under them mid-move).
    @MainActor static func apply(_ bundle: [String: Any], wallet: WalletState, context: LAContext) async throws -> (Summary, WalletSummary?) {
        var s = Summary()
        var opened: WalletSummary? = nil
        let defaults = UserDefaults.standard
        if bundle["wallets"] != nil {
            opened = try await WalletVault.shared.importMoved(bundle, context: context)
            s.wallets = (bundle["wallets"] as? [Any])?.count ?? 0
            s.keyPassphrase = bundle["key_passphrase"] as? Bool ?? false
        } else if let watch = (bundle["watch_only"] as? [String])?.first, AddressValidator.valid(watch), wallet.localWallet == nil {
            try? wallet.saveAddress(watch); s.watchOnly = watch
        }
        // Contacts: each signed invitation is checked again here.
        for row in (bundle["contacts"] as? [[String: Any]] ?? []).prefix(250) {
            guard let invitation = row["invitation"] as? String, invitation.utf8.count <= 4096 else { continue }
            do {
                let checked = try await ConnectedContact.inspect(invitation)
                let approved = (row["approved_ms"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) } ?? checked.approvedAt
                try await ContactBook.shared.approve(ConnectedContact(id: checked.id, name: checked.name, address: checked.address, boxKey: checked.boxKey,
                                                                      invitation: checked.invitation, approvedAt: approved))
                s.contacts += 1
            } catch { s.notes.append(L10n.f("A contact couldn't be added: %@", error.localizedDescription)) }
        }
        if let favorites = bundle["favorite_contacts"] as? [String] {
            var current = ContactFavorites.read(defaults.string(forKey: ContactFavorites.storageKey) ?? "[]")
            current.formUnion(favorites.filter { $0.count == 64 && Data(hex: $0)?.count == 32 }.prefix(250))
            if let data = try? JSONEncoder().encode(Array(current).sorted()), let text = String(data: data, encoding: .utf8) { defaults.set(text, forKey: ContactFavorites.storageKey) }
        }
        if let chats = bundle["chats"] as? [[String: Any]] {
            do {
                try await MessageArchive.shared.importPortable(chats)
                let preview = Self.preview(["chats": chats])
                s.conversations = preview.conversations; s.messages = preview.messages
            } catch { s.notes.append(L10n.f("Some chat history couldn't be added: %@", error.localizedDescription)) }
        }
        for item in (bundle["address_book"] as? [[String: Any]] ?? []).prefix(16) {
            guard let root = item["root"] as? String, AddressValidator.valid(root) else { continue }
            for row in (item["categories"] as? [[String: Any]] ?? []).prefix(30) {
                guard let name = row["name"] as? String, let icon = row["icon"] as? String else { continue }
                try? await WalletAddressBook.shared.saveCategory(SavedContactCategory(name: name, icon: icon), root: root)
            }
            let existing = Set(((try? await WalletAddressBook.shared.load(root: root)) ?? []).map(\.address))
            for row in (item["entries"] as? [[String: Any]] ?? []).prefix(250) {
                guard let address = row["address"] as? String, !existing.contains(address), let name = row["name"] as? String else { continue }
                let entry = SavedWalletAddress(address: address, name: name, favorite: row["favorite"] as? Bool ?? false,
                                               icon: (row["icon"] as? String).flatMap { ContactIcon.valid($0) ? $0 : nil } ?? "initials",
                                               category: String((row["category"] as? String ?? "").prefix(40)), contactID: row["contact"] as? String)
                do { try await WalletAddressBook.shared.save(entry, root: root); s.addresses += 1 } catch {}
            }
        }
        for (root, value) in (bundle["profile"] as? [String: Any] ?? [:]).prefix(16) {
            guard AddressValidator.valid(root), let item = value as? [String: Any] else { continue }
            for (field, text) in (item["avatar"] as? [String: String] ?? [:]) where avatarFields.contains(field) && text.count <= 200 {
                let key = "profile.avatar.\(field).\(root)"
                if defaults.object(forKey: key) == nil { defaults.set(text, forKey: key) }
            }
            if let card = item["chat_invitation"] as? String, (try? await MessagingProfileStore.shared.invitation(for: root)) == nil {
                try? await MessagingProfileStore.shared.save(card, for: root)
            }
        }
        if let settings = bundle["settings"] as? [String: Any] {
            if let appearance = settings["appearance"] as? String, ["system", "light", "dark"].contains(appearance), defaults.object(forKey: "appearance") == nil { defaults.set(appearance, forKey: "appearance") }
            if let hide = settings["hide_balances"] as? Bool, defaults.object(forKey: "hideBalances") == nil { defaults.set(hide, forKey: "hideBalances") }
        }
        if let native = bundle["native"] as? [String: Any], native["platform"] as? String == "ios" {
            s.settings = applyNative(native, roots: (bundle["wallets"] as? [[String: Any]] ?? []).compactMap { $0["address"] as? String }, files: &s.files)
        }
        return (s, opened)
    }

    private static func applyNative(_ native: [String: Any], roots: [String], files: inout Int) -> Int {
        let defaults = UserDefaults.standard
        var allowed = Set(settingKeys)
        for root in roots where AddressValidator.valid(root) { for field in avatarFields { allowed.insert("profile.avatar.\(field).\(root)") } }
        var count = 0
        for (key, text) in native["defaults"] as? [String: String] ?? [:] where allowed.contains(key) && defaults.object(forKey: key) == nil {
            guard let data = Data(base64Encoded: text), data.count <= 256 * 1024,
                  let value = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) else { continue }
            defaults.set(value, forKey: key); count += 1
        }
        for (key, text) in native["protected"] as? [String: String] ?? [:] where protectedKeys.contains(key) && ProtectedStore.shared.data(forKey: key) == nil {
            if let data = Data(base64Encoded: text), data.count <= 1024 * 1024 { ProtectedStore.shared.set(data, forKey: key) }
        }
        guard let base = try? support() else { return count }
        var total = 0
        for row in (native["files"] as? [[String: String]] ?? []).prefix(20_000) {
            guard let path = row["path"], let text = row["data"] else { continue }
            let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 2, nativeFolders.contains(parts[0]), safeName(parts[1]), let data = Data(base64Encoded: text), data.count <= 8 * 1024 * 1024 else { continue }
            total += data.count
            guard total <= nativeLimit else { break }
            var folder = base.appendingPathComponent(parts[0], isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
            var values = URLResourceValues(); values.isExcludedFromBackup = true; try? folder.setResourceValues(values)
            let file = folder.appendingPathComponent(parts[1])
            guard !FileManager.default.fileExists(atPath: file.path) else { continue }
            if (try? data.write(to: file, options: [.atomic, .completeFileProtection])) != nil { files += 1 }
        }
        return count
    }
}
