import Foundation
import CryptoKit
import Security

/// Build 237 (owner, 2 Dec: "it seems like that data is short saved; if it syncs it should be reused… speed but not at
/// the cost of security, reliability or privacy").
///
/// After the app was closed, the node engine no longer knew that this phone had already verified its saved chain proof,
/// so the first step that needed it verified the same saved proof again. The engine now writes a small sealed record
/// after each completed verification and accepts it on a later launch only when the saved files are byte-for-byte the
/// same and the seal is valid (see `verifier_session.rs`).
///
/// This file supplies the seal key. A random 32-byte secret is kept in this device's Keychain (this device only, never
/// synced or backed up to another device). The key handed to the engine is derived from that secret and this app
/// build's version, so a record written by an older build is never accepted by a newer one. If the Keychain can't be
/// read (for example before the first unlock after a restart), no key is supplied and everything verifies in full, as
/// it always did. Nothing here touches wallet keys, and nothing is sent anywhere.
enum VerifiedSeal {
    private static let service=(Bundle.main.bundleIdentifier ?? "parano1d")+".verified-seal"
    /// Hands this build's seal key to the node engine. Safe to call more than once.
    static func install() {
        guard DeviceNodeBridge.available,let key=buildKey() else{return}
        _ = try? DeviceNodeBridge.call(["op":"verified_seal_key","key":key])
    }
    /// SHA-256 over the device secret and the build version: every app build gets its own key (tested).
    static func buildKey(secret:Data?=nil,version:String?=nil) -> String? {
        guard let secret=secret ?? deviceSecret(),secret.count==32 else{return nil}
        let info=Bundle.main.infoDictionary
        let version=version ?? ((info?["CFBundleShortVersionString"] as? String ?? "")+"|"+(info?["CFBundleVersion"] as? String ?? ""))
        var hash=SHA256()
        hash.update(data:Data("Parano1d/verified-seal-key/1|".utf8))
        hash.update(data:secret)
        hash.update(data:Data(("|"+version).utf8))
        return hash.finalize().map {String(format:"%02x",$0)}.joined()
    }
    private static func deviceSecret() -> Data? {
        var query:[String:Any]=[kSecClass as String:kSecClassGenericPassword,kSecAttrService as String:service,
                                kSecAttrAccount as String:"seal",kSecAttrSynchronizable as String:false]
        var read=query
        read[kSecReturnData as String]=true
        read[kSecMatchLimit as String]=kSecMatchLimitOne
        var item:CFTypeRef?
        let status=SecItemCopyMatching(read as CFDictionary,&item)
        if status==errSecSuccess,let data=item as? Data,data.count==32 {return data}
        // Locked or unavailable: no sealing this launch. Only a missing item creates a new secret.
        guard status==errSecItemNotFound else{return nil}
        var bytes=[UInt8](repeating:0,count:32)
        guard SecRandomCopyBytes(kSecRandomDefault,bytes.count,&bytes)==errSecSuccess else{return nil}
        query[kSecValueData as String]=Data(bytes)
        query[kSecAttrAccessible as String]=kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(query as CFDictionary,nil)==errSecSuccess ? Data(bytes) : nil
    }
}
