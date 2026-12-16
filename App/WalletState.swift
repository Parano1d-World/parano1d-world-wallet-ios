import SwiftUI
import LocalAuthentication

struct AppFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}
@MainActor final class WalletState: ObservableObject {
    @Published var address = ""
    @Published var localWallet: WalletSummary?
    @Published var accounts: [WalletAccount] = []
    @Published var selectedIndex: UInt32 = 0
    @Published var recoveryRequired = false
    @Published var hideBalances = UserDefaults.standard.bool(forKey: "hideBalances") {
        didSet { UserDefaults.standard.set(hideBalances, forKey: "hideBalances"); PhoneWidgetData.setHidden(hideBalances) }
    }
    @Published var offlineMode = UserDefaults.standard.bool(forKey: "offlineMode") {
        didSet { UserDefaults.standard.set(offlineMode, forKey: "offlineMode") }
    }
    @Published var autoLockSeconds: Int = {
        guard let saved = UserDefaults.standard.object(forKey: "autoLockSeconds") as? Int else { return 60 }
        // Build 57/253 (owner, 5 Dec: "min auto lock should be at least 1 minute"): 30 seconds is gone; it becomes 1 minute.
        return [0, 60, 300, 900].contains(saved) ? saved : 60
    }() {
        didSet { UserDefaults.standard.set(autoLockSeconds, forKey: "autoLockSeconds") }
    }
    @Published var authenticating = false
    @Published var appCodeKind:AppCodeKind?
    @Published var appCodeLoaded=false
    @Published private(set) var eraseOnTenFailures=false
    @Published private(set) var biometricEnabled=UserDefaults.standard.bool(forKey:"biometricUnlock")
    var biometricsAvailable:Bool {LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics,error:nil)}
    var biometricName:String {
        let context=LAContext();_ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics,error:nil)
        return context.biometryType == .faceID ? "Face ID" : context.biometryType == .touchID ? "Touch ID" : "Biometrics"
    }
    func setBiometricUnlock(_ enabled:Bool) async {
        do {
            guard !locked else{throw AppFailure("Unlock before changing biometric settings.")}
            let token=generation
            _=try await requireAuthentication(enabled ? "Enable biometric wallet unlock" : "Disable biometric wallet unlock",biometricsOnly:enabled,fresh:true)
            guard token==generation,!locked else{return}
            try BiometricUnlock.configure(enabled:enabled)
            biometricEnabled=enabled;UserDefaults.standard.set(enabled,forKey:"biometricUnlock");notice=nil
        }catch{notice=error.localizedDescription}
    }
    private var unlocking=false
    static let waitingForPhoneUnlock=Device.say("Unlock your iPhone to continue.")
    private var appCodeLoading=false
    func loadAppCode() async {
        guard !appCodeLoading else{return}
        appCodeLoading=true;defer{appCodeLoading=false}
        // The phone's protected storage can be closed for a moment after the app is opened or woken: wait for it
        // (up to about 20 s) instead of showing an error. The lock screen asks again when the phone unlocks.
        for attempt in 0..<40 {
            do {_=try await AppLockStore.shared.kind();break}
            catch is AppLockNotReady {
                if attempt==39 {notice=Self.waitingForPhoneUnlock;return}
                try? await Task.sleep(nanoseconds:500_000_000)
            }
            catch {break}
        }
        do {
            try await AppLockStore.shared.completePendingErasure()
            appCodeKind=try await AppLockStore.shared.kind()
            eraseOnTenFailures=try await AppLockStore.shared.erasureEnabled()
            if try await AppLockStore.shared.erasureCompleted() {notice="The local wallet key was erased after ten wrong app-code entries. Reset the app code with device authentication, then restore your original master key."}
            if notice==Self.waitingForPhoneUnlock {notice=nil}
            appCodeLoaded=true
        }
        catch is AppLockNotReady {notice=Self.waitingForPhoneUnlock}
        catch {notice=error.localizedDescription;appCodeLoaded=true}
    }
    func setAppCode(_ code:String,kind:AppCodeKind) async throws {
        let token=generation
        try kind.validate(code)
        let existingPIN=try await WalletVault.shared.hasPINAccess()
        // First-time setup follows wallet creation and backup verification in
        // the same unlocked session. Reuse that authenticated Keychain context
        // instead of forcing another iPhone passcode prompt after PIN entry.
        // The protected wallet read below still enforces user presence.
        let context: LAContext
        if existingPIN {
            context = try await requireAuthentication("Change your Parano1d app code",fresh:true)
        } else if let authenticatedContext {
            context = authenticatedContext
        } else {
            context = try await requireAuthentication("Protect your wallet with an app code",deviceOnly:true)
        }
        guard token==generation,!locked else{throw AppFailure("Wallet locked before the change.")}
        try await WalletVault.shared.enablePINAccess(code:code,context:context)
        guard token==generation,!locked else{throw AppFailure("Wallet locked before the change.")}
        try await AppLockStore.shared.configure(code,kind:kind)
        let committed = LAContext()
        defer { committed.setCredential(nil,type:.applicationPassword); committed.invalidate() }
        guard committed.setCredential(Data(code.utf8),type:.applicationPassword) else { throw AppFailure("App code saved. Unlock once to finish the protection update.") }
        try await WalletVault.shared.finishPINAccess(context:committed)
        authenticatedContext?.setCredential(nil,type:.applicationPassword);authenticatedContext?.invalidate();authenticatedContext=nil;authenticatedAt = .distantPast
        guard token==generation else{return};appCodeKind=kind;eraseOnTenFailures=try await AppLockStore.shared.erasureEnabled()
    }
    func setErasureOnTenFailures(_ enabled:Bool) async {
        do {
            guard !locked,localWallet?.recoveryVerified==true,appCodeKind != nil else{throw AppFailure("Verify your recovery backup and set an app code first.")}
            let token=generation
            _=try await requireAuthentication(enabled ? "Enable local-key erase after ten wrong app-code entries" : "Disable local-key erase",fresh:true)
            guard token==generation,!locked else{return}
            try await AppLockStore.shared.setErasureEnabled(enabled)
            eraseOnTenFailures=enabled;notice=nil
        }catch{notice=error.localizedDescription}
    }
    /// Removes an app code left behind by an earlier install when no wallet identity is on this phone (it protects
    /// nothing then). Needs the phone's own passcode or Face ID, like "Forgot app code?". A stale PIN envelope that can
    /// no longer be opened doesn't block it.
    func resetLeftoverAppCode() async {
        do {
            guard !(await WalletVault.shared.hasRecordedIdentity) else { return }
            let token=generation
            let context=try await requireAuthentication("Remove the app code left from an earlier install",fresh:true,deviceOnly:true)
            guard token==generation else{return}
            try? await WalletVault.shared.revokePINAccess(context:context)
            try await AppLockStore.shared.resetAfterDeviceAuthentication()
            context.invalidate()
            appCodeKind=nil;eraseOnTenFailures=false;notice=nil
        }catch{notice=error.localizedDescription}
    }
    func resetAppCode() async {
        do {
            let token=generation
            let context=try await requireAuthentication("Reset only your Parano1d app code; your wallet is not erased",fresh:true,deviceOnly:true)
            guard token==generation else{return}
            try await WalletVault.shared.revokePINAccess(context:context)
            try await AppLockStore.shared.resetAfterDeviceAuthentication()
            authenticatedContext?.setCredential(nil,type:.applicationPassword);authenticatedContext?.invalidate();authenticatedContext=nil;authenticatedAt = .distantPast
            guard token==generation else{return};appCodeKind=nil;eraseOnTenFailures=false;notice=nil
        }catch{notice=error.localizedDescription}
    }
    private var lastActivity = ContinuousClock().now
    // A newly revealed backup needs time to copy. This allowance exists only
    // while the recovery key is visible in the foreground; it is never saved.
    private var recoveryKeyVisible = false
    private var generation: UInt64 = 0
    private var authenticatedContext: LAContext?
    private var authenticatedAt = Date.distantPast
    // Passive inbox polling must never renew inactivity or show authentication UI.
    // The wallet's own lock boundary controls the session; an arbitrary 90-second
    // cutoff made new messages invisible until a manual refresh.
    var canRefreshMessages: Bool {
        !locked && !authenticating && authenticatedContext != nil
    }
    func messagingRefreshContext() throws -> LAContext {
        guard canRefreshMessages, let context = authenticatedContext else {
            throw AppFailure("Updates paused. Tap ⋯ then Refresh.")
        }
        return context
    }
    /// An explicit chat action may reuse the wallet's unlocked session. The
    /// context is invalidated by lock/background; passive polling stays bounded.
    func messagingSessionContext() throws -> LAContext {
        guard !locked, !authenticating, let context = authenticatedContext else {
            throw AppFailure("Unlock the wallet to use private chat.")
        }
        touch()
        return context
    }
    /// Build 60/256 (owner: "do I really need to unlock … switching wallets within same key and to send messages and
    /// open chats"): while the app is unlocked, the unlock already proved it's you, so switching between wallets of the
    /// key that's open and checking the chat inbox reuse it instead of asking again. Anything that spends, signs a
    /// payment, shows or copies a key, adds/removes wallets or switches to another master key still asks.
    func unlockedSessionContext() -> LAContext? {
        guard !locked, !authenticating, let context = authenticatedContext else { return nil }
        touch(); return context
    }
    func sessionOrAuthenticate(_ reason: String) async throws -> LAContext {
        if let open = unlockedSessionContext() { return open }
        return try await requireAuthentication(reason)
    }
    func touch(now:ContinuousClock.Instant = ContinuousClock().now) { lastActivity = now }
    func setRecoveryKeyVisible(_ visible: Bool) {
        recoveryKeyVisible = visible && !locked
        if recoveryKeyVisible { touch() }
    }
    /// A payment step this person started is running (Review, Confirm, a claim, sending). Counts as activity, so
    /// the app doesn't lock in the middle of it (owner, 1 Dec). Capped at 15 minutes past the last touch.
    static var paymentStepsRunning = 0
    func tick(now:ContinuousClock.Instant = ContinuousClock().now) {
        guard !locked, !authenticating else { return }
        if Self.paymentStepsRunning > 0, lastActivity.duration(to:now) < .seconds(900) { lastActivity = now }
        if autoLockSeconds != 0 {
            let limit = recoveryKeyVisible ? max(autoLockSeconds, 1200) : autoLockSeconds
            if lastActivity.duration(to:now) >= .seconds(Int64(limit)) { lock(); return }
        }
    }
    func amount(_ text: String) -> String { hideBalances ? "••••••" : text }
    private var activeAuthenticationContext: LAContext?
    func cancelAuthentication() {
        if authenticating || unlocking { generation &+= 1 }
        AuthenticationChoice.cancel()
        activeAuthenticationContext?.setCredential(nil,type:.applicationPassword)
        activeAuthenticationContext?.invalidate()
        activeAuthenticationContext = nil
    }
    func requireAuthentication(_ reason: String,biometricsOnly:Bool=false,fresh:Bool=false,deviceOnly:Bool=false,keyPassphraseChecked:Bool=false) async throws -> LAContext {
        guard !authenticating else { throw AppFailure("Authentication is already in progress.") }
        if !fresh && !biometricsOnly && !deviceOnly && !locked,
           let authenticatedContext, Date().timeIntervalSince(authenticatedAt) >= 0,
           Date().timeIntervalSince(authenticatedAt) < 90 {
            touch(); return authenticatedContext
        }
        let token = generation
        authenticating = true
        defer { authenticating = false; activeAuthenticationContext = nil }
        let context = LAContext()
        activeAuthenticationContext = context
        do {
            if !biometricsOnly && !deviceOnly, let kind = try await AppLockStore.shared.kind() {
                guard try await WalletVault.shared.hasPINAccess() else {
                    throw AppFailure("App PIN wallet access is not installed. Lock and unlock with your app PIN to complete the one-time upgrade, or choose device authentication explicitly for recovery.")
                }
                let choice = try await AuthenticationChoice.request(reason:reason,kind:kind,biometricName:biometricEnabled ? biometricName : nil)
                guard token == generation else { throw AppFailure("Authentication cancelled.") }
                switch choice {
                case .code(let code):
                    try await AppLockStore.shared.verify(code)
                    guard token == generation, context.setCredential(Data(code.utf8),type:.applicationPassword) else { throw AppFailure("App-code authentication cancelled.") }
                    // Keychain validates this credential when the protected wallet is read.
                case .biometric:
                    context.localizedFallbackTitle = ""
                    guard biometricEnabled, try await context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics,localizedReason:reason) else { throw AppFailure("Authentication cancelled.") }
                    try BiometricUnlock.verify(context:context)
                case .device:
                    guard try await context.evaluatePolicy(.deviceOwnerAuthentication,localizedReason:reason) else { throw AppFailure("Authentication cancelled.") }
                }
            } else {
                if biometricsOnly { context.localizedFallbackTitle = "" }
                guard try await context.evaluatePolicy(biometricsOnly ? .deviceOwnerAuthenticationWithBiometrics : .deviceOwnerAuthentication,localizedReason:reason) else { throw AppFailure("Authentication cancelled.") }
            }
            guard token == generation else { throw AppFailure("Authentication cancelled.") }
            // Build 69: "Ask before every approval" adds the key passphrase to every fresh approval.
            if fresh && !keyPassphraseChecked && KeySeal.asksEveryApproval {
                let phrase = try await PassphraseChoice.request(reason: reason)
                guard token == generation else { throw AppFailure("Authentication cancelled.") }
                try await KeySeal.confirm(phrase)
            }
            if !fresh && !biometricsOnly && !locked { authenticatedContext = context; authenticatedAt = Date() }
            touch(); return context
        } catch {
            context.setCredential(nil,type:.applicationPassword); context.invalidate()
            if (try? await AppLockStore.shared.erasureCompleted()) == true { lock() }
            // Build 75 (owner, 7 Dec: "Biometry is locked out"): iOS locks Face ID after 5 failed scans in every app.
            // Say what to do instead of Apple's raw text. The iPhone passcode or the app PIN still works.
            if let failure = error as? LAError, failure.code == .biometryLockout {
                throw AppFailure("Face ID is locked after too many tries. Unlock your iPhone with its passcode once, or use your app PIN.")
            }
            throw error
        }
    }
    // Backup verification is part of the same unlocked setup that created the
    // wallet. Writing down the key can exceed the normal 90-second reuse window;
    // let the protected Keychain read validate the original session instead of
    // deliberately starting another iPhone passcode prompt.
    func backupVerificationContext() async throws -> LAContext {
        guard !locked,localWallet != nil else { throw AppFailure("Unlock your wallet before verifying its backup.") }
        if let authenticatedContext { touch(); return authenticatedContext }
        return try await requireAuthentication("Verify your wallet backup",deviceOnly:true)
    }
    func apply(_ summary: WalletSummary) {
        recoveryRequired = false; localWallet = summary; address = summary.address; accounts = summary.accounts; selectedIndex = summary.selectedIndex; touch()
    }
    func clearLocalWallet() {
        localWallet = nil; recoveryRequired = false; accounts = []; selectedIndex = 0
        address = UserDefaults.standard.string(forKey: "watchAddress") ?? ""
    }
    func resetMissingIdentity() async {
        do {
            guard !locked, recoveryRequired, localWallet == nil else { throw AppFailure("Only a missing local wallet can be reset here.") }
            let token = generation
            let context = try await requireAuthentication("Reset a missing wallet identity on this device", fresh: true)
            guard token == generation, !locked else { return }
            try await WalletVault.shared.forgetMissingIdentity(context: context)
            guard token == generation, !locked else { return }
            clearLocalWallet()
            notice = "Device record cleared. Your former wallet remains recoverable only with its own master key."
        } catch { notice = error.localizedDescription }
    }
    @Published var locked = true
    @Published var notice: String?
    init() { address = UserDefaults.standard.string(forKey: "watchAddress") ?? ""; PhoneWidgetData.setHidden(hideBalances) }
    func saveAddress(_ candidate: String) throws {
        guard !locked, localWallet == nil, !recoveryRequired else { throw AppFailure("A local wallet is active. Its address cannot be overwritten by a watch address.") }
        let clean = AddressValidator.cleaned(candidate)
        guard AddressValidator.valid(clean) else { throw AppFailure(AddressValidator.problem(candidate)) }
        address = clean
        UserDefaults.standard.set(clean, forKey: "watchAddress")
    }
    @Published var keyPassphraseNeeded = KeySeal.enabled
    func unlock(code:String?=nil,usingBiometrics:Bool=false,usingDevice:Bool=false,passphrase:String?=nil) async {
        guard !unlocking else{return};unlocking=true;defer{unlocking=false}
        do {
            try await AppLockStore.shared.completePendingErasure()
            let start=generation
            let configured=try await AppLockStore.shared.kind()
            let context:LAContext
            if usingBiometrics {
                guard biometricEnabled else{throw AppFailure("Enable biometric unlock in Settings first.")}
                context=try await requireAuthentication("Unlock Parano1d Wallet",biometricsOnly:true)
                try BiometricUnlock.verify(context:context)
            } else if usingDevice {
                context=try await requireAuthentication("Unlock Parano1d Wallet",fresh:true,deviceOnly:true)
            } else if configured != nil {
                guard let code else { throw AppFailure("Enter your app PIN or password first.") }
                try await AppLockStore.shared.verify(code)
                guard start == generation else { return }
                let recorded = await WalletVault.shared.hasRecordedIdentity
                let pinAccess = try await WalletVault.shared.hasPINAccess()
                if recorded && !pinAccess {
                    notice = "One-time upgrade: authenticate with your device to let your app code unlock the protected wallet directly."
                    let device = try await requireAuthentication("Enable app-code OR biometric wallet access (one-time upgrade)",fresh:true,deviceOnly:true)
                    guard start == generation else { return }
                    try await WalletVault.shared.enablePINAccess(code:code,context:device)
                    guard try await WalletVault.shared.hasPINAccess() else {
                        throw AppFailure("PIN-only wallet access could not be installed. Your existing wallet remains protected; use device authentication and try the upgrade again.")
                    }
                }
                context=LAContext()
                guard start == generation, context.setCredential(Data(code.utf8),type:.applicationPassword) else { throw AppFailure("App-code authentication cancelled.") }
            } else {
                let recordedIdentity = await WalletVault.shared.hasRecordedIdentity
                guard start == generation else { return }
                if !recordedIdentity { context=LAContext() }
                else { context=try await requireAuthentication("Open your wallet",deviceOnly:true) }
            }
            guard start==generation else{return}
            let token = generation
            if NativeCore.available {
                if KeySeal.enabled {
                    guard let passphrase, !passphrase.isEmpty else { keyPassphraseNeeded = true; throw AppFailure("Enter your key passphrase first.") }
                    try await WalletVault.shared.openKeySeal(passphrase, context: context)
                    guard start == generation else { KeySeal.forget(); return }
                }
                let summary: WalletSummary?
                do { summary = try await WalletVault.shared.summary(context: context) }
                catch let failure as AppFailure where failure.localizedDescription == KeySeal.requiredMessage { keyPassphraseNeeded = true; throw failure }
                if context.isCredentialSet(.applicationPassword) { try await WalletVault.shared.finishPINAccess(context:context) }
                guard token == generation else { return }
                localWallet = summary
                let recorded = await WalletVault.shared.hasRecordedIdentity
                guard token == generation else { return }
                recoveryRequired = summary == nil && recorded
                if recoveryRequired { address = ""; accounts = []; selectedIndex = 0 }
                if let summary { address = summary.address; accounts = summary.accounts; selectedIndex = summary.selectedIndex }
                else if !recoveryRequired { address = UserDefaults.standard.string(forKey: "watchAddress") ?? ""; accounts = []; selectedIndex = 0 }
            }
            guard token == generation else { return }
            locked = false; notice = nil
            let hasIdentity = await WalletVault.shared.hasRecordedIdentity
            guard token == generation, !locked else { context.invalidate(); return }
            if configured != nil || usingBiometrics || usingDevice || hasIdentity {
                authenticatedContext = context; authenticatedAt = Date()
            }
            touch()
        } catch { notice = error.localizedDescription }
    }
    /// Lock screen › "Forgot key passphrase?": removes this phone's sealed copy so the wallet can be restored from its
    /// recovery key. Needs fresh device authentication; refuses while a payment is unsettled.
    func forgotKeyPassphrase() async {
        do {
            let context = try await requireAuthentication("Remove this phone's sealed wallet copy", fresh: true, deviceOnly: true)
            try await WalletVault.shared.eraseForForgottenPassphrase(context: context)
            keyPassphraseNeeded = false
            notice = "This phone's copy was removed. Restore the wallet with its recovery key."
            await unlock(usingDevice: true)
        } catch { notice = error.localizedDescription }
    }
    func lock() {
        recoveryKeyVisible = false
        generation &+= 1
        cancelAuthentication()
        authenticatedContext?.setCredential(nil,type:.applicationPassword)
        authenticatedContext?.invalidate(); authenticatedContext = nil; authenticatedAt = .distantPast
        KeySeal.forget(); keyPassphraseNeeded = KeySeal.enabled
        locked = true; localWallet = nil; accounts = []
    }
}
// Bech32m address validation matches upstream's Bech32m encoding, with 32-byte payload.
enum AddressValidator {
    /// Build 106/303 (owner 15 Dec: a pasted watch address said "Enter a valid address"): text copied from other apps can
    /// carry line breaks, spaces between groups, invisible characters or capitals. Those are removed here; letters are
    /// never changed except an all-capital address, which is lowercased. The checksum still decides.
    static func cleaned(_ s: String) -> String {
        let kept = s.unicodeScalars.filter { scalar in
            !CharacterSet.whitespacesAndNewlines.contains(scalar) && scalar.properties.generalCategory != .format
        }
        var out = String(String.UnicodeScalarView(kept))
        if out == out.uppercased() { out = out.lowercased() }
        return out
    }
    /// Why a typed or pasted address isn't accepted, in words the person can act on.
    static func problem(_ s: String) -> String {
        let clean = cleaned(s)
        if clean.contains("…") || clean.contains("...") { return "That address is shortened. Copy the whole address, not the short version." }
        if !clean.hasPrefix("o1") { return "A Parano1d address starts with o1. Check that you copied an address, not a key or a link." }
        let alphabet = Set("qpzry9x8gf2tvdw0s3jn54khce6mua7l")
        if clean.dropFirst(2).contains(where: { !alphabet.contains($0) }) {
            return "Some characters can't be in an address (it never has b, i, o or 1 after o1). Copy it as text or scan its QR code."
        }
        if clean.count != 60 { return L10n.f("That's %@ characters. A Parano1d address has 60. Copy it again.", String(clean.count)) }
        return "Enter a valid Parano1d address, including its checksum."
    }
    static func valid(_ s: String) -> Bool {
        let alphabet = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l")
        guard s == s.lowercased(), s.count == 60, s.hasPrefix("o1") else { return false }
        let values = s.dropFirst(2).compactMap { alphabet.firstIndex(of: $0).map(UInt32.init) }
        guard values.count == 58 else { return false }
        var chk: UInt32 = 1
        for v in [UInt32(3), 0, 15] + values {
            let top = chk >> 25
            chk = (chk & 0x1ffffff) << 5 ^ v
            for (i,g) in [UInt32(0x3b6a57b2),0x26508e6d,0x1ea119fa,0x3d4233dd,0x2a1462b3].enumerated() where ((top >> i) & 1) != 0 { chk ^= g }
        }
        return chk == 0x2bc830a3 && (values[51] & 15) == 0
    }
}

/// One-time "Unlock with Face ID?" offer after a wallet's first app code is set.
enum BiometricOffer {
    private static let key="biometricOfferPending.v1"
    static var pending:Bool {
        get {UserDefaults.standard.bool(forKey:key)}
        set {if newValue {UserDefaults.standard.set(true,forKey:key)} else {UserDefaults.standard.removeObject(forKey:key)}}
    }
}
