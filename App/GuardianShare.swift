import SwiftUI
import CoreImage.CIFilterBuiltins

/// Inviting the person who may open a vault if its owner can't, and the vault card both of them keep.
/// The invitation is the same for everyone: no name, amount, address or vault is in the link, its picture or the file.
enum GuardianInvitation {
    static let page = URL(string: "https://parano1dworld.com/heir")!
    static var file: URL? { Bundle.main.url(forResource: "GuardianInvitation", withExtension: "pdf") }
    static var message: String { L10n.t("I'd like you to be the person who can open my Guardian vault if I can't. This page explains it. Call me first if you want to be sure this is from me.") }
    /// The page must answer before its link is offered, so nobody is ever sent a dead link.
    static func live() async -> Bool {
        guard !ParanoidNetwork.blocked(page) else { return false }
        var request = URLRequest(url: page, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8); request.httpShouldHandleCookies = false
        guard let (data, response) = try? await URLSession(configuration: .ephemeral).data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200 && data.count < 2_000_000 && String(decoding: data, as: UTF8.self).contains("paramo1d://heir")
    }
}
struct GuardianInviteView: View {
    @State private var live: Bool?
    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Image("GuardianInvite").resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 14)).accessibilityLabel("Invitation picture: You're invited to a Guardian vault")
                Panel {
                    Text("What they get").font(Theme.headline)
                    GuardianLine(icon: "safari", title: "A page made for them", text: "It says what this is, what to do now and what happens later, and opens this app in the right place.")
                    GuardianLine(icon: "doc.text", title: "Instructions to print", text: "One page to keep with important papers.")
                    GuardianLine(icon: "eye.slash", title: "Nothing about you", text: "No name, amount or address is in the link, the picture or the file.")
                }
                if live == true {
                    ShareLink(item: GuardianInvitation.page, message: Text(GuardianInvitation.message), preview: SharePreview(L10n.t("You're invited to a Guardian vault"), image: Image("GuardianInvite"))) { Label("Send the invitation", systemImage: "square.and.arrow.up") }.buttonStyle(MintButtonStyle())
                } else if live == nil { ProgressView() } else {
                    Text("The invitation page isn't answering right now. You can send the instructions file instead.").font(Theme.footnote).foregroundStyle(Theme.caution)
                }
                if let file = GuardianInvitation.file {
                    ShareLink(item: file, message: Text(GuardianInvitation.message)) { Label("Send or print the instructions", systemImage: "doc.text") }.buttonStyle(ThemedButtonStyle())
                }
                Panel {
                    Text("Then").font(Theme.headline)
                    Text("1. They send you their address. Check it with them in person or on a call.").font(Theme.subheadline)
                    Text("2. Choose it while you make your vault.").font(Theme.subheadline)
                    Text("3. Send them the vault's card, so they can find it later.").font(Theme.subheadline)
                }
            }.padding(20).frame(maxWidth: 620).frame(maxWidth: .infinity)
        }.background(AmbientBackground()).navigationTitle("Invite someone").navigationBarTitleDisplayMode(.inline)
        .task { live = await GuardianInvitation.live() }
    }
}
/// What the invited person sees when the page opens the app.
struct GuardianInvitedView: View {
    @EnvironmentObject private var wallet: WalletState
    @State private var adding = false
    @State private var practicing = false
    private var ready: Bool { wallet.localWallet?.recoveryVerified == true && !wallet.locked }
    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Image("GuardianInvite").resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 14)).accessibilityHidden(true)
                Panel(accent: true) {
                    Text("First, check it's really them").font(Theme.headline).foregroundStyle(Theme.caution)
                    Text("Call the person who invited you. Never give anyone your key, and never pay anything to be invited.").font(Theme.subheadline)
                }
                Panel {
                    step(1, "Make your wallet", ready ? "Done. Your backup is confirmed." : wallet.locked ? "Unlock this app first." : "Close this page, make a wallet, write its key on paper and confirm it. Then open the invitation again.", done: ready)
                    step(2, "Send them your address", "It starts with o1 and is safe to share.", done: false)
                    if ready {
                        GuardianAddress(address: wallet.address)
                        ShareLink(item: wallet.address) { Label("Send my address", systemImage: "square.and.arrow.up") }.buttonStyle(MintButtonStyle())
                    }
                    step(3, "Keep the vault card they send you", "You can add it here now. This phone then watches the vault.", done: false)
                    Button { adding = true } label: { Label("Add a vault from its card", systemImage: "qrcode.viewfinder") }.buttonStyle(ThemedButtonStyle()).disabled(!ready)
                }
                Panel {
                    Text("What happens later").font(Theme.headline)
                    Text("Until the check-in date you can't open the vault. After it, open the vault here and tap Open this vault. The NOID goes to your wallet.").font(Theme.subheadline)
                }
                Button { practicing = true } label: { Label("Practice opening a vault", systemImage: "figure.run") }.buttonStyle(ThemedButtonStyle())
            }.padding(20).frame(maxWidth: 620).frame(maxWidth: .infinity)
        }.background(AmbientBackground()).navigationTitle("You're invited").navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $practicing) { NavigationStack { GuardianHeirPractice().sheetDone() } }
        .sheet(isPresented: $adding, onDismiss: { if !GuardianStore.shared.vaults.isEmpty { UserDefaults.standard.set(true, forKey: GuardianStore.switchKey) } }) { NavigationStack { GuardianAddView() } }
    }
    private func step(_ n: Int, _ title: String, _ text: String, done: Bool) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: done ? "checkmark.circle.fill" : "\(n).circle").font(.title2).foregroundStyle(Theme.mint).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) { Text(L10n.t(title)).font(Theme.subheadline.weight(.semibold)); Text(L10n.t(text)).font(Theme.footnote).foregroundStyle(Theme.secondary) }
        }.accessibilityElement(children: .combine)
    }
}

/// The vault card as a one-page PDF with its QR code, and as a text file another phone can open.
enum GuardianCardFile {
    static func qr(_ text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator(); filter.message = Data(text.utf8); filter.correctionLevel = "L"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 6, y: 6)), let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: image)
    }
    private static func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("GuardianCard", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true); return url
    }
    static func text(_ v: GuardianRecord) throws -> URL {
        let url = try folder().appendingPathComponent("Guardian-vault-card.txt")
        try (L10n.t("Guardian vault card. In Parano1d World Wallet choose Guardian Vault, then Add a vault from its card.") + "\n" + GuardianRules.card(v) + "\n").write(to: url, atomically: true, encoding: .utf8); return url
    }
    static func pdf(_ v: GuardianRecord) throws -> URL {
        let url = try folder().appendingPathComponent("Guardian-vault-card.pdf"), page = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let code = qr(GuardianRules.card(v)) else { throw AppFailure("The vault card couldn't be drawn.") }
        try UIGraphicsPDFRenderer(bounds: page).writePDF(to: url) { pdf in
            pdf.beginPage()
            UIColor(red: 0.016, green: 0.031, blue: 0.027, alpha: 1).setFill(); UIRectFill(CGRect(x: 0, y: 0, width: 612, height: 96))
            func write(_ s: String, _ box: CGRect, _ size: CGFloat, _ weight: UIFont.Weight = .regular, _ color: UIColor = .black, mono: Bool = false) {
                let style = NSMutableParagraphStyle(); style.lineSpacing = 2
                (s as NSString).draw(in: box, withAttributes: [.font: mono ? UIFont.monospacedSystemFont(ofSize: size, weight: weight) : UIFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color, .paragraphStyle: style])
            }
            write(L10n.t("Guardian vault card"), CGRect(x: 44, y: 22, width: 524, height: 34), 24, .heavy, .white)
            write(v.name, CGRect(x: 44, y: 56, width: 524, height: 24), 14, .regular, UIColor(white: 0.85, alpha: 1))
            pdf.cgContext.interpolationQuality = .none
            code.draw(in: CGRect(x: 156, y: 118, width: 300, height: 300))
            write(L10n.t("Keep this with your important papers. There is no key on it: nobody can take the NOID with this page, but the vault can't be opened without it."), CGRect(x: 44, y: 432, width: 524, height: 42), 12)
            write(L10n.t("To use it: open Parano1d World Wallet, choose Guardian Vault, then Add a vault from its card."), CGRect(x: 44, y: 476, width: 524, height: 36), 12, .semibold)
            var y: CGFloat = 522
            for (name, value) in [("Vault", v.id), ("Your safe", v.safe), ("Who can open it after that", v.heir ?? L10n.t("Your safe"))] {
                write(L10n.t(name), CGRect(x: 44, y: y, width: 524, height: 16), 10, .semibold, .darkGray); write(value, CGRect(x: 44, y: y + 14, width: 524, height: 30), 9.5, .regular, .black, mono: true); y += 42
            }
            let opens = GuardianRules.date(block: v.deadline, tip: max(v.tip, 1), now: v.checked ?? v.created).formatted(date: .long, time: .omitted)
            write(v.sealed ? L10n.f("Claw back only · opens without you from about %@ (block %@)", opens, String(v.deadline)) : L10n.f("Countdown %@ · opens without you from about %@ (block %@)", GuardianRules.time(blocks: v.delay), opens, String(v.deadline)), CGRect(x: 44, y: y + 6, width: 524, height: 34), 11)
            write(L10n.t("Print it again after money leaves the vault, if you can. An older card still works while the app can read the vault's history."), CGRect(x: 44, y: 736, width: 524, height: 34), 9.5, .regular, .darkGray)
        }
        return url
    }
}
struct GuardianCardView: View {
    let id: String
    @ObservedObject private var store = GuardianStore.shared
    var body: some View {
        ScrollView { if let v = store.vault(id) { GuardianCardPage(vault: v).padding(20).frame(maxWidth: 620).frame(maxWidth: .infinity) } }
            .background(AmbientBackground()).navigationTitle("Vault card").navigationBarTitleDisplayMode(.inline)
    }
}
struct GuardianCardPage: View {
    let vault: GuardianRecord
    @State private var pdf: URL?
    @State private var text: URL?
    @State private var error: String?
    var body: some View {
        VStack(spacing: 18) {
            if let picture = GuardianCardFile.qr(GuardianRules.card(vault)) {
                Image(uiImage: picture).interpolation(.none).resizable().scaledToFit().padding(16).background(Color.white, in: RoundedRectangle(cornerRadius: 16)).frame(maxWidth: 320).accessibilityLabel("Vault card QR code")
            }
            Text("Save this card outside this phone").font(Theme.headline).multilineTextAlignment(.center)
            Text("It has no key on it, but the vault can't be opened without it. If this phone is lost, you need this card and your wallet's backup.").font(Theme.subheadline).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
            if let pdf { ShareLink(item: pdf) { Label("Print or save the card", systemImage: "printer") }.buttonStyle(MintButtonStyle()) }
            if let text { ShareLink(item: text) { Label("Send it as a file", systemImage: "square.and.arrow.up") }.buttonStyle(ThemedButtonStyle()) }
            if let error { Text(error).font(Theme.footnote).foregroundStyle(Theme.theft) }
            if !vault.cardSaved {
                Button("I saved it somewhere else") { do { try GuardianStore.shared.change(vault.id) { $0.cardSaved = true } } catch { self.error = L10n.t(error.localizedDescription) } }.buttonStyle(ThemedButtonStyle())
            }
        }
        .task(id: vault.opening) { do { pdf = try GuardianCardFile.pdf(vault); text = try GuardianCardFile.text(vault) } catch { self.error = L10n.t(error.localizedDescription) } }
    }
}
