import SwiftUI

/// Build 122 (website handoff 20 Dec, "Parano1d Names live"; owner 10:52: "a burn on website design"): burning is started
/// on the website's names page, never from a button in this app, so nobody burns by accident. The site's request opens
/// this app's own review with a warning, a tick box and Face ID. Only names-collection NFTs can be asked for.
enum NameBurn {
    static let burnedKey = "names.burned.byTx.v1"   // txid → "name|serial" (name may be empty)

    /// The NFTs a website may ask this wallet to burn: the current names collection and the retired ones. Nothing else.
    nonisolated static func burnable(collection: String) -> Bool {
        let id = collection.lowercased()
        return id == NameCheck.officialCollectionID || NameCheck.retiredCollectionIDs.contains(id)
    }
    nonisolated static func isCurrent(collection: String) -> Bool { collection.lowercased() == NameCheck.officialCollectionID }

    /// The request handed to the normal native review. Same shape the website sends.
    static func request(collection: String, serial: String) -> [String: Any]? {
        let id = collection.lowercased()
        guard burnable(collection: id), !serial.isEmpty, serial.count <= 20, serial.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return ["action": "burn_nft", "collection_id": id, "serial": serial]
    }

    @MainActor static func remember(txid: String, name: String?, serial: String) {
        guard txid.count == 64, txid.allSatisfy({ $0.isHexDigit }) else { return }
        var map = UserDefaults.standard.dictionary(forKey: burnedKey) as? [String: String] ?? [:]
        map[txid.lowercased()] = (name ?? "") + "|" + serial
        if map.count > 500 { map = Dictionary(uniqueKeysWithValues: map.suffix(500).map { ($0.key, $0.value) }) }
        UserDefaults.standard.set(map, forKey: burnedKey)
        if let name { NameCheck.forget(name: name) }
    }
    @MainActor static func burned(_ txid: String) -> (name: String?, serial: String)? {
        guard let raw = (UserDefaults.standard.dictionary(forKey: burnedKey) as? [String: String])?[txid.lowercased()] else { return nil }
        let parts = raw.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2 else { return nil }
        return (parts[0].isEmpty ? nil : parts[0], parts[1])
    }
}
