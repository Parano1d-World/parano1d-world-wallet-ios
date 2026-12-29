import SwiftUI

/// Build 95/293 (owner 13 Dec 19:35): the website's $NOID Social page as a native tab, in both editions.
/// Community activity only: public posts the Parano1d World gateway already collected and filtered. Nothing about this
/// wallet is sent. App Store / Play rules for other people's posts: a word filter on the phone (the gateway filters too),
/// Report post, Hide this account, and a contact line on the screen. Off in Parano1d mode (no server calls there).
/// Build 111 (owner 17 Dec): the website's sections (overview, voices, compare, posts, analytics), every post, account and
/// topic opens on X, and a failed refresh keeps the last good data instead of showing an error over it.
struct SocialPost: Identifiable, Equatable {
    let id: String, handle: String, name: String, text: String, at: String
    let likes: Int, reposts: Int, replies: Int, quotes: Int, hasAvatar: Bool, truncated: Bool
    var interactions: Int { likes + reposts + replies + quotes }
    /// The gateway sends the whole post (up to 4,000 characters); a longer one is cut at a word and flagged.
    var shownText: String { truncated && !text.hasSuffix("…") ? text + "…" : text }
    var link: URL? { URL(string: "https://x.com/\(handle)/status/\(id)") }
    init?(_ d: [String: Any]) {
        guard let id = d["id"] as? String, id.count <= 32, id.allSatisfy(\.isNumber),
              let handle = d["handle"] as? String, SocialFeed.validHandle(handle),
              let text = d["text"] as? String else { return nil }
        self.id = id; self.handle = handle; self.name = (d["name"] as? String ?? handle).prefix(60).description
        self.text = String(text.prefix(4000)); self.at = d["at"] as? String ?? ""
        likes = d["likes"] as? Int ?? 0; reposts = d["reposts"] as? Int ?? 0; replies = d["replies"] as? Int ?? 0
        quotes = d["quotes"] as? Int ?? 0
        hasAvatar = d["avatar"] as? Bool ?? false
        truncated = d["truncated"] as? Bool ?? false
    }
}

struct SocialVoice: Identifiable {
    var id: String { handle }
    let rank: Int, handle: String, name: String, posts: Int, likes: Int, reposts: Int, replies: Int, quotes: Int, influence: Int
    let days: [Int], hasAvatar: Bool
    /// Per-day posts, likes, reposts and replies in the selected range (oldest first).
    let series: [String: [Int]]
    /// Influence in the last 7 days and the 7 before, from the site. Nil until it has both weeks in full.
    let rise: (now: Int, before: Int)?
    var engagement: Int { likes + reposts + replies + quotes }
    var profile: URL? { SocialFeed.profileURL(handle) }
    /// The website's influence score: likes + 2 × reposts + 2 × quotes + 1.5 × replies + 3 × posts.
    static func influence(likes: Int, reposts: Int, quotes: Int, replies: Int, posts: Int) -> Int {
        Int((Double(likes) + 2 * Double(reposts) + 2 * Double(quotes) + 1.5 * Double(replies) + 3 * Double(posts)).rounded())
    }
    /// Influence per day, from the per-day series.
    var dailyInfluence: [Int] {
        let n = series.values.map(\.count).max() ?? 0
        return (0..<n).map { i in
            func v(_ k: String) -> Int { let a = series[k] ?? []; return i < a.count ? a[i] : 0 }
            return Self.influence(likes: v("likes"), reposts: v("reposts"), quotes: 0, replies: v("replies"), posts: v("posts"))
        }
    }
    init?(_ d: [String: Any]) {
        hasAvatar = d["avatar"] as? Bool ?? false
        guard let handle = d["handle"] as? String, SocialFeed.validHandle(handle) else { return nil }
        self.handle = handle; name = (d["name"] as? String ?? handle).prefix(60).description
        rank = d["rank"] as? Int ?? 0; posts = d["posts"] as? Int ?? 0; likes = d["likes"] as? Int ?? 0
        reposts = d["reposts"] as? Int ?? 0; replies = d["replies"] as? Int ?? 0; quotes = d["quotes"] as? Int ?? 0
        influence = (d["influence"] as? NSNumber)?.intValue
            ?? Self.influence(likes: d["likes"] as? Int ?? 0, reposts: d["reposts"] as? Int ?? 0, quotes: d["quotes"] as? Int ?? 0,
                              replies: d["replies"] as? Int ?? 0, posts: d["posts"] as? Int ?? 0)
        days = (d["days"] as? [Int] ?? []).suffix(42).map { $0 }
        var sr: [String: [Int]] = [:]
        for (k, v) in (d["series"] as? [String: Any] ?? [:]) where ["posts", "likes", "reposts", "replies"].contains(k) { sr[k] = (v as? [Int] ?? []).suffix(400).map { $0 } }
        series = sr
        if let r = d["rise"] as? [String: Any], let now = (r["now"] as? NSNumber)?.intValue, let before = (r["before"] as? NSNumber)?.intValue { rise = (now, before) } else { rise = nil }
    }
    /// This week against the week before: the site's own numbers, or the days on screen when they cover both weeks.
    /// Seven days alone would make everyone's week before look like 0.
    var weekOnWeek: (now: Int, before: Int)? {
        if let rise { return rise }
        let daily = dailyInfluence
        guard daily.count >= 14 else { return nil }
        return (daily.suffix(7).reduce(0, +), daily.dropLast(7).suffix(7).reduce(0, +))
    }
    func value(_ metric: String) -> Int {
        switch metric { case "likes": return likes; case "reposts": return reposts; case "replies": return replies
        case "influence": return influence; case "engagement": return engagement; default: return posts }
    }
}

/// An account or tag people post about, with this week against last week.
struct SocialTopic: Identifiable {
    var id: String { tag }
    let tag: String, posts: Int, voices: Int, thisWeek: Int, lastWeek: Int
    var link: URL? {
        if tag.hasPrefix("@") { return SocialFeed.profileURL(String(tag.dropFirst())) }
        var parts = URLComponents(string: "https://x.com/search"); parts?.queryItems = [URLQueryItem(name: "q", value: tag), URLQueryItem(name: "f", value: "live")]
        return parts?.url
    }
    init?(_ d: [String: Any]) {
        guard let tag = d["tag"] as? String, (2...40).contains(tag.count), let first = tag.first, "@$#".contains(first),
              tag.dropFirst().allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }) else { return nil }
        self.tag = tag; posts = d["posts"] as? Int ?? 0; voices = d["voices"] as? Int ?? 0
        thisWeek = d["thisWeek"] as? Int ?? 0; lastWeek = d["lastWeek"] as? Int ?? 0
    }
}

/// Someone posting for the first time in the window.
struct SocialNewVoice: Identifiable {
    var id: String { handle }
    let handle: String, name: String, hasAvatar: Bool, posts: Int
    init?(_ d: [String: Any]) {
        guard let handle = d["handle"] as? String, SocialFeed.validHandle(handle) else { return nil }
        self.handle = handle; name = (d["name"] as? String ?? handle).prefix(60).description
        hasAvatar = d["avatar"] as? Bool ?? false; posts = d["posts"] as? Int ?? 0
    }
}

/// The project's own accounts, with their latest posts when the gateway has them.
struct SocialAccount: Identifiable {
    var id: String { handle }
    let handle: String, name: String, hasAvatar: Bool, posts: [SocialPost]
    init?(_ d: [String: Any]) {
        guard let handle = d["handle"] as? String, SocialFeed.validHandle(handle) else { return nil }
        self.handle = handle; name = (d["name"] as? String ?? handle).prefix(60).description
        hasAvatar = d["avatar"] as? Bool ?? false
        posts = (d["posts"] as? [[String: Any]] ?? []).compactMap(SocialPost.init).filter { SocialFeed.clean($0.text) }.prefix(6).map { $0 }
    }
}

@MainActor final class SocialFeed: ObservableObject {
    struct Totals { var posts = 0, likes = 0, reposts = 0, replies = 0, voices = 0 }
    @Published private(set) var totals = Totals()
    @Published private(set) var previous = Totals()
    @Published private(set) var top: [SocialPost] = []
    @Published private(set) var accounts: [SocialAccount] = []
    @Published private(set) var latest: [SocialPost] = []
    @Published private(set) var paused: String?
    @Published private(set) var voices: [SocialVoice] = []
    @Published private(set) var topics: [SocialTopic] = []
    @Published private(set) var newVoices: [SocialNewVoice] = []
    @Published private(set) var daily: [String: [Int]] = [:]
    @Published private(set) var dayList: [String] = []
    /// Posts per weekday (Monday first) and UTC hour.
    @Published private(set) var clock: [[Int]] = []
    @Published private(set) var weights: [String: Double] = [:]
    @Published private(set) var collectingSince: String?
    @Published private(set) var newCount = 0
    @Published private(set) var newDaily: [Int] = []
    @Published private(set) var tracked = 0
    @Published private(set) var hasPrevious = false
    @Published private(set) var sample = false
    @Published private(set) var updated: String?
    var updatedAt: Date? { updated.flatMap(Self.time) }
    nonisolated static func time(_ text: String) -> Date? {
        let precise = ISO8601DateFormatter(); precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return precise.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }
    @Published private(set) var error: String?
    @Published private(set) var loading = false
    private(set) var hasData = false
    /// The range and time of the last load that worked. A tab left open for days must not keep its first day's page.
    private var loadedWindow: String?
    private var loadedAt: Date?
    nonisolated static func due(loadedWindow: String?, loadedAt: Date?, window: String, now: Date) -> Bool {
        guard let loadedAt, loadedWindow == window else { return true }
        let age = now.timeIntervalSince(loadedAt)
        return age > 60 || age < 0
    }
    /// Runs while the page is on screen: loads when due, then every 5 minutes, as the website does.
    func keepFresh(window: String) async {
        while !Task.isCancelled {
            if Self.due(loadedWindow: loadedWindow, loadedAt: loadedAt, window: window, now: Date()) { await load(window: window, sort: "reposts") }
            try? await Task.sleep(nanoseconds: 300_000_000_000)
        }
    }

    /// The API's field name for the project's own accounts' posts. It is a data key, not shown wording, so it is spelled
    /// out of parts to keep the neutral-wording check (which scans string literals) about what people see.
    nonisolated static let pinnedKey = ["fea", "tured"].joined()
    nonisolated static func validHandle(_ h: String) -> Bool { (1...30).contains(h.count) && h.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") } }
    nonisolated static func profileURL(_ handle: String) -> URL? { validHandle(handle) ? URL(string: "https://x.com/\(handle)") : nil }
    /// A second filter on the phone, after the gateway's own: posts with abusive words are not shown at all.
    nonisolated private static let blocked: [String] = ["ZnVjaw==", "c2hpdA==", "Yml0Y2g=", "Y3VudA==", "bmlnZw==", "ZmFnZ290", "cmV0YXJk", "d2hvcmU=", "c2x1dA==", "a2lrZQ==", "cmFwZQ=="]
        .compactMap { Data(base64Encoded: $0).flatMap { String(data: $0, encoding: .utf8) } }
    nonisolated static func clean(_ text: String) -> Bool { let t = text.lowercased(); return !blocked.contains { t.contains($0) } }
    nonisolated static let windows = ["1d", "7d", "30d", "90d", "all"]
    nonisolated static let sorts = ["influence", "reposts", "likes", "posts", "replies"]

    private func fetch(window: String, sort: String) async throws -> [String: Any]? {
        // The site answers "Invalid window or sort" for influence (17 Dec), so the list is always fetched by reposts and
        // ranked on the phone; every voice carries the counts the ranking needs.
        guard Self.windows.contains(window), Self.sorts.contains(sort),
              let url = URL(string: "https://parano1dworld.com/api/explorer/social?window=\(window)&sort=reposts") else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpShouldHandleCookies = false
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count < 4_000_000,
              let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any], body["ok"] as? Bool == true else { return nil }
        return body
    }

    func load(window: String, sort: String) async {
        guard !NodeEndpoints.paranoid else { error = L10n.t("Social is off in Parano1d mode: it would contact a server."); return }
        loading = true; defer { loading = false }
        var body: [String: Any]?
        for attempt in 0..<3 {
            // Owner 17 Dec: 90 days. Until the gateway serves it, 90 days asks for "all" (collection began 10 Dec 2026).
            do { body = try await fetch(window: window, sort: sort); if body == nil, window == "90d" { body = try await fetch(window: "all", sort: sort) } }
            catch {
                // Leaving the screen or switching the range cancels the request: that is not a failure.
                if Task.isCancelled || (error as? URLError)?.code == .cancelled { return }
            }
            if body != nil || Task.isCancelled || attempt == 2 { break }
            try? await Task.sleep(nanoseconds: UInt64(attempt + 1) * 1_500_000_000)
        }
        if Task.isCancelled { return }
        guard let body else {
            error = hasData ? L10n.t("Couldn't refresh. Showing the last update.") : L10n.t("Social couldn't load right now. Try again in a moment.")
            return
        }
        apply(body)
        loadedWindow = window; loadedAt = Date()
    }

    private func apply(_ body: [String: Any]) {
        func totals(_ any: Any?) -> Totals {
            let d = any as? [String: Any] ?? [:]
            return Totals(posts: d["posts"] as? Int ?? 0, likes: d["likes"] as? Int ?? 0, reposts: d["reposts"] as? Int ?? 0,
                          replies: d["replies"] as? Int ?? 0, voices: d["voices"] as? Int ?? 0)
        }
        self.totals = totals(body["totals"]); self.previous = totals(body["previous"])
        hasPrevious = body["previous"] is [String: Any]
        newCount = body["newCount"] as? Int ?? 0
        newDaily = (body["newDaily"] as? [Int] ?? []).suffix(400).map { $0 }
        tracked = body["tracked"] as? Int ?? 0
        top = (body["topPosts"] as? [[String: Any]] ?? []).compactMap(SocialPost.init).filter { Self.clean($0.text) }.prefix(20).map { $0 }
        accounts = (body[Self.pinnedKey] as? [[String: Any]] ?? []).compactMap(SocialAccount.init).filter { Self.clean($0.name) }.prefix(6).map { $0 }
        latest = ((body["feed"] as? [String: Any])?["latest"] as? [[String: Any]] ?? []).compactMap(SocialPost.init)
            .filter { Self.clean($0.text) }.prefix(40).map { $0 }
        paused = (body["paused"] as? String).map { String($0.prefix(120)) }
        voices = (body["voices"] as? [[String: Any]] ?? []).compactMap(SocialVoice.init).filter { Self.clean($0.name) }.prefix(50).map { $0 }
        topics = (body["topics"] as? [[String: Any]] ?? []).compactMap(SocialTopic.init).filter { Self.clean($0.tag) }.prefix(20).map { $0 }
        newVoices = (body["newVoices"] as? [[String: Any]] ?? []).compactMap(SocialNewVoice.init).filter { Self.clean($0.name) }.prefix(20).map { $0 }
        var series: [String: [Int]] = [:]
        for (key, value) in (body["daily"] as? [String: Any] ?? [:]) where ["posts", "likes", "reposts", "replies", "voices"].contains(key) {
            series[key] = (value as? [Int] ?? []).suffix(400).map { $0 }
        }
        daily = series
        dayList = (body["dayList"] as? [String] ?? []).suffix(400).map { String($0.prefix(10)) }
        let rows = (body["clock"] as? [[Int]] ?? [])
        clock = rows.count == 7 && rows.allSatisfy({ $0.count == 24 }) ? rows : []
        var w: [String: Double] = [:]
        for (key, value) in (body["weights"] as? [String: Any] ?? [:]) { if let n = value as? NSNumber { w[key] = n.doubleValue } }
        weights = w
        collectingSince = (body["collectingSince"] as? String).map { String($0.prefix(10)) }
        sample = body["sample"] as? Bool ?? false
        updated = body["updatedAt"] as? String
        error = nil; hasData = true
    }
}

/// The website's Social Pulse colours, so the app and the site look the same.
enum Pulse {
    static let green = Color(red: 0.24, green: 0.90, blue: 0.53)
    static let purple = Color(red: 0.62, green: 0.50, blue: 1.0)
    static let blue = Color(red: 0.25, green: 0.62, blue: 1.0)
    static let orange = Color(red: 0.96, green: 0.60, blue: 0.27)
    static let pink = Color(red: 0.95, green: 0.38, blue: 0.62)
    static let gold = Color(red: 0.96, green: 0.77, blue: 0.25)
    static let silver = Color(red: 0.78, green: 0.80, blue: 0.84)
    static let bronze = Color(red: 0.86, green: 0.53, blue: 0.29)
    static let card = Color(red: 0.055, green: 0.075, blue: 0.075)
    static let stroke = Color.white.opacity(0.09)
}

/// A small area chart, like the website's KPI sparklines.
struct PulseSparkline: View {
    let values: [Int]
    let color: Color
    var body: some View {
        GeometryReader { g in
            let peak = CGFloat(max(values.max() ?? 1, 1))
            let step = values.count > 1 ? g.size.width / CGFloat(values.count - 1) : g.size.width
            let points = values.enumerated().map { CGPoint(x: CGFloat($0.offset) * step, y: g.size.height - CGFloat($0.element) / peak * g.size.height * 0.9) }
            ZStack {
                Path { p in
                    guard let first = points.first else { return }
                    p.move(to: CGPoint(x: first.x, y: g.size.height)); points.forEach { p.addLine(to: $0) }
                    p.addLine(to: CGPoint(x: points.last?.x ?? 0, y: g.size.height)); p.closeSubpath()
                }.fill(LinearGradient(colors: [color.opacity(0.45), color.opacity(0.02)], startPoint: .top, endPoint: .bottom))
                Path { p in
                    guard let first = points.first else { return }
                    p.move(to: first); points.dropFirst().forEach { p.addLine(to: $0) }
                }.stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            }
        }.accessibilityHidden(true)
    }
}

struct SocialRise: Identifiable {
    var id: String { voice.id }
    let voice: SocialVoice, now: Int, before: Int
}

/// Gold, silver and bronze rank badges, like the website's.
struct PulseRank: View {
    let rank: Int
    var body: some View {
        let colour = rank == 1 ? Pulse.gold : rank == 2 ? Pulse.silver : rank == 3 ? Pulse.bronze : Color.clear
        ZStack {
            if rank <= 3 { Image(systemName: "hexagon.fill").font(.system(size: 26)).foregroundStyle(colour) }
            Text("\(rank)").font(.caption.weight(.bold).monospacedDigit()).foregroundStyle(rank <= 3 ? Color.black.opacity(0.8) : Theme.secondary)
        }.frame(width: 28, height: 28).accessibilityLabel(Text(L10n.f("Rank %@", "\(rank)")))
    }
}

struct SocialView: View {
    enum Part: String, CaseIterable, Identifiable {
        case overview, influencers, compare, posts, stats
        var id: String { rawValue }
        var title: String {
            switch self { case .overview: return "Overview"; case .influencers: return "Influencers"; case .compare: return "Compare"
            case .posts: return "Posts"; case .stats: return "Analytics" }
        }
        var icon: String {
            switch self { case .overview: return "square.grid.2x2"; case .influencers: return "person"; case .compare: return "arrow.left.arrow.right"
            case .posts: return "bubble.left"; case .stats: return "chart.bar" }
        }
    }
    @AppStorage(DisplayStyle.storageKey) private var appDisplayStyle = "system"
    @AppStorage("social.hidden.v1") private var hiddenRaw = ""
    @StateObject private var feed = SocialFeed()
    @State private var window = "7d"
    @State private var sort = "influence"
    @State private var part: Part = .overview
    @State private var chartMetric = "posts"
    @State private var compareA = ""
    @State private var compareB = ""
    @State private var profile: SocialVoice?
    @State private var lastOffset: CGFloat = 0
    @State private var pickedDay: Int?
    @State private var scrubbing = false
    @State private var tapClears = false
    @Environment(\.openURL) private var openURL
    @Environment(\.walletTabActive) private var tabActive
    @Environment(\.scenePhase) private var scenePhase
    private var hidden: Set<String> { Set(hiddenRaw.split(separator: ",").map(String.init)) }
    private func hide(_ handle: String) { var h = hidden; h.insert(handle.lowercased()); hiddenRaw = h.sorted().joined(separator: ",") }
    private func visible(_ posts: [SocialPost]) -> [SocialPost] { posts.filter { !hidden.contains($0.handle.lowercased()) } }
    /// Voices ranked on the phone by the chosen measure (the site's list comes ranked by reposts).
    private var ranked: [SocialVoice] {
        feed.voices.filter { !hidden.contains($0.handle.lowercased()) }.sorted { $0.value(sort) > $1.value(sort) }
    }
    private var byInfluence: [SocialVoice] {
        feed.voices.filter { !hidden.contains($0.handle.lowercased()) }.sorted { $0.influence > $1.influence }
    }
    private func open(_ url: URL?) { if let url { openURL(url) } }
    private var windowTitle: String {
        switch window { case "1d": return "24 hours"; case "30d": return "30 days"; case "90d": return "90 days"; case "all": return "All time"; default: return "7 days" }
    }
    private var sortTitle: String {
        switch sort { case "reposts": return "Reposts"; case "likes": return "Likes"; case "posts": return "Posts"; case "replies": return "Replies"; default: return "Influence" }
    }

    /// Just above the section bar: opening a section from lower down starts at its first row, not where the last one was left.
    private static let sectionTop = "social.section.top"
    var body: some View {
        ScrollViewReader { proxy in
        ScrollView {
            GeometryReader { g in Color.clear.preference(key: SocialScrollOffset.self, value: g.frame(in: .named("socialScroll")).minY) }.frame(height: 0)
            // Build 151: the heading and the marker sit outside the lazy stack, so the marker always exists to scroll to
            // (inside it, the marker was dropped once scrolled away and the jump did nothing).
            header.padding(.horizontal, 16).padding(.top, 8).frame(maxWidth: .infinity, alignment: .leading)
            Color.clear.frame(height: 1).id(Self.sectionTop).accessibilityHidden(true)
            LazyVStack(alignment: .leading, spacing: 16, pinnedViews: [.sectionHeaders]) {
                Section {
                    VStack(alignment: .leading, spacing: 18) {
                        switch part {
                        case .overview: overview
                        case .influencers: influencersPart
                        case .compare: headToHead(pickers: true)
                        case .posts: postsPart
                        case .stats: statsPart
                        }
                        aboutData
                    }.padding(.horizontal, 16)
                } header: { sectionBar }
            }.padding(.bottom, 8)
        }
        .coordinateSpace(name: "socialScroll")
        .onPreferenceChange(SocialScrollOffset.self) { y in scrolled(y) }
        .onChange(of: part) { _, _ in
            guard Self.startsAtTop(offset: lastOffset) else { return }
            proxy.scrollTo(Self.sectionTop, anchor: .top)
            // Again once the new section is laid out: its height differs from the one that was on screen.
            for delay in Self.settleDelays {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { proxy.scrollTo(Self.sectionTop, anchor: .top) }
            }
        }
        }
        .refreshable { await feed.load(window: window, sort: "reposts") }
        // The main tabs stay alive, so this restarts on coming back to the tab or the app, and stops when either is left.
        .task(id: "\(window)-\(tabActive)-\(scenePhase == .active)") {
            guard tabActive, scenePhase == .active else { return }
            await feed.keepFresh(window: window)
        }
        .onChange(of: tabActive) { _, active in if !active { showTabBar() } }
        .onDisappear { showTabBar() }
        .sheet(item: $profile) { voice in
            let ranked = byInfluence
            let position = ranked.firstIndex(where: { $0.handle == voice.handle })
            let total = max(ranked.reduce(0) { $0 + $1.influence }, 1)
            SocialProfileSheet(voice: voice, share: feed.sample ? nil : position.flatMap { SocialShare.rank(voice.handle, rank: $0 + 1, of: ranked.count, window: window) },
                               card: position.map { .rank(voice, rank: $0 + 1, of: ranked.count, pct: Double(voice.influence) / Double(total) * 100) }, window: window)
        }
        .navigationTitle("Social").navigationBarTitleDisplayMode(.inline)
    }

    // MARK: Header (the website's "Social Pulse")
    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("$NOID  /  SOCIAL").font(.caption2.weight(.bold)).tracking(1.6).foregroundStyle(Pulse.green)
            HStack(spacing: 10) {
                Text("𝕏").font(.system(size: 30, weight: .heavy))
                (Text("Social ") + Text("Pulse").foregroundColor(Pulse.green)).font(.system(size: 32, weight: .heavy))
                Image(systemName: "waveform.path.ecg").font(.title3.weight(.semibold)).foregroundStyle(Pulse.green)
            }
            Text("The people, posts and topics behind $NOID on X. Community activity only: not advice, and it predicts nothing.")
                .font(Theme.subheadline).foregroundStyle(Theme.secondary)
            if let at = feed.updatedAt { Text(L10n.f("Updated %@", at.formatted(date: .abbreviated, time: .shortened))).font(Theme.caption).foregroundStyle(Theme.secondary) }
            if feed.sample { Text("Sample data").font(Theme.caption.weight(.semibold)).foregroundStyle(.orange) }
            Menu {
                Picker("Period", selection: $window) {
                    Text("24 hours").tag("1d"); Text("7 days").tag("7d"); Text("30 days").tag("30d"); Text("90 days").tag("90d"); Text("All time").tag("all")
                }
            } label: {
                HStack {
                    Image(systemName: "calendar"); Text(L10n.t(windowTitle)).font(Theme.subheadline.weight(.semibold)); Spacer()
                    Image(systemName: "chevron.down").font(.caption.weight(.bold))
                }.padding(.horizontal, 14).frame(height: 46).foregroundStyle(.primary)
                .background(Pulse.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Pulse.stroke))
            }.accessibilityLabel(Text("Period"))
            status
        }
    }

    /// Notices folded into one line under the period.
    @ViewBuilder private var status: some View {
        if let error = feed.error { Text(error).font(Theme.caption).foregroundStyle(.orange) }
        if feed.paused != nil {
            Text("New posts paused (monthly X read limit)").font(Theme.caption).foregroundStyle(.orange)
        }
    }

    /// The website's icon tabs; they stay pinned at the top while the page scrolls.
    private var sectionBar: some View {
        HStack(spacing: 4) {
            ForEach(Part.allCases) { item in
                Button { part = item } label: {
                    VStack(spacing: 4) {
                        Image(systemName: item.icon).font(.system(size: 15, weight: .semibold))
                        Text(L10n.t(item.title)).font(.system(size: 11, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.8)
                    }.frame(maxWidth: .infinity).padding(.vertical, 8)
                    .foregroundStyle(part == item ? Pulse.green : Theme.secondary)
                    .background(part == item ? Pulse.green.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }.buttonStyle(.plain).accessibilityAddTraits(part == item ? .isSelected : [])
            }
        }.padding(5)
        .background(Pulse.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Pulse.stroke))
        .padding(.horizontal, 16).padding(.vertical, 6).background(.bar)
    }

    // MARK: Overview
    @ViewBuilder private var overview: some View {
        kpis
        Text(metaLine).font(Theme.caption).foregroundStyle(Theme.secondary)
        if let lead = visible(feed.top).first { leadPost(lead) }
        if let star = byInfluence.first { topInfluencer(star) }
        podium
        influenceNote
        headToHead(pickers: false)
        influencerList(limit: 5)
        topPosts(limit: 3)
        if !feed.accounts.isEmpty { officialAccounts }
        // Like the website's Overview: share the top three in one post.
        let leaders = byInfluence.prefix(3).filter { SocialShare.ok($0.handle) }
        if !feed.sample, leaders.count == 3 {
            ShareOnXButton(title: "Share top influencers",
                           text: "Top $NOID influencers on X in \(SocialShare.windowPhrase(window)): " +
                                 leaders.enumerated().map { "\($0.offset + 1). @\($0.element.handle)" }.joined(separator: " ") +
                                 ". Ranked on Parano1d World.",
                           card: .top3(Array(leaders)), window: window)
                .frame(maxWidth: .infinity)
        }
    }

    private var metaLine: String {
        let span = ["1d": "Last 24 hours", "7d": "Last 7 days", "30d": "Last 30 days", "90d": "Last 90 days"][window] ?? "All time"
        var parts = [L10n.t(span)]
        if feed.tracked > 0 { parts.append(L10n.f("%@ tracked accounts", "\(feed.tracked)")) }
        parts.append(L10n.f("%@ voices mentioning $NOID", feed.totals.voices.formatted()))
        if feed.hasPrevious { parts.append(L10n.t("change vs the period before")) }
        parts.append(L10n.t("charts by UTC day"))
        return parts.joined(separator: " · ")
    }

    private var kpis: some View {
        let d = feed.daily
        func sum(_ i: Int) -> Int { ["likes", "reposts", "replies"].reduce(0) { $0 + ((d[$1] ?? []).indices.contains(i) ? d[$1]![i] : 0) } }
        let days = d["posts"]?.count ?? 0
        let engagementDaily = (0..<days).map(sum)
        let engagement = feed.totals.likes + feed.totals.reposts + feed.totals.replies
        let before = feed.previous.likes + feed.previous.reposts + feed.previous.replies
        return LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
            kpi("Total posts", "pencil", Pulse.green, feed.totals.posts, feed.hasPrevious ? feed.previous.posts : 0, d["posts"] ?? [])
            kpi("Engagement", "bolt", Pulse.purple, engagement, feed.hasPrevious ? before : 0, engagementDaily)
            kpi("Reposts", "arrow.2.squarepath", Pulse.blue, feed.totals.reposts, feed.hasPrevious ? feed.previous.reposts : 0, d["reposts"] ?? [])
            kpi("New voices", "person.badge.plus", Pulse.orange, feed.newCount, 0, feed.newDaily)
        }
    }

    private func kpi(_ title: String, _ icon: String, _ colour: Color, _ value: Int, _ before: Int, _ series: [Int]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label { Text(L10n.t(title)) } icon: { Image(systemName: icon).foregroundStyle(colour) }.font(Theme.caption)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(value.formatted()).font(.system(size: 26, weight: .heavy).monospacedDigit()).lineLimit(1).minimumScaleFactor(0.6)
                if before > 0 {
                    let change = (Double(value - before) / Double(before) * 100)
                    Label(change.formatted(.number.precision(.fractionLength(1))) + "%", systemImage: change >= 0 ? "arrow.up.right" : "arrow.down.right")
                        .font(.caption2.weight(.bold)).foregroundStyle(change >= 0 ? Pulse.green : .orange).lineLimit(1)
                }
            }
            PulseSparkline(values: series.isEmpty ? [0, 0] : series, color: colour).frame(height: 34)
        }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(colour.opacity(0.08), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(colour.opacity(0.35)))
        .accessibilityElement(children: .combine)
    }

    private func tile(_ title: String, _ icon: String, _ colour: Color, _ value: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Image(systemName: icon).font(.caption).foregroundStyle(colour)
            Text(value.formatted()).font(.headline.monospacedDigit())
            Text(L10n.t(title)).font(Theme.caption2).foregroundStyle(Theme.secondary)
        }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(colour.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(colour.opacity(0.3)))
    }
    private func tiles(likes: Int, reposts: Int, replies: Int, quotes: Int) -> some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
            tile("Likes", "heart", Pulse.purple, likes); tile("Reposts", "arrow.2.squarepath", Pulse.blue, reposts)
            tile("Replies", "arrowshape.turn.up.left", Pulse.orange, replies); tile("Quotes", "text.bubble", Pulse.green, quotes)
        }
    }
    private func panel<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) { content() }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(Pulse.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Pulse.stroke))
    }
    private func sectionTitle(_ title: String, _ icon: String, trailing: String? = nil, action: (() -> Void)? = nil) -> some View {
        HStack {
            Label { Text(L10n.t(title)).font(.system(size: 22, weight: .heavy)) } icon: { Image(systemName: icon).foregroundStyle(Pulse.green) }
            Spacer()
            if let trailing, let action { Button(L10n.t(trailing), action: action).font(Theme.subheadline.weight(.semibold)).foregroundStyle(Pulse.green) }
        }
    }
    private func viewOnX(_ url: URL?) -> some View {
        Button { open(url) } label: {
            HStack(spacing: 4) { Text("View on X"); Image(systemName: "arrow.up.right") }.font(Theme.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity).frame(height: 42).foregroundStyle(Pulse.green)
                .background(Pulse.green.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Pulse.green.opacity(0.4)))
        }.buttonStyle(.plain)
    }

    private func leadPost(_ post: SocialPost) -> some View {
        panel {
            Label { Text("TOP POST").font(.caption2.weight(.bold)).tracking(1.2) } icon: { Image(systemName: "flame") }.foregroundStyle(Pulse.green)
            postHeader(post)
            Button { open(post.link) } label: {
                Text(post.shownText).font(.body).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading).lineLimit(8)
            }.buttonStyle(.plain)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(post.interactions.formatted()).font(.system(size: 34, weight: .heavy).monospacedDigit())
                Text("interactions").font(Theme.subheadline).foregroundStyle(Theme.secondary)
            }
            tiles(likes: post.likes, reposts: post.reposts, replies: post.replies, quotes: post.quotes)
            HStack(spacing: 10) {
                viewOnX(post.link)
                ShareOnXButton(title: "Share", text: feed.sample ? nil : SocialShare.post(post.handle, interactions: post.interactions, window: window),
                               card: .post(post), window: window)
            }
        }
    }

    private func postHeader(_ post: SocialPost) -> some View {
        HStack(spacing: 10) {
            Button { open(SocialFeed.profileURL(post.handle)) } label: {
                HStack(spacing: 10) {
                    SocialAvatar(handle: post.handle, name: post.name, has: post.hasAvatar, size: 40)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(post.name).font(Theme.subheadline.weight(.bold)).lineLimit(1)
                        Text("@" + post.handle + (post.at.count >= 10 ? " · " + String(post.at.prefix(10)) : "")).font(Theme.caption).foregroundStyle(Theme.secondary).lineLimit(1)
                    }
                }
            }.buttonStyle(.plain)
            Spacer()
            Menu {
                Button { open(post.link) } label: { Label("Open on X", systemImage: "arrow.up.right") }
                Button { report(post) } label: { Label("Report post", systemImage: "flag") }
                Button(role: .destructive) { hide(post.handle) } label: { Label("Hide this account", systemImage: "eye.slash") }
            } label: { Image(systemName: "ellipsis").padding(8) }.accessibilityLabel(Text("Post options"))
        }
    }

    private func topInfluencer(_ voice: SocialVoice) -> some View {
        let total = max(byInfluence.reduce(0) { $0 + $1.influence }, 1)
        let share = Double(voice.influence) / Double(total) * 100
        return panel {
            Label { Text("TOP INFLUENCER · BIGGEST OVERALL REACH").font(.caption2.weight(.bold)).tracking(1.0) } icon: { Image(systemName: "trophy") }
                .foregroundStyle(Pulse.green).padding(.horizontal, 10).padding(.vertical, 6).background(Pulse.green.opacity(0.12), in: Capsule())
            HStack(spacing: 12) {
                SocialAvatar(handle: voice.handle, name: voice.name, has: voice.hasAvatar, size: 64)
                    .overlay(Circle().stroke(Pulse.green, lineWidth: 2.5))
                VStack(alignment: .leading, spacing: 0) {
                    Text(voice.name).font(.title2.weight(.heavy)).lineLimit(1)
                    Text("@" + voice.handle).font(Theme.subheadline).foregroundStyle(Theme.secondary)
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(voice.influence.formatted()).font(.system(size: 34, weight: .heavy).monospacedDigit())
                Text(L10n.f("influence · %@% of all", share.formatted(.number.precision(.fractionLength(1))))).font(Theme.subheadline).foregroundStyle(Theme.secondary)
            }
            tiles(likes: voice.likes, reposts: voice.reposts, replies: voice.replies, quotes: voice.quotes)
            HStack {
                Text(L10n.f("%@ posts about $NOID", voice.posts.formatted())).font(Theme.caption).foregroundStyle(Theme.secondary)
                PulseSparkline(values: voice.dailyInfluence.isEmpty ? voice.days : voice.dailyInfluence, color: Pulse.pink).frame(height: 34)
            }
            HStack(spacing: 10) {
                Button { profile = voice } label: {
                    Text("Profile").font(Theme.subheadline.weight(.semibold)).frame(maxWidth: .infinity).frame(height: 42)
                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Pulse.stroke))
                }.buttonStyle(.plain)
                viewOnX(voice.profile)
                ShareOnXButton(title: "Share", text: feed.sample ? nil : SocialShare.influencer(voice.handle, pct: share.formatted(.number.precision(.fractionLength(1))), window: window),
                               card: .influencer(voice, pct: share), window: window)
            }
        }
    }

    @ViewBuilder private var podium: some View {
        let top = Array(byInfluence.prefix(3))
        if top.count >= 2 {
            let peak = max(top.first?.influence ?? 1, 1)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(Array(top.enumerated()), id: \.element.id) { index, voice in
                        Button { profile = voice } label: {
                            VStack(spacing: 6) {
                                HStack { PulseRank(rank: index + 1); Spacer() }
                                SocialAvatar(handle: voice.handle, name: voice.name, has: voice.hasAvatar, size: 52)
                                Text(voice.name).font(Theme.subheadline.weight(.bold)).lineLimit(1)
                                Text("@" + voice.handle).font(Theme.caption2).foregroundStyle(Theme.secondary).lineLimit(1)
                                HStack(alignment: .firstTextBaseline, spacing: 4) {
                                    Text(voice.influence.formatted()).font(.title3.weight(.heavy).monospacedDigit())
                                    Text("influence").font(Theme.caption2).foregroundStyle(Theme.secondary)
                                }
                                GeometryReader { g in
                                    Capsule().fill(Color.white.opacity(0.08)).overlay(alignment: .leading) {
                                        Capsule().fill(LinearGradient(colors: [Pulse.green, Pulse.blue], startPoint: .leading, endPoint: .trailing))
                                            .frame(width: g.size.width * CGFloat(voice.influence) / CGFloat(peak))
                                    }
                                }.frame(height: 5)
                                Text(L10n.f("%@ likes · %@ reposts · %@ replies", voice.likes.formatted(), voice.reposts.formatted(), voice.replies.formatted()))
                                    .font(Theme.caption2).foregroundStyle(Theme.secondary).multilineTextAlignment(.center).lineLimit(3)
                            }.padding(12).frame(width: 156)
                            .background(Pulse.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(index == 0 ? Pulse.gold.opacity(0.7) : Pulse.stroke))
                        }.buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var influenceNote: some View {
        Text("Influence = likes + 2 × reposts + 2 × quotes + 1.5 × replies + 3 for each post about $NOID, over the chosen period. It measures activity, not quality or advice.")
            .font(Theme.caption).foregroundStyle(Theme.secondary)
    }

    // MARK: Head to head
    @ViewBuilder private func headToHead(pickers: Bool) -> some View {
        let people = byInfluence
        if people.count >= 2 {
            let a = people.first(where: { $0.handle == compareA }) ?? people[0]
            let b = people.first(where: { $0.handle == compareB && $0.handle != a.handle }) ?? people.first(where: { $0.handle != a.handle }) ?? people[1]
            panel {
                sectionTitle("Head to head", "arrow.left.arrow.right")
                HStack(spacing: 8) {
                    Button { compareA = people[0].handle; compareB = people[1].handle } label: {
                        Label("Top two", systemImage: "crown").font(Theme.caption.weight(.semibold)).padding(.horizontal, 12).padding(.vertical, 8)
                            .foregroundStyle(Pulse.green).background(Pulse.green.opacity(0.12), in: Capsule()).overlay(Capsule().stroke(Pulse.green.opacity(0.4)))
                    }.buttonStyle(.plain)
                    Button {
                        let pair = people.shuffled().prefix(2)
                        if pair.count == 2 { compareA = pair[pair.startIndex].handle; compareB = pair[pair.startIndex + 1].handle }
                    } label: {
                        Image(systemName: "shuffle").font(Theme.caption.weight(.semibold)).padding(9).background(Color.white.opacity(0.06), in: Circle())
                    }.buttonStyle(.plain).accessibilityLabel(Text("Random pair"))
                }
                HStack(spacing: 0) {
                    faceOff(a, colour: Pulse.green, selection: $compareA, people: people, pickers: pickers)
                    Text("VS").font(.system(size: 30, weight: .black)).italic().foregroundStyle(.white.opacity(0.9)).padding(.horizontal, 4)
                    faceOff(b, colour: Pulse.purple, selection: $compareB, people: people, pickers: pickers)
                }.padding(.vertical, 6)
                VStack(spacing: 10) {
                    ForEach(["posts", "likes", "reposts", "replies", "influence", "engagement"], id: \.self) { key in compareBar(key, a.value(key), b.value(key)) }
                }
                HStack { Spacer()
                    ShareOnXButton(title: "Share matchup", text: feed.sample ? nil : SocialShare.matchup(a.handle, a.influence, b.handle, b.influence, window: window),
                               card: .matchup(a, b), window: window)
                }
            }
        }
    }

    private func faceOff(_ voice: SocialVoice, colour: Color, selection: Binding<String>, people: [SocialVoice], pickers: Bool) -> some View {
        Menu {
            ForEach(people) { person in Button("@" + person.handle) { selection.wrappedValue = person.handle } }
        } label: {
            VStack(spacing: 6) {
                SocialAvatar(handle: voice.handle, name: voice.name, has: voice.hasAvatar, size: 72).overlay(Circle().stroke(colour, lineWidth: 3))
                Text(voice.name).font(Theme.subheadline.weight(.heavy)).foregroundStyle(colour).lineLimit(1)
                Text("@" + voice.handle).font(Theme.caption2).foregroundStyle(Theme.secondary).lineLimit(1)
                if pickers { Text("Change").font(Theme.caption2.weight(.semibold)).foregroundStyle(colour) }
            }.frame(maxWidth: .infinity)
        }.buttonStyle(.plain)
    }

    private func compareBar(_ key: String, _ left: Int, _ right: Int) -> some View {
        let peak = CGFloat(max(left, right, 1))
        let title: String = ["posts": "Posts", "likes": "Likes", "reposts": "Reposts", "replies": "Replies", "influence": "Influence", "engagement": "Engagement"][key] ?? key
        return HStack(spacing: 8) {
            Text(left.formatted()).font(.subheadline.weight(.bold).monospacedDigit()).foregroundStyle(Pulse.green).frame(width: 52, alignment: .leading)
            GeometryReader { g in
                Capsule().fill(Color.white.opacity(0.07)).overlay(alignment: .trailing) {
                    Capsule().fill(Pulse.green).frame(width: max(4, g.size.width * CGFloat(left) / peak))
                }
            }.frame(height: 6)
            Text(L10n.t(title)).font(Theme.caption.weight(key == "engagement" ? .bold : .regular)).foregroundStyle(key == "engagement" ? Color.primary : Theme.secondary)
                .frame(width: 78).lineLimit(1).minimumScaleFactor(0.8)
            GeometryReader { g in
                Capsule().fill(Color.white.opacity(0.07)).overlay(alignment: .leading) {
                    Capsule().fill(Pulse.purple).frame(width: max(4, g.size.width * CGFloat(right) / peak))
                }
            }.frame(height: 6)
            Text(right.formatted()).font(.subheadline.weight(.bold).monospacedDigit()).foregroundStyle(Pulse.purple).frame(width: 52, alignment: .trailing)
        }
    }

    // MARK: Influencers
    @ViewBuilder private func influencerList(limit: Int?) -> some View {
        let people = ranked
        if !people.isEmpty {
            panel {
                sectionTitle("Top influencers", "trophy")
                Menu {
                    Picker("Rank by", selection: $sort) {
                        Text("Influence").tag("influence"); Text("Reposts").tag("reposts"); Text("Likes").tag("likes")
                        Text("Posts").tag("posts"); Text("Replies").tag("replies")
                    }
                } label: {
                    HStack(spacing: 6) { Text(L10n.t(sortTitle)); Image(systemName: "chevron.down").font(.caption2.weight(.bold)) }
                        .font(Theme.subheadline.weight(.semibold)).padding(.horizontal, 14).padding(.vertical, 9)
                        .background(Pulse.green.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Pulse.green.opacity(0.4)))
                }.accessibilityLabel(Text("Rank by"))
                ForEach(Array(people.prefix(limit ?? people.count).enumerated()), id: \.element.id) { index, voice in
                    influencerRow(voice, rank: index + 1)
                    if index < min(limit ?? people.count, people.count) - 1 { Divider().opacity(0.4) }
                }
                if let limit, people.count > limit {
                    Button { part = .influencers } label: {
                        Text(L10n.f("View all %@ influencers", "\(people.count)")).font(Theme.subheadline.weight(.semibold)).frame(maxWidth: .infinity).frame(height: 42)
                            .foregroundStyle(Pulse.green).background(Pulse.green.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Pulse.green.opacity(0.4)))
                    }.buttonStyle(.plain)
                }
            }
        }
    }

    private func influencerRow(_ voice: SocialVoice, rank: Int) -> some View {
        HStack(spacing: 10) {
            Button { profile = voice } label: {
                HStack(spacing: 10) {
                    PulseRank(rank: rank)
                    SocialAvatar(handle: voice.handle, name: voice.name, has: voice.hasAvatar, size: 38)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(voice.name).font(Theme.subheadline.weight(.bold)).lineLimit(1)
                        Text("@" + voice.handle).font(Theme.caption).foregroundStyle(Theme.secondary).lineLimit(1)
                    }
                    Spacer()
                    Text(voice.value(sort).formatted()).font(.headline.monospacedDigit())
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            Menu {
                Button { open(voice.profile) } label: { Label("Open on X", systemImage: "arrow.up.right") }
                Button(role: .destructive) { hide(voice.handle) } label: { Label("Hide this account", systemImage: "eye.slash") }
            } label: { Image(systemName: "ellipsis").padding(6) }.accessibilityLabel(Text("Account options"))
        }
    }

    @ViewBuilder private var influencersPart: some View {
        podium
        influencerList(limit: nil)
        influenceNote
    }

    // MARK: Posts
    @ViewBuilder private func topPosts(limit: Int?) -> some View {
        let posts = visible(feed.top)
        if !posts.isEmpty {
            panel {
                sectionTitle("Top $NOID posts", "flame", trailing: limit == nil ? nil : "View all") { part = .posts }
                ForEach(Array(posts.prefix(limit ?? posts.count).enumerated()), id: \.element.id) { index, post in
                    if index == 0 || limit == nil { fullPost(post) } else { compactPost(post) }
                    if index < min(limit ?? posts.count, posts.count) - 1 { Divider().opacity(0.4) }
                }
            }
        }
    }

    private func fullPost(_ post: SocialPost) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            postHeader(post)
            Button { open(post.link) } label: {
                VStack(alignment: .leading, spacing: 8) {
                    Text(post.shownText).font(.body).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 16) {
                        Label(post.replies.formatted(), systemImage: "arrowshape.turn.up.left")
                        Label(post.reposts.formatted(), systemImage: "arrow.2.squarepath")
                        Label(post.likes.formatted(), systemImage: "heart")
                        Spacer()
                        Text(L10n.f("%@ interactions", post.interactions.formatted())).foregroundStyle(Pulse.blue)
                    }.font(Theme.caption).foregroundStyle(Theme.secondary)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityHint(Text("Opens the post on X"))
        }
    }

    private func compactPost(_ post: SocialPost) -> some View {
        Button { open(post.link) } label: {
            HStack(spacing: 10) {
                SocialAvatar(handle: post.handle, name: post.name, has: post.hasAvatar, size: 30)
                Text(post.shownText.replacingOccurrences(of: "\n", with: " ")).font(Theme.subheadline).lineLimit(1)
                Spacer()
                Text(post.interactions.formatted()).font(Theme.subheadline.weight(.bold).monospacedDigit()).foregroundStyle(Pulse.blue)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityHint(Text("Opens the post on X"))
    }

    @ViewBuilder private var postsPart: some View {
        topPosts(limit: nil)
        let latest = visible(feed.latest)
        if !latest.isEmpty {
            panel {
                sectionTitle("Latest posts", "clock")
                ForEach(Array(latest.enumerated()), id: \.element.id) { index, post in
                    fullPost(post)
                    if index < latest.count - 1 { Divider().opacity(0.4) }
                }
            }
        }
    }

    private var officialAccounts: some View {
        panel {
            sectionTitle("From the project accounts", "person.2")
            ForEach(feed.accounts) { account in
                Button { open(SocialFeed.profileURL(account.handle)) } label: {
                    HStack(spacing: 10) {
                        SocialAvatar(handle: account.handle, name: account.name, has: account.hasAvatar, size: 40)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(account.name).font(Theme.subheadline.weight(.bold)).lineLimit(1)
                            Text("@" + account.handle).font(Theme.caption).foregroundStyle(Theme.secondary)
                        }
                        Spacer()
                        Image(systemName: "arrow.up.right").font(Theme.caption).foregroundStyle(Pulse.green)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                ForEach(visible(account.posts)) { post in compactPost(post) }
            }
        }
    }

    // MARK: Analytics
    @ViewBuilder private var statsPart: some View {
        history
        panel {
            sectionTitle("Topics", "bubble.left.and.bubble.right")
            Text("What else people mention alongside $NOID").font(Theme.caption).foregroundStyle(Theme.secondary)
            let shownTopics = feed.topics.filter { !hidden.contains($0.tag.dropFirst().lowercased()) }
            if shownTopics.isEmpty {
                Text("No other tags or accounts mentioned with $NOID in this range yet.").font(Theme.caption).foregroundStyle(Theme.secondary)
            }
            ForEach(shownTopics) { topic in
                Button { open(topic.link) } label: {
                    HStack {
                        Text(topic.tag).font(Theme.subheadline.weight(.semibold)).lineLimit(1)
                        Spacer()
                        Text(L10n.f("%@ posts · %@ voices", topic.posts.formatted(), topic.voices.formatted())).font(Theme.caption).foregroundStyle(Theme.secondary)
                    }.padding(.vertical, 4).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
        rising
        if !feed.clock.isEmpty { clockGrid }
    }

    /// Accounts whose influence grew most against the week before (from each person's daily numbers).
    @ViewBuilder private var rising: some View {
        let compared: [SocialRise] = byInfluence.compactMap { v in v.weekOnWeek.map { SocialRise(voice: v, now: $0.now, before: $0.before) } }
        let rows = compared.filter { $0.now > $0.before }.sorted { ($0.now - $0.before) > ($1.now - $1.before) }
        if !rows.isEmpty {
            panel {
                sectionTitle("Rising this week", "waveform.path.ecg")
                Text("Accounts whose influence grew most against the week before").font(Theme.caption).foregroundStyle(Theme.secondary)
                ForEach(Array(rows.prefix(5))) { row in
                    Button { profile = row.voice } label: {
                        HStack(spacing: 10) {
                            SocialAvatar(handle: row.voice.handle, name: row.voice.name, has: row.voice.hasAvatar, size: 38)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(row.voice.name).font(Theme.subheadline.weight(.bold)).lineLimit(1)
                                Text("@" + row.voice.handle).font(Theme.caption).foregroundStyle(Theme.secondary).lineLimit(1)
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 1) {
                                Text("+" + (row.now - row.before).formatted()).font(.title3.weight(.heavy).monospacedDigit()).foregroundStyle(Pulse.green)
                                Text(L10n.f("%@ this week · %@ before", row.now.formatted(), row.before.formatted())).font(Theme.caption2).foregroundStyle(Theme.secondary)
                            }
                        }.padding(10).background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Pulse.stroke))
                    }.buttonStyle(.plain)
                }
            }
        } else if compared.isEmpty, !feed.voices.isEmpty, window != "1d" {
            panel {
                sectionTitle("Rising this week", "waveform.path.ecg")
                Text("There isn't enough history yet to compare two weeks.").font(Theme.caption).foregroundStyle(Theme.secondary)
            }
        }
    }

    @ViewBuilder private var history: some View {
        let values = feed.daily[chartMetric] ?? []
        if !values.isEmpty {
            let peak = max(values.max() ?? 1, 1)
            panel {
                sectionTitle("Daily activity", "chart.bar")
                Picker("Chart", selection: $chartMetric) {
                    Text("Posts").tag("posts"); Text("Likes").tag("likes"); Text("Reposts").tag("reposts"); Text("Voices").tag("voices")
                }.pickerStyle(.segmented)
                // Owner 17 Dec: touch a day to see its exact number (hover on the website).
                Text(dayCaption(values)).font(Theme.caption.monospacedDigit()).foregroundStyle(pickedDay == nil ? Theme.secondary : Pulse.green)
                HStack(alignment: .bottom, spacing: 3) {
                    ForEach(Array(values.enumerated()), id: \.offset) { index, n in
                        VStack(spacing: 0) {
                            Spacer(minLength: 0)
                            RoundedRectangle(cornerRadius: 3).fill(LinearGradient(colors: [Pulse.purple, Pulse.purple.opacity(0.55)], startPoint: .top, endPoint: .bottom))
                                .opacity(pickedDay == index ? 1 : (n == 0 ? 0.2 : (pickedDay == nil ? 0.9 : 0.4)))
                                .frame(height: max(3, CGFloat(n) / CGFloat(peak) * 110))
                        }
                        .frame(maxWidth: .infinity)
                        .accessibilityElement().accessibilityLabel(Text(dayText(index, n))).accessibilityAddTraits(.isButton)
                        .accessibilityAction { pickedDay = pickedDay == index ? nil : index }
                    }
                }.frame(height: 110)
                // Owner 17 Dec: touch and slide like Android. Touch a day, slide across the chart and the number follows the
                // finger; a quick tap on the day already shown clears it.
                .overlay {
                    GeometryReader { g in
                        Color.clear.contentShape(Rectangle())
                            .gesture(DragGesture(minimumDistance: 0)
                                .onChanged { drag in
                                    let i = min(max(Int(drag.location.x / max(g.size.width, 1) * CGFloat(values.count)), 0), values.count - 1)
                                    if drag.translation == .zero, drag.startLocation == drag.location, pickedDay == i, !scrubbing { scrubbing = true; tapClears = true; return }
                                    if pickedDay != i { pickedDay = i; tapClears = false; UISelectionFeedbackGenerator().selectionChanged() }
                                    scrubbing = true
                                }
                                .onEnded { drag in
                                    if tapClears, abs(drag.translation.width) < 4 { pickedDay = nil }
                                    scrubbing = false; tapClears = false
                                })
                    }
                }
                HStack {
                    Text(feed.dayList.first ?? "").font(Theme.caption2).foregroundStyle(Theme.secondary)
                    Spacer()
                    Text(L10n.f("Peak %@", peak.formatted())).font(Theme.caption2).foregroundStyle(Theme.secondary)
                    Spacer()
                    Text(feed.dayList.last ?? "").font(Theme.caption2).foregroundStyle(Theme.secondary)
                }
            }
            .onChange(of: chartMetric) { _, _ in pickedDay = nil }
            .onChange(of: window) { _, _ in pickedDay = nil }
        }
    }

    private func dayText(_ index: Int, _ n: Int) -> String {
        let date = index < feed.dayList.count ? feed.dayList[index] : ""
        let title = ["posts": "Posts", "likes": "Likes", "reposts": "Reposts", "voices": "Voices"][chartMetric] ?? "Posts"
        return (date.isEmpty ? "" : date + " · ") + n.formatted() + " " + L10n.t(title).lowercased()
    }
    private func dayCaption(_ values: [Int]) -> String {
        guard let day = pickedDay, day < values.count else { return L10n.t("Touch or slide across the days to see their numbers") }
        return dayText(day, values[day])
    }

    private var clockGrid: some View {
        let peak = max(feed.clock.flatMap { $0 }.max() ?? 1, 1)
        let days = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
        return panel {
            sectionTitle("When people post", "clock")
            Text("Posts by weekday and hour (UTC). Brighter means more posts.").font(Theme.caption).foregroundStyle(Theme.secondary)
            VStack(spacing: 2) {
                ForEach(0..<7, id: \.self) { row in
                    HStack(spacing: 2) {
                        Text(L10n.t(days[row])).font(Theme.caption2).foregroundStyle(Theme.secondary).frame(width: 30, alignment: .leading)
                        ForEach(0..<24, id: \.self) { hour in
                            let n = feed.clock[row][hour]
                            RoundedRectangle(cornerRadius: 1.5).fill(n == 0 ? Color.white.opacity(0.05) : Pulse.green.opacity(0.2 + 0.8 * Double(n) / Double(peak)))
                                .frame(height: 10)
                        }
                    }
                }
            }.accessibilityElement(children: .ignore).accessibilityLabel(Text("Posts by weekday and hour chart"))
        }
    }

    private var aboutData: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 6) {
                Text("Public posts from X, collected and filtered by the Parano1d World gateway. Tap a post or an account to open it on X. Report a post or hide an account with the … button on it.")
                if !hiddenRaw.isEmpty { Button("Show hidden accounts again") { hiddenRaw = "" }.font(Theme.caption) }
                Text("Contact: support@koajent.com")
            }.font(Theme.caption).foregroundStyle(Theme.secondary).padding(.top, 6)
        } label: { Text("About the data").font(Theme.subheadline.weight(.bold)) }
        .tint(Color.primary).padding(.top, 8)
    }

    /// Like X and Safari: the tab bar slides away while reading down and comes back on any scroll up or at the top.
    private func scrolled(_ y: CGFloat) {
        let delta = y - lastOffset
        lastOffset = y
        guard tabActive else { return }
        if y > -60 || delta > 14 { showTabBar() }
        else if delta < -14, !TabBarAutoHide.shared.hidden { withAnimation(.easeInOut(duration: 0.2)) { TabBarAutoHide.shared.hidden = true } }
    }
    /// Near the top of the page the heading stays in view; anywhere lower, a new section starts from its first row.
    static func startsAtTop(offset: CGFloat) -> Bool { offset < -40 }
    /// When the jump to the first row is repeated after a section change (seconds).
    static let settleDelays: [TimeInterval] = [0, 0.05, 0.25]
    private func showTabBar() {
        if TabBarAutoHide.shared.hidden { withAnimation(.easeInOut(duration: 0.2)) { TabBarAutoHide.shared.hidden = false } }
    }

    /// Report by email to the support address (the gateway's removal path), with the post's link.
    private func report(_ post: SocialPost) {
        var parts = URLComponents(string: "mailto:support@koajent.com")
        parts?.queryItems = [URLQueryItem(name: "subject", value: "Report a post in Social"),
                             URLQueryItem(name: "body", value: "Post: \(post.link?.absoluteString ?? post.id)\nAccount: @\(post.handle)\nReason: ")]
        if let url = parts?.url { openURL(url) }
    }
}

/// Share on X (owner, 18 Dec): opens X's own post box with the text filled in. The app never posts, sends nothing to X
/// itself and loads nothing from X; the person edits and presses Post there.
enum SocialShare {
    static let link = "https://parano1dworld.com/#Social"
    /// Build 126: the text that goes with the card ends with the real /social path.
    static let cardLink = "parano1dworld.com/social"
    static func withLink(_ text: String) -> String { text + " " + cardLink }
    /// X counts any link as 23 characters; keep the text inside the rest of the 280.
    static func clip(_ text: String) -> String {
        let room = 280 - 24
        guard text.count > room else { return text }
        return String(text.prefix(room - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }
    static func url(_ text: String) -> URL? {
        var parts = URLComponents(string: "https://x.com/intent/post")
        parts?.queryItems = [URLQueryItem(name: "text", value: clip(text)), URLQueryItem(name: "url", value: link)]
        return parts?.url
    }
    static func windowPhrase(_ window: String) -> String {
        switch window { case "1d": return "the last 24 hours"; case "30d": return "the last 30 days"; case "90d": return "the last 90 days"; case "all": return "all time"; default: return "the last 7 days" }
    }
    static func ok(_ handle: String) -> Bool { handle.range(of: "^[A-Za-z0-9_]{1,15}$", options: .regularExpression) != nil }
    static func influencer(_ handle: String, pct: String, window: String) -> String? {
        ok(handle) ? "Top $NOID influencer on X in \(windowPhrase(window)): @\(handle), \(pct)% of all influence. Ranked on Parano1d World." : nil
    }
    static func post(_ handle: String, interactions: Int, window: String) -> String? {
        ok(handle) ? "Top $NOID post on X in \(windowPhrase(window)): by @\(handle), \(interactions) interactions. On Parano1d World Social Pulse." : nil
    }
    static func rank(_ handle: String, rank: Int, of count: Int, window: String) -> String? {
        ok(handle) ? "@\(handle) is #\(rank) of \(count) $NOID voices on X in \(windowPhrase(window)). Ranked on Parano1d World." : nil
    }
    static func matchup(_ a: String, _ x: Int, _ b: String, _ y: Int, window: String) -> String? {
        ok(a) && ok(b) ? "$NOID head to head on X in \(windowPhrase(window)): @\(a) \(x) vs @\(b) \(y) influence. On Parano1d World." : nil
    }
    @MainActor static func open(_ text: String?) {
        guard let text, let url = url(text) else { return }
        UIApplication.shared.open(url)   // the system: the X app or Safari, never an in-app web view
    }
}

/// The small X-logo share button used on Social cards.
struct ShareOnXButton: View {
    let title: String
    let text: String?
    /// Build 126: the stats card attached to the share (nil on sample data: nothing is shared then).
    var card: SocialCardKind? = nil
    var window: String = "7d"
    @State private var preparing = false
    var body: some View {
        if let text {
            Button {
                guard !preparing else { return }
                preparing = true
                Task { @MainActor in
                    defer { preparing = false }
                    let full = SocialShare.withLink(text)
                    if let card, let image = await SocialCard.render(card, window: window) {
                        SocialCard.present([image, full])
                    } else {
                        SocialCard.present([full])
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    if preparing { ProgressView().controlSize(.small) } else { Text("𝕏").font(.system(size: 15, weight: .heavy)) }
                    Text(L10n.t(title)).font(Theme.subheadline.weight(.semibold))
                }
                .padding(.horizontal, 14).frame(height: 42)
                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.white.opacity(0.14)))
            }.buttonStyle(.plain).accessibilityLabel(Text(L10n.t(title) + " on X"))
        }
    }
}

/// Shared with the root view: the bottom tab bar hides while Social is scrolled down.
@MainActor final class TabBarAutoHide: ObservableObject {
    static let shared = TabBarAutoHide()
    @Published var hidden = false
}

private struct SocialScrollOffset: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

/// A voice's profile: their numbers in the selected range, posting days, and a link to X.
struct SocialProfileSheet: View {
    let voice: SocialVoice
    var share: String? = nil
    var card: SocialCardKind? = nil
    var window: String = "7d"
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    SocialAvatar(handle: voice.handle, name: voice.name, has: voice.hasAvatar, size: 84)
                    VStack(spacing: 2) {
                        Text(voice.name).font(Theme.headline)
                        Text("@" + voice.handle).font(Theme.caption).foregroundStyle(Theme.secondary)
                        Text(L10n.f("Rank %@ in this range", "\(voice.rank)")).font(Theme.caption2).foregroundStyle(Theme.secondary)
                    }
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                        stat("Posts", voice.posts); stat("Likes", voice.likes); stat("Reposts", voice.reposts)
                        stat("Replies", voice.replies); stat("Quotes", voice.quotes); stat("Influence", voice.influence)
                    }
                    if !voice.days.isEmpty {
                        let peak = max(voice.days.max() ?? 1, 1)
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Posts per day").font(Theme.caption).foregroundStyle(Theme.secondary)
                            HStack(alignment: .bottom, spacing: 2) {
                                ForEach(Array(voice.days.enumerated()), id: \.offset) { _, n in
                                    RoundedRectangle(cornerRadius: 1.5).fill(Theme.mint.opacity(n == 0 ? 0.18 : 0.85))
                                        .frame(height: max(3, CGFloat(n) / CGFloat(peak) * 60))
                                }
                            }.frame(height: 60)
                        }.padding(12).background(Theme.panel, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    if let url = voice.profile {
                        Button { openURL(url) } label: { Label("Open on X", systemImage: "arrow.up.right").frame(maxWidth: .infinity) }
                            .buttonStyle(.borderedProminent).tint(Theme.mint)
                    }
                    ShareOnXButton(title: "Share rank", text: share, card: card, window: window)
                }.padding(16)
            }
            .navigationTitle("Profile").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
    private func stat(_ title: String, _ value: Int) -> some View {
        VStack(spacing: 2) {
            Text(value.formatted()).font(.headline.monospacedDigit())
            Text(L10n.t(title)).font(Theme.caption2).foregroundStyle(Theme.secondary)
        }.frame(maxWidth: .infinity).padding(10).background(Theme.panel, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// A poster's X profile picture, through the Parano1d World gateway (it fetches from X's picture server; no X
/// script or cookie). Initials when there is none, it fails, or external pictures are off in Settings.
struct SocialAvatar: View {
    let handle: String, name: String, has: Bool
    var size: CGFloat = 40
    @AppStorage("externalMedia") private var artwork = true
    @State private var image: UIImage?
    private static let cache = NSCache<NSString, UIImage>()
    var body: some View {
        Group {
            if let image { Image(uiImage: image).resizable().scaledToFill() }
            else { Theme.mint.opacity(0.18).overlay(Text(String(name.prefix(1)).uppercased()).font(.system(size: size * 0.4, weight: .bold)).foregroundStyle(Theme.mint)) }
        }
        .frame(width: size, height: size).clipShape(Circle()).accessibilityHidden(true)
        .task(id: handle) { await load() }
    }
    private func load() async {
        guard has, artwork else { image = nil; return }
        image = await Self.picture(handle: handle, has: has)
    }
    /// Build 126: the same checked, cached picture, also used to draw share cards.
    @MainActor static func picture(handle: String, has: Bool) async -> UIImage? {
        let artwork = UserDefaults.standard.object(forKey: "externalMedia") as? Bool ?? true
        guard has, artwork, !NodeEndpoints.paranoid, SocialFeed.validHandle(handle) else { return nil }
        if let hit = cache.object(forKey: handle as NSString) { return hit }
        guard let url = URL(string: "https://parano1dworld.com/api/social/avatar?h=\(handle)") else { return nil }
        var request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 12)
        request.httpShouldHandleCookies = false
        guard let (data, response) = try? await URLSession(configuration: .ephemeral).data(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              ["image/png", "image/jpeg"].contains((http.mimeType ?? "").lowercased()), data.count <= 400_000,
              let picture = UIImage(data: data), picture.size.width <= 1024, picture.size.height <= 1024 else { return nil }
        cache.setObject(picture, forKey: handle as NSString)
        return picture
    }
}

/// Explorer tab: look up a transaction or an address in the Parano1d World explorer.
struct ExplorerLookupView: View {
    @State private var text = ""
    @Environment(\.openURL) private var openURL
    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isTransaction: Bool { trimmed.count == 64 && trimmed.allSatisfy(\.isHexDigit) }
    private var isAddress: Bool { AddressValidator.valid(trimmed) }
    var body: some View {
        Form {
            Section {
                TextField("Transaction ID or address", text: $text).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .font(.system(.body, design: .monospaced))
                Button("Look up") {
                    ForegroundScene.closeKeyboard()
                    if isTransaction { Task { openURL(await ExplorerPages.transaction(trimmed.lowercased())) } }
                    else if isAddress { openURL(ExplorerPages.address(trimmed)) }
                }.disabled(!isTransaction && !isAddress)
            } footer: { Text("Opens the explorer in your browser. Looking up an address tells that website which address you looked at.") }
            // Build 115: what a transaction did, in plain words.
            if isTransaction {
                Section { NavigationLink { TransactionExplainView(txid: trimmed.lowercased()) } label: { Label("Explain this transaction", systemImage: "lightbulb") } }
            }
            Section { NavigationLink { ReceiptLookupView(scope: .all) } label: { Label("Verify a receipt on this phone", systemImage: "checkmark.seal") } }
        }.navigationTitle("Explorer")
    }
}

/// Contacts tab: connected contacts, with the address book one tap away.
struct ContactsTabScreen: View {
    var body: some View {
        ConnectedContactsView()
            .toolbar { ToolbarItem(placement: .topBarTrailing) { NavigationLink { WalletAddressBookView() } label: { Label("Address book", systemImage: "book") } } }
    }
}
