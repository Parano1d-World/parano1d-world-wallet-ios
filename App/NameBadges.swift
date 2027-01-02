import Foundation

/// Build 132 (website handoff 23 Dec, "@name profile badges, API stage"). A profile's badges, worked out on this phone:
/// holdings from the phone's own verified node, rank from the website's bracket API (labelled with its block). One badge
/// per category, the highest only. Display only: a badge never affects a payment or a signature.
struct NameBadge: Equatable, Identifiable {
    let id: String
    let category: String
    let label: String
    let icon: String
    /// Opt-in badges show only when the holder turned them on (`shownBadges`).
    var optIn: Bool { id == "noid-holder" || id == "token-holder" }
}

enum NameBadges {
    static let noOneCollection = "bd81f4018fe73cbc0f6253f8c1fd290538ccbf12c667424943e29d9627b26852"
    static let brackets: [String: String] = ["no1": "#1", "top10": "Top 10", "top50": "Top 50", "top100": "Top 100",
                                             "top250": "Top 250", "top500": "Top 500", "top1000": "Top 1000"]
    static let holderNote = "Shows roughly how much you hold compared with others. Exchanges, team and project wallets are not counted."

    struct Facts {
        var name = ""
        var proved = false
        /// Build 169: proved by a signature, not a payment.
        var signed = false
        /// Parano1d Names serials this wallet holds (the profile's own name included).
        var nameSerials: [UInt64] = []
        /// No One serials this wallet holds.
        var noOneSerials: [UInt64] = []
        var mined = false
        var staked = false
        /// The NOID Holder bracket id from `/api/explorer/noidrank`, if any.
        var bracket: String?
        /// Build 136: the current weekly run of mining or staking rewards (from the profile API).
        var streakWeeks = 0
        /// Build 140: the year this address first appeared on the chain (explorer `walletstats.activity.firstTs`).
        var sinceYear: Int?
        /// Build 140: the Names collector bracket from `/api/names/collector-rank/<address>`.
        var collectorBracket: String?
        /// Build 141 (website kit 0132): `badgeranks.ranks.nftCollector`, and the best token bracket with its label.
        var nftCollectorBracket: String?
        var tokenHolder: (label: String, bracket: String)?
    }

    /// Every badge the facts earn, one per category.
    static func earned(_ f: Facts) -> [NameBadge] {
        var out: [NameBadge] = []
        let tier = NameRules.tier(f.name)
        if tier == "Legendary" { out.append(NameBadge(id: "legendary", category: "tier", label: "Legendary", icon: "crown.fill")) }
        else if tier == "Epic" { out.append(NameBadge(id: "epic", category: "tier", label: "Epic", icon: "crown")) }
        if f.proved { out.append(NameBadge(id: "proved", category: f.signed ? "signed" : "proved", label: "Verified", icon: "checkmark.shield")) }
        if let low = f.nameSerials.min() {
            if low == 1 { out.append(NameBadge(id: "first-1", category: "first", label: "@name #1", icon: "1.circle.fill")) }
            else if low <= 10 { out.append(NameBadge(id: "first-10", category: "first", label: "First 10 @names", icon: "1.circle")) }
            else if low <= 100 { out.append(NameBadge(id: "first-100", category: "first", label: "First 100", icon: "1.circle")) }
            else if low <= 500 { out.append(NameBadge(id: "first-500", category: "first", label: "First 500", icon: "1.circle")) }
            else if low <= 1000 { out.append(NameBadge(id: "first-1000", category: "first", label: "First 1000", icon: "1.circle")) }
        }
        if let low = f.noOneSerials.min() {
            if low <= 2 { out.append(NameBadge(id: "flight-deck", category: "noone", label: "Flight Deck", icon: "airplane")) }
            else if low <= 42 { out.append(NameBadge(id: "first-crew", category: "noone", label: "First Crew", icon: "person.3")) }
            else { out.append(NameBadge(id: "noone", category: "noone", label: "No One", icon: "person.crop.circle.badge.questionmark")) }
        }
        if let b = f.bracket, let label = brackets[b] {
            out.append(NameBadge(id: "noid-holder", category: "noid-holder", label: "NOID Holder · " + label, icon: "chart.bar.fill"))
        }
        if let b = f.collectorBracket, let label = brackets[b] {
            out.append(NameBadge(id: "collector", category: "collector", label: "Top Collector · " + label, icon: "square.stack.3d.up.fill"))
        } else if f.nameSerials.count >= 3 { out.append(NameBadge(id: "collector", category: "collector", label: "Collector", icon: "square.stack.3d.up")) }
        if f.mined { out.append(NameBadge(id: "miner", category: "miner", label: "Miner", icon: "hammer")) }
        if f.staked { out.append(NameBadge(id: "staker", category: "staker", label: "Staker", icon: "lock")) }
        if f.streakWeeks >= 4 {
            let label = f.streakWeeks >= 52 ? "Streak · 1 year" : f.streakWeeks >= 26 ? "Streak · 26 weeks" : f.streakWeeks >= 12 ? "Streak · 12 weeks" : "Streak · 4 weeks"
            out.append(NameBadge(id: "streak", category: "streak", label: label, icon: "flame.fill"))
        }
        if let b = f.nftCollectorBracket, let label = brackets[b] {
            out.append(NameBadge(id: "nft-collector", category: "nft-collector", label: "NFT Collector · " + label, icon: "square.grid.2x2.fill"))
        }
        if let t = f.tokenHolder, let label = brackets[t.bracket] {
            out.append(NameBadge(id: "token-holder", category: "token-holder", label: t.label + " Holder · " + label, icon: "circle.hexagongrid.fill"))
        }
        if let y = f.sinceYear, (2020...2100).contains(y) {
            out.append(NameBadge(id: "since", category: "since", label: "Holder since \(y)", icon: "calendar"))
        }
        return out
    }

    private static func json(_ path: String) async -> [String: Any]? {
        guard !NodeEndpoints.paranoid, let url = URL(string: "https://parano1dworld.com/api/" + path), !ParanoidNetwork.blocked(url) else { return nil }
        var request = URLRequest(url: url); request.timeoutInterval = 10; request.httpShouldHandleCookies = false
        let session = URLSession(configuration: .ephemeral, delegate: RejectRedirects(), delegateQueue: nil)
        guard let (data, response) = try? await session.data(for: request), (response as? HTTPURLResponse)?.statusCode == 200,
              data.count < 256 * 1024, let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any], body["ok"] as? Bool == true else { return nil }
        return body
    }
    /// The year an address first appeared on the chain, from the explorer's wallet stats.
    static func sinceYear(for address: String) async -> Int? {
        guard AddressValidator.valid(address), let body = await json("explorer/walletstats?id=" + address), body["address"] as? String == address else { return nil }
        return parseSinceYear(body)
    }
    static func parseSinceYear(_ body: [String: Any]) -> Int? {
        guard let ts = ((body["activity"] as? [String: Any])?["firstTs"] as? NSNumber)?.doubleValue, ts > 1_500_000_000, ts < 4_000_000_000 else { return nil }
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.component(.year, from: Date(timeIntervalSince1970: ts))
    }
    /// The Names collector bracket for an address (e.g. "top10"), or nil.
    static func collectorBracket(for address: String) async -> String? {
        guard AddressValidator.valid(address), let body = await json("names/collector-rank/" + address),
              let id = body["bracket"] as? String, brackets[id] != nil else { return nil }
        return id
    }

    /// Build 141: the NFT Collector bracket and the best token-holder bracket for an address (`/api/explorer/badgeranks?id=`).
    static func ranks(for address: String) async -> (nft: String?, token: (label: String, bracket: String)?) {
        guard AddressValidator.valid(address), let body = await json("explorer/badgeranks?id=" + address) else { return (nil, nil) }
        return parseRanks(body)
    }
    static func parseRanks(_ body: [String: Any]) -> (nft: String?, token: (label: String, bracket: String)?) {
        let ranks = body["ranks"] as? [String: Any] ?? [:]
        func bracket(_ v: Any?) -> String? {
            let id = (v as? String) ?? ((v as? [String: Any])?["bracket"] as? String)
            return id.flatMap { brackets[$0] != nil ? $0 : nil }
        }
        let order = ["no1", "top10", "top50", "top100", "top250", "top500", "top1000"]
        let labels = body["tokenLabels"] as? [String: Any] ?? [:]
        var best: (label: String, bracket: String)?
        for (key, value) in ranks where key.hasPrefix("token:") {
            let asset = String(key.dropFirst(6))
            guard let b = bracket(value), let raw = labels[asset] as? String else { continue }
            let label = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (1...24).contains(label.count), label.allSatisfy({ $0.isLetter || $0.isNumber || $0 == " " || $0 == "-" || $0 == "." || $0 == "_" }) else { continue }
            if best == nil || (order.firstIndex(of: b) ?? 99) < (order.firstIndex(of: best!.bracket) ?? 99) { best = (label, b) }
        }
        return (bracket(ranks["nftCollector"]), best)
    }

    /// The `profile` record's badge choices, validated like the website's.
    static func choices(_ records: [String: Any]) -> (hidden: Set<String>, shown: Set<String>, isPrivate: Bool) {
        let profile = records["profile"] as? [String: Any] ?? [:]
        func ids(_ key: String) -> Set<String> {
            Set((profile[key] as? [Any] ?? []).prefix(20).compactMap { $0 as? String }.filter { $0.range(of: "^[a-z0-9-]{2,20}$", options: .regularExpression) != nil })
        }
        let priv = profile["private"] as? Bool == true || (profile["visibility"] as? String)?.lowercased() == "private"
        return (ids("hiddenBadges"), ids("shownBadges"), priv)
    }

    /// What the profile shows: nothing when private; opt-in badges only when turned on; others unless hidden.
    static func visible(_ earned: [NameBadge], records: [String: Any]) -> [NameBadge] {
        let c = choices(records)
        if c.isPrivate { return [] }
        return earned.filter { $0.optIn ? c.shown.contains($0.id) : !c.hidden.contains($0.id) }
    }

    /// The `profile` record with one badge turned on or off. Every other profile key (and the other list) is kept.
    static func setting(_ records: [String: Any], badge: NameBadge, on: Bool) -> [String: Any] {
        var profile = records["profile"] as? [String: Any] ?? [:]
        let key = badge.optIn ? "shownBadges" : "hiddenBadges"
        var list = (profile[key] as? [Any] ?? []).compactMap { $0 as? String }
        list.removeAll { $0 == badge.id }
        // shownBadges lists what is on; hiddenBadges lists what is off.
        if badge.optIn == on { list.append(badge.id) }
        profile[key] = list.sorted()
        if profile["shownBadges"] == nil { profile["shownBadges"] = [String]() }
        if profile["hiddenBadges"] == nil { profile["hiddenBadges"] = [String]() }
        var out = records; out["profile"] = profile
        return out
    }

    /// The bracket for an address, from `/api/explorer/noidrank`. Nil when unknown, offline or in Parano1d mode.
    static func bracket(for address: String) async -> (id: String, height: UInt64)? {
        guard AddressValidator.valid(address), !NodeEndpoints.paranoid,
              let url = URL(string: "https://parano1dworld.com/api/explorer/noidrank?id=" + address), !ParanoidNetwork.blocked(url) else { return nil }
        var request = URLRequest(url: url); request.timeoutInterval = 10
        request.httpShouldHandleCookies = false
        let session = URLSession(configuration: .ephemeral, delegate: RejectRedirects(), delegateQueue: nil)
        guard let (data, response) = try? await session.data(for: request), (response as? HTTPURLResponse)?.statusCode == 200,
              let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return parseBracket(body)
    }
    static func parseBracket(_ body: [String: Any]) -> (id: String, height: UInt64)? {
        guard body["ok"] as? Bool == true, let id = body["bracket"] as? String, brackets[id] != nil,
              let height = (body["height"] as? NSNumber)?.uint64Value, height > 0 else { return nil }
        return (id, height)
    }
}
