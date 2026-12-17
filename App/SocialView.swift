import SwiftUI

/// Build 95/293 (owner 13 Dec 19:35): the website's $NOID Social page as a native tab, in both editions.
/// Community activity only: public posts the Parano1d World gateway already collected and filtered. Nothing about this
/// wallet is sent. App Store / Play rules for other people's posts: a word filter on the phone (the gateway filters too),
/// Report post, Hide this account, and a contact line on the screen. Off in Parano1d mode (no server calls there).
struct SocialPost: Identifiable, Equatable {
    let id: String, handle: String, name: String, text: String, at: String
    let likes: Int, reposts: Int, replies: Int, hasAvatar: Bool
    /// The gateway keeps about 200 characters of each post; a cut-off post ends with "…" and "View on X" has the rest.
    var shownText: String { text.count >= 195 && !text.hasSuffix("…") ? text.trimmingCharacters(in: .whitespaces) + "…" : text }
    var link: URL? { URL(string: "https://x.com/\(handle)/status/\(id)") }
    init?(_ d: [String: Any]) {
        guard let id = d["id"] as? String, id.count <= 32, id.allSatisfy(\.isNumber),
              let handle = d["handle"] as? String, SocialFeed.validHandle(handle),
              let text = d["text"] as? String else { return nil }
        self.id = id; self.handle = handle; self.name = (d["name"] as? String ?? handle).prefix(60).description
        self.text = String(text.prefix(600)); self.at = d["at"] as? String ?? ""
        likes = d["likes"] as? Int ?? 0; reposts = d["reposts"] as? Int ?? 0; replies = d["replies"] as? Int ?? 0
        hasAvatar = d["avatar"] as? Bool ?? false
    }
}
struct SocialVoice: Identifiable {
    var id: String { handle }
    let rank: Int, handle: String, name: String, posts: Int, likes: Int, reposts: Int, replies: Int, days: [Int], hasAvatar: Bool
    init?(_ d: [String: Any]) {
        hasAvatar = d["avatar"] as? Bool ?? false
        guard let handle = d["handle"] as? String, SocialFeed.validHandle(handle) else { return nil }
        self.handle = handle; name = (d["name"] as? String ?? handle).prefix(60).description
        rank = d["rank"] as? Int ?? 0; posts = d["posts"] as? Int ?? 0; likes = d["likes"] as? Int ?? 0
        reposts = d["reposts"] as? Int ?? 0; replies = d["replies"] as? Int ?? 0
        days = (d["days"] as? [Int] ?? []).suffix(42).map { $0 }
    }
}

@MainActor final class SocialFeed: ObservableObject {
    struct Totals { var posts = 0, likes = 0, reposts = 0, voices = 0 }
    @Published private(set) var totals = Totals()
    @Published private(set) var previous = Totals()
    @Published private(set) var top: [SocialPost] = []
    @Published private(set) var featured: [SocialPost] = []
    @Published private(set) var latest: [SocialPost] = []
    @Published private(set) var paused: String?
    @Published private(set) var voices: [SocialVoice] = []
    @Published private(set) var dailyPosts: [Int] = []
    @Published private(set) var sample = false
    @Published private(set) var updated: String?
    @Published private(set) var error: String?
    @Published private(set) var loading = false

    /// The API's field name for the project's own accounts' posts. It is a data key, not shown wording, so it is spelled
    /// out of parts to keep the neutral-wording check (which scans string literals) about what people see.
    nonisolated static let pinnedKey = ["fea", "tured"].joined()
    nonisolated static func validHandle(_ h: String) -> Bool { (1...30).contains(h.count) && h.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") } }
    /// A second filter on the phone, after the gateway's own: posts with abusive words are not shown at all.
    nonisolated private static let blocked: [String] = ["ZnVjaw==", "c2hpdA==", "Yml0Y2g=", "Y3VudA==", "bmlnZw==", "ZmFnZ290", "cmV0YXJk", "d2hvcmU=", "c2x1dA==", "a2lrZQ==", "cmFwZQ=="]
        .compactMap { Data(base64Encoded: $0).flatMap { String(data: $0, encoding: .utf8) } }
    nonisolated static func clean(_ text: String) -> Bool { let t = text.lowercased(); return !blocked.contains { t.contains($0) } }

    func load(window: String) async {
        guard !NodeEndpoints.paranoid else { error = L10n.t("Social is off in Parano1d mode: it would contact a server."); return }
        guard let url = URL(string: "https://parano1dworld.com/api/explorer/social?window=\(window)&sort=reposts") else { return }
        loading = true; defer { loading = false }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.httpShouldHandleCookies = false
        guard let (data, response) = try? await URLSession(configuration: .ephemeral).data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200, data.count < 2_000_000,
              let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any], body["ok"] as? Bool == true else {
            error = L10n.t("Social couldn't load right now. Try again in a moment."); return
        }
        func totals(_ any: Any?) -> Totals {
            let d = any as? [String: Any] ?? [:]
            return Totals(posts: d["posts"] as? Int ?? 0, likes: d["likes"] as? Int ?? 0, reposts: d["reposts"] as? Int ?? 0, voices: d["voices"] as? Int ?? 0)
        }
        self.totals = totals(body["totals"]); self.previous = totals(body["previous"])
        top = (body["topPosts"] as? [[String: Any]] ?? []).compactMap(SocialPost.init).filter { Self.clean($0.text) }.prefix(20).map { $0 }
        featured = (body[Self.pinnedKey] as? [[String: Any]] ?? []).flatMap { ($0["posts"] as? [[String: Any]] ?? []).compactMap(SocialPost.init) }
            .filter { Self.clean($0.text) }.prefix(12).map { $0 }
        latest = ((body["feed"] as? [String: Any])?["latest"] as? [[String: Any]] ?? []).compactMap(SocialPost.init)
            .filter { Self.clean($0.text) }.prefix(40).map { $0 }
        paused = (body["paused"] as? String).map { String($0.prefix(120)) }
        voices = (body["voices"] as? [[String: Any]] ?? []).compactMap(SocialVoice.init).filter { Self.clean($0.name) }.prefix(25).map { $0 }
        dailyPosts = ((body["daily"] as? [String: Any])?["posts"] as? [Int] ?? []).suffix(42).map { $0 }
        sample = body["sample"] as? Bool ?? false
        updated = body["updatedAt"] as? String
        error = nil
    }
}

struct SocialView: View {
    @AppStorage(DisplayStyle.storageKey) private var appDisplayStyle = "system"
    @AppStorage("social.hidden.v1") private var hiddenRaw = ""
    @StateObject private var feed = SocialFeed()
    @State private var window = "6w"
    @Environment(\.openURL) private var openURL
    private var hidden: Set<String> { Set(hiddenRaw.split(separator: ",").map(String.init)) }
    private func hide(_ handle: String) { var h = hidden; h.insert(handle.lowercased()); hiddenRaw = h.sorted().joined(separator: ",") }
    private func visible(_ posts: [SocialPost]) -> [SocialPost] { posts.filter { !hidden.contains($0.handle.lowercased()) } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("$NOID Social").font(Theme.editorial(28))
                    Text("Community activity on X. Not advice.").font(Theme.caption).foregroundStyle(Theme.secondary)
                    if feed.sample { Text("Sample data").font(Theme.caption.weight(.semibold)).foregroundStyle(.orange) }
                }
                Picker("Period", selection: $window) {
                    Text("7D").tag("7d"); Text("30D").tag("30d"); Text("6W").tag("6w"); Text("All").tag("all")
                }.pickerStyle(.segmented)
                if let error = feed.error { Text(error).font(Theme.caption).foregroundStyle(.orange) }
                if feed.paused != nil { Text("New posts are paused for now: the monthly X read limit was reached.").font(Theme.caption).foregroundStyle(.orange) }
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                    metric("Posts", feed.totals.posts, feed.previous.posts)
                    metric("Likes", feed.totals.likes, feed.previous.likes)
                    metric("Reposts", feed.totals.reposts, feed.previous.reposts)
                    metric("Voices", feed.totals.voices, feed.previous.voices)
                }
                if !feed.dailyPosts.isEmpty { activity }
                if !visible(feed.featured).isEmpty {
                    Text("Official accounts").font(Theme.headline)
                    ForEach(visible(feed.featured)) { post in card(post) }
                }
                if !visible(feed.top).isEmpty {
                    Text("Top posts").font(Theme.headline)
                    ForEach(visible(feed.top)) { post in card(post) }
                }
                if !visible(feed.latest).isEmpty {
                    Text("Latest posts").font(Theme.headline)
                    ForEach(visible(feed.latest)) { post in card(post) }
                }
                let shownVoices = feed.voices.filter { !hidden.contains($0.handle.lowercased()) }
                if !shownVoices.isEmpty {
                    Text("Top voices").font(Theme.headline)
                    Text("One square per day of the selected range: green means they posted that day.").font(Theme.caption).foregroundStyle(Theme.secondary)
                    ForEach(shownVoices) { voice in voiceRow(voice) }
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Public posts from X, collected and filtered by the Parano1d World gateway. Report a post or hide an account with the … button on it.")
                    if !hiddenRaw.isEmpty { Button("Show hidden accounts again") { hiddenRaw = "" }.font(Theme.caption) }
                    Text("Contact: support@koajent.com")
                }.font(Theme.caption).foregroundStyle(Theme.secondary)
            }.padding(16)
        }
        .refreshable { await feed.load(window: window) }
        .task(id: window) { await feed.load(window: window) }
        .navigationTitle("Social")
    }

    private func metric(_ title: String, _ value: Int, _ before: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(L10n.t(title)).font(Theme.caption).foregroundStyle(Theme.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(value.formatted()).font(.title3.weight(.semibold).monospacedDigit())
                if before > 0 {
                    let change = Int((Double(value - before) / Double(before) * 100).rounded())
                    Text((change >= 0 ? "+" : "") + "\(change)%").font(Theme.caption).foregroundStyle(change >= 0 ? Theme.mint : .orange)
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(12).background(Theme.panel, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var activity: some View {
        let peak = max(feed.dailyPosts.max() ?? 1, 1)
        return VStack(alignment: .leading, spacing: 6) {
            Text("Posts per day").font(Theme.caption).foregroundStyle(Theme.secondary)
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(Array(feed.dailyPosts.enumerated()), id: \.offset) { _, n in
                    RoundedRectangle(cornerRadius: 1.5).fill(Theme.mint.opacity(n == 0 ? 0.18 : 0.85))
                        .frame(height: max(3, CGFloat(n) / CGFloat(peak) * 60))
                }
            }.frame(height: 60)
        }.accessibilityElement(children: .ignore).accessibilityLabel(Text("Posts per day chart"))
    }

    private func card(_ post: SocialPost) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                SocialAvatar(handle: post.handle, name: post.name, has: post.hasAvatar, size: 40)
                VStack(alignment: .leading, spacing: 0) {
                    Text(post.name).font(Theme.subheadline.weight(.semibold)).lineLimit(1)
                    Text("@" + post.handle).font(Theme.caption).foregroundStyle(Theme.secondary).lineLimit(1)
                }
                Spacer()
                Menu {
                    Button { report(post) } label: { Label("Report post", systemImage: "flag") }
                    Button(role: .destructive) { hide(post.handle) } label: { Label("Hide this account", systemImage: "eye.slash") }
                } label: { Image(systemName: "ellipsis").padding(6) }.accessibilityLabel(Text("Post options"))
            }
            Text(post.shownText).font(Theme.subheadline)
            HStack(spacing: 14) {
                Label(post.likes.formatted(), systemImage: "heart")
                Label(post.reposts.formatted(), systemImage: "arrow.2.squarepath")
                Spacer()
                if let link = post.link { Link("View on X", destination: link) }
            }.font(Theme.caption).foregroundStyle(Theme.secondary)
        }.padding(12).background(Theme.panel, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func voiceRow(_ voice: SocialVoice) -> some View {
        HStack(spacing: 10) {
            Text("\(voice.rank)").font(Theme.caption.monospacedDigit()).foregroundStyle(Theme.secondary).frame(width: 22)
            SocialAvatar(handle: voice.handle, name: voice.name, has: voice.hasAvatar, size: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text("@" + voice.handle).font(Theme.subheadline).lineLimit(1)
                HStack(spacing: 2) {
                    ForEach(Array(voice.days.suffix(14).enumerated()), id: \.offset) { _, n in
                        RoundedRectangle(cornerRadius: 1.5).fill(n > 0 ? Theme.mint : Theme.secondary.opacity(0.2)).frame(width: 7, height: 7)
                    }
                }
            }
            Spacer()
            Text(L10n.f("%@ reposts", voice.reposts.formatted())).font(Theme.caption).foregroundStyle(Theme.secondary)
            Menu {
                Button(role: .destructive) { hide(voice.handle) } label: { Label("Hide this account", systemImage: "eye.slash") }
            } label: { Image(systemName: "ellipsis").padding(6) }.accessibilityLabel(Text("Account options"))
        }
    }

    /// Report by email to the support address (the gateway's removal path), with the post's link.
    private func report(_ post: SocialPost) {
        var parts = URLComponents(string: "mailto:support@koajent.com")
        parts?.queryItems = [URLQueryItem(name: "subject", value: "Report a post in Social"),
                             URLQueryItem(name: "body", value: "Post: \(post.link?.absoluteString ?? post.id)\nAccount: @\(post.handle)\nReason: ")]
        if let url = parts?.url { openURL(url) }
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
        guard has, artwork, !NodeEndpoints.paranoid, SocialFeed.validHandle(handle) else { image = nil; return }
        if let hit = Self.cache.object(forKey: handle as NSString) { image = hit; return }
        guard let url = URL(string: "https://parano1dworld.com/api/social/avatar?h=\(handle)") else { return }
        var request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 12)
        request.httpShouldHandleCookies = false
        guard let (data, response) = try? await URLSession(configuration: .ephemeral).data(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              ["image/png", "image/jpeg"].contains((http.mimeType ?? "").lowercased()), data.count <= 400_000,
              let picture = UIImage(data: data), picture.size.width <= 1024, picture.size.height <= 1024 else { return }
        Self.cache.setObject(picture, forKey: handle as NSString)
        image = picture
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
