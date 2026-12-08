import Foundation

/// Owner, 6 Dec ("make sure the wallet is in a place where everything is encrypted and no other app should ever read
/// anything"): records of payments made on this phone are kept in one file with Apple's strongest file protection
/// (`complete`): its key exists only while the phone is unlocked, and it is never in a backup. App settings
/// (UserDefaults) are encrypted too, but stay readable after the first unlock since boot; so anything naming a
/// recipient or an amount moves here. Only foreground screens use it: a locked phone reads nothing from it and never
/// overwrites it.
protocol KeyValueStore: AnyObject {
    func data(forKey key: String) -> Data?
    func set(_ value: Any?, forKey key: String)
    func removeObject(forKey key: String)
}
extension UserDefaults: KeyValueStore {}

final class ProtectedStore: KeyValueStore, @unchecked Sendable {
    static let shared = ProtectedStore()
    /// Keys that moved here from UserDefaults; their old copies are removed on first read.
    static let moved: Set<String> = ["send.recent.v1", "cold.signed.v1", "giftcards.made.v1"]
    private let lock = NSLock()
    private var values: [String: Data]?
    private let url: URL?
    init(url: URL? = nil) {
        if let url { self.url = url; return }
        self.url = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("Protected", isDirectory: true).appendingPathComponent("store.json")
    }
    /// Loads once. A file that exists but can't be read (phone locked) leaves the store unloaded, so nothing is lost.
    private func load() -> Bool {
        if values != nil { return true }
        guard let url else { return false }
        if !FileManager.default.fileExists(atPath: url.path) { values = [:]; return true }
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: Data].self, from: data) else { return false }
        values = decoded; return true
    }
    private func save() {
        guard let url, let values, let data = try? JSONEncoder().encode(values) else { return }
        let folder = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        var excluded = URLResourceValues(); excluded.isExcludedFromBackup = true
        var marked = folder; try? marked.setResourceValues(excluded)
        try? data.write(to: url, options: [.atomic, .completeFileProtection])
    }
    func data(forKey key: String) -> Data? {
        lock.lock(); defer { lock.unlock() }
        guard load() else { return nil }
        if let found = values?[key] { return found }
        // One-time move from the old place.
        if Self.moved.contains(key), url != nil, let old = UserDefaults.standard.data(forKey: key) {
            values?[key] = old; save(); UserDefaults.standard.removeObject(forKey: key)
            return old
        }
        return nil
    }
    func set(_ value: Any?, forKey key: String) {
        lock.lock(); defer { lock.unlock() }
        guard load() else { return }
        if let data = value as? Data { values?[key] = data } else { values?[key] = nil }
        save()
        if Self.moved.contains(key) { UserDefaults.standard.removeObject(forKey: key) }
    }
    func removeObject(forKey key: String) { set(nil, forKey: key) }
}
