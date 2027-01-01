import SwiftUI
import CommonCrypto
import CryptoKit
import UIKit
import PhotosUI

/// NOID gift cards: claiming a card (Receive › Claim a gift card, or Gift cards and paper wallets in More).
///
/// Version 2 links carry the card's key only in encrypted form; the receiver also needs the claim code,
/// which is sent separately. Same format as the website and Android:
///   https://parano1dworld.com/#Claim?v=2&c=<base64url( salt[16] | nonce[12] | ciphertext[32] | tag[16] )>
///   key = PBKDF2-HMAC-SHA-256(12-character code, salt, 600,000 rounds, 32 bytes); AES-256-GCM,
///   additional data "parano1d-gift-card-v2".
/// One-step links (`#Claim?k=<64 hex>`, also older cards) carry the key itself and need no code. The card's key is used once, in
/// memory, to move its NOID into this wallet; it is never saved, logged or copied.
enum GiftCardCodec {
    static let alphabet = "23456789ABCDEFGHJKMNPQRSTUVWXYZ" // no 0 O 1 I L
    static let rounds: UInt32 = 600_000
    static let additionalData = Data("parano1d-gift-card-v2".utf8)

    enum Link: Equatable { case sealed(blob: Data), plain(key: Data) }
    struct WrongCode: LocalizedError { var errorDescription: String? { "That code doesn’t match this card." } }

    /// "abcd-efgh jkmn" → "ABCDEFGHJKMN"; nil unless it is exactly 12 allowed characters.
    static func normalizeCode(_ text: String) -> String? {
        let code = text.uppercased().filter { !$0.isWhitespace && $0 != "-" }
        return code.count == 12 && code.allSatisfy({ alphabet.contains($0) }) ? code : nil
    }
    /// The app-link shape `https://parano1dworld.com/gift/<design>#v=2&c=…` (or `#k=…`) read as the classic
    /// `https://parano1dworld.com/#Claim?…&d=<design>`. The secret part is the fragment in both, never sent to a server.
    static func canonical(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= 400, let url = URL(string: trimmed), url.scheme == "https",
              ["parano1dworld.com", "www.parano1dworld.com"].contains(url.host ?? ""), url.query == nil,
              url.pathComponents.count == 3, url.pathComponents[1] == "gift", let fragment = url.fragment, !fragment.isEmpty,
              !fragment.hasPrefix("Claim?") else { return trimmed }
        let design = url.pathComponents[2].lowercased()
        let hasDesign = fragment.split(separator: "&").contains { $0.hasPrefix("d=") }
        let tail = hasDesign || design.range(of: "^[a-z]{3,12}$", options: .regularExpression) == nil ? "" : "&d=" + design
        return "https://parano1dworld.com/#Claim?" + fragment + tail
    }
    /// The claim code from anything pasted: the code itself, or the whole code message
    /// ("The claim code for your Parano1d gift card from Test: K7MQ-2XWP-9HDR").
    static func extractCode(_ text: String) -> String? {
        if let code = normalizeCode(text) { return code }
        let set = "[2-9A-HJKMNP-Z]"
        guard let range = text.uppercased().range(of: "(?<![A-Z0-9])\(set){4}[- ]?\(set){4}[- ]?\(set){4}(?![A-Z0-9])", options: .regularExpression) else { return nil }
        return normalizeCode(String(text.uppercased()[range]))
    }
    static func parse(_ text: String) -> Link? {
        let trimmed = canonical(text)
        guard trimmed.count <= 400, let url = URL(string: trimmed), url.scheme == "https",
              ["parano1dworld.com", "www.parano1dworld.com"].contains(url.host ?? ""), url.path.isEmpty || url.path == "/",
              url.query == nil, let fragment = url.fragment, fragment.hasPrefix("Claim?"),
              let items = URLComponents(string: "x:?" + String(fragment.dropFirst("Claim?".count)))?.queryItems else { return nil }
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        if let version = value("v") {
            guard version == "2", let text = value("c"), text.count == 102,
                  text.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else { return nil }
            let padded = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") + "=="
            guard let blob = Data(base64Encoded: padded), blob.count == 76 else { return nil }
            return .sealed(blob: blob)
        }
        guard let hex = value("k")?.lowercased(), hex.count == 64, let key = Data(hex: hex), key.count == 32 else { return nil }
        return .plain(key: key)
    }
    /// Display-only fields after `c=` (website kit 0946): d (theme), t (to), f (from), m (message). Never the amount.
    struct Display: Equatable { var design: String; var to: String; var from: String; var message: String }
    static func display(_ text: String) -> Display? {
        let trimmed = canonical(text)
        guard parse(trimmed) != nil, let fragment = URL(string: trimmed)?.fragment,
              let items = URLComponents(string: "x:?" + String(fragment.dropFirst("Claim?".count)))?.queryItems else { return nil }
        func value(_ name: String, _ limit: Int) -> String {
            String((items.first { $0.name == name }?.value ?? "").unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && $0 != "<" && $0 != ">" }.prefix(limit))
                .trimmingCharacters(in: .whitespaces)
        }
        let d = value("d", 12)
        let shown = Display(design: d.range(of: "^[a-z]{3,12}$", options: .regularExpression) != nil ? d : "", to: value("t", 30), from: value("f", 30), message: value("m", 80))
        return shown.design.isEmpty && shown.to.isEmpty && shown.from.isEmpty && shown.message.isEmpty ? nil : shown
    }
    /// Opens a version-2 card with its claim code. Returns the 32-byte card key (keep it in memory only).
    static func open(blob: Data, code text: String) throws -> Data {
        guard let code = normalizeCode(text) else { throw AppFailure("Enter the 12-character claim code.") }
        guard blob.count == 76 else { throw AppFailure("That isn’t a valid gift card link.") }
        let bytes = [UInt8](blob)
        var derived = [UInt8](repeating: 0, count: 32)
        defer { derived.withUnsafeMutableBytes { $0.initializeMemory(as: UInt8.self, repeating: 0) } }
        let password = Array(code.utf8CString.dropLast())
        let status = CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), password, password.count, Array(bytes[0..<16]), 16,
                                          CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), rounds, &derived, derived.count)
        guard status == kCCSuccess else { throw AppFailure("Couldn’t check the claim code.") }
        do {
            let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: Data(bytes[16..<28])), ciphertext: Data(bytes[28..<60]), tag: Data(bytes[60..<76]))
            let key = try AES.GCM.open(box, using: SymmetricKey(data: Data(derived)), authenticating: additionalData)
            guard key.count == 32 else { throw WrongCode() }
            return key
        } catch { throw WrongCode() }
    }
}

/// Wrong claim codes: after 5 in a row, wait a minute. The real protection is the code's length and
/// the slow key derivation; this only slows guessing on this phone.
enum GiftCardAttempts {
    private static let countKey = "giftcard.wrongCodes", untilKey = "giftcard.waitUntil"
    static var waitSeconds: Int {
        max(0, Int(ceil(UserDefaults.standard.double(forKey: untilKey) - Date().timeIntervalSince1970)))
    }
    static func wrong(now: Date = Date()) {
        let count = UserDefaults.standard.integer(forKey: countKey) + 1
        if count >= 5 {
            UserDefaults.standard.set(0, forKey: countKey)
            UserDefaults.standard.set(now.addingTimeInterval(60).timeIntervalSince1970, forKey: untilKey)
        } else { UserDefaults.standard.set(count, forKey: countKey) }
    }
    static func reset() { UserDefaults.standard.removeObject(forKey: countKey); UserDefaults.standard.removeObject(forKey: untilKey) }
}

struct GiftCardClaimView: View {
    @AppStorage(DisplayStyle.storageKey) private var appDisplayStyle = "system"
    @EnvironmentObject private var wallet: WalletState
    @EnvironmentObject private var node: DeviceNode
    @EnvironmentObject private var live: LiveData
    @Environment(\.dismiss) private var dismiss
    /// Build 141 (website kit 0131: a gift card can hold an @name): NFTs found on the card by this phone's own node.
    /// They move first, one at a time, each signed with the card's key; the NOID waits until none are left.
    @State private var cardNFTs: [NativeItem] = []
    @State private var cardNFTName: String?
    @State private var cardAddress: String?
    @State private var nftMoved: String?
    /// NFTs already sent from this card in this session; they stay in the node's view until their block is verified.
    @State private var movedNFTs: Set<String> = []
    @State private var link = ""
    @State private var code = ""
    @State private var scan = false
    @State private var busy = false
    @State private var error: String?
    @State private var note: String?
    /// The reviewed claim: the node's plan and the wallet core's review of it. The card key stays here, in memory.
    @State private var plan: [String: Any]?
    @State private var review: [String: Any]?
    @State private var cardKey: Data?
    @State private var claimed: String?
    @State private var claimedAmount: String?
    /// Taking back one of this wallet's own cards: its key, made again from the master key, held only here.
    @State private var preset: Data?
    private let takingBack: Bool
    @State private var photo: PhotosPickerItem?
    init(preset: Data? = nil, takingBack: Bool = false, link: String = "") {
        _preset = State(initialValue: preset); self.takingBack = takingBack; _link = State(initialValue: link)
    }

    /// What was pasted or scanned: a gift card link, or a paper wallet's key (plain 64 hex, or password-protected).
    enum Source { case link(GiftCardCodec.Link), raw(Data), paper(String) }
    @State private var password = ""
    private var parsed: Source? {
        if let preset { return .raw(preset) }
        if let l = GiftCardCodec.parse(link) { return .link(l) }
        if let k = PaperWalletCodec.rawKey(link) { return .raw(k) }
        if PaperWalletCodec.isEncrypted(link) { return .paper(link.filter { !$0.isWhitespace }) }
        return nil
    }
    private var needsCode: Bool { if case .link(.sealed) = parsed { return true }; return false }
    private var needsPassword: Bool { if case .paper = parsed { return true }; return false }
    private var isOldLink: Bool { if case .link(.plain) = parsed { return true }; return false }
    private var canCheck: Bool {
        guard !busy, parsed != nil, wallet.localWallet?.recoveryVerified == true, !wallet.offlineMode else { return false }
        if needsPassword { return !password.isEmpty }
        return !needsCode || GiftCardCodec.normalizeCode(code) != nil
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let claimed { done(claimed) } else if let nftMoved { nftMovedView(nftMoved) } else if let first = cardNFTs.first { nftCard(first) } else if let plan { reviewCard(plan) } else if preset != nil { takeBackIntro } else { form }
                    if let error { Text(L10n.t(error)).font(Theme.footnote).foregroundStyle(.orange).accessibilityIdentifier("gift.error") }
                    if let stage = node.paymentStage, busy { Label(stage, systemImage: "hourglass").font(Theme.caption).foregroundStyle(Theme.secondary) }
                    Text("You review and approve it like any payment.")
                        .font(Theme.caption2).foregroundStyle(Theme.secondary).padding(.top, 6)
                }.padding(24).frame(maxWidth: 560).frame(maxWidth: .infinity)
            }
            .background(AmbientBackground()).onChange(of: "\(depositIndex.map(String.init) ?? "")|\(depositVault ?? "")") { _, _ in if plan != nil, !busy { clearReview(); Task { await check() } } }.navigationTitle(takingBack ? "Take back" : "Claim").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .sheet(isPresented: $scan) { GiftCardScanner { link = $0; clearReview() } }
        }
        .onChange(of: wallet.locked) { _, locked in if locked { wipe(); dismiss() } }
        .onDisappear { wipe() }
        .task { if preset != nil, canCheck { await check() } }
    }

    private var takeBackIntro: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Checking the card. You approve before anything moves.")
                .font(Theme.subheadline).foregroundStyle(Theme.secondary)
            if busy { ProgressView().frame(maxWidth: .infinity) }
            else { Button { Task { await check() } } label: { Label("Check again", systemImage: "arrow.clockwise") }.buttonStyle(MintButtonStyle()).disabled(!canCheck) }
            if wallet.offlineMode { Text("Offline mode is on. Turn it off in Settings to take the card back.").font(Theme.caption).foregroundStyle(.orange) }
        }
    }

    @State private var flipped = false
    private var codeField: some View {
        TextField("Claim code (XXXX-XXXX-XXXX)", text: $code)
            .textInputAutocapitalization(.characters).autocorrectionDisabled().font(.system(.title3, design: .monospaced))
            .padding(14).themedCard(14).accessibilityIdentifier("gift.code")
            .onChange(of: code) { _, new in setCode(new) }
    }
    /// Accepts typing, the code alone, or the whole pasted code message.
    private func setCode(_ new: String) {
        if new.count > 14, let found = GiftCardCodec.extractCode(new) { code = GiftCardMaker.grouped(found); error = nil; return }
        let clean = new.uppercased().filter { GiftCardCodec.alphabet.contains($0) }.prefix(12)
        let shown = stride(from: 0, to: clean.count, by: 4).map { String(clean.dropFirst($0).prefix(4)) }.joined(separator: "-")
        if shown != new { code = shown }
        error = nil
    }
    private var codeBack: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("CLAIM CODE").font(Theme.caption).tracking(1.4).foregroundStyle(Theme.secondary)
            codeField
            Button {
                if let found = GiftCardCodec.extractCode(UIPasteboard.general.string ?? "") { code = GiftCardMaker.grouped(found) }
                else { error = "No claim code was found in what you copied." }
            } label: { Label("Paste code", systemImage: "doc.on.clipboard") }.buttonStyle(MintButtonStyle())
            Text("The sender sends this code separately from the card. You can paste their whole message.").font(Theme.caption2).foregroundStyle(Theme.secondary)
        }
        .padding(18).frame(maxWidth: .infinity, alignment: .topLeading)
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: 22)).overlay(RoundedRectangle(cornerRadius: 22).stroke(Theme.line))
    }
    private var form: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Paste or scan a NOID gift card link, or a paper wallet’s key.").font(Theme.subheadline).foregroundStyle(Theme.secondary)
            TextField("Gift card link or paper wallet key", text: $link, axis: .vertical).lineLimit(2...5)
                .textInputAutocapitalization(.never).autocorrectionDisabled().font(.system(.footnote, design: .monospaced))
                .padding(14).themedCard(14).accessibilityIdentifier("gift.link")
                .onChange(of: link) { _, _ in error = nil }
            HStack(spacing: 12) {
                Button { link = UIPasteboard.general.string ?? link } label: { Label("Paste", systemImage: "doc.on.clipboard") }.buttonStyle(MintButtonStyle())
                Button { scan = true } label: { Label("Scan", systemImage: "qrcode.viewfinder") }.buttonStyle(MintButtonStyle())
                PhotosPicker(selection: $photo, matching: .images) { Label("Photo", systemImage: "photo") }.buttonStyle(MintButtonStyle())
                    .accessibilityHint("Reads the QR code on a saved gift card picture")
            }
            .onChange(of: photo) { _, item in
                guard let item else { return }
                Task {
                    defer { photo = nil }
                    guard let data = try? await item.loadTransferable(type: Data.self), let found = GiftCardPhoto.qrText(data) else {
                        error = "No gift card QR code was found in that picture."; return
                    }
                    guard GiftCardCodec.parse(found) != nil || PaperWalletCodec.rawKey(found) != nil || PaperWalletCodec.isEncrypted(found) else {
                        error = "That picture's QR code isn't a Parano1d gift card."; return
                    }
                    link = found; clearReview()
                }
            }
            if let shown = GiftCardCodec.display(link) {
                // Front and back: the card, then (two-step cards) its back with the claim code.
                ZStack {
                    GiftCardFace(design: GiftCardDesign.from(shown.design.isEmpty ? nil : shown.design), amount: nil, to: shown.to, from: shown.from, message: shown.message)
                        .aspectRatio(1200.0 / 759.0, contentMode: .fit)
                        .opacity(flipped && needsCode ? 0 : 1).accessibilityIdentifier("gift.cardFace")
                    if needsCode {
                        codeBack.opacity(flipped ? 1 : 0).rotation3DEffect(.degrees(180), axis: (x: 0, y: 1, z: 0))
                            .allowsHitTesting(flipped)
                    }
                }
                .rotation3DEffect(.degrees(flipped && needsCode ? 180 : 0), axis: (x: 0, y: 1, z: 0))
                .animation(.easeInOut(duration: 0.35), value: flipped)
                .frame(maxWidth: .infinity)
                if needsCode {
                    Button { flipped.toggle() } label: {
                        Label(flipped ? "Show the front" : (GiftCardCodec.normalizeCode(code) == nil ? "Enter the claim code" : "Claim code entered"),
                              systemImage: flipped ? "arrow.uturn.backward" : "key")
                    }.font(Theme.subheadline.weight(.semibold)).foregroundStyle(Theme.mint).accessibilityIdentifier("gift.flip")
                }
                if !shown.message.isEmpty || !shown.from.isEmpty {
                    Text("Written by the sender. The amount is checked by this phone.").font(Theme.caption).foregroundStyle(Theme.secondary)
                }
            } else if needsCode {
                codeField
                Text("The sender gives you this 12-character code separately from the link.").font(Theme.caption).foregroundStyle(Theme.secondary)
            }
            if needsPassword {
                SecureField("Paper wallet password", text: $password).padding(14).themedCard(14).accessibilityIdentifier("gift.paperPassword")
                    .onChange(of: password) { _, _ in error = nil }
            }
            if isOldLink {
                Label("One-step card: no code needed. Anyone with this link can claim it, so claim it now.", systemImage: "exclamationmark.triangle")
                    .font(Theme.footnote).foregroundStyle(.orange).accessibilityIdentifier("gift.oldLinkWarning")
            }
            if !link.isEmpty && parsed == nil {
                if GiftCardCodec.extractCode(link) != nil {
                    // The code message was pasted first: say what to do instead of "not a link".
                    Text("That’s the claim code. Open the card link first (tap it in the message), then paste the code on the next step.").font(Theme.caption).foregroundStyle(.orange)
                } else {
                    Text("That isn’t a gift card link or a paper wallet key.").font(Theme.caption).foregroundStyle(.orange)
                }
            }
            Button { Task { await check() } } label: {
                if busy { ProgressView() } else { Label("Check gift card", systemImage: "gift") }
            }.buttonStyle(MintButtonStyle()).disabled(!canCheck).accessibilityIdentifier("gift.check")
            if wallet.localWallet?.recoveryVerified != true { Text("Gift cards are claimed into a wallet with its master key and a confirmed backup.").font(Theme.caption).foregroundStyle(.orange) }
            if wallet.offlineMode { Text("Offline mode is on. Turn it off in Settings to claim a gift card.").font(Theme.caption).foregroundStyle(.orange) }
            if let note { Text(note).font(Theme.caption).foregroundStyle(Theme.secondary) }
        }
    }

    private func reviewCard(_ plan: [String: Any]) -> some View {
        let amount = Amounts.format(plan["amount_micronoid"] as? String ?? "") ?? "0"
        let fee = Amounts.format(plan["fee_micronoid"] as? String ?? "") ?? "0"
        return VStack(alignment: .leading, spacing: 14) {
            VStack(spacing: 6) {
                Image(systemName: "gift.fill").font(.system(size: 40)).foregroundStyle(Theme.mint).accessibilityHidden(true)
                Text("\(amount) NOID").font(.system(.title, design: .monospaced).weight(.bold)).minimumScaleFactor(0.6).lineLimit(1)
                Text("You receive this after the \(fee) NOID network fee.").font(Theme.caption).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
                if leftPieces > 0 { Text("The rest moves in a second claim once this one confirms.").font(Theme.caption).foregroundStyle(Theme.secondary).multilineTextAlignment(.center) }
            }.frame(maxWidth: .infinity).padding(18).themedCard(18).accessibilityElement(children: .combine)
            VStack(alignment: .leading, spacing: 4) {
                Text("From the gift card").font(Theme.caption).foregroundStyle(Theme.secondary)
                AddressEnds(address: plan["owner"] as? String ?? "")
                Text("Into").font(Theme.caption).foregroundStyle(Theme.secondary).padding(.top, 6)
                if wallet.accounts.count > 1 || !giftVaults.isEmpty {
                    // Starts at the wallet that's open; any of this phone's wallets can be picked instead.
                    Menu {
                        ForEach(wallet.accounts) { account in
                            Button { depositVault = nil; depositIndex = account.index } label: {
                                if account.address == depositAddress { Label(account.name, systemImage: "checkmark") } else { Text(account.name) }
                            }
                        }
                        // Build 164 (Guardian plan, "gift into a vault"): an empty vault of the owner's own can take the card directly.
                        ForEach(giftVaults) { v in
                            Button { depositVault = v.id } label: { Label(L10n.f("Guardian vault: %@", v.name), systemImage: depositVault == v.id ? "checkmark" : "lock.shield") }
                        }
                    } label: {
                        HStack {
                            Text(chosenVault.map { L10n.f("Guardian vault: %@", $0.name) } ?? wallet.accounts.first(where: { $0.address == depositAddress })?.name ?? "Wallet").font(Theme.subheadline.weight(.semibold))
                            Image(systemName: "chevron.up.chevron.down").font(.caption)
                        }.foregroundStyle(Theme.mint)
                    }.disabled(busy).accessibilityIdentifier("gift.depositWallet")
                }
                AddressEnds(address: plan["to"] as? String ?? "")
                if chosenVault != nil { Text("It goes straight into your vault and never sits in your everyday wallet.").font(Theme.caption).foregroundStyle(Theme.secondary) }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(14).themedCard(14)
            Button { Task { await claim() } } label: {
                if busy { ProgressView() } else { Label("Claim \(amount) NOID", systemImage: "arrow.down.to.line") }
            }.buttonStyle(MintButtonStyle()).disabled(busy).accessibilityIdentifier("gift.claim")
            Button("Cancel") { clearReview() }.font(Theme.subheadline).foregroundStyle(Theme.secondary).disabled(busy)
        }
    }

    private func nftCard(_ item: NativeItem) -> some View {
        let title = cardNFTName.map { "@" + $0 } ?? L10n.t("an NFT")
        return VStack(alignment: .leading, spacing: 14) {
            VStack(spacing: 8) {
                AssetRowIcon(item: item, size: 96, enabled: !wallet.locked, allowNetwork: !wallet.offlineMode)
                Text(L10n.f("This card holds %@", title)).font(Theme.headline).multilineTextAlignment(.center)
                Text(cardNFTs.count > 1 ? L10n.f("%@ NFTs are on this card. Each moves to your wallet first, one at a time; then the NOID.", String(cardNFTs.count))
                                        : L10n.t("It moves to your wallet first. Once that confirms, check the card again to claim the NOID."))
                    .font(Theme.caption).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
            }.frame(maxWidth: .infinity).padding(18).themedCard(18).accessibilityElement(children: .combine)
            VStack(alignment: .leading, spacing: 4) {
                Text("Into").font(Theme.caption).foregroundStyle(Theme.secondary)
                AddressEnds(address: accountAddress)
            }.frame(maxWidth: .infinity, alignment: .leading).padding(14).themedCard(14)
            Button { Task { await moveNFT(item) } } label: {
                if busy { ProgressView() } else { Label(L10n.f("Move %@ to your wallet", title), systemImage: "arrow.down.to.line") }
            }.buttonStyle(MintButtonStyle()).disabled(busy).accessibilityIdentifier("gift.moveNFT")
            Text("The network fee comes from the card's NOID.").font(Theme.caption2).foregroundStyle(Theme.secondary)
            Button("Cancel") { clearReview() }.font(Theme.subheadline).foregroundStyle(Theme.secondary).disabled(busy)
        }
    }
    private func nftMovedView(_ id: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 56)).foregroundStyle(Theme.mint).accessibilityHidden(true)
            Text(cardNFTName.map { L10n.f("%@ is on its way", "@" + $0) } ?? L10n.t("The NFT is on its way")).font(Theme.editorial(24)).multilineTextAlignment(.center)
            Text("Once it confirms (about a minute), check the card again for anything left on it.").font(Theme.subheadline).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
            Text(id).font(.system(.caption2, design: .monospaced)).foregroundStyle(Theme.secondary).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            Button { nftMoved = nil; Task { await check() } } label: { Label("Check the card again", systemImage: "arrow.clockwise") }.buttonStyle(MintButtonStyle()).disabled(!canCheck)
        }.frame(maxWidth: .infinity).padding(18).themedCard(18)
    }

    private func done(_ id: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 64)).foregroundStyle(Theme.mint).accessibilityHidden(true)
            Text(takingBack ? "Card taken back" : "Gift card claimed").font(Theme.editorial(28))
            if let claimedAmount { Text(claimedVault.map { L10n.f("%@ NOID is on its way to your vault, %@.", claimedAmount, $0) } ?? "\(claimedAmount) NOID is on its way to this wallet.").font(Theme.subheadline).foregroundStyle(Theme.secondary).multilineTextAlignment(.center) }
            Text("It shows in your balance once this phone verifies it in a block.").font(Theme.caption).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
            TransactionExplorerLink(transactionID: id).font(Theme.caption)
        }.frame(maxWidth: .infinity).padding(18).themedCard(18)
    }

    private func wipe() {
        cardKey?.resetBytes(in: 0..<(cardKey?.count ?? 0)); cardKey = nil
        preset?.resetBytes(in: 0..<(preset?.count ?? 0)); preset = nil
        code = ""; password = ""; plan = nil; review = nil
    }
    /// Where the NOID goes: the open wallet unless another of this phone's wallets was picked.
    @State private var depositIndex: UInt32?
    @State private var leftPieces = 0
    @State private var depositVault: String?
    @State private var claimedVault: String?
    @ObservedObject private var guardian = GuardianStore.shared
    /// Empty vaults made on this phone whose card is saved. Anything else can't be a place for somebody's gift.
    private var giftVaults: [GuardianRecord] { takingBack ? [] : guardian.vaults.filter(Self.takesGifts) }
    static func takesGifts(_ v: GuardianRecord) -> Bool { v.madeHere == true && v.root != nil && v.cardSaved && !v.closed && v.coin == nil && v.pending == nil && v.opening == v.first && !v.pastDeadline }
    /// Enough to start a withdrawal and still pay for a claw back.
    static func enough(_ micro: UInt64, for v: GuardianRecord) -> Bool {
        let fee = UInt64(v.maxFee) ?? .max, small = v.sealed ? 0 : UInt64(v.smallest) ?? .max
        let (sum, over) = fee.addingReportingOverflow(small); return !over && micro / 2 >= sum && micro > 0
    }
    private var chosenVault: GuardianRecord? { depositVault.flatMap { id in giftVaults.first { $0.id == id } } }
    /// An NFT never goes to a vault: the vault's rules only move NOID.
    private var depositAddress: String { chosenVault?.address ?? accountAddress }
    private var accountAddress: String {
        let index = depositIndex ?? wallet.selectedIndex
        return wallet.accounts.first(where: { $0.index == index })?.address ?? wallet.address
    }
    private func clearReview() { cardKey?.resetBytes(in: 0..<(cardKey?.count ?? 0)); cardKey = nil; plan = nil; review = nil; error = nil; note = nil; cardNFTs = []; cardNFTName = nil; cardAddress = nil }

    /// Opens the card, then asks this phone's node for the exact claim (everything on the card, minus the fee).
    private func check() async {
        guard !busy, let parsed else { return }
        let wait = GiftCardAttempts.waitSeconds
        guard wait == 0 else { error = "Too many wrong codes. Try again in \(wait) seconds."; return }
        busy = true; error = nil; note = nil; defer { busy = false }
        let own = depositAddress
        do {
            var key: Data
            switch parsed {
            case .link(.plain(let plain)): key = plain
            case .raw(let raw): key = raw
            case .link(.sealed(let blob)):
                let entered = code
                do { key = try await Task.detached(priority: .userInitiated) { try GiftCardCodec.open(blob: blob, code: entered) }.value; GiftCardAttempts.reset() }
                catch let wrong as GiftCardCodec.WrongCode { GiftCardAttempts.wrong(); throw wrong }
            case .paper(let text):
                let entered = password
                do { key = try await Task.detached(priority: .userInitiated) { try PaperWalletCodec.decrypt(text, password: entered) }.value; GiftCardAttempts.reset() }
                catch { GiftCardAttempts.wrong(); throw error }
            }
            defer { key.resetBytes(in: 0..<key.count) }
            let card = try await NativeCore.shared.address(master: key, index: 0)
            guard AddressValidator.valid(card) else { throw AppFailure("That isn’t a valid gift card or paper wallet.") }
            guard card != own, !wallet.accounts.contains(where: { $0.address == card }) else { throw AppFailure("That key is this wallet’s own address. Only claim gift cards and paper wallets here.") }
            let directory = try PaymentStorage.directory(root: card).path
            // NFTs on the card (a gifted @name) move first: sweeping the NOID would leave them without a fee coin.
            let onCard = try await GiftCardNFTs.held(card: card, live: live)
            let held = onCard.filter { !movedNFTs.contains($0.nftDisplayID) }
            if held.isEmpty, !onCard.isEmpty { throw AppFailure("The NFT is still on its way to your wallet. Check the card again in a minute.") }
            if !held.isEmpty {
                cardNFTs = held; cardAddress = card; cardKey = Data(key); cardNFTName = nil
                if let first = held.first, NFTDetail.isNameNFT(first) { cardNFTName = await NFTDetail.verifiedName(first) }
                return
            }
            // A claim that was approved earlier but not delivered is finished with its identical saved payment.
            let saved = try await NativeCore.shared.call(["op": "payment_pending", "journal_directory": directory])
            if let entry = PendingLedger.entries(saved).first(where: { $0["state"] as? String == "authorized" }),
               let id = entry["txid"] as? String, let intent = entry["intent_hex"] as? String {
                guard let sent = try? await node.paymentOperation(["op": "broadcast_send", "intent_hex": intent, "txid": id]), sent["txid"] as? String == id
                else { throw AppFailure("Already claimed on this phone. It may take a few minutes to arrive.") }
                claimedAmount = (entry["amount_micronoid"] as? String).flatMap(Amounts.format); claimed = id; wipe(); return
            }
            let result = try await node.paymentOperation(["op": "payment_plan", "owner": card, "address": own, "use_cached": false, "send_max": true, "journal_directory": directory])
            guard !wallet.locked, own == depositAddress, result["owner"] as? String == card, result["to"] as? String == own, result["send_max"] as? Bool == true,
                  let amount = result["amount"] as? String, let raw = Amounts.parse(amount), (UInt64(raw) ?? 0) > 0,
                  let fee = result["fee"] as? String, let feeRaw = Amounts.parse(fee),
                  let unsigned = result["unsigned_intent"] as? String, let digest = result["review_id"] as? String,
                  let chain = result["chain_id"] as? String else { throw AppFailure("The gift card check didn’t match this wallet. Try again.") }
            var request: [String: Any] = ["op": "payment_review", "unsigned_intent": unsigned, "review_id": digest, "owner": card, "to": own,
                                          "amount_micronoid": raw, "fee_micronoid": feeRaw, "maximum_fee_micronoid": "100000", "chain_id": chain,
                                          "send_max": true, "using_saved_state": false]
            let checked = try await NativeCore.shared.call(request)
            guard checked["txid"] is String else { throw AppFailure("The gift card check didn’t complete. Try again.") }
            request["valid_through_height"] = result["valid_through_height"]
            let pieces = (result["left_pieces"] as? NSNumber)?.intValue ?? 0
            if let v = chosenVault {
                guard pieces == 0 else { depositVault = nil; throw AppFailure("This card's NOID is in several pieces. Claim it into your wallet, then put it in your vault.") }
                guard Self.enough(UInt64(raw) ?? 0, for: v) else { depositVault = nil; throw AppFailure("This card holds too little for that vault. Claim it into your wallet instead.") }
            }
            cardKey = Data(key); plan = request; review = checked; leftPieces = pieces
        } catch is CancellationError {
        } catch {
            let text = error.localizedDescription
            self.error = text.lowercased().contains("insufficient") || text.lowercased().contains("no spendable") || text.lowercased().contains("empty")
                ? (takingBack ? "Nothing to take back: this card is empty or holds less than the network fee. It may already have been claimed, or not funded yet."
                          : "This gift card is empty, or holds less than the network fee. It may already have been claimed.") : text
        }
    }

    /// Moves one NFT from the card to the chosen wallet: planned and reviewed on this phone, signed with the card's key.
    private func moveNFT(_ item: NativeItem) async {
        guard !busy, let key = cardKey, let card = cardAddress else { return }
        busy = true; error = nil; defer { busy = false }
        do {
            _ = try await wallet.requireAuthentication(L10n.t("Move the NFT on this gift card"), fresh: true)
            let own = accountAddress
            guard !wallet.locked, AddressValidator.valid(own), own != card else { throw AppFailure("The wallet changed. Check the gift card again.") }
            let id = try await GiftCardNFTs.move(item, card: card, to: own, key: key, node: node)
            movedNFTs.insert(item.nftDisplayID); nftMoved = id; cardNFTs.removeAll { $0.nftDisplayID == item.nftDisplayID }
        } catch is CancellationError {
        } catch { self.error = error.localizedDescription }
    }

    /// Approves with the app code or Face ID, signs with the card's key, and sends the claim.
    private func claim() async {
        guard !busy, let plan, let key = cardKey, let expected = review?["txid"] as? String, let card = plan["owner"] as? String else { return }
        busy = true; error = nil; defer { busy = false }
        do {
            _ = try await wallet.requireAuthentication("Claim this gift card", fresh: true)
            guard !wallet.locked, plan["to"] as? String == depositAddress else { throw AppFailure("The wallet changed. Check the gift card again.") }
            if let v = chosenVault { try await guardian.proveBeforeFunding(v.id) }
            let epoch = try await node.paymentOperation(["op": "payment_epoch_check", "owner": card, "unsigned_intent": plan["unsigned_intent"] ?? "", "review_id": plan["review_id"] ?? ""])
            guard epoch["review_id"] as? String == plan["review_id"] as? String else { throw AppFailure("The check expired. Check the gift card again.") }
            var input = plan
            input["op"] = "payment_authorize"; input["approval_source"] = "phone"; input["account_index"] = 0; input["offline_delivery"] = false
            input["journal_directory"] = try PaymentStorage.directory(root: card).path
            let authorized = try await NativeCore.shared.call(input, master: key)
            guard authorized["txid"] as? String == expected, let intent = authorized["intent_hex"] as? String else { throw AppFailure("The claim couldn’t be approved. Check the gift card again.") }
            let sent = try await node.paymentOperation(["op": "broadcast_send", "intent_hex": intent, "txid": expected])
            guard sent["txid"] as? String == expected else { throw AppFailure("The claim was approved but not sent yet. Check the gift card again to finish it.") }
            claimedVault = chosenVault?.name; claimedAmount = Amounts.format(plan["amount_micronoid"] as? String ?? ""); claimed = expected; wipe()
        } catch is CancellationError {
        } catch { self.error = error.localizedDescription }
    }
}

/// Build 141: NFTs on a gift card (website kit 0131 can mint an @name to a card). Found and moved on this phone only.
@MainActor enum GiftCardNFTs {
    /// The card's NFTs from this phone's own verified node. Nil-free: an unreadable state is an error, never "none".
    static func held(card: String, live: LiveData) async throws -> [NativeItem] {
        let holdings: (items: [NativeItem], collections: [NativeItem], height: UInt64, hash: String)
        do { holdings = try await live.localHoldings(owner: card) }
        catch {
            // Build 145 (website reply 24 Dec: a names-service outage answers "no name"): when this phone's node can't
            // read the card, the NOID is claimed only if the explorer's holdings for the card answer in full and list no
            // NFT. Any NFT waits for the node; no clear answer stops the claim. It never sweeps blind.
            switch fallback(card: card, holdings: await websiteJSON("explorer/holdings?id=" + card), names: await websiteJSON("names/by-address/" + card)) {
            case .clear: return []
            case .holdsNFT: throw AppFailure("This card holds a name or another NFT. It moves first, so let this phone's node finish syncing, then check again. Nothing was moved.")
            case .unknown: throw AppFailure("Couldn't check whether this card also holds a name or another NFT. Nothing was moved. Try again in a minute.")
            }
        }
        return holdings.items.filter { $0.type == "nft" && $0.text("owner") == card && $0.text("seller").isEmpty }
            .sorted { NFTDetail.isNameNFT($0) && !NFTDetail.isNameNFT($1) }
    }
    enum CardCheck { case clear, holdsNFT, unknown }
    nonisolated static func fallback(card: String, holdings: [String: Any]?, names: [String: Any]?) -> CardCheck {
        if let name = names?["name"] as? String, !name.isEmpty { return .holdsNFT }
        guard let holdings, holdings["ok"] as? Bool == true, holdings["address"] as? String == card,
              let assets = holdings["assets"] as? [[String: Any]] else { return .unknown }
        if assets.contains(where: { $0["type"] as? String == "nft" }) { return .holdsNFT }
        guard holdings["more"] as? Bool != true, (holdings["unreadable"] as? NSNumber)?.intValue ?? 0 == 0 else { return .unknown }
        return .clear
    }
    private static func websiteJSON(_ path: String) async -> [String: Any]? {
        guard !NodeEndpoints.paranoid, let url = URL(string: "https://parano1dworld.com/api/" + path) else { return nil }
        return try? await NameResolver.shared.json(url)
    }
    /// One `transfer_nft` from the card to `to`, checked against its review before the card's key signs it.
    static func move(_ item: NativeItem, card: String, to: String, key: Data, node: DeviceNode) async throws -> String {
        let request: [String: Any] = ["action": "transfer_nft", "collection_id": item.collection, "serial": item.text("serial"), "recipient": to]
        let directory = try PaymentStorage.directory(root: card).path
        let identity = try DeviceNodeBridge.call(["op": "chain_identity"])
        guard let chain = identity["chain_id"] as? String, !chain.isEmpty else { throw AppFailure("Pinned chain identity unavailable.") }
        let first = try await NativeCatchUp.verifiedParent(node: node, chain: chain, native: true, status: { _ in })
        let (parent, plan) = try await NativeCatchUp.prepare(node: node, chain: chain, parent: first, status: { _ in }) { p in
            try await node.paymentOperation(["op": "native_prepare", "owner": card, "account_index": 0, "expected_parent_hash": p, "request": request, "journal_directory": directory])
        }
        guard plan["owner"] as? String == card, let intent = plan["intent_id"] as? String else { throw AppFailure("The plan didn't match the gift card. Nothing was signed.") }
        let operation: [String: Any] = ["native_plan": plan, "expected_request": request, "expected_chain": chain, "expected_parent_hash": parent, "maximum_fee_micronoid": "100000"]
        let response = try await NativeCore.shared.call(["op": "review", "operation": operation])
        guard let review = response["review"] as? [String: Any], let hash = response["review_hash"] as? String, !hash.isEmpty,
              reviewMatches(review, item: item, to: to) else { throw AppFailure("The review didn't match this NFT and your wallet. Nothing was signed.") }
        let signed = try await NativeCore.shared.call(["op": "authorize", "operation": operation, "approved_review_hash": hash, "account_index": 0, "journal_directory": directory], master: key)
        guard signed["txid"] as? String == intent, let hex = signed["intent_hex"] as? String, !hex.isEmpty else { throw AppFailure("The signed move didn't match its review. Nothing was sent.") }
        let submitted = try await node.paymentOperation(["op": "native_submit", "expected_txid": intent, "journal_directory": directory])
        guard submitted["txid"] as? String == intent else { throw AppFailure("The move was signed but not sent yet. Check the gift card again to finish it.") }
        return intent
    }
    /// The review must name this exact NFT and the claimer's wallet as the recipient.
    static func reviewMatches(_ review: [String: Any], item: NativeItem, to: String) -> Bool {
        guard review["recipient"] as? String == to else { return false }
        if let serial = review["serial"] as? String ?? (review["serial"] as? NSNumber)?.stringValue, serial != item.text("serial") { return false }
        if let collection = (review["collection_id"] as? String)?.lowercased(), collection != item.collection.lowercased() { return false }
        return true
    }
}

/// Reads a QR code from a picture (a saved or received gift card image). Runs on this phone only.
enum GiftCardPhoto {
    static func qrText(_ data: Data) -> String? {
        guard data.count < 40 * 1024 * 1024, let image = CIImage(data: data),
              let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]) else { return nil }
        return detector.features(in: image).compactMap { ($0 as? CIQRCodeFeature)?.messageString }.first { !$0.isEmpty && $0.count <= 4096 }
    }
}
