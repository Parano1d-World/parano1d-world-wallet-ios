import SwiftUI

/// Build 60/256 (owner, 5 Dec: "add how many private and public messages indicator" on the Chat tab, and on the
/// #parano1d and Private switch at the top of Chat). Counts only; nothing is marked read here.
/// - Private: unread messages in this phone's encrypted archive (the same numbers as the conversation list),
///   blocked people left out. Local file read, no network.
/// - Public: new posts in #parano1d since the room was last on screen, from the room's public post counter
///   (one small request, at most once a minute, only while the public room is on and the app is online and open).
@MainActor final class ChatUnread: ObservableObject {
    static let shared = ChatUnread()
    @Published private(set) var privateCount = 0
    @Published private(set) var publicCount = 0
    var total: Int { privateCount + publicCount }
    private static let seenKey = "chat.publicSeenCursor.v1"
    private var lastPrivate = Date.distantPast
    private var lastPublic = Date.distantPast
    private var working = false

    static func label(_ count: Int) -> String { count > 99 ? "99+" : String(count) }

    /// Called once a second by the app; does real work only every 15 s (private) and 60 s (public).
    func tick(wallet: WalletState, active: Bool) {
        guard active, !wallet.locked else { if wallet.locked { privateCount = 0; publicCount = 0 }; return }
        let now = Date()
        if now.timeIntervalSince(lastPrivate) >= 15 { lastPrivate = now; Task { await refreshPrivate(wallet: wallet) } }
        if now.timeIntervalSince(lastPublic) >= 60 { lastPublic = now; Task { await refreshPublic(wallet: wallet) } }
    }
    /// After a message arrives or is read.
    func privateChanged(wallet: WalletState) { lastPrivate = Date(); Task { await refreshPrivate(wallet: wallet) } }

    func refreshPrivate(wallet: WalletState) async {
        guard !wallet.locked, let root = wallet.accounts.first(where: { $0.index == 0 })?.address,
              let invitation = try? await MessagingProfileStore.shared.invitation(for: root),
              let own = try? await ConnectedContact.inspect(invitation),
              let counts = try? await MessageArchive.shared.unreadCounts(identity: own.id), !wallet.locked else { privateCount = 0; return }
        let blocked = PrivateChatBlocks.all()
        privateCount = counts.filter { !blocked.contains($0.key) }.values.reduce(0, +)
    }
    func refreshPublic(wallet: WalletState) async {
        guard !ChatPrivacy.publicPaused, !wallet.offlineMode, !wallet.locked, !working else { if ChatPrivacy.publicPaused { publicCount = 0 }; return }
        working = true; defer { working = false }
        guard let tip = try? await MessageRelay.shared.communityTip() else { return }
        let defaults = UserDefaults.standard
        guard let seen = (defaults.object(forKey: Self.seenKey) as? NSNumber)?.uint64Value else {
            // First time: start counting from now, not from the whole room's history.
            defaults.set(NSNumber(value: tip), forKey: Self.seenKey); publicCount = 0; return
        }
        publicCount = tip > seen ? Int(min(tip - seen, 999)) : 0
    }
    /// The public room was on screen with posts loaded up to `tip`.
    func publicSeen(tip: UInt64) {
        let defaults = UserDefaults.standard
        let seen = (defaults.object(forKey: Self.seenKey) as? NSNumber)?.uint64Value ?? 0
        if tip > seen { defaults.set(NSNumber(value: tip), forKey: Self.seenKey) }
        publicCount = 0
    }
}

/// The small count bubble on the Chat tab and the channel switch.
struct UnreadBubble: View {
    let count: Int
    var body: some View {
        if count > 0 {
            Text(ChatUnread.label(count)).font(.system(size: 10, weight: .bold)).monospacedDigit()
                .foregroundStyle(Theme.background).padding(.horizontal, 5).frame(minWidth: 17, minHeight: 17)
                .background(Theme.mint, in: Capsule())
                .accessibilityLabel(L10n.f("%@ unread", ChatUnread.label(count)))
        }
    }
}
