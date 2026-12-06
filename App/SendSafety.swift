import Foundation

/// Build 63/259 (owner, 5 Dec 23:20: "Build it all"): two send protections other wallets have.
///
/// Tokens are anyone's to create. A token or collection whose name reads like NOID or Parano1d (case, spacing,
/// accents and look-alike characters ignored) is marked "Not NOID". Characters that can't be seen, or that change
/// text direction, are removed from the shown name and the name is marked.
enum TokenSafety {
    private static let imitations: Set<String> = ["noid", "noidcoin", "noidtoken", "wnoid", "officialnoid", "noidofficial",
                                                  "paranoid", "paranoidnoid", "paranoidcoin", "paranoidtoken"]
    private static let lookalikes: [Character: Character] = [
        "0": "o", "о": "o", "ο": "o", "º": "o", "1": "i", "l": "i", "|": "i", "!": "i", "і": "i", "ı": "i", "ι": "i",
        "ԁ": "d", "ɗ": "d", "ո": "n", "п": "n", "η": "n", "а": "a", "α": "a", "р": "p", "ρ": "p", "г": "r",
    ]
    static func hidden(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .format, .control, .privateUse, .unassigned, .surrogate: return true
        default: return [0x115F, 0x1160, 0x3164, 0xFFA0, 0x2800].contains(scalar.value)
        }
    }
    static func cleaned(_ name: String) -> (text: String, hadHidden: Bool) {
        var scalars = String.UnicodeScalarView()
        var had = false
        let all = Array(name.unicodeScalars)
        for (index, scalar) in all.enumerated() {
            // A zero-width joiner between two emoji builds one emoji (family, profession, flag): keep it, unmarked.
            if scalar.value == 0x200D, index > 0, index + 1 < all.count, emoji(all[index - 1]), emoji(all[index + 1]) { scalars.append(scalar); continue }
            if hidden(scalar) { had = true } else { scalars.append(scalar) }
        }
        return (String(scalars), had)
    }
    private static func emoji(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isEmojiPresentation || (scalar.properties.isEmoji && scalar.value > 0x238C) || scalar.value == 0xFE0F
            || (0x1F3FB...0x1F3FF).contains(scalar.value)
    }
    static func imitatesNOID(_ name: String) -> Bool {
        let folded = cleaned(name).text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        let letters = String(folded.compactMap { character -> Character? in
            let mapped = lookalikes[character] ?? character
            return mapped.isASCII && mapped.isLetter ? Character(mapped.lowercased()) : nil
        })
        return imitations.contains(letters)
    }
    /// The name every screen shows for a token or collection.
    static func displayName(_ name: String) -> String {
        let clean = cleaned(name)
        var shown = clean.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if shown.isEmpty { shown = "Unnamed" }
        if clean.hadHidden { shown += " · hidden characters removed" }
        if imitatesNOID(name) { shown += " · Not NOID" }
        return shown
    }
}

/// Sending the same NOID amount to the same address as a payment approved in the last 10 minutes asks once first.
/// It never blocks, and asks only once for that recipient and amount.
enum DuplicateSend {
    struct Entry: Codable, Equatable { let to: String; let amount: String; let at: Date }
    struct Hit: Identifiable, Equatable { let key: String; let minutes: Int; var id: String { key } }
    static let storageKey = "send.recent.v1"
    static let window: TimeInterval = 600
    @MainActor static var acknowledged: Set<String> = []
    static func key(to: String, amount: String) -> String { to + "|" + amount }
    /// Only entries from the last 10 minutes. Older ones are removed from storage when read (review, 6 Dec), so
    /// recipients and amounts don't linger on the phone after the check no longer needs them.
    static func entries(_ defaults: KeyValueStore = ProtectedStore.shared, now: Date = Date()) -> [Entry] {
        guard let data = defaults.data(forKey: storageKey), let list = try? JSONDecoder().decode([Entry].self, from: data) else { return [] }
        let fresh = list.filter { now.timeIntervalSince($0.at) < window && $0.at <= now.addingTimeInterval(60) }
        if fresh.isEmpty { defaults.removeObject(forKey: storageKey) }
        else if fresh.count != list.count, let kept = try? JSONEncoder().encode(fresh) { defaults.set(kept, forKey: storageKey) }
        return fresh
    }
    static func record(to: String, amount: String, at: Date = Date(), defaults: KeyValueStore = ProtectedStore.shared) {
        guard !to.isEmpty, UInt64(amount) != nil else { return }
        var list = entries(defaults).filter { at.timeIntervalSince($0.at) < window && $0.at <= at }
        list.insert(.init(to: to, amount: amount, at: at), at: 0)
        if let data = try? JSONEncoder().encode(Array(list.prefix(20))) { defaults.set(data, forKey: storageKey) }
    }
    static func match(to: String, amount: String?, now: Date = Date(), in list: [Entry]) -> Hit? {
        guard let amount, let entry = list.first(where: { $0.to == to && $0.amount == amount }) else { return nil }
        let age = now.timeIntervalSince(entry.at)
        guard age >= 0, age < window else { return nil }
        return Hit(key: key(to: to, amount: amount), minutes: max(1, Int((age / 60).rounded(.up))))
    }
}
