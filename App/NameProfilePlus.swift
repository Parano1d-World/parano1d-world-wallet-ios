import SwiftUI

/// Build 136 (owner, 23 Dec: "a lot going on for @names profile on web … in iOS if safe, filtered if not allowed …
/// seamless, visually great, easy to use, even fun"). The App Store edition's @name profile: badge art with two-line
/// captions and a badge card on tap, the profile's stats blocks, Verify this profile on this phone, Hide my wallet
/// address, and Edit profile on the web. Display and share only: nothing here sells, offers or trades.
/// Filtered to the website (App Store edition): offers inbox, For sale, collector discounts, and DEX trade results.

// MARK: Badge captions and art

enum BadgeCopy {
    /// The second caption line (what the badge means), per the website's table.
    static func meaning(_ b: NameBadge) -> String {
        switch b.id {
        case "legendary": return L10n.t("3-letter name")
        case "epic": return L10n.t("4-letter name")
        case "proved": return L10n.t(b.category == "signed" ? "Payment details signed by the holder's wallet" : "Payment details proved on chain")
        case "first-1": return L10n.t("The first @name ever")
        case "first-10", "first-100", "first-500", "first-1000": return L10n.t("Holds one of the first @names")
        case "flight-deck", "first-crew", "noone": return L10n.t("Holds a No One NFT")
        case "noid-holder": return L10n.f("%@ by NOID held", b.label.replacingOccurrences(of: "NOID Holder · ", with: ""))
        case "collector":
            if b.label.hasPrefix("Top Collector · ") { return L10n.f("%@ by names held", b.label.replacingOccurrences(of: "Top Collector · ", with: "")) }
            return L10n.t("Holds 3 or more names")
        case "since": return L10n.f("First on chain in %@", b.label.replacingOccurrences(of: "Holder since ", with: ""))
        case "nft-collector": return L10n.f("%@ by NFTs held", b.label.replacingOccurrences(of: "NFT Collector · ", with: ""))
        case "token-holder": return L10n.f("%@ by units held", b.label.components(separatedBy: " · ").last ?? "")
        case "miner": return L10n.t("Mines Parano1d blocks")
        case "staker": return L10n.t("Locks ONE in staking")
        case "streak": return L10n.t("Weeks in a row with rewards")
        default: return ""
        }
    }
    /// The full rule shown on the badge card.
    static func rule(_ b: NameBadge) -> String {
        switch b.id {
        case "legendary", "epic": return L10n.t("Set by the length of the name. Shorter names are rarer.")
        case "proved" where b.category == "signed": return L10n.t("The wallet that holds the name signed its payment details. This phone checks that signature itself. What the profile shows can be changed without one.")
        case "proved": return L10n.t("The holder set this name's payment details with a payment from the wallet that holds the name. This phone checks that payment on the chain. What the profile shows can be changed without a payment.")
        case "first-1", "first-10", "first-100", "first-500", "first-1000": return L10n.t("The wallet holds a Parano1d Names NFT with a low serial number. This phone checks it in its own verified copy of the chain.")
        case "flight-deck": return L10n.t("Holds No One #1 or #2. Checked on this phone's own node.")
        case "first-crew": return L10n.t("Holds a No One NFT from #3 to #42. Checked on this phone's own node.")
        case "noone": return L10n.t("Holds a No One NFT. Checked on this phone's own node.")
        case "noid-holder": return L10n.t("Ranks wallets by NOID held. Exchanges, team, project and fund wallets are left out. Shown only if the holder turns it on.")
        case "collector":
            if b.label.hasPrefix("Top Collector") { return L10n.t("Ranks wallets by the Parano1d Names they hold, from the website's collector ranking.") }
            return L10n.t("Holds 3 or more Parano1d Names, checked on this phone's own node.")
        case "since": return L10n.t("The year this address first appeared on the chain, from the explorer's record of its transactions.")
        case "nft-collector": return L10n.t("Ranks ordinary wallets by NFTs held, once a day. Exchanges, team and project wallets are left out. Only the bracket shows, never an amount.")
        case "token-holder": return L10n.t("Ranks ordinary wallets by units of this token held (staked counts), once a day. Shown only if the holder turns it on. Only the bracket shows, never an amount.")
        case "miner": return L10n.t("This address has mined blocks on Parano1d.")
        case "staker": return L10n.t("This address has ONE locked in staking, or has received staking rewards.")
        case "streak": return L10n.t("A run of weeks in a row with a mining or staking reward.")
        default: return ""
        }
    }
    static let live = "Live from the chain: it goes away if the condition stops, and comes back when it's met again."
    /// The artist's art id for a badge (served by the website as /img/badges/<id>-128.webp).
    static func artID(_ b: NameBadge) -> String {
        if b.id == "noid-holder" {
            let bracket = NameBadges.brackets.first { b.label.hasSuffix($0.value) }?.key ?? "top1000"
            return bracket == "no1" ? "noid-no1" : "noid-" + bracket
        }
        if b.id == "nft-collector" || b.id == "token-holder" {
            let level = NameBadges.brackets.first(where: { b.label.hasSuffix(" · " + $0.value) })?.key
            let suffix = level == "no1" || level == "top10" ? "-top10" : level == "top50" ? "-top50" : level == "top100" || level == "top250" ? "-top250" : level == nil ? "" : "-top1000"
            return b.id + suffix
        }
        if b.id == "since" {
            let year = b.label.replacingOccurrences(of: "Holder since ", with: "")
            return ["2025", "2026", "2027"].contains(year) ? "since-" + year : "since"
        }
        if b.id == "collector", let bracket = NameBadges.brackets.first(where: { b.label == "Top Collector · " + $0.value })?.key {
            return bracket == "no1" || bracket == "top10" ? "collector-top10" : bracket == "top50" ? "collector-top50" : bracket == "top1000" || bracket == "top500" ? "collector-top1000" : "collector-top250"
        }
        if b.id == "streak" { return b.label.hasSuffix("1 year") ? "streak-4" : b.label.hasSuffix("26 weeks") ? "streak-3" : b.label.hasSuffix("12 weeks") ? "streak-2" : "streak-1" }
        return b.id
    }
    /// The frame colour by level, matching the website's medallions.
    static func frame(_ b: NameBadge) -> Color {
        let l = b.label
        if l.contains("#1") || l.contains("Top 10") || b.id == "legendary" || b.id == "first-1" { return Color(red: 0.86, green: 0.70, blue: 0.29) }
        if l.contains("Top 50") || b.id == "epic" { return Color(red: 0.55, green: 0.70, blue: 0.86) }
        if l.contains("Top 100") || l.contains("Top 250") { return Color(red: 0.75, green: 0.62, blue: 0.35) }
        if l.contains("Top 500") || l.contains("Top 1000") { return Color(red: 0.72, green: 0.50, blue: 0.32) }
        return Theme.mint
    }
}

/// The badge's art from the website (checked: our own host, a picture, under 300 KB), else a drawn medallion.
struct BadgeArt: View {
    let badge: NameBadge
    var size: CGFloat = 56
    @AppStorage("externalMedia") private var artwork = true
    @State private var image: UIImage?
    private static let cache = NSCache<NSString, UIImage>()
    var body: some View {
        Group {
            if let image { Image(uiImage: image).resizable().scaledToFit() }
            else {
                ZStack {
                    Circle().fill(BadgeCopy.frame(badge).opacity(0.18))
                    Circle().strokeBorder(BadgeCopy.frame(badge), lineWidth: size * 0.05)
                    Image(systemName: badge.icon).font(.system(size: size * 0.36, weight: .bold)).foregroundStyle(BadgeCopy.frame(badge))
                }
            }
        }
        .frame(width: size, height: size).accessibilityHidden(true)
        .task(id: badge.id + badge.label) { image = await Self.load(BadgeCopy.artID(badge), allowed: artwork) }
    }
    @MainActor static func load(_ id: String, allowed: Bool) async -> UIImage? {
        guard allowed, !NodeEndpoints.paranoid, id.range(of: "^[a-z0-9-]{2,30}$", options: .regularExpression) != nil,
              let url = URL(string: "https://parano1dworld.com/img/badges/\(id)-128.webp") else { return nil }
        if let hit = cache.object(forKey: id as NSString) { return hit }
        var request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 10)
        request.httpShouldHandleCookies = false
        let session = URLSession(configuration: .ephemeral, delegate: RejectRedirects(), delegateQueue: nil)
        guard let (data, response) = try? await session.data(for: request), let http = response as? HTTPURLResponse, http.statusCode == 200,
              (http.mimeType ?? "").lowercased().hasPrefix("image/"), data.count <= 300_000,
              let picture = UIImage(data: data), picture.size.width <= 512, picture.size.height <= 512 else { return nil }
        cache.setObject(picture, forKey: id as NSString)
        return picture
    }
}

/// A badge with its name and meaning; tap opens the badge card.
struct BadgeTile: View {
    let badge: NameBadge
    @State private var open = false
    var body: some View {
        Button { open = true } label: {
            VStack(spacing: 4) {
                BadgeArt(badge: badge, size: 54)
                Text(L10n.t(badge.label)).font(Theme.caption2.weight(.bold)).foregroundStyle(Theme.text).lineLimit(1).minimumScaleFactor(0.7)
                Text(BadgeCopy.meaning(badge)).font(.system(size: 9.5)).foregroundStyle(Theme.secondary).lineLimit(2).multilineTextAlignment(.center)
            }.frame(width: 86).padding(.vertical, 6)
        }.buttonStyle(.plain)
        .accessibilityLabel(L10n.t(badge.label) + ", " + BadgeCopy.meaning(badge))
        .sheet(isPresented: $open) { BadgeCard(badge: badge).presentationDetents([.medium]) }
    }
}

struct BadgeCard: View {
    let badge: NameBadge
    var body: some View {
        VStack(spacing: 14) {
            BadgeArt(badge: badge, size: 128).padding(.top, 24)
            Text(L10n.t(badge.label)).font(.title2.bold())
            Text(BadgeCopy.meaning(badge)).font(Theme.subheadline).foregroundStyle(BadgeCopy.frame(badge))
            Text(BadgeCopy.rule(badge)).font(Theme.body).multilineTextAlignment(.center).padding(.horizontal, 24)
            Label(L10n.t(BadgeCopy.live), systemImage: "dot.radiowaves.left.and.right").font(Theme.caption).foregroundStyle(Theme.secondary)
                .multilineTextAlignment(.center).padding(.horizontal, 24)
            Spacer()
        }.frame(maxWidth: .infinity).background(AmbientBackground())
    }
}

// MARK: Profile stats (website's /api/names/profile/<name>; only what the holder switched on)

struct ProfileStats: Equatable {
    var rounded = false
    var isPrivate = false
    var stakingRewards: UInt64?, staking30d: UInt64?, stakingStreak: Int?
    var miningBlocks: Int?, mining30d: Int?, miningRewards: UInt64?, miningStreak: Int?
    var transactions: Int?, daysActive: Int?, walletAgeDays: Int?
    var height: UInt64?
    var isEmpty: Bool { stakingRewards == nil && miningBlocks == nil && transactions == nil }

    static func parse(_ body: [String: Any], name: String, holder: String? = nil) -> ProfileStats? {
        guard body["ok"] as? Bool == true, body["unavailable"] as? Bool != true, body["name"] as? String == name else { return nil }
        // Build 146: stats the website worked out for another address (the name's previous holder) are not shown.
        if let holder, let theirs = (body["holder"] as? String) ?? (body["address"] as? String), theirs != holder { return nil }
        func u(_ v: Any?) -> UInt64? { (v as? String).flatMap(UInt64.init) ?? (v as? NSNumber)?.uint64Value }
        func i(_ v: Any?) -> Int? { (v as? NSNumber).map { $0.intValue }.flatMap { $0 >= 0 && $0 < 10_000_000 ? $0 : nil } }
        var s = ProfileStats()
        s.isPrivate = body["private"] as? Bool == true
        if s.isPrivate { return s }
        s.rounded = body["rounded"] as? Bool == true
        s.height = u(body["height"])
        if let st = body["staking"] as? [String: Any] { s.stakingRewards = u(st["rewardsMicro"]); s.staking30d = u(st["rewards30dMicro"]); s.stakingStreak = i(st["streakWeeks"]) }
        if let m = body["mining"] as? [String: Any] { s.miningBlocks = i(m["blocks"]); s.mining30d = i(m["blocks30d"]); s.miningRewards = u(m["rewardsMicro"]); s.miningStreak = i(m["streakWeeks"]) }
        if let a = body["activity"] as? [String: Any] { s.transactions = i(a["transactions"]); s.daysActive = i(a["daysActive"]); s.walletAgeDays = i(a["walletAgeDays"]) }
        return s
    }
    static func load(_ name: String, holder: String? = nil) async -> ProfileStats? {
        guard !NodeEndpoints.paranoid, let url = URL(string: "https://parano1dworld.com/api/names/profile/" + name), !ParanoidNetwork.blocked(url) else { return nil }
        var request = URLRequest(url: url); request.timeoutInterval = 10; request.httpShouldHandleCookies = false
        let session = URLSession(configuration: .ephemeral, delegate: RejectRedirects(), delegateQueue: nil)
        guard let (data, response) = try? await session.data(for: request), (response as? HTTPURLResponse)?.statusCode == 200, data.count < 64_000,
              let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return parse(body, name: name, holder: holder)
    }
    func noid(_ micro: UInt64) -> String { (rounded ? "≈ " : "") + (Amounts.format(String(micro)) ?? "0") + " NOID" }
}

/// Tiles for the sections the holder switched on. "Total rewards", never "earned".
struct ProfileStatsBlocks: View {
    let stats: ProfileStats
    private func tile(_ icon: String, _ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Image(systemName: icon).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.mint)
            Text(value).font(Theme.subheadline.weight(.bold)).lineLimit(1).minimumScaleFactor(0.6)
            Text(label).font(Theme.caption2).foregroundStyle(Theme.secondary).lineLimit(2)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
            .background(Theme.mint.opacity(0.07), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
    var body: some View {
        let cols = [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
        VStack(alignment: .leading, spacing: 10) {
            if stats.stakingRewards != nil || stats.staking30d != nil {
                Label("Staking", systemImage: "lock.fill").font(Theme.caption.weight(.semibold)).foregroundStyle(Theme.secondary)
                LazyVGrid(columns: cols, spacing: 8) {
                    if let v = stats.stakingRewards { tile("sparkles", stats.noid(v), L10n.t("Total rewards")) }
                    if let v = stats.staking30d { tile("calendar", stats.noid(v), L10n.t("Last 30 days")) }
                    if let w = stats.stakingStreak, w > 0 { tile("flame.fill", L10n.f("%@ weeks", String(w)), L10n.t("Staking streak")) }
                }
            }
            if stats.miningBlocks != nil || stats.miningRewards != nil {
                Label("Mining", systemImage: "hammer.fill").font(Theme.caption.weight(.semibold)).foregroundStyle(Theme.secondary)
                LazyVGrid(columns: cols, spacing: 8) {
                    if let b = stats.miningBlocks { tile("cube.fill", b.formatted(), L10n.t("Blocks mined")) }
                    if let v = stats.miningRewards { tile("sparkles", stats.noid(v), L10n.t("Total rewards")) }
                    if let b = stats.mining30d { tile("calendar", b.formatted(), L10n.t("Blocks, last 30 days")) }
                    if let w = stats.miningStreak, w > 0 { tile("flame.fill", L10n.f("%@ weeks", String(w)), L10n.t("Mining streak")) }
                }
            }
            if stats.transactions != nil || stats.daysActive != nil {
                Label("Activity", systemImage: "waveform.path.ecg").font(Theme.caption.weight(.semibold)).foregroundStyle(Theme.secondary)
                LazyVGrid(columns: cols, spacing: 8) {
                    if let t = stats.transactions { tile("arrow.left.arrow.right", t.formatted(), L10n.t("Transactions")) }
                    if let d = stats.daysActive { tile("calendar.badge.checkmark", d.formatted(), L10n.t("Days active")) }
                    if let a = stats.walletAgeDays { tile("hourglass", L10n.f("%@ days", a.formatted()), L10n.t("Wallet age")) }
                }
            }
            if let h = stats.height { Text(L10n.f("From the chain at block %@", h.formatted()) + (stats.rounded ? " · " + L10n.t("amounts rounded") : "")).font(Theme.caption2).foregroundStyle(Theme.secondary) }
        }
    }
}

// MARK: Verify this profile (this phone's own node)

struct ProfileCheck: Identifiable { let id = UUID(); let ok: Bool; let text: String }

struct VerifyProfileSheet: View {
    let name: String
    let holder: String
    let serial: String
    let proofTx: String?
    let proved: Bool
    var signed = false
    let avatar: (collection: String, serial: String)?
    @EnvironmentObject private var live: LiveData
    @State private var checks: [ProfileCheck] = []
    @State private var height: UInt64?
    @State private var running = true
    var body: some View {
        List {
            Section {
                if running { ProgressView("Checking on this phone…") }
                ForEach(checks) { c in
                    Label(c.text, systemImage: c.ok ? "checkmark.circle.fill" : "xmark.circle.fill").foregroundStyle(c.ok ? Theme.mint : .orange)
                }
            } footer: {
                Text(height.map { L10n.f("Checked fresh against this phone's verified copy of the chain at block %@. Nothing was taken on trust from the website.", $0.formatted()) }
                     ?? L10n.t("Checked against this phone's verified copy of the chain."))
            }.themedRow()
        }
        .navigationTitle("Verify @" + name).navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden).background(AmbientBackground())
        .task { await run() }
    }
    private func run() async {
        defer { running = false }
        var out: [ProfileCheck] = []
        if let held = try? await live.localHoldings(owner: holder) {
            height = held.height
            let nfts = held.items.filter { $0.type == "nft" && $0.text("owner") == holder }
            let hasName = nfts.contains { $0.collection.lowercased() == NameCheck.officialCollectionID && $0.text("serial") == serial }
            out.append(ProfileCheck(ok: hasName, text: hasName ? L10n.f("@%@ (#%@) is in the holder's wallet", name, serial) : L10n.f("@%@ isn't in this wallet any more", name)))
            if let a = avatar {
                let ok = nfts.contains { $0.collection.lowercased() == a.collection && $0.text("serial") == a.serial }
                out.append(ProfileCheck(ok: ok, text: ok ? L10n.t("Profile picture NFT is still held") : L10n.t("Profile picture NFT is no longer held, so it isn't shown")))
            }
        } else {
            out.append(ProfileCheck(ok: false, text: L10n.t("This phone's node isn't ready yet. Try again once it has verified the chain.")))
        }
        if proofTx != nil || proved {
            out.append(ProfileCheck(ok: proved, text: proved ? L10n.t(signed ? "Payment details signed by the holder's wallet" : "Records were set by a payment from the holder's wallet") : L10n.t("Records couldn't be tied to the holder, so they're hidden")))
        }
        checks = out
    }
}

// MARK: Edit on the web, hide address

enum NameProfileLinks {
    /// Website kit 0128: the website draws, signs and uploads the share picture; the app only opens the page.
    static func share(_ name: String) -> URL? {
        guard NameRules.typedName(name) == name else { return nil }
        return URL(string: "https://parano1dworld.com/#Names/studio/\(name)/share")
    }
    static func studio(_ name: String, card: Bool = false) -> URL? {
        URL(string: "https://parano1dworld.com/#Names/studio/\(name)/" + (card ? "card" : "settings"))
    }
    static func hidesAddress(_ records: [String: Any]) -> Bool { (records["profile"] as? [String: Any])?["hideAddress"] as? Bool == true }
}

// MARK: Build 138: Showcase NFTs (pick up to 4, in order)

enum ShowcaseRules {
    static let limit = 4
    static let capMessage = "You can show up to 4 NFTs. Remove one to add another."
    /// Tapping an NFT: adds it at the end, or removes it if already picked. Nil when the cap stops an add.
    static func toggle(_ key: String, in selection: [String]) -> [String]? {
        if let i = selection.firstIndex(of: key) { var s = selection; s.remove(at: i); return s }
        guard selection.count < limit else { return nil }
        return selection + [key]
    }
}

/// The holder's NFTs as tiles; picked ones carry their number. A fifth tap shakes and says the cap.
struct ShowcasePicker: View {
    let held: [NativeItem]
    @Binding var selection: [String]
    @EnvironmentObject private var wallet: WalletState
    @AppStorage("externalMedia") private var artwork = true
    @State private var capNote = false
    @State private var shake = 0
    private func key(_ i: NativeItem) -> String { i.collection.lowercased() + ":" + i.text("serial") }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if held.isEmpty {
                Text("This wallet holds no NFTs to show yet.").font(Theme.caption).foregroundStyle(Theme.secondary)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 72), spacing: 10)], spacing: 10) {
                    ForEach(held, id: \.id) { item in
                        let k = key(item)
                        let place = selection.firstIndex(of: k)
                        Button {
                            if let next = ShowcaseRules.toggle(k, in: selection) {
                                withAnimation(.spring(response: 0.25)) { selection = next; capNote = false }
                                UISelectionFeedbackGenerator().selectionChanged()
                            } else {
                                withAnimation(.default) { capNote = true; shake += 1 }
                                UINotificationFeedbackGenerator().notificationOccurred(.warning)
                            }
                        } label: {
                            AssetRowIcon(item: item, size: 72, enabled: artwork && !wallet.locked, allowNetwork: !wallet.offlineMode)
                                .frame(width: 72, height: 72).clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(place != nil ? Theme.mint : Theme.line, lineWidth: place != nil ? 3 : 1))
                                .overlay(alignment: .topTrailing) {
                                    if let place {
                                        Text("\(place + 1)").font(.caption.bold()).foregroundStyle(Theme.background)
                                            .frame(width: 22, height: 22).background(Circle().fill(Theme.mint)).offset(x: 6, y: -6)
                                    }
                                }
                                .opacity(place == nil && selection.count >= ShowcaseRules.limit ? 0.45 : 1)
                                .overlay(alignment: .bottom) {
                                    Text("#" + item.text("serial")).font(.system(size: 9, weight: .semibold).monospacedDigit())
                                        .padding(.horizontal, 4).background(Capsule().fill(.black.opacity(0.55))).foregroundStyle(.white).padding(.bottom, 3)
                                }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L10n.f("NFT #%@", item.text("serial")) + (place.map { ", " + L10n.f("shown %@ of %@", String($0 + 1), String(ShowcaseRules.limit)) } ?? ""))
                    }
                }
                .modifier(ShakeEffect(shakes: CGFloat(shake)))
                if capNote {
                    Label(L10n.t(ShowcaseRules.capMessage), systemImage: "exclamationmark.circle.fill")
                        .font(Theme.caption.weight(.semibold)).foregroundStyle(.orange).transition(.opacity)
                }
                if !selection.isEmpty {
                    Button(role: .destructive) { withAnimation { selection = []; capNote = false } } label: { Text("Clear showcase") }.font(Theme.caption)
                }
            }
        }
    }
}

struct ShakeEffect: GeometryEffect {
    var shakes: CGFloat
    var animatableData: CGFloat { get { shakes } set { shakes = newValue } }
    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: 6 * sin(shakes * .pi * 4), y: 0))
    }
}

/// The profile's Showcase: up to 4 tiles, each opening its NFT.
struct ShowcaseGrid: View {
    let items: [NativeItem]
    @EnvironmentObject private var wallet: WalletState
    @AppStorage("externalMedia") private var artwork = true
    var body: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
            ForEach(items, id: \.id) { item in
                NavigationLink { NFTDetail(item: item) } label: {
                    AssetRowIcon(item: item, size: 150, enabled: artwork && !wallet.locked, allowNetwork: !wallet.offlineMode)
                        .aspectRatio(1, contentMode: .fit).frame(maxWidth: .infinity)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(alignment: .bottomLeading) {
                            Text("#" + item.text("serial")).font(.caption2.bold().monospacedDigit()).padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Capsule().fill(.black.opacity(0.55))).foregroundStyle(.white).padding(6)
                        }
                }.buttonStyle(.plain)
            }
        }
    }
}

/// Build 146 (owner 25 Dec: "when I share it looks terrible"): a link alone lets the other app crop the name's square
/// art into a wide preview. The share now carries this 1200 x 628 card, drawn on the phone, with the link as its text.
enum NameShareCard {
    struct Content {
        let name: String
        let tier: String
        let serial: String
        let picture: UIImage?
        let badges: [(label: String, art: UIImage?, tint: Color)]
    }
    static func line(tier: String, serial: String) -> String {
        (tier.isEmpty ? "" : tier + " · ") + "Parano1d Names #" + serial
    }
    @MainActor static func render(name: String, tier: String, serial: String, picture: UIImage?, badges: [NameBadge], artwork: Bool) async -> UIImage? {
        guard NameRules.typedName(name) == name else { return nil }
        var shown: [(label: String, art: UIImage?, tint: Color)] = []
        for b in badges.prefix(5) { shown.append((L10n.t(b.label), await BadgeArt.load(BadgeCopy.artID(b), allowed: artwork), BadgeCopy.frame(b))) }
        let content = Content(name: name, tier: tier, serial: serial, picture: picture, badges: shown)
        let renderer = ImageRenderer(content: NameShareCardView(content: content)
            .frame(width: SocialCard.size.width, height: SocialCard.size.height).environment(\.colorScheme, .dark))
        renderer.scale = 1
        renderer.proposedSize = ProposedViewSize(SocialCard.size)
        return renderer.uiImage
    }
}

struct NameShareCardView: View {
    let content: NameShareCard.Content
    var body: some View {
        ZStack {
            SocialCard.background
            RadialGradient(colors: [SocialCard.gold.opacity(0.20), .clear], center: .trailing, startRadius: 0, endRadius: 640)
            RadialGradient(colors: [SocialCard.ring.opacity(0.14), .clear], center: .topLeading, startRadius: 0, endRadius: 560)
            HStack(alignment: .center, spacing: 44) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 14) {
                        Image("Brand").resizable().scaledToFit().frame(width: 48, height: 48).clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                        Text(verbatim: "PARANO1D WORLD").font(.system(size: 24, weight: .heavy)).tracking(1.5).foregroundStyle(.white)
                    }
                    Spacer(minLength: 16)
                    Text(verbatim: "@" + content.name).font(.system(size: 104, weight: .heavy)).foregroundStyle(.white).lineLimit(1).minimumScaleFactor(0.35)
                    Text(verbatim: NameShareCard.line(tier: content.tier, serial: content.serial))
                        .font(.system(size: 30, weight: .semibold)).foregroundStyle(SocialCard.gold).lineLimit(1).minimumScaleFactor(0.6).padding(.top, 4)
                    if !content.badges.isEmpty {
                        HStack(alignment: .top, spacing: 18) {
                            ForEach(Array(content.badges.enumerated()), id: \.offset) { _, b in
                                VStack(spacing: 8) {
                                    if let art = b.art { Image(uiImage: art).resizable().scaledToFit().frame(width: 84, height: 84) }
                                    else { Circle().strokeBorder(b.tint, lineWidth: 4).background(Circle().fill(b.tint.opacity(0.18))).frame(width: 84, height: 84) }
                                    Text(verbatim: b.label).font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
                                        .multilineTextAlignment(.center).lineLimit(2).minimumScaleFactor(0.7).frame(width: 112)
                                }
                            }
                        }.padding(.top, 30)
                    }
                    Spacer(minLength: 16)
                    Text(verbatim: "parano1dworld.com/@" + content.name).font(.system(size: 24, weight: .medium, design: .monospaced)).foregroundStyle(SocialCard.muted).lineLimit(1).minimumScaleFactor(0.6)
                }.frame(maxWidth: .infinity, alignment: .leading)
                Group {
                    if let picture = content.picture { Image(uiImage: picture).resizable().scaledToFill() }
                    else { ZStack { SocialCard.gold.opacity(0.14); Text(verbatim: "@").font(.system(size: 220, weight: .heavy)).foregroundStyle(SocialCard.gold) } }
                }
                .frame(width: 440, height: 440).clipShape(RoundedRectangle(cornerRadius: 36, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 36, style: .continuous).strokeBorder(SocialCard.gold.opacity(0.55), lineWidth: 3))
            }.padding(.horizontal, 56).padding(.vertical, 44)
        }.frame(width: SocialCard.size.width, height: SocialCard.size.height)
    }
}
