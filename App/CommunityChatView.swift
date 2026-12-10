import SwiftUI
import Foundation
import UIKit
import UniformTypeIdentifiers

/// The upstream #parano1d room is signed and public. It is not encrypted.
/// No public-room packet can create a payment or mark a payment settled here.
struct CommunityChatView: View {
    @AppStorage(DisplayStyle.storageKey) private var appDisplayStyle="system"
    @AppStorage(ChatPrivacy.storageKey) private var privateOnlyChat=false
    @AppStorage(NodeEndpoints.paranoidKey) private var peersMode=false
    /// Public room off: Private-only chat, or paused while Parano1d mode is on.
    private var paranoidMode:Bool {privateOnlyChat || peersMode}
    private struct Post: Identifiable {
        let id: String
        let senderID: String
        let name: String
        let text: String
        var update: PublicPaymentUpdate? = nil
        let created: Date
        let createdMS: UInt64
        var safetyReason: String? = nil
        /// The author's signed public card (build 58: lets a member be sent a private chat request).
        var card: [String: String]? = nil
    }
    @EnvironmentObject private var wallet: WalletState
    @EnvironmentObject private var liveData: LiveData
    @State private var confirmAvatarShare = false
    @Environment(\.scenePhase) private var phase
    @Environment(\.walletTabActive) private var tabActive
    @StateObject private var moderation = PublicModerationStore.shared
    @State private var visible = false
    private let refreshClock = Timer.publish(every:5,on:.main,in:.common).autoconnect() // new posts appear within a few seconds
    @State private var posts: [Post] = []
    @State private var profile: [String: Any]?
    @State private var name = ""
    @State private var draft = ""
    @State private var replySnippet: String?
    @State private var showRoomSettings = false
    @State private var showFullReply = false
    @FocusState private var composing: Bool
    @State private var error: String?
    @State private var status: String?
    @State private var busy = false
    @State private var blocked = Set<String>()
    @AppStorage("communityBlockedIdentities.v1") private var blockedJSON = "[]"
    @State private var publicSendHistory: [(text: String, time: TimeInterval)] = []
    @State private var reportCandidate: PublicChatReport?
    @AppStorage(ChatTranslation.autoKey) private var autoTranslate = true
    @State private var translated: [String: String] = [:]
    @State private var translationTried = Set<String>()
    @State private var translateOne = Set<String>()
    /// Languages in this room that could be translated once downloaded (shown as one row, never a popup).
    @State private var missingLanguages = Set<String>()
    @State private var downloadingLanguage: String?
    /// The message just jumped to from a reply, outlined for a moment (build 57).
    @State private var flashed: String?
    private struct MemberRef: Hashable { let identity: String; let name: String; let card: [String: String]? }
    @State private var member: MemberRef?
    @State private var blockCandidate:String?
    @State private var generation = UUID()
    private var root: String? { wallet.accounts.first(where: { $0.index == 0 })?.address }

    /// Someone else's text post, shown normally (not a payment card, not hidden).
    private func canTranslate(_ post: Post) -> Bool {
        ChatTranslation.autoAvailable && post.update == nil && post.safetyReason == nil
            && post.senderID != (profile?["id"] as? String)
            && moderation.restriction(messageID: post.id, identity: post.senderID) == nil
    }
    /// "English" for "en", in the phone's own language.
    private func languageName(_ code: String) -> String { Locale.current.localizedString(forLanguageCode: code) ?? code }
    /// One row per language this room needs that isn't on the device yet. Tapping Download shows iOS's own download
    /// prompt; once the language is installed the row never comes back (only languages still missing are listed).
    @ViewBuilder private var languageDownloadRows: some View {
        ForEach(missingLanguages.sorted(), id: \.self) { code in
            Button { downloadingLanguage = code } label: {
                HStack(spacing: 8) {
                    Image(systemName: "translate")
                    Text("Translate \(languageName(code)) messages").frame(maxWidth: .infinity, alignment: .leading)
                    if downloadingLanguage == code { ProgressView() } else { Text("Download").fontWeight(.semibold) }
                }.font(Theme.caption).foregroundStyle(Theme.mint)
            }.buttonStyle(.plain).disabled(downloadingLanguage != nil)
            .accessibilityHint("Downloads \(languageName(code)) once, so chat can translate it on this device")
            .listRowInsets(EdgeInsets(top:4,leading:20,bottom:4,trailing:20)).listRowBackground(Color.clear).listRowSeparator(.hidden)
        }
    }
    private func showsTranslation(_ post: Post) -> Bool { canTranslate(post) && (autoTranslate || translateOne.contains(post.id)) }
    /// Newest 60 visible posts still to translate (build 53), with Apple's on-device translator only.
    private var pendingTranslations: [String: String] {
        var out: [String: String] = [:]
        for post in posts.filter({ !blocked.contains($0.senderID) }).sorted(by: { $0.created > $1.created }).prefix(60)
        where showsTranslation(post) && translated[post.id] == nil && !translationTried.contains(post.id) {
            let body = ChatText.parse(SharedAvatar.displayText(post.text)).body.trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty && body.count <= 4000 { out[post.id] = body }
        }
        // Build 58: the quoted part of replies too, including your own replies to someone else's language.
        if autoTranslate && ChatTranslation.autoAvailable {
            for post in posts.filter({ !blocked.contains($0.senderID) }).sorted(by: { $0.created > $1.created }).prefix(60)
            where post.update == nil && post.safetyReason == nil {
                let key = "q|" + post.id
                guard translated[key] == nil, !translationTried.contains(key),
                      let quote = ChatText.parse(SharedAvatar.displayText(post.text)).quote?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !quote.isEmpty, quote.count <= 4000 else { continue }
                out[key] = quote
            }
        }
        return out
    }

    var body: some View {
        ScrollViewReader { roomScroll in
        List {
            CommunityRoomHeader().listRowInsets(EdgeInsets(top:8,leading:16,bottom:8,trailing:16)).listRowBackground(Color.clear).listRowSeparator(.hidden)
            if autoTranslate && ChatTranslation.autoAvailable && !missingLanguages.isEmpty {
                languageDownloadRows
            }
            if profile == nil {
                Section("Set up chat") {
                    if wallet.offlineMode { Text("Offline mode is on. Reconnect to post.").foregroundStyle(.orange) }
                    if busy { ProgressView("Working with the community relay…") }
                    TextField("Display name", text: $name).textInputAutocapitalization(.words)
                    Button("Enable signed profile") { enableProfile() }
                        .disabled(busy || wallet.localWallet?.recoveryVerified != true || name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                }.themedRow()
            }
            if let error {Text(L10n.t(error)).font(Theme.caption).foregroundStyle(.orange).listRowBackground(Color.clear)}
            if busy && posts.isEmpty {ProgressView("Loading public messages…").listRowBackground(Color.clear)}
            Section("Messages") {
                if posts.isEmpty { Text("No recent messages loaded. Tap Refresh room.").foregroundStyle(Theme.secondary) }
                let shownPosts = posts.filter { !blocked.contains($0.senderID) }
                let quoteCandidates = shownPosts.map { ChatText.quoteCandidate(id: $0.id, author: $0.name, text: SharedAvatar.displayText($0.text)) }
                ForEach(Array(shownPosts.enumerated()), id: \.element.id) { index, post in
                    VStack(alignment: .leading, spacing: 5) {
                        if let decision = moderation.restriction(messageID: post.id, identity: post.senderID) {
                            Label("Hidden by community moderator", systemImage: "eye.slash")
                            Text(ModerationProtocol.reasonLabel(decision.reason)).font(Theme.caption)
                            Text("Decision " + decision.id).font(Theme.caption).textSelection(.enabled)
                            Text("Appeal: support@koajent.com. This affects this app only.").font(Theme.caption)
                        } else if let reason = post.safetyReason {
                            Label("Public post hidden", systemImage: "eye.slash")
                            Text(L10n.t(reason)).font(Theme.caption).foregroundStyle(Theme.secondary)
                            Text("Long press to report or block this author.").font(Theme.caption)
                        } else {
                        HStack {
                            // Build 57 (seen in testing: taps on "Show original" opened the member page): a NavigationLink in a list row
                            // makes the whole row open it. Only the avatar and name open the member page now.
                            Button {member = MemberRef(identity:post.senderID,name:post.name,card:post.card)} label: {
                                HStack(spacing:10) {
                                    if post.senderID == (profile?["id"] as? String) { PersonalAvatar(root:root ?? "",size:36) }
                                    else { PeerAvatar(identity:post.senderID,name:post.name,size:36,publicOnly:true) }
                                    Text(post.name).font(Theme.headline).foregroundStyle(Theme.mint)
                                }.contentShape(Rectangle())
                            }.buttonStyle(.plain)
                            Spacer()
                            Text(post.created, style: .time).font(Theme.caption).foregroundStyle(Theme.secondary)
                        }
                        if let update=post.update { PublicPaymentCard(update:update) }
                        else { postText(post, index: index, candidates: quoteCandidates, scroll: roomScroll) }
                        HStack(spacing:18) {
                            Button { reply(to:post) } label: { ThemedLabel("Reply", systemImage: "arrowshape.turn.up.left") }
                            Button { copyMessage(post) } label: { ThemedLabel("Copy", systemImage: "doc.on.doc") }
                        }.font(Theme.caption).foregroundStyle(Theme.mint).buttonStyle(.plain)
                        }
                        Text(String(post.senderID.prefix(12)) + "…").font(.caption.monospaced()).foregroundStyle(Theme.secondary)
                    }.chatBubble()
                        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Theme.mint, lineWidth: flashed == post.id ? 2 : 0))
                        .id(post.id)
                        .listRowBackground(Color.clear).listRowSeparator(.hidden)
                        .contextMenu {
                            if post.safetyReason == nil && moderation.restriction(messageID:post.id,identity:post.senderID) == nil {
                                Button("Reply",systemImage:"arrowshape.turn.up.left") { reply(to:post) }
                                Button("Copy message",systemImage:"doc.on.doc") { copyMessage(post) }
                                if canTranslate(post) && !autoTranslate && translated[post.id] == nil {
                                    // Auto-translate off: translate this one in place, on this iPhone only (build 53).
                                    Button("Translate",systemImage:"translate") { translationTried.remove(post.id); translateOne.insert(post.id) }
                                }
                            }
                            // Your own posts: no report or block (build 61). You can only act on other members.
                            if !CommunitySelf.isOwn(post.senderID, own: profile?["id"] as? String) {
                                Button("Report message") { reportCandidate = report(for: post, target: "message") }
                                Button("Report user") { reportCandidate = report(for: post, target: "user") }
                                Button("Hide and block",role:.destructive) {blockCandidate=post.senderID}
                            }
                        }
                }
                Color.clear.frame(height:1).id("room-bottom").listRowBackground(Color.clear).listRowSeparator(.hidden)
            }.themedRow()
        }
        .listStyle(.plain).scrollContentBackground(.hidden).background(AmbientBackground()).keyboardDismissControl()
        .navigationDestination(item: $member) { member in CommunityMemberView(identity:member.identity,name:member.name,card:member.card) }
        // Oldest at the top, newest at the bottom, opening at the newest (build 53). Build 54 ("show bottom
        // first"): the room opens already at the newest message instead of scrolling down after it appears.
        .defaultScrollAnchor(.bottom)
        .onAppear { roomScroll.scrollTo("room-bottom",anchor:.bottom) }
        .onChange(of:posts.last?.id) { old,_ in
            // The first load jumps straight to the newest; later posts slide in.
            if old == nil { roomScroll.scrollTo("room-bottom",anchor:.bottom) }
            else { withAnimation(.easeOut(duration:0.2)) { roomScroll.scrollTo("room-bottom",anchor:.bottom) } }
        }
        }
        .safeAreaInset(edge:.bottom,spacing:0) {
            if profile != nil && !wallet.locked && !paranoidMode { composer }
        }
        .navigationTitle("Chat").navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItemGroup(placement:.topBarTrailing) {
            Button { refresh() } label: { Image(systemName:"arrow.clockwise") }
                .accessibilityLabel("Refresh public messages").disabled(busy || wallet.offlineMode)
            Button { showRoomSettings = true } label: { Image(systemName:"ellipsis.circle") }
                .accessibilityLabel("Chat settings and safety")
        } }
        .sheet(isPresented:$showRoomSettings) { roomSettings }
        .sheet(isPresented:$showFullReply) {
            NavigationStack {
                ScrollView { Text(replySnippet ?? "").frame(maxWidth:.infinity,alignment:.leading).padding().textSelection(.enabled) }
                    .navigationTitle("Original message").navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement:.topBarTrailing) { Button("Done") { showFullReply = false } } }
            }
        }
        .disabled(wallet.locked || paranoidMode)
        .safeAreaInset(edge:.top) { PublicChatOffNotice() }
        .onChange(of:paranoidMode) { _,enabled in if enabled {reportCandidate=nil;clear()} }
        .confirmationDialog("Hide this member’s posts?",isPresented:Binding(get:{blockCandidate != nil},set:{if !$0 {blockCandidate=nil}}),titleVisibility:.visible,presenting:blockCandidate) {id in
            Button("Hide and block",role:.destructive) {block(id);blockCandidate=nil}
            Button("Cancel",role:.cancel) {blockCandidate=nil}
        } message: {_ in Text("You can unhide them in Chat settings under Blocked identities.")}
        .confirmationDialog("Publish your selected avatar?", isPresented:$confirmAvatarShare, titleVisibility:.visible) {
            Button("Share publicly") { shareAvatar() }
            Button("Cancel",role:.cancel) {}
        } message: { Text("Everyone can see and retain this avatar. NFT selections include their collection and number. Older clients may show the avatar recipe as text. Local edits are not automatically shared.") }
        .chatLanguageDownload($downloadingLanguage) { missingLanguages = []; translationTried = [] }
        .chatAutoTranslate(pendingTranslations, missing: { language in
            Task { @MainActor in missingLanguages.insert(language) }
        }) { id, text in
            translationTried.insert(id)
            if let text { translated[id] = text }
            else if translateOne.contains(id) { status = "Already in your language, or this language isn't available." }
        }
        .sheet(item: $reportCandidate) { report in
            PublicChatReportView(report: report, onBlock: {
                block(report.senderID)
                return blocked.contains(report.senderID)
            })
        }
        .onAppear { visible = true }
        // Build 64 (coming back online was slow to refresh): coming back online
        // reloads the room at once. A request that was left waiting from before the drop is dropped, so it can't hold
        // the room busy until its timeout.
        .task(id:"\(root ?? "")-\(wallet.locked)-\(phase)-\(wallet.offlineMode)") {
            guard !wallet.locked,phase == .active else{return}
            if busy && !wallet.offlineMode && posts.isEmpty { generation = UUID(); busy = false }
            loadBlocked();await loadProfile();refresh()
            // The first request right after a reconnect can fail while the network settles: one quiet second try.
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if !Task.isCancelled, posts.isEmpty, !busy { refresh(automatic: true) }
        }
        .task(id: "moderation-\(wallet.offlineMode)-\(wallet.locked)-\(paranoidMode)-\(tabActive)-\(phase)") {
            if !wallet.locked && !paranoidMode && tabActive && phase == .active { await moderation.refresh(online: !wallet.offlineMode) }
        }
        .onReceive(refreshClock) { _ in
            if visible && tabActive && phase == .active && !wallet.locked && !wallet.offlineMode && !busy {
                refresh(automatic: true)
                Task { await moderation.refresh(online: !wallet.offlineMode && !wallet.locked && !paranoidMode) }
            }
        }
        .onChange(of: wallet.locked) { _, locked in if locked { reportCandidate=nil;clear() } }
        .onChange(of: phase) { _, value in if value == .background { clear() } }
        .onDisappear { visible=false;generation=UUID();busy=false }
    }
    private var roomSettings: some View {
        NavigationStack {
            Form {
            Section {
                NavigationLink {ConnectedContactsView()} label:{ThemedLabel("Connect by signed invitation", systemImage: "person.crop.circle.badge.plus")}
            }.themedRow()
            Section {
                DisclosureGroup("Room options and safety") {
                DisclosureGroup("Public room privacy") {
                    Text("Anyone can read this room. Never post keys.").font(Theme.footnote)
                }
                DisclosureGroup("Community rules and reporting") {
                    Text(PublicChatSafety.rules).font(Theme.footnote)
                    Text("This app screens a limited set of public text phrases and repeated posts. Screening can miss abuse or flag quotations. Hidden posts remain reportable by long-pressing them. It does not remove messages from the network or screen private chats, images, or linked pages.").font(Theme.footnote)
                    Text("Support: support@koajent.com").textSelection(.enabled)
                    Text(moderation.status).font(Theme.caption)
                    Text("When configured, moderator updates contact " + (moderation.host.isEmpty ? "the Parano1d moderation server" : moderation.host) + ". That host can see your IP address; this request contains no wallet address or chat identity.").font(Theme.footnote)
                    Button("Refresh moderator updates") {
                        Task { await moderation.refresh(online: !wallet.offlineMode && !wallet.locked && !paranoidMode, force: true) }
                    }.disabled(moderation.loading || wallet.offlineMode)
                }
                Text("Auto-refresh · every 15 seconds while open").font(Theme.caption).foregroundStyle(Theme.secondary)
                Button(busy ? "Working…" : "Refresh room") { refresh() }.disabled(busy || wallet.offlineMode)
                if let status { Text(L10n.t(status)).font(Theme.caption).foregroundStyle(Theme.secondary) }
                }
            }.themedRow()
            Section("Your community profile") {
                if wallet.offlineMode { Text("Offline mode is on. Reconnect to refresh or post.").foregroundStyle(.orange) }
                if busy && posts.isEmpty { ProgressView("Working with the community relay…") }
                if profile == nil {
                    Text("Pick a display name to start chatting.").font(Theme.footnote)
                    TextField("Display name", text: $name).textInputAutocapitalization(.words)
                    Button("Enable signed profile") { enableProfile() }
                        .disabled(busy || wallet.localWallet?.recoveryVerified != true || name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                } else {
                    if let restriction = moderation.restriction(identity: profile?["id"] as? String ?? "") {
                        Text("Public posting is restricted: " + ModerationProtocol.reasonLabel(restriction.reason) + ". Appeal to support@koajent.com with decision " + restriction.id + ". Your wallet and private messages are unaffected.").font(Theme.footnote)
                    }
                    Button("Share my selected avatar publicly") { confirmAvatarShare = true }.disabled(busy || wallet.offlineMode)
                }
                Text("For private messages and payments, use Private. A public post never confirms a payment.")
                    .font(Theme.footnote).foregroundStyle(Theme.secondary)
                NavigationLink("Private messages and payments") { MessagingView() }
            }.themedRow()
            if !blocked.isEmpty {
                Section("Blocked identities · this device") {
                    ForEach(blocked.sorted(), id:\.self) { id in
                        HStack {
                            Text(String(id.prefix(16)) + "…").font(.caption.monospaced())
                            Spacer()
                            Button("Unblock") { unblock(id) }
                        }
                    }
                }.themedRow()
            }
            }
            .navigationTitle("Chat settings").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement:.topBarTrailing) { Button("Done") { showRoomSettings = false } } }
        }
    }
    private func report(for post: Post, target: String) -> PublicChatReport {
        PublicChatReport(target: target, messageID: post.id, senderID: post.senderID,
                         displayName: post.name, message: post.text, created: post.created)
    }
    private func clear() {
        generation = UUID(); posts = []; translated = [:]; translationTried = []; missingLanguages = []; translateOne = []; profile = nil; draft = ""; replySnippet=nil; showFullReply=false; showRoomSettings=false; name = ""; error = nil; status = nil; busy = false
    }
    private var composedText:String {
        CommunityReply.compose(quote:replySnippet,draft:draft)
    }
    private var composer:some View {
        VStack(alignment:.leading,spacing:8) {
            if let replySnippet {
                HStack(spacing:8) {
                    Image(systemName:"arrowshape.turn.up.left")
                    Text(replySnippet).lineLimit(2)
                    Button("Full") { showFullReply = true }
                    Spacer()
                    Button {self.replySnippet=nil} label:{Image(systemName:"xmark")}.accessibilityLabel("Cancel reply")
                }.font(Theme.caption).foregroundStyle(Theme.secondary)
            }
            if let error {Text(L10n.t(error)).font(Theme.caption).foregroundStyle(.orange)}
            if composedText.utf8.count > CommunityReply.maximumBytes {
                Text("The full quote and reply exceed the 4,096-byte room limit. Shorten your message or cancel the quote; no text will be cut automatically.")
                    .font(Theme.caption).foregroundStyle(.orange)
            }
            HStack(alignment:.bottom,spacing:10) {
                TextField("Public message",text:$draft,axis:.vertical).lineLimit(1...4).focused($composing)
                    .padding(.horizontal,14).padding(.vertical,11)
                    .themedCard(22)
                    .contentShape(Rectangle()).simultaneousGesture(TapGesture().onEnded { composing = true })
                Button {send()} label:{Image(systemName:"arrow.up").font(Theme.headline).frame(width:44,height:44).background(Theme.mint,in:Circle()).foregroundStyle(Theme.background)}
                    .accessibilityLabel("Post public message")
                    .disabled(moderation.restriction(identity:profile?["id"] as? String ?? "") != nil || busy || wallet.offlineMode || draft.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || !CommunityReply.fits(composedText))
            }
        }.padding(.horizontal,14).padding(.vertical,10)
            .background(Theme.background)
            .overlay(alignment:.top) {Divider().overlay(Theme.line)}
    }
    /// One post's text, built in typed steps so the compiler checks it quickly (build 58).
    private func postText(_ post: Post, index: Int, candidates: [ChatText.QuoteCandidate], scroll: ScrollViewProxy) -> ChatTextView {
        let text: String = SharedAvatar.displayText(post.text)
        let translation: String? = showsTranslation(post) ? translated[post.id] : nil
        let quoteTranslation: String? = autoTranslate ? translated["q|" + post.id] : nil
        let target: String? = ChatText.quotedTarget(of: text, in: candidates[..<index])
        var open: (() -> Void)? = nil
        if let target { open = { jump(to: target, scroll: scroll) } }
        return ChatTextView(text: text, translation: translation, quoteTranslation: quoteTranslation, openQuote: open)
    }
    private func jump(to id: String, scroll: ScrollViewProxy) {
        withAnimation(.easeInOut(duration: 0.3)) { scroll.scrollTo(id, anchor: .center) }
        flashed = id
        Task { try? await Task.sleep(nanoseconds: 1_600_000_000); if flashed == id { withAnimation { flashed = nil } } }
    }
    private func reply(to post:Post) {
        guard profile != nil,post.safetyReason == nil,moderation.restriction(messageID:post.id,identity:post.senderID) == nil else{return}
        // A reply quotes what the person wrote themselves, not the quote they carried.
        let content=ChatText.parse(SharedAvatar.displayText(post.text)).plain
        replySnippet=CommunityReply.quote(name:post.name,message:content)
        composing=true
    }
    private func copyMessage(_ post:Post) {
        guard post.safetyReason == nil,moderation.restriction(messageID:post.id,identity:post.senderID) == nil else{return}
        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier:SharedAvatar.displayText(post.text)]],options:[.localOnly:true,.expirationDate:Date().addingTimeInterval(120)])
    }
    private func loadBlocked() {
        let ids = (try? JSONDecoder().decode([String].self, from:Data(blockedJSON.utf8))) ?? []
        blocked = Set(ids.filter { $0.count == 64 && Data(hex:$0)?.count == 32 }.prefix(250))
    }
    private func block(_ id:String) {
        guard !CommunitySelf.isOwn(id, own: profile?["id"] as? String) else {return}
        guard id.count == 64, Data(hex:id)?.count == 32, blocked.count < 250 else { return }
        blocked.insert(id)
        saveBlocked()
    }
    private func unblock(_ id:String) {
        blocked.remove(id); saveBlocked()
    }
    private func saveBlocked() {
        if let data = try? JSONEncoder().encode(blocked.sorted()), let value = String(data:data,encoding:.utf8) { blockedJSON = value }
    }
    private func loadProfile() async {
        guard let root, wallet.localWallet?.recoveryVerified == true else { return }
        let token = generation
        do {
            guard let invitation = try await MessagingProfileStore.shared.invitation(for: root) else { return }
            let contact = try await ConnectedContact.inspect(invitation)
            guard token == generation, !wallet.locked, self.root == root else { return }
            profile = contact.card; name = contact.name
        } catch { if token == generation { status = nil; self.error = error.localizedDescription } }
    }
    private func enableProfile() {
        let displayName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !busy, !displayName.isEmpty, displayName.count <= 40, let root else { return }
        busy = true; error = nil; let token = generation
        Task { @MainActor in
            defer { if token == generation { busy = false } }
            do {
                let context = try await wallet.requireAuthentication("Enable a signed community profile", fresh: true)
                guard token == generation, !wallet.locked else { return }
                let result = try await WalletVault.shared.message(["op":"chat_profile", "name":displayName], context:context)
                guard let invitation = result["invite"] as? String else { throw AppFailure("Missing signed invitation.") }
                let contact = try await ConnectedContact.inspect(invitation)
                guard contact.address == root, token == generation, !wallet.locked else { return }
                try await MessagingProfileStore.shared.save(invitation, for:root)
                profile = contact.card; name = contact.name
                ChatDeliveryDefault.applyOnFirstSetup()
            } catch { if token == generation { status = nil; self.error = error.localizedDescription } }
        }
    }
    private func refresh(automatic: Bool = false) {
        #if DEBUG
        if StoreShots.on {
            let now = Date()
            posts = StoreShots.publicPosts.enumerated().map { index, post in
                let created = now.addingTimeInterval(-post.minutes * 60)
                return Post(id: StoreShots.postID(index), senderID: StoreShots.senderID(post.name), name: post.name, text: post.text,
                            created: created, createdMS: UInt64(created.timeIntervalSince1970 * 1000))
            }.sorted { $0.created < $1.created }
            profile = ["id": StoreShots.ownID, "name": "You"]; name = "You"; status = nil; error = nil
            return
        }
        #endif
        guard !paranoidMode, !busy, !wallet.offlineMode, !wallet.locked else { return }
        busy = true; error = nil; if !automatic { status = "Refreshing room…" }; let token = generation
        Task { @MainActor in
            defer { if token == generation { busy = false } }
            do {
                let tip = try await MessageRelay.shared.communityTip()
                let after = tip > 200 ? tip - 200 : 0
                let page = try await CommunityPaging.load(after:after,through:tip) { cursor in
                    try await MessageRelay.shared.community(after:cursor)
                }
                guard let entries = page["messages"] as? [[String:Any]] else { throw AppFailure("Invalid community response.") }
                var items: [Post] = []
                var screening = PublicChatScreening()
                var previous = after
                for entry in entries {
                    guard let cursor = entry["cursor"] as? NSNumber, cursor.uint64Value > previous,
                          let envelope = entry["envelope"] as? [String:Any] else { throw AppFailure("Community page ordering is invalid.") }
                    previous = cursor.uint64Value
                    let verified = try await NativeCore.shared.call(["op":"chat_group_open", "envelope":envelope, "now_ms":UInt64(Date().timeIntervalSince1970 * 1000)])
                    guard let id = verified["id"] as? String, let sender = verified["sender"] as? [String:Any],
                          let senderID = sender["id"] as? String,
                          let created = verified["created_ms"] as? NSNumber else { throw AppFailure("Invalid signed community message.") }
                    let update=PublicPaymentUpdate(verified["relay_update"] as? [String:Any])
                    guard let text = verified["text"] as? String ?? (update == nil ? nil : "Payment update") else { continue }
                    let displayName = sender["name"] as? String ?? "Member"
                    let createdDate = Date(timeIntervalSince1970: created.doubleValue / 1000)
                    let safetyReason = screening.reason(sender: senderID, name: displayName, text: text, date: createdDate, screenSpam: update == nil)
                    items.append(.init(id:id, senderID:senderID, name:displayName, text:text, update:update, created:createdDate, createdMS:created.uint64Value, safetyReason:safetyReason, card:ChatRequest.card(sender)))
                }
                guard token == generation, !wallet.locked else { return }
                for post in items where post.safetyReason == nil && !blocked.contains(post.senderID) && moderation.restriction(messageID:post.id,identity:post.senderID) == nil {
                    guard token == generation, !wallet.locked, !paranoidMode else { return }
                    if let avatar = SharedAvatar.parse(post.text) {
                        do { try await PeerAvatarStore.shared.accept(avatar,identity:post.senderID,createdMS:post.createdMS,messageID:post.id,scope:"public") }
                        catch { self.error = "Messages loaded, but an avatar could not be saved: " + error.localizedDescription }
                    }
                }
                guard token == generation, !wallet.locked, !paranoidMode else { return }
                posts = Array(items.suffix(30))
                if visible && tabActive && phase == .active { ChatUnread.shared.publicSeen(tip: tip) }
                status = "Updated at \(Date().formatted(date:.omitted,time:.standard)). Showing \(posts.count) recent signed posts."
            } catch { if token == generation && !automatic { status = nil; self.error = error.localizedDescription } } // a missed background check stays quiet
        }
    }
    private func shareAvatar() {
        do {
            let avatar = try SharedAvatar.selected(root:root ?? "",holdings:liveData.holdings,listings:liveData.listings,owner:wallet.address,verified:(liveData.holdingsHeight ?? 0) > 0,listingsVerified:(liveData.listingsHeight ?? 0) > 0)
            send(override:try avatar.message())
        } catch { self.error = error.localizedDescription }
    }
    private func send(override: String? = nil) {
        guard !paranoidMode, !busy, let sender = profile, !wallet.offlineMode else { return }
        if moderation.restriction(identity: sender["id"] as? String ?? "") != nil {
            error = "Public posting is restricted. Contact support@koajent.com to appeal."
            return
        }
        let text = (override ?? composedText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard CommunityReply.fits(text) else { error = "The full quote and reply exceed the 4,096-byte room limit. Shorten your message or cancel the quote."; return }
        let displayName = sender["name"] as? String ?? ""
        if let reason = PublicChatSafety.outgoingReason(text: text, name: displayName, history: publicSendHistory, now: ProcessInfo.processInfo.systemUptime) {
            error = reason
            return
        }
        busy = true; error = nil; let token = generation
        Task { @MainActor in
            var refreshAfterPost = false
            defer {
                if token == generation {
                    busy = false
                    if refreshAfterPost { refresh() }
                }
            }
            do {
                let context = try await wallet.requireAuthentication("Publish this public community message")
                guard token == generation, !wallet.locked, !wallet.offlineMode else { return }
                guard moderation.restriction(identity: sender["id"] as? String ?? "") == nil else { throw AppFailure("Public posting was restricted while awaiting authentication.") }
                let result = try await WalletVault.shared.message(["op":"chat_group_seal", "sender":sender, "text":text, "now_ms":UInt64(Date().timeIntervalSince1970 * 1000)], context:context)
                guard let envelope = result["envelope"] as? [String:Any] else { throw AppFailure("Missing signed community packet.") }
                let bytes = try JSONSerialization.data(withJSONObject:envelope, options:.sortedKeys)
                guard token == generation, !wallet.locked, !wallet.offlineMode, !paranoidMode, phase == .active else { return }
                guard moderation.restriction(identity: sender["id"] as? String ?? "") == nil else { throw AppFailure("Public posting is restricted.") }
                try await MessageRelay.shared.send(bytes)
                let sentAt = ProcessInfo.processInfo.systemUptime
                publicSendHistory = publicSendHistory.filter { sentAt - $0.time < 60 }
                publicSendHistory.append((text: text, time: sentAt))
                guard token == generation, !wallet.locked else { return }
                if override == nil { draft = "";replySnippet=nil;composing=false }; status = "Relay accepted the public post. Refreshing room…"
                refreshAfterPost = true
            } catch { if token == generation { status = nil; self.error = error.localizedDescription } }
        }
    }
}

/// Build 61: report and block only ever apply to other members, never to yourself.
enum CommunitySelf {
    static func isOwn(_ sender:String, own:String?)->Bool {
        guard let own, !own.isEmpty else {return false}
        return sender.caseInsensitiveCompare(own) == .orderedSame
    }
}
