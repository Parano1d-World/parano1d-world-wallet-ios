import Foundation
import Security
import LocalAuthentication
import CryptoKit

struct WalletAccount: Codable, Identifiable, Equatable {
    let index: UInt32
    let address: String
    var name: String
    var knownUsed: Bool
    var id: UInt32 { index }
}
struct StoredWallet: Codable {
    var version: Int
    let scheme: String
    let master: Data
    let address: String
    let created: Date
    var recoveryVerified: Bool
    var accounts: [WalletAccount]? = nil
    var selectedIndex: UInt32? = nil
    var displayName: String? = nil
    func validate() throws {
        guard (version == 1 || version == 2), scheme == "parano1d-master-entropy-v1", master.count == 32,
              AddressValidator.valid(address) else { throw AppFailure("Unsupported or damaged local wallet. Do not overwrite it.") }
        if version == 2 { guard accounts != nil, selectedIndex != nil else { throw AppFailure("The account registry is missing. Do not overwrite it.") } }
        if let displayName { guard Self.validName(displayName) else { throw AppFailure("Wallet name is invalid. Existing data was not replaced.") } }
    }
    static func validName(_ name: String) -> Bool {
        name == name.trimmingCharacters(in: .whitespacesAndNewlines) && !name.isEmpty && name.count <= 40 &&
        !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    }
}
struct WalletSummary {
    let address: String
    let recoveryVerified: Bool
    var accounts: [WalletAccount] = []
    var selectedIndex: UInt32 = 0
    var profiles: [WalletProfile] = []
    var selectedRoot: String = ""
    var defaultRoot: String = ""
}
struct WalletProfile: Identifiable, Equatable {
    let address: String
    let name: String
    var hidden: Bool = false
    /// This key's saved wallets (public addresses and names only), so the Wallets page can list every key at once.
    var accounts: [WalletAccount] = []
    var id: String { address }
    /// A key that never saved a wallet list has exactly its first wallet, which shares the key's address.
    static func listed(_ stored: [WalletAccount]?, root: String) -> [WalletAccount] {
        let accounts: [WalletAccount] = stored ?? []
        if accounts.isEmpty { return [WalletAccount(index: 0, address: root, name: "Wallet 1", knownUsed: false)] }
        return accounts.sorted { $0.knownUsed == $1.knownUsed ? $0.index < $1.index : $0.knownUsed }
    }
}
private struct WalletPortfolio: Codable {
    let version: Int
    let originAddress: String
    var selectedRoot: String
    var wallets: [StoredWallet]
    var displayOrder: [String]? = nil
    var hiddenRoots: [String]? = nil
    var defaultRoot: String? = nil
    func validate() throws {
        guard version == 1, wallets.count > 0, wallets.count <= 16,
              wallets.first?.address == originAddress,
              Set(wallets.map(\.address)).count == wallets.count,
              wallets.contains(where: { $0.address == selectedRoot }) else {
            throw AppFailure("Wallet list is damaged. Existing data was not replaced.")
        }
        for wallet in wallets { try wallet.validate() }
        let roots = Set(wallets.map(\.address))
        if let displayOrder {
            guard displayOrder.count == wallets.count, Set(displayOrder) == roots else { throw AppFailure("Wallet display order is damaged. Existing data was not replaced.") }
        }
        if let hiddenRoots {
            guard Set(hiddenRoots).count == hiddenRoots.count, Set(hiddenRoots).isSubset(of: roots), hiddenRoots.count < wallets.count else { throw AppFailure("Hidden wallet list is damaged. Existing data was not replaced.") }
        }
        if let defaultRoot { guard roots.contains(defaultRoot) else { throw AppFailure("Default wallet is missing. Existing data was not replaced.") } }
    }
    var orderedRoots: [String] { displayOrder ?? wallets.map(\.address) }
    var effectiveDefault: String { defaultRoot ?? selectedRoot }
}
protocol WalletRecordStorage {
    func read(context: LAContext) throws -> Data?
    func insert(_ bytes: Data, context: LAContext) throws
    func update(_ bytes: Data, context: LAContext) throws
    func delete() throws
}
struct KeychainWalletStorage: WalletRecordStorage {
    private var identity: [String: Any] { [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.koajent.parano1d.wallet.v1", kSecAttrAccount as String: "primary", kSecAttrSynchronizable as String: false] }
    /// The wallet record as the rest of the app sees it: opened with the key passphrase when it is sealed (build 68).
    func read(context: LAContext) throws -> Data? {
        guard let raw = try readRaw(context: context) else { return nil }
        guard KeySeal.isSealed(raw) else { return raw }
        if !KeySeal.enabled { UserDefaults.standard.set(true, forKey: KeySeal.enabledKey) }
        let header = try KeySeal.header(raw)
        guard let key = KeySeal.current(for: header) else { throw AppFailure(KeySeal.requiredMessage) }
        return try KeySeal.open(raw, key: key)
    }
    /// The stored bytes exactly as kept in the Keychain (sealed or not).
    func readRaw(context: LAContext) throws -> Data? {
        if let record = try AlternateWalletProtection.envelope() { return try AlternateWalletProtection.open(record,context:context) }
        return try readLegacy(context:context)
    }
    func readLegacy(context: LAContext) throws -> Data? {
        var query = identity
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecUseAuthenticationContext as String] = context
        // A PIN attempt must never silently fall through to the legacy
        // device-presence item and open a second Face ID prompt.
        if context.isCredentialSet(.applicationPassword) {
            query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = result as? Data else { throw AppFailure("Wallet storage could not be opened (\(status)). Existing data was not replaced.") }
        return bytes
    }
    func insert(_ bytes: Data, context: LAContext) throws {
        guard try AlternateWalletProtection.envelope() == nil else { throw AppFailure("A wallet already exists. Unlock it instead of replacing it.") }
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .userPresence, &error) else { throw AppFailure("Enable a device passcode to protect the wallet.") }
        var query = identity
        query[kSecAttrAccessControl as String] = access
        query[kSecValueData as String] = bytes
        query[kSecUseAuthenticationContext as String] = context
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw AppFailure(status == errSecDuplicateItem ? "A wallet already exists. Unlock it instead of creating another." : "Wallet could not be saved (\(status)).") }
        // A new wallet starts without a key passphrase; clear any leftover flag so later saves aren't refused.
        KeySeal.forget(); UserDefaults.standard.removeObject(forKey: KeySeal.enabledKey)
    }
    /// Every change to a sealed wallet is sealed again; nothing is ever written back in the clear while the passphrase is on.
    func update(_ bytes: Data, context: LAContext) throws {
        if let sealing = KeySeal.sealing() {
            var sealed = try KeySeal.seal(bytes, key: sealing.key, header: sealing.header)
            defer { sealed.resetBytes(in: 0..<sealed.count) }
            try updateRaw(sealed, context: context); return
        }
        guard !KeySeal.enabled else { throw AppFailure(KeySeal.requiredMessage) }
        try updateRaw(bytes, context: context)
    }
    func updateRaw(_ bytes: Data, context: LAContext) throws {
        if try AlternateWalletProtection.envelope() != nil { try AlternateWalletProtection.update(bytes,context:context); return }
        var query = identity; query[kSecUseAuthenticationContext as String] = context
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: bytes] as CFDictionary)
        guard status == errSecSuccess else { throw AppFailure("Wallet update failed (\(status)).") }
    }
    func delete() throws {
        try deleteLegacy()
        try AlternateWalletProtection.delete()
        KeySeal.forget(); UserDefaults.standard.removeObject(forKey: KeySeal.enabledKey)
    }
    func deleteLegacy() throws {
        let status = SecItemDelete(identity as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw AppFailure("Local wallet key deletion failed (\(status)). Keep the app locked and retry.")
        }
    }
}
/// A non-secret tombstone survives loss of the passcode-bound Keychain record.
/// It prevents a missing secret from silently becoming a new wallet.
protocol WalletIdentityStorage {
    var expectedAddress: String? { get }
    func remember(_ address: String) throws
    func forget() throws
}
struct PersistentWalletIdentity: WalletIdentityStorage {
    private let key = "localWalletExpectedAddress.v1"
    var expectedAddress: String? { UserDefaults.standard.string(forKey: key) }
    func remember(_ address: String) throws {
        if let existing = expectedAddress, existing != address {
            throw AppFailure("Recovery address does not match this device's original wallet.")
        }
        UserDefaults.standard.set(address, forKey: key)
        guard expectedAddress == address else { throw AppFailure("Wallet identity could not be saved. Do not deposit funds.") }
    }
    func forget() throws {
        UserDefaults.standard.removeObject(forKey: key)
        guard expectedAddress == nil else { throw AppFailure("Wallet identity could not be removed.") }
    }
}
/// Serializes creation/recovery; Keychain's unique primary record is authoritative.
/// No destructive replace/reset API is exposed. No iCloud Keychain synchronization.
actor WalletVault {
    static let shared = WalletVault()
    private let storage: WalletRecordStorage
    private let identity: WalletIdentityStorage
    private let core = NativeCore.shared
    private var busy = false
    init(storage: WalletRecordStorage = KeychainWalletStorage(), identity: WalletIdentityStorage = PersistentWalletIdentity()) { self.storage = storage; self.identity = identity }
    var hasRecordedIdentity: Bool { identity.expectedAddress != nil }
    func hasPINAccess() throws -> Bool { try AlternateWalletProtection.hasPIN() }
    func enablePINAccess(code: String, context: LAContext) throws {
        try enter(); defer { busy = false }
        guard let keychain = storage as? KeychainWalletStorage else { throw AppFailure("App-code access is unavailable for this wallet storage.") }
        let pin = LAContext()
        defer { pin.setCredential(nil,type:.applicationPassword); pin.invalidate() }
        guard pin.setCredential(Data(code.utf8),type:.applicationPassword) else { throw AppFailure("App-code protection is unavailable.") }
        if try AlternateWalletProtection.envelope() != nil {
            try AlternateWalletProtection.changePIN(context:context,newPINContext:pin)
        } else if let bytes = try keychain.readLegacy(context:context) {
            // Validate existing wallet structure before migrating its exact bytes.
            _ = try readPortfolio(context)
            try AlternateWalletProtection.create(bytes,deviceContext:context,pinContext:pin)
            try keychain.deleteLegacy()
        }
    }
    func finishPINAccess(context: LAContext) throws {
        try enter(); defer { busy = false }
        try AlternateWalletProtection.finishPINChange(context:context)
    }
    func revokePINAccess(context: LAContext) throws {
        try enter(); defer { busy = false }
        try AlternateWalletProtection.revokePIN(context:context)
    }

    /// Allows an explicit, authenticated restart only when the protected item
    /// really is missing. It never deletes an existing wallet or pending payment.
    func forgetMissingIdentity(context: LAContext) async throws {
        try enter(); defer { busy = false }
        guard let expected = identity.expectedAddress else { throw AppFailure("No missing wallet identity to reset.") }
        guard try storage.read(context: context) == nil else { throw AppFailure("A wallet is stored on this device. Open it or import another key instead.") }
        try await ensureNoUnresolvedPayment(root: expected)
        try identity.forget()
        guard identity.expectedAddress == nil else { throw AppFailure("The old identity could not be cleared.") }
    }
    /// Called only by the persisted app-code lockout policy. The identity
    /// marker remains, so a new wallet cannot silently replace this one.
    func eraseLocalSecretAfterLockout() throws {
        try enter(); defer { busy = false }
        try storage.delete()
    }
    // MARK: key passphrase (build 68)
    /// Unlock: derives the passphrase key for this record and keeps it in memory until the wallet locks.
    func openKeySeal(_ passphrase: String, context: LAContext) async throws {
        guard let keychain = storage as? KeychainWalletStorage, let raw = try keychain.readRaw(context: context) else { return }
        guard KeySeal.isSealed(raw) else { return }
        try await KeySeal.start(passphrase, sealed: raw)
    }
    /// Turns the key passphrase on, or changes it. Writes the sealed record, reads it back and checks it opens to the
    /// exact same bytes before keeping it; on any mismatch the previous record is put back.
    func setKeyPassphrase(_ passphrase: String, context: LAContext) async throws {
        try enter(); defer { busy = false }
        guard let keychain = storage as? KeychainWalletStorage else { throw AppFailure("The key passphrase is unavailable for this wallet storage.") }
        guard let before = try keychain.readRaw(context: context) else { throw AppFailure("Create or restore a wallet first.") }
        if KeySeal.isSealed(before) { guard KeySeal.recentlyConfirmed else { throw AppFailure("Enter your current key passphrase first.") } }
        guard var plain = try keychain.read(context: context) else { throw AppFailure("Create or restore a wallet first.") }
        defer { plain.resetBytes(in: 0..<plain.count) }
        _ = try readPortfolio(context)
        // Build 99/296 (owner 14 Dec): a pending payment no longer blocks this. Its signed bytes are already saved and
        // are re-sent and settled without the key; the record is still written, read back and restored on any mismatch.
        let header = KeySeal.newHeader()
        let key = try await KeySeal.derive(passphrase, header: header)
        let sealed = try KeySeal.seal(plain, key: key, header: header)
        try keychain.updateRaw(sealed, context: context)
        guard let back = try? keychain.readRaw(context: context), back == sealed, (try? KeySeal.open(back, key: key)) == plain else {
            try? keychain.updateRaw(before, context: context)
            throw AppFailure("The key passphrase couldn't be saved. Your wallet was left as it was.")
        }
        KeySeal.remember(key, header: header); KeySeal.spendConfirmation()
        UserDefaults.standard.set(true, forKey: KeySeal.enabledKey)
    }
    /// Turns it off (never on a cold signer). Same write, read-back and restore as turning it on.
    func removeKeyPassphrase(context: LAContext) async throws {
        try enter(); defer { busy = false }
        guard UserDefaults.standard.string(forKey: ColdWallet.roleKey) != "signer" else { throw AppFailure("A cold signer always keeps its key passphrase.") }
        guard KeySeal.recentlyConfirmed else { throw AppFailure("Enter your current key passphrase first.") }
        guard let keychain = storage as? KeychainWalletStorage, let before = try keychain.readRaw(context: context), KeySeal.isSealed(before),
              var plain = try keychain.read(context: context) else { throw AppFailure("The key passphrase isn't on.") }
        defer { plain.resetBytes(in: 0..<plain.count) }
        // Build 99/296 (owner 14 Dec): a pending payment no longer blocks this. Its signed bytes are already saved and
        // are re-sent and settled without the key; the record is still written, read back and restored on any mismatch.
        try keychain.updateRaw(plain, context: context)
        guard let back = try? keychain.readRaw(context: context), back == plain else {
            try? keychain.updateRaw(before, context: context)
            throw AppFailure("The key passphrase couldn't be turned off. Your wallet was left as it was.")
        }
        KeySeal.forget(); UserDefaults.standard.set(false, forKey: KeySeal.enabledKey)
    }
    /// Forgotten key passphrase: removes only this phone's sealed copy after device authentication, so the wallet can
    /// be restored from its recovery key. The recorded identity stays, so only the same wallet can be restored.
    func eraseForForgottenPassphrase(context: LAContext) async throws {
        try enter(); defer { busy = false }
        guard let keychain = storage as? KeychainWalletStorage, let raw = try keychain.readRaw(context: context), KeySeal.isSealed(raw) else {
            throw AppFailure("This wallet has no key passphrase.")
        }
        if let root = identity.expectedAddress { try await ensureNoUnresolvedPayment(root: root) }
        try storage.delete()
    }
    func message(_ request:[String:Any],context:LAContext) async throws -> [String:Any] {
        try enter();defer { busy=false }
        guard let op=request["op"] as? String,["chat_profile","chat_group_seal","chat_seal","chat_seal_invoice","chat_seal_payment","chat_seal_receipt","chat_open","chat_open_archived","chat_open_saved","chat_inbox_auth","chat_push_auth"].contains(op) else {throw AppFailure("Unsupported messaging operation.")}
        guard let record=try read(context),record.recoveryVerified else {throw AppFailure("Unlock your wallet and verify its recovery backup first.")}
        var checked=request
        if op=="chat_seal_payment" {checked["journal_directory"]=try PaymentStorage.directory(root:record.address).path}
        return try await core.call(checked,master:record.master)
    }
    private func enter() throws { guard !busy else { throw AppFailure("A wallet operation is already in progress.") }; busy = true }
    private func readPortfolio(_ context: LAContext) throws -> WalletPortfolio? {
        guard var bytes = try storage.read(context: context) else { return nil }
        defer { bytes.resetBytes(in: 0..<bytes.count) }
        let decoder = JSONDecoder()
        let portfolio: WalletPortfolio
        if let object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any], object["wallets"] != nil {
            portfolio = try decoder.decode(WalletPortfolio.self, from: bytes)
        } else {
            let legacy = try decoder.decode(StoredWallet.self, from: bytes)
            try legacy.validate()
            portfolio = WalletPortfolio(version: 1, originAddress: legacy.address, selectedRoot: legacy.address, wallets: [legacy])
        }
        try portfolio.validate()
        try identity.remember(portfolio.originAddress)
        return portfolio
    }
    private func read(_ context: LAContext) throws -> StoredWallet? {
        guard let portfolio = try readPortfolio(context) else { return nil }
        return portfolio.wallets.first(where: { $0.address == portfolio.selectedRoot })
    }
    private func writePortfolio(_ portfolio: WalletPortfolio, context: LAContext) throws {
        try portfolio.validate()
        var data = try JSONEncoder().encode(portfolio)
        defer { data.resetBytes(in: 0..<data.count) }
        try storage.update(data, context: context)
    }
    private func persist(_ wallet: StoredWallet, context: LAContext, insert: Bool) throws {
        if !insert, var portfolio = try readPortfolio(context) {
            guard let index = portfolio.wallets.firstIndex(where: { $0.address == portfolio.selectedRoot }), wallet.address == portfolio.selectedRoot else {
                throw AppFailure("Selected wallet changed. No changes were saved.")
            }
            portfolio.wallets[index] = wallet
            try writePortfolio(portfolio, context: context)
            return
        }
        var data = try JSONEncoder().encode(wallet)
        defer { data.resetBytes(in: 0..<data.count) }
        if insert { try storage.insert(data, context: context) } else { try storage.update(data, context: context) }
    }
    /// Where the person approved a payment. The wallet core refuses to sign without one,
    /// and a Watch approval must carry exactly what the Watch showed.
    enum ApprovalSource: String { case phone, watch }
    func authorizePayment(_ request:[String:Any],source:ApprovalSource,context:LAContext) async throws -> [String:Any] {
        try enter();defer{busy=false}
        guard let record=try read(context),record.recoveryVerified else{throw AppFailure("Complete recovery verification first.")}
        let selected=try await accountSummary(record)
        guard request["owner"] as? String==selected.address else{throw AppFailure("Selected account changed; review again.")}
        var input=request;input["op"]="payment_authorize";input["approval_source"]=source.rawValue;input["account_index"]=selected.selectedIndex
        input["journal_directory"]=try PaymentStorage.directory(root:record.address).path
        return try await core.call(input,master:record.master)
    }
    /// Build 61/257: a cold signer's approval. Same wallet core review and signing as any payment; only the record goes
    /// to its own folder (see ColdWallet.signingDirectory), because a phone that never goes online can't settle it.
    func authorizeColdPayment(_ request:[String:Any],context:LAContext) async throws -> [String:Any] {
        try enter();defer{busy=false}
        guard let record=try read(context),record.recoveryVerified else{throw AppFailure("Complete recovery verification first.")}
        let selected=try await accountSummary(record)
        guard request["owner"] as? String==selected.address,let review=request["review_id"] as? String else{throw AppFailure("Selected account changed; review again.")}
        // Build 68: a cold signer signs only with its key passphrase, typed again for this signature.
        guard KeySeal.enabled,KeySeal.recentlyConfirmed else{throw AppFailure("Enter your key passphrase to sign. Nothing was signed.")}
        KeySeal.spendConfirmation()
        var input=request;input["op"]="payment_authorize";input["approval_source"]=ApprovalSource.phone.rawValue;input["account_index"]=selected.selectedIndex
        input["journal_directory"]=try ColdWallet.signingDirectory(reviewID:review).path
        return try await core.call(input,master:record.master)
    }
    /// Build 148: a wallet proof that approves one device key for the names service. The core builds the message from
    /// this wallet's own address and signs a payment that can't be mined; nothing is journaled or sent.
    func walletProof(deviceKey:String,context:LAContext) async throws -> [String:Any] {
        try enter();defer{busy=false}
        guard let record=try read(context),record.recoveryVerified else{throw AppFailure("Complete recovery verification first.")}
        let selected=try await accountSummary(record)
        return try await core.call(["op":"wallet_proof","device_key":deviceKey,"account_index":selected.selectedIndex,"expected_address":selected.address],master:record.master)
    }
    /// Build 169: the same free proof over an @name's payment details. The core builds the message itself.
    func detailsProof(name:String,request:String,hash:String,holder:String,context:LAContext) async throws -> [String:Any] {
        try enter();defer{busy=false}
        guard let record=try read(context),record.recoveryVerified else{throw AppFailure("Complete recovery verification first.")}
        let selected=try await accountSummary(record)
        guard selected.address==holder else{throw AppFailure("Selected wallet changed; review again.")}
        return try await core.call(["op":"wallet_proof","details":["name":name,"request":request,"hash":hash],"account_index":selected.selectedIndex,"expected_address":selected.address],master:record.master)
    }
    /// Guardian Vault (1 Jan 2027): a vault's own address key, from this wallet's recovery key at a number no ordinary
    /// account can have. Restoring the wallet restores it.
    func guardianKey(index:UInt64,root:String,code:String?=nil,context:LAContext) async throws -> String {
        try enter();defer{busy=false}
        guard let record=try read(context),record.recoveryVerified else{throw AppFailure("Complete recovery verification first.")}
        guard record.address==root else{throw AppFailure("Selected wallet changed; review again.")}
        var request:[String:Any]=["op":"guardian_key","vault_index":index];if let code {request["vault_code"]=code}
        guard let address=try await core.call(request,master:record.master)["address"] as? String else{throw AppFailure("Missing address.")}
        return address
    }
    /// Signs exactly the reviewed vault call. `opener`: the heir's or safe's address, when an ordinary wallet account
    /// opens a vault after its check-in date; any account saved on this phone may be the one.
    func guardianSign(plan:[String:Any],txid:String,root:String?,index:UInt64?,code:String?=nil,opener:[String]?,pay:Bool=false,context:LAContext) async throws -> [String:Any] {
        try enter();defer{busy=false}
        guard let portfolio=try readPortfolio(context) else{throw AppFailure("Complete recovery verification first.")}
        if let opener {
            for record in portfolio.wallets where record.recoveryVerified {
                let accounts=record.accounts ?? [.init(index:0,address:record.address,name:"Wallet 1",knownUsed:false)]
                for account in accounts where account.index<=100_000 && opener.first==account.address {
                    return try await core.call(["op":pay ? "guardian_pay_sign" : "guardian_recover_sign","plan":plan,"approved_txid":txid,"account_index":account.index],master:record.master)
                }
            }
            throw AppFailure("The wallet that can open this vault isn't on this phone.")
        }
        guard let root,let index,let record=portfolio.wallets.first(where:{$0.address==root}),record.recoveryVerified else{throw AppFailure("This phone can only watch this vault.")}
        var request:[String:Any]=["op":"guardian_sign","plan":plan,"approved_txid":txid,"vault_index":index];if let code {request["vault_code"]=code}
        return try await core.call(request,master:record.master)
    }
    func authorizeNative(_ request:[String:Any],context:LAContext) async throws -> [String:Any] {
        try enter();defer{busy=false}
        guard let record=try read(context),record.recoveryVerified else{throw AppFailure("Complete recovery verification first.")}
        let selected=try await accountSummary(record)
        guard let operation=request["operation"] as? [String:Any],let plan=operation["native_plan"] as? [String:Any],plan["owner"] as? String==selected.address else{throw AppFailure("Selected wallet changed; review again.")}
        var input=request;input["op"]="authorize";input["account_index"]=selected.selectedIndex
        input["journal_directory"]=try PaymentStorage.directory(root:record.address).path
        return try await core.call(input,master:record.master)
    }
    private func accountSummary(_ record: StoredWallet) async throws -> WalletSummary {
        let accounts = record.accounts ?? [.init(index: 0, address: record.address, name: "Wallet 1", knownUsed: false)]
        guard !accounts.isEmpty, accounts.count <= 128, Set(accounts.map(\.index)).count == accounts.count,
              accounts.contains(where: { $0.index == 0 && $0.address == record.address }) else { throw AppFailure("Wallet account registry is damaged. Do not overwrite it.") }
        for account in accounts {
            guard account.index <= 100000, StoredWallet.validName(account.name),
                  try await core.address(master: record.master, index: account.index) == account.address else { throw AppFailure("An account does not match this master key.") }
        }
        let selected = record.selectedIndex ?? 0
        guard let active = accounts.first(where: { $0.index == selected }) else { throw AppFailure("Selected account is missing.") }
        return .init(address: active.address, recoveryVerified: record.recoveryVerified,
                     accounts: accounts.sorted { $0.knownUsed == $1.knownUsed ? $0.index < $1.index : $0.knownUsed }, selectedIndex: selected)
    }
    private func decoratedSummary(_ record: StoredWallet, context: LAContext) async throws -> WalletSummary {
        let portfolio = try readPortfolio(context)
        var result = try await accountSummary(record)
        if let portfolio {
            result.profiles = portfolio.orderedRoots.compactMap { root in
                guard let index = portfolio.wallets.firstIndex(where: { $0.address == root }) else { return nil }
                let wallet = portfolio.wallets[index]
                return WalletProfile(address: root, name: wallet.displayName ?? "Wallet \(index + 1)", hidden: portfolio.hiddenRoots?.contains(root) == true,
                                     accounts: WalletProfile.listed(wallet.accounts, root: root))
            }
            result.defaultRoot = portfolio.effectiveDefault
        }
        result.selectedRoot = portfolio?.selectedRoot ?? record.address
        return result
    }
    private func saveAccounts(_ input: StoredWallet, context: LAContext) async throws -> WalletSummary {
        var record = input
        record.version = 2
        record.selectedIndex = record.selectedIndex ?? 0
        _ = try await accountSummary(record)
        try persist(record, context: context, insert: false)
        guard let saved = try read(context), saved.selectedIndex == record.selectedIndex,
              saved.accounts == record.accounts else { throw AppFailure("Account changes could not be verified in storage.") }
        return try await decoratedSummary(saved, context: context)
    }
    func addAccount(context: LAContext) async throws -> WalletSummary {
        try enter(); defer { busy = false }
        guard var record = try read(context), record.recoveryVerified else { throw AppFailure("Verify your recovery backup first.") }
        let current = try await accountSummary(record)
        guard current.accounts.count < 128 else { throw AppFailure("This build supports up to 128 saved accounts.") }
        let next = (current.accounts.map(\.index).max() ?? 0) + 1
        guard next <= 100000 else { throw AppFailure("Account derivation limit reached.") }
        let address = try await core.address(master: record.master, index: next)
        record.accounts = current.accounts + [.init(index: next, address: address, name: "Wallet \(next + 1)", knownUsed: false)]
        record.selectedIndex = next
        return try await saveAccounts(record, context: context)
    }
    func selectAccount(_ index: UInt32, context: LAContext) async throws -> WalletSummary {
        try enter(); defer { busy = false }
        guard var record = try read(context), record.recoveryVerified else { throw AppFailure("Verify your recovery backup first.") }
        record.accounts = try await accountSummary(record).accounts
        guard record.accounts!.contains(where: { $0.index == index }) else { throw AppFailure("Unknown account.") }
        record.selectedIndex = index
        return try await saveAccounts(record, context: context)
    }
    func renameAccount(_ index: UInt32, to name: String, context: LAContext) async throws -> WalletSummary {
        try enter(); defer { busy = false }
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard StoredWallet.validName(clean) else { throw AppFailure("Enter a wallet name of 1–40 characters without control characters.") }
        guard var record = try read(context), record.recoveryVerified else { throw AppFailure("Verify your recovery backup first.") }
        var accounts = try await accountSummary(record).accounts
        guard let position = accounts.firstIndex(where: { $0.index == index }) else { throw AppFailure("Unknown account.") }
        accounts[position].name = clean
        record.accounts = accounts
        return try await saveAccounts(record, context: context)
    }
    func renameWallet(_ root: String, to name: String, context: LAContext) async throws -> WalletSummary {
        try enter(); defer { busy = false }
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard StoredWallet.validName(clean) else { throw AppFailure("Enter a wallet name of 1–40 characters without control characters.") }
        guard var portfolio = try readPortfolio(context),
              let position = portfolio.wallets.firstIndex(where: { $0.address == root }),
              portfolio.wallets[position].recoveryVerified else { throw AppFailure("Unlock and verify that wallet's recovery backup first.") }
        portfolio.wallets[position].displayName = clean
        try writePortfolio(portfolio, context: context)
        guard let saved = try readPortfolio(context),
              saved.wallets.first(where: { $0.address == root })?.displayName == clean,
              let selected = saved.wallets.first(where: { $0.address == saved.selectedRoot }) else {
            throw AppFailure("Wallet name could not be verified in protected storage.")
        }
        return try await decoratedSummary(selected, context: context)
    }
    func setDefaultWallet(_ root: String, context: LAContext) async throws -> WalletSummary {
        try enter(); defer { busy = false }
        guard var portfolio = try readPortfolio(context),
              let record = portfolio.wallets.first(where: { $0.address == root && $0.recoveryVerified }),
              portfolio.hiddenRoots?.contains(root) != true else { throw AppFailure("Select a visible wallet with a verified backup as your default.") }
        portfolio.defaultRoot = root
        portfolio.selectedRoot = root
        try writePortfolio(portfolio, context: context)
        guard let saved = try readPortfolio(context), saved.defaultRoot == root, saved.selectedRoot == root else { throw AppFailure("Default wallet change was not saved.") }
        return try await decoratedSummary(record, context: context)
    }
    func moveWallet(_ root: String, by offset: Int, context: LAContext) async throws -> WalletSummary {
        try enter(); defer { busy = false }
        guard var portfolio = try readPortfolio(context), let selected = portfolio.wallets.first(where: { $0.address == portfolio.selectedRoot }) else { throw AppFailure("No saved wallet.") }
        var order = portfolio.orderedRoots
        guard let index = order.firstIndex(of: root), (index + offset) >= 0, (index + offset) < order.count else { throw AppFailure("Wallet cannot move in that direction.") }
        order.swapAt(index, index + offset)
        portfolio.displayOrder = order
        try writePortfolio(portfolio, context: context)
        guard try readPortfolio(context)?.orderedRoots == order else { throw AppFailure("Wallet order was not saved.") }
        return try await decoratedSummary(selected, context: context)
    }
    func setWalletHidden(_ root: String, hidden: Bool, context: LAContext) async throws -> WalletSummary {
        try enter(); defer { busy = false }
        guard var portfolio = try readPortfolio(context), portfolio.wallets.contains(where: { $0.address == root }) else { throw AppFailure("This wallet is not stored on this device.") }
        var hiddenRoots = portfolio.hiddenRoots ?? []
        if hidden {
            guard root != portfolio.effectiveDefault else { throw AppFailure("Choose a different default before hiding this wallet.") }
            guard root != portfolio.selectedRoot else { throw AppFailure("Switch to another wallet before hiding this one.") }
            if !hiddenRoots.contains(root) { hiddenRoots.append(root) }
        } else { hiddenRoots.removeAll { $0 == root } }
        guard hiddenRoots.count < portfolio.wallets.count else { throw AppFailure("At least one wallet must remain visible.") }
        portfolio.hiddenRoots = hiddenRoots
        try writePortfolio(portfolio, context: context)
        guard let saved = try readPortfolio(context), saved.hiddenRoots?.contains(root) == hidden,
              let selected = saved.wallets.first(where: { $0.address == saved.selectedRoot }) else { throw AppFailure("Wallet visibility was not saved.") }
        return try await decoratedSummary(selected, context: context)
    }
    func candidates(start: UInt32, context: LAContext) async throws -> [WalletAccount] {
        try enter(); defer { busy = false }
        guard let record = try read(context), record.recoveryVerified, start <= 99981 else { throw AppFailure("Unlock a verified wallet and choose a supported scan range.") }
        _ = try await accountSummary(record)
        var result: [WalletAccount] = []
        for index in start..<(start + 20) {
            let address = try await core.address(master: record.master, index: index)
            result.append(.init(index: index, address: address, name: "Wallet \(index + 1)", knownUsed: false))
        }
        return result
    }
    func rememberUsed(_ found: [WalletAccount], context: LAContext) async throws -> WalletSummary {
        try enter(); defer { busy = false }
        guard var record = try read(context), record.recoveryVerified else { throw AppFailure("Verify recovery first.") }
        var saved = try await accountSummary(record).accounts
        for account in found {
            guard account.index <= 100000, try await core.address(master: record.master, index: account.index) == account.address else { throw AppFailure("Discovered account identity mismatch.") }
            if let i = saved.firstIndex(where: { $0.index == account.index }) { saved[i].knownUsed = true }
            else { var used = account; used.knownUsed = true; saved.append(used) }
        }
        record.accounts = saved
        // On recovery, open the first discovered used account if the current account is unused.
        if !(saved.first(where: { $0.index == (record.selectedIndex ?? 0) })?.knownUsed ?? false), let first = saved.filter({ $0.knownUsed }).min(by: { $0.index < $1.index }) { record.selectedIndex = first.index }
        return try await saveAccounts(record, context: context)
    }
    func summary(context: LAContext) async throws -> WalletSummary? {
        try enter(); defer { busy = false }
        guard var portfolio = try readPortfolio(context) else { return nil }
        // Reopen the last active wallet (owner, 19 Dec). The default wallet is only the fallback when the last one is gone.
        // A new key whose backup isn't confirmed yet doesn't reopen by itself, so nobody deposits into it by mistake.
        let last = portfolio.wallets.first(where: { $0.address == portfolio.selectedRoot })
        let lastHidden = portfolio.hiddenRoots?.contains(portfolio.selectedRoot) == true
        if last == nil || lastHidden || last?.recoveryVerified != true,
           let preferred = portfolio.defaultRoot, preferred != portfolio.selectedRoot, portfolio.wallets.contains(where: { $0.address == preferred }) {
            portfolio.selectedRoot = preferred
            try writePortfolio(portfolio, context: context)
        }
        guard let record = portfolio.wallets.first(where: { $0.address == portfolio.selectedRoot }) else { throw AppFailure("Selected wallet is missing.") }
        let derived = try await core.address(master: record.master)
        guard derived == record.address else { throw AppFailure("Stored address does not match wallet secret. Wallet remains locked.") }
        return try await decoratedSummary(record, context: context)
    }
    func create(context: LAContext) async throws -> WalletSummary {
        try enter(); defer { busy = false }
        // Idempotent: repeated taps/restarts resume the existing wallet.
        if let existing = try read(context) {
            guard try await core.address(master: existing.master) == existing.address else { throw AppFailure("Stored wallet identity is damaged. Do not overwrite it.") }
            return try await decoratedSummary(existing, context: context)
        }
        guard identity.expectedAddress == nil else { throw AppFailure("An existing wallet's protected secret is missing. Recover its original master key; creating a replacement is blocked.") }
        var master = Data(count: 32)
        defer { master.resetBytes(in: 0..<master.count) }
        let status = master.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        guard status == errSecSuccess else { throw AppFailure("Secure random generation failed.") }
        let address = try await core.address(master: master)
        let record = StoredWallet(version: 1, scheme: "parano1d-master-entropy-v1", master: master, address: address, created: Date(), recoveryVerified: false)
        try record.validate()
        try persist(record, context: context, insert: true)
        guard let saved = try read(context), saved.master == master, saved.address == address else { throw AppFailure("Saved wallet could not be verified. Do not deposit funds.") }
        return try await decoratedSummary(saved, context: context)
    }
    /// Build 170: a brand-new wallet's key was in a screenshot, so that key is forgotten and another is made in its place.
    /// Refuses anything but the selected wallet whose backup was never confirmed: a key that may guard money is never lost here.
    func replaceNew(_ address: String, context: LAContext) async throws -> WalletSummary {
        guard !busy, let portfolio = try readPortfolio(context), portfolio.selectedRoot == address,
              let old = portfolio.wallets.first(where: { $0.address == address }), !old.recoveryVerified else {
            throw AppFailure("Only a new wallet that isn't finished can get a new key.")
        }
        let alone = portfolio.wallets.count == 1
        guard alone || (address != portfolio.originAddress && portfolio.wallets.first(where: { $0.address == portfolio.originAddress })?.recoveryVerified == true) else {
            throw AppFailure("Only a new wallet that isn't finished can get a new key.")
        }
        _ = try await removeWallet(address, context: context)
        let made = try await (alone ? create(context: context) : createAdditional(context: context))
        guard made.address != address, !made.recoveryVerified else { throw AppFailure("The new wallet could not be verified in protected storage. Do not deposit funds.") }
        return made
    }
    func createAdditional(context: LAContext) async throws -> WalletSummary {
        try enter(); defer { busy = false }
        guard var portfolio = try readPortfolio(context),
              portfolio.wallets.first(where: { $0.address == portfolio.selectedRoot })?.recoveryVerified == true else {
            throw AppFailure("Verify the selected wallet's backup before creating another wallet.")
        }
        guard portfolio.wallets.count < 16 else { throw AppFailure("This device supports up to 16 separate master keys.") }
        var master = Data(count: 32)
        defer { master.resetBytes(in: 0..<master.count) }
        let status = master.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        guard status == errSecSuccess else { throw AppFailure("Secure random generation failed.") }
        let address = try await core.address(master: master)
        guard !portfolio.wallets.contains(where: { $0.master == master || $0.address == address }) else { throw AppFailure("Wallet identity collision. Nothing was saved.") }
        let record = StoredWallet(version: 1, scheme: "parano1d-master-entropy-v1", master: master,
                                  address: address, created: Date(), recoveryVerified: false,
                                  displayName: "Wallet \(portfolio.wallets.count + 1)")
        try record.validate()
        if portfolio.defaultRoot == nil { portfolio.defaultRoot = portfolio.selectedRoot }
        portfolio.wallets.append(record)
        if portfolio.displayOrder != nil { portfolio.displayOrder?.append(address) }
        portfolio.selectedRoot = address
        try writePortfolio(portfolio, context: context)
        guard let saved = try readPortfolio(context), saved.selectedRoot == address,
              let selected = saved.wallets.first(where: { $0.address == address && $0.master == master && !$0.recoveryVerified }) else {
            throw AppFailure("The new wallet could not be verified in protected storage. Do not deposit funds.")
        }
        return try await decoratedSummary(selected, context: context)
    }
    /// Gift card keys come from this wallet's master key, one per card number, so the giver can take back an
    /// unclaimed card, also after restoring the wallet on another phone. One-way (HMAC-SHA-256): a card's key
    /// never reveals the master key or another card's key.
    nonisolated static func giftKey(master: Data, index: UInt32) -> Data {
        var message = Data("parano1d-gift-card-key-v1".utf8)
        message.append(contentsOf: withUnsafeBytes(of: index.bigEndian) { Array($0) })
        return Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: master)))
    }
    /// The keys for the given card numbers of the wallet `root`. Kept in memory by the caller only.
    func giftCardKeys(_ indexes: [UInt32], root: String, context: LAContext) async throws -> [Data] {
        try enter(); defer { busy = false }
        guard indexes.count <= 50, indexes.allSatisfy({ $0 <= 1_000_000 }) else { throw AppFailure("Unsupported gift card number.") }
        guard let record = try read(context), record.address == root else { throw AppFailure("Switch to the wallet that made this card first.") }
        guard record.recoveryVerified else { throw AppFailure("Verify your recovery backup first.") }
        guard try await core.address(master: record.master) == record.address else { throw AppFailure("Wallet identity mismatch.") }
        return indexes.map { Self.giftKey(master: record.master, index: $0) }
    }
    func revealKey(context: LAContext) async throws -> String {
        try enter(); defer { busy = false }
        guard let record = try read(context) else { throw AppFailure("No local wallet.") }
        guard try await core.address(master: record.master) == record.address else { throw AppFailure("Stored wallet identity does not match its secret. Recovery display is blocked.") }
        return record.master.map { String(format: "%02x", $0) }.joined()
    }
    func verify(keyHex: String, context: LAContext) async throws -> WalletSummary {
        try enter(); defer { busy = false }
        guard var record = try read(context) else { throw AppFailure("No local wallet.") }
        _ = try await core.call(["op": "check_key", "key_hex": keyHex], master: record.master)
        guard try await core.address(master: record.master) == record.address else { throw AppFailure("Stored wallet identity does not match its secret.") }
        record.recoveryVerified = true
        try persist(record, context: context, insert: false)
        guard let saved = try read(context), saved.recoveryVerified, saved.master == record.master, saved.address == record.address else { throw AppFailure("Backup verification could not be saved. Please try again; your wallet has not been replaced.") }
        return try await decoratedSummary(saved, context: context)
    }
    func recover(keyHex: String, name: String? = nil, context: LAContext) async throws -> WalletSummary {
        try await recover(request: ["op": "recover_key", "key_hex": keyHex], name: name, context: context)
    }
    private func recover(request: [String: Any], name: String?, context: LAContext) async throws -> WalletSummary {
        try enter(); defer { busy = false }
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard trimmedName.isEmpty || StoredWallet.validName(trimmedName) else { throw AppFailure("Enter a wallet name of 1–40 characters without control characters.") }
        let recovered = try await core.call(request)
        guard let encoded = recovered["master_hex"] as? String, var master = Data(hex: encoded), let address = recovered["address"] as? String else { throw AppFailure("Recovery failed.") }
        defer { master.resetBytes(in: 0..<master.count) }
        guard try await core.address(master: master) == address else { throw AppFailure("Recovered key address mismatch.") }
        if var portfolio = try readPortfolio(context) {
            if portfolio.defaultRoot == nil {
                let currentVerified = portfolio.wallets.first(where: { $0.address == portfolio.selectedRoot })?.recoveryVerified == true
                portfolio.defaultRoot = currentVerified ? portfolio.selectedRoot : address
            }
            if let index = portfolio.wallets.firstIndex(where: { $0.address == address && $0.master == master }) {
                // A correct key completes an interrupted backup and selects its wallet.
                portfolio.wallets[index].recoveryVerified = true
            } else {
                guard portfolio.wallets.count < 16 else { throw AppFailure("This device supports up to 16 separate master keys.") }
                guard !portfolio.wallets.contains(where: { $0.address == address || $0.master == master }) else { throw AppFailure("Wallet identity collision. Nothing was imported.") }
                let added = StoredWallet(version: 1, scheme: "parano1d-master-entropy-v1", master: master,
                                         address: address, created: Date(), recoveryVerified: true,
                                         displayName: trimmedName.isEmpty ? nil : trimmedName)
                try added.validate()
                portfolio.wallets.append(added)
                if portfolio.displayOrder != nil { portfolio.displayOrder?.append(address) }
            }
            portfolio.selectedRoot = address
            portfolio.hiddenRoots?.removeAll { $0 == address }
            try writePortfolio(portfolio, context: context)
            guard let saved = try readPortfolio(context), saved.selectedRoot == address,
                  let selected = saved.wallets.first(where: { $0.address == address && $0.master == master && $0.recoveryVerified }) else {
                throw AppFailure("Imported wallet could not be verified in protected storage.")
            }
            return try await decoratedSummary(selected, context: context)
        }
        if let expected = identity.expectedAddress, expected != address {
            throw AppFailure("The saved wallet key is missing. Recover the original wallet, or explicitly reset its device marker before adding a different wallet.")
        }
        let record = StoredWallet(version: 1, scheme: "parano1d-master-entropy-v1", master: master, address: address, created: Date(), recoveryVerified: true,
                                  displayName: trimmedName.isEmpty ? nil : trimmedName)
        try record.validate(); try persist(record, context: context, insert: true)
        guard let saved = try read(context), saved.master == master else { throw AppFailure("Recovered wallet failed storage verification.") }
        return try await decoratedSummary(saved, context: context)
    }
    func importAdditional(keyHex: String, name: String? = nil, context: LAContext) async throws -> WalletSummary {
        try await recover(keyHex: keyHex, name: name, context: context)
    }
    // MARK: Move to another device (P1WMV1, 12 Dec 2026)

    /// Every wallet on this device in the shared move format: master keys with their names, accounts and order.
    /// Only for the encrypted move or backup, after a fresh approval. Refused on a cold signer (its key never goes
    /// over a connection) and while any payment may still settle. Nil for a watch-only device.
    func movePackage(context: LAContext) async throws -> [String: Any]? {
        try enter(); defer { busy = false }
        guard UserDefaults.standard.string(forKey: ColdWallet.roleKey) != "signer" else {
            throw AppFailure("A cold signer's key never leaves it over a connection. On the new device, restore it from its written recovery key instead.")
        }
        guard let portfolio = try readPortfolio(context) else { return nil }
        for item in portfolio.wallets { try await ensureNoUnresolvedPayment(root: item.address) }
        let hidden = Set(portfolio.hiddenRoots ?? [])
        let wallets: [[String: Any]] = portfolio.wallets.map { wallet in
            var item: [String: Any] = ["master_hex": wallet.master.map { String(format: "%02x", $0) }.joined(), "address": wallet.address,
                                       "verified": wallet.recoveryVerified, "hidden": hidden.contains(wallet.address),
                                       "created_ms": Int64(wallet.created.timeIntervalSince1970 * 1000)]
            if let name = wallet.displayName { item["name"] = name }
            if let accounts = wallet.accounts {
                item["accounts"] = accounts.map { ["index": Int($0.index), "address": $0.address, "name": $0.name, "used": $0.knownUsed] as [String: Any] }
            }
            if let selected = wallet.selectedIndex { item["selected_account"] = Int(selected) }
            return item
        }
        return ["wallets": wallets, "selected": portfolio.selectedRoot, "default": portfolio.effectiveDefault,
                "order": portfolio.orderedRoots, "key_passphrase": KeySeal.enabled]
    }

    /// Reads and checks wallets from a move or backup. Every master key must produce its stated address, and every
    /// account its stated address, in the wallet core, or nothing is imported.
    private func movedWallets(_ package: [String: Any]) async throws -> [StoredWallet] {
        guard let list = package["wallets"] as? [[String: Any]], (1...16).contains(list.count) else { throw AppFailure("The moved wallet list is damaged. Nothing was imported.") }
        var result: [StoredWallet] = []
        for item in list {
            guard let hex = item["master_hex"] as? String, hex.count == 64, let master = Data(hex: hex), master.count == 32,
                  let address = item["address"] as? String, AddressValidator.valid(address) else { throw AppFailure("A moved wallet is damaged. Nothing was imported.") }
            guard try await core.address(master: master) == address else { throw AppFailure("A moved wallet's key doesn't match its address. Nothing was imported.") }
            let name = (item["name"] as? String).flatMap { StoredWallet.validName($0) ? $0 : nil }
            var accounts: [WalletAccount]? = nil
            if let rows = item["accounts"] as? [[String: Any]] {
                guard (1...128).contains(rows.count) else { throw AppFailure("A moved wallet's accounts are damaged. Nothing was imported.") }
                accounts = try rows.map { row -> WalletAccount in
                    guard let index = (row["index"] as? NSNumber)?.intValue, (0...100_000).contains(index), let account = row["address"] as? String,
                          let label = row["name"] as? String else { throw AppFailure("A moved wallet's accounts are damaged. Nothing was imported.") }
                    return WalletAccount(index: UInt32(index), address: account, name: label, knownUsed: row["used"] as? Bool ?? false)
                }
            }
            let selected = (item["selected_account"] as? NSNumber).map { UInt32(truncatingIfNeeded: $0.intValue) }
            let created = (item["created_ms"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) } ?? Date()
            let record = StoredWallet(version: accounts == nil ? 1 : 2, scheme: "parano1d-master-entropy-v1", master: master, address: address,
                                      created: created, recoveryVerified: item["verified"] as? Bool ?? false,
                                      accounts: accounts, selectedIndex: accounts == nil ? nil : (selected ?? 0), displayName: name)
            try record.validate()
            _ = try await accountSummary(record)
            guard !result.contains(where: { $0.address == address || $0.master == master }) else { throw AppFailure("The moved wallet list repeats a wallet. Nothing was imported.") }
            result.append(record)
        }
        return result
    }

    /// Saves wallets from a move or backup. On a device without a wallet, the whole list becomes this device's
    /// wallets, in the same order. On a device that already has wallets, only wallets it doesn't have yet are added;
    /// nothing it holds is replaced or removed.
    func importMoved(_ package: [String: Any], context: LAContext) async throws -> WalletSummary {
        try enter(); defer { busy = false }
        let incoming = try await movedWallets(package)
        let roots = incoming.map(\.address)
        if var portfolio = try readPortfolio(context) {
            for wallet in incoming where !portfolio.wallets.contains(where: { $0.address == wallet.address }) {
                guard portfolio.wallets.count < 16 else { throw AppFailure("This device supports up to 16 separate master keys. Nothing more was added.") }
                guard !portfolio.wallets.contains(where: { $0.master == wallet.master }) else { throw AppFailure("Wallet identity collision. Nothing was imported.") }
                portfolio.wallets.append(wallet)
                if portfolio.displayOrder != nil { portfolio.displayOrder?.append(wallet.address) }
            }
            try writePortfolio(portfolio, context: context)
            guard let saved = try readPortfolio(context), incoming.allSatisfy({ w in saved.wallets.contains { $0.address == w.address && $0.master == w.master } }),
                  let selected = saved.wallets.first(where: { $0.address == saved.selectedRoot }) else {
                throw AppFailure("The moved wallets couldn't be checked in protected storage.")
            }
            return try await decoratedSummary(selected, context: context)
        }
        let origin = roots[0]
        if let expected = identity.expectedAddress, expected != origin {
            throw AppFailure("This device still remembers a different wallet. Use Settings › Security › Delete data first, then move again.")
        }
        let selectedRoot = (package["selected"] as? String).flatMap { roots.contains($0) ? $0 : nil } ?? origin
        let defaultRoot = (package["default"] as? String).flatMap { roots.contains($0) ? $0 : nil }
        let order = (package["order"] as? [String]).flatMap { $0.count == roots.count && Set($0) == Set(roots) ? $0 : nil }
        let rows = package["wallets"] as? [[String: Any]] ?? []
        var hidden = incoming.enumerated().filter { pair in pair.offset < rows.count && (rows[pair.offset]["hidden"] as? Bool) == true }.map { $0.element.address }
        hidden.removeAll { $0 == selectedRoot }
        let portfolio = WalletPortfolio(version: 1, originAddress: origin, selectedRoot: selectedRoot, wallets: incoming,
                                        displayOrder: order, hiddenRoots: hidden.isEmpty || hidden.count >= incoming.count ? nil : hidden, defaultRoot: defaultRoot)
        try portfolio.validate()
        var data = try JSONEncoder().encode(portfolio)
        defer { data.resetBytes(in: 0..<data.count) }
        try storage.insert(data, context: context)
        guard let saved = try readPortfolio(context), saved.wallets.map(\.address) == roots,
              zip(saved.wallets, incoming).allSatisfy({ $0.0.master == $0.1.master }),
              let selected = saved.wallets.first(where: { $0.address == saved.selectedRoot }) else {
            throw AppFailure("The moved wallets couldn't be checked in protected storage. Do not send funds until you restore from your recovery key.")
        }
        return try await decoratedSummary(selected, context: context)
    }
    func selectWallet(_ root: String, context: LAContext) async throws -> WalletSummary {
        try enter(); defer { busy = false }
        guard var portfolio = try readPortfolio(context), let record = portfolio.wallets.first(where: { $0.address == root }) else {
            throw AppFailure("This wallet is not stored on this device.")
        }
        guard try await core.address(master: record.master) == record.address else { throw AppFailure("Wallet identity mismatch.") }
        if portfolio.defaultRoot == nil { portfolio.defaultRoot = portfolio.selectedRoot }
        portfolio.selectedRoot = root
        portfolio.hiddenRoots?.removeAll { $0 == root }
        try writePortfolio(portfolio, context: context)
        guard try readPortfolio(context)?.selectedRoot == root else { throw AppFailure("Wallet selection was not saved.") }
        return try await decoratedSummary(record, context: context)
    }
    /// Build 72 ("Delete my data"): refuses while any wallet on this phone has a payment that may still settle.
    func ensureNothingUnsettled(context: LAContext) async throws {
        guard let portfolio = try readPortfolio(context) else { return }
        for item in portfolio.wallets { try await ensureNoUnresolvedPayment(root: item.address) }
    }
    private func ensureNoUnresolvedPayment(root: String) async throws {
        let directory = try PaymentStorage.directory(root: root)
        let response = try await core.call(["op": "payment_pending", "journal_directory": directory.path])
        if let pending = response["pending"] as? [String: Any],
           !["cancelled", "finalized", "expired"].contains(pending["state"] as? String ?? "") {
            throw AppFailure("Resolve this wallet's pending payment before removing it.")
        }
    }
    /// Removes a locally stored imported key. The original key is retained
    /// while any other profile exists so identity recovery remains possible.
    func removeWallet(_ root: String, context: LAContext) async throws -> WalletSummary? {
        try enter(); defer { busy = false }
        guard var portfolio = try readPortfolio(context), portfolio.wallets.contains(where: { $0.address == root }) else {
            throw AppFailure("This wallet is not stored on this device.")
        }
        guard root != portfolio.originAddress || portfolio.wallets.count == 1 else {
            throw AppFailure("Remove imported wallets first. The original recovery identity must remain until this is the last wallet.")
        }
        try await ensureNoUnresolvedPayment(root: root)
        if portfolio.wallets.count == 1 {
            try storage.delete()
            try identity.forget()
            guard try storage.read(context: context) == nil else { throw AppFailure("Local wallet deletion could not be verified.") }
            return nil
        }
        portfolio.wallets.removeAll { $0.address == root }
        portfolio.displayOrder?.removeAll { $0 == root }
        portfolio.hiddenRoots?.removeAll { $0 == root }
        if portfolio.defaultRoot == root {
            portfolio.defaultRoot = portfolio.originAddress
            portfolio.hiddenRoots?.removeAll { $0 == portfolio.originAddress }
        }
        if portfolio.selectedRoot == root { portfolio.selectedRoot = portfolio.originAddress }
        try writePortfolio(portfolio, context: context)
        guard let saved = try readPortfolio(context), saved.wallets.count == portfolio.wallets.count,
              !saved.wallets.contains(where: { $0.address == root }),
              let selected = saved.wallets.first(where: { $0.address == saved.selectedRoot }) else {
            throw AppFailure("Wallet removal could not be verified in protected storage.")
        }
        return try await decoratedSummary(selected, context: context)
    }
    func removeAccount(_ index: UInt32, context: LAContext) async throws -> WalletSummary {
        try enter(); defer { busy = false }
        guard index != 0, var record = try read(context), record.recoveryVerified else {
            throw AppFailure("Only additional accounts can be removed here.")
        }
        let accounts = try await accountSummary(record).accounts
        guard accounts.contains(where: { $0.index == index }) else { throw AppFailure("Unknown account.") }
        try await ensureNoUnresolvedPayment(root: record.address)
        record.accounts = accounts.filter { $0.index != index }
        if record.selectedIndex == index { record.selectedIndex = 0 }
        return try await saveAccounts(record, context: context)
    }
}
