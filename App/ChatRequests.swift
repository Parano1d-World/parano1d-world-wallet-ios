import SwiftUI

/// Private chat requests (build 58/254, owner 5 Dec: "one side adds, the other approves").
///
/// A request is an ordinary end-to-end encrypted direct message whose text is the requester's signed contact
/// invitation under a fixed title, so every Parano1d wallet can carry it. Nothing is trusted from the text alone:
/// - The person receiving it sees it in Requests. Approving checks that the invitation's signature is valid
///   and that it belongs to the exact identity and key that signed the message, then saves the contact and sends
///   back an equally checked "accepted" message with their own invitation.
/// - The requester's phone saves the other person only when that reply answers a request it sent to that same
///   identity and key. A message can never add itself as a contact.
enum ChatRequest {
    /// Settings → Chat: requests from people who aren't contacts are shown (on by default, owner 09:25).
    static let allowKey = "chat.allowRequests.v1"
    static var allowed: Bool { UserDefaults.standard.object(forKey: allowKey) as? Bool ?? true }
    static let requestTitle = "Private chat request"
    static let acceptedTitle = "Private chat accepted"
    /// Build 60/256 (owner: "no way to cancel an invite"): the requester took the request back.
    static let withdrawnTitle = "Private chat request withdrawn"
    enum Kind: String { case request, accepted, withdrawn }
    static func title(_ kind: Kind) -> String { kind == .request ? requestTitle : kind == .accepted ? acceptedTitle : withdrawnTitle }
    struct Parsed: Equatable { let kind: Kind; let note: String; let invitation: String }

    static func compose(_ kind: Kind, note: String = "", invitation: String) -> String {
        let heading = title(kind)
        let cleaned = note.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? heading + "\n\n" + invitation : heading + "\n\n" + String(cleaned.prefix(200)) + "\n\n" + invitation
    }
    /// The request or acceptance in `text`, or nil for any other message.
    static func parse(_ text: String) -> Parsed? {
        let lines = text.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n")
        guard lines.count >= 3, let first = lines.first, let last = lines.last?.trimmingCharacters(in: .whitespaces) else { return nil }
        let kind: Kind
        switch first.trimmingCharacters(in: .whitespaces) {
        case requestTitle: kind = .request
        case acceptedTitle: kind = .accepted
        case withdrawnTitle: kind = .withdrawn
        default: return nil
        }
        guard !last.contains(" "), last.count <= 4096, !ScannedContactInvitation.candidates(last).isEmpty else { return nil }
        let note = lines.dropFirst().dropLast().joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return Parsed(kind: kind, note: note, invitation: last)
    }
    /// A public card as the encryption layer takes it: only the signed fields.
    static func card(_ raw: [String: Any]) -> [String: String]? {
        guard let id = raw["id"] as? String, let box = raw["box_key"] as? String, let address = raw["address"] as? String,
              !id.isEmpty, !box.isEmpty, AddressValidator.valid(address) else { return nil }
        return ["id": id, "name": raw["name"] as? String ?? "", "address": address, "box_key": box]
    }

    /// This wallet's own messaging identity, or a clear reason it isn't ready.
    @MainActor static func ownIdentity(_ wallet: WalletState) async throws -> ConnectedContact {
        guard !wallet.locked else { throw AppFailure("Unlock the wallet first.") }
        guard let root = wallet.accounts.first(where: { $0.index == 0 })?.address,
              let saved = try await MessagingProfileStore.shared.invitation(for: root) else {
            throw AppFailure("Set up private chat first: Chat → Private.")
        }
        let own = try await ConnectedContact.inspect(saved)
        guard own.address == root else { throw AppFailure("Saved messaging identity does not match this wallet.") }
        return own
    }

    /// Send a request (or acceptance) to `card`. The message is saved like any sent message, so the other
    /// person's reply goes straight to chat.
    @MainActor static func send(_ kind: Kind, to card: [String: String], note: String = "", wallet: WalletState) async throws {
        guard UserDefaults.standard.bool(forKey: "chatOnlineDeliveryEnabled") else {
            throw AppFailure("Turn on Online message delivery in Settings → Chat to send requests.")
        }
        guard !wallet.offlineMode else { throw AppFailure("Offline mode is on. Reconnect to send.") }
        guard let peer = card["id"] else { throw AppFailure("This member can't receive requests.") }
        guard !PrivateChatBlocks.contains(peer) else { throw AppFailure("You blocked this person. Unblock them first.") }
        let own = try await ownIdentity(wallet)
        guard peer != own.id else { throw AppFailure("That's you.") }
        let text = compose(kind, note: note, invitation: own.invitation)
        let context = try wallet.messagingSessionContext()
        let response = try await WalletVault.shared.message(["op": "chat_seal", "sender": own.card, "contact": card, "text": text,
                                                             "now_ms": UInt64(Date().timeIntervalSince1970 * 1000)], context: context)
        guard let envelope = response["envelope"] as? [String: Any], let id = envelope["id"] as? String else {
            throw AppFailure("The request couldn't be sealed.")
        }
        let data = try JSONSerialization.data(withJSONObject: envelope, options: .sortedKeys)
        try await MessageArchive.shared.append(.init(id: id, contactID: peer, received: false, date: Date(), envelope: data), identity: own.id)
        if kind == .request { try await ChatRequestStore.shared.add(card) }
        try await MessageRelay.shared.send(data)
        await InstantAlerts.ping(recipient: peer, context: context)
    }

    /// After adding someone from their invitation (QR, a link sent by text or email, AirDrop, paste): send them a
    /// request so they can add you back with one tap. Skipped when they've already messaged you (they have you),
    /// and silent if online delivery is off. Adding the contact never depends on this.
    @MainActor static func sendAfterAdding(_ contact: ConnectedContact, wallet: WalletState) async {
        guard let card = card(contact.card), let own = try? await ownIdentity(wallet) else { return }
        if let packets = try? await MessageArchive.shared.packets(identity: own.id),
           packets.contains(where: { $0.contactID == contact.id && $0.received }) { return }
        try? await send(.request, to: card, wallet: wallet)
    }

    /// Cancel a request this phone sent. It's forgotten here first, so an acceptance that arrives later never adds
    /// them; then a "withdrawn" message tells their phone to take the request off its Requests list. If that message
    /// can't be sent (offline, delivery off), the cancel still holds on this phone and the reason is returned.
    @MainActor static func withdraw(_ id: String, wallet: WalletState) async throws -> String? {
        guard let card = await ChatRequestStore.shared.card(id) else { return nil }
        try await ChatRequestStore.shared.remove(id)
        do { try await send(.withdrawn, to: card, wallet: wallet); return nil }
        catch { return L10n.t("Cancelled on this phone. They may still see your request until you're back online.") }
    }

    /// Approve a request: the invitation must be valid and belong to the identity and key that signed the message.
    @MainActor static func approve(request text: String, sender: [String: Any], identity: String, wallet: WalletState) async throws -> ConnectedContact {
        guard let parsed = parse(text), parsed.kind == .request, let card = card(sender), let senderID = card["id"] else {
            throw AppFailure("This isn't a private chat request.")
        }
        let contact = try await ConnectedContact.inspect(parsed.invitation)
        guard contact.id == senderID, contact.boxKey == card["box_key"] else {
            throw AppFailure("This request's invitation doesn't match its sender, so it wasn't saved.")
        }
        _ = try await wallet.requireAuthentication("Approve this private chat request")
        try await ContactBook.shared.approve(contact)
        _ = try await MessageArchive.shared.accept(identity: identity, senderID: senderID)
        try await ChatRequestStore.shared.remove(senderID)
        try await send(.accepted, to: card, wallet: wallet)
        return contact
    }

    /// On the requester's phone: save people who accepted a request this phone sent. Runs with the chat list refresh.
    @MainActor static func completeAccepted(identity: String, wallet: WalletState) async {
        guard !wallet.locked, let pending = try? await ChatRequestStore.shared.load(), !pending.isEmpty,
              let packets = try? await MessageArchive.shared.packets(identity: identity),
              let context = try? wallet.messagingSessionContext() else { return }
        let saved = Set(((try? await ContactBook.shared.load()) ?? []).map(\.id))
        for request in pending {
            guard let id = request.card["id"] else { continue }
            if saved.contains(id) { try? await ChatRequestStore.shared.remove(id); continue }
            for packet in packets.reversed() where packet.contactID == id && packet.received {
                guard let envelope = try? JSONSerialization.jsonObject(with: packet.envelope),
                      let opened = try? await WalletVault.shared.message(["op": "chat_open_archived", "envelope": envelope, "contact": request.card,
                                                                           "now_ms": UInt64(Date().timeIntervalSince1970 * 1000)], context: context),
                      let text = opened["text"] as? String, let parsed = parse(text), parsed.kind == .accepted,
                      let contact = try? await ConnectedContact.inspect(parsed.invitation),
                      contact.id == id, contact.boxKey == request.card["box_key"] else { continue }
                if (try? await ContactBook.shared.approve(contact)) != nil { try? await ChatRequestStore.shared.remove(id) }
                break
            }
        }
    }
}

/// Requests this phone sent and that haven't been answered. Public cards only (name, chat ID, keys, address),
/// kept with complete file protection and out of backups, like contacts.
actor ChatRequestStore {
    static let shared = ChatRequestStore()
    struct Pending: Codable { let card: [String: String]; let sent: Date; var cardID: String { card["id"] ?? "" } }
    private func file() throws -> URL {
        var directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("ChatRequests", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        var values = URLResourceValues(); values.isExcludedFromBackup = true; try directory.setResourceValues(values)
        return directory.appendingPathComponent("sent.json")
    }
    func load() throws -> [Pending] {
        let path = try file()
        guard FileManager.default.fileExists(atPath: path.path) else { return [] }
        let list = try JSONDecoder().decode([Pending].self, from: Data(contentsOf: path))
        // Unanswered requests are forgotten after 30 days.
        return list.filter { $0.sent > Date().addingTimeInterval(-30 * 86_400) }
    }
    func isPending(_ id: String) -> Bool { ((try? load()) ?? []).contains { $0.card["id"] == id } }
    func card(_ id: String) -> [String: String]? { ((try? load()) ?? []).first { $0.card["id"] == id }?.card }
    func add(_ card: [String: String]) throws {
        guard let id = card["id"] else { return }
        var list = try load().filter { $0.card["id"] != id }
        list.append(.init(card: card, sent: Date()))
        if list.count > 100 { list.removeFirst(list.count - 100) }
        try save(list)
    }
    func remove(_ id: String) throws { try save(load().filter { $0.card["id"] != id }) }
    private func save(_ list: [Pending]) throws {
        try JSONEncoder().encode(list).write(to: file(), options: [.atomic, .completeFileProtection])
    }
}

/// How a request or acceptance looks inside a conversation: a small card, never the raw invitation link.
struct ChatRequestCard: View {
    let parsed: ChatRequest.Parsed
    let outgoing: Bool
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: parsed.kind == .request ? "person.crop.circle.badge.questionmark" : parsed.kind == .withdrawn ? "person.crop.circle.badge.xmark" : "checkmark.seal.fill")
                .font(.title2).foregroundStyle(parsed.kind == .withdrawn ? Theme.secondary : Theme.mint)
            VStack(alignment: .leading, spacing: 4) {
                Text(heading).font(Theme.headline)
                if !parsed.note.isEmpty { Text(parsed.note).font(Theme.body).fixedSize(horizontal: false, vertical: true) }
                Text("End-to-end encrypted").font(Theme.caption).foregroundStyle(Theme.secondary)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private var heading: String {
        switch parsed.kind {
        case .request: outgoing ? "Private chat request sent" : "Private chat request"
        case .accepted: outgoing ? "You accepted. You're connected" : "Request accepted. You're connected"
        case .withdrawn: outgoing ? "You cancelled your chat request" : "Chat request withdrawn"
        }
    }
}
