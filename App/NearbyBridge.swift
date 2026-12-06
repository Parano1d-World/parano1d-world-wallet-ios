import Foundation

/// Build 61/257 (owner, 5 Dec: "Bluetooth relay between strangers … for sure build this"): the last step of the mesh.
/// Phones already carry each other's encrypted packets over Bluetooth. Now a phone that is carrying packets and has
/// internet hands them to the chat relay, so a message or an authorized payment packet written with no internet
/// reaches its recipient as soon as any carrier along the way gets online, not only when a carrier meets the
/// recipient in person.
///
/// - Only signed ciphertext leaves, exactly as received; this phone can't read or change it.
/// - Follows the two existing switches: "Relay encrypted nearby messages" and "Online message delivery".
/// - Never in Offline mode. Each packet is handed over once (three tries at most), a few per minute.
@MainActor enum NearbyBridge {
    private static let doneKey = "nearby.bridgedIDs.v1"
    private static var lastRun = Date.distantPast
    private static var running = false
    private static var attempts: [String: Int] = [:]
    static let perRun = 4, maxAttempts = 3, remembered = 400

    /// Which carried packets to hand over now: unexpired, not handed over before, not out of tries.
    static func pending(_ packets: [(id: String, expires: UInt64)], done: Set<String>, attempts: [String: Int], nowMS: UInt64) -> [String] {
        packets.filter { $0.expires > nowMS && !done.contains($0.id) && (attempts[$0.id] ?? 0) < maxAttempts }.prefix(perRun).map(\.id)
    }
    private static var done: [String] { UserDefaults.standard.stringArray(forKey: doneKey) ?? [] }
    private static func remember(_ id: String) {
        var list = done; list.append(id)
        if list.count > remembered { list.removeFirst(list.count - remembered) }
        UserDefaults.standard.set(list, forKey: doneKey)
    }
    /// Called once a second by the app; works at most every 30 s.
    static func tick(transport: NearbyTransport, offline: Bool, active: Bool) {
        // Not in Parano1d mode (review, 6 Dec): that mode keeps server use to your own private chat.
        guard active, !offline, !running, !NodeEndpoints.paranoid, transport.enabled, !transport.packets.isEmpty,
              UserDefaults.standard.bool(forKey: "chatOnlineDeliveryEnabled"),
              Date().timeIntervalSince(lastRun) >= 30 else { return }
        lastRun = Date()
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        let ids = Set(pending(transport.packets.map { (id: $0.id, expires: $0.expires) }, done: Set(done), attempts: attempts, nowMS: now))
        let batch = transport.packets.filter { ids.contains($0.id) }
        guard !batch.isEmpty else { return }
        running = true
        Task { @MainActor in
            defer { running = false }
            for packet in batch {
                attempts[packet.id, default: 0] += 1
                // A packet the relay already has is acknowledged the same way, so this is safe to repeat.
                if (try? await MessageRelay.shared.send(packet.data)) != nil { remember(packet.id); attempts[packet.id] = nil }
            }
            if attempts.count > 600 { attempts.removeAll() }
        }
    }
}
